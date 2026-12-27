using System.Collections.ObjectModel;

namespace Syncliko.Client;

public enum Step { Ways, Invite, Nearby, Busy, Code, Compare, Finished, Failed }

/// <summary>"Add a device": show a code, paste an invite, or pick a computer nearby. Then compare the digits.</summary>
public sealed class PairModel(AgentClient agent, IUi ui) : Observable
{
    Step _step = Step.Ways;
    Conversation? _talk;
    string _title = "", _body = "", _digits = "", _code = "", _url = "", _invite = "", _copy = Texts.CopyInvite, _device = "";
    int _codeSize;
    /// <summary>Which attempt is on: an older one that wakes up late has nothing to say.</summary>
    int _run;

    internal TimeSpan Second { get; init; } = TimeSpan.FromSeconds(1);

    public Step Step
    {
        get => _step;
        private set { if (Set(ref _step, value)) foreach (var n in new[] { nameof(IsWays), nameof(IsInvite), nameof(IsNearby), nameof(IsBusy), nameof(IsCode), nameof(IsCompare), nameof(IsFinished), nameof(IsFailed) }) Raise(n); }
    }
    public bool IsWays => Step == Step.Ways;
    public bool IsInvite => Step == Step.Invite;
    public bool IsNearby => Step == Step.Nearby;
    public bool IsBusy => Step == Step.Busy;
    public bool IsCode => Step == Step.Code;
    public bool IsCompare => Step == Step.Compare;
    public bool IsFinished => Step == Step.Finished;
    public bool IsFailed => Step == Step.Failed;

    public string Title { get => _title; private set => Set(ref _title, value); }
    public string Body { get => _body; private set => Set(ref _body, value); }
    public string Digits { get => _digits; private set { if (Set(ref _digits, value)) Raise(nameof(SpokenDigits)); } }
    /// <summary>Narrator would read a number otherwise.</summary>
    public string SpokenDigits => string.Join(' ', Digits.Where(char.IsAsciiDigit));
    /// <summary>The QR code as path data; empty if the invite is too long for one.</summary>
    public string Code { get => _code; private set => Set(ref _code, value); }
    /// <summary>Modules per side.</summary>
    public int CodeSize { get => _codeSize; private set => Set(ref _codeSize, value); }
    public string CopyText { get => _copy; private set => Set(ref _copy, value); }
    public string InviteText { get => _invite; set { if (Set(ref _invite, value)) Raise(nameof(CanJoin)); } }
    public bool CanJoin => InviteText.Trim().Length > 0;
    public ObservableCollection<FoundRow> Found { get; } = [];

    public async void ShowCode() => await Follow(Request.Pair());
    public async void WaitNearby() => await Follow(Request.Pair(nearby: true));
    public void PasteInvite() { InviteText = ""; Step = Step.Invite; }
    public async void JoinInvite() { if (CanJoin) await Follow(Request.JoinInvite(InviteText.Trim())); }
    internal async Task Join(FoundRow row) => await Follow(Request.JoinNearby(row.Key));

    public async void FindNearby()
    {
        Found.Clear();
        Step = Step.Nearby;
        while (IsNearby)
        {
            if (await agent.Ask(Request.FindNearby()) is Nearby n && IsNearby)
                foreach (var d in n.Devices) if (d.Length == 2 && !Found.Any(f => f.Key == d[0])) Found.Add(new FoundRow(this, d[0], d[1]));
            await Task.Delay(Second);
        }
    }

    /// <summary>One step back. False if there is none: the page can go.</summary>
    public bool Back()
    {
        if (IsWays || IsFinished) return false;
        Cancel();
        Step = Step.Ways;
        return true;
    }

    public void StartAgain() => Back();

    /// <summary>Whoever leaves takes the code along: the agent closes the pairing with the connection.</summary>
    public async void Cancel()
    {
        _run++;
        var talk = _talk;
        _talk = null;
        if (talk is not null) await talk.DisposeAsync();
    }

    /// <summary>Leaves the page in any state.</summary>
    public void Close() { Cancel(); Step = Step.Ways; }

    void Busy(string title, string body = "") { (Title, Body) = (title, body); Step = Step.Busy; }

    /// <summary>Runs one pairing from start to end.</summary>
    internal async Task Follow(Request first)
    {
        Cancel();
        var mine = _run;
        Busy(Texts.OneMoment);
        var talk = await agent.Talk(first);
        if (mine != _run) { await talk.DisposeAsync(); return; }
        _talk = talk;
        var over = false;
        while (await talk.Next() is { } a)
        {
            if (mine != _run) return;
            switch (a)
            {
                case Invited { Url: "" }: Busy(Texts.WaitTitle, Texts.WaitBody); break;
                case Invited i: ShowInvite(i.Url); break;
                case Compare c:
                    (_device, Digits, Title, Body) = (c.Name, c.Digits, Texts.CompareTitle(c.Name), Texts.CompareBody(c.Devices, c.Limited && c.Adds));
                    Step = Step.Compare;
                    break;
                case Paired p: (Title, Body, over) = (Texts.PairedTitle(p.Name), Texts.PairedBody, true); Step = Step.Finished; break;
                case Failed f: (Title, Body, over) = (Texts.PairFailed, Texts.Say(f.Message), true); Step = Step.Failed; break;
            }
            if (over) break;
        }
        if (mine != _run) return;
        if (!over) { (Title, Body) = (Texts.PairFailed, Texts.AgentStopped); Step = Step.Failed; }
        Cancel();
    }

    void ShowInvite(string url)
    {
        var q = QrCode.Encode(url);
        (_url, CodeSize, Code, CopyText) = (url, q?.Size ?? 0, q?.ToPath() ?? "", Texts.CopyInvite);
        (Title, Body) = q is null ? (Texts.InviteField, Texts.CodeTooLong) : (Texts.ScanTitle, Texts.ScanBody);
        Step = Step.Code;
    }

    public void CopyInvite() { ui.CopySecret(_url); CopyText = Texts.Copied; }

    public async void Accept()
    {
        var talk = _talk;
        if (talk is null || !await ui.Verify(Texts.VerifyPair) || talk != _talk || !IsCompare) return;
        Busy(Texts.NowConfirm(_device));
        await talk.Say(Request.Answer(true));
    }

    public async void Decline()
    {
        if (_talk is not { } talk) return;
        // Over at once: the agent's "declined" can be here sooner than we are back from telling it, and would look like a failure.
        _run++;
        _talk = null;
        Step = Step.Ways;
        await talk.Say(Request.Answer(false)); // tells the other device
        await talk.DisposeAsync();
    }
}

/// <summary>A computer that waits nearby.</summary>
public sealed class FoundRow(PairModel pair, string key, string name)
{
    public string Key => key;
    public string Name => name;
    public async void Join() => await pair.Join(this);
}
