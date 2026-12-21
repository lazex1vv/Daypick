# Daypick 原生 Windows 版

Windows 10 / 11 x64。将便携包完整解压到同一文件夹，双击 Daypick.exe。保留同目录的 DLL 和 .NET 运行文件。程序使用 C# 和 WPF，打包时自带 .NET 桌面运行时。离线使用无需安装 Node.js、浏览器组件或 Git。

## 从旧版迁移

原生版在 `%LOCALAPPDATA%\Daypick` 建立独立工作区。旧版 Electron 的本机文件保持原样。首次迁移请先在旧版导出加密备份。打开原生版，从右上角账号菜单选择「导入加密备份」，输入导出时使用的口令。确认后将替换当前本机故事，自动备份原有数据并断开故事关联。迁移后需重新登录和连接仓库。共享故事请在本机与仓库内容一致时重新关联。

工作区和最近 10 份自动备份使用 Windows 当前用户的 DPAPI 保护。更换 Windows 账号或设备前先导出带独立口令的 .enc 文件。导出的备份包含全部故事，不含 GitHub 凭据、仓库口令和界面语言。

## 使用

- 工具栏左侧切换故事，中央切换看板、主支线图、热力图和日历。右侧提供更新、详情和账号菜单。账号菜单可切换亮暗模式、简体中文、繁體中文、English 或跟随系统。
- 侧栏显示当前视图名称和故事中的主支线。选择主线可以查看所有活动支线的任务。选择支线只显示该支线。通过行尾菜单编辑支线、移动支线或完成主线。归档内容只读。
- 在看板某一列点加号创建任务。标题可输入 `整理周报 明天 18:30 高 // 附上链接`。拖动列标题调整顺序，拖动任务调整顺序或状态。右侧详情会自动保存编辑。使用 Ctrl+N 新建，Ctrl+F 搜索，Ctrl+Z 撤销可撤销的本地操作。
- 在主支线图点状态图标查看任务。热力图可按执行人、优先级和状态分组。日历支持日、周、月视图和拖动改期。
- 登录 GitHub 后可关联仓库，并从该仓库的「选择故事」加入共享故事。发布本机故事需要选择目标仓库并确认。工具栏更新仅同步当前共享故事。保存共享编辑后会在空闲 30 秒时尝试同步。
- 登录时申请离线访问权限。启动、轮询和同步时使用 Windows 当前用户的 DPAPI 保护的登录凭据，核对 GitHub 数字账号 ID。有效期不足 5 分钟时自动续期，收到 401 时尝试刷新并重试一次。断网、限流或仓库权限不足不会清除登录。刷新凭据失效后才提示重新授权。旧版登录若没有刷新凭据，可以继续使用至失效，也可以在头像菜单提前重新授权一次。
- 同步使用 daypick-sync 分支、DPK1 加密和格式 2 目录。旧版整库快照只读，需在 Mac 升级后再上传。发生无法合并的冲突时保留本机数据，请先导出备份。

## 应用更新

在右上角账号菜单选择「检查应用更新」。程序每天首次激活时检查公开版本，不携带协作凭据。私有发布需要单独确认读取权限。正式版与 Beta 都可以升级，例如 `1.0.0` → `1.1.0-beta-2` → `1.1.0-beta-10` → `1.1.0`。选择「跳过此版本」会在这台设备上忽略该 Beta 和更早的 Beta，仍显示适用的正式版和更高版本的 Beta。

将便携版解压到有写入权限的专用文件夹。下载后先验证发布签名，再解压并核对版本。确认安装后应用会退出、替换文件并重启。工作区、登录与语言偏好保留在本机。旧客户端若没有这个入口，请先手动安装一次支持更新的版本。

## 编译和验证

从项目根目录执行。开发机需要 .NET 10 SDK。首次构建会从 NuGet 还原微软 Windows 桌面框架与 BouncyCastle.Cryptography。打包还需要 Python 3.10 或更高版本。macOS 上的互通测试需要 Xcode。

| 命令 | 用途 |
| --- | --- |
| `make check-windows` | 交叉编译 Windows x64，检查 PE 架构、WPF 依赖和浏览器运行文件 |
| `make test-windows` | 在 Mac 验证原生数据规则、模拟 GitHub 传输、Swift 与 C# 双向加密兼容性 |
| `dotnet run --project windows/Native/Tests` | 单独运行 .NET 数据和同步测试 |
| `dotnet run --project windows/Native/Desktop -p:DaypickSmoke=true` | 在 Windows x64 的临时工作区测试三种语言、四个视图、侧栏、编辑保存和 DPAPI 重读 |
| `dotnet run --project windows/Native/Desktop` | 在 Windows 上运行原生程序 |
| `make package-windows VERSION=1.1.0` | 从 Mac 制作自包含 Windows 便携包 |
| `python windows/package.py --version 1.1.0` | 在 Windows 上制作同款便携包 |

打包入口使用 `dotnet publish` 编译 `Native/Desktop/Daypick.csproj`，默认读取其 `<Version>` 和 `<DaypickBuild>`。构建号为正整数，省略时保留现值。打包失败会回滚并保留并发编辑。重复打包会追加目录后缀，不改变构建号。

- 本地测试用 `make package-windows VERSION=1.1.0-beta BUILD=7`，也可用 `python windows/package.py --version 1.1.0-beta-7`。输出在 `dist/windows/local/v1.1.0-beta-7/build7/`。
- 发布机用 `make release-windows VERSION=1.1.0-beta BUILD=7` 或 `python windows/package.py --release --version 1.1.0-beta-7`，使用与 macOS 相同的 Ed25519 发布密钥及内置公钥。密钥保存在发布机用户目录的 `.config/daypick-release/ed25519.key`。密钥缺失或不匹配将停止发布。发布签名只用于应用内更新，未做 Windows Authenticode 签名。
- 把 `dist/windows/releases/v1.1.0-beta-7/build7/` 内的版本化便携包、`Daypick-Windows-x64.zip`、`Daypick-Windows-x64.zip.sig` 和 SHA-256 清单与 Mac 发布附件放在同一个 GitHub Release。标签为 `v1.1.0-beta-7`，勾选 Pre-release。正式版用 `VERSION=1.1.0`，取消勾选 Pre-release。
