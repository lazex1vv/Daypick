import SwiftUI

extension TaskScope {
  func inspectorItem(
    _ id: String?, page: Page, filter: Int, day: Date = Date(), period: Int = 1,
    undated: Bool = false, heatmap: HeatmapTasks? = nil
  ) -> Item? {
    let days: ClosedRange<String>
    switch page {
    case .board: return boardItem(id, filter: filter)
    case .graph: return boardItem(id, filter: -1)
    case .calendar:
      days = ScheduleRange(day, period: period).days
    case .heat:
      let list = heatmap ?? HeatmapTasks(tasks, yearOf: day, filter: filter,
        selectedDay: undated ? "" : Clock.key(day))
      return list.items.first { $0.id == id } ?? list.items.first
    }
    // Keep the inspector on a visible task when navigating dates or changing filters.
    var first: Item?
    for task in tasks where days.contains(task.day) {
      if task.id == id { return task }
      if let current = first, (current.day, current.due) <= (task.day, task.due) { continue }
      first = task
    }
    return first
  }
}

enum Page: String, CaseIterable, Identifiable {
  case board = "看板"
  case graph = "主支线图"
  case heat = "热力图"
  case calendar = "日历"
  var id: Self { self }
  var supportsInspector: Bool {
    switch self {
    case .board, .graph, .heat, .calendar: true
    }
  }
  var symbol: String {
    switch self {
    case .board: "rectangle.split.3x1"
    case .graph: "point.3.connected.trianglepath.dotted"
    case .heat: "square.grid.3x3.fill"
    case .calendar: "calendar"
    }
  }
}
enum Naming {
  case story
  case editStory(Story)
  case line(String)
  case editLine(Space)
  case branch(Space)
  case editBranch(String, Branch)
}
struct StoryTarget: Hashable {
  let address, id: String
}
struct AppToast: Identifiable {
  enum Kind { case progress, success, warning, undo }
  let id = UUID()
  let text: String
  let kind: Kind
  var renewalAccountID: Int64?
  var interactive: Bool { kind == .undo || renewalAccountID != nil }
}
enum RepositoryAssociation: Equatable {
  case connections, currentStory(String)

  var canSelectConnected: Bool { self != .connections }

  var panel: Panel { .sync(.association(self)) }
}
struct PreparedSync {
  var gitAvailable: Bool
  var connection: SyncInfo?
  var catalog: RepositoryCatalog?
}

enum SyncAction {
  case retry(StoryTarget, conversion: Bool), join(String), association(RepositoryAssociation), manage(String)
}
enum Panel: Identifiable {
  case create(Naming)
  case column(BoardColumn?)
  case deleteStory(Story)
  case leaveStory(Story)
  case archive(Archive)
  case lineArchive(Space)
  case close(repo: String, branch: Branch, deleting: Bool)
  case repositoryAccess(String)
  case merge, backup, receivedInvitations, githubLogin, renewGitHubLogin, appUpdate(GitHubUpdate.Check)
  case sync(SyncAction? = nil)
  var id: String {
    switch self {
    case .create: "create"
    case .column: "column"
    case .deleteStory: "deleteStory"
    case .leaveStory: "leaveStory"
    case .archive: "archive"
    case .lineArchive: "lineArchive"
    case .close: "close"
    case .appUpdate: "appUpdate"
    case .merge: "merge"
    case .sync: "sync"
    case .backup: "backup"
    case .repositoryAccess(let address): "repositoryAccess-\(address)"
    case .receivedInvitations: "receivedInvitations"
    case .githubLogin: "githubLogin"
    case .renewGitHubLogin: "renewGitHubLogin"
    }
  }
}
let priorityTints: [Color] = [.red, .yellow, .green]

func statusTint(_ id: Int) -> Color {
  switch id {
  case 0: return .orange
  case 1: return .blue
  case 2: return .green
  default: return [.purple, .teal, .pink, .indigo, .cyan][(id - 3) % 5]
  }
}
struct AccountSignOut: Equatable {
  let account: GitHubMember
  let generation: UUID
  let addresses: Set<String>
  let storyIDs: Set<String>
  let storyNames: [String]
}

@MainActor final class Store: ObservableObject {
  @Published var workspace: Workspace?
  @Published var page: Page = .board {
    didSet { if page != oldValue { flushInspector() } }
  }
  @Published var panel: Panel? {
    didSet {
      openingTask?.cancel()
      switch panel {
      case .repositoryAccess: preparedSync = nil
      case .sync: preparedAccess = nil
      default: preparedAccess = nil; preparedSync = nil
      }
      if panel != nil { flushInspector() }
    }
  }
  private var openingTask: Task<Void, Never>?
  @Published private(set) var preparingPanel = false
  var preparedAccess: RepositoryAccessSnapshot?
  var rejectedCredentials = Set<String>()
  private(set) var preparedSync: PreparedSync?
  @Published var error: String?
  @Published var focusID = UUID()
  @Published var filter = -1
  @Published var day = Date()
  @Published var period = 1
  @Published var draft = "" {
    didSet {
      hint = draft.contains(where: \.isWhitespace) ? EntryHint.parse(draft, today: Clock.today) : nil
    }
  }
  private var hint: EntryHint?
  var entryError: String? { hint?.error }
  @Published var taskTarget: Selection?
  @Published var draftAssignees = [GitHubMember]()
  var draftAssignee: GitHubMember? {
    get { draftAssignees.first }
    set { draftAssignees = newValue.map { [$0] } ?? [] }
  }
  let inbox: InvitationInbox
  var hasAvatarNotification: Bool { !inbox.items.isEmpty }
  @Published var profile = CollaborationProfile() {
    didSet {
      if oldValue.browserAccount?.id != profile.browserAccount?.id { rejectedCredentials.removeAll() }
      inbox.configure(profile)
    }
  }
  @Published var loadingMembersAddress: String?
  var loadingMembers: Bool { loadingMembersAddress != nil }
  @Published var confirmedRepositoryManagers: [String: RepositoryManagementCheck] = [:]
  let memberService: MemberService
  @Published var tags = [TaskTag]()
  @Published var deadline: Date?
  var hasTaskDraft: Bool {
    !draft.isEmpty || !tags.isEmpty || deadline != nil || draftPriority != nil || !draftAssignees.isEmpty
  }
  @Published private var clearedDeadline = false
  var composerDeadline: Date? {
    get {
      let fallback =
        deadline ?? (page == .calendar && !clearedDeadline ? Clock.date(Clock.key(day), 1439) : nil)
      guard let hint, hint.day != nil || hint.due != nil else { return fallback }
      return Clock.date(
        hint.day ?? fallback.map(Clock.key) ?? Clock.today,
        hint.due ?? fallback.map(Clock.minutes) ?? 1439)
    }
    set {
      if hint?.day != nil || hint?.due != nil { extractShortcuts() }
      clearedDeadline = newValue == nil
      deadline = newValue
    }
  }
  @Published private var chosenPriority: Int?
  // A partially typed personal task must not follow the user into a team story.
  private struct StoryDraft {
    let title: String
    let priority: Int?
    let deadline: Date?
    let cleared: Bool
    let tags: [TaskTag]
    let assignees: [GitHubMember]
  }
  private var storyDrafts = [String: StoryDraft]()
  var hasAnyTaskDraft: Bool { hasTaskDraft || !storyDrafts.isEmpty }
  private func switchDraft(from old: String, to id: String) {
    if hasTaskDraft {
      storyDrafts[old] = StoryDraft(title: draft, priority: chosenPriority, deadline: deadline,
        cleared: clearedDeadline, tags: tags, assignees: draftAssignees)
    }
    let saved = storyDrafts.removeValue(forKey: id)
    draft = saved?.title ?? ""
    chosenPriority = saved?.priority
    deadline = saved?.deadline
    clearedDeadline = saved?.cleared ?? false
    tags = saved?.tags ?? []
    draftAssignees = saved?.assignees ?? []
  }
  var draftPriority: Int? {
    get { hint?.priority ?? chosenPriority }
    set {
      if hint?.priority != nil { extractShortcuts() }
      chosenPriority = newValue
    }
  }
  // Once the user edits a parsed value, its old token must no longer override the picker.
  private func extractShortcuts() {
    guard let hint, let title = hint.title, let notes = hint.notes else { return }
    if hint.day != nil || hint.due != nil { deadline = composerDeadline }
    if let priority = hint.priority { chosenPriority = priority }
    draft = title + (notes.isEmpty ? "" : " // " + notes)
  }
  var priority: Int {
    get { draftPriority ?? 1 }
    set { draftPriority = newValue }
  }
  @Published var availableAppTag: String?
  var appUpdateTitle: String { availableAppTag.map { L("更新 Daypick 至 %1$@…", $0) } ?? L("检查应用更新…") }
  @Published var busy = false
  @Published private(set) var updatingStory: StoryTarget?
  @Published private var operationToast: AppToast?
  @Published private(set) var notice: AppToast?
  var toast: AppToast? { operationToast ?? (panel == nil ? notice : nil) }
  private var toastTimer: Task<Void, Never>?
  private let syncDelay: Duration
  private var idleTimer: Task<Void, Never>?
  private var queuedStories = [StoryTarget]()
  private var undoStories = Set<String>()
  @Published var checkError: String?
  private let baseSyncService: SyncService
  var syncService: SyncService { syncService(allowingKeychainInteraction: true) }
  private func syncService(allowingKeychainInteraction: Bool) -> SyncService {
    var service = baseSyncService
    service.allowsKeychainInteraction = allowingKeychainInteraction
    if profile.pendingLoginUpgrade == true {
      service.open = { _, _ in throw Issue(L("请重新登录 GitHub 后继续。")) }
      return service
    }
    let account = profile.browserAccount, paths = profile.browserRepositories ?? []
    let blocked = Set(connections.filter { needsLoginConsent($0) }.compactMap(\.address))
    let open = baseSyncService.open, member = memberService
    service.open = { root, address in
      if blocked.contains(address) { throw Issue(L("请在「选择故事」中授权此仓库。")) }
      var git = try open(root, address)
      if let account, let repo = try? GitHubRepository(address), address == repo.https,
        paths.contains(repo.path.lowercased()), git.remote == address {
        do {
          let login = try member.credential(for: account.id, interactive: allowingKeychainInteraction)
          member.authorize(&git, with: login)
        } catch is MemberService.InvalidCredential { throw GitFailure.authorization }
      }
      return git
    }
    return service
  }
  private let poll: Duration
  private var monitor: Task<Void, Never>?
  private var pendingAddresses = Set<String>()
  var hasLocalChanges: Bool { !pendingAddresses.isEmpty }
  func hasChanges(in info: SyncInfo) -> Bool {
    info.address.map { pendingAddresses.contains($0) } ?? false
  }
  #if DAYPICK_TEST
  private(set) var mergeReview: MergeReview?
  func cancelReview() { mergeReview = nil }
  #endif
  var hasSyncUpdate: Bool { connections.contains { $0.hasUpdate } }
  var connections: [SyncInfo] { workspace?.connections ?? [] }
  func connection(_ address: String) -> SyncInfo? {
    connections.first { $0.address == address }
  }
  func scope(of story: String) -> SyncInfo { workspace?.connection(for: story) ?? SyncInfo() }
  func viewer(for info: SyncInfo) -> GitHubMember? {
    guard let viewer = profile.members(for: info)?.viewer, viewer.valid else { return nil }
    return viewer
  }
  var syncTitle: String {
    if sync.paused { return L("已退出全部共享故事") }
    if sync.needsScope { return L("待确认共享范围") }
    if hasLocalChanges { return L("本机有待更新的修改") }
    if checkError != nil { return L("暂时无法检查仓库") }
    return L("已同步")
  }
  private var undoJSON: String?
  private var timer: Task<Void, Never>?
  @Published private var inspectorEdit: (owner: Selection, draft: TaskDraft)?
  private var inspectorTimer: Task<Void, Never>?
  private let storage = WorkspaceStorage()
  private var json = ""
  let root: URL
  var file: URL { root.appendingPathComponent("workspace.json") }
  var sync: SyncInfo { workspace?.currentConnection ?? SyncInfo() }
  // A local display name, a task's author and a collaborator role are not proof of ownership.
  var verifiedViewer: GitHubMember? {
    guard let repo = sync.repository, let directory = profile.directory,
      directory.path.caseInsensitiveCompare(repo.path) == .orderedSame,
      directory.viewer.valid else { return nil }
    return directory.viewer
  }
  var theme: String { workspace?.theme ?? "system" }
  var editable: Bool { panel == nil && workspace != nil }
  init(
    root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Daypick"),
    syncService: SyncService = SyncService(), poll: Duration = .seconds(60),
    memberService: MemberService = MemberService(), syncDelay: Duration = .seconds(30)
  ) {
    self.syncDelay = syncDelay
    self.memberService = memberService
    self.inbox = InvitationInbox(service: memberService, poll: poll)
    self.baseSyncService = syncService
    self.poll = poll
    self.root = root
    do {
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let exists = FileManager.default.fileExists(atPath: file.path)
      let raw = exists ? try String(contentsOf: file, encoding: .utf8) : ""
      if exists && raw.clean.isEmpty { throw Issue(L("文件内容为空，原文件已保留")) }
      try apply(storage.run(raw, "load"), save: !exists)
      profile = CollaborationProfile.load(from: root, workspace: workspace)
      inbox.configure(profile)
    } catch { self.error = error.localizedDescription }
  }
  private func apply(_ value: String, save: Bool = true, snapshot: Workspace? = nil,
    draftCopies: [String: String] = [:], preparedProfile: CollaborationProfile? = nil) throws {
    let data = Data(value.utf8)
    let next = try snapshot ?? JSONDecoder().decode(Workspace.self, from: data)
    guard !next.repos.isEmpty, next.repos.allSatisfy({ !$0.branches.isEmpty }) else {
      throw Issue(L("故事数据无效"))
    }
    var changed = Set<String>(), owned = Set<String>(), paths = Set<String>()
    for info in next.connections {
      guard let address = info.address, let path = info.repository?.path.lowercased(),
        paths.insert(path).inserted else { throw Issue(L("仓库连接重复或无效。")) }
      guard let ids = info.storyIDs else { continue }
      guard owned.isDisjoint(with: ids) else { throw Issue(L("同一故事不能同步到多个仓库。")) }
      owned.formUnion(ids)
      if try info.hasEdits(storage.run(value, "shared", ["target": address])) {
        changed.insert(address)
      }
    }
    if save { try data.write(to: file, options: .atomic) }
    pendingAddresses = changed
    json = value
    for (id, copy) in draftCopies where next.repos.contains(where: { $0.storyID == copy }) {
      storyDrafts[copy] = storyDrafts.removeValue(forKey: id)
    }
    if workspace?.selection != next.selection || workspace?.activeSelection != next.activeSelection {
      let newStory = workspace?.space.storyID != next.space.storyID
      if newStory, let previous = workspace?.space.storyID {
        if draftCopies[previous] != next.space.storyID {
          switchDraft(from: previous, to: next.space.storyID)
        }
      }
      taskTarget =
        newStory && next.lines.count > 1 && next.branch.id == "main"
        ? nil : next.activeSelection
    } else if let target = taskTarget, next.archivedLines.contains(where: { $0.id == target.repoId }) {
      taskTarget = nil
    }
    if let preparedProfile {
      profile = preparedProfile
    } else if sync.repository != next.currentConnection?.repository ||
      connections.map(\.address) != next.connections.map(\.address) {
      rejectedCredentials.formIntersection(next.connections.compactMap(\.address))
      let previousInvitations = profile.invitationConnections
      let previousPauses = profile.pausedCollaboration
      let oldPending = profile.pendingSignatures, oldNames = profile.sharedSignatures
      var updated = profile
      updated.align(with: next)
      let removed = profile.directories.filter { !paths.contains($0.path.lowercased()) }
      if workspace?.space.storyID == next.space.storyID, sync.repository != next.currentConnection?.repository {
        draftAssignee = nil
      }
      profile = updated
      if !removed.isEmpty || updated.invitationConnections != previousInvitations ||
        updated.pausedCollaboration != previousPauses || updated.pendingSignatures != oldPending ||
        updated.sharedSignatures != oldNames {
        do {
          try updated.save(to: root)
          for old in removed where old.usesBrowserAuthorization != true {
            try memberService.secrets.remove(old.path)
          }
        } catch {
          self.error = L("无法完整移除旧仓库的协作信息，请检查本机钥匙串和数据文件夹。")
        }
      }
    }
    workspace = next
    queuedStories.removeAll { !isLinked($0) }
  }

  @Published var pendingSignOut: AccountSignOut?
  var canSignOut: Bool { !busy && !loadingMembers && inbox.responding == nil && panel == nil }

  func requestSignOut() {
    guard canSignOut, flushInspector() else { return }
    pendingSignOut = accountSignOut
  }

  var accountSignOut: AccountSignOut? {
    guard let account = inbox.viewer, let workspace else { return nil }
    let linked = connections.filter { profile.accountID(for: $0) == account.id }
    let ids = Set(linked.flatMap { $0.storyIDs ?? [] })
    let stories = workspace.stories.filter { ids.contains($0.id) }
    return AccountSignOut(account: account, generation: inbox.generation,
      addresses: Set(linked.compactMap(\.address)), storyIDs: ids, storyNames: stories.map(\.name))
  }

  // Confirmation covers a specific identity and local scope. No leave, Git or
  // invitation request is sent, even for unpublished edits or the last story.
  func signOutAccount(_ target: AccountSignOut) throws {
    guard canSignOut, flushInspector(), accountSignOut == target, let workspace else {
      throw Issue(L("账号或共享范围已变更，请重新确认。"))
    }
    let value = target.addresses.isEmpty ? json : try query("signOutAccount", ["addresses": target.addresses])
    let next = try JSONDecoder().decode(Workspace.self, from: Data(value.utf8))
    let key = String(target.account.id)
    var updated = profile
    var credentials = [(any SyncSecrets, String)]()
    if updated.browserAccount?.id == target.account.id {
      updated.browserAccount = nil
      updated.browserRepositories = nil
      updated.browserRepositoryAccess = nil
      updated.browserCollaborationAccess = nil
      credentials.append((memberService.browserSecrets, key))
    }
    if updated.invitationAccount?.id == target.account.id {
      updated.invitationAccount = nil
      credentials.append((memberService.invitationSecrets, key))
    }
    updated.joinedRepositories?[key] = nil
    updated.invitationConnections = updated.invitationConnections?.filter { $0.value != target.account.id }
    updated.align(with: next)
    for address in target.addresses.sorted() {
      credentials.append((baseSyncService.secrets, address))
      if let info = connection(address), let directory = profile.members(for: info),
        directory.usesBrowserAuthorization != true {
        credentials.append((memberService.secrets, directory.path))
      }
    }
    // Keep rollback material in memory only. apply validates before its atomic
    // workspace write. It must not repeat the regular detach credential cleanup.
    var removed = [(any SyncSecrets, String, String)]()
    try updated.save(to: root)
    do {
      for (secrets, name) in credentials {
        guard let previous = try secrets.read(name) else { continue }
        try secrets.remove(name)
        removed.append((secrets, name, previous))
      }
      if target.addresses.isEmpty {
        profile = updated
        return
      }
      try apply(value, snapshot: next, preparedProfile: updated)
    } catch {
      var restored = true
      for (secrets, name, previous) in removed.reversed() {
        do { try secrets.write(previous, for: name) } catch { restored = false }
      }
      try profile.save(to: root)
      if !restored { throw Issue(L("退出失败，故事已保留。部分凭据需重新验证。")) }
      throw error
    }
    for id in target.storyIDs { storyDrafts[id] = nil }
    if target.storyIDs.contains(workspace.space.storyID) { filter = -1 }
    // Undo snapshots contain all stories and could resurrect a signed-out account.
    timer?.cancel()
    undoJSON = nil
    undoStories.removeAll()
    notice = nil
  #if DAYPICK_TEST
    if let review = mergeReview, target.addresses.contains(review.address) { cancelReview() }
  #endif
    checkError = nil
    if connections.isEmpty { monitor?.cancel() }
  }

  func showToast(_ text: String, kind: AppToast.Kind, renewalAccountID: Int64? = nil) {
    toastTimer?.cancel()
    operationToast = AppToast(text: text, kind: kind, renewalAccountID: renewalAccountID)
    guard kind != .progress else { return }
    toastTimer = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(kind == .warning ? 6 : 2)) } catch { return }
      self?.operationToast = nil
    }
  }

  func showSyncFailure(_ error: Error, prefix: String = "") {
    let renew = error as? GitFailure == .authorization || error is MemberService.InvalidCredential
    showToast(prefix + error.localizedDescription, kind: .warning,
      renewalAccountID: renew ? profile.browserAccount?.id : nil)
  }

  func beginToastRenewal(_ id: UUID) -> Bool {
    guard !busy, let message = operationToast, message.id == id,
      let account = message.renewalAccountID, account == profile.browserAccount?.id else { return false }
    toastTimer?.cancel()
    operationToast = nil
    return true
  }

  // The source stays visible until the requested data is ready. A dismissed or
  // superseded source must never present a delayed result over a different task.
  @discardableResult
  func loadBeforeOpening<Value>(_ message: String,
    load: @escaping @MainActor () async throws -> Value,
    present: @escaping @MainActor (Value) -> Void) -> Task<Void, Never>? {
    guard !busy, !preparingPanel, pendingSignOut == nil else { return nil }
    let source = panel?.id, story = workspace?.space.storyID, originPage = page
    let account = profile.browserAccount?.id
    busy = true
    preparingPanel = true
    showToast(message, kind: .progress)
    let progress = toast?.id
    let task = Task { @MainActor in
      @MainActor func current() -> Bool {
        !Task.isCancelled && panel?.id == source && story == workspace?.space.storyID
          && page == originPage && profile.browserAccount?.id == account
      }
      @MainActor func finish() {
        if operationToast?.id == progress { operationToast = nil }
        openingTask = nil
        preparingPanel = false
        busy = false
      }
      do {
        try Task.checkCancellation()
        let result = try await load()
        finish()
        if current() { present(result) }
      } catch {
        finish()
        if current(), !(error is CancellationError) {
          showSyncFailure(error)
        }
      }
    }
    openingTask = task
    return task
  }

  @discardableResult
  func openRepositoryAssociation() -> Task<Void, Never>? {
    guard panel == nil, workspace != nil else { return nil }
    return openSync(.association(.connections))
  }

  @discardableResult
  func openRepositoryStoryPicker(for target: String? = nil) -> Task<Void, Never>? {
    guard panel == nil, !connections.isEmpty else { return nil }
    if let address = target ?? (connections.count == 1 ? connections.first?.address : nil) {
      guard connection(address) != nil else { return nil }
      return openSync(.manage(address))
    }
    return openSync()
  }

  func needsLoginConsent(_ info: SyncInfo) -> Bool {
    guard profile.oauthOnly == true, let address = info.address, address == info.repository?.https else { return false }
    return !profile.usesBrowser(for: address)
  }

  @discardableResult
  func openSync(_ action: SyncAction? = nil) -> Task<Void, Never>? {
    if profile.pendingLoginUpgrade == true {
      panel = .githubLogin
      return nil
    }
    let address: String? = if case .manage(let address) = action { address } else { nil }
    return loadBeforeOpening(address == nil ? L("正在检查系统 Git…") : L("正在读取仓库故事…")) { [self] in
      let available = await Task.detached(priority: .userInitiated) { GitTools.available() }.value
      try Task.checkCancellation()
      var result = PreparedSync(gitAvailable: available)
      if available, let address {
        guard let info = connection(address) else { throw Issue(L("仓库状态已变更。")) }
        if needsLoginConsent(info) { return result }
        do { result.catalog = try await storyCatalog(for: info, password: "", restore: true) }
        catch is SyncService.NeedsPassword { /* The next step is the passphrase form. */ }
        guard let current = connection(address), current.head == info.head else {
          throw Issue(L("仓库状态已变更。"))
        }
        result.connection = current
      }
      return result
    } present: { [self] result in
      preparedSync = result
      panel = .sync(action)
    }
  }

  func storyCatalog(for info: SyncInfo, password: String, restore: Bool) async throws -> RepositoryCatalog {
    guard let address = info.address else { throw Issue(L("仓库状态已变更。")) }
    if restore && info.needsScope && info.head != nil {
      try await restoreScope(password: password, for: info)
    }
    try Task.checkCancellation()
    let root = root, service = syncService
    let catalog = try await gitWork {
      try service.catalog(root: root, address: address, password: password)
    }
    try Task.checkCancellation()
    guard !catalog.head.isEmpty || (info.head == nil && info.needsPull != true) else {
      throw Issue(L("仓库中的同步分支已移除，请检查仓库。"))
    }
    return catalog
  }

  var assigneeDirectory: MemberDirectory? {
    guard let target = currentStoryTarget, let info = connection(target.address) else { return nil }
    return profile.members(for: info)
  }

  var assigneeSetupPanel: Panel? {
    guard let workspace else { return nil }
    if workspace.sharingCurrentStory {
      if assigneeDirectory == nil, let address = currentStoryTarget?.address { return .repositoryAccess(address) }
      return nil
    }
    return repositoryAssociationPanel(for: workspace.space.storyID)
  }

  func repositoryAssociationPanel(for id: String) -> Panel? {
    guard let workspace, workspace.stories.contains(where: { $0.id == id }),
      workspace.connection(for: id) == nil else { return nil }
    return RepositoryAssociation.currentStory(id).panel
  }

  var currentStoryTarget: StoryTarget? {
    guard let id = workspace?.space.storyID, let info = workspace?.connection(for: id),
      let address = info.address, info.shares(id), !info.paused else { return nil }
    return StoryTarget(address: address, id: id)
  }

  var currentStoryHasUpdate: Bool {
    guard let target = currentStoryTarget, let info = connection(target.address), info.hasUpdate else {
      return false
    }
    // Legacy snapshots can report an incoming repository revision without story IDs.
    return info.incomingStoryIDs?.contains(info.remoteID(target.id)) ?? !info.checksStories
  }

  private func isLinked(_ target: StoryTarget) -> Bool {
    guard let info = connection(target.address) else { return false }
    return info.shares(target.id) && !info.paused && info.needsPull != true
  }

  // Only successful local writes enter the queue. Navigation, polling and applying
  // incoming data must never start another upload or retarget an existing one.
  private func scheduleSync(_ ids: Set<String>) {
    guard !ids.isEmpty else { return }
    for id in ids.sorted() {
      guard let info = workspace?.connection(for: id), let address = info.address,
        info.shares(id), info.head != nil, info.needsPull != true else { continue }
      let target = StoryTarget(address: address, id: id)
      if !hasChanges(in: info) { queuedStories.removeAll { $0 == target } }
      else if !queuedStories.contains(target) { queuedStories.append(target) }
    }
    guard !queuedStories.isEmpty else { return }
    idleTimer?.cancel()
    let delay = syncDelay
    idleTimer = Task { [weak self] in
      do {
        try await Task.sleep(for: delay)
        while let store = self, !store.queuedStories.isEmpty {
          try Task.checkCancellation()
          if store.busy || store.panel != nil || store.pendingSignOut != nil || store.inspectorEdit != nil {
            try await Task.sleep(for: .milliseconds(250))
            continue
          }
          // An edit while the network is active gets a fresh timer, never a
          // cancellation of the in-flight lease or its local acknowledgement.
          store.idleTimer = nil
          let next = store.queuedStories.removeFirst()
          if store.isLinked(next), store.hasPendingEdits(next) {
            await store.updateStory(next, automatic: true)
          }
          if store.idleTimer != nil { return }
        }
      } catch { return }
    }
  }

  private func hasPendingEdits(_ target: StoryTarget) -> Bool {
    guard let info = connection(target.address), hasChanges(in: info) else { return false }
    let id = info.remoteID(target.id)
    guard let base = info.storyBases?[id] else { return true }
    guard let rows = try? OrderedJSON(query("shared", ["target": target.address])).rows else { return false }
    return base.hash != Vault.hash(OrderedJSON.array(rows.filter { $0.storyID == id }).json)
  }

  func updateStory(_ target: StoryTarget, automatic: Bool = false, password: String = "",
    allowConversion: Bool = false) async {
    guard !busy, flushInspector(), isLinked(target), let info = connection(target.address) else { return }
    if profile.pendingLoginUpgrade == true || needsLoginConsent(info) {
      if !automatic { openSync(.manage(target.address)) }
      return
    }
    queuedStories.removeAll { $0 == target }
    let name = workspace?.stories.first { $0.id == target.id }?.name ?? L("共享故事")
    busy = true
    updatingStory = target
    showToast(L("更新中 · %1$@", name), kind: .progress)
    defer { updatingStory = nil; busy = false }
    do {
      let changed = try await updateStories(info, password: password, allowConversion: allowConversion,
        only: target.id, allowingKeychainInteraction: !automatic)
      showToast((changed ? L("已更新") : L("已是最新")) + " · " + name, kind: .success)
    } catch {
      showSyncFailure(error, prefix: L("更新失败 · %1$@", name) + "\n")
      guard !automatic, !(error is GitFailure), !(error is MemberService.InvalidCredential) else { return }
      if error is SyncService.NeedsPassword || error is LegacyConversion {
        panel = .sync(.retry(target, conversion: error is LegacyConversion))
      } else { self.error = error.localizedDescription }
    }
  }
  func query(_ action: String, _ fields: [String: Any] = [:]) throws -> String {
    func encode<T: Encodable>(_ value: T) throws -> String {
      String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
    if let workspace {
      let line = workspace.space
      switch action {
      case "lineDetail", "branchDetail": return try encode(workspace.detail(overview: action == "lineDetail"))
      case "timeline": return try encode(line.timeline(active: line.branches, archived: line.history, events: line.events))
      case "history": return try encode(line.events.reversed().map(\.displayed))
      case "changes": return try encode(line.changes(workspace.branch))
      default: break
      }
    }
    var request = fields
    #if DAYPICK_TEST
    let scoped = ["shared", "withParent", "reconcile"].contains(action)
    #else
    let scoped = action == "shared"
    #endif
    if scoped, request["target"] == nil {
      request["target"] = sync.address
    }
    return try storage.run(json, action, request)
  }
  func read<T: Decodable>(_ action: String, as type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: Data(query(action).utf8))
  }
  func manageTag(_ change: TagChange) -> Bool {
    if let tag = change.replacement, tag.id != change.target.tag.id, tags.contains(where: { $0.id == tag.id }) {
      error = L("标签名称已存在")
      return false
    }
    if change.target.uses.isEmpty && change.target.presets.isEmpty {
      // A draft-only tag should not write the workspace or clear a pending undo.
      guard let workspace else { return false }
      do { try workspace.validateTagChange(change) }
      catch { self.error = error.localizedDescription; return false }
    } else if !self.change("manageTag", ["change": change]) {
      return false
    }
    tags = change.applying(to: tags)
    return true
  }

  @discardableResult func change(
    _ action: String, _ fields: [String: Any] = [:], undo: String? = nil
  ) -> Bool {
    // Commit text against its original scope before a move, deletion or selection change.
    guard flushInspector() else { return false }
    do {
      let previous = json
      let selection = workspace?.selection
      var edited = Set<String>()
      var request = fields
      if (action == "new" || action == "edit"),
        fields["assignees"] != nil || fields["assignee"] != nil
      {
        // Pass only the requested accounts found in this repository's local directory.
        let selected = fields["assignees"] as? [[String: Any]]
          ?? (fields["assignee"] as? [String: Any]).map { [$0] } ?? []
        let ids = Set(selected.compactMap { $0["id"] as? Int64 })
        var allowed = [[String: Any]]()
        if !ids.isEmpty, workspace?.sharingCurrentStory == true, let directory = profile.directory,
          directory.path.lowercased() == sync.repository?.path.lowercased()
        {
          allowed = directory.members.filter { ids.contains($0.id) }.map(\.fields)
        }
        request["collaborators"] = allowed
      }
      if let command = LocalAction(rawValue: action) {
        guard let workspace else { throw Issue(L("无法载入工作区")) }
        let author = workspace.sharingCurrentStory ? profile.repositoryAuthor(for: sync) : profile.localAuthor
        let target = (fields["space"] as? String).map { scope(of: $0) } ?? sync
        var commands = LocalCommands(workspace, author: author, verifiedViewer: viewer(for: target))
        try commands.run(command, request)
        let value = try storage.commit(json, previous: workspace, commands: commands)
        try apply(value, snapshot: commands.state)
        for line in commands.state.repos where commands.touched.contains(line.id) {
          edited.insert(line.storyID)
        }
        if command == .deleteSpace, let id = fields["space"] as? String { edited.insert(id) }
      } else {
        try apply(query(action, request))
      }
      if action == "replace" {
        taskTarget = workspace?.lines.count == 1 ? workspace?.activeSelection : nil
      }
      notice = nil
      undoJSON = nil
      if let undo {
        notice = AppToast(text: undo, kind: .undo)
        undoJSON = previous
        undoStories = edited
        timer?.cancel()
        timer = Task {
          try? await Task.sleep(for: .seconds(6))
          if !Task.isCancelled {
            self.notice = nil
            self.undoJSON = nil
          }
        }
      }
      if previous != json { scheduleSync(edited) }
      if action == "archiveLine" {
        if selection != workspace?.activeSelection { filter = -1 }
      } else if ["moveBranch", "completed", "deleted"].contains(action) {
        if selection != workspace?.selection {
          filter = -1
        } else if let target = taskTarget, target.repoId == fields["repo"] as? String,
          target.branchId == fields["id"] as? String
        {
          taskTarget = (fields["target"] as? String).map {
            Selection(repoId: $0, branchId: target.branchId)
          }
        }
      } else if [
        "project", "branch", "linkBranch", "deleteSpace", "newLine", "select", "replace", "new", "merge",
      ].contains(action) {
        filter = -1
      }
      return true
    } catch {
      self.error = error.localizedDescription
      return false
    }
  }
  #if DAYPICK_TEST || DAYPICK_TEST_FIXTURES
  @discardableResult func setRepository(_ connection: (address: String, needsPull: Bool)?) -> Bool {
    var next = SyncInfo(address: connection?.address, needsPull: connection?.needsPull)
    if connection?.needsPull == false, let story = workspace?.space.storyID { next.storyIDs = [story] }
    return change("sync", ["sync": next.dictionary])
  }
  #endif
  private(set) var requiresCredentialCleanup = false

  // Discard previous authentication without removing stories or changing their
  // authors. Preserve ownership provenance without trusting a cached roster.
  func upgradeGitHubLogin(using vault: DaypickKeychain) async throws {
    guard workspace != nil else { return }
    let legacy = profile.invitationAccount != nil || profile.directories.contains { $0.usesBrowserAuthorization != true }
    if profile.oauthOnly != true || legacy {
      var next = profile
      var owners = next.invitationConnections ?? [:]
      var approvals = next.pendingBrowserRepositories ?? [:]
      for info in connections {
        if let path = info.repository?.path.lowercased(), let owner = next.accountID(for: info) {
          owners[path] = owner
          if let address = info.address, next.usesBrowser(for: address), next.browserAccount?.id == owner {
            approvals[path] = owner
          }
        }
      }
      next.pendingBrowserRepositories = approvals.isEmpty ? nil : approvals
      next.invitationConnections = owners.isEmpty ? nil : owners
      let prompt = legacy || next.browserAccount != nil || !next.directories.isEmpty ||
        next.browserRepositories?.isEmpty == false || next.pendingLoginUpgrade == true
      next.browserAccount = nil
      next.invitationAccount = nil
      next.directory = nil
      next.otherDirectories = nil
      next.browserRepositoryAccess = nil
      next.browserCollaborationAccess = nil
      next.browserRepositories = nil
      next.oauthOnly = nil
      next.pendingLoginUpgrade = true
      requiresCredentialCleanup = true
      // On failure the old on-disk marker is unchanged, so a new launch can retry.
      profile = next
      confirmedRepositoryManagers = [:]
      let result = try await Task.detached { try vault.resetGitHubCredentials() }.value
      next.pendingLoginUpgrade = prompt || result.cleared || result.legacyRemovalFailed
      next.oauthOnly = true
      try next.save(to: root)
      profile = next
      requiresCredentialCleanup = false
      if result.legacyRemovalFailed {
        showToast(L("无法移除本机钥匙串中的 GitHub 令牌。"), kind: .warning)
      }
    }
    if profile.pendingLoginUpgrade == true { panel = .githubLogin }
  }

  // Only the foreground launch path calls this. Reuse the same keychain
  // instances as sync, collaboration and invitations, including their caches.
  func prepareKeychain(for installation: String, defaults: UserDefaults = .standard) async {
    let marker = "keychainPreparationInstallation"
    guard !requiresCredentialCleanup, workspace != nil, !installation.isEmpty, defaults.string(forKey: marker) != installation else { return }
    // An authorization sheet can reactivate the app. Claim this installation
    // before the first await, including when the user denies a request.
    defaults.set(installation, forKey: marker)
    let generation = inbox.generation
    func prepare(_ secrets: any SyncSecrets, _ key: String) async -> Bool {
      await Task.detached(priority: .userInitiated) {
        do { _ = try secrets.read(key, allowingInteraction: true) }
        catch is DaypickKeychain.Unavailable { return false }
        catch { /* An individual legacy item can be skipped. */ }
        return true
      }.value
    }
    if let account = profile.browserAccount {
      guard await prepare(memberService.browserSecrets, String(account.id)) else { return }
    }
    var visited = Set<String>()
    for info in connections {
      guard !Task.isCancelled, inbox.generation == generation else { return }
      guard let address = info.address, let repo = info.repository,
        visited.insert(repo.path.lowercased()).inserted, connection(address) != nil else { continue }
      guard await prepare(baseSyncService.secrets, address) else { return }
    }
  }

  // Poll the ref first. Only a new head on a selective connection needs a
  // directory comparison. Polling never applies or publishes changes.
  func monitorRepository() {
    monitor?.cancel()
    guard profile.pendingLoginUpgrade != true, connections.contains(where: { !$0.paused }) else { return }
    let interval = poll
    monitor = Task { [weak self] in
      while self != nil && !Task.isCancelled {
        await self?.checkForUpdates()
        do { try await Task.sleep(for: interval) } catch { return }
      }
    }
  }

  func checkForUpdates() async {
    guard !busy else { return }
    let root = root, service = syncService(allowingKeychainInteraction: false), generation = inbox.generation
    var errors = [String]()
    for info in connections where !info.paused {
      guard !busy, !Task.isCancelled, generation == inbox.generation, let address = info.address else { return }
      do {
        let (head, changes, names) = try await gitWork(qos: .utility) { () -> (String?, [String]?, [String: String]?) in
          let git = try service.open(root, address)
          guard let head = try git.remoteHead() else { return (nil, nil, nil) }
          if head == info.head { return (head, info.storyBases == nil ? nil : info.incomingStoryIDs, nil) }
          guard info.checksStories else { return (head, nil, nil) }
          if head == info.ignoredHead { return (head, [], nil) }
          if head == info.incomingHead, let changes = info.incomingStoryIDs { return (head, changes, nil) }
          let delta = try service.directoryChanges(git: git, info: info, head: head)
          return (head, delta.stories, delta.names)
        }
        guard !Task.isCancelled, !busy, let current = connection(address),
          current.head == info.head, current.incomingHead == info.incomingHead,
          current.ignoredHead == info.ignoredHead, current.storyIDs == info.storyIDs,
          current.localIDs == info.localIDs, current.leftStoryIDs == info.leftStoryIDs else { continue }
        if let names, let path = info.repository?.path, generation == inbox.generation {
          cacheSignatures(names, for: path)
        }
        try noteRemoteHead(head, address: address, changes: changes)
        if head == nil && info.head != nil { throw Issue(L("仓库中的同步分支已移除，请检查仓库。")) }
      } catch {
        if !Task.isCancelled, !busy, generation == inbox.generation, connection(address)?.head == info.head {
          errors.append((info.repository?.path ?? address) + " · " + error.localizedDescription)
        }
      }
    }
    if !Task.isCancelled && !busy && generation == inbox.generation {
      checkError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }
  }

  private func noteRemoteHead(_ head: String?, address: String, changes: [String]? = nil) throws {
    guard var next = connection(address) else { throw Issue(L("仓库状态已变更。")) }
    let ignored = changes?.isEmpty == true ? head : nil
    let incoming = (head == next.head && changes == nil) || ignored != nil ? nil : head
    let ids = incoming == nil ? nil : changes
    guard next.incomingHead != incoming || next.ignoredHead != ignored || next.incomingStoryIDs != ids else { return }
    next.incomingHead = incoming
    next.incomingStoryIDs = ids
    next.ignoredHead = ignored
    try apply(query("putConnection", ["sync": next.dictionary]))
  }

  private func visibleHash(_ content: String, excluding ids: [String]?) throws -> String? {
    guard let ids, !ids.isEmpty else { return nil }
    return Vault.hash(try query("visible", ["content": content, "leftStoryIDs": ids]))
  }

  // Leave is a local list operation. Persist the new selection and scope together
  // without creating a remote deletion or acknowledging an incoming Git head.
  func leaveStory(_ id: String) async throws {
    guard !busy, flushInspector(), let workspace else { throw Issue(L("故事已变更，请重新选择")) }
    guard let info = workspace.connection(for: id), let address = info.address else {
      throw Issue(L("只能退出他人共享的故事。"))
    }
    var commands = LocalCommands(workspace, author: profile.repositoryAuthor(for: info), verifiedViewer: viewer(for: info))
    try commands.leaveStory(id)
    busy = true
    defer { busy = false }
    let previous = json
    let local = try query("shared", ["target": address])
    let base: String
    if hasChanges(in: info) {
      let service = syncService, root = root
      base = try await gitWork {
        let password = try service.password(address)
        let base = try service.commonBase(root: root, info: info, password: password)
        try Self.backup(local, root: root, password: password)
        return base
      }
    } else {
      base = local
    }
    guard json == previous, info.otherOwner(of: id, viewer: viewer(for: info)) != nil else {
      throw Issue(L("故事已变更，请重新选择"))
    }
    var next = info
    next.leftStoryIDs = (info.leftStoryIDs ?? []) + [info.remoteID(id)]
    next.storyIDs = info.storyIDs?.filter { $0 != id }
    next.storyBases?.removeValue(forKey: info.remoteID(id))
    next.visibleHash = try visibleHash(base, excluding: next.leftStoryIDs)
    if info.selectedOnly == true {
      next.hash = next.visibleHash
      next.visibleHash = nil
    }
    next.incomingStoryIDs?.removeAll { $0 == info.remoteID(id) }
    if next.paused || next.incomingStoryIDs?.isEmpty == true {
      next.incomingHead = nil
      next.incomingStoryIDs = nil
    }
    let value = try storage.commit(previous, previous: workspace, commands: commands)
    try apply(storage.run(value, "putConnection", ["sync": next.dictionary]))
    #if DAYPICK_TEST
    cancelReview()
    #endif
    undoJSON = nil
    notice = nil
    if workspace.space.storyID == id { filter = -1 }
    if next.paused { monitorRepository(); checkError = nil }
  }

  private nonisolated static func backup(_ content: String, root: URL, password: String) throws {
    let folder = root.appendingPathComponent("Backups")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Vault.seal(content, password: password).write(
      to: folder.appendingPathComponent("Daypick-" + UUID().uuidString + ".enc"), options: .atomic)
  }

  func disconnectRepository(_ target: String? = nil) async {
    guard !busy, let address = target ?? sync.address, connection(address) != nil,
      change("detach", ["target": address]) else { return }
    busy = true
    defer { busy = false; monitorRepository() }
    await forgetConnection(address)
  }

  // A full backup never carries any Git bindings.
  func restoreBackup(_ content: String) async -> Bool {
    let addresses = connections.compactMap(\.address)
    guard change("replace", ["content": content, "sync": SyncInfo().dictionary]) else { return false }
    for address in addresses { await forgetConnection(address) }
    return true
  }

  private func forgetConnection(_ address: String) async {
    monitor?.cancel()
    #if DAYPICK_TEST
    cancelReview()
    #endif
    checkError = nil
    if let path = try? GitHubRepository(address).path.lowercased(),
      profile.browserRepositories?.contains(path) == true {
      profile.browserRepositories?.removeAll { $0 == path }
      do { try profile.save(to: root) } catch { self.error = error.localizedDescription }
    }
    let secrets = syncService.secrets
    do { try await Task.detached { try secrets.remove(address) }.value } catch {
      self.error = error.localizedDescription
    }
  }

  // Legacy connections stored only a commit and a hash. Derive membership from
  // that exact encrypted version, never from the current list of local stories.
  func restoreScope(password: String = "", for target: SyncInfo? = nil,
    allowingKeychainInteraction: Bool = true) async throws {
    let info = target ?? sync
    guard info.needsScope, let address = info.address, info.head != nil else { return }
    let root = root, service = syncService(allowingKeychainInteraction: allowingKeychainInteraction)
    let base = try await gitWork {
      try service.commonBase(root: root, info: info, password: password)
    }
    try Task.checkCancellation()
    let verified = try query("preview", ["content": base])
    let lines = try JSONDecoder().decode([Space].self, from: Data(verified.utf8))
    let ids = Set(lines.map(\.storyID))
    guard let current = connection(address), current.head == info.head, current.needsScope,
      let workspace, workspace.repos.contains(where: { ids.contains($0.storyID) })
    else { throw Issue(L("无法匹配上次同步的故事，请断开连接后重新加入。")) }
    var next = current
    next.storyIDs = ids.sorted()
    if !password.isEmpty { try service.secrets.write(password, for: address) }
    try apply(query("putConnection", ["sync": next.dictionary]))
  }

  #if DAYPICK_TEST
  func enableSync(_ info: SyncInfo, password: String, accepting remote: RemoteVersion? = nil)
    async throws
  {
    guard let address = info.address else { throw Issue(L("请先连接仓库。")) }
    let current = connection(address)
    guard let path = info.repository?.path.lowercased(), !connections.contains(where: {
      $0.address != address && $0.repository?.path.lowercased() == path
    }) else { throw Issue(L("此仓库已连接。")) }
    if let current {
      guard current.head == info.head, current.storyIDs == info.storyIDs,
        current.leftStoryIDs == info.leftStoryIDs, current.needsPull == info.needsPull
      else { throw Issue(L("仓库状态已变更。")) }
    } else if info.head != nil {
      throw Issue(L("仓库状态已变更。"))
    }
    if info.needsScope, info.head != nil {
      guard remote == nil, current != nil else { throw Issue(L("请先确认共享范围。")) }
      try await restoreScope(password: password, for: info)
      return
    }
    let root = root, service = syncService
    let old = try query("repos")
    let samplesOnly = connections.isEmpty && workspace?.initialSampleHash == Vault.hash(old)
    var setup = info
    if remote == nil, info.needsPull != true, info.head == nil, let workspace {
      // A new repository starts with an explicit choice in the connection sheet.
      let ids = info.storyIDs ?? (samplesOnly ? workspace.stories.map(\.id) : [workspace.space.storyID])
      guard !ids.isEmpty, Set(ids).isSubset(of: Set(workspace.stories.map(\.id))) else {
        throw Issue(L("请选择要共享的故事。"))
      }
      guard !connections.contains(where: { other in
        other.address != address && (other.needsScope || ids.contains(where: other.shares))
      }) else { throw Issue(L("同一故事不能同步到多个仓库。")) }
      setup.storyIDs = ids
      setup.publishedHere = ids
    }
    var replacement = remote?.content
    if let remote, let current, current.needsPull != true,
      hasChanges(in: current) || mergeReview?.address == address
    {
      guard let review = mergeReview, review.address == address, review.baseHead == current.head,
        review.localHash == Vault.hash(try query("shared", ["target": address])), review.remote.head == remote.head,
        review.remote.content == remote.content
      else { throw Issue(L("本机或仓库已变化，请重新预览合并。")) }
      if !info.isOwner(viewer(for: info)) {
        try SyncService.requireUnchangedStories(from: remote.content, in: review.result.content)
      }
      replacement = review.result.content
    }
    let publishedHere = current?.publishedHere
    let leftIDs = current?.leftStoryIDs
    let remoteVisibleHash = try remote.flatMap { try visibleHash($0.content, excluding: leftIDs) }
    let next = try await gitWork { [setup] () -> SyncInfo in
      let pass = try service.password(address, typed: password)
      guard pass.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count >= 12 else {
        throw Issue(L("请输入至少 12 个字符的加密口令。"))
      }
      var next = setup
      if let remote {
        let latest = try service.load(root: root, address: address, password: pass)
        guard latest.head == remote.head, latest.content == remote.content else {
          throw Issue(L("仓库已更新，请返回后重新预览。"))
        }
        try Self.backup(old, root: root, password: pass)
        next = SyncInfo(
          address: address, head: remote.head, hash: Vault.hash(remote.content),
          time: Date.now.timeIntervalSince1970 * 1000, publishedHere: publishedHere,
          leftStoryIDs: leftIDs, visibleHash: remoteVisibleHash)
      } else if info.head != nil || info.needsPull == true {
        _ = try service.load(root: root, address: address, password: pass)
      }
      if !password.isEmpty { try service.secrets.write(pass, for: address) }
      return next
    }
    guard connection(address)?.address == current?.address, connection(address)?.head == current?.head,
      connection(address)?.leftStoryIDs == leftIDs, try query("repos") == old else { throw Issue(L("本机数据已变更，请重新预览。")) }
    if let replacement {
      // A private draft counts as a local edit even if the persisted story
      // still matches the incoming copy byte for byte.
      var pending = Set(storyDrafts.keys)
      if hasTaskDraft, let current = workspace?.space.storyID { pending.insert(current) }
      let copies = Dictionary(uniqueKeysWithValues: pending.filter { workspace?.connection(for: $0) == nil }
        .map { ($0, UUID().uuidString.lowercased()) })
      try apply(
        query("acceptShared", ["content": replacement, "sync": next.dictionary,
          "dropSamples": samplesOnly && pending.isEmpty, "draftCopies": copies.map { [$0.key, $0.value] }]),
        draftCopies: copies)
      cancelReview()
      undoJSON = nil
      notice = nil
      filter = -1
      if let target = taskTarget,
        workspace?.lines.contains(where: {
          $0.id == target.repoId && $0.branches.contains { $0.id == target.branchId }
        }) != true
      {
        taskTarget = workspace?.activeSelection
      }
    } else {
      try apply(query("putConnection", ["sync": next.dictionary]))
    }
    finishConnection(path)
  }
  #endif

  private func finishConnection(_ path: String) {
    if let user = inbox.viewer, let joined = profile.joinedRepositories?[String(user.id)],
      joined.contains(where: { $0.lowercased() == path }) {
      var updated = profile
      var accepted = updated.invitationConnections ?? [:]
      accepted[path] = user.id
      updated.invitationConnections = accepted
      updated.joinedRepositories?[String(user.id)] = joined.filter { $0.lowercased() != path }
      profile = updated
      do { try updated.save(to: root) } catch { self.error = error.localizedDescription }
    }
    checkError = nil
    monitorRepository()
  }

  func completeRepositoryAssociation(_ entry: RepositoryAssociation, with request: SyncInfo,
    catalog: RepositoryCatalog, password: String, choice: StoryAssociationChoice? = nil,
    verifyCollaboration: Bool = false) async throws {
    switch entry {
    case .connections:
      guard let address = request.address, let path = request.repository?.path.lowercased(),
        !connections.contains(where: { $0.repository?.path.lowercased() == path }) else {
        throw Issue(L("此仓库已连接。"))
      }
      guard password.clean.utf16.count >= 12 else {
        throw Issue(L("请输入至少 12 个字符的加密口令。"))
      }
      let root = root, service = syncService
      try await gitWork {
        let latest = try service.catalog(root: root, address: address, password: password)
        guard latest.head == catalog.head else { throw Issue(L("仓库已变化，请再次更新。")) }
        try Task.checkCancellation()
        try service.secrets.write(password, for: address)
      }
      guard !connections.contains(where: { $0.repository?.path.lowercased() == path })
      else { throw Issue(L("此仓库已连接。")) }
      let saved = SyncInfo(address: address, head: catalog.head.isEmpty ? nil : catalog.head,
        storyIDs: [], selectedOnly: true)
      try apply(query("putConnection", ["sync": saved.dictionary]))
    case .currentStory(let id):
      guard let choice, repositoryAssociationPanel(for: id) != nil else { throw Issue(L("故事已变更，请重新选择")) }
      try catalog.validateAssociation(choice, story: id)
      let matching = choice != .publishNew
      try await updateStories(request, adding: matching ? [] : [id], password: password, expected: catalog.head,
        allowConversion: catalog.isLegacy && !matching, only: id,
        verifyCollaboration: verifyCollaboration, matchingExisting: matching)
    }
  }

  func matchingRepositoryStory(_ story: String, with request: SyncInfo,
    catalog: RepositoryCatalog, password: String) async throws -> StoryDirectory.Item? {
    guard let address = request.address, repositoryAssociationPanel(for: story) != nil else {
      throw Issue(L("故事已变更，请重新选择"))
    }
    let info = connection(address) ?? request
    guard let entry = catalog.directory.stories.first(where: { $0.id == story }),
      !info.remoteStoryIDs.contains(story), info.localIDs?[story] == nil, info.remoteID(story) == story else { return nil }
    let rows = try OrderedJSON(query("repos")).rows.filter { $0.storyID == story }
    let root = root, service = syncService
    let matches = try await gitWork {
      let git = try service.open(root, address)
      let pass = try service.password(address, typed: password)
      do { return try catalog.matchingContent(story, local: rows, git: git, password: pass) != nil }
      catch is Vault.AuthenticationFailure where password.isEmpty { throw SyncService.NeedsPassword() }
    }
    guard matches, repositoryAssociationPanel(for: story) != nil,
      try OrderedJSON(query("repos")).rows.filter({ $0.storyID == story }) == rows else { return nil }
    return entry
  }

  // Stage the workspace and the encrypted commit before publishing. A competing
  // writer invalidates the lease. Recompute against their version, never force it.
  @discardableResult func updateStories(_ request: SyncInfo, adding: Set<String> = [],
    joining: Set<String> = [], password: String = "", expected: String? = nil,
    allowConversion: Bool = false, only story: String? = nil, allowingKeychainInteraction: Bool = true,
    verifyCollaboration: Bool = false, matchingExisting: Bool = false) async throws -> Bool {
    guard flushInspector(), let address = request.address, let path = request.repository?.path.lowercased(),
      let workspace, !connections.contains(where: {
        $0.address != address && $0.repository?.path.lowercased() == path
      }) else { throw Issue(L("仓库状态已变更。")) }
    if matchingExisting && (story == nil || !adding.isEmpty || !joining.isEmpty) {
      throw Issue(L("故事已变更，请重新选择"))
    }
    let existing = connection(address)
    var binding = adding
    if matchingExisting, let story { binding.insert(story) }
    if let existing, existing.needsScope, existing.head != nil {
      guard story == nil || binding.isEmpty else { throw Issue(L("请先更新旧连接，确认故事所属的仓库。")) }
      try await restoreScope(password: password, for: existing, allowingKeychainInteraction: allowingKeychainInteraction)
      guard let restored = connection(address) else { throw Issue(L("仓库状态已变更。")) }
      return try await updateStories(restored, adding: adding, joining: joining, password: password,
        expected: expected, allowConversion: allowConversion, only: story,
        allowingKeychainInteraction: allowingKeychainInteraction, verifyCollaboration: verifyCollaboration)
    }
    let info = existing ?? SyncInfo(address: address, storyIDs: [])
    if let story {
      guard (binding == [story] || (binding.isEmpty && info.shares(story))),
        joining.isEmpty, info.needsPull != true else {
        throw Issue(L("故事已变更，请重新选择"))
      }
    }
    let target = story.map(info.remoteID)
    if !binding.isEmpty && connections.contains(where: { $0.address != address && $0.needsScope && $0.head != nil }) {
      throw Issue(L("请先更新旧连接，确认故事所属的仓库。"))
    }
    guard existing != nil || !binding.isEmpty || !joining.isEmpty,
      existing?.head == request.head, existing?.storyIDs == request.storyIDs || existing == nil,
      binding.allSatisfy({ id in workspace.stories.contains { $0.id == id } && workspace.connection(for: id) == nil
        && info.localIDs?[id] == nil && info.remoteID(id) == id })
    else { throw Issue(L("故事已变更，请重新选择")) }
    if info.paused && binding.isEmpty && joining.isEmpty { return false }
    let old = json, previous = try query("repos")
    let root = root, service = syncService(allowingKeychainInteraction: allowingKeychainInteraction)
    // Joining and matching existing stories must remain read-only.
    let signature = joining.isEmpty && !matchingExisting ? pendingSignature(for: address) : nil
    if signature == nil, let head = info.head, !info.hasUpdate, !hasChanges(in: info), binding.isEmpty, joining.isEmpty,
      password.isEmpty, expected == nil {
      let latest = try await gitWork { try service.open(root, address).remoteHead() }
      guard old == json || (story != nil && connection(address)?.head == head && !hasChanges(in: info))
      else { throw Issue(L("本机数据已变化，请重新更新。")) }
      if head == latest {
        try noteRemoteHead(head, address: address)
        checkError = nil
        return false
      }
    }
    let owner = info.isOwner(viewer(for: info))
    var scope = info
    scope.storyIDs = (info.storyIDs ?? []) + binding.sorted()
    let staged = try query("putConnection", ["sync": scope.dictionary])
    let local = scope.storyIDs?.isEmpty == true ? "[]" : try storage.run(staged, "shared", ["target": address])
    func selected(_ content: String) throws -> String {
      guard let target else { return content }
      return try OrderedJSON.array(OrderedJSON(content).rows.filter { $0.storyID == target }).json
    }
    let originalStory = try selected(local)
    // Navigation and edits to other stories are allowed during a single-story
    // transfer. Rebuild the candidate against the latest workspace in that case.
    func checkLocal() throws {
      let stale = Issue(L("本机数据已变化，请重新更新。"))
      if let signature, pendingSignature(for: address) != signature { throw stale }
      guard owner == info.isOwner(viewer(for: info)) else { throw stale }
      if story != nil, inspectorEdit != nil, !flushInspector() { throw stale }
      if json == old { return }
      guard story != nil, binding.isEmpty, let current = connection(address), current.head == info.head,
        current.storyIDs == info.storyIDs, current.localIDs == info.localIDs, current.storyBases == info.storyBases,
        try selected(query("shared", ["target": address])) == originalStory else { throw stale }
    }
    var pending = Set(storyDrafts.keys)
    if hasTaskDraft { pending.insert(workspace.space.storyID) }
    let copies = Dictionary(uniqueKeysWithValues: pending.filter { workspace.connection(for: $0) == nil && !binding.contains($0) }
      .map { ($0, UUID().uuidString.lowercased()) })
    let samplesOnly = connections.isEmpty && binding.isEmpty && pending.isEmpty
      && workspace.initialSampleHash == Vault.hash(previous)
    for attempt in 0..<3 {
      let plan = try await gitWork {
        try service.prepare(root: root, info: info, password: password, local: local, adding: adding,
          joining: joining, owner: owner, expected: expected, allowConversion: allowConversion,
          only: target, matchingExisting: matchingExisting, signature: signature)
      }
      if matchingExisting && (plan.publishing || plan.content != originalStory) {
        throw Issue(L("本机故事与仓库故事的内容不同，无法安全关联。两边的内容均已保留。"))
      }
      try Task.checkCancellation()
      try checkLocal()
      var next = scope
      next.storyIDs = scope.storyIDs?.filter { plan.present.contains(info.remoteID($0)) }
      next.head = plan.head
      next.storyBases = plan.bases
      let partial = story != nil || (!joining.isEmpty && adding.isEmpty && !info.remoteStoryIDs.isEmpty)
      next.hash = !partial || plan.bases == nil ? Vault.hash(plan.content) : nil
      next.visibleHash = nil
      next.selectedOnly = true
      next.time = Date.now.timeIntervalSince1970 * 1000
      next.incomingHead = plan.unread.isEmpty ? nil : plan.head
      next.incomingStoryIDs = plan.unread.isEmpty ? nil : plan.unread
      next.ignoredHead = nil
      next.needsPull = nil
      next.leftStoryIDs = plan.excluded.isEmpty ? nil : plan.excluded
      if plan.parent.isEmpty || owner { next.publishedHere = Set(info.publishedHere ?? []).union(adding).sorted() }
      let replacing = originalStory != plan.content || !joining.isEmpty
      var fields: [String: Any] = ["content": plan.content, "sync": next.dictionary,
        "dropSamples": samplesOnly, "draftCopies": copies.map { [$0.key, $0.value] }]
      fields["only"] = story
      func candidate() throws -> (String, Workspace) {
        let value = replacing ? try query("acceptShared", fields)
          : try query("putConnection", ["sync": next.dictionary])
        let decoded = try JSONDecoder().decode(Workspace.self, from: Data(value.utf8))
        guard try selected(storage.run(value, "shared", ["target": address])) == plan.content else { throw OrderedJSON.invalid }
        return (value, decoded)
      }
      let preparedFor = json
      var (value, decoded) = try candidate()
      if replacing {
        try await Task.detached {
          try Self.backup(previous, root: root, password: service.password(address, typed: password))
        }.value
      }
      try checkLocal()
      let success = try await gitWork {
        let git = try service.open(root, address)
        // A keychain failure must not leave a published story with no local association.
        if !password.isEmpty { try service.secrets.write(password, for: address) }
        if plan.publishing {
          do { try git.publish(plan.head, base: plan.parent) }
          catch GitFailure.authorization { throw GitFailure.authorization }
          catch {
            if try git.remoteHead() != plan.parent { return false }
            throw error
          }
        } else if try git.remoteHead() != plan.parent { return false }
        return true
      }
      guard success else {
        if attempt < 2 { continue }
        throw Issue(L("仓库已变化，请再次更新。"))
      }
      try checkLocal()
      if json != preparedFor { (value, decoded) = try candidate() }
      try apply(value, snapshot: decoded, draftCopies: copies)
      cacheSignatures(plan.signatures, for: path, sent: signature)
      #if DAYPICK_TEST
      cancelReview()
      #endif
      if (replacing || !binding.isEmpty) && (story == nil || story == self.workspace?.space.storyID) {
        undoJSON = nil
        notice = nil
        if let target = taskTarget, self.workspace?.lines.contains(where: {
          $0.id == target.repoId && $0.branches.contains { $0.id == target.branchId }
        }) != true { taskTarget = self.workspace?.activeSelection }
      }
      finishConnection(path)
      if verifyCollaboration, canReuseLoginForMembers(at: address) {
        do { try await refreshMembers(usingBrowserAuthorization: true, for: address) }
        catch {
          if !Task.isCancelled {
            showToast(L("故事已同步。可在「仓库权限与协作者」重试协作验证。"), kind: .warning)
          }
        }
      }
      return plan.changed
    }
    throw Issue(L("仓库已变化，请再次更新。"))
  }

  #if DAYPICK_TEST
  func previewUpdate(_ info: SyncInfo, password: String = "") async throws -> RemoteVersion? {
    guard let address = info.address else { throw Issue(L("请先连接仓库。")) }
    if info.paused { return nil }
    if info.needsScope, connection(address) != nil {
      try await restoreScope(password: password, for: info)
      guard let updated = connection(address), !updated.needsScope else { throw Issue(L("请先选择要共享的故事。")) }
      return try await previewUpdate(updated, password: password)
    }
    let root = root, service = syncService
    cancelReview()
    let update = try await gitWork {
      try service.update(root: root, address: address, after: info.head, password: password)
    }
    if let current = connection(address) {
      guard current.head == info.head, current.storyIDs == info.storyIDs else {
        throw Issue(L("同步版本已变化，请重新预览。"))
      }
      try noteRemoteHead(update?.head ?? info.head, address: address)
    }
    guard let remote = update, remote.head != info.head else { return nil }
    let content = try query("preview", ["content": remote.content])
    let version = RemoteVersion(head: remote.head, content: content)
    if connection(address) != nil, info.needsPull != true, hasChanges(in: info) {
      let base = try await gitWork {
        try service.commonBase(root: root, info: info, password: password)
      }
      guard let head = info.head, connection(address)?.head == head else {
        throw Issue(L("同步版本已变化，请重新预览。"))
      }
      let json = try query("reconcile", ["base": base, "remote": content, "target": address])
      let result = try JSONDecoder().decode(MergeResult.self, from: Data(json.utf8))
      if !info.isOwner(viewer(for: info)) {
        try SyncService.requireUnchangedStories(from: content, in: result.content)
      }
      mergeReview = MergeReview(
        address: address, baseHead: head, localHash: Vault.hash(try query("shared", ["target": address])),
        remote: version, result: result)
    }
    return version
  }

  @discardableResult func submitChanges(
    replacing reviewedHead: String? = nil, for target: String? = nil, associating story: String? = nil
  ) async throws -> Bool {
    guard flushInspector() else { throw Issue(error ?? L("未能保存卡片修改。")) }
    // Never force a local snapshot over a newer head. Apply the reviewed merge
    // first, so even a failed push leaves both sets of changes on this device.
    if let reviewedHead {
      guard let review = mergeReview, review.remote.head == reviewedHead,
        target == nil || target == review.address,
        let reviewed = connection(review.address), reviewed.head == review.baseHead
      else { throw Issue(L("请重新预览仓库更新。")) }
      try await enableSync(reviewed, password: "", accepting: review.remote)
      return try await submitChanges(for: review.address)
    }
    guard let address = target ?? sync.address, let info = connection(address), info.needsPull != true else {
      throw Issue(L("请先载入仓库数据。"))
    }
    guard !info.needsScope else { throw Issue(L("请先确认共享范围，尚未提交任何数据。")) }
    if info.storyBases != nil && info.hasUpdate { throw Issue(L("仓库有更新")) }
    var proposal = info
    if let story {
      guard target != nil, let workspace, workspace.stories.contains(where: { $0.id == story }),
        workspace.connection(for: story) == nil else { throw Issue(L("故事已变更，请重新选择")) }
      guard !info.paused, !info.hasUpdate else { throw Issue(L("请先从仓库更新，再关联故事。")) }
      guard info.leftStoryIDs?.contains(story) != true, info.localIDs?[story] == nil
      else { throw Issue(L("此故事与仓库中已有的故事冲突，无法关联。")) }
      proposal.storyIDs?.append(story)
      if info.head == nil || info.isOwner(viewer(for: info)) {
        proposal.publishedHere = (info.publishedHere ?? []) + [story]
      }
    }
    guard !info.paused, story != nil || hasChanges(in: info) else { return false }
    let root = root, service = syncService
    // Build the proposed scope in memory. A failed push leaves the original story local.
    let staged = story != nil ? try query("putConnection", ["sync": proposal.dictionary]) : json
    let content: String
    if info.leftStoryIDs?.isEmpty == false {
      let base = try await gitWork {
        try service.commonBase(root: root, info: info, password: "")
      }
      guard let current = connection(address), current.head == info.head, current.leftStoryIDs == info.leftStoryIDs
      else { throw Issue(L("仓库状态已变更。")) }
      content = try storage.run(staged, "withParent", ["base": base, "target": address])
    } else {
      content = try storage.run(staged, "shared", ["target": address])
    }
    let submittedHash = try visibleHash(content, excluding: info.leftStoryIDs)
    let canManage = info.isOwner(viewer(for: info))
    let result = try await gitWork {
      try service.submit(root: root, address: address, content: content, base: info.head,
        canManageStories: canManage, adding: story)
    }
    guard let current = connection(address), current.head == info.head, current.storyIDs == info.storyIDs
    else { throw Issue(L("仓库状态已变更。")) }
    switch result {
    case .advanced(let head):
      try noteRemoteHead(head, address: address)
      throw Issue(L("仓库有新版本，未提交本机修改。请先点「从仓库更新」预览。"))
    case .saved(let head):
      let next = SyncInfo(address: address, head: head, hash: Vault.hash(content),
        time: Date.now.timeIntervalSince1970 * 1000, storyIDs: proposal.storyIDs,
        publishedHere: proposal.publishedHere, leftStoryIDs: info.leftStoryIDs, visibleHash: submittedHash, localIDs: info.localIDs)
      try apply(query("putConnection", ["sync": next.dictionary]))
      checkError = nil
      return true
    }
  }

  func applyUpdates(_ reports: [RepositoryReport]) async -> [RepositoryReport] {
    var rows = reports
    defer { cancelReview() }
    for index in rows.indices {
      let row = rows[index]
      guard let remote = row.update, !Task.isCancelled else { continue }
      do {
        guard let current = connection(row.id), current.head == row.info.head,
          current.leftStoryIDs == row.info.leftStoryIDs else { throw Issue(L("请重新预览仓库更新。")) }
        mergeReview = row.review
        try await enableSync(current, password: "", accepting: remote)
        rows[index].message = pendingAddresses.contains(row.id)
          ? L("已合并并备份。请提交共享故事以更新仓库。") : L("已载入并备份原工作区。")
      } catch {
        rows[index].failed = true
        rows[index].needsPassword = error is SyncService.NeedsPassword
        rows[index].message = error.localizedDescription
      }
      rows[index].update = nil
      rows[index].review = nil
    }
    return rows
  }
  #endif

  func undo(from toastID: UUID? = nil) {
    if let toastID, toastID != notice?.id || toastID != toast?.id { return }
    guard flushInspector() else { return }
    guard let undoJSON else { return }
    do {
      // A manual submission may have advanced the Git head since the undo snapshot.
      try apply(storage.run(undoJSON, "restoreConnections", ["current": json]))
      scheduleSync(undoStories)
      self.undoJSON = nil
      notice = nil
    } catch { self.error = error.localizedDescription }
  }
  func select(_ space: String, _ branch: String = "main") {
    change("select", ["repo": space, "branch": branch])
  }
  func inspectorItem(_ item: Item, owner: Selection?) -> Item {
    guard let edit = inspectorEdit, edit.owner == owner, edit.draft.item.id == item.id else {
      return item
    }
    return edit.draft.item
  }

  // The inspector edits one field at a time. Re-read the task so a popover
  // cannot overwrite another field saved since it opened.
  func editInspector<Value>(
    _ id: String, owner: Selection, _ field: WritableKeyPath<Item, Value>, to value: Value
  ) {
    let typing = field == \Item.title || field == \Item.notes
    if let edit = inspectorEdit, !typing || edit.owner != owner || edit.draft.item.id != id {
      guard flushInspector() else { return }
    }
    guard let scope = workspace?.taskScope, scope.owners[id] == owner,
      let current = scope.tasks.first(where: { $0.id == id }) else { return }
    var item = inspectorItem(current, owner: owner)
    item[keyPath: field] = value
    if field == \Item.title {
      item.title = item.title.clean.isEmpty ? current.title : item.title.clean
    }
    inspectorTimer?.cancel()
    guard item != current else {
      inspectorEdit = nil
      return
    }
    guard typing else {
      saveTask(item)
      return
    }
    inspectorEdit = (owner, TaskDraft(original: current, item: item))
    inspectorTimer = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
      guard !Task.isCancelled else { return }
      self?.flushInspector()
    }
  }

  @discardableResult func flushInspector() -> Bool {
    guard let edit = inspectorEdit else { return true }
    inspectorTimer?.cancel()
    inspectorTimer = nil
    inspectorEdit = nil
    let id = edit.draft.item.id
    guard let scope = workspace?.taskScope, scope.owners[id] == edit.owner,
      let current = scope.tasks.first(where: { $0.id == id }), edit.draft.matches(current)
    else {
      error = L("卡片已发生变化，请检查最新内容。")
      return false
    }
    guard saveTask(edit.draft.item) else {
      inspectorEdit = edit
      return false
    }
    return true
  }

  @discardableResult func saveTask(_ item: Item) -> Bool {
    guard !item.title.clean.isEmpty else { return false }
    return change(
      "edit",
      [
        "id": item.id, "name": item.title.clean, "notes": item.notes, "day": item.day,
        "due": item.due, "priority": item.priority, "tags": item.selectedTags.map(\.fields),
        "assignees": item.assignees.map(\.fields),
      ])
  }
  func add(in column: Int = 0) {
    guard let target = taskTarget else {
      error = L("请选择主线")
      return
    }
    guard let end = composerDeadline else {
      error = entryError ?? L("请设置截止时间")
      return
    }
    if change(
      "new",
      [
        "name": draft, "day": Clock.key(end), "column": column,
        "due": Clock.minutes(end), "priority": priority,
        "destination": ["repoId": target.repoId, "branchId": target.branchId],
        "assignees": draftAssignees.map(\.fields),
        "tags": tags.map(\.fields),
      ])
    {
      draft = ""
      draftAssignee = nil
      deadline = nil
      clearedDeadline = false
      draftPriority = nil
      tags = []
      if let item = workspace?.branch.tasks.first,
        !item.day.isEmpty && (page == .calendar || page == .heat)
      {
        day = item.date
      }
      focusID = UUID()
    }
  }
  func closeBranch(_ delete: Bool, _ all: Bool, target: Selection? = nil) {
    guard let target = target ?? workspace?.selection else { return }
    if change(
      delete ? "deleted" : "completed",
      ["repo": target.repoId, "id": target.branchId, "all": all],
      undo: delete ? L("支线已删除") : L("支线已归档"))
    {
      panel = nil
    }
  }
}

enum MenuAim {
  static func contains(_ point: CGPoint, from anchor: CGPoint, right: CGFloat, height: CGFloat)
    -> Bool
  {
    guard point.x > anchor.x, point.x <= right, anchor.x < right else { return false }
    let fraction = (point.x - anchor.x) / (right - anchor.x)
    return point.y >= anchor.y * (1 - fraction)
      && point.y <= anchor.y + (height - anchor.y) * fraction
  }
}
