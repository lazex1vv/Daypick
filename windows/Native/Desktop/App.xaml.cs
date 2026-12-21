global using System.IO;
global using System.Windows;
global using System.Windows.Controls;
global using System.Windows.Media;
global using System.Windows.Input;
global using System.Windows.Threading;
global using System.Text.Json.Nodes;
global using System.Text.Json;
global using System.Globalization;
global using static Daypick.Data;
global using static Daypick.Workspace;
using System.Security.Cryptography;

namespace Daypick;

public partial class App : Application
{
#if DAYPICK_SMOKE
    protected override void OnStartup(StartupEventArgs e)
    {
        ShutdownMode=ShutdownMode.OnExplicitShutdown;
        try { Shell.Smoke(); Shutdown(0); }
        catch(Exception ex) { Console.Error.WriteLine(ex); Shutdown(1); }
        finally { Directory.Delete(Storage.Root,true); }
    }
#else
    Mutex? instance;
    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var lang = new Languages();
        try { if (File.Exists(Storage.Preference)) lang.Choice = File.ReadAllText(Storage.Preference).Trim(); }
        catch (IOException) { }
        if (e.Args is ["--install-update", var pid] && int.TryParse(pid, out int previous))
        {
            WindowsUpdate.Install(previous, lang);
            Shutdown();
            return;
        }
        instance = new Mutex(true, @"Local\Daypick.Windows.Native", out bool first);
        if (!first) { Shutdown(); return; }
        try
        {
            Directory.CreateDirectory(Storage.Root);
            var workspace = Storage.Load(lang);
            new Shell(workspace, lang).Show();
            if (e.Args is ["--updated", var token, var parent] && Guid.TryParseExact(token, "N", out var id)
                && int.TryParse(parent, out int helper)) WindowsUpdate.Ready(id, helper);
        }
        catch
        {
            MessageBox.Show(lang.Get("无法解锁或读取本机工作区。请使用原 Windows 用户登录，检查磁盘权限。原文件已保留。"), "Daypick");
            Shutdown(1);
        }
    }
#endif
}

static class Storage
{
#if DAYPICK_SMOKE
    public static readonly string Root=Directory.CreateTempSubdirectory("DaypickSmoke-").FullName;
#else
    public static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Daypick");
#endif
    public static readonly string Preference = Path.Combine(Root, "interface-language.txt");
    static readonly string FileName = Path.Combine(Root, "workspace.dat");
    static readonly string Backups = Path.Combine(Root, "backups");
    public static void Write(string path, byte[] bytes)
    {
        var tmp = path + "." + Id() + ".tmp";
        try
        {
            using (var stream = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            { stream.Write(bytes); stream.Flush(true); }
            File.Move(tmp, path, true);
        }
        finally { if (File.Exists(tmp)) File.Delete(tmp); }
    }
    static byte[] Protect(JsonNode data)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(data);
        try { return ProtectedData.Protect(bytes, null, DataProtectionScope.CurrentUser); }
        finally { CryptographicOperations.ZeroMemory(bytes); }
    }
    public static Workspace Load(Languages lang)
    {
        if (!File.Exists(FileName))
        {
            var fresh = Seed(k => lang.Get(k));
            Save(fresh);
            return fresh;
        }
        return new Workspace(ReadState());
    }
    static JsonObject ReadState()
    {
        var clear = ProtectedData.Unprotect(File.ReadAllBytes(FileName), null, DataProtectionScope.CurrentUser);
        try
        {
            var state = JsonNode.Parse(clear)!.AsObject();
            Validate(state.ArrayOf("lines"));
            return state;
        }
        finally { CryptographicOperations.ZeroMemory(clear); }
    }
    // Runs on the same dispatcher as Save. Never commit unmerged in-memory edits during renewal.
    public static bool ReplaceLogin(Workspace workspace, JsonObject previous, JsonObject next)
    {
        if (!GitHub.SameSession(workspace.State["account"], previous) || !File.Exists(FileName)) return false;
        var persisted = ReadState();
        if (!GitHub.SameSession(persisted["account"], previous)) return false;
        persisted["account"] = next.DeepClone();
        Write(FileName, Protect(persisted));
        workspace.State["account"] = next.DeepClone();
        return true;
    }
    public static void Save(Workspace w)
    {
        Validate(w.State.ArrayOf("lines"));
        Write(FileName, Protect(w.State));
    }
    public static void Backup(Workspace w)
    {
        Directory.CreateDirectory(Backups);
        Write(Path.Combine(Backups, $"{Now}-{Id()}.dat"), Protect(w.State.ArrayOf("lines")));
        foreach (var path in Versions().Skip(10)) File.Delete(path);
    }
    public static IEnumerable<string> Versions() => Directory.Exists(Backups) ?
        Directory.GetFiles(Backups, "*.dat").OrderDescending() : [];
    public static JsonArray ReadBackup(string path)
    {
        var bytes = ProtectedData.Unprotect(File.ReadAllBytes(path), null, DataProtectionScope.CurrentUser);
        try { return JsonNode.Parse(bytes)!.AsArray(); }
        finally { CryptographicOperations.ZeroMemory(bytes); }
    }
}
