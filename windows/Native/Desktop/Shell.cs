using System.Windows.Controls.Primitives;

namespace Daypick;

sealed partial class Shell : Window
{
    Workspace w;
    readonly Languages lang;
    readonly string[] pages = ["看板", "主支线图", "热力图", "日历"];
    readonly string[] symbols = ["▥", "⑂", "▦", "▣"];
    readonly Grid center = new(), left = new(), right = new();
    readonly ContentControl bar = new(), notice = new();
    readonly DispatcherTimer hide = new() { Interval = TimeSpan.FromSeconds(4) };
    int page, filter = -1;
    bool sidebar = true, details;
    JsonObject? branch, undo;
    Card? selected;
    readonly HashSet<string> folded = [];
    readonly Dictionary<(string, string, long), string> drafts = new();
    bool busy;
    public Shell(Workspace workspace, Languages languages)
    {
        w = workspace; lang = languages;
        Title = "Daypick"; Width = 1320; Height = 850; MinWidth = 890; MinHeight = 600;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        FontFamily = new FontFamily("Segoe UI Variable, Segoe UI, Microsoft YaHei UI"); FontSize = 12;
        var host = GridOf(-1, 0, -1);
        bar.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Add(host, left, 0); Add(host, center, 1); Add(host, right, 2);
        left.Width = right.Width = 244;
        center.Margin = new Thickness(8, 0, 8, 0);
        var root = new Grid { Margin = new Thickness(10, 4, 10, 12) };
        root.Children.Add(Dock(host, bar));
        notice.HorizontalAlignment = HorizontalAlignment.Right; notice.VerticalAlignment = VerticalAlignment.Top;
        notice.Margin = new Thickness(0, 52, 10, 0); notice.MaxWidth = 390;
        root.Children.Add(notice); Content = root;
        hide.Tick += (_, _) => { hide.Stop(); notice.Content = null; };
        SizeChanged += (_, _) => Panels();
        PreviewKeyDown += (_, e) =>
        {
            if (busy) return;
            if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.F)
            { e.Handled = true; Guard(Search); }
            if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.N)
            { e.Handled = true; Guard(() => Compose(0)); }
            if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.Z && Keyboard.FocusedElement is not TextBox)
            { e.Handled = true; Guard(Undo); }
            if (e.Key == Key.Escape && details) { details = false; Render(); }
        };
        Closing += (_, e) => { if (busy || !Flush()) e.Cancel = true; };
        debounce.Tick += (_, _) => { if (Flush()) DrawCenter(); };
        Render();
        StartMonitoring();
#if !DAYPICK_SMOKE
        Activated += (_, _) => CheckPublicUpdates();
#endif
    }
    void Search()
    {
        if (Ask(L("搜索")) is not string term) return;
        var matches = w.StoryLines.SelectMany(l => Cards(l)).Where(c =>
            (c.Item.Text("title") + " " + c.Item.Text("notes") + " " + c.Path).Contains(term, StringComparison.CurrentCultureIgnoreCase)).ToArray();
        int i = Choose(L("搜索"), matches.Select(c => c.Item.Text("title") + " · " + c.Path).ToArray());
        if (i >= 0) { Navigate(matches[i].Line); Inspect(matches[i]); }
    }
    void Panels()
    {
        left.Visibility = sidebar && (!details || ActualWidth >= 1064) ? Visibility.Visible : Visibility.Collapsed;
        right.Visibility = details ? Visibility.Visible : Visibility.Collapsed;
    }
    void Toast(string message, bool canUndo = false)
    {
        hide.Stop();
        FrameworkElement body = Label(message, 12, Ink, true);
        if (canUndo) body = Dock(body, Btn(L("撤销"), Undo, true), System.Windows.Controls.Dock.Right);
        notice.Content = Box(body, Fill, 10);
        hide.Start();
    }
    void Undo()
    {
        if (busy || !Flush() || undo == null) return;
        undo["account"] = w.State["account"]?.DeepClone();
        var previous = new Workspace(undo); Storage.Save(previous); w = previous;
        undo = null; notice.Content = null; ClearSelection(); Render(); QueueSync();
    }
    void ClearSelection()
    {
        branch = null; selected = null; details = false; heatDay = null;
    }
    bool Change(Action act, bool edit = true, bool reversible = true, bool redraw = true)
    {
        if (busy || !Flush()) return false;
        var backup = w.State.DeepClone().AsObject();
        var link = w.Link;
        try
        {
            act();
            if (edit && link != null && link.Parent != null) link["dirty"] = true;
            Storage.Save(w);
        }
        catch (Exception ex)
        {
            w = new Workspace(backup); ClearSelection(); Render(); Warn(ex); return false;
        }
        if (!edit && w.Current.Story() != new Workspace(backup).Current.Story()) undo = null;
        if (edit)
        {
            undo = reversible ? backup : null;
            QueueSync();
        }
        if (redraw) Render();
        return true;
    }
    void Render()
    {
        if (!Flush()) return;
        Language = System.Windows.Markup.XmlLanguage.GetLanguage(lang.Current switch
        {
            "zh-Hans" => "zh-CN",
            "zh-Hant" => "zh-TW",
            _ => "en-US"
        });
        Background = Paint(Dark ? "#151517" : "#F0F1F5"); Foreground = Ink;
        var resources = Application.Current.Resources;
        resources["Ink"] = Ink; resources["Fill"] = Fill;
        if (branch != null && !w.Current.Rows("branches").Contains(branch)) branch = null;
        if (selected != null && !w.Lines.Contains(selected.Line)) selected = null;
        UpdateAssigneeFilterScope();
        bar.Content = Toolbar();
        left.Children.Clear(); left.Children.Add(Box(Sidebar(), Surface));
        DrawTaskPanels();
        Panels();
    }
    void DrawTaskPanels()
    {
        if (selectedAssignees.Count > 0 && selected?.Item.MatchesAssignees(selectedAssignees) != true)
            selected = details ? Scope().FirstOrDefault() : null;
        DrawCenter();
        right.Children.Clear(); right.Children.Add(Box(Inspector(), Surface, 12));
    }
    List<Card> Scope() => Cards(w.Current, branch).Where(c => c.Item.MatchesAssignees(selectedAssignees) &&
        (page is not (0 or 2) || filter < 0 || c.Item.Num("priority") == filter)).ToList();
    void DrawCenter()
    {
        center.Children.Clear();
        var head = Stack(true); head.Margin = new Thickness(0, 0, 0, 8);
        head.Children.Add(Label(LineName(w.Current) + (branch == null ? "" : "    /    " + branch.Text("name")), 14, Ink, true));
        var actions = Stack(true);
        if (page is 0 or 2) actions.Children.Add(PopupButton(filter < 0 ? "⚑" : "⚑ " + L(Priorities[filter]), () =>
            new[] { -1, 2, 1, 0 }.Select(i => (i < 0 ? L("全部") : L(Priorities[i]), (Action)(() => { filter = i; Render(); }))).ToArray(), L("优先级")));
        actions.Children.Add(Btn("↶", Undo, false, L("撤销")));
        if (page != 0 && !w.Current.Archived()) actions.Children.Add(Btn("＋", () => Compose(0), true, L("新建任务")));
        var cards = Scope();
        UIElement view = page switch { 0 => Board(cards), 1 => Graph(cards), 2 => Heatmap(cards), _ => Calendar(cards) };
        if (w.Current.Archived() && !w.StoryLines.Any(l => !l.Archived()))
        {
            var empty = Stack(true);
            empty.Children.Add(Label(L("所有主线已归档"), 12, Muted));
            empty.Children.Add(Btn("＋ " + L("新建主线"), () => NewLine(true), true));
            view = Dock(view, empty);
        }
        center.Children.Add(Box(Dock(view, Dock(head, actions, System.Windows.Controls.Dock.Right)), Surface, 14));
    }
    string LineName(JsonObject l) => l.Text("lineName", L("默认主线"));
    string ColumnName(JsonObject c) => c.Num("id") < 3 && c.Text("name") == Statuses[c.Num("id")] ? L(c.Text("name")) : c.Text("name");
    FrameworkElement Toolbar()
    {
        var grid = GridOf(0, -1, 0); grid.Margin = new Thickness(0, 4, 0, 10);
        var a = Stack(true);
        a.Children.Add(Btn("◧", () => { if (details && ActualWidth < 1064) { details = false; sidebar = true; } else sidebar = !sidebar; Panels(); }, false, L("显示边栏")));
        var story = PopupButton(w.Current.Text("name") + "  ⌄", Stories); story.MaxWidth = 200; a.Children.Add(story);
        a.Children.Add(AssigneeFilterButton());
        Add(grid, a, 0);
        var mid = Stack(true);
        for (int i = 0; i < 4; i++)
        {
            var index = i;
            var button = Btn(symbols[i] + (page == i ? "  " + L(pages[i]) : ""), () => { page = index; Render(); }, page == i, L(pages[i]));
            button.FontSize = 14; button.MinWidth = 42;
            button.PreviewKeyDown += (_, e) =>
            {
                if (e.Key is not (Key.Left or Key.Right)) return;
                e.Handled = true; page = (index + (e.Key == Key.Right ? 1 : 3)) % 4; Render();
                ((Button)((StackPanel)((Border)((Grid)bar.Content).Children[1]).Child).Children[page]).Focus();
            };
            mid.Children.Add(button);
        }
        Add(grid, Box(mid, Surface, 2, 18), 1);
        var end = Stack(true); end.HorizontalAlignment = HorizontalAlignment.Right;
        if (w.Link != null) end.Children.Add(Btn(incoming.Contains(w.Current.Story()) ? "↻ 🔴" : "↻", () => SyncSelected(), false, L("更新")));
        end.Children.Add(Btn("◨", () => { details = !details; selected ??= Scope().FirstOrDefault(); Render(); }, details, L("任务详情")));
        end.Children.Add(PopupButton((w.User.Text("login", "◎")) + (invitations > 0 ? " 🔴" : ""), AccountMenu, L("账号")));
        Add(grid, end, 2); return grid;
    }
    (string, Action)[] Stories()
    {
        var list = new List<(string, Action)>();
        foreach (var g in w.Lines.GroupBy(l => l.Story()))
        {
            var target = g.FirstOrDefault(x => !x.Archived()) ?? g.First();
            var link = w.State.Rows("links").Find(g.Key);
            list.Add(((g.Key == w.Current.Story() ? "✓  " : "") + target.Text("name") + "   ·   " + (link == null ? L("本机") : link.Text("repo")), () => Navigate(target)));
        }
        list.Add((L("新增故事"), () => NewLine(false)));
        list.Add((L("新建主线"), () => NewLine(true)));
        if (w.Link == null)
        {
            list.Add((L("编辑故事"), () =>
            {
                if (Ask(L("编辑故事"), w.Current.Text("name")) is string name)
                    Change(() =>
                    {
                        Require(!w.Lines.Any(l => l.Story() != w.Current.Story() && l.Text("name") == name), "故事名称已存在。");
                        long now = Now; foreach (var l in w.StoryLines) { l["name"] = name; l["nameChangedAt"] = now; }
                    });
            }
            ));
            list.Add((L("关联仓库"), Publish));
            list.Add((L("删除故事"), () => RemoveStory(false)));
        }
        else if (Connected(w.Link).Num("repositoryOwner") == w.User.Num("id"))
        {
            list.Add((L("编辑故事"), () => Run(() => ManageShared(false))));
            list.Add((L("删除故事"), () => Run(() => ManageShared(true))));
        }
        else list.Add((L("退出故事"), () => RemoveStory(true)));
        return list.ToArray();
    }
    async Task ManageShared(bool delete)
    {
        var link = w.Link!;
        var r = Connected(link);
        var repo = OpenRepo(r);
        var info = await repo.Info(r.Num("id"));
        Require(info["owner"].Num("id") == w.User.Num("id") && info["permissions"]?["push"]?.GetValue<bool>() == true,
            "仅仓库所有者可以修改此故事。");
        if (delete)
        {
            Require(link["dirty"]?.GetValue<bool>() != true, "请核对仓库并先同步待提交修改。");
            if (!Confirm(L("删除故事") + " · " + w.Current.Text("name") + " · " + r.Text("name") + "?")) return;
            await repo.Load();
            Storage.Backup(w);
            await repo.RemoveStory(link.Text("id"), link.ArrayOf("base"));
            RemoveLocal();
        }
        else if (Ask(L("编辑故事"), w.Current.Text("name")) is string name)
        {
            Require(!w.Lines.Any(l => l.Story() != w.Current.Story() && l.Text("name") == name), "故事名称已存在。");
            var now = Now;
            foreach (var line in w.StoryLines) { line["name"] = name; line["nameChangedAt"] = now; }
            link["dirty"] = true;
            QueueSync();
        }
    }
    void RemoveStory(bool leave)
    {
        if (!Confirm(L(leave ? "退出故事" : "删除故事") + " · " + w.Current.Text("name") + "?")) return;
        Storage.Backup(w);
        Change(RemoveLocal, false);
    }
    void RemoveLocal()
    {
        var lines = w.StoryLines.ToArray();
        incoming.Remove(w.Current.Story());
        if (w.Link is JsonObject link) w.State.ArrayOf("links").Remove(link);
        foreach (var l in lines) w.State.ArrayOf("lines").Remove(l);
        if (!w.Lines.Any()) w.NewLine(L("我的故事"), false);
        w.Select(w.Lines.First()); ClearSelection(); undo = null;
    }
    void Navigate(JsonObject l, JsonObject? b = null)
    {
        Change(() => { ClearSelection(); w.Select(l); branch = b; }, false);
    }
    void NewLine(bool sibling)
    {
        if (Ask(L(sibling ? "新建主线" : "新增故事")) is string name)
            Change(() => { w.NewLine(name, sibling); ClearSelection(); }, sibling);
    }
    FrameworkElement Sidebar()
    {
        var body = Stack();
        foreach (var l in w.StoryLines.OrderBy(x => x.Archived()))
        {
            var id = l.Text("id");
            bool expanded = !folded.Contains(id);
            var toggle = Btn(l.Archived() ? "◫" : expanded ? "⌄" : "›", () => { if (!folded.Add(id)) folded.Remove(id); Render(); });
            toggle.Padding = new Thickness(5);
            var row = LineRow(l, null, LineName(l), Cards(l).Count());
            body.Children.Add(Dock(row, toggle, System.Windows.Controls.Dock.Left));
            if (!expanded) continue;
            foreach (var b in l.Rows("branches").Skip(1))
            {
                var child = LineRow(l, b, b.Text("name"), b.Own().Count()); child.Margin = new Thickness(30, 0, 0, 0);
                body.Children.Add(child);
            }
        }
        var top = Label(L(pages[page]), 19, Ink, true); top.Margin = new Thickness(12, 14, 0, 18);
        var bottom = Stack();
        bottom.Children.Add(Btn(L("管理标签"), ManageTags));
        bottom.Children.Add(Btn(L("历史记录"), History));
        return Dock(Dock(Scroll(body), bottom, System.Windows.Controls.Dock.Bottom), top);
    }
    FrameworkElement LineRow(JsonObject l, JsonObject? b, string name, int count)
    {
        var active = l == w.Current && b == branch;
        var pick = Btn(name, () => Navigate(l, b), active);
        pick.HorizontalContentAlignment = HorizontalAlignment.Left;
        var label = Label((b == null ? "" : "●  ") + name, 13, b == null ? Ink : Tone(b.Num("colorSlot")), active);
        label.TextWrapping = TextWrapping.NoWrap; label.TextTrimming = TextTrimming.CharacterEllipsis;
        pick.Content = label;
        if (l.Archived()) return pick;
        var more = PopupButton(count.ToString(), () => LineActions(l, b), L("更多操作"));
        more.Width = 34; more.Padding = new Thickness(1);
        var row = Dock(pick, more, System.Windows.Controls.Dock.Right);
        row.MouseEnter += (_, _) => more.Content = "⋯";
        row.MouseLeave += (_, _) => more.Content = count.ToString();
        return row;
    }
    (string, Action)[] LineActions(JsonObject l, JsonObject? b)
    {
        void Open() => Navigate(l, b);
        if (b == null) return [
            (L("新建支线"),()=>{if(Ask(L("新建支线")) is string s){Open();Change(()=>branch=w.Fork(s));}}),
            (L("编辑主线"),()=>{if(Ask(L("编辑主线"),LineName(l)) is string s)
                Change(()=>{l["lineName"]=s;l["lineNameChangedAt"]=Now;});}),
            (L("完成主线"),()=>{if(Confirm(L("将「{0}」归档？归档后不可恢复。",LineName(l)))){
                Open();if(Change(()=>{w.Archive();ClearSelection();},true,false))Toast(L("主线已归档 · 不可恢复"));}})];
        void Finish(string action, string title)
        {
            if (!Confirm(L(title) + " · " + b.Text("name") + "?")) return;
            Open(); Change(() => { w.CloseBranch(b, action); ClearSelection(); }, true, false);
        }
        return [
            (L("编辑支线"),()=>{if(Ask(L("编辑支线"),b.Text("name")) is string name){Open();Change(()=>w.RenameBranch(b,name));}}),
            (L("移动支线"),()=>{
                var targets=w.StoryLines.Where(x=>x!=l && !x.Archived()).ToList();
                int index=Choose(L("移动支线"),targets.Select(LineName).ToArray());
                if(index<0)return;
                Open(); Change(()=>w.MoveBranch(b,targets[index]));
            }),
            (L("完成支线"),()=>Finish("completed","完成支线")),
            (L("合并到主线"),()=>Finish("merge","合并到主线")),
            (L("删除支线"),()=>Finish("deleted","删除支线"))];
    }
}
