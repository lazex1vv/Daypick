using System.Net;
using System.Net.Http.Json;
using System.Text.Json.Nodes;
using Daypick;
using static Daypick.Data;

// In-memory GitHub transport. Revisions are immutable and only the final ref is published.
sealed class GitHubTests : HttpMessageHandler
{
    readonly Dictionary<string, JsonObject> objects = [];
    public string Head = "";
    public int Updates;
    public List<string> Reads = [];
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        const string prefix = "/repos/demo/planner/git/";
        var url = request.RequestUri!;
        if (url.Host != "api.github.com" || !url.AbsolutePath.StartsWith(prefix) || request.Headers.Authorization?.Scheme != "Bearer")
            throw new Exception("Unexpected GitHub request");
        var path = url.AbsolutePath[prefix.Length..];
        JsonObject input = request.Content == null ? new() : JsonNode.Parse(await request.Content.ReadAsByteArrayAsync(ct))!.AsObject();
        HttpResponseMessage Send(object obj) => new(HttpStatusCode.OK) { Content = JsonContent.Create(obj) };
        if (path == "ref/heads/daypick-sync")
            return Head == "" ? new HttpResponseMessage(HttpStatusCode.NotFound) : Send(new { @ref = "refs/heads/daypick-sync", @object = new { sha = Head, type = "commit" } });
        if (path is "refs" or "refs/heads/daypick-sync")
        {
            if (Head == "" ? input.Text("ref") != "refs/heads/daypick-sync" : input["force"]?.GetValue<bool>() != false)
                throw new Exception("Unsafe update");
            Head = input.Text("sha"); Updates++; return Send(new { });
        }
        if (request.Method == HttpMethod.Get)
        {
            var sha = path.Split('/').Last();
            if (path.StartsWith("commits/")) Reads.Add(sha);
            return Send(objects[sha]);
        }
        var id = (objects.Count + 1).ToString("x40");
        switch (path)
        {
            case "blobs":
                var data = Convert.FromBase64String(input.Text("content"));
                if (!data.AsSpan(0, 4).SequenceEqual("DPK1"u8)) throw new Exception("Unexpected plain content");
                input["size"] = data.Length;
                break;
            case "trees":
                var f = input["tree"]![0]!;
                f["size"] = objects[f.Text("sha")].Num("size");
                input["truncated"] = false;
                break;
            case "commits":
                input["tree"] = Obj(new { sha = input.Text("tree") });
                break;
            default: throw new Exception("Unexpected endpoint");
        }
        input["sha"] = id; objects.Add(id, input);
        return Send(new { sha = id });
    }
    public static async Task Run()
    {
        var transport = new GitHubTests();
        using var http = new HttpClient(transport);
        var client = new GitHub(Guid.NewGuid().ToString(), http);
        var pass = Guid.NewGuid().ToString();
        Repository Open() => new(client, "demo/planner", pass);
        var initial = Open();
        await initial.Load();
        var w = Workspace.Seed(k => k);
        var a = w.StoryLines.Copies(); string id = w.Current.Story();
        await initial.Write(a);
        w.NewLine("Private", false);
        var mixed = w.Lines.Copies();
        try { await initial.Write(mixed); throw new Exception("Leaked personal story"); }
        catch (InvalidDataException) { }
        var b = Workspace.Seed(k => "B " + k);
        await initial.Write(b.StoryLines.Copies());
        var sibling = initial.Stories.Find(b.Current.Story()).Text("revision");
        var fresh = Open(); await fresh.Load();
        var read = await fresh.Story(id);
        if (!JsonNode.DeepEquals(read, a) || transport.Reads.Contains(sibling) || fresh.Stories.Count() != 2) throw new Exception("Selective read failed");
        var stale = Open(); await stale.Load();
        await fresh.Write(a);
        try { await stale.Write(a); throw new Exception("Overwrote a concurrent head"); }
        catch (InvalidDataException) { }
        if (transport.Updates != 3 || transport.Head != fresh.Base || fresh.Stories.Find(b.Current.Story()).Text("revision") != sibling)
            throw new Exception("Unexpected head or sibling change");
        Console.WriteLine("PASS encrypted GitHub transport, selective reads, private story isolation and non-force update");
    }
}
