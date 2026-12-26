using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Navigation;
using Syncliko.Client;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace Syncliko.Ui;

/// <summary>Your devices, those to ask about, and files on their way.</summary>
public sealed partial class DevicesPage : Page
{
    MainWindow _window = null!;

    public MainModel Main { get; private set; } = null!;

    public DevicesPage() => InitializeComponent();

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        _window = (MainWindow)e.Parameter;
        Main = _window.Main;
    }

    bool? Checked(bool on) => on;

    public void Add() => _window.Open(typeof(PairPage));
    public void OpenSettings() => _window.Open(typeof(SettingsPage));

    void OnAddKey(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (!Main.IsRunning) return;
        Add();
        args.Handled = true;
    }

    static DeviceRow Row(object card) => (DeviceRow)((FrameworkElement)card).Tag;

    void OnFilesOver(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        e.AcceptedOperation = DataPackageOperation.Copy;
        e.DragUIOverride.Caption = Texts.SendTo(Row(sender).Name);
    }

    async void OnFilesDropped(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var wait = e.GetDeferral();
        IReadOnlyList<IStorageItem> items;
        try { items = await e.DataView.GetStorageItemsAsync(); }
        catch (COMException x) { Main.Say(x.Message, error: true); return; } // out of an archive, for example
        finally { wait.Complete(); }
        if (items.Any(i => i.IsOfType(StorageItemTypes.Folder))) Main.Say(Texts.NoFolders);
        await Main.Send(Row(sender), items.OfType<StorageFile>().Select(f => f.Path).Where(p => p.Length > 0).ToArray());
    }
}
