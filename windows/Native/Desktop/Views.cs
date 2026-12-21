using System.Windows.Shapes;
using System.Windows.Controls.Primitives;
namespace Daypick;

sealed partial class Shell
{
    int period = 2, grouping;
    DateTime cursor = DateTime.Today;
    DateTime? heatDay;
    UIElement Graph(List<Card> cards)
    {
        var lanes = w.Current.Rows("branches").Where(b => branch == null || branch == b).ToList();
        if (branch == null)
            foreach (var closed in w.Current.Rows("history").Where(b => b.Text("state") == "completed"))
            {
                lanes.Add(closed);
                cards.AddRange(closed.Rows("tasks").Where(t => t.MatchesAssignees(selectedAssignees))
                    .Select(t => new Card(w.Current, closed, t, true)));
            }
        var dates = cards.SelectMany(c => new[] { c.Deadline, c.Item.Created() }).OfType<DateTime>().Distinct().Order().ToList();
        var positions = new Dictionary<DateTime, double>();
        double width = 60;
        foreach (var date in dates)
        {
            var count = cards.Where(c => (c.Deadline ?? c.Item.Created()) == date).GroupBy(c => c.Branch).Select(g => g.Count()).DefaultIfEmpty().Max();
            positions[date] = width;
            width += Math.Max(94, count * 38 + 24);
        }
        var unknown = cards.Any(c => c.Item.Created() == null);
        double undated = width;
        width += 64 + cards.Count(c => c.Deadline == null && c.Item.Created() == null) * 40;
        width = Math.Max(width, 380);
        var canvas = new Canvas { Width = width, Height = 120 + lanes.Count * 82, HorizontalAlignment = HorizontalAlignment.Center };
        void At(UIElement item, double x, double y) { Canvas.SetLeft(item, x); Canvas.SetTop(item, y); canvas.Children.Add(item); }
        int year = 0;
        foreach (var d in dates)
        {
            At(Label(d.ToString(year == d.Year ? "M.d" : "yyyy.M.d"), 11, Muted), positions[d] - 23, 4);
            year = d.Year;
            At(new Line { Y2 = canvas.Height - 54, Stroke = Fill, StrokeThickness = 1 }, positions[d], 32);
        }
        var legend = new WrapPanel();
        double main = 82 + Math.Floor(lanes.Count / 2d) * 82;
        for (int i = 0; i < lanes.Count; i++)
        {
            var b = lanes[i];
            bool closed = b.Text("state") == "completed";
            var color = closed ? Muted : i == 0 && branch == null ? Accent : Tone(b.Num("colorSlot", i));
            double y = main + (i % 2 == 0 ? 1 : -1) * ((i + 1) / 2) * 82;
            var sequence = cards.Where(c => c.Branch == b).OrderBy(c => c.Item.Created()).ToList();
            double X(Card c) => (c.Deadline ?? c.Item.Created()) is DateTime d ? positions[d] : undated;
            double start = sequence.Count == 0 ? 60 : sequence.Min(X);
            double finish = sequence.Count == 0 ? width - 60 : sequence.Max(X);
            var line = new StreamGeometry();
            using (var p = line.Open())
            {
                if (i == 0) p.BeginFigure(new Point(18, y), false, false);
                else
                {
                    double from = Math.Max(8, start - 88);
                    p.BeginFigure(new Point(from, main), false, false);
                    p.BezierTo(new Point((from + start) / 2, main), new Point((from + start) / 2, y), new Point(start, y), true, true);
                }
                if (closed)
                {
                    p.LineTo(new Point(finish, y), true, true);
                    p.BezierTo(new Point(finish + 45, y), new Point(finish + 45, main), new Point(finish + 88, main), true, true);
                }
                else p.LineTo(new Point(width - 20, y), true, true);
            }
            At(new System.Windows.Shapes.Path { Data = line, Stroke = color, StrokeThickness = 2.4 }, 0, 0);
            foreach (var group in sequence.GroupBy(X))
            {
                int n = 0;
                foreach (var c in group)
                {
                    var col = c.Line.Columns().First(x => x.Num("id") == c.Status);
                    var mark = Btn(Icons[col.Text("icon")], () => Inspect(c), false, c.Item.Text("title"));
                    mark.Background = Tint(c.Status); mark.Foreground = Tone(c.Status); mark.Width = 32; mark.Height = 32;
                    mark.Padding = new Thickness(0); mark.FontSize = 16; mark.ToolTip = Box(Label(c.Item.Text("title") + "\n" + c.Item.Text("notes"), 13, Ink, true), Tint(c.Status));
                    At(mark, group.Key - 18 + n++ * 38, y - 18);
                }
            }
            legend.Children.Add(Label($"●  {(b.Text("id") == "main" ? LineName(w.Current) : b.Text("name"))}  {sequence.Count}    ", 12, color, true));
        }
        var footer = Stack();
        if (unknown) footer.Children.Add(Label(L("部分任务未记录创建时间"), 11, Muted));
        var statuses = new WrapPanel();
        foreach (var col in w.Current.Columns())
            statuses.Children.Add(Label($"{Icons[col.Text("icon")]} {ColumnName(col)}  {cards.Count(c => c.Status == col.Num("id"))}   ", 12, Tone(col.Num("id"))));
        footer.Children.Add(statuses); footer.Children.Add(legend);
        return Dock(Scroll(canvas, true, true), footer, System.Windows.Controls.Dock.Bottom);
    }
    UIElement Calendar(List<Card> cards)
    {
        var header = Stack(); var nav = Stack(true);
        void Shift(int n) { cursor = period == 2 ? cursor.AddMonths(n) : cursor.AddDays(period == 1 ? n * 7 : n); Render(); }
        nav.Children.Add(Btn("‹", () => Shift(-1))); nav.Children.Add(Btn(L("今天"), () => { cursor = DateTime.Today; Render(); }));
        nav.Children.Add(Btn("›", () => Shift(1))); nav.Children.Add(Label(cursor.ToString(period == 2 ? "yyyy.MM" : "yyyy.MM.dd"), 15, Ink, true));
        var choices = Stack(true);
        foreach (var i in Enumerable.Range(0, 3))
            choices.Children.Add(Btn(L(new[] { "日", "周", "月" }[i]), () => { period = i; Render(); }, period == i));
        header.Children.Add(Dock(nav, choices, System.Windows.Controls.Dock.Right));
        DateTime Monday(DateTime d) => d.AddDays(-(((int)d.DayOfWeek + 6) % 7));
        var first = period == 2 ? Monday(new DateTime(cursor.Year, cursor.Month, 1)) : period == 1 ? Monday(cursor) : cursor;
        int count = period == 0 ? 1 : 7;
        var labels = new UniformGrid { Columns = count };
        var culture = CultureInfo.GetCultureInfo(lang.Current);
        for (int i = 0; i < count; i++) labels.Children.Add(Label(first.AddDays(i).ToString(period == 2 ? "ddd" : "M.d ddd", culture), 12, Muted, true));
        header.Children.Add(Box(labels, Fill, 4, 9));
        var grid = Stack();
        int rows = period switch { 0 => 24, 1 => 1, _ => ((new DateTime(cursor.Year, cursor.Month, 1).AddMonths(1).AddDays(-1) - first).Days / 7) + 1 };
        for (int r = 0; r < rows; r++)
        {
            var row = new UniformGrid { Columns = count };
            for (int j = 0; j < count; j++)
            {
                int hour = r;
                var day = first.AddDays(period == 0 ? 0 : r * 7 + j);
                var items = Stack();
                items.Children.Add(Label(period == 0 ? $"{r:00}:00" : day.Day.ToString(), 12, day == DateTime.Today ? Accent : Muted, true));
                foreach (var c in cards.Where(c => c.Deadline == day && (period != 0 || c.Item.Num("due") / 60 == hour)).OrderBy(c => c.Item.Num("due")))
                {
                    var text = day.AddMinutes(c.Item.Num("due")).ToString("HH:mm") + "  " + c.Item.Text("title");
                    var task = Btn(text, () => Inspect(c)); task.Content = Label(text, 11, Ink);
                    task.HorizontalContentAlignment = HorizontalAlignment.Stretch;
                    task.Background = Tint(c.Status); task.Padding = new Thickness(2);
                    if (!c.Locked) Drag(task, "Daypick.Task", c);
                    items.Children.Add(task);
                }
                var cell = Box(items, day == DateTime.Today ? Active : period == 2 && day.Month != cursor.Month ? Surface : Fill, 3, 10);
                cell.Margin = new Thickness(2); cell.MinHeight = period switch { 0 => 50, 1 => 430, _ => 92 };
                if (!w.Current.Archived()) OnDropOf<Card>(cell, "Daypick.Task", c => Change(() => w.Edit(c, Obj(new
                {
                    day = Day(day),
                    due = period == 0 ? hour * 60 + c.Item.Num("due") % 60 : c.Item.Num("due")
                }))));
                row.Children.Add(cell);
            }
            grid.Children.Add(row);
        }
        return Dock(Scroll(grid), header);
    }
    UIElement Heatmap(List<Card> cards)
    {
        var panel = Stack(); var nav = Stack(true);
        void Year(int n) { cursor = cursor.AddYears(n); heatDay = null; Render(); }
        nav.Children.Add(Btn("‹", () => Year(-1))); nav.Children.Add(Label(cursor.Year.ToString(), 15, Ink, true)); nav.Children.Add(Btn("›", () => Year(1)));
        var annual = cards.Where(c => c.Deadline == null || c.Deadline.Value.Year == cursor.Year).ToList();
        nav.Children.Add(Label(L("截止日期") + "  " + annual.Count(c => c.Deadline != null), 12, Muted));
        panel.Children.Add(nav);
        int band = Math.Max(2, Cards(w.Current, branch).Where(c => c.Item.MatchesAssignees(selectedAssignees))
            .SelectMany(c => c.Item.People()).Select(p => p.Num("id")).Distinct().Count());
        var first = new DateTime(cursor.Year, 1, 1);
        int shift = ((int)first.DayOfWeek + 6) % 7;
        var calendar = new Canvas { Width = 968, Height = 158 };
        for (var d = first; d.Year == first.Year; d = d.AddDays(1))
        {
            var date = d; int index = d.DayOfYear - 1 + shift;
            int count = cards.Count(c => c.Covers(date));
            double x = 18 * (index / 7);
            if (d.Day == 1)
            {
                var caption = Label(d.Month.ToString(), 11, Muted);
                Canvas.SetLeft(caption, x); calendar.Children.Add(caption);
            }
            var day = Btn("", () => { heatDay = heatDay == date ? null : date; Render(); }, false, Day(d) + " · " + count);
            day.Width = day.Height = day.MinHeight = 15; day.Margin = day.Padding = new Thickness(0);
            day.Background = heatDay == date ? Ink : count == 0 ? Fill : Paint(new[] { "#FBD79B", "#FFA954", "#F27E24", "#C74C09" }[Math.Min(3, (count - 1) / band)]);
            Canvas.SetLeft(day, x); Canvas.SetTop(day, 24 + (index % 7) * 18); calendar.Children.Add(day);
        }
        panel.Children.Add(Scroll(calendar, true));
        var modes = Stack(true);
        foreach (var i in Enumerable.Range(0, 3))
            modes.Children.Add(Btn(L(new[] { "执行人", "优先级", "状态" }[i]), () => { grouping = i; Render(); }, grouping == i));
        if (heatDay != null) modes.Children.Add(Btn(Day(heatDay.Value) + " ×", () => { heatDay = null; Render(); }));
        panel.Children.Add(modes);
        var visible = heatDay is DateTime dayOnly ? cards.Where(c => c.Covers(dayOnly)) : annual;
        IEnumerable<string> Groups(Card c) => grouping switch
        {
            0 => c.Item.People().Select(Person).DefaultIfEmpty(L("未指派")),
            1 => [L(Priorities[c.Item.Num("priority")])],
            _ => [ColumnName(c.Line.Columns().First(col => col.Num("id") == c.Status))]
        };
        var grouped = visible.SelectMany(c => Groups(c).Select(g => (key: g, card: c))).GroupBy(x => x.key);
        var order = grouping == 2 ? w.Current.Columns().Select(ColumnName).ToList() : Priorities.Reverse().Select(p => L(p)).ToList();
        foreach (var g in grouped.OrderBy(g => order.IndexOf(g.Key)))
        {
            panel.Children.Add(Label(g.Key + "   " + g.Count(), 14, Ink, true));
            var tiles = new WrapPanel();
            foreach (var entry in g) { var tile = Tile(entry.card); tile.Width = 236; tile.Margin = new Thickness(4); tiles.Children.Add(tile); }
            panel.Children.Add(tiles);
        }
        return Scroll(panel);
    }
}
