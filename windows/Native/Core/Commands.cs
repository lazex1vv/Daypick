namespace Daypick;

public record Card(JsonObject Line, JsonObject Branch, JsonObject Item, bool Snapshot = false)
{
    public string Id => Item.Text("id");
    public bool Locked => Snapshot || Line.Archived() || !Line.Rows("branches").Contains(Branch) || !Branch.Own().Contains(Item);
    public long Status => Item.Num("status");
    public string Path => Line.Text("lineName", "默认主线") + (Branch.Text("id") == "main" ? "" : " / " + Branch.Text("name"));
    public DateTime? Deadline => Date(Item.Text("day"));
    public bool Covers(DateTime day) => Deadline is DateTime d && day <= d && day >= (Item.Created() is DateTime c && c <= d ? c : d);
}

public sealed class Workspace(JsonObject state)
{
    public JsonObject State { get; } = state;
    public IEnumerable<JsonObject> Lines => State.Rows("lines");
    public JsonObject Current => Lines.Find(State.Text("selected")) ?? Lines.First();
    public IEnumerable<JsonObject> StoryLines => Lines.Where(l => l.Story() == Current.Story());
    public JsonObject? Link => State.Rows("links").Find(Current.Story());
    public JsonObject? User => State["account"]?["user"]?.AsObject();
    public void Select(JsonObject l) => State["selected"] = l.Text("id");
    public static Workspace Seed(Func<string, string> tr)
    {
        var w = new Workspace(Obj(new { lines = new object[0], repos = new object[0], links = new object[0], theme = "light" }));
        var l = w.NewLine(tr("快速上手"), false);
        var b = w.Fork(tr("跨设备协作"));
        var names = new[] { "给今天的任务加上标签", "拖动卡片到另一列", "打开 Daypick", "从 GitHub 加入团队故事" };
        for (int i = 0; i < names.Length; i++)
        {
            var tag = new[] { "练习", "看板", "入门", "协作" }[i];
            w.Create(i == 3 ? b : l.Rows("branches").First(), Obj(new
            {
                title = tr(names[i]),
                day = Day(DateTime.Today.AddDays(i == 3 ? 1 : 0)),
                due = 1080,
                priority = 1,
                status = i % 3,
                tags = new[] { new { name = tr(tag), color = Colors[i + 1] } }
            }));
        }
        return w;
    }
    public JsonObject NewLine(string name, bool sibling)
    {
        name = name.Trim();
        Require(name != "", "名称不能为空。");
        if (sibling) Require(!StoryLines.Any(l => l.Text("lineName", "默认主线") == name), "主线名称已存在。");
        else Require(!Lines.Any(l => l.Text("name") == name), "故事名称已存在。");
        var title = sibling ? Current.Text("name") : name;
        var l = Obj(new
        {
            id = Id(),
            name = title,
            branches = new[] { new { id = "main", name = "任务", tasks = new object[0] } },
            history = new object[0],
            events = new[] { new { id = Id(), kind = "root", branch = "main", title = $"创建故事「{title}」" } }
        });
        if (sibling)
        {
            l["spaceId"] = Current.Story(); l["lineName"] = name;
            if (Current["nameChangedAt"] != null) l["nameChangedAt"] = Current.Num("nameChangedAt");
        }
        State.ArrayOf("lines").Add(l);
        Select(l);
        return l;
    }
    public static IEnumerable<Card> Cards(JsonObject l, JsonObject? branch = null) =>
        l.Rows("branches").Where(b => branch == null || branch == b)
         .SelectMany(b => b.Own().Select(t => new Card(l, b, t))).OrderBy(c => c.Item.Rank());
    void Active(JsonObject line) => Require(!line.Archived() && StoryLines.Contains(line), "主线不存在或已归档，只可查看。");
    JsonObject Event(JsonObject l, JsonObject b, string kind, string title, JsonObject? t = null)
    {
        var e = Obj(new { id = Id(), branch = b.Text("id"), kind, title });
        if (t != null) e["task"] = t.DeepClone();
        if (User != null) e["author"] = Obj(new { github = new { id = User.Num("id"), login = User.Text("login") } });
        l.ArrayOf("events").Add(e);
        return e;
    }
    public JsonObject Fork(string name)
    {
        Active(Current);
        name = name.Trim();
        Require(name != "" && !Current.Rows("branches").Any(b => b.Text("name") == name), "请使用不同的支线名称。");
        var used = StoryLines.SelectMany(l => l.Rows("branches").Concat(l.Rows("history")).Select((b, i) => b.Num("colorSlot", i))).ToHashSet();
        int slot = 1; while (used.Contains(slot)) slot++;
        var b = Obj(new { id = Id(), name, @base = new object[0], tasks = new object[0], parallel = true, colorSlot = slot });
        Current.ArrayOf("branches").Add(b);
        Event(Current, b, "fork", $"创建支线「{name}」");
        return b;
    }
    public void RenameBranch(JsonObject b, string name)
    {
        Active(Current);
        name = name.Trim();
        Require(Current.Rows("branches").Skip(1).Contains(b) && name != "" &&
            !Current.Rows("branches").Any(x => x != b && x.Text("name") == name), "请使用不同的支线名称。");
        b["name"] = name; b["nameChangedAt"] = Now;
    }
    public void MoveBranch(JsonObject b, JsonObject target)
    {
        var source = Current;
        Active(source); Active(target);
        Require(source != target && source.Rows("branches").Skip(1).Contains(b));
        Require(!target.Rows("branches").Any(x => x.Text("name") == b.Text("name")), "目标主线已有同名支线。");
        var events = source.Rows("events").Where(e => e.Text("branch") == b.Text("id")).ToList();
        var required = b.Rows("tasks").Concat(b.Rows("base")).Concat(events.Select(e => e["task"]).OfType<JsonObject>())
            .Select(t => t.Num("status")).ToHashSet();
        foreach (var col in source.Columns().Where(c => required.Contains(c.Num("id"))))
            if (!target.Columns().Any(x => x.Num("id") == col.Num("id")))
                (target["columns"] ??= Defaults()).AsArray().Add(col.DeepClone());
        b.Remove("parentTaskId");
        source.ArrayOf("branches").Remove(b); target.ArrayOf("branches").Add(b);
        foreach (var e in events)
        {
            source.ArrayOf("events").Remove(e); target.ArrayOf("events").Add(e);
        }
        Select(target);
    }
    public IEnumerable<Card> Tagged(string name) => StoryLines.Where(l => !l.Archived()).SelectMany(l => Cards(l))
        .Where(c => c.Item.Rows("tags").Any(t => string.Equals(name, t.Text("name"), StringComparison.OrdinalIgnoreCase)));
    public void ChangeTag(string name, string? replacement, string color)
    {
        bool Matches(JsonNode? tag) => string.Equals(name, tag.Text("name"), StringComparison.OrdinalIgnoreCase);
        var cards = Tagged(name).ToList();
        if (replacement != null)
        {
            Require(!string.IsNullOrWhiteSpace(replacement) && Colors.Contains(color));
            Require(string.Equals(replacement, name, StringComparison.OrdinalIgnoreCase) || !Tagged(replacement).Any(), "标签名称已存在。");
        }
        foreach (var card in cards)
        {
            var tags = card.Item.Rows("tags").Where(t => replacement != null || !Matches(t)).Copies();
            foreach (var tag in tags.Where(Matches))
            {
                tag!["name"] = replacement;
                tag["color"] = color;
            }
            Edit(card, new JsonObject { ["tags"] = tags.Count == 0 ? null : tags });
        }
        foreach (var line in StoryLines.Where(l => !l.Archived()))
            if (line["tagPresets"] is JsonObject presets)
                foreach (var (_, preset) in presets)
                    if (Matches(preset?["tag"]))
                    {
                        preset!["tagChangedAt"] = Now;
                        if (replacement == null) preset.AsObject().Remove("tag");
                        else preset["tag"] = Obj(new { name = replacement, color });
                    }
    }
    public void Archive()
    {
        var l = Current;
        Active(l);
        Require(l.ArrayOf("branches").Count == 1 && Cards(l).All(c => c.Status == 2), "请先手动完成全部支线和任务。");
        l["lineArchivedAt"] = Now;
        Select(StoryLines.FirstOrDefault(x => !x.Archived()) ?? l);
    }
    public void CloseBranch(JsonObject b, string action)
    {
        var l = Current;
        Active(l);
        Require(l.Rows("branches").Skip(1).Contains(b));
        var name = b.Text("name");
        var entry = Obj(new { id = b.Text("id"), name, colorSlot = b.Num("colorSlot", l.ArrayOf("branches").IndexOf(b)), count = b.ArrayOf("tasks").Count });
        if (action == "merge")
        {
            var main = l.Rows("branches").First();
            Require(!b.Rows("base").Any() && !b.Own().Any(t => main.Rows("tasks").Find(t.Text("id")) != null),
                "两端有不兼容的修改，已保留两份数据。请导出备份后核对冲突。");
            foreach (var item in b.Own())
            {
                main.ArrayOf("tasks").Add(item.DeepClone());
                Clocks(main)[item.Text("id")] = Obj(new { added = Now });
            }
            var e = Event(l, main, "merge", $"合并「{name}」到空间任务");
            e["source"] = b.Text("id"); e["count"] = b.Num("count", b.ArrayOf("tasks").Count);
        }
        else
        {
            Require(action is "completed" or "deleted");
            if (action == "completed")
            {
                Require(b.Rows("tasks").All(t => t.Num("status") == 2), "请先手动完成全部支线和任务。");
                entry["tasks"] = b.ArrayOf("tasks").DeepClone();
            }
            entry["state"] = action;
            Event(l, b, action, (action == "completed" ? "完成" : "删除") + $"分支「{name}」");
        }
        l.ArrayOf("history").Insert(0, entry); l.ArrayOf("branches").Remove(b);
    }
    public void Column(JsonObject? column, string name, string icon)
    {
        var l = Current; Active(l);
        var cols = (l["columns"] ??= Defaults()).AsArray();
        name = name.Trim();
        Require(name != "" && !name.Contains('\n') && Icons.ContainsKey(icon), "请检查列表名称和图标。");
        var c = column == null ? Obj(new { id = Random.Shared.NextInt64(3, 1L << 50) }) : cols.Cast<JsonObject>().First(x => x.Num("id") == column.Num("id"));
        Require(!cols.Cast<JsonObject>().Any(x => x != c && string.Equals(x.Text("name"), name, StringComparison.OrdinalIgnoreCase)), "列表名称已存在。");
        if (column == null) cols.Add(c);
        if (c.Text("name") != name) { c["name"] = name; c["nameChangedAt"] = Now; }
        if (c.Text("icon") != icon) { c["icon"] = icon; c["iconChangedAt"] = Now; }
    }
    public void OrderColumn(long from, long target)
    {
        Active(Current);
        var ids = Current.Columns().Select(c => c.Num("id")).ToList();
        int i = ids.IndexOf(target);
        Require(i >= 0 && ids.Remove(from));
        ids.Insert(i, from);
        Current["columnOrder"] = JsonSerializer.SerializeToNode(ids);
        Current["columnOrderChangedAt"] = Now;
    }
    static JsonObject Clocks(JsonObject b) => (b["taskEdits"] ??= new JsonObject()).AsObject();
    static double Top(JsonObject line, long status) => Cards(line).Where(c => c.Status == status).Select(c => c.Item.Rank()).Append(0).Min() - 1;
    public Card Create(JsonObject branch, JsonObject patch)
    {
        Active(Current);
        Require(Current.Rows("branches").Contains(branch));
        Require(Date(patch.Text("day")) != null, "请选择截止日期。");
        Require(patch.Text("title").Trim() != "", "请填写任务标题。");
        var t = Obj(new { id = Id(), notes = "", due = 1439, status = 0, priority = 1, createdAt = Now });
        foreach (var key in Fields.Values.SelectMany(x => x))
            if (patch[key] != null) t[key] = patch[key]!.DeepClone();
        t["rank"] = Top(Current, t.Num("status"));
        branch.ArrayOf("tasks").Insert(0, t);
        Clocks(branch)[t.Text("id")] = Obj(new { added = Now });
        Event(Current, branch, "新增", t.Text("title"), t);
        return new Card(Current, branch, t);
    }
    public void Edit(Card c, JsonObject patch)
    {
        Active(c.Line);
        Require(!c.Locked, "任务不可编辑。");
        var t = c.Item;
        var before = t.DeepClone();
        foreach (var key in Fields.Values.SelectMany(x => x))
            if (patch.ContainsKey(key))
            {
                if (patch[key] == null) t.Remove(key);
                else t[key] = patch[key]!.DeepClone();
            }
        Require(t.Text("title").Trim() != "", "请填写任务标题。");
        if (JsonNode.DeepEquals(t, before)) return;
        bool moved = before.Num("status") != c.Status;
        if (moved && patch["rank"] == null) t["rank"] = Top(c.Line, c.Status);
        var clock = Clocks(c.Branch)[c.Id] ??= new JsonObject();
        foreach (var (key, fields) in Fields)
            if (fields.Any(f => !JsonNode.DeepEquals(t[f], before[f]))) clock[key] = Now;
        var kind = moved ? "移至" + c.Line.Columns().First(x => x.Num("id") == c.Status).Text("name") :
            t.Rank() != before.Rank() ? "调整顺序" : "编辑";
        Event(c.Line, c.Branch, kind, t.Text("title"), t);
    }
    public void Place(Card card, long status, Card? before)
    {
        if (card == before) return;
        var items = Cards(card.Line).Where(c => c.Status == status && c != card).ToList();
        var i = before == null ? items.Count : items.IndexOf(before);
        Require(i >= 0);
        double a = i == 0 ? (items.Count == 0 ? -1 : items[0].Item.Rank() - 2) : items[i - 1].Item.Rank();
        double b = i == items.Count ? a + 2 : items[i].Item.Rank();
        var rank = (a + b) / 2;
        if (rank <= a || rank >= b)
        {
            for (int j = 0; j < items.Count; j++) Edit(items[j], Obj(new { rank = j * 2 }));
            rank = i * 2 - 1;
        }
        Edit(card, Obj(new { status, rank }));
    }
    public void Remove(Card c, JsonObject? to = null, JsonObject? dest = null)
    {
        Active(c.Line);
        Require(!c.Locked, "任务不可编辑。");
        if (to != null)
        {
            Active(to);
            Require(dest != null && to.Rows("branches").Contains(dest) && !dest.Rows("base").Concat(dest.Rows("tasks")).Any(t => t.Text("id") == c.Id));
            Require(!Cards(to).Any(x => x.Id == c.Id && x.Branch != c.Branch));
        }
        Event(c.Line, c.Branch, to == null ? "删除" : "移出", c.Item.Text("title"), c.Item);
        c.Branch.ArrayOf("tasks").Remove(c.Item);
        Clocks(c.Branch)[c.Id] = Obj(new { removed = Now });
        if (to == null) return;
        if (!to.Columns().Any(x => x.Num("id") == c.Status))
        {
            var col = c.Line.Columns().First(x => x.Num("id") == c.Status);
            var match = to.Columns().FirstOrDefault(x => x.Text("name") == col.Text("name") && x.Num("id") >= 3);
            if (match != null) c.Item["status"] = match.Num("id");
            else (to["columns"] ??= Defaults()).AsArray().Add(col.DeepClone());
        }
        c.Item["rank"] = Top(to, c.Status);
        dest!.ArrayOf("tasks").Insert(0, c.Item);
        Clocks(dest!)[c.Id] = Obj(new { added = Now });
        Event(to, dest!, "移入", c.Item.Text("title"), c.Item);
    }
}
