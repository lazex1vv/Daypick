using System.IO.Compression;
using System.Net;
using System.Net.Http.Json;
using System.Security.Cryptography;
using Daypick;
using Org.BouncyCastle.Math.EC.Rfc8032;

static class UpdateTests
{
    static void Check(bool value)
    {
        if (!value) throw new Exception("Update test failed");
    }
    static async Task Reject(Func<Task> operation)
    {
        try { await operation(); }
        catch (InvalidDataException) { return; }
        throw new Exception("Unexpectedly accepted invalid input");
    }
    sealed class Mock(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
            => Task.FromResult(respond(request));
    }
    static HttpResponseMessage Json(object data) => new(HttpStatusCode.OK) { Content = JsonContent.Create(data) };
    static async Task Authentication()
    {
        int profile = 0, reads = 0;
        long identity = 12;
        var credential = Guid.NewGuid().ToString();
        using var http = new HttpClient(new Mock(r =>
        {
            Check(r.Headers.Authorization?.Parameter == credential);
            if (r.RequestUri!.AbsolutePath == "/user")
            {
                profile++;
                return identity == 0 ? new(HttpStatusCode.Unauthorized) : Json(new { id = identity, login = "demo" });
            }
            reads++;
            return Json(new { });
        }));
        var client = new GitHub(credential, http, expectedUser: 12);
        Check(await client.Restore() == "demo" && await client.Restore() == "demo" && profile == 1);
        await client.Call("/repos/demo/project");
        Check(profile == 1 && reads == 1);
        identity = 13;
        await Reject(() => client.Restore(true));
        await Reject(() => client.Call("/repos/demo/project"));
        identity = 0;
        await Reject(() => client.Restore(true));
        await Reject(() => client.Call("/repos/demo/project"));
        Check(reads == 1);
        identity = 12;
        await client.Call("/repos/demo/project");
        Check(reads == 2);
        Check(!client.Matches(credential, 13) && !client.Matches("", 12));
        Console.WriteLine("PASS session recovery, identity validation, expiry and retry");
    }
    static byte[] Fixture(string version, string? extra = null)
    {
        using var memory = new MemoryStream();
        using (var archive = new ZipArchive(memory, ZipArchiveMode.Create, true))
        {
            void Add(string path, string value)
            {
                using var writer = new StreamWriter(archive.CreateEntry("Daypick/" + path).Open());
                writer.Write(value);
            }
            Add("Daypick.version", version);
            Add("Daypick.deps.json", "{\"libraries\":{\"Daypick/" + version + "\":{}}}");
            foreach (var name in new[] { "Daypick.exe", "Daypick.dll", "Core.dll" }) Add(name, "new");
            if (extra != null) Add(extra, "bad");
        }
        return memory.ToArray();
    }
    public static async Task Run()
    {
        await Authentication();
        var stable = AppVersion.Parse("1.0.0")!;
        var beta = AppVersion.Parse("v1.1.0-beta-10")!;
        var final = AppVersion.Parse("1.1.0")!;
        Check(stable.Accepts(beta) && !final.Accepts(beta) && beta.Accepts(final));
        Check(!beta.Accepts(beta) && AppVersion.Parse("1.1.0-beta-2")!.Accepts(beta));
        Check(!stable.Accepts(beta, beta) && stable.Accepts(final, beta) && stable.Accepts(AppVersion.Parse("1.1.0-beta-11")!, beta));
        foreach (var tag in new[] { "v01.0.0", "1.1.0-beta-0", "1.1.0-beta-02", "1.1.0-beta", "1.1.0-rc1", "1.2.3/.." })
            Check(AppVersion.Parse(tag) == null);
        byte[] key = RandomNumberGenerator.GetBytes(32), pub = new byte[32];
        Ed25519.GeneratePublicKey(key, 0, pub, 0);
        byte[] Sign(byte[] data)
        {
            var signature = new byte[64];
            Ed25519.Sign(key, 0, data, 0, data.Length, signature, 0);
            return signature;
        }
        var zip = Fixture(beta.ToString());
        var sig = Sign(zip);
        bool draft = false, mismatch = false, stableAvailable = false;
        using var http = new HttpClient(new Mock(request =>
        {
            var url = request.RequestUri!;
            if (url.Host == "release-assets.githubusercontent.com")
            {
                Check(request.Headers.Authorization == null);
                return new(HttpStatusCode.OK) { Content = new ByteArrayContent(zip) };
            }
            Check(url.Host == "api.github.com" && url.AbsolutePath.StartsWith("/repos/ltfishchan/Daypick/"));
            if (url.AbsolutePath.EndsWith("/tags"))
            {
                var tags = new[] { "v1.1.0-beta-2", "v1.1.0-beta-10", stableAvailable ? "v1.0.1" : "v1.0.0" };
                return Json(tags.Select(name => new { name }));
            }
            if (url.AbsolutePath.EndsWith("/assets/1"))
                return new(HttpStatusCode.Redirect) { Headers = { Location = new Uri("https://release-assets.githubusercontent.com/data") } };
            if (url.AbsolutePath.EndsWith("/assets/2"))
                return new(HttpStatusCode.OK) { Content = new ByteArrayContent(sig) };
            var tag = url.Segments.Last();
            return Json(new { tag_name = tag, draft, prerelease = tag.Contains("beta") != mismatch, assets = new[] {
                new { id = 1, name = ReleaseFeed.ArchiveName, size = zip.Length, state = "uploaded" },
                new { id = 2, name = ReleaseFeed.ArchiveName + ".sig", size = sig.Length, state = "uploaded" } } });
        }));
        var feed = new ReleaseFeed(http, new GitHub(Guid.NewGuid().ToString()));
        var release = (await feed.Check(stable, default))!;
        Check(release.Version == beta && await feed.Check(stable, default, beta) == null);
        stableAvailable = true;
        Check((await feed.Check(stable, default, beta))!.Version == AppVersion.Parse("1.0.1"));
        draft = true;
        await Reject(() => feed.Check(stable, default));
        draft = false; mismatch = true;
        await Reject(() => feed.Check(stable, default));
        var payload = await feed.Download(release, default);
        var root = Directory.CreateTempSubdirectory("DaypickTest-").FullName;
        try
        {
            string stage = Path.Combine(root, "stage"), target = Path.Combine(root, "client");
            var broken = zip.ToArray(); broken[0] ^= 1;
            await Reject(() => Task.Run(() => UpdateFiles.Extract(broken, sig, pub, beta, stage)));
            var bad = Fixture(beta.ToString(), "../outside");
            await Reject(() => Task.Run(() => UpdateFiles.Extract(bad, Sign(bad), pub, beta, stage)));
            Check(!Directory.Exists(stage));
            await Reject(() => Task.Run(() => UpdateFiles.Extract(zip, sig, pub, final, Path.Combine(root, "wrong"))));
            UpdateFiles.Extract(payload.Zip, payload.Signature, pub, beta, stage);
            Directory.CreateDirectory(target);
            var file = Path.Combine(target, "Daypick.exe");
            File.WriteAllText(file, "old");
            File.WriteAllText(Path.Combine(target, "mine.txt"), "keep");
            void Install(Action restart) => UpdateFiles.Install(Path.Combine(stage, "Daypick"), target, Path.Combine(root, "backup"), restart);
            bool attempted = false;
            await Reject(() => Task.Run(() => Install(() =>
            {
                attempted = true;
                Check(File.ReadAllText(file) == "new");
                throw new InvalidDataException();
            })));
            Check(attempted);
            Check(File.ReadAllText(file) == "old" && !File.Exists(Path.Combine(target, "Core.dll")));
            Install(() => Check(File.ReadAllText(file) == "new"));
            Check(File.ReadAllText(Path.Combine(target, "mine.txt")) == "keep");
        }
        finally { Directory.Delete(root, true); }
        Console.WriteLine("PASS stable to Beta, skip and promotion, draft flags, signed archives, safe extraction and rollback");
    }
}
