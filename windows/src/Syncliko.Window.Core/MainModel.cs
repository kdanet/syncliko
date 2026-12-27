using System.Collections.ObjectModel;

namespace Syncliko.Client;

public enum Shown { Starting, Stopped, Empty, List }

/// <summary>The main page: your devices and files on their way. Lives on the window's thread.</summary>
public sealed class MainModel(AgentClient agent, IUi ui) : Observable
{
    const int MostFiles = 20;

    Shown _shown = Shown.Starting;
    bool _paused, _noticeOpen, _noticeIsError;
    string _thisDevice = "", _stopped = "", _notice = "";
    int _notices;
    TaskCompletionSource _again = new();

    /// <summary>Shorter in tests.</summary>
    internal TimeSpan Second { get; init; } = TimeSpan.FromSeconds(1);
    internal IUi Ui => ui;
    static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public ObservableCollection<DeviceRow> Devices { get; } = [];
    public ObservableCollection<DeviceRow> Orphans { get; } = [];
    public ObservableCollection<FileRow> Files { get; } = [];

    public Shown Shown
    {
        get => _shown;
        private set { if (Set(ref _shown, value)) { Raise(nameof(IsStarting)); Raise(nameof(IsStopped)); Raise(nameof(IsEmpty)); Raise(nameof(IsList)); Raise(nameof(IsRunning)); Raise(nameof(ShowsPaused)); } }
    }
    public bool IsStarting => Shown == Shown.Starting;
    public bool IsStopped => Shown == Shown.Stopped;
    public bool IsEmpty => Shown == Shown.Empty;
    public bool IsList => Shown == Shown.List;
    public bool IsRunning => IsEmpty || IsList;
    public bool ShowsPaused => IsList && Paused;
    public bool HasDevices => Devices.Count > 0;
    public bool HasOrphans => Orphans.Count > 0;
    public bool HasFiles => Files.Count > 0;
    /// <summary>One can go by itself.</summary>
    public bool CanClear => Files.Count(f => f.IsOver) > 1;

    public bool Paused { get => _paused; private set { _paused = value; Raise(); Raise(nameof(ShowsPaused)); } } // raised even if unchanged: the button has flipped already
    public string ThisDevice { get => _thisDevice; private set => Set(ref _thisDevice, value); }
    public string Stopped { get => _stopped; private set => Set(ref _stopped, value); }

    /// <summary>One line that comes by itself. Errors wait until they are closed.</summary>
    public string Notice { get => _notice; private set => Set(ref _notice, value); }
    public bool NoticeOpen { get => _noticeOpen; set => Set(ref _noticeOpen, value); }
    public bool NoticeIsError { get => _noticeIsError; private set => Set(ref _noticeIsError, value); }

    public async void Say(string text, bool error = false)
    {
        var mine = ++_notices;
        NoticeOpen = false; // opening it again makes Narrator read it
        (Notice, NoticeIsError, NoticeOpen) = (text, error, true);
        if (error) return;
        await Task.Delay(Second * 8);
        if (mine == _notices) NoticeOpen = false;
    }

    /// <summary>
    /// Follows the agent for as long as the window lives, over its restarts too. Starts it once; when it stops later, somebody wanted
    /// that, and only "Try again" brings it back.
    /// </summary>
    public async Task Follow(CancellationToken cancel = default)
    {
        var start = true;
        while (!cancel.IsCancellationRequested)
        {
            await using (var talk = await agent.Talk(Request.Watch(), start, cancel))
            {
                using var _ = cancel.Register(() => { var closing = talk.DisposeAsync(); });
                while (await talk.Next() is { } e) await Take(e);
            }
            if (cancel.IsCancellationRequested) return;
            if (!IsStopped) Stop(Texts.AgentStopped);
            await Task.WhenAny(_again.Task, Task.Delay(Second * 2, cancel));
            start = _again.Task.IsCompleted;
            if (start) (_again, Shown) = (new TaskCompletionSource(), Shown.Starting);
        }
    }

    public void TryAgain() => _again.TrySetResult();

    async Task Take(Answer e)
    {
        switch (e)
        {
            case Failed f: if (!(IsStopped && f.Message == Texts.AgentStopped)) Stop(f.Message); break;
            case Transfer t: Take(t); break;
            case Notice n: Say(Texts.Say(n.Message)); break;
            case Copied or RecentChanged: break;
            case Fine: await RefreshFiles(); await Refresh(); break;
            default: await Refresh(); break; // the first answer, too: by now nothing gets lost
        }
    }

    void Stop(string why) { Stopped = Texts.Say(why); Shown = Shown.Stopped; }

    /// <summary>What came or went before the window opened.</summary>
    async Task RefreshFiles()
    {
        if (await agent.Ask(Request.Files()) is not FileList l) return;
        Sync(Files, l.All, (r, f) => r.Id == f.Id, f => new FileRow(this, f.Id), (r, f) => r.Update(f));
        Raise(nameof(HasFiles));
        Raise(nameof(CanClear));
    }

    /// <summary>Takes a file that is through off the list. It stays where it is.</summary>
    internal async Task Forget(FileRow f) { if (await Tell(Request.ForgetFiles(f.Id))) await RefreshFiles(); }
    public async void ClearFiles() { if (await Tell(Request.ForgetFiles())) await RefreshFiles(); }

    void Take(Transfer t)
    {
        var row = Files.FirstOrDefault(f => f.Id == t.Id);
        if (row is null) Files.Insert(0, row = new FileRow(this, t.Id));
        row.Update(t);
        while (Files.Count > MostFiles && Files.LastOrDefault(f => f.IsOver) is { } old) Files.Remove(old);
        Raise(nameof(HasFiles));
        Raise(nameof(CanClear));
        Arrange();
    }

    public async Task Refresh()
    {
        switch (await agent.Ask(Request.Status()))
        {
            case Status s: Show(s); break;
            case Failed f: Stop(f.Message); break;
        }
    }

    void Show(Status s)
    {
        ThisDevice = Texts.ThisDevice(s.Name);
        Paused = s.Paused;
        Sync(Devices, s.Devices, (r, d) => r.Key == d.Key, d => new DeviceRow(this, d.Key), (r, d) => r.Update(d, false, Now));
        Sync(Orphans, s.Orphans, (r, d) => r.Key == d.Key, d => new DeviceRow(this, d.Key), (r, d) => r.Update(d, true, Now));
        _unaware = [.. s.Devices.Where(d => !d.Informed && !d.Limited).Select(d => d.Name)];
        Raise(nameof(HasDevices));
        Raise(nameof(HasOrphans));
        Shown = Shown.List;
        Arrange();
    }

    /// <summary>Those that haven't heard of the last change.</summary>
    IReadOnlyList<string> _unaware = [];

    void Arrange() { if (IsRunning) Shown = HasDevices || HasOrphans || HasFiles ? Shown.List : Shown.Empty; }

    /// <summary>"5 min ago" grows old by itself.</summary>
    public void Tick() { foreach (var d in Devices) d.Tick(Now); }

    /// <summary>Asks the agent for something and shows what came of it. False if it refused.</summary>
    internal async Task<bool> Tell(Request r)
    {
        var a = await agent.Ask(r);
        if (a is Failed f) Say(Texts.Say(f.Message), true);
        await Refresh();
        return a is not Failed;
    }

    public async void TogglePause() => await Tell(Request.Pause(!Paused));

    /// <summary>One after the other, as they were chosen.</summary>
    public async Task Send(DeviceRow to, IReadOnlyList<string> files) { foreach (var f in files) if (!await Tell(Request.Send(f, to.Key))) break; }

    internal async Task Adopt(DeviceRow d) { if (await ui.Verify(Texts.VerifyPair)) await Tell(Request.Adopt(d.Key)); }

    /// <summary>Sold and stolen are different things: what a stolen device had added is suspect.</summary>
    internal async Task Remove(DeviceRow d)
    {
        var name = d.Name;
        var how = await ui.AskRemoval(name);
        if (how == Removal.Cancel) return;
        var keys = new List<string> { d.Key };
        if (how == Removal.Lost)
        {
            // What came through the lost one, or through something that did, has to be ticked by hand.
            var suspects = new HashSet<string> { name };
            while (Devices.FirstOrDefault(o => o.AddedBy is { } by && suspects.Contains(by) && !suspects.Contains(o.Name)) is { } next) suspects.Add(next.Name);
            var others = Devices.Where(o => o.Key != d.Key).Select(o => new MineRow(o.Key, o.Name, o.AddedBy is { } by ? Texts.AddedBy(by) : "", o.AddedBy is null || !suspects.Contains(o.AddedBy))).ToList();
            if (others.Count > 0 && !await ui.AskMine(others)) return;
            keys.AddRange(others.Where(o => !o.IsMine).Select(o => o.Key));
        }
        if (!await ui.Verify(Texts.VerifyRemove)) return;
        if (await agent.Ask(Request.Remove(keys)) is Failed f) { Say(Texts.Say(f.Message), true); return; }
        await Task.Delay(Second); // for the connected ones to hear of it
        await Refresh();
        Say(_unaware.Count == 0 ? Texts.RemovedAllKnow : Texts.RemovedNotYet(_unaware));
    }

    public async Task<bool> Leave() => await ui.Confirm(Texts.LeaveTitle, Texts.LeaveBody, Texts.LeaveButton) && await Tell(Request.Leave());
    public async Task<bool> StartOver() => await ui.Confirm(Texts.StartOverTitle, Texts.StartOverBody, Texts.StartOverButton) && await Tell(Request.StartOver());
}
