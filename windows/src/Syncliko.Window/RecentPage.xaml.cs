using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Syncliko.Client;

namespace Syncliko.Ui;

/// <summary>What was copied lately. A click copies it again.</summary>
public sealed partial class RecentPage : Page
{
    public RecentModel Model { get; private set; } = null!;

    public RecentPage() => InitializeComponent();

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        Model = ((MainWindow)e.Parameter).Recent;
        Place.Content = new RecentView(Model);
        _ = Model.Start();
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e) => Place.Content = null;
}
