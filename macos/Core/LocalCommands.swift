import Foundation

/// Local actions operate on a value copy. Store publishes it only after the atomic write succeeds.
enum LocalAction: String {
  case select, theme, project, renameSpace, deleteSpace, newLine, renameLine, archiveLine
  case branch, renameBranch, linkBranch, moveBranch, completed, deleted, merge
  case transferTask
  case saveColumn, moveColumn, new, edit, remove, move, schedule, manageTag
}

struct LocalCommands {
  var state: Workspace
  let today: String
  let now: Int64
  let makeID: () -> String
  let author: ChangeAuthor?
  let verifiedViewer: GitHubMember?
  private(set) var touched = Set<String>()
  // Source identities let storage retain fields unknown to this version.
  var movedBranch: Selection?
  var transfer: (id: String, from: Selection, to: Selection)?
  var integratedFrom = [String: String]()
  var tagChange: TagChange?

  init(_ state: Workspace, author: ChangeAuthor?, verifiedViewer: GitHubMember? = nil, today: String = Clock.today,
    now: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
    makeID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
    self.state = state
    self.author = author
    self.verifiedViewer = verifiedViewer
    self.today = today
    self.now = now
    self.makeID = makeID
  }

  func event(_ branch: String, _ kind: String, _ title: String, task: Item? = nil,
    source: String? = nil, count: Int? = nil) -> LogEntry {
    LogEntry(id: makeID(), title: title, branch: branch, kind: kind, source: source,
      task: task, author: author, count: count)
  }

  func line(_ id: String) throws -> Int {
    guard let i = state.repos.firstIndex(where: { $0.id == id }), state.repos[i].storyID == state.space.storyID
    else { throw Issue(L("请选择当前故事的主线")) }
    guard !state.repos[i].isArchived else { throw Issue(L("已归档的主线只可查看。")) }
    return i
  }

  mutating func replace(_ line: Space) {
    guard let i = state.repos.firstIndex(where: { $0.id == line.id }) else { return }
    state.repos[i] = line
    touched.insert(line.id)
  }

  mutating func select(_ repo: String, _ branch: String = "main") {
    // An all-archived story keeps a line ID solely as its navigation anchor.
    if let line = state.repos.first(where: { $0.id == repo }), line.isArchived,
      let active = state.repos.first(where: { $0.storyID == line.storyID && !$0.isArchived }) {
      state.selection = Selection(repoId: active.id, branchId: "main")
      return
    }
    state.selection = Selection(repoId: repo, branchId: branch)
  }

  mutating func run(_ action: LocalAction, _ fields: [String: Any]) throws {
    switch action {
    case .select:
      let repo: String = try fields.required("repo")
      let branch = fields["branch"] as? String ?? "main"
      guard state.repos.contains(where: { $0.id == repo && $0.branches.contains { $0.id == branch } })
      else { throw Issue(L("所选主线或支线已不存在")) }
      select(repo, branch)
    case .theme: state.theme = try fields.required("name", as: String.self)
    case .archiveLine:
      let repo: String = try fields.required("repo")
      var target = state.repos[try line(repo)]
      guard target.canArchive else { throw Issue(L("请先手动完成所有支线和任务，再归档主线。")) }
      target.lineArchivedAt = now
      replace(target)
      if state.selection.repoId == repo { select(repo) }
    case .project, .renameSpace, .deleteSpace, .newLine, .renameLine: try story(action, fields)
    case .branch, .renameBranch, .linkBranch, .moveBranch, .completed, .deleted, .merge: try branch(action, fields)
    case .transferTask: try transferTask(fields)
    case .saveColumn, .moveColumn:
      guard !state.space.isArchived else { throw Issue(L("已归档的主线只可查看。")) }
      try column(action, fields)
    case .new: try createTask(fields)
    case .manageTag: try manageTag(fields.required("change"))
    case .edit, .remove, .move, .schedule:
      guard !state.space.isArchived else { throw Issue(L("已归档的主线只可查看。")) }
      try updateTask(action, fields)
    }
  }

  private func project(_ name: String, story: Space? = nil) -> Space {
    let main = Branch(id: "main", name: "任务", tasks: [])
    let title = (story == nil ? "创建空间" : "创建主线") + "「" + name + "」"
    let id = makeID()
    let root = LogEntry(id: makeID(), title: title, branch: "main", kind: "root")
    return Space(nameChangedAt: story?.nameChangedAt, spaceId: story?.storyID,
      lineName: story == nil ? nil : name, id: id, name: story?.name ?? name,
      branches: [main], history: [], events: [root])
  }

  mutating func leaveStory(_ id: String) throws {
    guard state.connection(for: id)?.otherOwner(of: id, viewer: verifiedViewer) != nil,
      state.repos.contains(where: { $0.storyID == id }) else {
      throw Issue(L("只能退出他人共享的故事。"))
    }
    removeFromList(id)
  }

  private mutating func removeFromList(_ id: String) {
    let selected = state.space.storyID == id
    state.repos.removeAll { $0.storyID == id }
    if state.repos.isEmpty {
      let next = project(L("我的故事"))
      state.repos.append(next)
      touched.insert(next.id)
    }
    if selected { select(state.repos[0].id) }
  }

  private mutating func story(_ action: LocalAction, _ fields: [String: Any]) throws {
    let name = (fields["name"] as? String ?? "").clean
    if action != .deleteSpace && name.isEmpty { throw Issue(L("名称不能为空")) }
    if action == .project {
      guard !state.repos.contains(where: { $0.name == name }) else { throw Issue(L("故事名称已存在")) }
      let next = project(name)
      state.repos.append(next)
      touched.insert(next.id)
      select(next.id)
      return
    }
    let key: String = try fields.required("space")
    let lines = state.repos.filter { $0.storyID == key }
    guard let first = lines.first else { throw Issue(L("故事已变更，请重新选择")) }
    if action == .deleteSpace {
      if let reason = state.connection(for: key)?.deletionBlock(for: key, viewer: verifiedViewer) {
        throw Issue(reason)
      }
      if let info = state.connection(for: key), info.shares(key), state.stories(in: info).count == 1 {
        throw Issue(L("这是仓库中最后一个共享故事。如只想从本机移除，请先断开仓库连接。"))
      }
      removeFromList(key)
    } else if action == .renameSpace {
      if state.connection(for: key)?.canRename(key, viewer: verifiedViewer) == false {
        throw Issue(L("只有仓库所有者能修改共享故事的名称。"))
      }
      guard !state.repos.contains(where: { $0.storyID != key && $0.name == name }) else {
        throw Issue(L("故事名称已存在"))
      }
      for var line in lines where line.name != name {
        line.name = name
        line.nameChangedAt = now
        replace(line)
      }
    } else {
      let id = fields["repo"] as? String
      guard !lines.contains(where: { $0.lineTitle == name && $0.id != id }) else { throw Issue(L("主线名称已存在")) }
      if action == .renameLine {
        guard var line = lines.first(where: { $0.id == id }) else { throw Issue(L("请选择当前故事的主线")) }
        guard !line.isArchived else { throw Issue(L("已归档的主线只可查看。")) }
        if line.lineTitle != name { line.lineNameChangedAt = now }
        line.lineName = name
        replace(line)
      } else {
        let next = project(name, story: first)
        state.repos.append(next)
        touched.insert(next.id)
        select(next.id)
      }
    }
  }
}

extension Dictionary where Key == String, Value == Any {
  func required<T>(_ key: String, as: T.Type = T.self) throws -> T {
    guard let value = self[key] as? T else { throw Issue(L("工作区操作缺少有效参数（%1$@）", key)) }
    return value
  }
}
