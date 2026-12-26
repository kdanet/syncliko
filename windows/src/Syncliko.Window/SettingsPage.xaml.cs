using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Syncliko.Client;

namespace Syncliko.Ui;

public sealed partial class SettingsPage : Page
{
    public MainModel Main { get; private set; } = null!;
    public SettingsModel Model { get; private set; } = null!;

    public SettingsPage() => InitializeComponent();

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        (Main, Model) = (((MainWindow)e.Parameter).Main, ((MainWindow)e.Parameter).Settings);
        Model.Refresh();
    }
}
