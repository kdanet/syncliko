using Microsoft.UI.Xaml;

namespace Syncliko.Ui;

public sealed partial class App : Application
{
    readonly IReadOnlyDictionary<string, EventWaitHandle> _told;
    readonly string _what;
    MainWindow? _window;
    /// <summary>The panel of quick paste. Hidden it keeps the program running, also when the window has closed.</summary>
    RecentWindow? _panel;

    /// <param name="told">Set when Syncliko is started once more, by what for.</param>
    /// <param name="what">What this start is for: show, add, clips or recent.</param>
    public App(IReadOnlyDictionary<string, EventWaitHandle> told, string what)
    {
        (_told, _what) = (told, what);
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var queue = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        Do(_what);
        foreach (var (what, told) in _told) ThreadPool.RegisterWaitForSingleObject(told, (_, _) => queue.TryEnqueue(() => Do(what)), null, Timeout.Infinite, executeOnlyOnce: false);
    }

    void Do(string what)
    {
        if (what == "recent") { Panel().Press(); return; }
        var isNew = _window is null;
        if (_window is not { } window)
        {
            window = _window = new MainWindow();
            window.Closed += (_, _) => _window = null;
        }
        if (what == "add") window.AddDevice();
        if (what == "clips") window.ShowRecent();
        if (isNew) window.Activate(); else window.BringForward();
    }

    RecentWindow Panel()
    {
        if (_panel is { } there) return there;
        var panel = _panel = new RecentWindow(over: () => { if (_window is null) _panel?.Close(); });
        panel.Closed += (_, _) => _panel = null;
        return panel;
    }
}
