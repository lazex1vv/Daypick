using System.Windows.Controls.Primitives;
namespace Daypick;

sealed partial class Shell
{
    readonly DispatcherTimer debounce = new() { Interval = TimeSpan.FromMilliseconds(450) };
    Func<bool>? pending;
    bool Flush()
    {
        debounce.Stop();
        var action = pending; pending = null;
        return action?.Invoke() ?? true;
    }
    void Inspect(Card card)
    {
        if (!Flush()) return;
        selected = card; details = true; Render();
    }
    FrameworkElement Tile(Card card)
    {
        var t = card.Item;
        var panel = Stack();
        var title = Label(t.Text("title"), 13, Ink, true);
        var badge = Label("⚑", 15, Tone(t.Num("priority") switch { 0 => 4, 1 => 0, _ => 2 }));
        badge.ToolTip = L(Priorities[t.Num("priority")]);
        panel.Children.Add(Dock(title, badge, System.Windows.Controls.Dock.Left));
        if (t.Text("notes") != "")
        {
            var note = Label(t.Text("notes"), 12, Muted); note.MaxHeight = 36; note.TextTrimming = TextTrimming.CharacterEllipsis;
            panel.Children.Add(note);
        }
        var caption = new List<string>();
        if (branch == null && card.Branch.Text("id") != "main") caption.Add(card.Branch.Text("name"));
        if (card.Deadline is DateTime day) caption.Add(day.AddMinutes(t.Num("due")).ToString("MM.dd  HH:mm"));
        caption.AddRange(t.People().Select(Person));
        if (caption.Count > 0) panel.Children.Add(Label(string.Join("   ·   ", caption), 11, Muted));
        if (t.Rows("tags").Any())
        {
            var tags = new WrapPanel();
            foreach (var tag in t.Rows("tags"))
            {
                var pill = Label("● " + tag.Text("name"), 11, TagColor(tag.Text("color")), true); tags.Children.Add(pill);
            }
            panel.Children.Add(tags);
        }
        var b = Btn(t.Text("title"), () => Inspect(card));
        b.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        b.Background = Tint(card.Status); b.Margin = new Thickness(0, 3, 0, 5);
        if (details && selected == card) b.Content = Dock(panel, new Border
        {
            Width = 4,
            CornerRadius = new CornerRadius(2),
            Background = Tone(card.Status),
            Margin = new Thickness(0, 4, 4, 4)
        }, System.Windows.Controls.Dock.Left);
        else b.Content = panel;
        if (!card.Locked && page == 0)
        {
            Drag(b, "Daypick.Task", card);
            OnDropOf<Card>(b, "Daypick.Task", other => Change(() => w.Place(other, card.Status, card)));
        }
        return b;
    }
    static Brush TagColor(string color) => Paint(color switch
    {
        "red" => "#DC505F",
        "blue" => "#307CCD",
        "green" => "#299563",
        "orange" => "#D77D24",
        "yellow" => "#B88612",
        "pink" => "#DB5589",
        "teal" => "#138A8B",
        _ => "#9463CB"
    });
    UIElement Board(List<Card> cards)
    {
        var lists = Stack(true);
        foreach (var col in w.Current.Columns())
        {
            long status = col.Num("id");
            var items = Stack();
            foreach (var card in cards.Where(c => c.Status == status)) items.Children.Add(Tile(card));
            var heading = Stack();
            var edit = Btn(Icons[col.Text("icon")] + "   " + ColumnName(col), () => ColumnDialog(col));
            edit.HorizontalContentAlignment = HorizontalAlignment.Left; edit.FontWeight = FontWeights.SemiBold;
            edit.IsEnabled = !w.Current.Archived();
            heading.Children.Add(Dock(edit, Label(items.Children.Count.ToString(), 12, Muted), System.Windows.Controls.Dock.Right));
            if (!w.Current.Archived())
            {
                Button plus = null!;
                plus = Btn("＋", () => Compose(status, plus), false, L("新建任务"));
                plus.Background = Surface; plus.FontSize = 16;
                heading.Children.Add(plus);
                Drag(edit, "Daypick.Column", status);
            }
            var body = Box(Dock(Scroll(items), heading), Fill, 10, 16);
            body.Width = 256; body.Margin = new Thickness(0, 0, 12, 4);
            if (!w.Current.Archived())
            {
                OnDropOf<Card>(body, "Daypick.Task", card => Change(() => w.Place(card, status, null)));
                OnDropOf<long>(body, "Daypick.Column", id => Change(() => w.OrderColumn(id, status)));
            }
            lists.Children.Add(body);
        }
        if (!w.Current.Archived())
        {
            var add = Btn("＋  " + L("添加列表"), () => ColumnDialog(null)); add.Width = 256;
            add.VerticalAlignment = VerticalAlignment.Top; add.Background = Fill; lists.Children.Add(add);
        }
        return Scroll(lists, true);
    }
    void ColumnDialog(JsonObject? col)
    {
        var form = Stack();
        var name = new TextBox { Text = col == null ? "" : ColumnName(col) };
        form.Children.Add(name);
        var icons = Icons.Keys.ToList();
        var selector = Pick(Icons.Values, Math.Max(0, icons.IndexOf(col.Text("icon")))); form.Children.Add(selector);
        var d = Dialog(L(col == null ? "添加列表" : "编辑列表"), form, () => Change(() => w.Column(col, name.Text, icons[selector.SelectedIndex])));
        d.Loaded += (_, _) => name.Focus(); d.ShowDialog();
    }
    List<(JsonObject line, JsonObject branch, string path)> Destinations() => w.StoryLines.Where(l => !l.Archived())
        .SelectMany(l => l.Rows("branches").Select(b => (l, b, LineName(l) + (b.Text("id") == "main" ? "" : "   /   " + b.Text("name"))))).ToList();
    void Compose(long status, FrameworkElement? anchor = null)
    {
        if (w.Current.Archived() || busy) return;
        var destinations = Destinations();
        var target = branch ?? w.Current.Rows("branches").First();
        var key = (w.Current.Text("id"), target.Text("id"), status);
        var form = Stack();
        var title = new TextBox { Text = drafts.GetValueOrDefault(key, ""), FontSize = 14 };
        title.TextChanged += (_, _) => drafts[key] = title.Text;
        form.Children.Add(title);
        var location = Pick(destinations.Select(x => x.path), destinations.FindIndex(x => x.branch == target));
        form.Children.Add(location);
        var options = GridOf(0, 66, 86);
        var date = new DatePicker { SelectedDate = page == 3 ? cursor : null, VerticalAlignment = VerticalAlignment.Center };
        var time = new TextBox { Text = "23:59" };
        var priority = Pick(Priorities.Reverse().Select(k => L(k)), 1);
        Add(options, date, 0); Add(options, time, 1); Add(options, priority, 2); form.Children.Add(options);
        var notes = new TextBox { MinHeight = 60, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap };
        form.Children.Add(Label(L("备注"), 12, Muted)); form.Children.Add(notes);
        var tags = new TextBox(); form.Children.Add(Label(L("标签"), 12, Muted)); form.Children.Add(tags);
        void Submit()
        {
            var p = QuickEntry.Parse(title.Text);
            Require(p.Text("title") != "", "请填写任务标题。");
            if (date.SelectedDate != null) p["day"] = Day(date.SelectedDate.Value);
            Require(Date(p.Text("day")) != null, "请选择截止日期。");
            p["priority"] ??= 2 - priority.SelectedIndex;
            if (p["due"] == null) p["due"] = Minutes(time.Text);
            p["notes"] ??= notes.Text;
            if (tags.Text.Trim() != "") p["tags"] = Tags(tags.Text, null);
            var dest = destinations[location.SelectedIndex];
            p["status"] = dest.line.Columns().Any(x => x.Num("id") == status) ? status : 0;
            Require(Change(() =>
            {
                if (dest.line != w.Current || (branch != null && branch != dest.branch))
                { w.Select(dest.line); branch = dest.branch.Text("id") == "main" ? null : dest.branch; }
                selected = w.Create(dest.branch, p);
            }));
            drafts.Remove(key);
        }
        if (anchor != null)
        {
            var popup = new Popup { PlacementTarget = anchor, Placement = PlacementMode.Bottom, StaysOpen = false, AllowsTransparency = true };
            var error = Label("", 11, Tone(4)); error.Visibility = Visibility.Collapsed;
            void AddTask(bool more)
            {
                try
                {
                    Submit();
                    popup.IsOpen = false;
                    if (more) Dispatcher.BeginInvoke(() => Compose(status));
                }
                catch (InvalidDataException ex)
                {
                    error.Text = L(ex.Message); error.Visibility = Visibility.Visible;
                    if (date.SelectedDate == null) date.Focus();
                }
            }
            form.Children.Add(error);
            var buttons = Stack(true);
            buttons.Children.Add(Btn(L("取消"), () => popup.IsOpen = false));
            buttons.Children.Add(Btn(L("新建任务"), () => AddTask(false), true));
            form.Children.Add(buttons);
            var card = Box(form, Tint(status), 12, 14); card.Width = 318;
            card.Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 16, ShadowDepth = 2, Opacity = .18 };
            card.Margin = new Thickness(10); popup.Child = card;
            popup.Opened += (_, _) => { title.Focus(); title.CaretIndex = title.Text.Length; };
            card.PreviewKeyDown += (_, e) =>
            {
                if (e.Key == Key.Escape) { popup.IsOpen = false; e.Handled = true; }
                if (e.Key == Key.Return && !notes.IsKeyboardFocused)
                { e.Handled = true; AddTask(Keyboard.Modifiers == ModifierKeys.Control); }
            };
            popup.IsOpen = true; return;
        }
        var dialog = Dialog(L("新建任务"), form, Submit, L("新建任务"));
        dialog.Loaded += (_, _) => { title.Focus(); title.CaretIndex = title.Text.Length; };
        dialog.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.Enter || Keyboard.Modifiers != ModifierKeys.Control) return;
            e.Handled = true;
            try { Submit(); title.Clear(); notes.Clear(); tags.Clear(); title.Focus(); }
            catch (Exception ex) { MessageBox.Show(dialog, L(ex.Message), "Daypick"); }
        };
        dialog.ShowDialog();
    }
    int Minutes(string input)
    {
        Require(TimeOnly.TryParseExact(input, "H:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out var t), "请输入有效时间，例如 18:30");
        return t.Hour * 60 + t.Minute;
    }
    JsonArray Tags(string raw, JsonObject? t)
    {
        var old = w.StoryLines.SelectMany(l => Cards(l)).SelectMany(c => c.Item.Rows("tags"));
        return raw.Split([',', '，'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Distinct(StringComparer.OrdinalIgnoreCase).Select((name, i) => t.Rows("tags").Concat(old)
                .FirstOrDefault(x => string.Equals(name, x.Text("name"), StringComparison.OrdinalIgnoreCase)) ?? Obj(new { name, color = Data.Colors[i % Data.Colors.Length] })).Copies();
    }
    FrameworkElement Inspector()
    {
        var form = Stack();
        form.Children.Add(Dock(Label(L("任务详情"), 16, Ink, true), Btn("×", () => { if (Flush()) { details = false; Render(); } }), System.Windows.Controls.Dock.Right));
        if (selected is not Card c) return form;
        var t = c.Item;
        if (c.Locked)
        {
            form.Children.Add(Label(L("只读"), 12, Muted));
            form.Children.Add(Label(t.Text("title"), 15, Ink, true)); form.Children.Add(Label(c.Path));
            form.Children.Add(Label(t.Text("notes"))); form.Children.Add(Label(t.Text("day") + " " + L(Priorities[t.Num("priority")])));
            form.Children.Add(Label(string.Join(" · ", t.Rows("tags").Select(x => x.Text("name")))));
            return Scroll(form);
        }
        var choices = Destinations();
        var path = Pick(choices.Select(x => x.path), choices.FindIndex(x => x.branch == c.Branch), i =>
        {
            var dest = choices[i];
            Change(() => { w.Remove(c, dest.line, dest.branch); selected = null; details = false; });
        });
        form.Children.Add(path);
        var title = new TextBox { Text = t.Text("title"), FontSize = 14, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
        var notes = new TextBox { Text = t.Text("notes"), TextWrapping = TextWrapping.Wrap, AcceptsReturn = true, MinHeight = 95 };
        var time = new TextBox { Text = DateTime.Today.AddMinutes(t.Num("due")).ToString("HH:mm", CultureInfo.InvariantCulture) };
        var tags = new TextBox { Text = string.Join(", ", t.Rows("tags").Select(a => a.Text("name"))) };
        var date = new DatePicker { SelectedDate = c.Deadline, VerticalAlignment = VerticalAlignment.Center };
        void Field(string key, UIElement field)
        {
            var caption = Label(L(key), 12, Muted); caption.Margin = new Thickness(4, 14, 0, 4);
            form.Children.Add(caption); form.Children.Add(field);
        }
        form.Children.Add(title);
        Field("备注", notes);
        var deadline = GridOf(0, 64); Add(deadline, date, 0); Add(deadline, time, 1);
        Field("截止日期", deadline);
        date.SelectedDateChanged += (_, _) => Change(() => w.Edit(c, Obj(new { day = date.SelectedDate is DateTime d ? Day(d) : "" })));
        Field("优先级", Pick(Priorities.Reverse().Select(k => "⚑ " + L(k)), 2 - (int)t.Num("priority"), i => Change(() => w.Edit(c, Obj(new { priority = 2 - i })))));
        var cols = c.Line.Columns().ToList();
        Field("状态", Pick(cols.Select(a => Icons[a.Text("icon")] + " " + ColumnName(a)), cols.FindIndex(a => a.Num("id") == c.Status),
            i => Change(() => w.Edit(c, Obj(new { status = cols[i].Num("id") })))));
        Field("标签", tags);
        Field("执行人", Btn(t.People().Any() ? string.Join(", ", t.People().Select(Person)) : L("未指派"), () => Assign(c)));
        foreach (var field in new[] { title, notes, time, tags }) field.TextChanged += (_, _) =>
        {
            debounce.Stop();
            bool saveDraft()
            {
                try
                {
                    Require(!string.IsNullOrWhiteSpace(title.Text), "请填写任务标题。");
                    var patch = Obj(new { title = title.Text, notes = notes.Text, due = Minutes(time.Text) });
                    if (tags.Text != string.Join(", ", t.Rows("tags").Select(a => a.Text("name"))))
                        patch["tags"] = tags.Text.Trim() == "" ? null : Tags(tags.Text, t);
                    return Change(() => w.Edit(c, patch), true, true, false);
                }
                catch (Exception ex) { pending = saveDraft; Warn(ex); return false; }
            }
            pending = saveDraft;
            debounce.Start();
        };
        var del = Btn(L("删除任务"), () =>
        {
            if (Confirm(L("删除任务") + " · " + t.Text("title") + "?") && Change(() => { w.Remove(c); selected = null; details = false; }))
                Toast(L("删除任务"), true);
        });
        del.Foreground = Tone(4); del.Margin = new Thickness(0, 20, 0, 0); form.Children.Add(del);
        return Scroll(form);
    }
    void ManageTags()
    {
        var tags = w.StoryLines.Where(l => !l.Archived()).SelectMany(l => Cards(l)).SelectMany(c => c.Item.Rows("tags"))
            .DistinctBy(t => t.Text("name"), StringComparer.OrdinalIgnoreCase).ToList();
        var i = Choose(L("管理标签"), tags.Select(t => t.Text("name")).ToArray());
        if (i < 0) return;
        string name = tags[i].Text("name");
        var form = Stack();
        var field = new TextBox { Text = name };
        form.Children.Add(field);
        var colors = Pick(new[] { "红色", "橙色", "黄色", "绿色", "青色", "蓝色", "紫色", "粉色" }.Select(k => L(k)), Array.IndexOf(Data.Colors, tags[i].Text("color")));
        form.Children.Add(colors);
        var remove = new CheckBox { Content = L("删除标签"), Foreground = Ink, Margin = new Thickness(5) };
        form.Children.Add(remove);
        if (Dialog(L("编辑标签"), form, () => { }).ShowDialog() != true) return;
        if (remove.IsChecked == true && !Confirm(L("确定删除标签「{0}」？将影响 {1} 个任务。", name, w.Tagged(name).Count()))) return;
        Change(() => w.ChangeTag(name, remove.IsChecked == true ? null : field.Text.Trim(), Data.Colors[colors.SelectedIndex]));
    }
    void History()
    {
        var form = Stack();
        Window? dialog = null;
        foreach (var e in w.Current.Rows("events").Reverse().Where(e => branch == null || e.Text("branch") == branch.Text("id")))
        {
            if (selectedAssignees.Count > 0 && !(e["task"] is JsonObject task && task.MatchesAssignees(selectedAssignees)))
                continue;
            var label = e.Text("kind") + "   " + e.Text("title") + "  " + e["author"]?["github"].Text("login");
            if (e["task"] is JsonObject t)
            {
                var source = w.Current.Rows("branches").Concat(w.Current.Rows("history")).Find(e.Text("branch"))!;
                var b = Btn(label, () => { dialog!.Close(); Inspect(new Card(w.Current, source, t, true)); });
                b.HorizontalContentAlignment = HorizontalAlignment.Left; form.Children.Add(b);
            }
            else form.Children.Add(Label(label, 12, Muted));
        }
        dialog = Dialog(L("历史记录"), form, () => { }); dialog.ShowDialog();
    }
}
