using System.Runtime.InteropServices;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Syncliko.Client;
using Windows.System;
using Windows.UI.Core;

namespace Syncliko.Ui;

/// <summary>Recent clips with a search field: in the page of the window, and in the panel of quick paste, where the keyboard stays in the field and works the list from there.</summary>
public sealed partial class RecentView : UserControl
{
    public RecentModel Model { get; }

    /// <summary>In the panel, Esc and Enter mean more than here.</summary>
    internal Action Dismiss { get; init; } = () => { };
    /// <summary>Enter while the keys of the shortcut are still down. True: it waits for them.</summary>
    internal Func<bool> Waits { get; init; } = () => false;

    public RecentView(RecentModel model)
    {
        Model = model;
        InitializeComponent();
        List.SelectionMode = model.IsPanel ? ListViewSelectionMode.Single : ListViewSelectionMode.None;
        Top.Margin = model.IsPanel ? new Thickness(16, 16, 16, 8) : new Thickness(24, 0, 24, 8);
        List.Padding = model.IsPanel ? new Thickness(8, 0, 8, 8) : new Thickness(12, 0, 12, 16);
        Bottom.Padding = model.IsPanel ? new Thickness(16, 8, 16, 12) : new Thickness(24, 8, 24, 16);
        // Bound by hand: while the list changes it reports a selection that nobody has made.
        if (model.IsPanel) model.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(model.Selected) or "") ShowSelected(); };
    }

    void ShowSelected()
    {
        if (List.SelectedItem != Model.Selected) List.SelectedItem = Model.Selected;
        if (Model.Selected is { } s) List.ScrollIntoView(s);
    }

    internal void FocusSearch() { Search.Focus(FocusState.Programmatic); Search.SelectAll(); }

    bool? Checked(bool on) => on;
    public static string EyeGlyph(bool isHidden) => isHidden ? "\uE7B3" : "\uED1A";
    public static string PinGlyph(bool isPinned) => isPinned ? "\uE77A" : "\uE718";

    void OnClip(object sender, ItemClickEventArgs e) => ((ClipRow)e.ClickedItem).Take();
    void OnSelected(object sender, SelectionChangedEventArgs e) { if (Model.IsPanel && e.AddedItems is [ClipRow c]) Model.Selected = c; }
    void OnPreview(object sender, RoutedEventArgs e) => Model.ShowsPreview = !Model.ShowsPreview;
    void OnReveal(object sender, RoutedEventArgs e) => Model.Selected?.Reveal();

    static bool IsDown(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    void OnKey(object sender, KeyRoutedEventArgs e)
    {
        bool ctrl = IsDown(VirtualKey.Control), alt = IsDown(VirtualKey.Menu);
        if (!Model.IsPanel)
        {
            if (e.Key == VirtualKey.F && ctrl && !alt) FocusSearch();
            else if (e.Key == VirtualKey.Z && ctrl && !alt && Model.CanUndo && !(IsInSearch(e) && Search.CanUndo)) Model.Undo();
            else if (e.Key == VirtualKey.Escape && IsInSearch(e) && Model.HasQuery) Model.Escape();
            else return;
            e.Handled = true;
            return;
        }
        // Somebody went to a button with Tab.
        if (e.Key is VirtualKey.Enter or VirtualKey.Space && e.OriginalSource is ButtonBase) return;
        e.Handled = true;
        switch (e.Key)
        {
            case VirtualKey.Escape: if (Model.Escape()) Dismiss(); break;
            case VirtualKey.Down: _ = Model.Move(1); break;
            case VirtualKey.Up: _ = Model.Move(-1); break;
            case VirtualKey.PageDown: _ = Model.Move(7); break;
            case VirtualKey.PageUp: _ = Model.Move(-7); break;
            case VirtualKey.Enter: if (!Waits()) _ = Model.PickSelected(paste: !alt); break;
            case >= VirtualKey.Number1 and <= VirtualKey.Number9 when ctrl && !alt: _ = Model.PickNumber(e.Key - VirtualKey.Number0); break;
            case VirtualKey.P when ctrl && !alt: _ = Model.PinSelected(); break;
            case VirtualKey.Y when ctrl && !alt: Model.ShowsPreview = !Model.ShowsPreview; break;
            case VirtualKey.Z when ctrl && !alt && Model.CanUndo && !Search.CanUndo: Model.Undo(); break;
            case VirtualKey.Delete when ctrl: _ = Model.DeleteSelected(); break;
            // In a search it deletes a word, as everywhere.
            case VirtualKey.Back when ctrl && !Model.HasQuery: _ = Model.DeleteSelected(); break;
            default: e.Handled = false; break;
        }
    }

    bool IsInSearch(KeyRoutedEventArgs e) => ReferenceEquals(e.OriginalSource, Search);
}

/// <summary>Pictures of clips, as large as they are shown. The files have no extension, so they are read rather than named.</summary>
public static class ClipPictures
{
    static readonly Dictionary<string, WeakReference<BitmapImage>> Known = [];

    public static BitmapImage? Small(string file) => Of(file, 72, "s");
    public static BitmapImage? Large(string file) => Of(file, 326, "l");

    static BitmapImage? Of(string file, int width, string size)
    {
        if (file.Length == 0) return null;
        if (Known.TryGetValue(size + file, out var k) && k.TryGetTarget(out var known)) return known;
        var image = new BitmapImage { DecodePixelWidth = width, DecodePixelType = DecodePixelType.Logical };
        Known[size + file] = new WeakReference<BitmapImage>(image);
        Load(image, file, width);
        return image;
    }

    static async void Load(BitmapImage image, string file, int width)
    {
        try
        {
            using var f = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var s = f.AsRandomAccessStream();
            // A picture that is smaller than its place stays as it is.
            var d = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(s);
            if (d.OrientedPixelWidth < width) image.DecodePixelWidth = 0;
            s.Seek(0);
            await image.SetSourceAsync(s);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or COMException or ArgumentException) { } // gone meanwhile, or damaged: then there is none
    }
}
