using System.Diagnostics;
using System.Net.Http;
using System.Reflection;
using System.Xml.Linq;

namespace Daypick;

sealed partial class Shell
{
    static readonly string SkippedFile = Path.Combine(Storage.Root, "skipped-beta.txt");
    static AppVersion? SkippedBeta => File.Exists(SkippedFile) ? AppVersion.Parse(File.ReadAllText(SkippedFile)) : null;
    AppVersion? availableVersion;
    DateTime nextCheck;
    async void CheckPublicUpdates()
    {
        if (busy || DateTime.UtcNow < nextCheck) return;
        nextCheck = DateTime.UtcNow.AddDays(1);
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            using var http = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false });
            var release = await new ReleaseFeed(http).Check(WindowsUpdate.Current, timeout.Token, SkippedBeta);
            if (!busy && IsVisible && release != null && WindowsUpdate.Current.Accepts(release.Version, SkippedBeta))
                availableVersion = release.Version;
        }
        catch { } // No authorization prompts during startup.
    }

    bool OfferDownload(AppVersion version)
    {
        var panel = Stack();
        panel.Children.Add(Label(L("发现新版本 {0}，现在下载吗？", version)));
        var dialog = Dialog(L("检查应用更新"), panel, () => { }, L("下载更新"));
        if (version.Beta != null)
            panel.Children.Add(Btn(L("跳过此版本"), () =>
            {
                Storage.Write(SkippedFile, System.Text.Encoding.ASCII.GetBytes(version.ToString()));
                availableVersion = null;
                dialog.DialogResult = false;
            }));
        return dialog.ShowDialog() == true;
    }

    static string ProductSetting(string name)
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Product.plist")!;
        return XDocument.Load(stream).Descendants("key").Single(k => k.Value == name).ElementsAfterSelf().First().Value;
    }

    async void CheckUpdates()
    {
        if (busy || !Flush()) return;
        var root = (Grid)Content;
        busy = true;
        root.Children[0].IsEnabled = false;
        string? stage = null;
        using var timeout = new CancellationTokenSource(TimeSpan.FromMinutes(5));
        using var http = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false });
        try
        {
            var current = WindowsUpdate.Current;
            Toast(L("正在检查应用更新…"));
            var feed = new ReleaseFeed(http);
            Release? release;
            try { release = await feed.Check(current, timeout.Token, SkippedBeta); }
            catch (InvalidDataException ex) when (ex.Message == ReleaseFeed.Access && w.User != null)
            {
                if (!Confirm(L("允许本次使用 @{0} 读取 ltfishchan/Daypick 的私有发布版本？", w.User.Text("login")))) return;
                await Client.Restore(refresh: true);
                feed = new ReleaseFeed(http, Client);
                release = await feed.Check(current, timeout.Token, SkippedBeta);
            }
            if (release == null) { Toast(L("已是最新版本。")); return; }
            availableVersion = release.Version;
            if (!OfferDownload(release.Version)) return;
            Require(!drafts.Values.Any(t => !string.IsNullOrWhiteSpace(t)), "请先处理未提交的任务草稿，再安装更新。");
            Toast(L("正在下载并验证更新…"));
            var data = await feed.Download(release, timeout.Token);
            var key = Convert.FromBase64String(ProductSetting("DaypickUpdatePublicKey"));
            stage = Path.Combine(AppContext.BaseDirectory, ".daypick-update-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(stage);
            await Task.Run(() => UpdateFiles.Extract(data.Zip, data.Signature, key, release.Version, stage));
            var executable = Path.Combine(stage, "Daypick", "Daypick.exe");
            Require(FileVersionInfo.GetVersionInfo(Path.Combine(stage, "Daypick", "Daypick.dll")).ProductVersion?.Split('+')[0]
                == release.Version.ToString(), ReleaseFeed.Invalid);
            if (!Confirm(L("已验证 {0}。现在替换应用并重新启动？", release.Version))) return;
            Storage.Save(w);
            WindowsUpdate.Start(executable, "--install-update", Environment.ProcessId.ToString()).Dispose();
            stage = null;
            busy = false;
            Close();
        }
        catch (InvalidDataException ex) { Warn(ex); }
        catch { Toast(L("更新失败，请检查网络和安装目录的写入权限。")); }
        finally
        {
            if (stage != null) WindowsUpdate.Clean(stage);
            busy = false;
            root.Children[0].IsEnabled = true;
        }
    }
}

static class WindowsUpdate
{
    public static AppVersion Current => AppVersion.Parse(Assembly.GetExecutingAssembly()
        .GetCustomAttribute<AssemblyInformationalVersionAttribute>()!.InformationalVersion.Split('+')[0])
        ?? throw new InvalidDataException(ReleaseFeed.Invalid);
    public static Process Start(string exe, params string[] args)
    {
        var info = new ProcessStartInfo(exe) { WorkingDirectory = Path.GetDirectoryName(exe)!, UseShellExecute = false };
        foreach (var arg in args) info.ArgumentList.Add(arg);
        return Process.Start(info) ?? throw new IOException();
    }
    public static void Clean(string stage)
    {
        try { Directory.Delete(stage, true); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
    static string EventName(Guid id) => @"Local\Daypick.Update." + id.ToString("N");

    // Only the verified app in a fresh subfolder runs as the helper. No caller-supplied target path.
    public static void Install(int previous, Languages lang)
    {
        var source = new DirectoryInfo(AppContext.BaseDirectory);
        var stage = source.Parent!;
        var target = stage.Parent!;
        string exe = Path.Combine(target.FullName, "Daypick.exe");
        bool exited = false;
        try
        {
            const string prefix = ".daypick-update-";
            Require(source.Name == "Daypick" && stage.Name.StartsWith(prefix, StringComparison.Ordinal) &&
                source.LinkTarget == null && stage.LinkTarget == null && File.Exists(exe));
            var id = Guid.ParseExact(stage.Name[prefix.Length..], "N");
            var old = AppVersion.Parse(FileVersionInfo.GetVersionInfo(Path.Combine(target.FullName, "Daypick.dll"))
                .ProductVersion?.Split('+')[0] ?? "");
            Require(old != null && old.Accepts(Current));
            try
            {
                using var original = Process.GetProcessById(previous);
                Require(original.WaitForExit(30000));
            }
            catch (ArgumentException) { } // The previous instance has already exited.
            exited = true;
            using var ready = new EventWaitHandle(false, EventResetMode.ManualReset, EventName(id));
            UpdateFiles.Install(source.FullName, target.FullName, Path.Combine(stage.FullName, "backup"), () =>
            {
                using var next = Start(exe, "--updated", id.ToString("N"), Environment.ProcessId.ToString());
                while (!ready.WaitOne(200))
                    if (next.HasExited && !ready.WaitOne(0)) throw new IOException();
            });
        }
        catch
        {
            MessageBox.Show(lang.Get("无法安装更新，请检查安装目录和备份。"), "Daypick");
            if (exited && File.Exists(exe)) Start(exe).Dispose();
        }
    }
    public static async void Ready(Guid id, int helper)
    {
        if (!EventWaitHandle.TryOpenExisting(EventName(id), out var signal)) return;
        using (signal) signal.Set();
        try
        {
            using var process = Process.GetProcessById(helper);
            await process.WaitForExitAsync();
        }
        catch (ArgumentException) { }
        Clean(Path.Combine(AppContext.BaseDirectory, ".daypick-update-" + id.ToString("N")));
    }
}
