using System.Security.Cryptography;
using System.Text;

namespace Daypick;

// DPK1: authenticated header (magic, salt, nonce), ciphertext, 16-byte GCM tag.
public static class EncryptedBackup
{
    public const int Limit = 32 * 1024 * 1024;
    static byte[] Key(string pass, ReadOnlySpan<byte> header)
    {
        Require(pass.Trim().Length >= 12, "请输入至少 12 个字符的工作区加密口令。");
        return Rfc2898DeriveBytes.Pbkdf2(pass.Normalize(NormalizationForm.FormC), header[4..20], 600000, HashAlgorithmName.SHA256, 32);
    }
    public static byte[] Seal(JsonNode value, string pass)
    {
        var clear = JsonSerializer.SerializeToUtf8Bytes(new { version = 1, repos = value });
        Require(clear.Length + 48 <= Limit, "工作区超过 32 MB。");
        byte[] bytes = new byte[clear.Length + 48];
        "DPK1"u8.CopyTo(bytes);
        RandomNumberGenerator.Fill(bytes.AsSpan(4, 28));
        var key = Key(pass, bytes);
        try
        {
            using var aes = new AesGcm(key, 16);
            aes.Encrypt(bytes.AsSpan(20, 12), clear, bytes.AsSpan(32, clear.Length), bytes.AsSpan(bytes.Length - 16), bytes.AsSpan(0, 32));
            return bytes;
        }
        finally { CryptographicOperations.ZeroMemory(key); CryptographicOperations.ZeroMemory(clear); }
    }
    public static JsonNode Open(byte[] bytes, string pass)
    {
        Require(bytes.Length is > 48 and <= Limit && bytes.AsSpan(0, 4).SequenceEqual("DPK1"u8), "不支持的加密格式。");
        var key = Key(pass, bytes);
        var clear = new byte[bytes.Length - 48];
        try
        {
            using var aes = new AesGcm(key, 16);
            aes.Decrypt(bytes.AsSpan(20, 12), bytes.AsSpan(32, clear.Length), bytes.AsSpan(bytes.Length - 16), clear, bytes.AsSpan(0, 32));
            var root = JsonNode.Parse(clear)!;
            Require(root.Num("version") == 1);
            return root["repos"]!.DeepClone();
        }
        catch (CryptographicException) { throw new InvalidDataException("口令不正确或加密文件已损坏，未更改数据。"); }
        finally { CryptographicOperations.ZeroMemory(key); CryptographicOperations.ZeroMemory(clear); }
    }
}

public static class StoryMerge
{
    const string Conflict = "两端有不兼容的修改，已保留两份数据。请导出备份后核对冲突。";
    static bool Same(JsonNode? a, JsonNode? b) => JsonNode.DeepEquals(a, b);
    static void Put(JsonObject target, string key, JsonNode? value)
    {
        if (value == null) target.Remove(key); else target[key] = value.DeepClone();
    }
    static void MergeTasks(JsonObject result, JsonObject old, JsonObject left, JsonObject right)
    {
        var tasks = new JsonArray();
        var clocks = new JsonObject();
        static JsonObject Clock(JsonObject branch, string id) => branch["taskEdits"]?[id]?.AsObject() ?? new JsonObject();
        IEnumerable<string> Keys(JsonObject b) => b.Rows("tasks").Select(t => t.Text("id"))
            .Concat((b["taskEdits"]?.AsObject() ?? new JsonObject()).Select(pair => pair.Key));
        foreach (var id in Keys(right).Concat(Keys(left)).Concat(Keys(old)).Distinct())
        {
            var a = old.Rows("tasks").Find(id); var l = left.Rows("tasks").Find(id); var r = right.Rows("tasks").Find(id);
            var ac = Clock(old, id); var lc = Clock(left, id); var rc = Clock(right, id);
            JsonObject? task = r; JsonObject stamp = rc;
            if (Same(a, r) && Same(ac, rc)) { task = l; stamp = lc; }
            else if (!Same(a, l) || !Same(ac, lc))
            {
                if (a == null)
                {
                    Require(l == null || r == null || Same(l, r), Conflict);
                    if (r == null) { task = l; stamp = lc; }
                }
                else if (l == null || r == null)
                {
                    if (l == null && r == null) stamp = lc.Num("removed") > rc.Num("removed") ? lc : rc;
                    else
                    {
                        var live = l == null ? rc : lc; var dead = l == null ? lc : rc;
                        var last = Fields.Keys.Where(k => live.Num(k) != ac.Num(k)).Select(k => live.Num(k)).DefaultIfEmpty().Max();
                        Require(dead.Num("removed") > 0 && last > 0, Conflict);
                        var keep = last > dead.Num("removed") || last == dead.Num("removed") && r != null;
                        task = keep ? l ?? r : null; stamp = keep ? live : dead;
                    }
                }
                else
                {
                    task = r.DeepClone().AsObject(); stamp = rc.DeepClone().AsObject();
                    foreach (var (group, fields) in Fields)
                    {
                        bool Diff(JsonObject x, JsonObject y) => fields.Any(f => !Same(x[f], y[f]));
                        bool changed = lc.Num(group) != ac.Num(group);
                        if (!changed && !Diff(a, l)) continue;
                        if (rc.Num(group) != ac.Num(group) || Diff(a, r))
                        {
                            if (Diff(l, r)) Require(changed && rc.Num(group) != ac.Num(group) && lc.Num(group) > 0 && rc.Num(group) > 0, Conflict);
                            if (lc.Num(group) <= rc.Num(group)) continue;
                        }
                        foreach (var f in fields) Put(task, f, l[f]);
                        Put(stamp, group, lc[group]);
                    }
                    foreach (var k in a.Concat(l).Select(p => p.Key).Distinct().Except(Fields.Values.SelectMany(v => v)))
                        if (!Same(l[k], a[k]))
                        {
                            Require(Same(r[k], a[k]) || Same(l[k], r[k]), Conflict);
                            Put(task, k, l[k]);
                        }
                }
            }
            if (task != null) tasks.Add(task.DeepClone());
            if (stamp.Count > 0) clocks[id] = stamp.DeepClone();
        }
        result["tasks"] = tasks;
        Put(result, "taskEdits", clocks.Count > 0 ? clocks : null);
    }
    static JsonArray RowsById(JsonArray prior, JsonArray local, JsonArray remote, string kind)
    {
        var result = new JsonArray();
        var bs = prior.Cast<JsonObject>(); var ls = local.Cast<JsonObject>(); var rs = remote.Cast<JsonObject>();
        foreach (var id in rs.Concat(ls).Select(x => x.Text("id")).Distinct())
        {
            var b = bs.Find(id); var l = ls.Find(id); var r = rs.Find(id);
            JsonObject? chosen;
            if (Same(l, r) || Same(b, l)) chosen = r;
            else if (Same(b, r)) chosen = l;
            else
            {
                if (b == null || l == null || r == null || kind is "events" or "history") throw new InvalidDataException(Conflict);
                Require(!l.Archived() && !r.Archived(), Conflict);
                chosen = r.DeepClone().AsObject();
                if (kind == "branches") MergeTasks(chosen, b, l, r);
                foreach (var k in b.Concat(l).Select(p => p.Key).Distinct())
                {
                    if (kind == "branches" && k is "tasks" or "taskEdits") continue;
                    if (Same(b[k], l[k]) || Same(l[k], r[k])) continue;
                    if (k is "events" or "history" or "branches")
                        chosen[k] = RowsById(b.ArrayOf(k), l.ArrayOf(k), r.ArrayOf(k), k);
                    else
                    {
                        Require(Same(b[k], r[k]), Conflict);
                        Put(chosen, k, l[k]);
                    }
                }
            }
            if (chosen != null) result.Add(chosen.DeepClone());
        }
        return result;
    }
    public static JsonArray Combine(JsonArray prior, JsonArray local, JsonArray remote)
    {
        Validate(prior); Validate(local); Validate(remote);
        var result = RowsById(prior, local, remote, "lines");
        Validate(result);
        var existing = prior.Cast<JsonObject>().SelectMany(l => l.Rows("events")).Select(e => e.Text("id")).ToHashSet();
        foreach (var e in result.Cast<JsonObject>().SelectMany(l => l.Rows("events")).Where(e => e.Text("kind") == "移入" && !existing.Contains(e.Text("id"))))
            Require(result.Cast<JsonObject>().SelectMany(l => Workspace.Cards(l)).Count(c => c.Id == e["task"].Text("id")) <= 1, Conflict);
        return result;
    }
}
