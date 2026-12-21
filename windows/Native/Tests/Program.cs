using System.Text.Json.Nodes;
using Daypick;
using static Daypick.Data;
using static Daypick.Workspace;

static void Check(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}
static void Reject(Action action)
{
    try { action(); } catch (InvalidDataException) { return; }
    throw new Exception("Invalid input accepted");
}
var fast = QuickEntry.Parse("Review 2027-1-2 18:30 高 // Details");
Check(fast.Text("day") == "2027-01-02" && fast.Text("title") == "Review" && fast.Num("due") == 1110 &&
    fast.Num("priority") == 0 && fast.Text("notes") == "Details", "Quick entry");
Reject(() => QuickEntry.Parse("Test 2027-02-29"));
Reject(() => QuickEntry.Parse("Test 25:00"));
var lang = new Languages { Choice = "en" };
var w = Seed(k => lang.Get(k));
var lines = w.State.ArrayOf("lines");
Validate(lines);
Check(w.Current.Text("name") == "Quick Start" && Languages.FromCulture("zh-HK") == "zh-Hant", "Language");
lang.Choice = "zh-Hant";
Check(lang.Get("看板") == "看板" && w.Current.Text("name") == "Quick Start", "Language changed data");
var line = w.Current;
var assigned = Obj(new { assignee = new { id = 101, login = "test-alice" },
    additionalAssignees = new[] { new { id = 102, login = "test-bob" } } });
var unassigned = new JsonObject();
Check(assigned.MatchesAssignees(new HashSet<long> { 102, 103 }) &&
    !assigned.MatchesAssignees(new HashSet<long> { 103 }) &&
    !unassigned.MatchesAssignees(new HashSet<long> { 101 }) &&
    unassigned.MatchesAssignees(new HashSet<long>()), "Assignee filter matches any selected ID, including secondary assignees");
var first = Cards(line).First();
var originalTag = first.Item.Rows("tags").First().Text("name");
var snapshots = line.ArrayOf("events").DeepClone().AsArray();
w.ChangeTag(originalTag, "Sample", "red");
Check(w.Tagged("Sample").Any() && JsonNode.DeepEquals(snapshots, line.Rows("events").Take(snapshots.Count).Copies()), "Tag snapshot");
w.ChangeTag("Sample", null, "red");
Check(!w.Tagged("Sample").Any(), "Delete tag");
var b = w.Fork("Branch");
w.RenameBranch(b, "Branch 2");
var t = w.Create(b, Obj(new { title = "New", day = "2027-01-01" }));
w.Place(t, first.Status, first);
Check(t.Item.Rank() < first.Item.Rank(), "Position");
Check(t.Covers(new DateTime(2027, 1, 1)), "Coverage");
Reject(() => w.Archive());
w.Column(null, "QA", "eye");
var status = line.Columns().Last().Num("id");
w.OrderColumn(status, 0);
w.Edit(t, Obj(new { status }));
var other = w.NewLine("Second", true);
w.Select(line);
w.MoveBranch(b, other);
Validate(lines);
Check(w.Current == other && other.Rows("branches").Contains(b), "Move branch");
w.MoveBranch(b, line);
w.Select(other);
var dest = other.Rows("branches").First();
w.Remove(t, other, dest);
Check(Cards(other).Single().Status == status && !b.Own().Any(), "Task transfer");
var moved = Cards(other).Single();
w.Edit(moved, Obj(new { status = 2 }));
w.Archive();
Reject(() => w.Edit(moved, Obj(new { title = "Wrong" })));
w.CloseBranch(b, "completed");
Validate(lines);
Console.WriteLine("PASS languages, tags, branch moves, board ordering, cross-line transfer, archive protection");
var prior = lines.DeepClone().AsArray();
var remote = lines.DeepClone().AsArray();
first.Item["futureField"] = 42;
w.Edit(first, Obj(new { notes = "Windows" }));
var rw = new Workspace(new JsonObject { ["lines"] = remote });
var second = Cards(rw.Current).Single(c => c.Id == first.Id);
rw.Edit(second, Obj(new { priority = first.Item.Num("priority") == 0 ? 1 : 0 }));
var merged = StoryMerge.Combine(prior, lines, remote);
var match = Cards(merged[0]!.AsObject()).Single(c => c.Id == first.Id);
Check(match.Item.Num("futureField") == 42 && match.Item.Text("notes") == "Windows" && match.Item.Num("priority") == second.Item.Num("priority"), "Merge");
Console.WriteLine("PASS independent concurrent edits and unknown fields");
var password = Guid.NewGuid().ToString();
var bytes = EncryptedBackup.Seal(merged, password);
Check(JsonNode.DeepEquals(merged, EncryptedBackup.Open(bytes, password)), "Round trip");
Reject(() => EncryptedBackup.Open(bytes, Guid.NewGuid().ToString()));
bytes[^1] ^= 1;
Reject(() => EncryptedBackup.Open(bytes, password));
Console.WriteLine("PASS encrypted backup, wrong password and modified file");
if (args.Length == 2)
{
    string key = Environment.GetEnvironmentVariable("DAYPICK_TEST_PASSPHRASE")!;
    if (Environment.GetEnvironmentVariable("DAYPICK_TEST_PUBLIC") is string publicKey)
    {
        var payload = File.ReadAllBytes(args[0]);
        var signature = File.ReadAllBytes(args[0] + ".sig");
        Check(signature.Length == 64 && Org.BouncyCastle.Math.EC.Rfc8032.Ed25519.Verify(signature, 0,
            Convert.FromBase64String(publicKey), 0, payload, 0, payload.Length), "Swift signature verification");
        Console.WriteLine("PASS Windows verified the Swift release signature");
    }
    var old = EncryptedBackup.Open(File.ReadAllBytes(args[0]), "备份测试密钥-e\u0301-daypick").AsArray();
    Validate(old);
    var imported = new Workspace(new JsonObject { ["lines"] = old });
    var card = Cards(imported.Current).First();
    imported.Edit(card, Obj(new { notes = "Native Windows" }));
    File.WriteAllBytes(args[1], EncryptedBackup.Seal(old, key));
    File.WriteAllBytes(args[1] + ".new", EncryptedBackup.Seal(merged, key));
    Console.WriteLine("PASS external backup import and re-export");
}
await GitHubTests.Run();

await UpdateTests.Run();
await SessionTests.Run();
