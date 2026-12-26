namespace Syncliko.Client;

public sealed class SettingsModel(MainModel main, IAutostart autostart, Updates updates, IUi ui) : Observable
{
    bool _isChecking, _hasFailed;

    public string Version => Texts.Version(updates.Version);

    public bool Autostart
    {
        get => autostart.IsOn;
        set
        {
            if (value == autostart.IsOn) return;
            if (!autostart.Set(value)) main.Say(Texts.AutostartFailed, true);
            Raise(); // the switch goes back if nothing changed
        }
    }

    public bool ChecksForUpdates
    {
        get => updates.Memory.Automatic;
        set { if (value == updates.Memory.Automatic) return; updates.Memory.Automatic = value; Raise(); }
    }

    public bool HasUpdate => updates.Available is not null;
    public bool CanCheck => !_isChecking;
    public string UpdateState => _isChecking ? Texts.Checking : updates.Available is { } v ? Texts.Newer(v) : _hasFailed ? Texts.CheckFailed : updates.Memory.Checked is null ? Texts.NotChecked : Texts.UpToDate;

    public async void CheckNow() => await Check();

    internal async Task Check()
    {
        if (_isChecking) return;
        _isChecking = true;
        Changed();
        _hasFailed = !await updates.Check();
        _isChecking = false;
        Changed();
    }

    /// <summary>The agent may have found something meanwhile.</summary>
    public void Refresh() => Changed();

    void Changed() { Raise(nameof(HasUpdate)); Raise(nameof(CanCheck)); Raise(nameof(UpdateState)); }

    public void Download() => ui.OpenPage(updates.Page);

    public async void Leave() => await main.Leave();
    public async void StartOver() => await main.StartOver();
}
