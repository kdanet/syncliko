using System.ComponentModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Navigation;
using Syncliko.Client;
using VirtualKey = Windows.System.VirtualKey;

namespace Syncliko.Ui;

/// <summary>Adds a device, step by step. Leaving the page cancels.</summary>
public sealed partial class PairPage : Page
{
    /// <summary>What the standard asks for around a code.</summary>
    const int QuietModules = 4;

    MainWindow _window = null!;

    public PairModel Model { get; private set; } = null!;

    public PairPage() => InitializeComponent();

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        _window = (MainWindow)e.Parameter;
        Model = _window.Pair;
        Model.PropertyChanged += OnChanged;
        Loaded += (_, _) => PhoneButton.Focus(FocusState.Programmatic);
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        Model.PropertyChanged -= OnChanged;
        Model.Close();
    }

    void OnChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(PairModel.Step)) return;
        if (Model.IsCode) Draw();
        // First the new step has to be on the screen.
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, Present);
    }

    /// <summary>Moves the focus along and tells Narrator. Never puts it on "Pair": that needs a look at the digits first.</summary>
    void Present()
    {
        Control? next = Model.Step switch
        {
            Step.Ways => PhoneButton,
            Step.Invite => InviteBox,
            Step.Nearby => WaitButton,
            Step.Code => CopyButton,
            Step.Compare => DeclineButton,
            Step.Finished => FinishButton,
            Step.Failed => AgainButton,
            _ => null,
        };
        next?.Focus(FocusState.Programmatic);
        var text = Model.Step switch
        {
            Step.Compare => $"{Model.Title} {Model.SpokenDigits}. {Model.Body}",
            Step.Busy or Step.Code or Step.Finished or Step.Failed => $"{Model.Title}. {Model.Body}",
            _ => "",
        };
        if (text.Length > 0) FrameworkElementAutomationPeer.CreatePeerForElement(Scroller)?.RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.ImportantMostRecent, text, "PairingStep");
    }

    void Draw()
    {
        CodeBorder.Visibility = Model.CodeSize > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (Model.CodeSize == 0) return;
        CodeBorder.Padding = new Thickness(CodePath.Width * QuietModules / Model.CodeSize);
        CodePath.Data = (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), Model.Code);
    }

    void OnInviteKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter) return;
        e.Handled = true;
        Model.JoinInvite();
    }

    public void Finish() => _window.Leave();
}
