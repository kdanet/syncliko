using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using Syncliko.Network;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>What the agent does with clipboard, notifications and icon, with a stand-in for Windows and real devices.</summary>
public class DesktopTests
{
    sealed class FakeWindows : IDesktop
    {
        public ConcurrentQueue<object> Seen { get; } = [];
        public (bool Paused, int Connected) State;
        public void Put(Put p) => Seen.Enqueue(p);
        public void Show(Note n) => Seen.Enqueue(n);
        public void ShowState(bool paused, int connected) => State = (paused, connected);
        public void OpenWindow(bool add) => Seen.Enqueue(add);
        public void ShowInFolder(string path) => Seen.Enqueue(path);
        public void OpenPage(Uri page) => Seen.Enqueue(page);

        public async Task<T> Next<T>(Func<string>? more = null)
        {
            for (var t = Stopwatch.StartNew(); t.Elapsed < TimeSpan.FromSeconds(30); await Task.Delay(20)) if (Seen.TryDequeue(out var o)) return Assert.IsType<T>(o);
            throw new TimeoutException($"no {typeof(T).Name}{more?.Invoke()}");
        }

        public async Task Until(Func<bool> right) { for (var t = Stopwatch.StartNew(); !right(); await Task.Delay(20)) if (t.Elapsed > TimeSpan.FromSeconds(30)) throw new TimeoutException(); }
    }

    static Raw Text(string s, bool secret = false) => new(Format.Text, Encoding.Unicode.GetBytes(s + "\0"), secret);
    static string TextOf(Put p) => Encoding.Unicode.GetString(p.Formats[0].Data).TrimEnd('\0');

    public DesktopTests() => Words.Russian = false;

    [Fact]
    public async Task Copies_go_from_clipboard_to_clipboard()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        var (a, b) = (new FakeWindows(), new FakeWindows());
        await using var one = new Desktop(pc.Node, a, new SmallDecoder());
        await using var two = new Desktop(mac.Node, b, new SmallDecoder());
        await pc.Pair(mac);
        await mac.Sees(1);
        await a.Until(() => a.State == (false, 1));

        one.Copied(Text("раз\r\nдва"));
        var put = await b.Next<Put>();
        Assert.Equal("раз\r\nдва", TextOf(put));
        Assert.InRange(put.Until - Clock.Running(), 100_000, 120_000);
        // Our own clip, brought back by another bridge, goes nowhere; the next one does.
        two.Copied(Text("раз\nдва\n"));
        two.Copied(Text("пароль", secret: true));
        put = await a.Next<Put>();
        Assert.Equal("пароль", TextOf(put));
        Assert.Contains(put.Formats, f => f.Format.Name == "ExcludeClipboardContentFromMonitorProcessing");

        var picture = PicturesTests.Sample(500, 300); // larger than what goes along with its header
        one.Copied(new Raw(Format.DibV5, Pictures.ToDibV5(picture), false));
        put = await b.Next<Put>();
        Assert.Equal(picture.Bgra, Pictures.FromDib(put.Formats[1].Data)!.Bgra);

        one.Pause(true);
        await a.Until(() => a.State.Paused);
        Assert.Empty(a.Seen);
        Assert.Empty(b.Seen);
    }

    [Fact]
    public async Task A_new_version()
    {
        await using var pc = await Computer.Start("PC");
        var a = new FakeWindows();
        await using var one = new Desktop(pc.Node, a, new SmallDecoder());
        one.Newer("0.8.0");
        var n = await a.Next<Note>();
        Assert.Equal("Syncliko 0.8.0 is out", n.Title);
        one.Pressed(n.Id, "open");
        Assert.Equal("https://github.com/kdanet/syncliko/releases/tag/v0.8.0", (await a.Next<Uri>()).AbsoluteUri);
    }

    [Fact]
    public async Task A_storm_is_named_once()
    {
        await using var pc = await Computer.Start("PC");
        var a = new FakeWindows();
        await using var one = new Desktop(pc.Node, a, new SmallDecoder());
        for (var i = 0; i < 12; i++) one.Copied(Text("again"));
        Assert.Equal("Automatic sending is off for a minute", (await a.Next<Note>()).Title);
        await Task.Delay(200);
        Assert.Empty(a.Seen);
    }

    [Fact]
    public async Task Notifications_and_their_buttons()
    {
        await using var pc = await Computer.Start("PC");
        await using var vps = await Computer.Start("vps", headless: true);
        var a = new FakeWindows();
        await using var one = new Desktop(pc.Node, a, new SmallDecoder());
        await pc.Pair(vps);

        // Offered: only the button takes it
        await vps.Good("copy --to pc", "ls -la\n"u8.ToArray());
        var n = await a.Next<Note>();
        Assert.Equal(("vps: copied", "ls -la", false), (n.Title, n.Body, n.Stays));
        one.Pressed(n.Id, "take");
        Assert.Equal("ls -la\r\n", TextOf(await a.Next<Put>()));
        // A second click on it, or one beside the buttons, opens the window
        one.Pressed(n.Id, "take");
        Assert.False(await a.Next<bool>());
        await vps.Good("copy --to pc --secret", "hunter2"u8.ToArray());
        n = await a.Next<Note>();
        Assert.Equal("A secret", n.Body);
        one.Pressed(n.Id, "");
        Assert.False(await a.Next<bool>());

        // Asked for the clipboard
        one.Copied(Text("mine"));
        foreach (var (key, code) in new[] { ("no", 6), ("give", 0) })
        {
            var paste = vps.Open("paste");
            n = await a.Next<Note>();
            Assert.Equal(("vps asks for the clipboard", true), (n.Title, n.Stays));
            Assert.Equal(["give", "no"], n.Buttons.Select(b => b.Key));
            one.Pressed(n.Id, key);
            Assert.Equal(code, await paste.Code);
            if (code == 0) Assert.Equal("mine", paste.Text);
        }

        // Its files need an OK
        var file = Path.Combine(vps.Folder, "log.txt");
        await File.WriteAllTextAsync(file, "log");
        var send = vps.Open($"send {file} --to pc");
        n = await a.Next<Note>(() => $": {send.Said}{send.Code.Status}");
        Assert.Equal(("A server wants to send a file", "log.txt"), (n.Title, n.Body));
        one.Pressed(n.Id, "yes");
        Assert.Equal(0, await send.Code);
        n = await a.Next<Note>();
        Assert.Equal("File received", n.Title);
        one.Pressed(n.Id, "open");
        Assert.Equal(Path.Combine(pc.Received, "log.txt"), await a.Next<string>());
    }

    [Fact]
    public async Task Out_of_the_network()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        var b = new FakeWindows();
        await using var two = new Desktop(mac.Node, b, new SmallDecoder());
        await pc.Pair(mac);
        await pc.Good("remove mac -y");
        var n = await b.Next<Note>();
        Assert.Equal(("This device was removed", "PC took it out of the network. Pair it again to use it.", true), (n.Title, n.Body, n.Stays));
        await b.Until(() => b.State == (false, 0));
    }
}
