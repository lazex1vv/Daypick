using System.Windows.Automation;
using System.Windows.Controls.Primitives;
using System.Windows.Media.Effects;

namespace Daypick;

sealed partial class Shell
{
    static SolidColorBrush Paint(string hex) => new((Color)ColorConverter.ConvertFromString(hex));
    bool Dark => w.State.Text("theme") == "dark";
    Brush Ink => Paint(Dark ? "#F5F2EC" : "#242731");
    Brush Muted => Paint(Dark ? "#BAB7B0" : "#666C78");
    Brush Accent => Paint(Dark ? "#FFCA57" : "#CC530A");
    Brush Surface => Paint(Dark ? "#232326" : "#FAFAFC");
    Brush Fill => Paint(Dark ? "#353537" : "#EDEFF3");
    Brush Active => Paint(Dark ? "#51432E" : "#FFE4D0");
    static Brush Tone(long id) => Paint((id % 5) switch { 0 => "#D48A11", 1 => "#307CDD", 2 => "#239463", 3 => "#8753C3", _ => "#D55568" });
    Brush Tint(long id) => Paint((Dark ? id % 5 + 5 : id % 5) switch
    {
        0 => "#FFF0D0",
        1 => "#E2EFFF",
        2 => "#DCF5E7",
        3 => "#F2E8FF",
        4 => "#FFE6EC",
        5 => "#433624",
        6 => "#24374C",
        7 => "#1D3F33",
        8 => "#382D4C",
        _ => "#472D35"
    });
    string L(string key, params object[] args) => lang.Get(key, args);
    static TextBlock Label(string text, double size = 12, Brush? ink = null, bool bold = false) => new()
    {
        Text = text,
        FontSize = size,
        Foreground = ink ?? (Brush)Application.Current.Resources["Ink"],
        FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
        VerticalAlignment = VerticalAlignment.Center,
        TextWrapping = TextWrapping.Wrap,
        Margin = new Thickness(4, 3, 4, 3)
    };
    static StackPanel Stack(bool horizontal = false) => new() { Orientation = horizontal ? Orientation.Horizontal : Orientation.Vertical };
    static Border Box(UIElement child, Brush background, double padding = 8, double radius = 16) => new()
    {
        Background = background,
        CornerRadius = new CornerRadius(radius),
        Padding = new Thickness(padding),
        Child = child
    };
    static DockPanel Dock(UIElement content, UIElement fixedPart, Dock side = System.Windows.Controls.Dock.Top)
    {
        var p = new DockPanel();
        DockPanel.SetDock(fixedPart, side);
        p.Children.Add(fixedPart); p.Children.Add(content); return p;
    }
    static Grid GridOf(params double[] widths)
    {
        var g = new Grid();
        foreach (double width in widths) g.ColumnDefinitions.Add(new ColumnDefinition
        {
            Width = width < 0 ? GridLength.Auto :
            width == 0 ? new GridLength(1, GridUnitType.Star) : new GridLength(width)
        });
        return g;
    }
    static void Add(Grid g, UIElement child, int col, int row = 0)
    {
        Grid.SetColumn(child, col); Grid.SetRow(child, row); g.Children.Add(child);
    }
    ScrollViewer Scroll(UIElement content, bool horizontal = false, bool both = false)
    {
        var sc = new ScrollViewer
        {
            Content = content,
            CanContentScroll = false,
            HorizontalScrollBarVisibility = horizontal ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = !horizontal || both ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled
        };
        sc.PreviewDragOver += (_, e) =>
        {
            if (drag == null || page != 0) return;
            var p = e.GetPosition(sc);
            double speed(double distance) => Math.Clamp(1 - distance / 54, 0, 1) * 18;
            if (horizontal) sc.ScrollToHorizontalOffset(sc.HorizontalOffset + speed(sc.ActualWidth - p.X) - speed(p.X));
            else if (drag.Value.value is Card) sc.ScrollToVerticalOffset(sc.VerticalOffset + speed(sc.ActualHeight - p.Y) - speed(p.Y));
        };
        sc.ScrollChanged += (_, e) =>
        {
            if (e.OriginalSource != sc) return;
            bool x = horizontal && sc.ScrollableWidth > 0;
            double offset = x ? sc.HorizontalOffset : sc.VerticalOffset;
            double max = x ? sc.ScrollableWidth : sc.ScrollableHeight;
            if (max <= 0) { sc.OpacityMask = null; return; }
            double ratio = Math.Min(.18, 14 / Math.Max(1, x ? sc.ViewportWidth : sc.ViewportHeight));
            var mask = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = x ? new Point(1, 0) : new Point(0, 1) };
            var black = System.Windows.Media.Colors.Black;
            var clear = System.Windows.Media.Colors.Transparent;
            mask.GradientStops.Add(new GradientStop(offset > 0 ? clear : black, 0));
            mask.GradientStops.Add(new GradientStop(black, ratio));
            mask.GradientStops.Add(new GradientStop(black, 1 - ratio));
            mask.GradientStops.Add(new GradientStop(offset < max ? clear : black, 1));
            sc.OpacityMask = mask;
        };
        return sc;
    }
    Button Btn(string text, Action action, bool selected = false, string? tip = null)
    {
        var b = new Button
        {
            Content = text,
            Background = selected ? Active : Brushes.Transparent,
            Foreground = selected ? Accent : Ink,
            ToolTip = tip,
            HorizontalContentAlignment = HorizontalAlignment.Center,
            VerticalContentAlignment = VerticalAlignment.Center
        };
        AutomationProperties.SetName(b, tip ?? text);
        b.Click += (_, e) => { e.Handled = true; if (Flush()) Guard(action); };
        return b;
    }
    void Guard(Action action)
    {
        try { action(); } catch (Exception ex) { Warn(ex); }
    }
    void Warn(Exception ex) => Toast(ex is InvalidDataException ? L(ex.Message) : L("操作未完成。请检查数据格式和网络后重试。"));
    void Menu(FrameworkElement owner, params (string label, Action action)[] entries)
    {
        var menu = new ContextMenu { PlacementTarget = owner, Placement = PlacementMode.Bottom };
        foreach (var (name, action) in entries)
        {
            var item = new MenuItem { Header = name, MinHeight = 26 };
            item.Click += (_, _) => Guard(action);
            menu.Items.Add(item);
        }
        menu.IsOpen = true;
    }
    Button PopupButton(string title, Func<(string, Action)[]> items, string? tip = null)
    {
        Button b = null!;
        b = Btn(title, () => Menu(b, items()), false, tip);
        return b;
    }
    Window Dialog(string title, Panel form, Action accept, string? ok = null)
    {
        var d = new Window
        {
            Title = title,
            Owner = this,
            Language = Language,
            ShowInTaskbar = false,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Width = 398,
            MaxHeight = Math.Min(700, SystemParameters.WorkArea.Height - 48),
            SizeToContent = SizeToContent.Height,
            Background = Surface,
            Foreground = Ink,
            FontFamily = FontFamily,
            FontSize = 12
        };
        var row = Stack(true); row.HorizontalAlignment = HorizontalAlignment.Right;
        var cancel = Btn(L("取消"), () => d.DialogResult = false); cancel.IsCancel = true;
        var confirm = Btn(ok ?? L("确定"), () =>
        {
            try { accept(); d.DialogResult = true; } catch (Exception ex) { MessageBox.Show(d, ex is InvalidDataException ? L(ex.Message) : L("操作未完成。请检查数据格式和网络后重试。"), "Daypick"); }
        }, true);
        confirm.IsDefault = true;
        row.Children.Add(cancel); row.Children.Add(confirm);
        d.Content = Box(Dock(Scroll(form), row, System.Windows.Controls.Dock.Bottom), Surface, 18);
        return d;
    }
    string? Ask(string title, string value = "", bool secret = false)
    {
        var form = Stack(); form.Children.Add(Label(title, 14, Ink, true));
        var field = new TextBox { Text = value, Margin = new Thickness(0, 10, 0, 12) };
        var pass = new PasswordBox { Padding = new Thickness(6), Margin = field.Margin };
        Control input = secret ? pass : field;
        form.Children.Add(input);
        string? result = null;
        var d = Dialog(title, form, () => { result = secret ? pass.Password : field.Text.Trim(); Require(!string.IsNullOrWhiteSpace(result), "名称不能为空。"); });
        d.Loaded += (_, _) => { input.Focus(); field.SelectAll(); };
        return d.ShowDialog() == true ? result : null;
    }
    bool Confirm(string message) => MessageBox.Show(this, message, "Daypick", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes;
    static ComboBox Pick(IEnumerable<string> choices, int index, Action<int>? change = null)
    {
        var combo = new ComboBox { ItemsSource = choices.ToArray(), SelectedIndex = index, Padding = new Thickness(6, 5, 6, 5), Margin = new Thickness(2, 4, 2, 4) };
        combo.SelectionChanged += (_, _) => { if (combo.SelectedIndex >= 0) change?.Invoke(combo.SelectedIndex); };
        return combo;
    }
    (string type, object value)? drag;
    void Drag(FrameworkElement element, string type, object value)
    {
        Point? origin = null;
        element.PreviewMouseLeftButtonDown += (_, e) => origin = e.GetPosition(element);
        element.PreviewMouseLeftButtonUp += (_, _) => origin = null;
        element.PreviewMouseMove += (_, e) =>
        {
            if (origin == null || e.LeftButton != MouseButtonState.Pressed || (e.GetPosition(element) - origin.Value).Length < 6) return;
            origin = null;
            if (!Flush()) return;
            drag = (type, value);
            try { DragDrop.DoDragDrop(element, new DataObject(type, "Daypick"), DragDropEffects.Move); }
            finally { drag = null; }
        };
    }
    void OnDropOf<T>(FrameworkElement element, string type, Action<T> apply)
    {
        element.AllowDrop = true;
        element.Drop += (_, e) =>
        {
            if (drag is { } local && local.type == type && local.value is T value)
            { e.Handled = true; Guard(() => apply(value)); }
        };
    }
}
