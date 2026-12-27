using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace Syncliko.Client;

/// <summary>What the models need from the window.</summary>
public interface IUi
{
    /// <summary>A question whose answer can't be taken back.</summary>
    Task<bool> Confirm(string title, string body, string button);
    Task<Removal> AskRemoval(string device);
    /// <summary>Lets the user tick their own devices; false if they cancel.</summary>
    Task<bool> AskMine(IReadOnlyList<MineRow> rows);
    Task<IReadOnlyList<string>> PickFiles(string device);
    /// <summary>Null if they cancel.</summary>
    Task<string?> PickFolder(string device);
    /// <summary>Windows Hello or the PIN. True, too, on a computer without them.</summary>
    Task<bool> Verify(string reason);
    void ShowInFolder(string path);
    /// <summary>In the browser.</summary>
    void OpenPage(Uri page);
    /// <summary>Copies a text that no clipboard list may keep and no other device may get.</summary>
    void CopySecret(string text);
}

public enum Removal { Cancel, Sold, Lost }

/// <summary>Whether Windows starts the agent when the user signs in.</summary>
public interface IAutostart
{
    bool IsOn { get; }
    /// <summary>False if Windows refuses.</summary>
    bool Set(bool on);
}

public abstract class Observable : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected void Raise([CallerMemberName] string name = "") => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    protected bool Set<T>(ref T field, T value, [CallerMemberName] string name = "")
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        Raise(name);
        return true;
    }

    /// <summary>Brings a list up to date without building it anew: focus and scrolling stay where they are.</summary>
    protected static void Sync<TRow, TInfo>(ObservableCollection<TRow> rows, IReadOnlyList<TInfo> now, Func<TRow, TInfo, bool> same, Func<TInfo, TRow> make, Action<TRow, TInfo> update)
    {
        for (var i = rows.Count - 1; i >= 0; i--) if (!now.Any(n => same(rows[i], n))) rows.RemoveAt(i);
        for (var i = 0; i < now.Count; i++)
        {
            var at = i;
            while (at < rows.Count && !same(rows[at], now[i])) at++;
            if (at == rows.Count) rows.Insert(i, make(now[i]));
            else if (at != i) rows.Move(at, i);
            update(rows[i], now[i]);
        }
    }
}

/// <summary>A device in the list, or one that dropped out.</summary>
public sealed class DeviceRow(MainModel main, string key) : Observable
{
    DeviceInfo _info = new() { Key = key, Name = "" };
    string _note = "";

    public string Key => key;
    public string Name => _info.Name;
    /// <summary>State, or for an orphan who had added it.</summary>
    public string Note => _note;
    public string? AddedBy => _info.AddedBy;
    public bool IsOn => _info.On;
    public bool IsConnected => _info.On && _info.State is "connected" or "overlay";
    /// <summary>In Segoe Fluent Icons: a server, a phone or a computer.</summary>
    public string Glyph => _info.Limited ? "\uE968" : _info.Os is "android" or "ios" ? "\uE8EA" : "\uE7F8";
    public string SwitchText => _info.On ? Texts.StopSharing : Texts.ShareAgain;
    public string MoreName => Texts.MoreFor(Name);
    public string MineName => Texts.ItsMineName(Name);

    internal void Update(DeviceInfo info, bool orphan, long now)
    {
        var note = orphan ? info.AddedBy is { } by ? Texts.AddedBy(by) : "" : State(info, now);
        if (info == _info && note == _note) return;
        (_info, _note) = (info, note);
        Raise(""); // everything
    }

    internal void Tick(long now) => Update(_info, false, now);

    static string State(DeviceInfo d, long now)
    {
        var state = d.State switch
        {
            "connected" => Texts.Connected,
            "overlay" => Texts.Overlay,
            "paused" => Texts.PausedThere,
            "off" => Texts.OffHere,
            _ => Texts.Ago(d.Seen, now),
        };
        return d.Limited ? $"{state} · {Texts.LimitedNote}" : state;
    }

    public async void SendFiles() => await main.Send(this, await main.Ui.PickFiles(Name));
    public async void SendFolder() { if (await main.Ui.PickFolder(Name) is { } folder) await main.Send(this, [folder]); }
    public async void Switch() => await main.Tell(Request.Switch(key, !IsOn));
    public async void Remove() => await main.Remove(this);
    public async void Adopt() => await main.Adopt(this);
}

/// <summary>One of the devices that may have been added by a thief.</summary>
public sealed class MineRow(string key, string name, string note, bool mine) : Observable
{
    bool _mine = mine;

    public string Key => key;
    public string Name => name;
    public string Note => note;
    public bool IsMine { get => _mine; set => Set(ref _mine, value); }
}

public sealed class FileRow(MainModel main, string id) : Observable
{
    Transfer _file = new(id, "", "waiting");

    public string Id => id;
    public string Name => _file.Name;
    /// <summary>An arrow up or down.</summary>
    public string Glyph => _file.Sending ? "\uE898" : "\uE896";
    public string Note => _file.State switch
    {
        "done" => _file.Sending ? Texts.SentTo(_file.PeerName) : Texts.ReceivedFrom(_file.PeerName),
        "preparing" => Texts.FilePreparing,
        "failed" => Texts.FileFailed(Texts.Why(_file.Error)),
        "asking" => Texts.FileAsking,
        "waiting" => Texts.FileWaiting(_file.PeerName),
        _ => HasSize ? $"{Percent:0} %" : Texts.Size(_file.Bytes),
    };
    public double Percent => HasSize ? Math.Min(100, Math.Floor(_file.Bytes * 100.0 / _file.Size!.Value)) : 0;
    bool HasSize => _file.Size > 0;
    public bool IsMoving => _file.State == "moving";
    public bool IsEndUnknown => IsMoving && !HasSize;
    public bool CanAccept => _file.State == "asking";
    public bool CanCancel => !IsOver;
    /// <summary>Something that didn't get there.</summary>
    public bool CanSendAgain => _file is { State: "failed", Sending: true, Path: not null };
    public bool CanShow => _file is { State: "done", Path: not null };
    public bool IsOver => _file.State is "done" or "failed";

    internal void Update(Transfer f)
    {
        if (f == _file) return;
        _file = f;
        Raise("");
    }

    public async void Accept() => await main.Tell(Request.AllowFile(id));
    public async void Cancel() => await main.Tell(Request.CancelFile(id));
    /// <summary>Takes the place of this one in the list.</summary>
    public async void SendAgain() { if (_file.Path is { } p && await main.Tell(Request.Send(p, _file.Peer))) await main.Forget(this); }
    public async void Remove() => await main.Forget(this);
    public void Show() { if (_file.Path is { } p) main.Ui.ShowInFolder(p); }
}
