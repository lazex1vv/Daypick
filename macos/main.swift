import SwiftUI

@main struct Daypick: App {
  #if DAYPICK_LIVE
    @StateObject private var store = Store(
      root: URL.applicationSupportDirectory.appendingPathComponent("Daypick Live"))
    private let title = "Daypick Live"
  #else
    @StateObject private var store = Store()
    private let title = "Daypick"
    // Local installs can replace the executable without changing the app version.
    private static let installation: String? = {
      guard let url = Bundle.main.executableURL,
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        let file = attributes[.systemFileNumber] as? NSNumber,
        let created = attributes[.creationDate] as? Date else { return nil }
      return "\(file.uint64Value)-\(created.timeIntervalSince1970)"
    }()
    @State private var preparingKeychain = false
    @State private var loginReady = false
    @State private var upgradeFailed = false
  #endif
  #if !DAYPICK_LIVE
  private func startUpgrade() {
    guard !preparingKeychain else { return }
    preparingKeychain = true
    upgradeFailed = false
    Task { @MainActor in
      defer { preparingKeychain = false }
      do {
        try await store.upgradeGitHubLogin(using: .shared)
        if let installation = Self.installation { await store.prepareKeychain(for: installation) }
        loginReady = true
        store.monitorRepository()
      } catch { upgradeFailed = true }
    }
  }
  #endif
  // Silent checks read public version tags only. An SSH check is always user initiated.
  @AppStorage("lastAppTagCheck") private var lastAppTagCheck = 0.0
  @Environment(\.scenePhase) private var scenePhase
  var body: some Scene {
    let locale = Localization.shared.locale
    Window(title, id: "workspace") {
      Group {
        #if DAYPICK_LIVE
          LiveHost()
        #else
          if loginReady { Root() }
          else if upgradeFailed {
            VStack(spacing: 12) {
              Text(L("无法移除本机钥匙串中的 GitHub 令牌。"))
              Button(L("重试")) { startUpgrade() }
              Button(L("继续本地使用")) { loginReady = true }
            }
          } else { ProgressView().controlSize(.small) }
        #endif
      }.environmentObject(store)
        #if !DAYPICK_LIVE
        .task(id: scenePhase) {
          guard scenePhase == .active, Date().timeIntervalSince1970 - lastAppTagCheck >= 86400,
            let current = AppVersion.installed else { return }
          lastAppTagCheck = Date().timeIntervalSince1970
          guard let result = try? await GitHubUpdate().latest(allowSSH: false),
            !Task.isCancelled, store.panel?.id != "appUpdate" else { return }
          if let tag = result.tag, let version = AppVersion(tag), current.canUpdate(to: version),
            !version.isBeta || UpdatePreferences().skippedBeta.map({ version > $0 }) != false {
            store.availableAppTag = tag
          } else {
            store.availableAppTag = nil
          }
        }
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
          guard phase == .active else { store.flushInspector(); return }
          #if !DAYPICK_LIVE
          guard !preparingKeychain else { return }
          guard loginReady else {
            if !upgradeFailed { startUpgrade() }
            return
          }
          if let installation = Self.installation {
            preparingKeychain = true
            Task { @MainActor in
              await store.prepareKeychain(for: installation)
              preparingKeychain = false
              store.monitorRepository()
            }
            return
          }
          #endif
          store.monitorRepository()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
          store.flushInspector()
        }
        .frame(minWidth: 840, minHeight: 520)
        .onChange(of: store.theme, initial: true) { _, theme in NSApp.appearance = theme == "system" ? nil : NSAppearance(named: theme == "light" ? .aqua : .darkAqua) }
        .environment(\.locale, locale)
    }
    .windowToolbarStyle(.unified(showsTitle: false))
    .defaultSize(width: 1180, height: 760)
    .commands {
      #if !DAYPICK_LIVE
      CommandGroup(replacing: .appInfo) {
        Button(L("关于 Daypick")) {
          let version = AppVersion.installed?.description ?? L("未知")
          NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: version])
        }
      }
      #endif
      CommandGroup(after: .appInfo) {
        LanguageMenu()
        #if !DAYPICK_LIVE
        Button(store.appUpdateTitle) { store.openAppUpdate() }
          .disabled(!store.editable || store.busy)
        #endif
      }
      CommandGroup(replacing: .newItem) {
        Button(L("添加卡片")) { store.focusID = UUID() }.keyboardShortcut("n")
          .disabled(!store.editable || store.workspace?.activeSelection == nil)
        Button(L("GitHub 仓库同步…")) { store.openSync() }.keyboardShortcut(",").disabled(
          !store.editable)
        Button(L("在访达中显示数据文件夹")) { NSWorkspace.shared.open(store.root) }
      }
      CommandGroup(after: .toolbar) {
        ForEach(Array(Page.allCases.enumerated()), id: \.offset) { n, p in
          Button(L(p.rawValue)) { store.page = p }.keyboardShortcut(
            KeyEquivalent(Character(String(n + 1)))
          ).disabled(!store.editable)
        }
      }
    }
  }
}
