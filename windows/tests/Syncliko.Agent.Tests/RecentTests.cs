using System.IO.Compression;
using System.Text;
using Syncliko.Network;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>The same as in linux/crates/cli/src/recent.rs, then the lists of files and folders.</summary>
public sealed class RecentTests : IDisposable
{
    readonly string _folder = Directory.CreateTempSubdirectory("syncliko-recent-").FullName;
    long _now;

    public void Dispose() => Directory.Delete(_folder, recursive: true);

    string Index => Path.Combine(_folder, "recent", "index.json");
    Recent Open() => new(_folder, () => _now);
    static void Text(Recent r, string t, long at) => r.Add(Clip.OfText(t), at, true, null);
    static string[] Shown(Recent r) => [.. r.All.Select(e => e.Preview)];
    static string Id(Recent r, string t) => r.All.Single(e => e.Preview == t).Id;
    int Stored => Directory.GetFiles(Path.Combine(_folder, "recent")).Length;

    [Fact]
    public void Keeps_the_newest_and_the_pinned()
    {
        var r = Open();
        for (var i = 0; i < 35; i++) Text(r, $"clip {i}", i);
        Assert.Equal((30, "clip 34", "clip 5"), (r.All.Count, Shown(r)[0], Shown(r)[29]));
        // The oldest one, pinned, outlives the others
        var oldest = Id(r, "clip 5");
        r.Pin(oldest, true);
        Text(r, "clip 35", 35);
        Assert.Equal((31, "clip 5", "clip 6"), (r.All.Count, Shown(r)[0], Shown(r)[30]));
        // Copied again it moves up and stays pinned; an older copy of the same changes nothing
        r.Add(Clip.OfText("clip 5"), 40, false, "Pixel");
        Text(r, "clip 5", 3);
        var e = r.All.Single(e => e.Id == oldest);
        Assert.Equal((40L, true, false, "Pixel"), (e.At, e.Pinned, e.Sent, e.Peer));
        // All of it is there after a restart, and nothing else in the folder
        File.WriteAllText(Path.Combine(_folder, "recent", "stray"), "x");
        var again = Open();
        Assert.Equal(r.All, again.All);
        Assert.Equal(32, Stored);
        Assert.Equal("clip 5"u8.ToArray(), again.Read(oldest)!.Value.Content);
    }

    [Fact]
    public void Brings_back_what_was_removed()
    {
        var r = Open();
        foreach (var (t, i) in new[] { "a", "b", "c" }.Select((t, i) => (t, i))) Text(r, t, i);
        var b = Id(r, "b");
        r.Forget([b]);
        Assert.Equal(["c", "a"], Shown(r));
        // One after the other adds up
        r.Forget([Id(r, "a")]);
        Assert.Equal(2, r.Removed);
        r.Undo();
        Assert.Equal(["c", "b", "a"], Shown(r));
        Assert.Equal(0, r.Removed);
        Assert.NotNull(r.Read(b));
        r.Pin(b, true);
        r.Forget([]);
        Assert.Equal(["b"], Shown(r));
        r.Undo();
        r.Change(0, null, null);
        Assert.Equal((1, 0), (r.All.Count, r.Limit));
        Text(r, "not kept", 9);
        Assert.Single(r.All);
        r.Undo();
        Assert.Equal((3, 30), (r.All.Count, r.Limit));
        // Too late
        r.Forget([]);
        _now += Recent.Undoable;
        Assert.Equal(0, r.Removed);
        Assert.True(r.Expire());
        Assert.False(r.Expire());
        r.Undo();
        Assert.Single(r.All);
        Assert.Equal(2, Stored);
    }

    [Fact]
    public void Finds_words_anywhere()
    {
        var r = Open();
        var hay = string.Concat(Enumerable.Repeat("сено ", 5_000));
        Text(r, "Ёлка и Café", 1);
        Text(r, $"{hay} начало\nконца ИГЛА\tв стоге {hay}", 2);
        r.Add(Clip.OfText("игла секрет", secret: true), 3, false, "Pixel");
        r.Add(Clip.OfImage("image/png", Encoding.UTF8.GetBytes("игла")), 4, false, "Pixel");
        Assert.Single(r.Search("елка"));
        Assert.Single(r.Search(" CAFE "));
        Assert.StartsWith("…сено начало конца ИГЛА в стоге сено", Assert.Single(r.Search("игла")).Excerpt);
        Assert.Single(r.Search("начало  конца")); // across the end of a line
        Assert.Single(r.Search("pixel")); // not the secret
        r.Change(null, false, null);
        Assert.Equal(2, r.Search("игла").Count);
        Assert.Empty(r.Search("нет такого"));
        Assert.Equal(4, r.Search("  ").Count);
        // At the end of the preview, where nobody would see it
        Text(r, new string('a', 100) + " иголка", 5);
        Assert.EndsWith("a иголка", Assert.Single(r.Search("иголка")).Excerpt);
        Text(r, "👋🏽 " + string.Concat(Enumerable.Repeat("👋", 500)) + " ку", 6);
        Assert.EndsWith("👋 ку", Assert.Single(r.Search("ку")).Excerpt);
    }

    [Fact]
    public void Private_and_careful()
    {
        var r = Open();
        Text(r, "x\n\n  y\tz", 1);
        Assert.Equal(["x y z"], Shown(r));
        if (!OperatingSystem.IsWindows()) Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(Index));
        // A changed file isn't pasted, a name that isn't one of ours isn't opened
        var e = r.All[0];
        File.WriteAllText(r.FileOf(e), "changed!");
        Assert.Null(r.Read(e.Id));
        File.WriteAllText(Index, """{"limit":30,"clips":[{"id":"../state.json","kind":"text","mime":"","size":1,"at":1,"sent":true}]}""");
        Assert.Empty(Open().All);
        File.WriteAllText(Index, "{");
        Assert.Equal((30, true, Recent.DefaultShortcut), Open() is var n ? (n.Limit, n.Hides, n.Shortcut) : default);
        Assert.NotNull(Client.Shortcut.Parse(Recent.DefaultShortcut));
    }

    [Fact]
    public void The_last_files()
    {
        static FileItem F(string id, string state) => new() { Id = id, Peer = "k", Name = id, State = state };
        var l = new FileList(_folder);
        l.Put(F("moving", "moving"));
        for (var i = 0; i < 30; i++) l.Put(F($"{i}", "done"));
        Assert.Equal(20, l.All.Count);
        Assert.Equal("29", l.All[0].Id);
        Assert.Contains(l.All, f => f.Id == "moving");
        // After a restart what was on its way isn't any more
        l = new FileList(_folder);
        Assert.Equal(("failed", "interrupted"), l.All.Single(f => f.Id == "moving") is var m ? (m.State, m.Error) : default);
        l.Put(F("asking", "asking"));
        l.Forget(["29", "asking"]);
        Assert.Equal("28", l.All[1].Id);
        l.Forget([]);
        Assert.Equal(["asking"], l.All.Select(f => f.Id));
    }

    [Fact]
    public void A_folder_as_a_zip()
    {
        var folder = Path.Combine(_folder, "Мои файлы");
        Directory.CreateDirectory(Path.Combine(folder, "sub", "empty"));
        File.WriteAllText(Path.Combine(folder, "a.txt"), "a");
        File.WriteAllText(Path.Combine(folder, "sub", "б.txt"), "b");
        File.SetLastWriteTime(Path.Combine(folder, "a.txt"), new DateTime(1971, 1, 1));
        var secret = Path.Combine(_folder, "secret.txt");
        File.WriteAllText(secret, "not in there");
        if (!OperatingSystem.IsWindows())
        {
            File.CreateSymbolicLink(Path.Combine(folder, "link.txt"), secret);
            Directory.CreateSymbolicLink(Path.Combine(folder, "loop"), folder);
        }
        Assert.Equal("Мои файлы.zip", Folders.NameOf(folder + Path.DirectorySeparatorChar));
        var zip = Path.Combine(_folder, "x.zip");
        Folders.Zip(folder, zip, default);
        using var z = ZipFile.OpenRead(zip);
        Assert.Equal(["Мои файлы/a.txt", "Мои файлы/sub/empty/", "Мои файлы/sub/б.txt"], z.Entries.Select(e => e.FullName).Order(StringComparer.Ordinal));
        using var stop = new CancellationTokenSource();
        stop.Cancel();
        Assert.Throws<OperationCanceledException>(() => Folders.Zip(folder, Path.Combine(_folder, "y.zip"), stop.Token));
    }
}
