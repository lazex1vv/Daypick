using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Text.RegularExpressions;
using Org.BouncyCastle.Math.EC.Rfc8032;

namespace Daypick;

public sealed record AppVersion(long Major, long Minor, long Patch, long? Beta) : IComparable<AppVersion>
{
    public static AppVersion? Parse(string tag)
    {
        var m = Regex.Match(tag, @"\Av?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-beta-([1-9][0-9]*))?\z");
        if (!m.Success || !long.TryParse(m.Groups[1].Value, out var major) ||
            !long.TryParse(m.Groups[2].Value, out var minor) || !long.TryParse(m.Groups[3].Value, out var patch)) return null;
        if (!m.Groups[4].Success) return new(major, minor, patch, null);
        return long.TryParse(m.Groups[4].Value, out var beta) ? new(major, minor, patch, beta) : null;
    }
    public int CompareTo(AppVersion? other)
    {
        if (other == null) return 1;
        int order = (Major, Minor, Patch).CompareTo((other.Major, other.Minor, other.Patch));
        if (order != 0) return order;
        if (Beta == null) return other.Beta == null ? 0 : 1;
        return other.Beta == null ? -1 : Beta.Value.CompareTo(other.Beta.Value);
    }
    public bool Accepts(AppVersion next, AppVersion? skippedBeta = null) =>
        CompareTo(next) < 0 && (next.Beta == null || skippedBeta?.Beta == null || next.CompareTo(skippedBeta) > 0);
    public override string ToString() => FormattableString.Invariant($"{Major}.{Minor}.{Patch}") +
        (Beta is long n ? "-beta-" + n.ToString(CultureInfo.InvariantCulture) : "");
}

public sealed record Asset(long Id, int Size);
public sealed record Release(AppVersion Version, Asset Archive, Asset Signature);

// This client has no workspace or repository credentials. Authorization is per update check.
public sealed class ReleaseFeed(HttpClient http, GitHub? authorization = null)
{
    const string Endpoint = "https://api.github.com/repos/ltfishchan/Daypick/";
    public const string ArchiveName = "Daypick-Windows-x64.zip";
    public const string Invalid = "更新包无效或签名验证失败。";
    public const string Access = "无法公开读取发布版本。";
    public const int MaxSize = 192 * 1024 * 1024;
    static bool Allowed(Uri uri) => uri.Scheme == "https" && uri.Port == 443 && uri.UserInfo == "" &&
        (uri.Host is "api.github.com" or "github.com" || uri.Host.EndsWith(".githubusercontent.com", StringComparison.OrdinalIgnoreCase));

    async Task<byte[]> Get(string path, CancellationToken ct, int? size = null)
    {
        var uri = new Uri(Endpoint + path);
        string? rejected = null;
        for (int hop = 0; hop < 6; hop++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            request.Headers.UserAgent.ParseAdd("Daypick-Windows");
            request.Headers.Accept.ParseAdd(size != null ? "application/octet-stream" : "application/vnd.github+json");
            if (hop == 0 && authorization != null)
                request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", await authorization.AccessToken(ct, rejected));
            using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
            if (hop == 0 && response.StatusCode == HttpStatusCode.Unauthorized && authorization != null)
            {
                var used = request.Headers.Authorization!.Parameter!;
                if (rejected != null)
                {
                    authorization.Reject(used);
                    throw new InvalidDataException(GitHub.LoginError);
                }
                rejected = used;
                hop--;
                continue;
            }
            if ((int)response.StatusCode is 301 or 302 or 303 or 307 or 308 && response.Headers.Location is Uri location)
            {
                uri = new Uri(uri, location);
                Require(Allowed(uri), Invalid);
                continue;
            }
            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.NotFound)
                throw new InvalidDataException(Access);
            Require(response.StatusCode == HttpStatusCode.OK, "无法检查更新，请稍后重试。");
            int limit = size ?? 4 * 1024 * 1024;
            await response.Content.LoadIntoBufferAsync(limit, ct);
            var bytes = await response.Content.ReadAsByteArrayAsync(ct);
            Require(size == null || bytes.Length == size, Invalid);
            return bytes;
        }
        throw new InvalidDataException(Invalid);
    }
    public async Task<Release?> Check(AppVersion current, CancellationToken ct, AppVersion? skippedBeta = null)
    {
        string? tag = null;
        AppVersion best = current;
        for (int page = 1; ; page++)
        {
            Require(page <= 100, Invalid);
            var rows = JsonNode.Parse(await Get($"tags?per_page=100&page={page}", ct))!.AsArray();
            foreach (var row in rows)
            {
                var name = row.Text("name");
                if (AppVersion.Parse(name) is AppVersion next && current.Accepts(next, skippedBeta) && next.CompareTo(best) > 0)
                { best = next; tag = name; }
            }
            if (rows.Count < 100) break;
        }
        if (tag == null) return null;
        var record = JsonNode.Parse(await Get("releases/tags/" + tag, ct))!;
        Require(record.Text("tag_name") == tag && record["draft"]?.GetValue<bool>() == false &&
            record["prerelease"]?.GetValue<bool>() == (best.Beta != null), "发布类型与版本标签不符。");
        Asset Find(string name)
        {
            var files = record["assets"]!.AsArray().Where(x => x.Text("name") == name && x.Text("state") == "uploaded").ToArray();
            Require(files.Length == 1 && files[0].Num("id") > 0 && files[0].Num("size") is > 0 and <= MaxSize &&
                (name == ArchiveName || files[0].Num("size") == 64), "该版本缺少已签名的 Windows 更新包。");
            return new(files[0].Num("id"), (int)files[0].Num("size"));
        }
        return new(best, Find(ArchiveName), Find(ArchiveName + ".sig"));
    }
    public async Task<(byte[] Zip, byte[] Signature)> Download(Release release, CancellationToken ct)
    {
        Task<byte[]> Fetch(Asset a) => Get($"releases/assets/{a.Id}", ct, a.Size);
        var signature = await Fetch(release.Signature);
        return (await Fetch(release.Archive), signature);
    }
}

public static class UpdateFiles
{
    const string Error = ReleaseFeed.Invalid;
    public static void Extract(byte[] zip, byte[] signature, byte[] publicKey, AppVersion expected, string stage)
    {
        Require(zip.Length <= ReleaseFeed.MaxSize && signature.Length == 64 && publicKey.Length == 32 &&
            Ed25519.Verify(signature, 0, publicKey, 0, zip, 0, zip.Length), Error);
        using var archive = new ZipArchive(new MemoryStream(zip, false), ZipArchiveMode.Read);
        Require(archive.Entries.Count <= 2048, Error);
        long remaining = 768L * 1024 * 1024;
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var entry in archive.Entries)
        {
            var parts = entry.FullName.Split('/');
            Require(parts.Length >= 2 && parts[0] == "Daypick" && parts.All(p => p.Length > 0 && !p.EndsWith('.') &&
                !p.EndsWith(' ') && p.IndexOfAny([':', '\\']) == -1) && names.Add(entry.FullName) &&
                (entry.ExternalAttributes >> 16 & 0xf000) != 0xa000 && entry.Length <= remaining, Error);
            remaining -= entry.Length;
        }
        foreach (var entry in archive.Entries)
        {
            string path = Path.Combine(stage, entry.FullName);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            entry.ExtractToFile(path, false);
        }
        var root = Path.Combine(stage, "Daypick");
        foreach (var file in new[] { "Daypick.exe", "Daypick.dll", "Core.dll", "Daypick.deps.json", "Daypick.version" })
            Require(File.Exists(Path.Combine(root, file)), Error);
        Require(File.ReadAllText(Path.Combine(root, "Daypick.version")) == expected.ToString(), Error);
        var deps = JsonNode.Parse(File.ReadAllBytes(Path.Combine(root, "Daypick.deps.json")))!;
        Require(deps["libraries"]?["Daypick/" + expected] != null, Error);
    }

    // Move only app files out of the way. A portable folder can contain user files too.
    public static void Install(string source, string target, string backup, Action restart)
    {
        var root = new DirectoryInfo(target);
        Require(root.Exists && root.LinkTarget == null, Error);
        var saved = new Stack<(string Path, string? Old)>();
        try
        {
            foreach (var path in Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
            {
                var relative = Path.GetRelativePath(source, path);
                var dest = Path.Combine(target, relative);
                var parent = new DirectoryInfo(Path.GetDirectoryName(dest)!);
                for (var folder = parent; folder.FullName != root.FullName; folder = folder.Parent!)
                    Require(folder.LinkTarget == null, Error);
                parent.Create();
                string? old = null;
                if (File.Exists(dest))
                {
                    old = Path.Combine(backup, relative);
                    Directory.CreateDirectory(Path.GetDirectoryName(old)!);
                    File.Move(dest, old);
                }
                saved.Push((dest, old));
                File.Copy(path, dest, false);
            }
            restart();
        }
        catch
        {
            while (saved.TryPop(out var item))
            {
                if (item.Old != null) File.Move(item.Old, item.Path, true);
                else File.Delete(item.Path);
            }
            throw;
        }
    }
}
