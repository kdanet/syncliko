using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Syncliko.Client;

namespace Syncliko.Ui;

public sealed partial class SettingsPage : Page
{
    public MainModel Main { get; private set; } = null!;
    public SettingsModel Model { get; private set; } = null!;
    public RecentModel Recent { get; private set; } = null!;

    public SettingsPage() => InitializeComponent();

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        var window = (MainWindow)e.Parameter;
        (Main, Model, Recent) = (window.Main, window.Settings, window.Recent);
        Model.Refresh();
    }
}
