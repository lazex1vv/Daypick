import SwiftUI
import UniformTypeIdentifiers

private struct BackupPreview {
  let content: String
  let summary: String
  let backup: Data
}

private struct RepositoryAuthorization {
  let path: String
  var renew = false
  var resumeJoin = false
  var resumeSelection: SyncInfo?
}

private enum CatalogState {
  case locked, ready(RepositoryCatalog, matching: StoryDirectory.Item?)
}

struct SyncPanel: View {
  @EnvironmentObject private var store: Store
  @State private var input = ""
  @State private var password = ""
  @State private var repeatPass = ""
  @State private var storyChoice: StoryAssociationChoice?
  @State private var choiceError: String?
  @State private var notice = ""
  @State private var preview: BackupPreview?
  @State private var candidate: SyncInfo?
  @State private var catalogState: CatalogState = .locked
  @State private var joining = Set<String>()
  private struct StoryJoin {
    let ids: Set<String>
    let verifyCollaboration: Bool
  }
  @State private var submission: StoryJoin?
  @Environment(\.scenePhase) private var scenePhase
  @State private var gitAvailable: Bool?
  @State private var checkID = 0
  @State private var activeGitCheck: Int?
  @State private var requestingInstall = false
  @State private var started = false
  @State private var checkingCatalog = false
  @State private var authorizing: RepositoryAuthorization?
  @State private var signingIn = false

  let local: Bool
  let action: SyncAction?

  init(local: Bool = false, action: SyncAction? = nil, prepared: PreparedSync? = nil) {
    if let prepared {
      _gitAvailable = State(initialValue: prepared.gitAvailable)
      _started = State(initialValue: prepared.gitAvailable)
      _candidate = State(initialValue: prepared.connection)
      if let catalog = prepared.catalog {
        _catalogState = State(initialValue: .ready(catalog, matching: nil))
      }
    }
    self.local = local
    self.action = action
  }

  private var invitation: String? { if case .join(let path) = action { return path }; return nil }
  private var association: RepositoryAssociation? {
    if case .association(let entry) = action { return entry }
    return nil
  }
  private var catalog: RepositoryCatalog? {
    if case .ready(let value, _) = catalogState { return value }
    return nil
  }
  private var connection: SyncInfo {
    if case .retry(let target, _) = action, let info = store.connection(target.address) { return info }
    return candidate ?? SyncInfo()
  }
  private var creating: Bool { candidate != nil && connection.head == nil && connection.needsPull != true }
  private var personalStories: [Story] {
    store.workspace?.stories.filter { store.workspace?.connection(for: $0.id) == nil } ?? []
  }
  private var showConnections: Bool {
    guard !store.connections.isEmpty else { return false }
    switch action {
    case nil: return true
    default: return false
    }
  }

  var body: some View {
    if signingIn {
      GitHubLoginPanel(cancel: { signingIn = false }) {
        signingIn = false
        store.monitorRepository()
      }
    } else if let authorization = authorizing {
      GitHubLoginPanel(repository: authorization.path, renew: authorization.renew, cancel: { authorizing = nil }) {
        authorizing = nil
        if let info = authorization.resumeSelection {
          run(loading: true) { try await choose(info) }
        } else if authorization.resumeJoin {
          connect(authorization.path)
        } else {
          notice = L("已取得 GitHub 仓库授权。")
        }
      }
    } else {
      content
    }
  }

  private var content: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text(local ? L("本地备份") : catalog != nil && association == nil ? L("选择故事") :
          showConnections && candidate == nil ? L("选择故事") : panelTitle).font(DaypickStyle.panelTitle)
        Spacer()
        Button { store.panel = nil } label: { Image(systemName: "xmark.circle.fill") }
          .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel(L("关闭"))
      }
      if let preview {
        Text(preview.summary)
        Text(store.connections.isEmpty ? L("导入前会备份本机工作区。") :
          L("导入会先备份本机工作区并断开仓库连接。恢复的故事只保存在本机，仓库数据不变。"))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
          Button(L("返回")) { self.preview = nil }
          Spacer()
          Button(L("确认替换"), role: .destructive) { restore(preview) }
        }
      } else if local {
        passwordFields
        HStack {
          Spacer()
          Button(L("导入加密备份…")) { importBackup() }
          Button(L("导出加密备份…")) { exportBackup() }.buttonStyle(.borderedProminent)
        }
      } else if gitAvailable == nil {
        ProgressView(L("正在检查系统 Git…")).controlSize(.small)
      } else if gitAvailable == false {
        gitSetup
      } else if case .retry(let target, let conversion) = action {
        if let repo = store.connection(target.address)?.repository { repositoryDetails(repo) }
        if conversion {
          Text(LegacyConversion().localizedDescription).fixedSize(horizontal: false, vertical: true)
        } else {
          Text(L("请重新输入工作区加密口令。"))
        }
        SecureField(L("工作区加密口令，至少 12 个字符"), text: $password)
        Button(conversion ? L("转换并更新") : L("解锁")) {
          let pass = password
          store.panel = nil
          Task { await store.updateStory(target, password: pass, allowConversion: conversion) }
        }
        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        .disabled((!conversion || !password.isEmpty) && password.clean.utf16.count < 12)
      } else if let repo = connection.repository {
        repositoryDetails(repo)
        switch catalogState {
        case .ready(let catalog, let match):
          if case .currentStory(let id) = association { storyAssociation(id, catalog: catalog, match: match) }
          else if association == .connections || (action == nil && catalog.head.isEmpty && connection.address.flatMap(store.connection) == nil) {
            confirmConnection(catalog)
          }
          else { storyPicker(catalog) }
        case .locked:
          if connection.address == repo.https &&
            (invitation != nil || store.connection(repo.https) != nil) { browserAccess(repo) }
          passwordFields
          HStack {
            Button(L("返回")) { reset() }
            Spacer()
            Button(association == nil ? L("选择故事") : L("继续")) { run(loading: true) { try await choose(connection) } }
              .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
              .disabled(password.clean.utf16.count < 12 || (creating && repeatPass.isEmpty))
          }
        }
      } else if showConnections {
        updateList
      } else if case .manage(let address) = action {
        if let info = store.connection(address) {
          if store.needsLoginConsent(info), let repo = info.repository {
            repositoryDetails(repo)
            Button(store.profile.browserAccount == nil ? L("登录 GitHub") : L("使用 GitHub 登录连接")) {
              run(loading: true) { try await choose(info) }
            }.buttonStyle(.borderedProminent)
          } else {
            Button(L("重试")) { run(loading: true) { try await choose(info) } }
          }
        } else {
          Text(L("仓库状态已变更。")).foregroundStyle(.secondary)
        }
      } else if let path = invitation {
        Label(path, systemImage: "lock.fill").font(DaypickStyle.heading)
        let repo = try? GitHubRepository(path)
        let useSavedAuthorization = repo.map { store.profile.browserAccount != nil &&
          store.profile.hasBrowserRepositoryAccess && !store.profile.usesBrowser(for: $0.https) } ?? false
        if useSavedAuthorization {
          Text(store.browserAccountForCollaboration != nil
            ? L("将复用 GitHub 授权连接此仓库，加入后同时验证协作权限。")
            : L("继续后，Daypick 将使用已有 GitHub 授权连接此仓库。"))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if let repo { browserAccess(repo) }
        passwordFields
        HStack {
          Spacer()
          Button(L("选择故事")) {
            if useSavedAuthorization {
              authorizing = RepositoryAuthorization(path: path, resumeJoin: true)
            } else {
              connect(path)
            }
          }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
           .disabled(password.clean.utf16.count < 12)
        }
      } else {
        connectionForm
      }
      if store.busy && !store.preparingPanel && submission == nil {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text(checkingCatalog && !local ? L("正在读取仓库故事…") : L("正在处理…")).font(DaypickStyle.detail).foregroundStyle(.secondary)
        }
      }
      if !notice.isEmpty { Text(notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    }
    .disabled(store.busy || submission != nil)
    .onChange(of: scenePhase) { _, phase in
      if phase == .active && gitAvailable == false { checkID += 1 }
    }
    .task(id: checkID) {
      guard !local, gitAvailable != true, gitAvailable == nil || checkID > 0 else { return }
      let request = checkID
      activeGitCheck = request
      defer { if activeGitCheck == request { activeGitCheck = nil } }
      let available = await Task.detached(priority: .userInitiated) { GitTools.available() }.value
      guard !Task.isCancelled else { return }
      gitAvailable = available
      guard available, !started else { return }
      started = true
      notice = ""
      if case .manage(let address) = action, let info = store.connection(address) {
        run(loading: true) { try await choose(info) }
      }
    }
  }

  private var panelTitle: String {
    if case .retry = action { return L("更新当前故事") }
    if case .manage = action { return L("选择故事") }
    if invitation != nil { return L("加入故事") }
    if case .currentStory(let id) = association,
      let story = store.workspace?.stories.first(where: { $0.id == id }) {
      return L("为「%1$@」关联仓库", story.name)
    }
    return L("关联仓库")
  }

  @ViewBuilder private func browserAccess(_ repo: GitHubRepository) -> some View {
    if store.profile.browserAccount != nil {
      if store.profile.usesBrowser(for: repo.https) {
        Button(L("重新验证 GitHub 仓库授权…")) {
          authorizing = RepositoryAuthorization(path: repo.path, renew: true)
        }.buttonStyle(.link)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          Text(L("通过 GitHub 登录授权仓库同步与协作。"))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Button(L("授权仓库同步与协作…")) { authorizing = RepositoryAuthorization(path: repo.path) }.buttonStyle(.link)
        }
      }
    }
  }

  private var updateList: some View {
    VStack(alignment: .leading, spacing: 12) {
      FadingScrollView {
        VStack(alignment: .leading, spacing: 12) {
          ForEach(store.connections, id: \.address) { info in
            let names = store.workspace?.stories(in: info).map(\.name).joined(separator: L("、")) ?? ""
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Label(info.repository?.path ?? "", systemImage: "book.closed")
                  .font(DaypickStyle.heading).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L("选择故事")) { run(loading: true) { try await choose(info) } }.buttonStyle(.link)
              }
              if !names.isEmpty { Text(names).foregroundStyle(.secondary).lineLimit(2).help(names) }
              if info.paused {
                Text(L("已退出全部共享故事")).foregroundStyle(.secondary)
              }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 10))
          }
        }
      }.frame(height: min(280, CGFloat(store.connections.count) * 108))
    }
  }

  private var connectionForm: some View {
    RepositoryConnectionForm(
      existing: association == nil ? [] : store.connections,
      input: $input,
      association: association,
      choose: { info in run(loading: true) { try await choose(info) } },
      connect: connect
    )
  }

  private func confirmConnection(_ catalog: RepositoryCatalog) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(L("连接后，可从个人菜单的「选择故事」加入仓库故事。连接时不会共享故事。"))
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button(L("返回")) { reset() }
        Spacer()
        Button(L("确认连接")) {
          run {
            try await store.completeRepositoryAssociation(.connections, with: connection, catalog: catalog, password: password)
            store.panel = nil
          }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
      }
    }
  }

  @ViewBuilder private func storyAssociation(_ id: String, catalog: RepositoryCatalog,
    match: StoryDirectory.Item?) -> some View {
    if let story = personalStories.first(where: { $0.id == id }) {
      VStack(alignment: .leading, spacing: 12) {
        associationOption(L("将「%1$@」发布为新故事", story.name), choice: .publishNew, story: id, catalog: catalog)
        if let match {
          Text(L("与仓库已有故事关联")).font(DaypickStyle.heading)
          associationOption(match.name, choice: .existing(match.id), story: id, catalog: catalog)
        }
        if let choiceError {
          Text(choiceError).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if storyChoice == .publishNew {
          Text(L("沿用「%1$@」的名称，将它的主线、支线、任务和历史共享到此仓库。", story.name))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          if catalog.isLegacy { legacyWarning }
        } else if case .existing = storyChoice {
          Text(L("已确认本机和仓库中的「%1$@」是同一故事，内容完全相同。确认后会启用同步，本次不会上传或替换任何故事。", story.name))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Button(L("返回")) { reset() }
          Spacer()
          Button(match == nil || storyChoice == .publishNew ? L("确认发布并共享") : L("确认关联")) {
            guard let storyChoice else { return }
            run {
              try await store.completeRepositoryAssociation(.currentStory(id), with: connection, catalog: catalog,
                password: password, choice: storyChoice, verifyCollaboration: shouldVerifyCollaboration)
              store.panel = nil
            }
          }.buttonStyle(.borderedProminent)
            .disabled(choiceError != nil || storyChoice == nil)
        }
      }
    } else {
      Text(L("故事已变更，请重新选择")).foregroundStyle(.secondary)
    }
  }

  private func associationOption(_ label: String, choice: StoryAssociationChoice, story: String,
    catalog: RepositoryCatalog) -> some View {
    Button {
      storyChoice = choice
      choiceError = nil
      do { try catalog.validateAssociation(choice, story: story) }
      catch { choiceError = error.localizedDescription }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: storyChoice == choice ? "largecircle.fill.circle" : "circle").accessibilityHidden(true)
        Text(verbatim: label).lineLimit(1).truncationMode(.middle)
        Spacer()
      }
      .padding(.horizontal, 8).frame(minHeight: 32)
    }.buttonStyle(MenuRow())
      .background(.primary.opacity(0.05), in: .rect(cornerRadius: 8))
      .accessibilityAddTraits(storyChoice == choice ? .isSelected : [])
  }

  private var legacyWarning: some View {
    Text(L("首次写入会把旧快照转换为独立加密的故事，请所有协作者升级客户端。"))
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }

  private func storyPicker(_ repo: RepositoryCatalog) -> some View {
    let available = repo.joinableStories(for: connection)
    let title = invitation == nil ? L("同步") : L("加入故事")
    let choices = VStack(alignment: .leading, spacing: 8) {
      Text(L("加入仓库故事")).font(DaypickStyle.heading)
      ForEach(available) { item in
        Toggle(item.name, isOn: checked(item.id, in: $joining))
      }
    }.toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
    return VStack(alignment: .leading, spacing: 16) {
      if !available.isEmpty {
        ViewThatFits(in: .vertical) {
          choices.fixedSize(horizontal: false, vertical: true)
          FadingScrollView { choices }.frame(height: 235)
        }
        .frame(maxHeight: 235)
        .fixedSize(horizontal: false, vertical: true)
      }
      if submission?.verifyCollaboration ?? shouldVerifyCollaboration {
        Text(L("将用同一次 GitHub 授权验证此仓库的协作权限。"))
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        if available.isEmpty {
          Text(repo.directory.stories.isEmpty ? L("仓库中暂无故事") : L("所有故事已加入"))
        }
        Spacer()
        Button { applyChoices(repo) } label: {
          ZStack {
            Text(L("同步中…")).hidden()
            Text(title).hidden()
            Text(submission == nil ? title : L("同步中…"))
          }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
          .disabled(!repo.canJoin(joining, in: connection))
      }
    }
  }

  private func checked(_ id: String, in ids: Binding<Set<String>>) -> Binding<Bool> {
    Binding(get: { ids.wrappedValue.contains(id) }, set: { on in
      if on { ids.wrappedValue.insert(id) } else { ids.wrappedValue.remove(id) }
    })
  }

  private func reset() {
    if case .manage = action {
      store.panel = nil
      return
    }
    candidate = nil
    catalogState = .locked
    storyChoice = nil
    choiceError = nil
    joining = []
    password = ""
    repeatPass = ""
    notice = ""
  }

  private func connect(_ input: String) {
    guard store.profile.browserAccount != nil else { signingIn = true; return }
    run(loading: true) {
      let repo = try GitHubRepository(input)
      let path = repo.path.lowercased()
      guard !store.connections.contains(where: { $0.repository?.path.lowercased() == path })
      else { throw Issue(L("此仓库已连接。")) }
      let result: (address: String, exists: Bool)
      if invitation != nil {
        result = try await store.probeInvitation(input)
      } else {
        result = try await store.probeWithLogin(repo)
      }
      if !result.exists {
        if invitation != nil { throw Issue(L("仓库里没有可载入的数据。")) }
      }
      let info = SyncInfo(address: result.address, needsPull: result.exists)
      if invitation != nil {
        try await choose(info)
      } else {
        catalogState = .locked
        candidate = info
      }
    }
  }

  private func choose(_ info: SyncInfo) async throws {
    guard let address = info.address else { return }
    if store.connection(address) != nil, store.needsLoginConsent(info), let repo = info.repository {
      guard store.profile.browserAccount != nil else { signingIn = true; return }
      authorizing = RepositoryAuthorization(path: repo.path, resumeSelection: info)
      return
    }
    let creating = info.head == nil && info.needsPull != true
    if creating && password != repeatPass { throw Issue(L("两次口令不一致")) }
    let repo: RepositoryCatalog
    do {
      repo = try await store.storyCatalog(for: info, password: password, restore: association == nil)
    } catch is SyncService.NeedsPassword {
      candidate = info
      throw SyncService.NeedsPassword()
    }
    let selected = store.connection(address) ?? info
    let match: StoryDirectory.Item?
    if case .currentStory(let id) = association {
      match = try await store.matchingRepositoryStory(id, with: selected, catalog: repo, password: password)
    } else {
      match = nil
    }
    candidate = selected
    catalogState = .ready(repo, matching: match)
  }

  private var shouldVerifyCollaboration: Bool {
    guard let address = connection.address else { return false }
    return store.connection(address) == nil && store.browserAccountForCollaboration != nil &&
      store.profile.usesBrowser(for: address)
  }

  private func applyChoices(_ repo: RepositoryCatalog) {
    guard !store.busy, submission == nil, repo.canJoin(joining, in: connection) else { return }
    let request = StoryJoin(ids: joining, verifyCollaboration: shouldVerifyCollaboration)
    // Set the inline progress state before run publishes busy. Keep the same
    // rows and verification hint through the sheet dismissal animation.
    submission = request
    run {
      if let path = invitation, !store.awaitingConnection.contains(path) {
        throw Issue(L("邀请已变更或失效，请检查最新列表。"))
      }
      try await store.updateStories(connection, joining: request.ids, password: password, expected: repo.head,
        verifyCollaboration: request.verifyCollaboration)
      if let id = repo.directory.stories.first(where: { request.ids.contains($0.id) })?.id, let address = connection.address, let info = store.connection(address),
        let first = store.workspace?.repos.first(where: { $0.storyID == (info.localIDs?[id] ?? id) }) {
        store.select(first.id)
        store.page = .board
      }
      store.panel = nil
    }
  }

  func run(loading: Bool = false, _ work: @escaping @MainActor () async throws -> Void) {
    guard !store.busy else { return }
    notice = ""
    checkingCatalog = loading
    store.busy = true
    Task { @MainActor in
      defer { checkingCatalog = false; store.busy = false }
      do { try await work() } catch is SyncService.NeedsPassword {
        submission = nil
        catalogState = .locked
        storyChoice = nil
        choiceError = nil
        password = ""
        repeatPass = ""
        notice = L("请重新输入工作区加密口令。")
      } catch {
        submission = nil
        if loading || error is GitFailure || error is MemberService.InvalidCredential { store.showSyncFailure(error) }
        else { store.error = error.localizedDescription }
      }
    }
  }

  private func readBackup(_ file: URL) {
    run(loading: true) {
      let typed = password, old = try store.query("repos")
      let data = try await Task.detached {
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        return (try Vault.open(bytes, password: typed), try Vault.seal(old, password: typed))
      }.value
      let value = try store.query("preview", ["content": data.0])
      let spaces = try JSONDecoder().decode([Space].self, from: Data(value.utf8))
      let summary = L("备份中有 ") + L("%1$@ 个故事、%2$@ 条主线、%3$@ 项任务。", Set(spaces.map(\.storyID)).count,
        spaces.count, spaces.flatMap(\.branches).flatMap(\.tasks).count)
      preview = BackupPreview(content: value, summary: summary, backup: data.1)
    }
  }

  private func restore(_ next: BackupPreview) {
    run {
      let folder = store.root.appendingPathComponent("Backups")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try next.backup.write(to: folder.appendingPathComponent("Daypick-" + UUID().uuidString + ".enc"), options: .atomic)
      guard await store.restoreBackup(next.content) else { return }
      store.page = .board
      done(L("已载入并备份原工作区。"))
    }
  }

  private func done(_ message: String) {
    password = ""
    repeatPass = ""
    preview = nil
    notice = message
  }

  private var gitSetup: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(L("同步需要系统 Git"), systemImage: "arrow.down.circle").font(DaypickStyle.heading)
      Text(L("macOS 会提示安装 Apple 命令行工具。安装需要联网，离线使用和本地备份不受影响。"))
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Link(L("Apple 下载页"), destination: URL(string: "https://developer.apple.com/download/all/?q=Command%20Line%20Tools")!)
        Spacer()
        Button { checkID += 1 } label: {
          RefreshLabel(title: L("重新检测"), active: activeGitCheck != nil)
        }.disabled(activeGitCheck != nil)
        Button(L("安装命令行工具…")) {
          requestingInstall = true
          Task {
            defer { requestingInstall = false }
            do {
              try await Task.detached { try GitTools.requestInstallation() }.value
              notice = L("请在系统窗口中确认安装。完成后回到这里，或点「重新检测」。")
            } catch { notice = error.localizedDescription }
          }
        }.buttonStyle(.borderedProminent)
      }.disabled(requestingInstall)
    }
  }

  private func repositoryDetails(_ repo: GitHubRepository) -> some View {
    HStack(spacing: 12) {
      GitHubAvatar(repository: repo, directory: store.profile.members(for: connection), size: 36).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Link(destination: repo.webURL) {
          Text(verbatim: repo.path).font(DaypickStyle.heading).lineLimit(1).truncationMode(.middle)
        }.help(repo.path)
        if let time = connection.time {
          Text(
            L("上次同步 ")
              + Date(timeIntervalSince1970: time / 1000).formatted(.dateTime.locale(Localization.shared.locale).year().month().day().hour().minute())
          )
          .font(DaypickStyle.detail).foregroundStyle(.secondary)
        } else if case .locked = catalogState {
          Text(connection.needsPull == true || connection.head != nil
            ? (association == nil ? L("请输入原口令以选择故事。") : L("请输入仓库的工作区加密口令。"))
            : L("首次连接，请设置工作区加密口令。"))
            .font(DaypickStyle.detail).foregroundStyle(.secondary)
        }
      }
    }
  }

  private var passwordFields: some View {
    VStack(alignment: .leading, spacing: 10) {
      if local, let w = store.workspace {
        let count = w.repos.reduce(0) { total, line in
          total + line.branches.reduce(0) { $0 + $1.tasks.count }
        }
        Text(L("全部 %1$@ 个故事 · %2$@ 条主线 · %3$@ 项任务及历史", w.stories.count, w.repos.count, count))
          .font(DaypickStyle.detail).foregroundStyle(.secondary)
      }
      SecureField(L("工作区加密口令，至少 12 个字符"), text: $password)
      if local || creating {
        SecureField(local ? L("导出时确认口令") : L("再次输入加密口令"), text: $repeatPass)
      }
      Text(local ? L("请单独保管备份口令，遗失后无法恢复数据。") : L("同步口令将保存在本机钥匙串。换设备时还需输入，请另行妥善保管。"))
        .font(DaypickStyle.detail).foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
    }.textFieldStyle(.roundedBorder).controlSize(.regular)
  }

  func exportBackup() {
    guard password == repeatPass else {
      store.error = L("两次口令不一致")
      return
    }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "Daypick.enc"
    guard panel.runModal() == .OK, let file = panel.url else { return }
    run {
      let content = try store.query("repos")
      let pass = password
      let data = try await Task.detached { try Vault.seal(content, password: pass) }.value
      try data.write(to: file, options: .atomic)
      done(L("已导出加密备份。"))
    }
  }
  func importBackup() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "enc") ?? .data]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    readBackup(url)
  }
}

struct RepositoryConnectionForm: View {
  @EnvironmentObject private var store: Store
  let existing: [SyncInfo]
  @Binding var input: String
  let association: RepositoryAssociation?
  let choose: (SyncInfo) -> Void
  let connect: (String) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if !existing.isEmpty {
        Text(L("已连接的仓库")).font(DaypickStyle.heading)
        if existing.count > 4 {
          FadingScrollView { repositoryRows }.frame(maxHeight: 144)
        } else {
          repositoryRows
        }
        Divider()
        Text(L("连接其他仓库")).font(DaypickStyle.heading)
      }
      TextField(L("所有者/仓库名，或粘贴 GitHub 仓库地址"), text: $input)
        .accessibilityLabel(L("GitHub 仓库地址")).textFieldStyle(.roundedBorder).controlSize(.regular)
      Text(repositoryHint)
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Link(L("新建仓库"), destination: URL(string: "https://github.com/new")!)
        Spacer()
        Button(store.profile.browserAccount == nil ? L("登录 GitHub") : L("使用 GitHub 登录连接")) { connect(input) }
          .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
          .disabled(store.profile.browserAccount != nil && input.clean.isEmpty)
      }
    }
  }

  private var repositoryHint: String {
    switch association {
    case .connections: return L("连接后，可从个人菜单的「选择故事」加入仓库故事。")
    case .currentStory: return L("选择仓库后，可以关联其中的故事，或发布这个故事。")
    case nil: return L("选择要加入的仓库故事。")
    }
  }

  private var repositoryRows: some View {
    VStack(spacing: 4) {
      ForEach(existing, id: \.address) { info in
        if let repo = info.repository {
          Group {
            if association?.canSelectConnected == true {
              Button { choose(info) } label: { repositoryRow(repo, selectable: true) }.buttonStyle(MenuRow())
            } else {
              repositoryRow(repo, selectable: false)
            }
          }
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 8))
        }
      }
    }
  }

  private func repositoryRow(_ repo: GitHubRepository, selectable: Bool) -> some View {
    HStack(spacing: 8) {
      Label(repo.path, systemImage: "book.closed").lineLimit(1).truncationMode(.middle)
      Spacer()
      if selectable {
        Text(L("使用此仓库")).foregroundStyle(.secondary).fixedSize()
        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
      }
    }
    .padding(.horizontal, 8).frame(minHeight: 32)
  }
}
