import SwiftUI

struct GitHubLoginPanel: View {
  @EnvironmentObject private var store: Store
  @Environment(\.openURL) private var openURL
  var repository: String?
  var renew = false
  var collaborationRepository: String?
  private var upgradeCollaboration: Bool { collaborationRepository != nil }
  let cancel: () -> Void
  let completed: () -> Void
  @State private var clientID = ""
  @State private var code: String?
  @State private var issue: String?
  @State private var request: Task<Void, Never>?

  private var canReuseAuthorization: Bool {
    repository != nil && !renew && store.profile.hasBrowserRepositoryAccess
  }
  private var access: GitHubOAuth.Access {
    if canReuseAuthorization || (renew && repository == nil) { return store.profile.browserAccess }
    return GitHubOAuth.signInAccess
  }
  private var title: String {
    if renew && repository == nil { return L("重新验证 GitHub 登录") }
    if access == .repository { return L("授权仓库同步") }
    if repository != nil || upgradeCollaboration { return L("授权仓库同步与协作") }
    return L("登录 GitHub")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label(title, systemImage: "person.crop.circle")
          .font(DaypickStyle.panelTitle)
        Spacer()
        Button {
          request?.cancel()
          cancel()
        } label: { Image(systemName: "xmark.circle.fill") }
          .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel(L("关闭"))
      }
      if store.profile.pendingLoginUpgrade == true {
        Text(L("登录方式已升级，不再支持手动令牌。请重新登录 GitHub，故事和加密口令已保留。"))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if repository != nil || upgradeCollaboration {
        Text(verbatim: repository ?? collaborationRepository ?? "")
          .font(DaypickStyle.heading).lineLimit(1).truncationMode(.middle)
        if let account = store.profile.browserAccount {
          let repo = (repository ?? collaborationRepository).flatMap { try? GitHubRepository($0) }
          Text(verbatim: store.accountLabel(account, for: repo)).foregroundStyle(.secondary)
        }
      } else if renew {
        Text(L("请使用 %1$@ 重新验证现有权限。", store.profile.browserAccount.map { store.accountLabel($0, for: store.storyRepository) } ?? ""))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      } else {
        Text(L("登录可查看和接受故事邀请，并一次授权仓库同步与协作。Daypick 只会连接你确认的仓库。"))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if access == .collaboration {
        Text(L("repo 可读写账号有权访问的公开和私有仓库。read:org 可读取组织及团队成员关系和组织项目，用于验证协作者名单。"))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      } else if access == .repository && code != nil {
        Text(L("请使用 %1$@ 授权。GitHub 的 repo 权限可读写该账号有权访问的所有公开和私有仓库。Daypick 只用于你单独授权的仓库。", store.profile.browserAccount.map { store.accountLabel($0, for: store.storyRepository) } ?? ""))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Text(L("offline_access 允许 Daypick 自动续期，令牌仅保存在本机钥匙串中。"))
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let code {
        Text(L("在 GitHub 输入下方验证码并确认授权。请勿分享验证码。"))
          .fixedSize(horizontal: false, vertical: true)
        Text(verbatim: code).font(.system(size: 24, weight: .semibold, design: .monospaced))
          .textSelection(.enabled).frame(maxWidth: .infinity).padding(.vertical, 12)
          .background(.primary.opacity(0.055), in: .rect(cornerRadius: 12))
        HStack {
          Link("github.com/login/device", destination: GitHubOAuth.verificationURL)
          Spacer()
          Button(L("复制验证码并打开 GitHub")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            openURL(GitHubOAuth.verificationURL)
          }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
      }
      if request != nil {
        HStack {
          ProgressView().controlSize(.small)
          Text(code == nil ? L("正在检查 GitHub 授权…") : L("正在等待浏览器授权…")).foregroundStyle(.secondary)
        }
      } else {
        if GitHubOAuth.bundledID.isEmpty && (repository == nil || !GitHubOAuth.validID(clientID)) {
          Text(L("此构建需要 Daypick 的 OAuth Client ID。只填公开的 Client ID，不要输入密钥或令牌。"))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          TextField(String("Client ID"), text: $clientID).textFieldStyle(.roundedBorder)
          Link(L("注册 OAuth App 并启用 Device Flow"),
            destination: URL(string: "https://github.com/settings/applications/new")!)
        }
        if let issue { Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        HStack {
          Button(repository == nil && !renew && !upgradeCollaboration ? L("继续本地使用") : L("返回"), action: cancel)
          Spacer()
          Button(canReuseAuthorization ? L("继续") : L("获取 GitHub 验证码"), action: start)
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            .disabled(!GitHubOAuth.validID(clientID.clean))
        }
      }
    }
    .onAppear {
      clientID = store.profile.loginClientID
      if canReuseAuthorization && GitHubOAuth.validID(clientID) { start() }
    }
    .onDisappear { request?.cancel() }
  }

  private func start() {
    guard request == nil else { return }
    issue = nil
    let oauth = GitHubOAuth(clientID: clientID.clean, access: access, fetch: store.memberService.fetch)
    request = Task { @MainActor in
      defer { code = nil; request = nil }
      do {
        if store.requiresCredentialCleanup {
          try await store.upgradeGitHubLogin(using: .shared)
          try Task.checkCancellation()
        }
        try await store.authorizeGitHub(oauth, repository: repository, renew: renew) {
          if !Task.isCancelled { code = $0 }
        }
        if !Task.isCancelled { completed() }
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }
}

struct GitHubJoinButton: View {
  @EnvironmentObject private var store: Store

  var body: some View {
    HStack {
      if let viewer = store.inbox.viewer {
        let name = store.displayName(viewer)
        GitHubAvatar(member: viewer, size: 22, displayName: name)
        Text(name).lineLimit(1)
        Button(store.inbox.title) { store.openInvitationInbox() }
      } else {
        Button(L("登录 GitHub")) { store.panel = .githubLogin }.buttonStyle(.borderedProminent)
      }
      Spacer()
      Button(L("连接 GitHub 仓库…")) { store.openSync() }
    }
  }
}
