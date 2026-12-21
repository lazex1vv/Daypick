using System.Text.RegularExpressions;

namespace Daypick;

public static class QuickEntry
{
    public static JsonObject Parse(string raw)
    {
        var parts = raw.Split(" //", 2);
        var tokens = parts[0].Trim().Split(' ', StringSplitOptions.RemoveEmptyEntries).ToList();
        var patch = new JsonObject();
        if (parts.Length > 1) patch["notes"] = parts[1].Trim();
        while (tokens.Count > 1)
        {
            var t = tokens.Last().ToLowerInvariant();
            if (t is "今天" or "today" or "明天" or "tomorrow" or "后天" or "後天" or "+2d")
                patch["day"] = Day(DateTime.Today.AddDays(t is "今天" or "today" ? 0 : t is "明天" or "tomorrow" ? 1 : 2));
            else if (Regex.IsMatch(t, @"^[p!！][123]$")) patch["priority"] = t[1] - '1';
            else if (Priorities.Contains(t)) patch["priority"] = Array.IndexOf(Priorities, t);
            else if (Date(t) != null) patch["day"] = t;
            else if (TimeOnly.TryParseExact(t.Replace('：', ':'), "H:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out var time))
                patch["due"] = time.Hour * 60 + time.Minute;
            else if (Regex.IsMatch(t, @"^\d{1,2}[:：]\d{1,2}$"))
                throw new InvalidDataException("请输入有效时间，例如 18:30");
            else if (Regex.IsMatch(t, @"^(?:\d{4}[-/])?\d{1,2}[-/]\d{1,2}$"))
            {
                var text = t.Replace('/', '-');
                if (text.Count(c => c == '-') == 1) text = DateTime.Today.Year + "-" + text;
                Require(DateTime.TryParseExact(text, "yyyy-M-d", CultureInfo.InvariantCulture, DateTimeStyles.None, out var day),
                    "日期无效，请检查年月日");
                patch["day"] = Day(day);
            }
            else break;
            tokens.RemoveAt(tokens.Count - 1);
        }
        patch["title"] = string.Join(" ", tokens);
        return patch;
    }
}
