namespace Syncliko.Client;

public sealed class SettingsModel(MainModel main, IAutostart autostart, string version) : Observable
{
    public string Version => Texts.Version(version);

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

    public async void Leave() => await main.Leave();
    public async void StartOver() => await main.StartOver();
}
