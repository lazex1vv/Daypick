using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.RegularExpressions;
namespace Daypick;

public sealed partial class GitHub(string bearer = "", HttpClient? transport = null, long? expectedUser = null)
{
    static readonly HttpClient Default = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
    { Timeout = TimeSpan.FromSeconds(45), MaxResponseContentBufferSize = 48 * 1024 * 1024 };
    public static string Repo(string raw)
    {
        var name = Regex.Replace(raw.Trim().TrimEnd('/'), @"^https://github\.com/|^git@github\.com:|\.git$", "", RegexOptions.IgnoreCase).ToLowerInvariant();
        Require(Regex.IsMatch(name, @"\A[a-z0-9][a-z0-9-]{0,38}/[a-z0-9_.-]{1,100}\z") &&
            name.Split('/')[1] is not ("." or ".."), "请输入 GitHub 的所有者/仓库名。");
        return name;
    }
    async Task<JsonNode> Request(HttpRequestMessage req, CancellationToken ct, bool optional = false)
    {
        using (req)
        {
            req.Headers.UserAgent.ParseAdd("Daypick-Windows/1.1");
            req.Headers.Accept.ParseAdd("application/json");
            using var response = await (transport ?? Default).SendAsync(req, ct).ConfigureAwait(false);
            if (optional && response.StatusCode == HttpStatusCode.NotFound) return new JsonObject();
            Require(response.StatusCode != HttpStatusCode.Unauthorized, LoginError);
            Require(response.StatusCode != HttpStatusCode.Forbidden, "GitHub 拒绝访问，请检查仓库或组织权限。");
            Require(response.IsSuccessStatusCode, "无法连接 GitHub，请检查网络和仓库地址，稍后重试。");
            var bytes = await response.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
            return bytes.Length == 0 ? new JsonObject() : JsonNode.Parse(bytes)!;
        }
    }
    public async Task<JsonNode> Call(string path, string method = "GET", object? payload = null, bool missing = false, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var token = await AccessToken(ct).ConfigureAwait(false);
        try { return await Send(token, path, method, payload, missing, ct).ConfigureAwait(false); }
        catch (InvalidDataException ex) when (ex.Message == LoginError && expectedUser != null)
        {
            var next = await AccessToken(ct, token).ConfigureAwait(false);
            try { return await Send(next, path, method, payload, missing, ct).ConfigureAwait(false); }
            catch (InvalidDataException retry) when (retry.Message == LoginError)
            {
                Reject(next);
                throw;
            }
        }
    }
    Task<JsonNode> Send(string token, string path, string method, object? payload, bool missing, CancellationToken ct)
    {
        Require(token != "" && path.StartsWith('/') && !path.Contains('\\'), LoginError);
        var req = new HttpRequestMessage(new HttpMethod(method), "https://api.github.com" + path);
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        if (payload != null) req.Content = JsonContent.Create(payload);
        return Request(req, ct, missing);
    }
    public async Task<JsonArray> Pages(string path)
    {
        var rows = new JsonArray();
        for (int i = 1; i <= 100; i++)
        {
            var page = (await Call(path + "?per_page=100&page=" + i)).AsArray();
            foreach (var item in page) rows.Add(item!.DeepClone());
            if (page.Count < 100) return rows;
        }
        throw new InvalidDataException("协作者数量过多。");
    }
    public async Task<JsonObject> Login(string client, Action<string> prompt, CancellationToken ct)
    {
        var start = await OAuth(client, "device/code", new() { ["scope"] = "repo read:org offline_access" }, ct);
        var interval = start.Num("interval", 5);
        Require(start.Text("verification_uri") == "https://github.com/login/device" && interval is > 0 and < 600 &&
            start.Text("device_code") != "" && start.Text("user_code") != "", "GitHub 暂时无法发起登录。");
        long until = Now + Math.Min(1800, start.Num("expires_in")) * 1000;
        prompt(start.Text("user_code"));
        while (Now < until)
        {
            await Task.Delay(TimeSpan.FromSeconds(interval), ct);
            var r = await OAuth(client, "oauth/access_token", new() { ["device_code"] = start.Text("device_code"), ["grant_type"] = "urn:ietf:params:oauth:grant-type:device_code" }, ct);
            if (r.Text("error") == "authorization_pending") continue;
            if (r.Text("error") == "slow_down") { interval += 5; continue; }
            var account = ParseGrant(r, client);
            var user = await new GitHub(account.Text("token"), transport).Call("/user", ct: ct);
            Require(user.Num("id") > 0 && user.Text("login") != "");
            account["user"] = Obj(new { id = user.Num("id"), login = user.Text("login") });
            return account;
        }
        throw new InvalidDataException("登录取消、过期或未授予所需权限。");
    }
}

public sealed class Repository(GitHub client, string name, string pass)
{
    readonly string root = "/repos/" + GitHub.Repo(name);
    public Task<JsonNode> Call(string path, string method = "GET", object? payload = null, bool missing = false) =>
        client.Call(root + path, method, payload, missing);
    static string Sha(string value)
    {
        Require(Regex.IsMatch(value, @"\A[0-9a-f]{40}\z")); return value;
    }
    public async Task<JsonObject> Info(long id = 0)
    {
        var info = await Call("");
        Require(info.Text("full_name").Equals(name, StringComparison.OrdinalIgnoreCase) && info.Num("id") > 0 &&
            (id == 0 || info.Num("id") == id), "仓库或账号已变化，已停止操作。");
        return info.AsObject();
    }
    public async Task<string> Head()
    {
        var r = await Call("/git/ref/heads/daypick-sync", missing: true);
        if (r.AsObject().Count == 0) return "";
        Require(r.Text("ref") == "refs/heads/daypick-sync" && r["object"].Text("type") == "commit");
        return Sha(r["object"].Text("sha"));
    }
    async Task<JsonNode> Read(string sha)
    {
        var commit = await Call("/git/commits/" + Sha(sha));
        Require(commit.Text("sha") == sha);
        var tree = await Call("/git/trees/" + Sha(commit["tree"].Text("sha")));
        Require(tree["truncated"]?.GetValue<bool>() == false && tree.ArrayOf("tree").Count == 1);
        var file = tree["tree"]![0]!;
        Require(file.Text("path") == "daypick.enc" && file.Text("type") == "blob" && file.Text("mode") == "100644" &&
            file.Num("size") is > 48 and <= EncryptedBackup.Limit, "同步分支含有其他文件或格式不匹配，操作已停止。");
        var blob = await Call("/git/blobs/" + Sha(file.Text("sha")));
        Require(blob.Text("encoding") == "base64" && blob.Text("sha") == file.Text("sha"));
        var bytes = Convert.FromBase64String(blob.Text("content"));
        Require(bytes.Length == file.Num("size"));
        return await Task.Run(() => EncryptedBackup.Open(bytes, pass));
    }
    async Task<string> Stage(JsonNode value, string parent)
    {
        var bytes = await Task.Run(() => EncryptedBackup.Seal(value, pass));
        var blob = await Call("/git/blobs", "POST", new { encoding = "base64", content = Convert.ToBase64String(bytes) });
        var tree = await Call("/git/trees", "POST", new { tree = new[] { new { mode = "100644", type = "blob", path = "daypick.enc", sha = Sha(blob.Text("sha")) } } });
        var author = new { name = "Daypick", email = "sync@daypick.invalid" };
        var commit = await Call("/git/commits", "POST", new
        {
            message = "Encrypted snapshot",
            tree = Sha(tree.Text("sha")),
            parents = parent == "" ? Array.Empty<string>() : new[] { Sha(parent) },
            author,
            committer = author
        });
        return Sha(commit.Text("sha"));
    }
    public string Base { get; private set; } = "";
    JsonArray? legacy;
    public JsonObject Index { get; private set; } = Obj(new { format = 2, stories = new object[0], order = new string[0] });
    public IEnumerable<JsonObject> Stories => Index.Rows("stories");
    public async Task Load()
    {
        Base = await Head();
        if (Base == "") return;
        var value = await Read(Base);
        if (value is JsonArray snapshot)
        {
            Validate(snapshot);
            legacy = snapshot;
            var groups = snapshot.Cast<JsonObject>().GroupBy(l => l.Story());
            Index = Obj(new
            {
                format = 2,
                stories = groups.Select(g => new
                {
                    id = g.Key,
                    name = g.First().Text("name"),
                    lines = g.Select(l => l.Text("id")),
                    revision = Base
                }),
                order = snapshot.Select(l => l.Text("id"))
            });
            return;
        }
        legacy = null;
        Index = value.AsObject();
        Require(Index.Num("format") == 2 && Stories.Any() && Stories.All(e => e.Text("id") != "" && e.Text("name") != "" &&
            Sha(e.Text("revision")) != "" && e.ArrayOf("lines").Count > 0) && Stories.Select(e => e.Text("id")).Distinct().Count() == Stories.Count());
        var ids = Stories.SelectMany(e => e.ArrayOf("lines")).Select(n => n!.GetValue<string>()).ToArray();
        var order = Index.ArrayOf("order").Select(n => n!.GetValue<string>()).ToArray();
        Require(ids.Length == order.Length && ids.Distinct().Count() == ids.Length && ids.Order().SequenceEqual(order.Order()));
    }
    public async Task<JsonArray> Story(string id)
    {
        var entry = Stories.Find(id) ?? throw new InvalidDataException("仓库中的故事已移除，本机内容已保留。");
        var lines = legacy == null ? (await Read(entry.Text("revision"))).AsArray() :
            legacy.Cast<JsonObject>().Where(l => l.Story() == id).Copies();
        Validate(lines);
        Require(lines.Cast<JsonObject>().All(l => l.Story() == id && l.Text("name") == entry.Text("name")) &&
            lines.Select(l => l.Text("id")).SequenceEqual(entry.ArrayOf("lines").Select(k => k!.GetValue<string>())), "故事与仓库目录不一致。");
        return lines;
    }
    public async Task Write(JsonArray lines)
    {
        Require(legacy == null, "旧版整库快照仅支持读取。请先在 Mac 上完成升级，再同步。");
        Validate(lines);
        var id = lines[0]!.Story();
        Require(lines.All(l => l!.Story() == id));
        var revision = await Stage(lines, Base);
        var entry = Stories.Find(id);
        if (entry == null) { entry = Obj(new { id }); Index.ArrayOf("stories").Add(entry); }
        entry["revision"] = revision; entry["name"] = lines[0].Text("name");
        entry["lines"] = JsonSerializer.SerializeToNode(lines.Select(l => l.Text("id")));
        var all = Stories.SelectMany(e => e.ArrayOf("lines")).Select(v => v!.GetValue<string>()).ToArray();
        Require(all.Length == all.Distinct().Count());
        var order = Index.ArrayOf("order").Select(v => v!.GetValue<string>()).Where(all.Contains).Union(all);
        Index["order"] = JsonSerializer.SerializeToNode(order);
        await Publish(revision);
    }
    public async Task RemoveStory(string id, JsonArray prior)
    {
        Require(legacy == null && Stories.Count() > 1, "不能删除最后一个共享故事或旧版快照。");
        Require(JsonNode.DeepEquals(prior, await Story(id)), "仓库内容已变化，请先同步。");
        var entry = Stories.Find(id)!;
        var ids = entry.ArrayOf("lines").Select(x => x!.GetValue<string>()).ToHashSet();
        Index.ArrayOf("stories").Remove(entry);
        Index["order"] = JsonSerializer.SerializeToNode(Index.ArrayOf("order").Select(x => x!.GetValue<string>()).Where(x => !ids.Contains(x)));
        await Publish(Base);
    }
    public async Task Sign(long member, string name)
    {
        Require(Base != "" && legacy == null && member > 0);
        Require(name.Length is > 0 and <= 40 && !Regex.IsMatch(name, @"[\p{Cc}\p{Cf}]"), "署名应为 1 到 40 个字符。");
        (Index["signatures"] ??= new JsonObject())[member.ToString()] = name;
        await Publish(Base);
    }
    async Task Publish(string revision)
    {
        var next = await Stage(Index, revision);
        Require(await Head() == Base, "仓库已变化，请重新同步。");
        if (Base == "") await Call("/git/refs", "POST", new { @ref = "refs/heads/daypick-sync", sha = next });
        else await Call("/git/refs/heads/daypick-sync", "PATCH", new { sha = next, force = false });
        Base = next;
    }
}
