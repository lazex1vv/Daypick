using System.Net;
using System.Text.RegularExpressions;

namespace Daypick;

public sealed partial class GitHub
{
    public const string LoginError = "GitHub 登录已失效，请重新授权。";
    const string InvalidReply = "GitHub 授权响应无效，请重试。";
    const string TemporaryError = "GitHub 服务暂时不可用，请稍后重试。";
    readonly object gate = new();
    readonly Func<JsonObject, JsonObject, Task<bool>>? replace;
    JsonObject? saved;
    bool invalid;
    sealed record Verified(string Token, string Login);
    Task<Verified>? verification;

    public GitHub(JsonObject account, Func<JsonObject, JsonObject, Task<bool>> persist, HttpClient? transport = null)
        : this(account.Text("token"), transport, account["user"].Num("id"))
    {
        saved = account.DeepClone().AsObject();
        replace = persist;
    }

    public static bool SameSession(JsonNode? left, JsonNode? right) =>
        left != null && right != null && left["user"].Num("id") == right["user"].Num("id") &&
        left.Text("sessionId") == right.Text("sessionId") && left.Text("token") == right.Text("token") &&
        left.Text("refreshToken") == right.Text("refreshToken");

    public bool Matches(string token, long id) => (saved?.Text("token") ?? bearer) == token && expectedUser == id;
    public bool Matches(JsonObject account) => SameSession(saved, account);

    async Task<JsonNode> OAuth(string client, string path, Dictionary<string, string> fields, CancellationToken ct)
    {
        bool rotating = fields.ContainsKey("refresh_token");
        Require(Regex.IsMatch(client, @"\A[A-Za-z0-9]{12,32}\z"), rotating ? LoginError : InvalidReply);
        fields["client_id"] = client;
        using var request = new HttpRequestMessage(HttpMethod.Post, "https://github.com/login/" + path)
        {
            Content = new FormUrlEncodedContent(fields)
        };
        request.Headers.Accept.ParseAdd("application/json");
        request.Headers.UserAgent.ParseAdd("Daypick-Windows");
        using var response = await (transport ?? Default).SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        Require(response.RequestMessage?.RequestUri == null || response.RequestMessage.RequestUri == request.RequestUri, InvalidReply);
        Require(response.StatusCode != HttpStatusCode.TooManyRequests && (int)response.StatusCode < 500, TemporaryError);
        Require(!rotating || response.StatusCode != HttpStatusCode.Unauthorized, LoginError);
        await response.Content.LoadIntoBufferAsync(32768, ct);
        var result = JsonNode.Parse(await response.Content.ReadAsByteArrayAsync(ct)) ?? throw new InvalidDataException(InvalidReply);
        string error = result.Text("error");
        if (rotating && error is "bad_refresh_token" or "expired_token" or "invalid_grant") throw new InvalidDataException(LoginError);
        Require(response.StatusCode == HttpStatusCode.OK || (response.StatusCode == HttpStatusCode.BadRequest &&
            error is "authorization_pending" or "slow_down"), InvalidReply);
        return result;
    }

    static bool ValidToken(string text, string prefix) =>
        text.StartsWith(prefix, StringComparison.Ordinal) && text.Length > prefix.Length && !text.Any(char.IsWhiteSpace);

    static JsonObject ParseGrant(JsonNode response, string client, string? sessionId = null)
    {
        var token = response.Text("access_token");
        var scopes = response.Text("scope").Split([',', ' '], StringSplitOptions.RemoveEmptyEntries);
        var error = sessionId == null ? InvalidReply : LoginError;
        Require(response["error"] == null && ValidToken(token, "gho_") &&
            response.Text("token_type").Equals("bearer", StringComparison.OrdinalIgnoreCase), error);
        Require(scopes.Contains("repo") && scopes.Any(x => x is "read:org" or "write:org" or "admin:org"),
            sessionId == null ? "登录取消、过期或未授予所需权限。" : LoginError);
        if (sessionId == null && response["expires_in"] == null && response["refresh_token"] == null &&
            response["refresh_token_expires_in"] == null) return Obj(new { token });
        var refreshToken = response.Text("refresh_token");
        var lifetime = response.Num("expires_in");
        var refreshLifetime = response.Num("refresh_token_expires_in");
        Require(ValidToken(refreshToken, "ghr_") && lifetime is > 0 and <= int.MaxValue &&
            refreshLifetime is > 0 and <= int.MaxValue, error);
        long now = Now;
        return Obj(new { token, refreshToken, clientId = client, sessionId = sessionId ?? Id(),
            expires = now + 1000 * lifetime, refreshExpires = now + 1000 * refreshLifetime });
    }

    public async Task<string> Restore(bool refresh = false) =>
        (await Resolve(refresh, null).ConfigureAwait(false)).Login;

    internal async Task<string> AccessToken(CancellationToken ct, string? rejected = null)
    {
        if (expectedUser == null) return bearer;
        return (await Resolve(false, rejected).WaitAsync(ct).ConfigureAwait(false)).Token;
    }

    // A cancelled caller stops waiting, but the shared rotation must finish saving the new pair.
    async Task<Verified> Resolve(bool checkIdentity, string? rejected)
    {
        Task<Verified> task;
        lock (gate)
        {
            Require(!invalid && expectedUser > 0, LoginError);
            var current = saved?.Text("token") ?? bearer;
            bool needsRotation = rejected != null ? current == rejected :
                saved?["expires"] != null && saved.Num("expires") <= Now + 300_000;
            if (verification == null || verification.IsFaulted || verification.IsCanceled ||
                (verification.IsCompleted && (checkIdentity || needsRotation)))
                verification = Verify(needsRotation);
            task = verification;
        }
        var verified = await task.ConfigureAwait(false);
        // A 401 may arrive while another request is only rechecking the profile.
        if (rejected == verified.Token)
        {
            lock (gate) Require(saved?["sessionId"] != null && !invalid, LoginError);
            return await Resolve(false, rejected).ConfigureAwait(false);
        }
        return verified;
    }

    internal void Reject(string token)
    {
        lock (gate)
        {
            if ((saved?.Text("token") ?? bearer) != token) return;
            verification = null;
            if (saved?["sessionId"] != null) invalid = true;
        }
    }

    async Task<Verified> Verify(bool rotate)
    {
        await Task.Yield();
        var token = saved?.Text("token") ?? bearer;
        try
        {
            if (rotate) token = await Rotate();
            JsonNode identity;
            try { identity = await Send(token, "/user", "GET", null, false, default); }
            catch (InvalidDataException ex) when (ex.Message == LoginError && !rotate && saved?["sessionId"] != null)
            {
                token = await Rotate();
                identity = await Send(token, "/user", "GET", null, false, default);
            }
            Require(identity.Num("id") == expectedUser && identity.Text("login") != "", "仓库或账号已变化，已停止操作。");
            return new(token, identity.Text("login"));
        }
        catch (InvalidDataException ex) when (ex.Message == LoginError)
        {
            lock (gate) invalid = saved?["sessionId"] != null;
            throw;
        }
    }

    async Task<string> Rotate()
    {
        var previous = saved ?? throw new InvalidDataException(LoginError);
        var id = previous.Text("sessionId");
        var client = previous.Text("clientId");
        var refresh = previous.Text("refreshToken");
        Require(Guid.TryParse(id, out _) && previous.Num("refreshExpires") > Now &&
            ValidToken(refresh, "ghr_") && replace != null, LoginError);
        var reply = await OAuth(client, "oauth/access_token", new()
        {
            ["grant_type"] = "refresh_token", ["refresh_token"] = refresh
        }, CancellationToken.None);
        var next = ParseGrant(reply, client, id);
        Require(next.Text("token") != previous.Text("token") && next.Text("refreshToken") != refresh, LoginError);
        next["user"] = previous["user"]!.DeepClone();
        // Save before the network identity check so going offline cannot lose a rotated refresh token.
        Require(await replace!(previous, next), LoginError);
        lock (gate) saved = next;
        return next.Text("token");
    }
}
