using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Syncliko.Network;
using Windows.Win32;
using Windows.Win32.System.Com;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>What only Windows can show. Some of it changes the clipboard and shows a notification, so on a computer somebody works at it runs only with SYNCLIKO_DESKTOP=1.</summary>
public sealed class WindowsFactAttribute : FactAttribute
{
    public WindowsFactAttribute(bool desktop = false)
    {
        if (!OperatingSystem.IsWindows()) Skip = "only on Windows";
        else if (desktop && Environment.GetEnvironmentVariable("CI") is null && Environment.GetEnvironmentVariable("SYNCLIKO_DESKTOP") is null) Skip = "touches the clipboard: set SYNCLIKO_DESKTOP=1";
    }
}

public class WindowsTests
{
    /// <summary>A folder, a pipe and a key of its own, and not those of an agent that runs here.</summary>
    static readonly string Home = MakeHome();
    static string MakeHome()
    {
        var home = Path.Combine(Path.GetTempPath(), "syncliko-" + Guid.NewGuid());
        Environment.SetEnvironmentVariable("SYNCLIKO_HOME", home);
        return home;
    }

    static T Next<T>(BlockingCollection<T> all) => all.TryTake(out var t, 5_000) ? t : throw new TimeoutException();

    [WindowsFact]
    public async Task The_pipe_is_for_one_user_and_one_agent()
    {
        Assert.NotNull(Home);
        var m = WindowsMachine.This();
        Assert.Null(await m.Connect());
        await using var first = m.Pipe(true);
        var coming = first.WaitForConnectionAsync();
        await using var mine = (await m.Connect())!;
        await coming;
        // The next one, as the service makes it. Two free ones at a time would leave it open which of them gets the caller.
        await using var second = m.Pipe(false);
        await first.WriteAsync("hello\n"u8.ToArray());
        Assert.Equal("hello", await new StreamReader(mine).ReadLineAsync());
        using var me = WindowsIdentity.GetCurrent();
        var rule = Assert.Single(first.GetAccessControl().GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<PipeAccessRule>());
        Assert.Equal(me.User, rule.IdentityReference);
        Assert.Equal(me.User, first.GetAccessControl().GetOwner(typeof(SecurityIdentifier)));
        Assert.Throws<IOException>(() => m.Pipe(true)); // Wine 9 allows it
    }

    [WindowsFact]
    public void An_agent_without_a_window_can_be_stopped()
    {
        Assert.True(StopSignal.Send()); // nobody there
        using var ended = new ManualResetEventSlim();
        IDisposable? agent = null;
        agent = StopSignal.Listen(() => { agent!.Dispose(); ended.Set(); });
        Assert.NotNull(agent);
        Assert.True(StopSignal.Send());
        Assert.True(ended.IsSet);
    }

    [WindowsFact]
    public void Folders_and_the_mark_of_the_web()
    {
        var folder = Path.Combine(Home, "private");
        WindowsMachine.MakePrivate(folder);
        WindowsMachine.MakePrivate(folder); // the second start
        using var me = WindowsIdentity.GetCurrent();
        var rules = new DirectoryInfo(folder).GetAccessControl().GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>().ToList();
        Assert.All(rules, r => Assert.True(r.IdentityReference.Equals(me.User) || r.IdentityReference.Equals(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null)), r.IdentityReference.Value));
        Assert.All(rules, r => Assert.False(r.IsInherited));

        var file = Path.Combine(folder, "отчёт.txt");
        File.WriteAllText(file, "x");
        WindowsMachine.MarkAsForeign(file);
        Assert.Contains("ZoneId=3", File.ReadAllText(file + ":Zone.Identifier"));
        Assert.Equal("x", File.ReadAllText(file));
        Assert.True(Path.IsPathFullyQualified(WindowsMachine.This().Received));
    }

    [WindowsFact]
    public void Windows_reads_pictures()
    {
        var p = PicturesTests.Sample(40, 30);
        var read = new Wic().Decode(Pictures.ToPng(p))!;
        Assert.Equal((40, 30), (read.Width, read.Height));
        Assert.Equal(p.Bgra, read.Bgra);
        Assert.Null(new Wic().Decode([0x89, (byte)'P', (byte)'N', (byte)'G', 13, 10, 26, 10, 1, 2, 3]));
        Assert.Null(new Wic().Decode([]));

        // 16 × 8, red on the left and blue on the right, taken with the camera on its side
        var photo = new Wic().Decode(Convert.FromBase64String("/9j/4AAQSkZJRgABAQAAAQABAAD/4QAiRXhpZgAATU0AKgAAAAgAAQESAAMAAAABAAYAAAAAAAD/2wBDAA0JCgsKCA0LCgsODg0PEyAVExISEyccHhcgLikxMC4pLSwzOko+MzZGNywtQFdBRkxOUlNSMj5aYVpQYEpRUk//2wBDAQ4ODhMREyYVFSZPNS01T09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0//wAARCAAIABADASIAAhEBAxEB/8QAFgABAQEAAAAAAAAAAAAAAAAAAAUG/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/EABQBAQAAAAAAAAAAAAAAAAAAAAX/xAAZEQACAwEAAAAAAAAAAAAAAAAABkOCwcL/2gAMAwEAAhEDEQA/AM+hAYU5q9DzNFbD/9k="))!;
        Assert.Equal((8, 16), (photo.Width, photo.Height));
        var (top, bottom) = (photo.Bgra.AsSpan((2 * 8 + 4) * 4, 4).ToArray(), photo.Bgra.AsSpan((13 * 8 + 4) * 4, 4).ToArray());
        Assert.True(top[2] > 200 && top[0] < 60 && bottom[0] > 200 && bottom[2] < 60, $"{string.Join(' ', top)}, {string.Join(' ', bottom)}");
    }

    [WindowsFact(desktop: true)]
    public void The_clipboard()
    {
        // Two of them, as two programs would.
        using var copied = new BlockingCollection<Raw>();
        using var ours = new ClipboardWindow((r, _, _) => copied.Add(r));
        using var other = new ClipboardWindow((_, _, _) => { });
        long soon = Clock.Running() + 60_000;
        void Program(params (Format, byte[])[] formats) => other.Put(new Put(formats, soon));
        byte[] no = new byte[4];

        Program((Format.Text, Board.WindowsText("раз\nдва")));
        var c = Board.Take(Next(copied))!;
        Assert.Equal(("text", "раз\nдва", false), (c.Kind, Encoding.UTF8.GetString(c.Data), c.IsSecret));
        Program((Format.Text, Board.WindowsText("hunter2")), (new(0, "CanIncludeInClipboardHistory"), no));
        Assert.True(Next(copied).IsSecret);
        // As Paint and older programs do it: Windows makes the other bitmaps
        var picture = PicturesTests.Sample(20, 10, opaque: true);
        Program((Format.DibV5, Pictures.ToDibV5(picture)));
        Assert.Equal(Pictures.ToPng(picture), Board.Take(Next(copied))!.Data);

        // Our own is recognised, by whichever of our windows it was written
        other.Put(Board.ToPut(Clip.OfText("from another device"), new Wic(), soon, out _)!);
        ours.Put(Board.ToPut(Clip.OfText("from another device, too"), new Wic(), soon, out _)!);
        Assert.False(copied.TryTake(out _, 1_500));

        // The lock screen
        ours.SetLocked(true);
        ours.Put(new Put([(Format.Text, Board.WindowsText("while locked"))], soon));
        using var watching = new BlockingCollection<Raw>();
        using var third = new ClipboardWindow((r, _, _) => watching.Add(r));
        Assert.False(watching.TryTake(out _, 1_000));
        ours.SetLocked(false);
        Assert.Equal("while locked", Encoding.UTF8.GetString(Board.Take(Next(watching))!.Data));
    }

    [WindowsFact(desktop: true)]
    public void Icon_and_window()
    {
        using var asked = new ManualResetEventSlim();
        using var w = new AgentWindow { Quit = asked.Set };
        w.Open();
        w.ShowState(true, 0);
        w.ShowState(false, 2);
        // What "taskkill" and "syncliko service stop" do
        Assert.True(PInvoke.PostMessage(PInvoke.FindWindow(AgentWindow.Name, null), PInvoke.WM_CLOSE, default, default));
        Assert.True(asked.Wait(5_000));
        Assert.True(AgentWindow.Stop("-another")); // none of that name
    }

    /// <summary>A program that copies and doesn't care what others do.</summary>
    sealed unsafe class Editor : MessageWindow
    {
        public Editor() => Open("Syncliko.Test", forMessagesOnly: true);
        protected override void Opened() { }
        protected override nint? On(uint message, nuint w, nint l) => null;
        public void Copy(string text) => Post(() =>
        {
            while (!PInvoke.OpenClipboard(Window)) Thread.Sleep(1);
            PInvoke.EmptyClipboard();
            ClipboardWindow.Set(Format.Text, Board.WindowsText(text));
            PInvoke.CloseClipboard();
        });
    }

    /// <summary>Somebody copies in the moment in which we write: the last one counts, and it isn't taken for ours.</summary>
    [WindowsFact(desktop: true)]
    public void A_copy_right_after_ours()
    {
        using var copied = new BlockingCollection<Raw>();
        using var ours = new ClipboardWindow((r, _, _) => copied.Add(r));
        using var editor = new Editor();
        for (var i = 0; i < 8; i++)
        {
            ours.Put(new Put([(Format.Text, Board.WindowsText("ours"))], Clock.Running() + 60_000));
            Thread.Sleep(20 + i);
            editor.Copy($"theirs {i}");
            Assert.Equal($"theirs {i}", Encoding.UTF8.GetString(Board.Take(Next(copied))!.Data));
        }
        Assert.False(copied.TryTake(out _, 500));
    }

    [WindowsFact(desktop: true)]
    public void A_notification()
    {
        using var toasts = new Toasts((_, _) => { });
        toasts.Show(new Note("n1", "Syncliko", "Проверка", [new("take", "Скопировать")]));
        toasts.Show(new Note("n2", "Syncliko", "", [new("give", "Дать")], Stays: true));
    }

    [WindowsFact]
    public unsafe void A_click_on_a_notification()
    {
        using var pressed = new BlockingCollection<(string, string)>();
        var registration = Toasts.Listen((id, key) => pressed.Add((id, key)));
        // Windows makes the object by its class and calls it. So do we.
        var wanted = new Guid("53e31837-6600-4a81-9395-75cffe746f94");
        void* made;
        fixed (Guid* c = &Toasts.Class) PInvoke.CoCreateInstance(c, null, CLSCTX.CLSCTX_LOCAL_SERVER, &wanted, &made).ThrowOnFailure();
        var callback = (INotificationActivationCallback)new StrategyBasedComWrappers().GetOrCreateObjectForComInstance((nint)made, CreateObjectFlags.None);
        callback.Activate("", "n1 take", 0, 0);
        Assert.Equal(("n1", "take"), Next(pressed));
        Marshal.Release((nint)made);
        PInvoke.CoRevokeClassObject(registration);
    }

    [WindowsFact(desktop: true)]
    public void Bonjour_finds_itself()
    {
        using var found = new BlockingCollection<Found>();
        using var b = new Bonjour();
        b.Browse(found.Add, _ => { });
        var name = "Test" + Random.Shared.Next(1_000_000);
        b.Announce(new Announcement(name, 47_999, [new("v", "2"), new("t", "abc,def"), new("n", "Компьютер")]));
        for (var t = Stopwatch.StartNew(); t.Elapsed < TimeSpan.FromSeconds(20);)
        {
            if (!found.TryTake(out var f, 1_000) || f.Instance != name) continue;
            Assert.Equal((47_999, "2", "abc,def", "Компьютер"), (f.Port, f.Text["v"], f.Text["t"], f.Text["n"]));
            if (f.Addresses.Count > 0) return;
        }
        Assert.Fail("not found");
    }
}
