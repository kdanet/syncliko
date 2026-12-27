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
        public void Put(Put p) { Seen.Enqueue(p); p.Written?.TrySetResult(true); }
        public long Changes { get; set; }
        public ConcurrentQueue<(long, bool)> Judged { get; } = [];
        public void Judge(long change, bool isCopy) => Judged.Enqueue((change, isCopy));
        public bool MayPaste = true;
        public int Pasted;
        public Task<bool> Paste() { if (MayPaste) Pasted++; return Task.FromResult(MayPaste); }
        public string Shortcut = "";
        public Task<bool> TakeShortcut(string keys) { Shortcut = keys; return Task.FromResult(keys != "Ctrl+Alt+V"); }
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
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
        await using var two = new Desktop(mac.Service!, b, new SmallDecoder());
        await pc.Pair(mac);
        await mac.Sees(1);
        await a.Until(() => a.State == (false, 1));

        one.Copied(Text("раз\r\nдва"), one.Copying(), 0);
        var put = await b.Next<Put>();
        Assert.Equal("раз\r\nдва", TextOf(put));
        Assert.InRange(put.Until - Clock.Running(), 100_000, 120_000);
        // Our own clip, brought back by another bridge, goes nowhere; the next one does.
        two.Copied(Text("раз\nдва\n"), two.Copying(), 0);
        two.Copied(Text("пароль", secret: true), two.Copying(), 0);
        put = await a.Next<Put>();
        Assert.Equal("пароль", TextOf(put));
        Assert.Contains(put.Formats, f => f.Format.Name == "ExcludeClipboardContentFromMonitorProcessing");

        var picture = PicturesTests.Sample(500, 300); // larger than what goes along with its header
        one.Copied(new Raw(Format.DibV5, Pictures.ToDibV5(picture), false), one.Copying(), 0);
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
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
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
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
        for (var i = 0; i < 12; i++) one.Copied(Text("again"), one.Copying(), 0);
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
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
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
        one.Copied(Text("mine"), one.Copying(), 0);
        foreach (var (key, code) in new[] { ("no", 6), ("give", 0) })
        {
            var paste = vps.Open("paste");
            n = await a.Next<Note>();
            Assert.Equal(("vps asks for the clipboard", true), (n.Title, n.Stays));
            Assert.Equal(["give", "ten", "no"], n.Buttons.Select(b => b.Key));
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
        await using var two = new Desktop(mac.Service!, b, new SmallDecoder());
        await pc.Pair(mac);
        await pc.Good("remove mac -y");
        var n = await b.Next<Note>();
        Assert.Equal(("This device was removed", "PC took it out of the network. Pair it again to use it.", true), (n.Title, n.Body, n.Stays));
        await b.Until(() => b.State == (false, 0));
    }

    static async Task<T> Ask<T>(Computer c, Request r) where T : Answer
    {
        await using var lines = new Lines((await c.Machine.Connect())!);
        await lines.Say(r.ToLine());
        return Assert.IsType<T>(Answer.Parse((await lines.Next())!));
    }

    static async Task<Answer.Recent> Recent(Computer c, Func<Answer.Recent, bool> right, string? search = null)
    {
        for (var t = Stopwatch.StartNew(); ; await Task.Delay(30))
        {
            var r = await Ask<Answer.Recent>(c, new Request.Recent(search));
            if (right(r)) return r;
            if (t.Elapsed > TimeSpan.FromSeconds(20)) Assert.Fail($"in Recent: {string.Join(", ", r.Clips)}");
        }
    }

    [Fact]
    public async Task What_was_copied_can_be_picked_again()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        var (a, b) = (new FakeWindows(), new FakeWindows());
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
        await using var two = new Desktop(mac.Service!, b, new SmallDecoder());
        one.Copied(Text("alone"), one.Copying(), 0);
        await a.Until(() => !a.Judged.IsEmpty);
        await pc.Pair(mac);
        await mac.Sees(1);
        Assert.Equal((true, false), ((await Recent(pc, r => !r.Alone)).Clips.Count == 0, false)); // copied before there was another device

        one.Copied(Text("first"), one.Copying(), 0);
        await b.Next<Put>();
        two.Copied(Text("https://example.com"), two.Copying(), 0);
        await a.Next<Put>();
        one.Copied(Text("hunter2", secret: true), one.Copying(), 0);
        await b.Next<Put>();
        var r = await Recent(pc, r => r.Clips.Count == 3);
        Assert.Equal([("text", true, "Mac", ""), ("url", false, "Mac", "https://example.com"), ("text", true, "Mac", "first")], r.Clips.Select(c => (c.Kind, c.Sent, c.Peer, c.Preview)));
        Assert.Equal((30, true, "Win+Alt+V", false, 0, false, false), (r.Limit, r.Hides, r.Shortcut, r.Refused, r.Undoable, r.Paused, r.Alone));
        Assert.Equal("hunter2", await File.ReadAllTextAsync(r.Clips[0].File));
        Assert.Equal(("PC", false), (await Recent(mac, r => r.Clips.Count == 3)).Clips[0] is var c ? (c.Peer, c.Sent) : default);

        // On both clipboards, at the top of both lists, and pasted here
        Assert.IsType<Answer.Ok>(await Ask<Answer.Ok>(pc, new Request.Pick(r.Clips[2].Id, true)));
        Assert.Equal("first", TextOf(await a.Next<Put>()));
        Assert.Equal(1, a.Pasted);
        Assert.Equal("first", TextOf(await b.Next<Put>()));
        Assert.Equal(["first", "", "https://example.com"], (await Recent(pc, r => r.Clips[0].Preview == "first")).Clips.Select(c => c.Preview));
        a.MayPaste = false;
        await Ask<Answer.Ok>(pc, new Request.Pick(r.Clips[2].Id, true));
        await a.Next<Put>();
        Assert.Equal("Copied", (await a.Next<Note>()).Title);
        await b.Next<Put>();
        Assert.Equal("gone", (await Ask<Answer.Failed>(pc, new Request.Pick("nothing"))).Code);

        // Lists and settings
        var link = r.Clips[1].Id;
        await Ask<Answer.Ok>(pc, new Request.Pin(link, true));
        await Ask<Answer.Ok>(pc, new Request.Forget());
        r = await Recent(pc, r => r.Clips.Count == 1);
        Assert.Equal((true, 2), (r.Clips[0].Pinned, r.Undoable));
        await Ask<Answer.Ok>(pc, new Request.Undo());
        await Recent(pc, r => r.Clips.Count == 3 && r.Undoable == 0);
        Assert.Empty((await Recent(pc, _ => true, "hunter")).Clips);
        await Ask<Answer.Ok>(pc, new Request.Keep(Hides: false));
        Assert.Equal("hunter2", Assert.Single((await Recent(pc, _ => true, "hunter")).Clips).Preview);
        await Ask<Answer.Ok>(pc, new Request.Keep(Shortcut: "Ctrl+Alt+V"));
        Assert.Equal(("Ctrl+Alt+V", true), await Recent(pc, _ => true) is var s ? (s.Shortcut, s.Refused) : default);
        await Ask<Answer.Ok>(pc, new Request.Keep(Shortcut: ""));
        Assert.Equal(("", false), (a.Shortcut, (await Recent(pc, _ => true)).Refused));
        Assert.Equal("badRequest", (await Ask<Answer.Failed>(pc, new Request.Keep(Shortcut: "V"))).Code);

        // From the command line it gets on the clipboard here, too, unless it is for one device
        await pc.Good("copy", "typed"u8.ToArray());
        Assert.Equal("typed", TextOf(await a.Next<Put>()));
        Assert.Equal("typed", TextOf(await b.Next<Put>()));
        await pc.Good("copy --to mac", "for the Mac"u8.ToArray());
        Assert.Equal("for the Mac", TextOf(await b.Next<Put>()));
        Assert.Empty(a.Seen);

        // Paused nothing is kept
        one.Pause(true);
        await a.Until(() => a.State.Paused);
        one.Copied(Text("in the pause"), one.Copying(), 0);
        await pc.Good("copy", "x"u8.ToArray());
        Assert.Equal("x", TextOf(await a.Next<Put>())); // only here
        Assert.Equal(5, (await pc.Do("copy --to mac", "x"u8.ToArray())).Code);
        Assert.DoesNotContain((await Recent(pc, r => r.Paused)).Clips, c => c.Preview == "in the pause");
    }

    /// <summary>A picture takes a while to read. Meanwhile somebody copies something else.</summary>
    [Fact]
    public async Task The_last_copy_wins_whatever_takes_longer()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        var (a, b) = (new FakeWindows { Changes = 1 }, new FakeWindows());
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
        await using var two = new Desktop(mac.Service!, b, new SmallDecoder());
        await pc.Pair(mac);
        await mac.Sees(1);
        // Copied here, but not read yet, when something comes from the Mac: that one is newer
        var slow = one.Copying();
        await Task.Delay(50); // not in the same millisecond
        two.Copied(Text("from the Mac"), two.Copying(), 0);
        var put = await a.Next<Put>();
        Assert.Equal(("from the Mac", 1L), (TextOf(put), put.After));
        one.Copied(Text("a big picture"), slow, 1);
        await Recent(pc, r => r.Clips.Count == 2);
        await Task.Delay(300);
        Assert.Equal("from the Mac", (await mac.Node.CurrentAsync())!.Text);
        // It came, and at once something was copied here: older than that change, whatever it is
        a.Changes = 2;
        var echo = one.Copying();
        one.Failed(echo);
        Assert.Equal("from the Mac", (await pc.Node.CurrentAsync())!.Text);
    }

    [Fact]
    public async Task A_folder_goes_as_a_zip_and_the_list_remembers()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        await pc.Pair(mac);
        var folder = Directory.CreateDirectory(Path.Combine(pc.Folder, "Отчёты")).FullName;
        await File.WriteAllTextAsync(Path.Combine(folder, "1.txt"), "one");
        Assert.Contains("Отчёты.zip: sent", (await pc.Do($"send {folder} --to mac")).Said);
        using (var zip = System.IO.Compression.ZipFile.OpenRead(Path.Combine(mac.Received, "Отчёты.zip"))) Assert.Equal("Отчёты/1.txt", Assert.Single(zip.Entries).FullName);
        for (var i = 0; (await Ask<Answer.Files>(pc, new Request.FindFiles())).All[0].State != "done"; i++) { Assert.True(i < 100); await Task.Delay(20); }
        var sent = Assert.Single((await Ask<Answer.Files>(pc, new Request.FindFiles())).All);
        Assert.Equal(("Отчёты.zip", "Mac", "done", folder, true), (sent.Name, sent.PeerName, sent.State, sent.Path, sent.Sending));
        for (var i = 0; Directory.GetFiles(Path.Combine(pc.Folder, "outgoing")).Length > 0; i++) { Assert.True(i < 100); await Task.Delay(20); }
        await mac.Stop();
        await mac.Run();
        Assert.Equal(("PC", "done", false), Assert.Single((await Ask<Answer.Files>(mac, new Request.FindFiles())).All) is var got ? (got.PeerName, got.State, got.Sending) : default);
        await Ask<Answer.Ok>(mac, new Request.ForgetFiles());
        Assert.Empty((await Ask<Answer.Files>(mac, new Request.FindFiles())).All);
    }

    [Fact]
    public async Task A_server_may_ask_for_ten_minutes()
    {
        await using var pc = await Computer.Start("PC");
        await using var vps = await Computer.Start("vps", headless: true);
        var a = new FakeWindows();
        await using var one = new Desktop(pc.Service!, a, new SmallDecoder());
        await pc.Pair(vps);
        one.Copied(Text("mine"), one.Copying(), 0);
        await a.Until(() => !a.Judged.IsEmpty);
        // Swept away is no
        var paste = vps.Open("paste");
        one.Pressed((await a.Next<Note>()).Id, Toast.Dismissed);
        Assert.Equal(6, await paste.Code);
        paste = vps.Open("paste");
        one.Pressed((await a.Next<Note>()).Id, "ten");
        Assert.Equal(0, await paste.Code);
        Assert.Equal("mine", await vps.Good("paste"));
        Assert.Empty(a.Seen);
        // What it offers and somebody takes goes on like any other copy
        await vps.Good("copy --to pc", "from the server"u8.ToArray());
        one.Pressed((await a.Next<Note>()).Id, "take");
        Assert.Equal("from the server", TextOf(await a.Next<Put>()));
        Assert.True((await Recent(pc, r => r.Clips[0].Preview == "from the server")).Clips[0].Sent);
        Assert.Empty((await Recent(vps, _ => true)).Clips); // a server keeps nothing
    }
}
