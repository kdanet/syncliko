using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Syncliko.Client;

/// <summary>What is remembered about updates, for the window and the agent alike.</summary>
public interface IUpdateMemory
{
    bool Automatic { get; set; }
    /// <summary>When GitHub answered last.</summary>
    DateTimeOffset? Checked { get; set; }
    string? Available { get; set; }
    /// <summary>The version there was a notification about: one is enough.</summary>
    string? Told { get; set; }
}

/// <summary>Looks for a newer Syncliko among the releases on GitHub. The request says nothing but the version that asks. Nothing is downloaded or installed:
/// the user gets the page of the release. The same as linux/crates/cli/src/updates.rs.</summary>
/// <param name="asset">What a release has to have. There are releases for other systems only.</param>
/// <param name="fetch">The list of releases, as GitHub sends it.</param>
public sealed partial class Updates(IUpdateMemory memory, string version, string asset, Func<CancellationToken, Task<byte[]>> fetch)
{
    const string Repository = "kdanet/syncliko";
    /// <summary>The installer for this computer.</summary>
    public static string Asset => System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture == System.Runtime.InteropServices.Architecture.Arm64 ? "Syncliko-arm64.exe" : "Syncliko-x64.exe";
    static readonly TimeSpan Day = TimeSpan.FromDays(1), Patience = TimeSpan.FromHours(4);
    DateTimeOffset _tried;

    public IUpdateMemory Memory => memory;
    public string Version => version;
    /// <summary>Remembered, so that it needs no new question after a restart. Gone once it is installed.</summary>
    public string? Available => memory.Available is { } v && IsNewer(v, version) ? v : null;
    public Uri Page => PageOf(Available ?? version);

    /// <summary>False if GitHub couldn't be reached.</summary>
    public async Task<bool> Check(CancellationToken cancel = default)
    {
        _tried = DateTimeOffset.UtcNow;
        try
        {
            memory.Available = Newest(await fetch(cancel).ConfigureAwait(false), version, asset);
            memory.Checked = DateTimeOffset.UtcNow;
            return true;
        }
        catch (Exception e) when (e is HttpRequestException or IOException or JsonException or OperationCanceledException && !cancel.IsCancellationRequested) { return false; }
    }

    /// <summary>At most once a day, or some hours after a failure.</summary>
    public bool IsDue(DateTimeOffset now) => memory.Automatic && !(memory.Checked is { } c && c <= now && now - c < Day) && !(_tried <= now && now - _tried < Patience); // the clock may have been wrong then

    /// <summary>For as long as the agent runs: tells about each new version once.</summary>
    public async Task Watch(Action<string> tell, CancellationToken cancel)
    {
        try
        {
            // Not while everything starts.
            for (var wait = TimeSpan.FromSeconds(20); ; wait = TimeSpan.FromHours(1))
            {
                await Task.Delay(wait, cancel).ConfigureAwait(false);
                if (IsDue(DateTimeOffset.UtcNow)) await Check(cancel).ConfigureAwait(false);
                if (!memory.Automatic || Available is not { } v || v == memory.Told) continue;
                memory.Told = v;
                tell(v);
            }
        }
        catch (OperationCanceledException) { }
    }

    public static Uri PageOf(string version) => new($"https://github.com/{Repository}/releases/tag/v{version}");

    /// <summary>Asks GitHub.</summary>
    public static Func<CancellationToken, Task<byte[]>> GitHub(string version) => async cancel =>
    {
        using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(20), MaxResponseContentBufferSize = 8 << 20 };
        http.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("Syncliko", version));
        http.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("(Windows)"));
        http.DefaultRequestHeaders.Accept.Add(new MediaTypeWithQualityHeaderValue("application/vnd.github+json"));
        return await http.GetByteArrayAsync($"https://api.github.com/repos/{Repository}/releases?per_page=30", cancel).ConfigureAwait(false);
    };

    /// <summary>The newest release for us, if it is newer than this one. Only who has a beta hears of betas.</summary>
    internal static string? Newest(byte[] releases, string version, string asset)
    {
        using var all = JsonDocument.Parse(releases);
        if (all.RootElement.ValueKind != JsonValueKind.Array) throw new JsonException("not a list of releases");
        string? newest = null;
        foreach (var r in all.RootElement.EnumerateArray())
        {
            if (Is(r, "draft") || Text(r, "tag_name") is not ['v', .. var v] || Parts(v) is not { } p) continue;
            if ((p.Beta is not null || Is(r, "prerelease")) && Parts(version)?.Beta is null) continue;
            if (!r.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array || !assets.EnumerateArray().Any(a => Text(a, "name") == asset)) continue;
            if (IsNewer(v, newest ?? version)) newest = v;
        }
        return newest;
    }

    static bool Is(JsonElement e, string name) => e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;
    static string? Text(JsonElement e, string name) => e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    /// <summary>1.2.3, or 1.2.3-beta.4 for what comes before it. Nothing else is a version, so nothing else gets into an address.</summary>
    [GeneratedRegex(@"^(\d{1,6})\.(\d{1,6})\.(\d{1,6})(?:-beta\.(\d{1,6}))?\z", RegexOptions.CultureInvariant | RegexOptions.ECMAScript)]
    private static partial Regex Pattern { get; }

    static (int Major, int Minor, int Patch, int? Beta)? Parts(string version)
    {
        if (Pattern.Match(version) is not { Success: true } m) return null;
        int Number(int i) => int.Parse(m.Groups[i].ValueSpan, System.Globalization.CultureInfo.InvariantCulture);
        return (Number(1), Number(2), Number(3), m.Groups[4].Success ? Number(4) : null);
    }

    internal static bool IsNewer(string a, string than)
    {
        if (Parts(a) is not { } x || Parts(than) is not { } y) return false;
        return (x.Major, x.Minor, x.Patch, x.Beta ?? int.MaxValue).CompareTo((y.Major, y.Minor, y.Patch, y.Beta ?? int.MaxValue)) > 0;
    }
}
