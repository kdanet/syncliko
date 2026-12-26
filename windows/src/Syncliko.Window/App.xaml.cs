using Microsoft.UI.Xaml;

namespace Syncliko.Ui;

public sealed partial class App : Application
{
    readonly EventWaitHandle _show, _add;
    readonly bool _isAdd;
    MainWindow? _window;

    /// <param name="show">Set when Syncliko is started once more.</param>
    /// <param name="add">The same, for a new device.</param>
    /// <param name="isAdd">This start is for a new device.</param>
    public App(EventWaitHandle show, EventWaitHandle add, bool isAdd)
    {
        (_show, _add, _isAdd) = (show, add, isAdd);
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var window = _window = new MainWindow();
        if (_isAdd) window.AddDevice();
        window.Activate();
        void When(EventWaitHandle told, Microsoft.UI.Dispatching.DispatcherQueueHandler act) =>
            ThreadPool.RegisterWaitForSingleObject(told, (_, _) => window.DispatcherQueue.TryEnqueue(act), null, Timeout.Infinite, executeOnlyOnce: false);
        When(_show, window.BringForward);
        When(_add, () => { window.BringForward(); window.AddDevice(); });
    }
}
