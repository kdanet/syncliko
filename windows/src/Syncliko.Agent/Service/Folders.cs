using System.IO.Compression;

namespace Syncliko.Agent;

/// <summary>Folders travel as one zip.</summary>
static class Folders
{
    /// <summary>How the zip is called.</summary>
    public static string NameOf(string folder) => (Path.GetFileName(Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder))) is { Length: > 0 } name ? name : "folder") + ".zip";

    /// <summary>Packs the folder with everything in it. Links inside are left out: they may lead anywhere, also back to the folder itself.</summary>
    /// <exception cref="IOException"/>
    /// <exception cref="UnauthorizedAccessException"/>
    public static void Zip(string folder, string to, CancellationToken stop)
    {
        using var file = new FileStream(to, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        using var zip = new ZipArchive(file, ZipArchiveMode.Create);
        var root = new DirectoryInfo(folder);
        // One link the user has chosen on purpose.
        if (root.ResolveLinkTarget(returnFinalTarget: true) is DirectoryInfo real) root = real;
        Add(root, NameOf(folder)[..^4] + "/");

        void Add(DirectoryInfo from, string path)
        {
            var isEmpty = true;
            foreach (var i in from.EnumerateFileSystemInfos())
            {
                stop.ThrowIfCancellationRequested();
                // Not by the attribute: files that OneDrive keeps in the cloud have it, too.
                if (i.LinkTarget is not null) continue;
                isEmpty = false;
                if (i is DirectoryInfo d) { Add(d, path + d.Name + "/"); continue; }
                var e = zip.CreateEntry(path + i.Name, CompressionLevel.Fastest);
                // A zip knows no years before 1980.
                e.LastWriteTime = i.LastWriteTime is { Year: >= 1980 and < 2107 } t ? t : new DateTime(1980, 1, 1);
                using var read = new FileStream(i.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                using var write = e.Open();
                var buffer = new byte[1 << 17];
                for (int n; (n = read.Read(buffer)) > 0;) { stop.ThrowIfCancellationRequested(); write.Write(buffer, 0, n); }
            }
            if (isEmpty) zip.CreateEntry(path);
        }
    }
}
