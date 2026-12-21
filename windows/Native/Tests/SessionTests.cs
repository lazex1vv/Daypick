using System.Net;
using System.Net.Http.Json;
using System.Text.Json.Nodes;
using Daypick;
using static Daypick.Data;

sealed class SessionTests : HttpMessageHandler
{
    const string ClientId = "DaypickTestClient";
    static string Access(int n) => "gho_" + n;
    static string Refresh(int n) => "ghr_" + n;
    int rotations, requests, profiles, saves;
    string mode = "";
    JsonObject? stored;
    TaskCompletionSource rotating = new(TaskCreationOptions.RunContinuationsAsynchronously);
    TaskCompletionSource resume = new(TaskCreationOptions.RunContinuationsAsynchronously);

    static void Check(bool ok, string message)
    {
        if (!ok) throw new Exception(message);
    }
    static async Task Reject(Func<Task> act, string message = GitHub.LoginError)
    {
        try { await act(); }
        catch (InvalidDataException ex) when (ex.Message == message) { return; }
        throw new Exception("Unexpected authorization success");
    }
    static HttpResponseMessage Json(object data, HttpStatusCode status = HttpStatusCode.OK) =>
        new(status) { Content = JsonContent.Create(data) };

    static JsonObject Grant(int n) => Obj(new
    {
        access_token = Access(n), refresh_token = Refresh(n), expires_in = 28800,
        refresh_token_expires_in = 15897600, scope = "repo,read:org", token_type = "bearer"
    });

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        var url = request.RequestUri!;
        Check(url.Scheme == "https", "OAuth scheme");
        if (url.Host == "github.com")
        {
            Check(request.Headers.Authorization == null && request.Method == HttpMethod.Post, "OAuth headers");
            var form = (await request.Content!.ReadAsStringAsync(ct)).Split('&')
                .Select(x => x.Split('=', 2)).ToDictionary(p => p[0], p => WebUtility.UrlDecode(p[1]));
            Check(form["client_id"] == ClientId && !form.ContainsKey("client_secret"), "Device client");
            if (url.AbsolutePath == "/login/device/code")
            {
                Check(form["scope"] == "repo read:org offline_access", "Renewable login scope");
                return Json(new { verification_uri = "https://github.com/login/device", interval = 1,
                    expires_in = 900, user_code = "ABCD-1234", device_code = Guid.NewGuid().ToString() });
            }
            Check(url.AbsolutePath == "/login/oauth/access_token", "OAuth endpoint");
            if (form.ContainsKey("device_code"))
            {
                Check(form["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code", "Device grant");
                return Json(Grant(0));
            }
            Check(form.Count == 3 && form["grant_type"] == "refresh_token" &&
                form["refresh_token"] == stored.Text("refreshToken"), "Refresh must use the latest credential");
            var n = Interlocked.Increment(ref rotations);
            if (mode == "pause")
            {
                rotating.TrySetResult();
                await resume.Task.WaitAsync(ct);
            }
            if (mode == "revoked") return Json(new { error = "bad_refresh_token" }, HttpStatusCode.BadRequest);
            if (mode == "offline") throw new HttpRequestException();
            if (mode == "rate") return new(HttpStatusCode.TooManyRequests);
            var next = Grant(n);
            if (mode == "partial") next.Remove("refresh_token_expires_in");
            if (mode == "scope") next["scope"] = "repo";
            return Json(next);
        }
        Check(url.Host == "api.github.com" && request.Headers.Authorization?.Scheme == "Bearer", "API origin");
        var used = request.Headers.Authorization!.Parameter;
        if (url.AbsolutePath == "/user")
        {
            Interlocked.Increment(ref profiles);
            if (mode == "profile" && used == Access(0)) return new(HttpStatusCode.Unauthorized);
            if (mode == "lost" && used != Access(0)) throw new HttpRequestException();
            return Json(new { login = "demo", id = 12 });
        }
        Interlocked.Increment(ref requests);
        if (mode == "forbidden") return new(HttpStatusCode.Forbidden);
        if (mode == "always" || (mode == "reject" && used == Access(0))) return new(HttpStatusCode.Unauthorized);
        Check(used == stored.Text("token"), "Replayed request used stale login");
        return Json(new { });
    }

    public static async Task Run()
    {
        var server = new SessionTests();
        using var http = new HttpClient(server);
        bool prompted = false;
        var initial = await new GitHub(transport: http).Login(ClientId, code => prompted = code == "ABCD-1234", default);
        Check(prompted && initial.Num("expires") > Now && initial.Num("refreshExpires") > initial.Num("expires") &&
              initial.Text("clientId") == ClientId && initial["user"].Num("id") == 12, "Incomplete device login");

        GitHub Load() => new(server.stored!, (old, next) =>
        {
            if (!GitHub.SameSession(server.stored, old)) return Task.FromResult(false);
            server.stored = next.DeepClone().AsObject();
            server.saves++;
            return Task.FromResult(true);
        }, http);
        GitHub Start(string mode, bool nearExpiry = false)
        {
            server.mode = mode;
            server.rotations = server.requests = server.profiles = server.saves = 0;
            server.stored = initial.DeepClone().AsObject();
            if (nearExpiry) server.stored["expires"] = Now + 240_000;
            return Load();
        }

        var session = Start("pause", true);
        using var cancel = new CancellationTokenSource();
        var cancelled = session.Call("/user/repos", ct: cancel.Token);
        await server.rotating.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var callers = Enumerable.Range(0, 8).Select(_ => session.Call("/user/repos")).ToArray();
        cancel.Cancel();
        try { await cancelled; throw new Exception("Cancellation ignored"); } catch (OperationCanceledException) { }
        server.resume.TrySetResult();
        await Task.WhenAll(callers);
        Check(server.rotations == 1 && server.profiles == 1 && server.saves == 1 && server.requests == 8 &&
              server.stored.Text("refreshToken") == Refresh(1), "Concurrent rotation");
        await Load().Restore();
        Check(server.rotations == 1, "Restart reused old credential");

        await Start("profile").Restore();
        Check(server.rotations == 1 && server.profiles == 2, "Profile 401 recovery");
        session = Start("reject");
        await Task.WhenAll(Enumerable.Range(0, 8).Select(_ => session.Call("/repos/demo/project")));
        Check(server.rotations == 1 && server.requests is >= 9 and <= 16, "API retry");
        session = Start("always");
        await Reject(() => session.Call("/repos/demo/project"));
        await Reject(() => session.Restore());
        Check(server.rotations == 1 && server.requests == 2, "Repeated 401 loop");
        await Reject(() => Start("forbidden").Call("/user/repos"), "GitHub 拒绝访问，请检查仓库或组织权限。");
        Check(server.rotations == 0, "403 must not rotate");

        foreach (var mode in new[] { "revoked", "scope", "partial" })
        {
            session = Start(mode, true);
            await Reject(() => session.Restore());
            await Reject(() => session.Restore());
            Check(server.rotations == 1 && server.saves == 0, "Invalid grant was accepted or retried");
        }
        Start("", true);
        server.stored!["refreshExpires"] = Now - 1;
        await Reject(() => Load().Restore());
        Check(server.rotations == 0, "Expired refresh credential was submitted");
        session = Start("offline", true);
        try { await session.Restore(); throw new Exception("Offline refresh succeeded"); } catch (HttpRequestException) { }
        Check(server.saves == 0, "Network error invalidated session");
        server.mode = "";
        await session.Restore();
        Check(server.saves == 1, "Offline retry failed");
        session = Start("rate", true);
        await Reject(() => session.Restore(), "GitHub 服务暂时不可用，请稍后重试。");
        Check(server.saves == 0, "Rate limit removed credential");
        session = Start("lost", true);
        try { await session.Restore(); throw new Exception("Unexpected profile"); } catch (HttpRequestException) { }
        server.mode = "";
        await Load().Restore();
        Check(server.saves == 1 && server.rotations == 1, "Lost the rotated pair after network failure");

        foreach (bool signedOut in new[] { true, false })
        {
            server.rotating = new(TaskCreationOptions.RunContinuationsAsynchronously);
            server.resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
            session = Start("pause", true);
            var late = session.Restore();
            await server.rotating.Task.WaitAsync(TimeSpan.FromSeconds(5));
            var other = initial.DeepClone().AsObject();
            other["sessionId"] = Id();
            server.stored = signedOut ? null : other;
            server.resume.TrySetResult();
            await Reject(() => late);
            Check(server.saves == 0 && server.stored == (signedOut ? null : other), "Late refresh replaced a newer login");
        }
        Console.WriteLine("PASS OAuth device grant, proactive renewal, concurrent 401, cancellation, revocation, offline retry and session replacement");
    }
}
