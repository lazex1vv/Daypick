using Microsoft.Win32;
using System.Diagnostics;

namespace Daypick;

sealed partial class Shell
{
    readonly HashSet<string> incoming = [];
    int invitations;
    readonly DispatcherTimer poll = new() { Interval = TimeSpan.FromSeconds(90) };
    readonly DispatcherTimer idle = new() { Interval = TimeSpan.FromSeconds(30) };
    readonly Dictionary<string, string> checkedHeads = [];
    readonly HashSet<string> pendingStories = [];
    bool monitoring;
    GitHub? session;
    GitHub Client
    {
        get
        {
            var account = w.State["account"]?.AsObject() ?? throw new InvalidDataException(GitHub.LoginError);
            if (session?.Matches(account) != true)
                session = new GitHub(account, (old, next) =>
                    Dispatcher.InvokeAsync(() => Storage.ReplaceLogin(w, old, next)).Task);
            return session;
        }
    }
    IEnumerable<JsonObject> Repos => w.State.Rows("repos").Where(r => r.Num("owner") == w.User.Num("id"));
    JsonObject Connected(JsonObject link) => Repos.First(r => r.Text("name") == link.Text("repo"));
    Repository OpenRepo(JsonObject r) => new(Client, r.Text("name"), r.Text("pass"));
    readonly Dictionary<(long account, long repo), List<JsonObject>> assigneeRosters = [];
    async Task<List<JsonObject>> ReadCollaborators(JsonObject repo)
    {
        var key = (w.User.Num("id"), repo.Num("id"));
        var people = (await Client.Pages("/repos/" + repo.Text("name") + "/collaborators")).Cast<JsonObject>().ToList();
        assigneeRosters[key] = people;
        return people;
    }
    void StartMonitoring()
    {
        poll.Tick += async (_, _) => await Poll();
        idle.Tick += (_, _) =>
        {
            if (busy || OwnedWindows.Count != 0 || !Flush()) return;
            idle.Stop();
            var ids = pendingStories.ToArray();
            Run(async () =>
            {
                foreach (var id in ids)
                {
                    if (w.State.Rows("links").Find(id) is JsonObject link && link["dirty"]?.GetValue<bool>() == true)
                        await Sync(link);
                    pendingStories.Remove(id);
                }
            }, sync: true);
        };
        poll.Start();
        Closed += (_, _) => { poll.Stop(); idle.Stop(); debounce.Stop(); hide.Stop(); };
        _ = Poll();
    }
    void QueueSync()
    {
        if (w.Link is not JsonObject link || link["dirty"]?.GetValue<bool>() != true) return;
        pendingStories.Add(link.Text("id")); idle.Stop(); idle.Start();
    }
    async Task Poll()
    {
        if (monitoring || busy || w.User == null) return;
        monitoring = true;
        var snapshot = w.State;
        try
        {
            var client = Client;
            var login = await client.Restore();
            if (busy || snapshot != w.State || client != Client) return;
            if (w.User != null && w.User.Text("login") != login)
            {
                w.User["login"] = login;
                Storage.Save(w);
            }
            try
            {
                var items = await client.Pages("/user/repository_invitations");
                if (!busy && snapshot == w.State) invitations = items.Count;
            }
            catch (Exception ex) when (!LoginExpired(ex)) { /* Keep the cached badge offline. */ }
            if (busy || snapshot != w.State || w.User == null || client != Client) return;
            foreach (var r in Repos.ToList())
            {
                try
                {
                    var links = w.State.Rows("links").Where(l => l.Text("repo") == r.Text("name")).ToArray();
                    if (links.Length == 0) continue;
                    var repo = OpenRepo(r);
                    var head = await repo.Head();
                    if (head == "" || checkedHeads.GetValueOrDefault(r.Text("name")) == head) continue;
                    await repo.Info(r.Num("id")); await repo.Load();
                    if (busy || snapshot != w.State || !Repos.Contains(r)) return;
                    foreach (var l in links)
                    {
                        var id = l.Text("id");
                        if (repo.Stories.Find(id) is JsonObject entry && entry.Text("revision") != l.Text("revision")) incoming.Add(id);
                        else incoming.Remove(id);
                    }
                    checkedHeads[r.Text("name")] = repo.Base;
                }
                catch (Exception ex) when (!LoginExpired(ex)) { /* Never apply a failed poll. */ }
            }
            if (!busy && snapshot == w.State) bar.Content = Toolbar();
        }
        catch (Exception ex)
        {
            if (LoginExpired(ex) && !busy && snapshot == w.State && !loginWarning)
            {
                Warn(ex);
                loginWarning = true;
            }
        }
        finally { monitoring = false; }
    }
    static bool LoginExpired(Exception ex) => ex is InvalidDataException { Message: GitHub.LoginError };
    bool loginWarning;
    async void Run(Func<Task> operation, bool sync = false, bool interactive = false)
    {
        if (busy || !Flush()) return;
        var before = w.State.DeepClone().AsObject();
        busy = true;
        var root = (Grid)Content;
        root.Children[0].IsEnabled = false;
        try
        {
            Toast(L("正在处理…"));
            if (sync)
            {
                try { await Client.Restore(refresh: true); }
                catch (InvalidDataException ex) when (interactive && ex.Message == GitHub.LoginError)
                {
                    var old = w.State["account"];
                    await Authorize(renewing: true);
                    if (old == w.State["account"]) throw new OperationCanceledException();
                    await Client.Restore();
                    Storage.Save(w);
                    before = w.State.DeepClone().AsObject();
                }
            }
            await operation();
            Storage.Save(w); undo = null; checkedHeads.Clear(); notice.Content = null;
        }
        catch (Exception ex)
        {
            // A failed operation must not restore a spent refresh token.
            if (before["account"]?["sessionId"] != null &&
                before["account"].Text("sessionId") == w.State["account"].Text("sessionId"))
                before["account"] = w.State["account"]!.DeepClone();
            w = new Workspace(before); ClearSelection();
            if (ex is OperationCanceledException) notice.Content = null;
            else Warn(ex);
        }
        finally
        {
            busy = false; root.Children[0].IsEnabled = true; Render();
        }
    }
    (string, Action)[] AccountMenu()
    {
        var a = new List<(string, Action)>{
            (L(w.User==null?"登录 GitHub":"重新授权"),()=>Run(Login))};
        if (w.User != null)
        {
            a.Add((L("收到的邀请"), () => Run(Invites)));
            a.Add((L("关联仓库"), () => Run(() => Connect())));
            a.Add((L("新建私有仓库"), () => Run(CreateRepo)));
            foreach (var r in Repos)
            {
                a.Add((r.Text("name") + "   ·   " + L("选择故事"), () => Run(() => Join(r))));
                a.Add((r.Text("name") + "   ·   " + L("仓库权限与协作者"), () => Run(() => PeoplePanel(r))));
                a.Add((r.Text("name") + "   ·   " + L("我的署名"), () => Run(() => Signature(r))));
                a.Add((r.Text("name") + "   ·   " + L("断开连接"), () => Disconnect(r)));
            }
            a.Add((L("退出账号"), SignOut));
        }
        a.Add((availableVersion == null ? L("检查应用更新") + " · " + WindowsUpdate.Current :
            L("更新至 {0}", availableVersion), CheckUpdates));
        a.Add((L("导出加密备份"), () => Run(() => Export(null))));
        a.Add((L("导入加密备份"), () => Run(Import)));
        a.Add((L("自动备份"), () => Run(async () =>
        {
            var files = Storage.Versions().ToList();
            int i = Choose(L("自动备份"), files.Select(f => File.GetLastWriteTime(f).ToString("g")).ToArray());
            if (i >= 0) await Export(files[i]);
        })));
        a.Add((L(Dark ? "浅色模式" : "深色模式"), () => Change(() => w.State["theme"] = Dark ? "light" : "dark", false)));
        foreach (var (code, title) in new[] { ("system", L("跟随系统")), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("en", "English") })
            a.Add(((lang.Choice == code ? "✓  " : "") + title, () =>
            {
                Storage.Write(Storage.Preference, System.Text.Encoding.UTF8.GetBytes(code)); lang.Choice = code; Render();
            }
            ));
        return a.ToArray();
    }
    int Choose(string title, string[] values)
    {
        if (values.Length == 0) { MessageBox.Show(this, L("暂无内容"), title); return -1; }
        var form = Stack(); var picker = Pick(values, 0); form.Children.Add(picker);
        return Dialog(title, form, () => { }).ShowDialog() == true ? picker.SelectedIndex : -1;
    }
    string? Password(bool confirm = false)
    {
        var pass = Ask(L("工作区加密口令"), "", true);
        if (pass == null) return null;
        Require(pass.Trim().Length >= 12, "请输入至少 12 个字符的工作区加密口令。");
        if (confirm) Require(Ask(L("再次输入口令"), "", true) == pass, "两次输入的口令不一致。");
        return pass;
    }
    async Task Export(string? path)
    {
        var target = new SaveFileDialog { FileName = $"Daypick-{Day(DateTime.Today)}.enc", Filter = L("Daypick 加密备份") + "|*.enc", DefaultExt = ".enc" };
        if (target.ShowDialog(this) != true || Password(true) is not string pass) return;
        var lines = path == null ? w.State.ArrayOf("lines") : Storage.ReadBackup(path);
        Validate(lines);
        var bytes = await Task.Run(() => EncryptedBackup.Seal(lines, pass));
        Storage.Write(target.FileName, bytes);
    }
    async Task Import()
    {
        var source = new OpenFileDialog { Filter = L("Daypick 加密备份") + "|*.enc" };
        if (source.ShowDialog(this) != true || Password() is not string pass) return;
        Require(new FileInfo(source.FileName).Length <= EncryptedBackup.Limit, "备份超过 32 MB。");
        var rows = await Task.Run(() => EncryptedBackup.Open(File.ReadAllBytes(source.FileName), pass).AsArray());
        Validate(rows);
        if (!Confirm(L("导入会替换本机故事并断开关联，原数据将先备份。"))) return;
        Storage.Backup(w); w.State["lines"] = rows; w.State["links"] = new JsonArray();
        w.Select(w.Lines.First()); ClearSelection(); incoming.Clear(); drafts.Clear();
    }
    Task Login() => Authorize(renewing: false);
    async Task Authorize(bool renewing)
    {
        var explanation = L("通过系统浏览器登录。Daypick 将申请仓库读写、读取组织信息和离线访问权限，用于协作和自动续期。");
        if (!Confirm(renewing ? L(GitHub.LoginError) + "\n" + explanation : explanation)) return;
        var client = ProductSetting("DaypickGitHubClientID");
        using var cancel = new CancellationTokenSource();
        Window? window = null;
        try
        {
            var account = await new GitHub().Login(client, code =>
            {
                var panel = Stack();
                panel.Children.Add(Label(L("在 GitHub 输入设备码"), 14, Ink, true));
                panel.Children.Add(new TextBox { Text = code, IsReadOnly = true, FontSize = 22, TextAlignment = TextAlignment.Center });
                panel.Children.Add(Btn(L("打开浏览器"), () => Process.Start(new ProcessStartInfo("https://github.com/login/device") { UseShellExecute = true }), true));
                window = new Window
                {
                    Owner = this,
                    Title = "GitHub",
                    Width = 365,
                    SizeToContent = SizeToContent.Height,
                    WindowStartupLocation = WindowStartupLocation.CenterOwner,
                    Content = Box(panel, Surface, 20)
                };
                window.Closed += (_, _) => cancel.Cancel(); window.Show();
            }, cancel.Token);
            Require(w.User == null || w.User.Num("id") == account["user"].Num("id"), "仓库或账号已变化，已停止操作。");
            w.State["account"] = account;
            session = null; loginWarning = false;
            if (pendingStories.Count != 0) { idle.Stop(); idle.Start(); }
        }
        finally { window?.Close(); }
    }
    void SignOut()
    {
        Require(!w.State.Rows("links").Any(x => x["dirty"]?.GetValue<bool>() == true), "请核对仓库并先同步待提交修改。");
        if (!Confirm(w.User.Text("login") + "\n" + L("退出将删除本机共享故事和连接，保留私人故事和远端数据。"))) return;
        Storage.Backup(w);
        Change(() =>
        {
            var ids = w.State.Rows("links").Select(x => x.Text("id")).ToHashSet();
            foreach (var l in w.Lines.Where(l => ids.Contains(l.Story())).ToList()) w.State.ArrayOf("lines").Remove(l);
            w.State.Remove("account"); w.State["repos"] = new JsonArray(); w.State["links"] = new JsonArray();
            session = null; loginWarning = false; pendingStories.Clear(); idle.Stop();
            if (!w.Lines.Any()) w.NewLine(L("我的故事"), false);
            w.Select(w.Lines.First()); incoming.Clear(); invitations = 0; undo = null; ClearSelection();
        }, false);
    }
    void Disconnect(JsonObject r)
    {
        if (!Confirm(L("断开连接") + " · " + r.Text("name") + "?")) return;
        Change(() =>
        {
            foreach (var link in w.State.Rows("links").Where(l => l.Text("repo") == r.Text("name")).ToList())
            { incoming.Remove(link.Text("id")); w.State.ArrayOf("links").Remove(link); }
            w.State.ArrayOf("repos").Remove(r); undo = null;
        }, false);
    }
    async Task CreateRepo()
    {
        if (Ask(L("新建私有仓库")) is not string name) return;
        Require(System.Text.RegularExpressions.Regex.IsMatch(name, @"\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,99}\z"),
            "仓库名只能使用英文字母、数字、点、下划线和连字符。");
        if (!Confirm(L("创建仓库并关联？") + "\n" + w.User.Text("login") + "/" + name)) return;
        var info = await Client.Call("/user/repos", "POST", new { name, @private = true, auto_init = true });
        await Connect(GitHub.Repo(info.Text("full_name")));
    }
    async Task Signature(JsonObject r)
    {
        var repo = OpenRepo(r); var info = await repo.Info(r.Num("id"));
        Require(info["permissions"]?["push"]?.GetValue<bool>() == true, "没有仓库写入权限。");
        await repo.Load();
        var id = w.User.Num("id");
        if (Ask(L("我的署名"), repo.Index["signatures"].Text(id.ToString())) is string name &&
            Confirm(L("我的署名") + " · " + r.Text("name") + "\n" + name + " (@" + w.User.Text("login") + ")?"))
        {
            await repo.Sign(id, name);
            r["signatures"] = repo.Index["signatures"]?.DeepClone();
        }
    }
    string Person(JsonNode? user)
    {
        var r = w.Link == null ? null : Connected(w.Link);
        return r?["signatures"].Text(user.Num("id").ToString(), "@" + user.Text("login")) ?? "@" + user.Text("login");
    }
    async Task Connect(string? name = null)
    {
        if (name == null && Ask(L("所有者/仓库名")) is string path) name = GitHub.Repo(path);
        if (name == null || !Confirm(L("允许使用当前 GitHub 登录访问此仓库？") + "\n" + name)) return;
        var saved = Repos.FirstOrDefault(r => r.Text("name") == name);
        if (saved != null) { await Join(saved); return; }
        var repo = new Repository(Client, name, ""); var info = await repo.Info();
        var pass = Password(await repo.Head() == ""); if (pass == null) return;
        var connection = Obj(new { name, pass, id = info.Num("id"), owner = w.User.Num("id"), repositoryOwner = info["owner"].Num("id") });
        var remote = OpenRepo(connection); await remote.Load();
        connection["signatures"] = remote.Index["signatures"]?.DeepClone();
        w.State.ArrayOf("repos").Add(connection);
    }
    void Publish()
    {
        if (w.User == null) { Run(Login); return; }
        if (!Repos.Any()) { Run(() => Connect()); return; }
        Run(async () =>
        {
            var repos = Repos.ToList(); int i = Choose(L("关联仓库"), repos.Select(r => r.Text("name")).ToArray()); if (i < 0) return;
            var r = repos[i]; var repo = OpenRepo(r); string id = w.Current.Story();
            var info = await repo.Info(r.Num("id")); await repo.Load();
            var rows = w.StoryLines.Copies();
            bool exists = repo.Stories.Find(id) != null;
            if (exists) Require(JsonNode.DeepEquals(rows, await repo.Story(id)), "仓库内容已变化，请先同步。");
            if (!Confirm(L(exists ? "关联仓库" : "发布故事") + " · " + w.Current.Text("name") + "\n" + r.Text("name"))) return;
            if (!exists)
            {
                Require(info["permissions"]?["push"]?.GetValue<bool>() == true, "当前账号没有写入权限，本机修改已保留。");
                await repo.Write(rows);
            }
            Link(r, repo, id, rows);
        });
    }
    void Link(JsonObject r, Repository repo, string id, JsonArray lines)
    {
        r["signatures"] = repo.Index["signatures"]?.DeepClone();
        w.State.ArrayOf("links").Add(Obj(new { id, repo = r.Text("name"), revision = repo.Stories.Find(id).Text("revision"), @base = lines, dirty = false }));
    }
    async Task Join(JsonObject r)
    {
        var repo = OpenRepo(r); await repo.Info(r.Num("id")); await repo.Load();
        var choices = repo.Stories.Where(e => w.Lines.All(l => l.Story() != e.Text("id"))).ToArray();
        if (choices.Length == 0) { MessageBox.Show(this, L("所有故事已加入")); return; }
        var form = Stack();
        var checks = choices.Select(e => new CheckBox { Content = e.Text("name"), Foreground = Ink, Margin = new Thickness(6) }).ToArray();
        foreach (var check in checks) form.Children.Add(check);
        if (Dialog(L("选择故事") + " · " + r.Text("name"), form, () => Require(checks.Any(c => c.IsChecked == true), "请选择故事。")).ShowDialog() != true) return;
        Storage.Backup(w);
        for (int i = 0; i < checks.Length; i++)
        {
            if (checks[i].IsChecked != true) continue;
            var id = choices[i].Text("id"); var rows = await repo.Story(id);
            foreach (var l in rows) w.State.ArrayOf("lines").Add(l!.DeepClone());
            Link(r, repo, id, rows); w.Select(w.Lines.First(l => l.Story() == id)); ClearSelection();
        }
    }
    void SyncSelected() { if (w.Link is JsonObject link) Run(() => Sync(link), sync: true, interactive: true); }
    async Task Sync(JsonObject link)
    {
        var r = Connected(link); var id = link.Text("id"); var repo = OpenRepo(r);
        var info = await repo.Info(r.Num("id")); await repo.Load();
        var local = w.Lines.Where(l => l.Story() == id).Copies();
        var remote = await repo.Story(id);
        var merged = StoryMerge.Combine(link.ArrayOf("base"), local, remote);
        Require(merged.All(l => l!.Story() == id));
        var next = w.Lines.Where(l => l.Story() != id).Copies();
        int at = w.Lines.TakeWhile(l => l.Story() != id).Count();
        foreach (var l in merged) next.Insert(at++, l!.DeepClone());
        Validate(next);
        bool changed = !JsonNode.DeepEquals(local, merged);
        if (changed) Storage.Backup(w);
        if (!JsonNode.DeepEquals(remote, merged))
        {
            Require(info["permissions"]?["push"]?.GetValue<bool>() == true, "当前账号没有写入权限，本机修改已保留。");
            Require(info["owner"].Num("id") == w.User.Num("id") || merged.All(l => l.Text("name") == remote[0].Text("name") &&
                l.Num("nameChangedAt") == remote[0].Num("nameChangedAt")), "只有仓库所有者能修改共享故事的名称。");
            await repo.Write(merged);
        }
        if (changed)
        {
            var previous = w.Current.Text("id"); var branchId = branch.Text("id");
            w.State["lines"] = next; w.Select(w.Lines.Find(previous) ?? w.Lines.First());
            branch = w.Current.Rows("branches").Find(branchId); selected = null; details = false;
        }
        link["base"] = merged; link["revision"] = repo.Stories.Find(id).Text("revision"); link["dirty"] = false;
        r["signatures"] = repo.Index["signatures"]?.DeepClone();
        incoming.Remove(id);
    }
    async Task Invites()
    {
        var items = (await Client.Pages("/user/repository_invitations")).Cast<JsonObject>().ToList();
        var i = Choose(L("收到的邀请"), items.Select(item => item["repository"].Text("full_name")).ToArray());
        if (i < 0) return;
        var invitation = items[i]; var name = GitHub.Repo(invitation["repository"].Text("full_name"));
        var choice = Choose(name, [L("接受邀请"), L("拒绝邀请")]); if (choice < 0 || !Confirm(name + " · " + w.User.Text("login") + "?")) return;
        Require(invitation.Num("id") > 0);
        await Client.Call("/user/repository_invitations/" + invitation.Num("id"), choice == 0 ? "PATCH" : "DELETE");
        invitations = items.Count - 1;
        if (choice == 0) await Connect(name);
    }
    async Task PeoplePanel(JsonObject r)
    {
        var repo = OpenRepo(r); var info = await repo.Info(r.Num("id"));
        var people = await ReadCollaborators(r);
        var form = Stack();
        foreach (var p in people) form.Children.Add(Label(p.Text("login") + "   ·   " + p.Text("role_name")));
        if (info["permissions"]?["admin"]?.GetValue<bool>() == true && info["permissions"]?["push"]?.GetValue<bool>() == true)
        {
            var pending = await Client.Pages("/repos/" + r.Text("name") + "/invitations");
            var field = new TextBox(); form.Children.Add(Label(L("邀请协作者"))); form.Children.Add(field);
            var checks = new List<(CheckBox box, long id)>();
            foreach (var item in pending)
            {
                var box = new CheckBox { Content = L("撤销邀请") + " · " + item!["invitee"].Text("login"), Foreground = Ink };
                checks.Add((box, item.Num("id"))); form.Children.Add(box);
            }
            if (Dialog(r.Text("name"), form, () => { }).ShowDialog() != true) return;
            foreach (var (box, id) in checks)
                if (box.IsChecked == true && Confirm(r.Text("name") + "\n" + box.Content + "?")) await repo.Call("/invitations/" + id, "DELETE");
            string login = field.Text.Trim();
            if (login == "" || !Confirm(r.Text("name") + " · " + L("邀请协作者") + " @" + login + "?")) return;
            Require(System.Text.RegularExpressions.Regex.IsMatch(login, @"\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z"), "请填写正确的 GitHub 用户名。");
            var permission = await repo.Call("/collaborators/" + login + "/permission", missing: true);
            Require(permission.Text("permission", "none") == "none", "对方已有仓库权限，未修改其角色。");
            await repo.Call("/collaborators/" + login, "PUT", new { permission = "push" });
        }
        else Dialog(r.Text("name"), form, () => { }).ShowDialog();
    }
    void Assign(Card card)
    {
        if (w.Link == null) { Publish(); return; }
        Run(async () =>
        {
            var link = w.Link!; var r = Connected(link);
            await OpenRepo(r).Info(r.Num("id"));
            var roster = await ReadCollaborators(r);
            var form = Stack();
            var choices = roster.Select(p => new CheckBox
            {
                Content = p.Text("login"),
                Foreground = Ink,
                Margin = new Thickness(5),
                IsChecked = card.Item.People().Any(a => a.Num("id") == p.Num("id"))
            }).ToArray();
            foreach (var check in choices) form.Children.Add(check);
            if (Dialog(L("执行人"), form, () => { }).ShowDialog() != true) return;
            var chosen = roster.Where((p, i) => choices[i].IsChecked == true).Select(p => new { id = p.Num("id"), login = p.Text("login") }).ToList();
            w.Edit(card, Obj(new { assignee = chosen.FirstOrDefault(), additionalAssignees = chosen.Count > 1 ? chosen.Skip(1) : null }));
            link["dirty"] = true; QueueSync();
        });
    }
}
