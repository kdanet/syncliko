using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Navigation;
using Microsoft.Windows.Storage.Pickers;
using Syncliko.Client;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Security.Credentials.UI;

namespace Syncliko.Ui;

public sealed partial class MainWindow : Window, IUi
{
    /// <summary>In effective pixels.</summary>
    const int DefaultWidth = 540, DefaultHeight = 700, LeastWidth = 360, LeastHeight = 400;

    readonly CancellationTokenSource _closed = new();
    readonly DispatcherQueueTimer _clock;
    readonly IntPtr _handle;
    double _scale;
    ContentDialog? _dialog;

    static string Version => typeof(MainWindow).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()!.InformationalVersion;

    public MainModel Main { get; }
    public PairModel Pair { get; }
    public SettingsModel Settings { get; }
    public RecentModel Recent { get; }

    public MainWindow()
    {
        var agent = Agent.Connect();
        Main = new MainModel(agent, this);
        Pair = new PairModel(agent, this);
        Recent = new RecentModel(agent, OpenPage);
        Settings = new SettingsModel(Main, new Autostart(), new Updates(new UpdateMemory(), Version, Updates.Asset, Updates.GitHub(Version)), this);
        InitializeComponent();
        _handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(Bar);
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Syncliko.ico"));
        Place();
        Root.Loaded += (_, _) => Root.XamlRoot.Changed += (root, _) => { if (root.RasterizationScale != _scale) LimitSize(root.RasterizationScale); };

        _clock = DispatcherQueue.CreateTimer();
        _clock.Interval = TimeSpan.FromSeconds(30);
        _clock.Tick += (_, _) => { Main.Tick(); Recent.Tick(); };
        _clock.Start();
        Closed += (_, _) => { _clock.Stop(); Pair.Cancel(); _closed.Cancel(); };
        Pages.Navigate(typeof(DevicesPage), this);
        _ = Main.Follow(_closed.Token);
        _ = Recent.Follow(_closed.Token);
    }

    // Size

    /// <summary>In the middle of the screen, and never larger than it.</summary>
    void Place()
    {
        LimitSize(GetDpiForWindow(_handle) / 96.0);
        var area = Area;
        var (w, h) = (Math.Min((int)(DefaultWidth * _scale), area.Width), Math.Min((int)(DefaultHeight * _scale), area.Height));
        AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width - w) / 2, area.Y + (area.Height - h) / 2, w, h));
    }

    void LimitSize(double scale)
    {
        _scale = scale;
        if (AppWindow.Presenter is not OverlappedPresenter p) return;
        p.PreferredMinimumWidth = Math.Min((int)(LeastWidth * scale), Area.Width);
        p.PreferredMinimumHeight = Math.Min((int)(LeastHeight * scale), Area.Height);
    }

    RectInt32 Area => DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;

    /// <summary>Syncliko was started once more.</summary>
    internal void BringForward()
    {
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } p) p.Restore();
        Activate();
        SetForegroundWindow(_handle);
    }

    // Pages

    internal void Open(Type page) => Pages.Navigate(page, this, new SlideNavigationTransitionInfo { Effect = SlideNavigationTransitionEffect.FromRight });

    /// <summary>From the icon next to the clock. Whoever is at it already, or has a question to answer, stays there.</summary>
    internal void AddDevice() { if (_dialog is null && Pages.Content is not PairPage) Open(typeof(PairPage)); }

    /// <summary>The same for the list of recent clips.</summary>
    internal void ShowRecent() { if (_dialog is null && Pages.Content is not (PairPage or RecentPage)) Open(typeof(RecentPage)); }

    internal bool Back()
    {
        if (_dialog is not null) return false;
        if (Pages.Content is PairPage && Pair.Back()) return true;
        if (!Pages.CanGoBack) return false;
        Pages.GoBack();
        return true;
    }

    /// <summary>Leaves the page whatever step it is at.</summary>
    internal void Leave() { if (Pages.CanGoBack) Pages.GoBack(); }

    void OnNavigated(object sender, NavigationEventArgs e) => Bar.IsBackButtonVisible = Pages.CanGoBack;
    void OnBackRequested(TitleBar sender, object args) => Back();
    void OnBackKey(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args) => args.Handled = Back();

    InfoBarSeverity Severity(bool isError) => isError ? InfoBarSeverity.Error : InfoBarSeverity.Informational;

    // Questions

    /// <summary>One at a time: Windows allows no second dialog, and a second question would only confuse.</summary>
    async Task<ContentDialogResult> Ask(ContentDialog d)
    {
        if (_dialog is not null) return ContentDialogResult.None;
        _dialog = d;
        d.XamlRoot = Root.XamlRoot;
        d.CloseButtonText = Texts.Cancel;
        d.DefaultButton = ContentDialogButton.Close;
        try { return await d.ShowAsync(); }
        finally { _dialog = null; }
    }

    static TextBlock Paragraph(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap };

    public async Task<bool> Confirm(string title, string body, string button) =>
        await Ask(new ContentDialog { Title = title, Content = Paragraph(body), PrimaryButtonText = button }) == ContentDialogResult.Primary;

    /// <summary>Nothing is chosen in advance: sold and stolen lead to different things.</summary>
    public async Task<Removal> AskRemoval(string device)
    {
        var why = new RadioButtons { ItemsSource = new[] { Texts.Sold, Texts.Lost } };
        var content = new StackPanel { Spacing = 12, Children = { Paragraph(Texts.RemoveBody), why } };
        var d = new ContentDialog { Title = Texts.RemoveTitle(device), Content = content, PrimaryButtonText = Texts.Remove, IsPrimaryButtonEnabled = false };
        why.SelectionChanged += (_, _) => d.IsPrimaryButtonEnabled = why.SelectedIndex >= 0;
        if (await Ask(d) != ContentDialogResult.Primary) return Removal.Cancel;
        return why.SelectedIndex == 1 ? Removal.Lost : Removal.Sold;
    }

    public async Task<bool> AskMine(IReadOnlyList<MineRow> rows)
    {
        var list = new StackPanel { Spacing = 4 };
        list.Children.Add(Paragraph(Texts.WhichBody));
        foreach (var r in rows)
        {
            var box = new CheckBox { Content = Paragraph(r.Note.Length == 0 ? r.Name : $"{r.Name}, {r.Note}"), IsChecked = r.IsMine };
            box.Checked += (_, _) => r.IsMine = true;
            box.Unchecked += (_, _) => r.IsMine = false;
            list.Children.Add(box);
        }
        return await Ask(new ContentDialog { Title = Texts.WhichTitle, Content = list, PrimaryButtonText = Texts.Remove }) == ContentDialogResult.Primary;
    }

    // Windows

    public async Task<IReadOnlyList<string>> PickFiles(string device)
    {
        try
        {
            var picker = new FileOpenPicker(AppWindow.Id) { CommitButtonText = Texts.SendTo(device) };
            picker.FileTypeFilter.Add("*");
            return (await picker.PickMultipleFilesAsync()).Select(f => f.Path).ToArray();
        }
        catch (COMException e) { Main.Say(e.Message, error: true); return []; }
    }

    public async Task<string?> PickFolder(string device)
    {
        try { return (await new FolderPicker(AppWindow.Id) { CommitButtonText = Texts.SendTo(device) }.PickSingleFolderAsync())?.Path; }
        catch (COMException e) { Main.Say(e.Message, error: true); return null; }
    }

    public async Task<bool> Verify(string reason)
    {
        try
        {
            var there = await UserConsentVerifier.CheckAvailabilityAsync();
            if (there is UserConsentVerifierAvailability.DeviceNotPresent or UserConsentVerifierAvailability.NotConfiguredForUser or UserConsentVerifierAvailability.DisabledByPolicy) return true;
            return await UserConsentVerifierInterop.RequestVerificationForWindowAsync(_handle, reason) == UserConsentVerificationResult.Verified;
        }
        // It keeps a passer-by from an unlocked computer, no more. If it is broken, one could never pair again.
        catch (COMException) { return true; }
    }

    /// <summary>A name can't contain a quote on Windows, so it stays one argument whatever the other device has called it. With the full path of Explorer: Windows would look for it next
    /// to us first.</summary>
    public void ShowInFolder(string path)
    {
        try { using var _ = Process.Start(new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"), $"/select,\"{path}\"") { UseShellExecute = false }); }
        catch (System.ComponentModel.Win32Exception e) { Main.Say(e.Message, error: true); }
    }

    public void OpenPage(Uri page)
    {
        try { using var _ = Process.Start(new ProcessStartInfo(page.AbsoluteUri) { UseShellExecute = true }); }
        catch (System.ComponentModel.Win32Exception e) { Main.Say(e.Message, error: true); }
    }

    public void CopySecret(string text)
    {
        var data = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        data.SetText(text);
        // Clipboard managers leave alone what has this format, and so does our own agent.
        data.SetData("ExcludeClipboardContentFromMonitorProcessing", "1");
        data.SetData("Syncliko", "1");
        try { Clipboard.SetContentWithOptions(data, new ClipboardContentOptions { IsAllowedInHistory = false, IsRoamable = false }); }
        catch (COMException e) { Main.Say(e.Message, error: true); } // another program holds it open
    }

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(IntPtr window);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(IntPtr window);
}
