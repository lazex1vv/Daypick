global using System.Text.Json.Nodes;
global using System.Text.Json;
global using System.Globalization;
global using static Daypick.Data;
namespace Daypick;

public static class Data
{
    public static void Require(bool ok, string message = "故事数据不完整或格式不兼容，已停止操作。")
    {
        if (!ok) throw new InvalidDataException(message);
    }
    public static string Id() => Guid.NewGuid().ToString();
    public static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    public static string Text(this JsonNode? node, string key, string fallback = "") =>
        node?[key]?.GetValue<string>() ?? fallback;
    public static long Num(this JsonNode? node, string key, long fallback = 0) =>
        node?[key] is JsonNode n ? long.Parse(n.ToString(), CultureInfo.InvariantCulture) : fallback;
    public static double Rank(this JsonNode node) => double.Parse(node["rank"]!.ToString(), CultureInfo.InvariantCulture);
    public static JsonArray ArrayOf(this JsonNode node, string key) => node[key]!.AsArray();
    public static IEnumerable<JsonObject> Rows(this JsonNode? node, string key) =>
        node?[key] is JsonArray a ? a.Cast<JsonObject>() : [];
    public static JsonObject Obj(object value) => JsonSerializer.SerializeToNode(value)!.AsObject();
    public static JsonArray Copies(this IEnumerable<JsonObject> values) =>
        new(values.Select(v => v.DeepClone()).ToArray());
    public static string Story(this JsonNode line) => line.Text("spaceId", line.Text("id"));
    public static JsonObject? Find(this IEnumerable<JsonObject> values, string id) =>
        values.FirstOrDefault(x => x.Text("id") == id);
    public static bool Archived(this JsonObject line) => line["lineArchivedAt"] != null;
    public static string Day(DateTime d) => d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
    public static DateTime? Date(string day) =>
        DateTime.TryParseExact(day, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var d) ? d : null;
    public static DateTime? Created(this JsonObject t) =>
        t.Num("createdAt") > 0 ? DateTimeOffset.FromUnixTimeMilliseconds(t.Num("createdAt")).LocalDateTime.Date : null;
    public static IEnumerable<JsonObject> Own(this JsonObject branch)
    {
        var inherited = branch.Rows("base").Select(t => t.Text("id")).ToHashSet();
        return branch.Rows("tasks").Where(t => !inherited.Contains(t.Text("id")));
    }
    public static IEnumerable<JsonObject> People(this JsonObject t)
    {
        if (t["assignee"] is JsonObject first) yield return first;
        foreach (var other in t.Rows("additionalAssignees")) yield return other;
    }
    public static bool MatchesAssignees(this JsonObject task, IReadOnlySet<long> ids) =>
        ids.Count == 0 || task.People().Any(person => ids.Contains(person.Num("id")));
    public static readonly Dictionary<string, string> Icons = new()
    {
        ["clock"] = "◷",
        ["chevron.forward.2"] = "»",
        ["checkmark"] = "✓",
        ["list.bullet"] = "☷",
        ["tray"] = "▱",
        ["flag"] = "⚑",
        ["star"] = "★",
        ["bookmark"] = "♦",
        ["lightbulb"] = "☀",
        ["hammer"] = "⚒",
        ["magnifyingglass"] = "⚲",
        ["eye"] = "◉",
        ["pause"] = "Ⅱ",
        ["hourglass"] = "⌛",
        ["calendar"] = "▣",
        ["paperplane"] = "➤"
    };
    public static readonly string[] Statuses = ["待处理", "进行中", "已完成"];
    public static readonly string[] Priorities = ["高", "中", "低"];
    public static readonly string[] Colors = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"];
    public static JsonArray Defaults() => Statuses.Select((name, id) => Obj(new { id, name, icon = Icons.Keys.ElementAt(id) })).Copies();
    public static IEnumerable<JsonObject> Columns(this JsonObject line)
    {
        var columns = (line["columns"]?.AsArray() ?? Defaults()).Cast<JsonObject>().ToDictionary(c => c.Num("id"));
        foreach (var id in line["columnOrder"]?.AsArray() ?? new JsonArray())
            if (columns.Remove(long.Parse(id!.ToString()), out var c)) yield return c;
        foreach (var col in columns.Values) yield return col;
    }
    public static readonly Dictionary<string, string[]> Fields = new()
    {
        ["title"] = ["title"],
        ["notes"] = ["notes"],
        ["priority"] = ["priority"],
        ["tags"] = ["tags"],
        ["deadline"] = ["day", "due"],
        ["position"] = ["status", "rank"],
        ["assignee"] = ["assignee", "additionalAssignees"]
    };
    public static void Validate(JsonArray lines)
    {
        static void Unique(IEnumerable<string> values)
        {
            var keys = new HashSet<string>();
            foreach (var v in values) Require(!string.IsNullOrWhiteSpace(v) && keys.Add(v));
        }
        var all = lines.Cast<JsonObject>().ToArray();
        Require(all.Length > 0);
        Unique(all.Select(l => l.Text("id")));
        foreach (var group in all.GroupBy(l => l.Story()))
        {
            Require(group.Key.Length > 0 && group.All(l => l.Text("name") == group.First().Text("name")));
            Unique(group.Select(l => l.Text("lineName", "默认主线")));
        }
        foreach (var l in all)
        {
            Require(!string.IsNullOrWhiteSpace(l.Text("name")) && !all.Any(a => a.Story() == l.Text("id") && a.Story() != l.Story()));
            var cols = (l["columns"]?.AsArray() ?? Defaults()).Cast<JsonObject>().ToArray();
            Unique(cols.Select(c => c.Text("name").ToLowerInvariant()));
            var statuses = cols.Select(c => c.Num("id", -1)).ToHashSet();
            Require(statuses.Count == cols.Length && cols.Length >= 3 && cols.Select((c, i) => c.Num("id", -1) >= 0 &&
                (i >= 3 || c.Num("id") == i) && Icons.ContainsKey(c.Text("icon"))).All(x => x));
            if (l["columnOrder"] != null || l["columnOrderChangedAt"] != null)
            {
                var order = l.ArrayOf("columnOrder").Select(x => long.Parse(x!.ToString())).ToList();
                Require(l.Num("columnOrderChangedAt") > 0 && order.All(statuses.Contains) &&
                    order.Count == order.Distinct().Count() && new long[] { 0, 1, 2 }.All(order.Contains));
            }
            void TaskData(JsonObject t)
            {
                Require(t.Text("id") != "" && t.Text("title").Trim() != "" && t["notes"] != null && t["day"] != null &&
                    double.IsFinite(t.Rank()) && statuses.Contains(t.Num("status", -1)) &&
                    t.Num("priority", -1) is >= 0 and <= 2 && t.Num("due", -1) is >= 0 and < 1440 &&
                    (t.Text("day") == "" || Date(t.Text("day")) != null) && (t["createdAt"] == null || t.Created() != null));
                Unique(t.Rows("tags").Select(a => a.Text("name").Trim().ToLowerInvariant()));
                Require(t.Rows("tags").All(a => Colors.Contains(a.Text("color"))));
                Unique(t.People().Select(a => a.Num("id").ToString()));
                Require(t.People().All(p => p.Num("id") > 0 && p.Text("login") != ""));
            }
            var branches = l.ArrayOf("branches").Cast<JsonObject>().ToArray();
            var history = l.ArrayOf("history").Cast<JsonObject>().ToArray();
            var events = l.ArrayOf("events").Cast<JsonObject>().ToArray();
            Require(branches.First().Text("id") == "main");
            Unique(branches.Concat(history).Select(b => b.Text("id")));
            Unique(events.Select(e => e.Text("id")));
            foreach (var b in branches.Concat(history))
            {
                Require(b.Text("name").Trim() != "");
                if (branches.Contains(b) && b.Text("id") != "main") Require(b["base"] is JsonArray);
                if (branches.Contains(b) || b.Text("state") == "completed") Require(b["tasks"] is JsonArray);
                foreach (var key in new[] { "base", "tasks" })
                {
                    Unique(b.Rows(key).Select(t => t.Text("id")));
                    foreach (var t in b.Rows(key)) TaskData(t);
                }
                if (b.Text("state") == "completed") Require(b.Rows("tasks").All(t => t.Num("status") == 2));
            }
            if (l.Archived()) Require(l.Num("lineArchivedAt") > 0 && branches.Length == 1 && branches[0].Rows("tasks").All(t => t.Num("status") == 2));
            var seen = new HashSet<string>();
            foreach (var e in events)
            {
                var branch = e.Text("branch");
                Require(e.Text("title").Trim() != "");
                switch (e.Text("kind"))
                {
                    case "root": Require(branch == "main" && seen.Add(branch)); break;
                    case "fork": Require(seen.Contains("main") && seen.Add(branch)); break;
                    case "merge": Require(branch == "main" && seen.Contains(e.Text("source"))); break;
                    case "completed": case "deleted": Require(history.Find(branch).Text("state") == e.Text("kind")); break;
                    default: TaskData(e["task"]!.AsObject()); break;
                }
                Require(seen.Contains(branch));
            }
            Require(seen.SetEquals(branches.Concat(history).Select(b => b.Text("id"))));
        }
    }
}

public sealed class Languages
{
    static readonly Dictionary<string, string[]> Table = JsonSerializer.Deserialize<Dictionary<string, string[]>>(
        typeof(Languages).Assembly.GetManifestResourceStream("Daypick.Languages.json")!)!;
    public string Choice { get; set; } = "system";
    public string Current => Choice == "system" ? FromCulture(CultureInfo.CurrentUICulture.Name) : Choice;
    public static string FromCulture(string name) => name.ToLowerInvariant().Split('-') switch
    {
        ["zh", "hant" or "tw" or "hk" or "mo", ..] => "zh-Hant",
        ["zh", ..] => "zh-Hans",
        _ => "en"
    };
    public string Get(string key, params object[] args)
    {
        var text = Current == "zh-Hans" || !Table.TryGetValue(key, out var v) ? key : v[Current == "en" ? 0 : 1];
        return args.Length > 0 ? string.Format(text, args) : text;
    }
}
