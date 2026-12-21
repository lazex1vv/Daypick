using System.Windows.Automation;
using System.Windows.Controls.Primitives;
using System.Windows.Media.Effects;

namespace Daypick;

sealed partial class Shell
{
    readonly HashSet<long> selectedAssignees = [];
    string? assigneeFilterStory;
    long assigneeFilterAccount;
    Popup? assigneePicker;

    void UpdateAssigneeFilterScope()
    {
        var story = w.Current.Story();
        var account = w.User.Num("id");
        if (assigneeFilterStory != story) selectedAssignees.Clear();
        else if (assigneeFilterAccount != account) selectedAssignees.Remove(assigneeFilterAccount);
        assigneeFilterStory = story;
        assigneeFilterAccount = account;
    }

    Button AssigneeFilterButton()
    {
        if (assigneePicker != null) assigneePicker.IsOpen = false;
        Button owner = null!;
        owner = Btn("", () => OpenAssigneeFilter(owner));
        UpdateAssigneeFilterButton(owner);
        return owner;
    }

    void UpdateAssigneeFilterButton(Button owner)
    {
        var count = selectedAssignees.Count;
        var title = count == 0 ? L("按人员筛选") : L("按人员筛选，已选 {0} 人", count);
        owner.Content = new TextBlock { Text = "\uE71C", FontFamily = new FontFamily("Segoe MDL2 Assets"), FontSize = 15 };
        owner.Background = count == 0 ? Brushes.Transparent : Active;
        owner.Foreground = count == 0 ? Ink : Accent;
        owner.ToolTip = title;
        AutomationProperties.SetName(owner, title);
    }

    void OpenAssigneeFilter(Button owner)
    {
        if (busy || assigneePicker?.IsOpen == true) return;
        var account = w.User;
        var accountId = account.Num("id");
        var repo = Repos.FirstOrDefault(r => r.Text("name") == w.Link.Text("repo"));
        var roster = assigneeRosters.GetValueOrDefault((accountId, repo.Num("id"))) ?? [];
        var members = new Dictionary<long, JsonObject>();
        foreach (var member in w.StoryLines.SelectMany(line => Cards(line)).SelectMany(c => c.Item.People()).Concat(roster))
            if (member.Num("id") > 0) members[member.Num("id")] = member;
        var ordered = members.Values.Where(member => member.Num("id") != accountId)
            .OrderBy(Person, StringComparer.Create(CultureInfo.GetCultureInfo(lang.Current), ignoreCase: true))
            .ThenBy(member => member.Num("id"));
        var people = (account is not null && accountId > 0 ? ordered.Prepend(account) : ordered).ToArray();

        var popup = new Popup { PlacementTarget = owner, Placement = PlacementMode.Bottom, StaysOpen = false, AllowsTransparency = true };
        assigneePicker = popup;
        var form = Stack();
        var rows = Stack();
        var checks = new List<CheckBox>();
        Button clear = null!;
        clear = Btn(L("清除筛选"), () =>
        {
            selectedAssignees.Clear();
            foreach (var check in checks) check.IsChecked = false;
            Refresh();
        });
        void Refresh()
        {
            clear.IsEnabled = selectedAssignees.Count > 0;
            UpdateAssigneeFilterButton(owner);
            DrawTaskPanels();
        }
        clear.IsEnabled = selectedAssignees.Count > 0;
        form.Children.Add(Dock(Label(L("按人员筛选"), 12, Ink, true), clear, System.Windows.Controls.Dock.Right));
        foreach (var member in people)
        {
            var id = member.Num("id");
            var name = Person(member);
            var handle = "@" + member.Text("login");
            var label = Label(name, 12, Ink);
            label.TextWrapping = TextWrapping.NoWrap;
            label.TextTrimming = TextTrimming.CharacterEllipsis;
            var check = new CheckBox
            {
                Content = label,
                Foreground = Ink,
                MinHeight = 26,
                Margin = new Thickness(6, 0, 2, 0),
                IsChecked = selectedAssignees.Contains(id),
                ToolTip = name == handle ? name : $"{name} ({handle})",
                VerticalContentAlignment = VerticalAlignment.Center
            };
            AutomationProperties.SetName(check, name);
            check.Click += (_, _) =>
            {
                if (!Flush()) { check.IsChecked = selectedAssignees.Contains(id); return; }
                if (check.IsChecked == true) selectedAssignees.Add(id);
                else selectedAssignees.Remove(id);
                Refresh();
            };
            checks.Add(check);
            rows.Children.Add(check);
        }
        if (checks.Count > 0)
        {
            var scroll = Scroll(rows);
            scroll.MaxHeight = 7 * 26;
            form.Children.Add(scroll);
        }
        else form.Children.Add(Label(L("暂无可筛选人员"), 12, Muted));

        var surface = Box(form, Surface, 6, 12);
        surface.Focusable = true;
        surface.Width = 260;
        surface.Margin = new Thickness(8, 0, 8, 10);
        surface.Effect = new DropShadowEffect { BlurRadius = 12, ShadowDepth = 2, Opacity = .18 };
        popup.Child = surface;
        surface.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.Escape) return;
            e.Handled = true;
            popup.IsOpen = false;
            owner.Focus();
        };
        popup.Opened += (_, _) =>
        {
            if (checks.FirstOrDefault()?.Focus() != true) surface.Focus();
        };
        popup.Closed += (_, _) => { if (assigneePicker == popup) assigneePicker = null; };
        popup.IsOpen = true;
    }
}
