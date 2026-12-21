import Foundation

final class TestSecrets: SyncSecrets, @unchecked Sendable {
  private let lock = NSLock()
  private var value: String?
  private var reads = 0
  var readCount: Int { lock.withLock { reads } }
  func read(_ address: String) -> String? {
    lock.withLock {
      reads += 1
      return value
    }
  }
  func write(_ password: String, for address: String) { lock.withLock { value = password } }
  func remove(_ address: String) { lock.withLock { value = nil } }
}

private actor InvitationServer {
  var sent = false
  var accepted = false
  var writes = [String]()
  func accept() { sent = false; accepted = true }

  func serve(_ request: URLRequest) -> (Data, URLResponse) {
    let url = request.url!
    precondition(url.scheme == "https" && url.host == "api.github.com")
    precondition(request.httpBody == nil && !url.absoluteString.contains("github_pat"))
    let auth = request.value(forHTTPHeaderField: "Authorization")
    precondition(auth == "Bearer gho_admin" || auth == "Bearer gho_read")
    let method = request.httpMethod!
    let user = #"{"id":583231,"login":"octocat"}"#
    let team = #"{"id":10137,"login":"editor","role_name":"admin"},{"id":9919,"login":"designer","permissions":{"push":true,"pull":true}}"#
    let invitation = #"{"id":47,"permissions":"write","invitee":"# + user + "}"
    var body = ""
    var code = 200
    var headers = [String: String]()
    switch (method, url.path) {
    case ("GET", "/user"):
      body = #"{"id":10137,"login":"editor"}"#
    case ("GET", "/users/octocat"):
      body = user
    case ("GET", "/users/missing"):
      code = 404
    case ("GET", "/repos/Example/Work/collaborators"):
      body = "[" + team + (accepted ? "," + user : "") + "]"
    case ("GET", "/repos/Example/Work/invitations"):
      if auth == "Bearer gho_read" {
        code = 403
      } else if url.query == "per_page=100&page=1" {
        body = #"[{"id":31,"permissions":"read","invitee":{"id":345,"login":"reviewer"}}]"#
        if sent { headers["Link"] = #"<https://api.github.com/repos/Example/Work/invitations?page=2>; rel="next""# }
      } else {
        precondition(sent && url.query == "per_page=100&page=2")
        body = "[" + invitation + "]"
      }
    case ("GET", "/repos/Example/Work/interaction-limits/pulls/creation-cap"):
      precondition(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2026-03-10")
      code = auth == "Bearer gho_admin" ? 200 : 403
      body = #"{"enabled":false}"#
    case ("PUT", "/repos/Example/Work/collaborators/octocat"):
      precondition(!sent && !accepted && request.value(forHTTPHeaderField: "Content-Length") == "0")
      writes.append(method)
      sent = true
      body = invitation
      code = 201
    case ("DELETE", "/repos/Example/Work/invitations/47"):
      precondition(sent && !accepted)
      writes.append(method)
      sent = false
      code = 204
    default: fatalError("Unexpected collaborator request")
    }
    return (Data(body.utf8), HTTPURLResponse(
      url: url, statusCode: code, httpVersion: nil, headerFields: headers)!)
  }
}

@main @MainActor struct RepositorySyncTests {
  static func setLogin(_ store: Store, user: GitHubMember, token: String) throws {
    try store.memberService.browserSecrets.write(token, for: String(user.id))
    store.profile.browserAccount = user
    store.profile.browserRepositoryAccess = true
    store.profile.browserCollaborationAccess = true
    store.profile.oauthOnly = true
    store.profile.pendingLoginUpgrade = nil
    try store.profile.save(to: store.root)
  }

  static func checkInvitations(_ root: URL, address: String) async throws {
    let keys = TestSecrets()
    let server = InvitationServer()
    let service = MemberService(browserSecrets: keys, secrets: RepositoryKeys(), invitationSecrets: RepositoryKeys()) { await server.serve($0) }
    let store = Store(root: root.appendingPathComponent("invites"), memberService: service)
    precondition(store.setRepository((address, false)))
    let repo = try GitHubRepository(address)
    let token = "gho_admin"
    let original = try store.query("repos")
    try setLogin(store, user: GitHubMember(id: 10137, login: "editor"), token: token)
    try await store.refreshMembers(usingBrowserAuthorization: true)
    precondition(store.profile.directory?.roles == ["10137": "admin", "9919": "push"])
    func fails(_ text: String, _ work: () async throws -> Void) async {
      do { try await work(); fatalError("Expected invitation failure") }
      catch { precondition(error.localizedDescription.contains(text)) }
    }
    for invalid in ["@../user", "name?value", "a b", "github_pat_secret", ""] {
      await fails("用户名") { _ = try await service.lookup(invalid, token: .direct(token)) }
    }
    await fails("找不到") { _ = try await service.lookup("missing", token: .direct(token)) }
    await fails("管理权限") { _ = try await service.pending(repo, token: .direct("gho_read")) }
    let user = try await service.lookup(" @octocat ", token: .direct(token))
    precondition(user.id == 583231 && user.label == "@octocat")
    await fails("账号已变更") {
      _ = try await store.manageInvitation(.send(GitHubMember(id: 4, login: user.login)), for: repo)
    }
    let sent = try await store.manageInvitation(.send(user), for: repo)
    precondition(sent.contains("等待"))
    let pending = try await service.pending(repo, token: .direct(token))
    precondition(pending.map(\.id) == [31, 47] && pending[1].invitee == user)
    await fails("待接受") { _ = try await store.manageInvitation(.send(user), for: repo) }
    try await store.refreshMembers()
    precondition(store.profile.directory?.members.contains(user) == false)
    let cached = try String(contentsOf: store.root.appendingPathComponent("collaboration.json"), encoding: .utf8)
    precondition(!cached.contains("octocat") && !cached.contains(token))
    _ = try await store.manageInvitation(.cancel(pending[1]), for: repo)
    let left = try await service.pending(repo, token: .direct(token))
    precondition(left.map(\.id) == [31])
    await fails("失效") { _ = try await store.manageInvitation(.cancel(pending[1]), for: repo) }
    _ = try await store.manageInvitation(.send(user), for: repo)
    await server.accept()
    await fails("已经是") { _ = try await store.manageInvitation(.send(user), for: repo) }
    await fails("失效") { _ = try await store.manageInvitation(.cancel(pending[1]), for: repo) }
    try await store.refreshMembers()
    precondition(store.profile.directory?.members.contains(user) == true)
    let after = try store.query("repos")
    precondition(after == original)
    store.draft = "确认交付 明天"
    store.draftAssignees = [user]
    store.add()
    precondition(store.workspace!.branch.tasks.first?.assignees == [user])
    let tasks = try store.query("repos")
    precondition(!tasks.contains(token) && !tasks.contains("reviewer") && !tasks.contains("role_name"))
    precondition(store.setRepository(("Example/Another", false)))
    await fails("验证") { _ = try await store.manageInvitation(.send(user), for: repo) }
    let writes = await server.writes
    precondition(writes == ["PUT", "DELETE", "PUT"])
    print("Invitation lookup, role mapping, paging, stale actions, cancellation and accepted assignees passed")
  }

  static func checkTokenLinks() throws {
    let repo = try GitHubRepository("git@github.com:Example-Team/Work.board.git")
    func query(_ kind: CollaborationTokenKind, _ path: String) -> [String: String] {
      let page = URLComponents(url: kind.creationURL(for: repo), resolvingAgainstBaseURL: false)!
      precondition(page.scheme == "https" && page.host == "github.com" && page.path == path)
      precondition(page.user == nil && page.password == nil && page.port == nil && page.fragment == nil)
      return Dictionary(uniqueKeysWithValues: page.queryItems!.map { ($0.name, $0.value!) })
    }
    precondition(query(.fineGrained, "/settings/personal-access-tokens/new") == [
      "target_name": "Example-Team", "metadata": "read", "expires_in": "30",
      "name": "Daypick Work.board", "description": "Daypick collaborators for Example-Team/Work.board"
    ])
    precondition(query(.classic, "/settings/tokens/new") == [
      "scopes": "repo,read:org", "description": "Daypick collaborators"
    ])
    let long = try GitHubRepository("Team/" + String(repeating: "a", count: 100))
    let page = URLComponents(url: CollaborationTokenKind.fineGrained.creationURL(for: long), resolvingAgainstBaseURL: false)!
    precondition(page.queryItems?.first { $0.name == "name" }?.value?.count == 40)
    precondition(CollaborationTokenKind.fineGrained.settingsURL.absoluteString
      == "https://github.com/settings/personal-access-tokens")
    precondition(CollaborationTokenKind.classic.settingsURL.absoluteString == "https://github.com/settings/tokens")
    print("GitHub collaboration token links and permission presets passed")
  }

  static func checkSavedRepositoryTokens() async throws {
    let browser = RepositoryKeys(), repository = RepositoryKeys()
    let service = MemberService(browserSecrets: browser, secrets: repository, invitationSecrets: RepositoryKeys()) { _ in
      fatalError("Local token status must never request GitHub")
    }
    let first = try GitHubRepository("Example/First"), second = try GitHubRepository("Example/Second")
    for pat in ["ghp_fixture", "github_pat_fixture"] {
      do {
        _ = try await service.viewer(token: .direct(pat))
        fatalError("PAT passed validation")
      } catch is MemberService.InvalidCredential {}
    }
    browser.write("gho_fixture", for: "42")
    let browserOnly = try await service.savedRepositoryToken(for: first)
    precondition(browserOnly == nil)
    repository.write("github_pat_fixture", for: first.path)
    repository.write("ghp_fixture", for: second.path)
    let fine = try await service.savedRepositoryToken(for: first)
    let classic = try await service.savedRepositoryToken(for: second)
    precondition(fine == .fineGrained && classic == .classic)

    repository.remove(first.path)
    repository.write("gho_manually_entered_fixture", for: second.path)
    let removed = try await service.savedRepositoryToken(for: first)
    let manuallyEnteredOAuth = try await service.savedRepositoryToken(for: second)
    precondition(removed == nil && manuallyEnteredOAuth == nil && browser.read("42") == "gho_fixture")
    print("Repository token status separates saved PATs from GitHub sign-in and scopes them by repository")
  }

  static func checkAssigneeChoices() {
    let viewer = GitHubMember(id: 10, login: "editor")
    let renamed = GitHubMember(id: 10, login: "new-login")
    let other = GitHubMember(id: 20, login: "editor")
    let former = GitHubMember(id: 30, login: "former")
    var directory = MemberDirectory(path: "Example/Work", viewer: viewer, members: [other, renamed], fetched: Date())
    var selected = [former, viewer]
    func rows(_ search: String, name: String = "Bruce") -> [AssigneeChoice] {
      AssigneeChoice.rows(directory: directory, names: [String(directory.viewer.id): name], selection: selected, search: search)
    }
    precondition(rows("").map(\.label) == ["@former", "@editor", "Bruce"])
    precondition(rows(" bruCE ").map(\.id) == [10] && rows("@new-login").map(\.id) == [10])
    precondition(rows("editor").map(\.id) == [20])
    precondition(rows("@new-login").first?.label == "Bruce")
    let both = AssigneeChoice.rows(directory: directory, names: ["10": "小周", "20": "小周"],
      selection: selected, search: "小周")
    precondition(both.map(\.label) == ["小周", "小周"] && both.map(\.id) == [20, 10])
    var chosen = [GitHubMember]()
    both[1].toggle(in: &chosen)
    precondition(chosen == [renamed])
    precondition(other.displayName(using: ["20": "bad\nname"]) == "@editor")
    precondition(rows("", name: "  ").last?.label == "@new-login")
    precondition(selected == [former, viewer])
    let unavailable = rows("former")[0]
    precondition(!unavailable.available)
    rows("Bruce")[0].toggle(in: &selected)
    precondition(selected == [former])
    rows("Bruce")[0].toggle(in: &selected)
    precondition(selected == [former, renamed])
    unavailable.toggle(in: &selected)
    unavailable.toggle(in: &selected)
    precondition(selected == [renamed])
    directory = MemberDirectory(path: "Other/Work", viewer: other, members: [other, renamed], fetched: Date())
    precondition(rows("Bruce").map(\.id) == [20] && rows("new-login").first?.label == "@new-login")
    let offline = AssigneeChoice.rows(directory: nil, names: [:], selection: selected, search: "")
    precondition(offline.count == 1 && offline[0].label == "@new-login" && !offline[0].available)
    print("Assignee display names, search, identity changes and historical assignments passed")
  }

  static func checkPeople(_ root: URL, address: String) async throws {
    struct Event: Decodable {
      let author: ChangeAuthor?
      let task: Item?
    }
    let keys = TestSecrets(), passwords = TestSecrets()
    let viewer = GitHubMember(id: 10, login: "editor")
    let recipient = GitHubMember(id: 20, login: "assignee")
    let folder = root.appendingPathComponent("collaborators")
    let service = MemberService(browserSecrets: keys, secrets: RepositoryKeys(), invitationSecrets: RepositoryKeys()) { request in
      let url = request.url!
      precondition(url.host == "api.github.com" && url.scheme == "https")
      precondition(request.httpMethod == "GET" && request.httpBody == nil)
      let auth = request.value(forHTTPHeaderField: "Authorization")
      var headers = [String: String]()
      var status = 200
      let body: String
      if auth == "Bearer gho_invalid" {
        status = 401
        body = "{}"
      } else if url.path == "/user" {
        body = #"{"login":"editor","id":10,"ignored":"hidden"}"#
      } else {
        precondition(url.path == "/repos/Example/Work/collaborators")
        switch auth {
        case "Bearer gho_denied":
          status = 403
          body = "{}"
        case "Bearer gho_changed":
          body = #"[{"id":10,"login":"editor"}]"#
        default:
          precondition(auth == "Bearer gho_example")
          if url.query == "per_page=100&page=1" {
            headers["Link"] = #"<https://api.github.com/repos/Example/Work/collaborators?per_page=100&page=2>; rel="next""#
            body = #"[{"id":10,"login":"editor"},{"id":30,"login":"other-user"}]"#
          } else {
            precondition(url.query == "per_page=100&page=2")
            body = #"[{"id":10,"login":"editor"},{"id":20,"login":"assignee"}]"#
          }
        }
      }
      return (Data(body.utf8), HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
    func device() -> Store {
      Store(root: folder, syncService: SyncService(secrets: passwords), memberService: service)
    }
    let store = device()
    precondition(store.setRepository((address, false)))
    try store.setRepositoryName("本地编辑", for: address)
    let token = "gho_example"
    try setLogin(store, user: viewer, token: token)
    try await store.refreshMembers(usingBrowserAuthorization: true)
    precondition(store.profile.directory?.viewer == viewer)
    precondition(store.profile.directory?.members.map(\.id) == [20, 10, 30])
    for bad in ["gho_invalid", "gho_denied", "workspace-password", "ghp_legacy", "github_pat_legacy"] {
      do {
        _ = try await service.load(try GitHubRepository(address), token: .direct(bad))
        fatalError("Invalid credentials were accepted")
      } catch {
        precondition(!error.localizedDescription.contains(bad))
        precondition((error is MemberService.InvalidCredential) == (bad != "gho_denied"))
      }
      precondition(keys.read(address) == token && store.profile.directory?.viewer == viewer)
    }
    keys.write("gho_invalid", for: address)
    do {
      try await store.refreshMembers()
      fatalError("Rejected saved token incorrectly authorized the repository")
    } catch is MemberService.InvalidCredential {
      precondition(store.profile.directory?.viewer == viewer && keys.read(address) == "gho_invalid")
    }
    keys.write(token, for: address)
    try await store.refreshMembers()
    precondition(passwords.readCount == 0)
    store.draft = "指派任务"
    store.draftAssignee = recipient
    store.add(in: 1)
    precondition(store.draftAssignee == recipient && store.error != nil)
    store.error = nil
    store.deadline = Date()
    store.add(in: 1)
    precondition(!store.hasTaskDraft && store.error == nil)
    var task = store.workspace!.branch.tasks[0]
    precondition(task.title == "指派任务" && task.assignee == recipient && task.status == 1)
    let first = try store.read("history", as: [Event].self)
    precondition(first[0].author?.github == viewer && first[0].task?.assignee == recipient)
    precondition(store.saveTask(task))
    let unchanged = try store.read("history", as: [Event].self)
    precondition(unchanged.count == first.count)
    let raw = try store.query("repos")
    precondition(!raw.contains("other-user") && !raw.contains("hidden") && !raw.contains("本地编辑"))
    for file in ["workspace.json", "collaboration.json"] {
      let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
      precondition(!text.contains("github_pat_") && !text.contains("gho_"))
    }
    let reads = keys.readCount
    let reopened = device()
    precondition(reopened.profile.directory?.viewer == viewer && keys.readCount == reads)
    precondition(reopened.workspace?.branch.tasks.first?.assignee == recipient)
    precondition(reopened.profile.localAuthor == ChangeAuthor(github: viewer, localName: nil))
    try reopened.setRepositoryName("Bruce", for: address)
    let cached = device().profile
    let choices = AssigneeChoice.rows(directory: cached.directory, names: cached.displayNames(for: reopened.sync.repository),
      selection: [recipient], search: "Bruce")
    precondition(choices.count == 1 && choices[0].label == "Bruce" && choices[0].member == viewer)
    let unchangedTasks = try reopened.query("repos")
    precondition(unchangedTasks == raw && cached.repositoryAuthor(for: reopened.sync) == ChangeAuthor(github: viewer, localName: nil))
    // Repository aliases never replace the signed-in handle on personal stories.
    precondition(reopened.profile.displayName(viewer, for: nil) == viewer.label)
    precondition(reopened.profile.repositoryName(for: reopened.sync.repository) == "Bruce")
    try reopened.setRepositoryName("本地编辑", for: address)
    reopened.draft = "失效的指派"
    reopened.deadline = Date()
    reopened.draftAssignee = recipient
    keys.write("gho_changed", for: "10")
    try await reopened.refreshMembers()
    reopened.add()
    precondition(reopened.error != nil && reopened.draftAssignee == recipient)
    let after = try reopened.query("repos")
    precondition(after == raw)
    reopened.error = nil
    task.title = "保留历史负责人"
    precondition(reopened.saveTask(task))
    task.assignee = viewer
    precondition(reopened.saveTask(task))
    task.assignee = recipient
    precondition(!reopened.saveTask(task))
    try reopened.clearMembers()
    precondition(keys.read("10") == "gho_changed" && reopened.profile.directory == nil && reopened.profile.pausedCollaboration?["example/work"] == 10)
    task.assignee = nil
    precondition(reopened.saveTask(task))
    let events = try reopened.read("history", as: [Event].self)
    precondition(events.count == first.count + 3 && events[0].author?.localName == "本地编辑")
    precondition(events[0].task?.assignee == nil && events[1].task?.assignee == viewer)
    precondition(events[3].task?.assignee == recipient && events[3].author?.github == viewer)
    precondition(device().profile.directory == nil)
    keys.write(token, for: "10")
    try await reopened.refreshMembers(usingBrowserAuthorization: true)
    let selection = reopened.workspace!.selection
    reopened.editInspector(task.id, owner: selection, \.assignees, to: [viewer])
    precondition(reopened.workspace!.branch.tasks[0].assignees == [viewer])
    reopened.editInspector(task.id, owner: selection, \.assignees, to: [recipient, viewer])
    precondition(reopened.workspace!.branch.tasks[0].assignees == [recipient, viewer])
    let reassigned = try reopened.read("history", as: [Event].self)
    precondition(reassigned.count == events.count + 2)
    precondition(reassigned[0].author?.github == viewer && reassigned[0].task?.assignees == [recipient, viewer])
    reopened.editInspector(task.id, owner: selection, \.notes, to: "保留全部负责人")
    precondition(reopened.flushInspector())
    precondition(device().workspace!.branch.tasks[0].assignees == [recipient, viewer])
    reopened.editInspector(task.id, owner: selection, \.assignees, to: [])
    precondition(device().workspace!.branch.tasks[0].assignees == [])
    precondition(reopened.setRepository(("git@github.com:Example/Other.git", false)))
    precondition(reopened.profile.directory == nil && keys.read("10") == token && reopened.profile.members(for: reopened.sync) == nil)
    precondition(device().profile.directory == nil && passwords.readCount == 0)
    let group = Store(root: folder.appendingPathComponent("team"),
      memberService: service)
    precondition(group.setRepository((address, false)))
    try setLogin(group, user: viewer, token: token)
    try await group.refreshMembers(usingBrowserAuthorization: true)
    let outsider = GitHubMember(id: 100, login: "not-on-roster")
    group.draft = "协作交付 明天 10:30"
    group.draftAssignees = [recipient, outsider]
    let original = try group.query("repos")
    group.add()
    let rejected = try group.query("repos")
    precondition(group.error != nil && rejected == original && group.draftAssignees.count == 2)
    group.error = nil
    group.draftAssignees = [viewer, recipient]
    group.add(in: 2)
    precondition(!group.hasTaskDraft && group.draftAssignees.isEmpty)
    let assigned = group.workspace!.branch.tasks[0]
    precondition(assigned.status == 2 && assigned.assignees == [viewer, recipient])
    let loaded = Store(root: group.root, memberService: service)
    var copied = loaded.workspace!.branch.tasks[0]
    precondition(copied.assignees == [viewer, recipient])
    keys.write("gho_changed", for: "10")
    try await loaded.refreshMembers()
    copied.notes = "仅修改备注"
    precondition(loaded.saveTask(copied))
    copied.assignees = [viewer]
    precondition(loaded.saveTask(copied))
    copied.assignees = [viewer, recipient]
    precondition(!loaded.saveTask(copied))
    copied.assignees = []
    precondition(loaded.saveTask(copied))
    let history = try loaded.read("history", as: [Event].self)
    precondition(history[0].task?.assignees == [] && history[1].task?.assignees == [viewer])
    precondition(history[2].task?.assignees == [viewer, recipient])
    precondition(history[3].task?.assignees == [viewer, recipient])
    precondition(history[3].author?.github == viewer)
    precondition(loaded.change("project", ["name": "仅本人可见"]))
    loaded.draft = "本机任务 明天"
    loaded.draftAssignees = [viewer]
    loaded.add()
    precondition(loaded.error != nil && loaded.workspace!.branch.tasks.isEmpty)
    loaded.error = nil
    loaded.draftAssignees = []
    loaded.add()
    let personalHistory = try loaded.read("history", as: [Event].self)
    precondition(loaded.error == nil && personalHistory.first?.author == ChangeAuthor(github: viewer, localName: nil))
    let legacyData = Data(#"{"localName":"Retired name","browserAccount":{"id":10,"login":"editor"},"repositoryNames":{"example/work":"Bruce"}}"#.utf8)
    var legacy = try JSONDecoder().decode(CollaborationProfile.self, from: legacyData)
    precondition(legacy.localAuthor?.github == viewer && legacy.displayName(viewer, for: nil) == "@editor")
    precondition(legacy.repositoryName(for: group.sync.repository) == "Bruce")
    let migrated = try JSONEncoder().encode(legacy)
    precondition(!String(decoding: migrated, as: UTF8.self).contains("Retired name"))
    legacy.browserAccount = nil
    legacy.invitationAccount = viewer
    precondition(legacy.localAuthor == nil)
    loaded.profile.browserAccount = nil
    loaded.draft = "退出后新增 明天"
    loaded.add()
    let unsigned = try loaded.read("history", as: [Event].self)
    precondition(loaded.error == nil && unsigned.count == personalHistory.count + 1)
    precondition(unsigned[0].author == nil && unsigned[1].author?.github == viewer)
    let persisted = Store(root: loaded.root, memberService: service)
    let stored = try persisted.read("history", as: [Event].self)
    precondition(stored[0].author == nil && stored[1].author?.github == viewer)
    print("Multiple assignees, membership checks, history, clearing and reopening passed")
    print("Participant paging, identity, key isolation, offline assignment and attribution passed")
  }

  static func wait(_ label: String, until condition: () -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: .seconds(18))
    while !condition() {
      guard ContinuousClock.now < end else { throw Issue("Timeout: \(label)") }
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  static func checkStoryIsolation(_ root: URL) async throws {
    let address = "git@github.com:Example/Team.git"
    let pass = UUID().uuidString
    let remote = root.appendingPathComponent("team.git")
    let keys = TestSecrets()
    func device(_ name: String) -> Store {
      let service = SyncService(secrets: name == "guest" ? keys : TestSecrets()) { folder, input in
        precondition(input == address)
        return try GitStore(folder: folder.appendingPathComponent("cache"), remote: remote.path)
      }
      return Store(root: root.appendingPathComponent(name), syncService: service)
    }
    func create(_ store: Store, _ title: String) -> String {
      precondition(store.change("project", ["name": title]))
      return store.workspace!.space.storyID
    }
    func task(_ store: Store, _ title: String) {
      precondition(store.change("new", ["name": title, "day": "2026-12-16", "due": 900]))
    }
    let owner = device("owner")
    let teamID = create(owner, "团队项目")
    task(owner, "已发布的任务")
    _ = create(owner, "owner-private")
    task(owner, "owner-private-note")
    try await owner.enableSync(SyncInfo(address: address, needsPull: false, storyIDs: [teamID]),
      password: pass)
    try await owner.submitChanges()
    func snapshot() throws -> RemoteVersion {
      let saved = try owner.syncService.load(root: owner.root, address: address, password: pass)
      let lines = try JSONDecoder().decode([Space].self, from: Data(saved.content.utf8))
      precondition(Set(lines.map(\.storyID)) == [teamID])
      precondition(!saved.content.contains("private") && !saved.content.contains("storyIDs"))
      return saved
    }
    let initial = try snapshot()
    precondition(owner.sync.otherOwner(of: teamID, viewer: nil) == nil)
    precondition(!initial.content.contains("publishedHere"))
    let guest = device("guest")
    // Same display name as the remote, different identity.
    let preexisting = create(guest, "团队项目")
    task(guest, "private-before-joining")
    let joining = SyncInfo(address: address, needsPull: true)
    try await guest.enableSync(joining, password: pass, accepting: initial)
    precondition(guest.workspace!.space.id == preexisting && !guest.workspace!.sharingCurrentStory)
    precondition(guest.workspace!.branch.tasks.first?.title == "private-before-joining")
    precondition(guest.workspace!.sharedStories.map(\.id) == [teamID])
    precondition(guest.sync.otherOwner(of: teamID, viewer: guest.verifiedViewer)?.owner == "Example")
    precondition(guest.sync.otherOwner(of: preexisting, viewer: guest.verifiedViewer) == nil)
    let personal = create(guest, "private-after-joining")
    precondition(guest.change("newLine", ["space": personal, "name": "private-line"]))
    precondition(guest.change("branch", ["name": "private-branch"]))
    task(guest, "private-deleted")
    precondition(guest.change("remove", ["id": guest.workspace!.branch.tasks.first!.id]))
    task(guest, "private-remaining")
    let selection = guest.workspace!.selection
    precondition(!guest.hasLocalChanges && !guest.hasSyncUpdate)
    let sent = try await guest.submitChanges()
    let unchanged = try snapshot()
    precondition(!sent && unchanged.head == initial.head)
    owner.select(teamID)
    task(owner, "远端变动")
    try await owner.submitChanges()
    let incoming = try await guest.previewUpdate(guest.sync)!
    precondition(guest.mergeReview == nil)
    try await guest.enableSync(guest.sync, password: "", accepting: incoming)
    precondition(guest.workspace!.selection == selection && !guest.hasLocalChanges)
    precondition(guest.workspace!.branch.tasks.first?.title == "private-remaining")
    guest.draft = "private-draft"
    guest.draftPriority = 0
    guest.select(teamID)
    precondition(!guest.hasTaskDraft && guest.workspace!.sharingCurrentStory)
    precondition(guest.change("newLine", ["space": teamID, "name": "第二条共享主线"]))
    precondition(guest.change("branch", ["name": "共享支线"]))
    task(guest, "来自协作者")
    task(owner, "并发变更")
    try await owner.submitChanges()
    let update = try await guest.previewUpdate(guest.sync)!
    let review = guest.mergeReview!.result.content
    precondition(review.contains("来自协作者") && review.contains("并发变更") && !review.contains("private"))
    guest.select(personal)
    precondition(guest.draft == "private-draft" && guest.draftPriority == 0)
    task(guest, "private-after-preview")
    try await guest.submitChanges(replacing: update.head)
    let merged = try snapshot()
    precondition(merged.content.contains("来自协作者") && merged.content.contains("并发变更"))
    precondition(!guest.hasLocalChanges && guest.workspace!.space.id == personal)
    let fullBackup = try guest.query("repos")
    for marker in ["private-before-joining", "private-after-preview", "private-deleted", "private-remaining"] {
      precondition(fullBackup.contains(marker))
    }
    let reopened = device("guest")
    precondition(!reopened.hasLocalChanges && reopened.sync.storyIDs == [teamID])
    // Simulate an old connection with unsubmitted personal work and a saved base.
    var legacy = reopened.sync
    legacy.storyIDs = nil
    precondition(reopened.change("sync", ["sync": legacy.dictionary]))
    task(reopened, "private-before-migration")
    do {
      try await reopened.submitChanges()
      fatalError("Uploaded before verifying the legacy scope")
    } catch { precondition(error.localizedDescription.contains("共享范围")) }
    try await reopened.restoreScope()
    precondition(!reopened.hasLocalChanges && reopened.sync.storyIDs == [teamID])
    reopened.select(teamID)
    task(reopened, "恢复后共享修改")
    try await reopened.submitChanges()
    let migrated = try snapshot()
    precondition(migrated.content.contains("恢复后共享修改"))
    precondition(!reopened.change("deleteSpace", ["space": teamID]))
    let restored = await reopened.restoreBackup(fullBackup)
    precondition(restored && reopened.sync.address == nil && keys.read(address) == nil)
    reopened.select(teamID)
    task(reopened, "private-offline-copy")
    reopened.draft = "private-on-rejoin"
    try await reopened.enableSync(joining, password: pass, accepting: migrated)
    let protected = try reopened.query("repos")
    precondition(protected.contains("private-offline-copy") && !reopened.hasLocalChanges)
    precondition(!reopened.workspace!.sharingCurrentStory)
    precondition(reopened.draft == "private-on-rejoin")
    reopened.select(teamID)
    precondition(!reopened.hasTaskDraft)
    task(reopened, "重新加入")
    try await reopened.submitChanges()
    let rejoined = try snapshot()
    precondition(rejoined.content.contains("重新加入"))
    print("Verified story isolation in decrypted Git snapshots, pull, merge, drafts, migration and rejoin")
  }

  static func checkStoryOwnership(_ client: Store, version: RemoteVersion) async throws {
    let shared = client.workspace!.sharedStories
    precondition(shared.count >= 2)
    let target = shared[1].id
    let owner = GitHubMember(id: 10, login: "example")
    let guest = GitHubMember(id: 20, login: "another")
    func signIn(_ viewer: GitHubMember, repo: String = "Example/Work") {
      client.profile.directory = MemberDirectory(path: repo, viewer: viewer, members: [owner, guest],
        fetched: Date(), roles: [String(viewer.id): "admin"])
    }
    func remove() -> Bool { client.change("deleteSpace", ["space": target], undo: "删除故事") }
    let repo = client.sync.repository!
    precondition(ownerAvatar(client, target) == repo)
    precondition(!remove())
    signIn(owner, repo: "Example/Other")
    precondition(client.verifiedViewer == nil && !remove())
    signIn(guest)
    precondition(client.change("project", ["name": "私人故事"]))
    let personal = client.workspace!.space.storyID
    precondition(ownerAvatar(client, personal) == nil)
    precondition(ownerAvatar(client, target) == repo)
    let before = try Data(contentsOf: client.file)
    precondition(!remove() && client.error?.contains("仓库所有者") == true)
    let after = try Data(contentsOf: client.file)
    precondition(before == after && !client.hasLocalChanges)
    precondition(client.change("deleteSpace", ["space": personal]))
    client.error = nil
    signIn(owner)
    precondition(ownerAvatar(client, target) == nil)
    precondition(remove() && client.hasLocalChanges)
    // Losing ownership must invalidate a deletion queued by the previous account.
    signIn(guest)
    do {
      try await client.submitChanges()
      fatalError("Guest published an earlier owner's deletion")
    } catch { precondition(error.localizedDescription.contains("仓库所有者")) }
    let git = try client.syncService.open(client.root, client.sync.address!)
    let head = try git.remoteHead()
    precondition(head == version.head)
    client.undo()
    precondition(!client.hasLocalChanges && client.workspace!.sharedStories.count == shared.count)
    signIn(owner)
    precondition(client.change("renameSpace", ["space": target, "name": "queued-owner-rename"]))
    signIn(guest)
    do {
      try await client.submitChanges()
      fatalError("Guest published an earlier owner's rename")
    } catch { precondition(error.localizedDescription.contains("修改共享故事的名称")) }
    let afterRename = try git.remoteHead()
    precondition(afterRename == version.head)
    print("Owner avatar, local deletion, guest denial, account switch and remote deletion protection passed")
  }

  static func ownerAvatar(_ store: Store, _ id: String) -> GitHubRepository? {
    store.sync.otherOwner(of: id, viewer: store.verifiedViewer)
  }

  static func checkLeaving(_ root: URL) async throws {
    let pass = UUID().uuidString, address = "git@github.com:Example/Leave.git"
    let remote = root.appendingPathComponent("leave.git"), keys = TestSecrets()
    func device(_ name: String) -> Store {
      let service = SyncService(secrets: name == "leaving" ? keys : TestSecrets()) { folder, input in
        precondition(input == address)
        return try GitStore(folder: folder.appendingPathComponent("cache"), remote: remote.path)
      }
      return Store(root: root.appendingPathComponent(name), syncService: service)
    }
    func task(_ store: Store, _ title: String) {
      precondition(store.change("new", ["name": title, "day": "2026-12-16", "due": 950]))
    }
    let host = device("hosting")
    precondition(host.change("project", ["name": "Keep when leaving"]))
    let initial = host.workspace!.stories.map(\.id)
    let left = initial[0], kept = initial[1]
    precondition(host.change("newLine", ["space": left, "name": "第二主线"]))
    task(host, "owner-only-history")
    try await host.enableSync(SyncInfo(address: address, needsPull: false, storyIDs: [left, kept]),
      password: pass)
    let owner = GitHubMember(id: 105, login: "example")
    host.profile.directory = MemberDirectory(path: "Example/Leave", viewer: owner, members: [owner],
      fetched: Date())
    precondition(host.verifiedViewer?.id == owner.id)
    try await host.submitChanges()
    func snapshot() throws -> RemoteVersion {
      try host.syncService.load(root: host.root, address: address, password: pass)
    }
    func rows(_ version: RemoteVersion) throws -> NSArray {
      let all = try JSONSerialization.jsonObject(with: Data(version.content.utf8)) as! [[String: Any]]
      return all.filter { (($0["spaceId"] ?? $0["id"]) as? String) == left } as NSArray
    }
    let first = try snapshot(), guest = device("leaving")
    let joining = SyncInfo(address: address, needsPull: true)
    try await guest.enableSync(joining, password: pass, accepting: first)
    guest.select(kept)
    let prior = try Data(contentsOf: guest.file)
    precondition(!guest.change("renameSpace", ["space": left, "name": "guest-rename"]))
    let same = try Data(contentsOf: guest.file)
    precondition(same == prior && !guest.hasLocalChanges)
    guest.error = nil
    guest.select(left)
    task(guest, "never-publish-this")
    try await guest.leaveStory(left)
    let after = try snapshot()
    precondition(after.head == first.head && after.content == first.content)
    precondition(guest.workspace!.space.storyID == kept && !guest.hasLocalChanges)
    precondition(!guest.workspace!.repos.contains { $0.storyID == left })
    let backups = try FileManager.default.contentsOfDirectory(
      at: guest.root.appendingPathComponent("Backups"), includingPropertiesForKeys: nil)
    let protected = try backups.map { try Vault.open(Data(contentsOf: $0), password: pass) }
    precondition(protected.contains { $0.contains("never-publish-this") })

    let restarted = device("leaving")
    precondition(restarted.workspace!.stories.map(\.id) == [kept] && !restarted.hasLocalChanges)
    let noop = try await restarted.submitChanges()
    precondition(!noop)
    task(restarted, "visible-edit")
    try await restarted.submitChanges()
    let published = try snapshot(), original = try rows(first)
    let sent = try rows(published)
    precondition(original.count == 2 && original == sent && published.content.contains("visible-edit"))
    precondition(!published.content.contains("never-publish-this") && !published.content.contains("leftStoryIDs"))

    // Simultaneous changes on the two devices must keep the owner's latest version intact.
    let pull = try await host.previewUpdate(host.sync)!
    try await host.enableSync(host.sync, password: "", accepting: pull)
    precondition(host.change("renameSpace", ["space": left, "name": "owner-new-name"]))
    host.select(left)
    task(host, "owner-after-exit")
    try await host.submitChanges()
    let beforeMerge = try snapshot()
    task(restarted, "concurrent-visible-edit")
    let merging = try await restarted.previewUpdate(restarted.sync)!
    try await restarted.submitChanges(replacing: merging.head)
    let merged = try snapshot(), old = try rows(beforeMerge)
    let updated = try rows(merged)
    precondition(old == updated && merged.content.contains("owner-after-exit"))
    precondition(merged.content.contains("concurrent-visible-edit") && !restarted.hasLocalChanges)
    precondition(restarted.workspace!.stories.map(\.id) == [kept])

    try await restarted.leaveStory(kept)
    precondition(restarted.sync.paused && !restarted.hasLocalChanges && !restarted.hasSyncUpdate)
    precondition(restarted.workspace!.stories.count == 1 && !restarted.workspace!.sharingCurrentStory)
    let localID = restarted.workspace!.space.storyID
    precondition(restarted.change("renameSpace", ["space": localID, "name": "个人计划"]))
    task(restarted, "personal-only")
    let final = try snapshot()
    precondition(final.head == merged.head && !restarted.hasLocalChanges)
    let paused = device("leaving")
    precondition(paused.sync.paused && paused.workspace!.space.name == "个人计划")
    do {
      try await paused.leaveStory(localID)
      fatalError("Left a personal story")
    } catch { precondition(error.localizedDescription.contains("只能退出")) }
    let other = device("other-guest")
    try await other.enableSync(joining, password: pass, accepting: final)
    precondition(other.workspace!.sharedStories.count == 2)
    precondition(other.workspace!.stories.contains { $0.id == left && $0.name == "owner-new-name" })
    // Leaving an unselected story must keep the personal selection and pending work elsewhere.
    other.select(kept)
    task(other, "pending-kept")
    precondition(other.change("project", ["name": "personal-stays-local"]))
    let selection = other.workspace!.selection
    try await other.leaveStory(left)
    precondition(other.workspace!.selection == selection && other.hasLocalChanges)
    try await other.submitChanges()
    let pending = try snapshot()
    let unchanged = try rows(pending)
    precondition(unchanged == updated && pending.content.contains("pending-kept"))
    precondition(!pending.content.contains("personal-stays-local") && !other.hasLocalChanges)

    // A plain pull that removes the last visible story must not restore an excluded story.
    let latest = try await host.previewUpdate(host.sync)!
    try await host.enableSync(host.sync, password: "", accepting: latest)
    precondition(host.change("deleteSpace", ["space": kept]))
    try await host.submitChanges()
    let removal = try await other.previewUpdate(other.sync)!
    try await other.enableSync(other.sync, password: "", accepting: removal)
    precondition(other.workspace!.selection == selection && other.sync.paused)
    precondition(other.workspace!.stories.count == 1 && !other.hasLocalChanges)
    print("Local leave, encrypted backup, restart, concurrent edits, other collaborators and last exit passed")
  }

  static func checkCombinedKeychain(_ root: URL) async throws {
    // No system keychain, Git or network access. Recreating the cache here
    // models a new process with a different executable but the same bundle ID.
    final class Items: KeychainItems, @unchecked Sendable {
      var protectedService: String?
      func deleteLegacy(service: String) throws {
        if service == protectedService { throw URLError(.noPermissionsToReadFile) }
        values = values.filter { $0.key.service != service }
      }
      var values = [KeychainItem: Data]()
      var prompts = [KeychainItem]()
      var silentWrites = 0
      var rejectRead = false, rejectWrite = false, rejectCleanup = false
      func data(_ key: KeychainItem, interactive: Bool) throws -> Data? {
        if interactive { prompts.append(key) }
        if rejectRead { throw URLError(.cancelled) }
        return values[key]
      }
      func store(_ data: Data, at key: KeychainItem, replacing: Bool, interactive: Bool) throws {
        if !interactive { silentWrites += 1 }
        guard !rejectWrite, replacing == (values[key] != nil) else { throw URLError(.cannotWriteToFile) }
        values[key] = data
      }
      func delete(_ key: KeychainItem, interactive: Bool) throws {
        if !interactive && rejectCleanup { throw URLError(.cancelled) }
        values[key] = nil
      }
    }
    let items = Items()
    let identifier = "isolated.test"
    let combined = KeychainItem(service: identifier + ".credentials", account: "Daypick")
    let address = "https://github.com/Example/One.git", other = "git@github.com:Example/Two.git"
    let user = GitHubMember(id: 17, login: "example")
    let folder = root.appendingPathComponent("combined-credentials")
    func client() -> Store {
      let vault = DaypickKeychain(items: items, identifier: identifier)
      func service(_ name: String, _ scope: SyncKeychain.Scope) -> SyncKeychain {
        SyncKeychain(service: identifier + name, scope: scope, keychain: vault)
      }
      let sync = SyncService(secrets: service(".sync", .repository)) { _, _ in fatalError("Unexpected Git") }
      let members = MemberService(browserSecrets: service(".github-oauth", .account),
        secrets: service(".github-members", .repository), invitationSecrets: service(".github-invitations", .account)) {
          _ in fatalError("Unexpected network")
        }
      return Store(root: folder, syncService: sync, memberService: members)
    }
    func check(_ actual: String?, _ expected: String?) {
      precondition(actual == expected)
    }
    let suite = "daypick-combined-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let seed = client()
    let first = seed.workspace!.space.id
    precondition(seed.change("project", ["name": "Other account"]))
    let second = seed.workspace!.space.id
    for info in [SyncInfo(address: address, storyIDs: [first]), SyncInfo(address: other, storyIDs: [second])] {
      precondition(seed.change("putConnection", ["sync": info.dictionary]))
    }
    seed.profile.browserAccount = user
    seed.profile.invitationAccount = user
    seed.profile.directory = MemberDirectory(path: "Example/One", viewer: user, members: [user], fetched: Date())
    try seed.profile.save(to: folder)
    let old = KeychainItem(service: identifier + ".sync", account: "example/one")
    items.values[old] = Data("old password".utf8)
    items.rejectWrite = true
    try check(seed.syncService.secrets.read(address), "old password")
    precondition(items.values[old] != nil && items.values[combined] == nil)
    items.rejectWrite = false
    items.prompts = []
    try check(seed.syncService.secrets.read(address, allowingInteraction: false), "old password")
    precondition(items.prompts.isEmpty && items.values[old] != nil && items.values[combined] == nil)
    try check(seed.syncService.secrets.read(address), "old password")
    precondition(items.values.count == 1 && items.values[old] == nil && items.values[combined] != nil)
    try seed.syncService.secrets.write("other password", for: other)
    try seed.memberService.secrets.write("member", for: "Example/One")
    try seed.memberService.browserSecrets.write("browser", for: "17")
    try seed.memberService.browserSecrets.write("other login", for: "19")
    try seed.memberService.invitationSecrets.write("invitation", for: "17")
    precondition(items.values.count == 1)
    items.prompts = []
    let rotating = client().memberService.browserSecrets
    let rotated = try rotating.replace("browser", with: "new", for: "17")
    let stale = try rotating.replace("browser", with: "stale", for: "17")
    precondition(rotated && !stale && items.silentWrites == 1 && items.prompts.isEmpty)
    try check(client().memberService.browserSecrets.read("17", allowingInteraction: false), "new")
    try rotating.write("browser", for: "17")
    let denied = client()
    items.prompts = []
    items.rejectRead = true
    await denied.prepareKeychain(for: "denied", defaults: defaults)
    await denied.prepareKeychain(for: "denied", defaults: defaults)
    precondition(items.prompts == [combined])
    items.rejectRead = false
    let store = client()
    items.prompts = []
    await store.prepareKeychain(for: "reinstalled", defaults: defaults)
    try check(store.syncService.secrets.read("git@github.com:EXAMPLE/One.git"), "old password")
    try check(store.syncService.secrets.read(other), "other password")
    try check(store.memberService.secrets.read("example/one"), "member")
    try check(store.memberService.browserSecrets.read("17"), "browser")
    try check(store.memberService.invitationSecrets.read("17"), "invitation")
    precondition(items.prompts == [combined])
    items.rejectWrite = true
    do {
      try store.syncService.secrets.write("cannot save", for: address)
      fatalError("Failed replacement reported success")
    } catch {}
    items.rejectWrite = false
    try check(store.syncService.secrets.read(address), "old password")
    try store.signOutAccount(store.accountSignOut!)
    let after = client()
    try check(after.syncService.secrets.read(other), "other password")
    try check(after.memberService.browserSecrets.read("19"), "other login")
    try check(after.memberService.browserSecrets.read("17"), nil)
    try check(after.memberService.invitationSecrets.read("17"), nil)
    try check(after.memberService.secrets.read(address), nil)
    try check(after.syncService.secrets.read(address), nil)
    precondition(after.connection(address) == nil && after.connection(other) != nil)
    try after.syncService.secrets.remove(other)
    try after.memberService.browserSecrets.remove("19")
    precondition(items.values.isEmpty)
    // A legacy entry left behind after cleanup denial cannot revive a cleared secret.
    items.values[old] = Data("retained".utf8)
    items.rejectCleanup = true
    let legacy = client()
    try check(legacy.syncService.secrets.read(address), "retained")
    precondition(items.values.count == 2)
    try legacy.syncService.secrets.remove(address)
    precondition(items.values.isEmpty)
    let invalid = Data("unrecognized format".utf8)
    items.values[combined] = invalid
    do {
      try client().memberService.browserSecrets.write("replacement", for: "17")
      fatalError("Corrupt archive overwritten")
    } catch is DaypickKeychain.Unavailable {}
    precondition(items.values[combined] == invalid)
    // Upgrade removes all GitHub services, including orphan legacy items,
    // without performing sign-out or touching local encryption passwords.
    items.values = [:]
    let upgrade = client()
    try upgrade.syncService.secrets.write("keep", for: other)
    try upgrade.memberService.browserSecrets.write("gho_example", for: "19")
    try upgrade.memberService.invitationSecrets.write("ghp_legacy", for: "17")
    try upgrade.memberService.secrets.write("github_pat_legacy", for: address)
    items.values[old] = Data("keep legacy password".utf8)
    let unrelated = KeychainItem(service: "other.github-oauth", account: "19")
    items.values[unrelated] = Data("not Daypick".utf8)
    let orphan = KeychainItem(service: identifier + ".github-members", account: "unknown/repo")
    items.values[orphan] = Data("orphan".utf8)
    let before = try upgrade.query("repos")
    upgrade.profile.browserAccount = user
    upgrade.profile.invitationAccount = user
    upgrade.profile.directory = MemberDirectory(path: "Example/Two", viewer: user, members: [user], fetched: Date())
    try upgrade.profile.save(to: folder)
    let vault = DaypickKeychain(items: items, identifier: identifier)
    items.rejectWrite = true
    do {
      try await upgrade.upgradeGitHubLogin(using: vault)
      fatalError("Failed cleanup should require retry")
    } catch {}
    precondition(upgrade.profile.oauthOnly != true && upgrade.inbox.viewer == nil)
    precondition(upgrade.requiresCredentialCleanup && upgrade.profile.pendingLoginUpgrade == true)
    do {
      try await upgrade.authorizeGitHub(GitHubOAuth(clientID: "Ov23li1234567890abcd",
        access: .collaboration, fetch: { _ in fatalError("Network before cleanup") })) { _ in
          fatalError("Device request before cleanup")
        }
      fatalError("Login succeeded after a failed keychain update")
    } catch {}
    items.prompts = []
    await upgrade.prepareKeychain(for: "local-only", defaults: defaults)
    precondition(items.prompts.isEmpty)
    items.rejectWrite = false
    try await upgrade.upgradeGitHubLogin(using: vault)
    precondition(!upgrade.requiresCredentialCleanup)
    let restarted = client()
    let afterUpgrade = try restarted.query("repos")
    precondition(afterUpgrade == before && restarted.profile.pendingLoginUpgrade == true)
    precondition(restarted.profile.browserAccount == nil && restarted.profile.directories.isEmpty)
    precondition(restarted.profile.accountID(for: restarted.connection(other)!) == user.id)
    precondition(items.values[orphan] == nil && items.values[unrelated] != nil && items.values[old] != nil)
    try check(restarted.syncService.secrets.read(other), "keep")
    try check(restarted.memberService.browserSecrets.read("19"), nil)
    try check(restarted.memberService.secrets.read(address), nil)
    try check(restarted.memberService.invitationSecrets.read("17"), nil)
    try setLogin(restarted, user: user, token: "gho_after_upgrade")
    try await restarted.upgradeGitHubLogin(using: vault)
    try check(client().memberService.browserSecrets.read("17"), "gho_after_upgrade")
    let protected = KeychainItem(service: identifier + ".github-oauth", account: "17")
    items.protectedService = protected.service
    items.values[protected] = Data("gho_stale".utf8)
    items.values[orphan] = Data("old".utf8)
    let partial = try vault.resetGitHubCredentials()
    precondition(partial.legacyRemovalFailed && partial.cleared && items.values[protected] != nil)
    precondition(items.values[orphan] == nil)
    try check(client().memberService.browserSecrets.read("17"), nil)
    try check(client().syncService.secrets.read(other), "keep")
    items.protectedService = nil
    let retried = try vault.resetGitHubCredentials()
    precondition(!retried.legacyRemovalFailed && !retried.cleared && items.values[protected] == nil)
    print("OAuth upgrade, scoped cleanup, password preservation and retry passed")
    print("One shared Keychain read, scoped sign-out, denial, migration and failure recovery passed")
  }

  static func checkKeychainPreparation(_ root: URL) async {
    final class Probe: SyncSecrets, @unchecked Sendable {
      let lock = NSLock()
      private var requests = [String]()
      var keys: [String] { lock.withLock { requests } }
      func read(_ key: String) throws -> String? { preconditionFailure("Missing interaction policy") }
      func read(_ key: String, allowingInteraction: Bool) throws -> String? {
        precondition(allowingInteraction)
        lock.withLock { requests.append(key) }
        if key.hasSuffix("One.git") { throw URLError(.cancelled) }
        return nil
      }
      func write(_ value: String, for key: String) { preconditionFailure("Unexpected write") }
      func remove(_ key: String) { preconditionFailure("Unexpected removal") }
    }
    let suite = "daypick-tests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let sync = Probe(), browser = Probe(), member = Probe(), invitation = Probe()
    func client() -> Store {
      Store(root: root.appendingPathComponent("keychain-preparation"),
        syncService: SyncService(secrets: sync) { _, _ in preconditionFailure("Unexpected Git") },
        memberService: MemberService(browserSecrets: browser, secrets: member, invitationSecrets: invitation) {
          _ in preconditionFailure("Unexpected network")
        })
    }
    let store = client()
    await store.prepareKeychain(for: "local", defaults: defaults)
    precondition([sync, browser, member, invitation].allSatisfy { $0.keys.isEmpty })
    let viewer = GitHubMember(id: 102, login: "tester")
    let one = "https://github.com/Example/One.git", two = "git@github.com:Example/Two.git"
    store.workspace?.otherSyncs = [SyncInfo(address: one), SyncInfo(address: two), SyncInfo(address: one)]
    store.profile.invitationAccount = GitHubMember(id: 103, login: "inactive")
    store.profile.browserAccount = viewer
    store.profile.directory = MemberDirectory(path: "Example/One", viewer: viewer, members: [viewer],
      fetched: Date(), usesBrowserAuthorization: true)
    store.profile.otherDirectories = ["Example/Two", "Example/Disconnected"].map {
      MemberDirectory(path: $0, viewer: viewer, members: [viewer], fetched: Date())
    }
    let first = Task { @MainActor in await store.prepareKeychain(for: "install-1", defaults: defaults) }
    await store.prepareKeychain(for: "install-1", defaults: defaults)
    await first.value
    let restarted = client()
    restarted.workspace = store.workspace
    restarted.profile = store.profile
    await restarted.prepareKeychain(for: "install-1", defaults: defaults)
    precondition(sync.keys == [one, two] && browser.keys == ["102"])
    precondition(member.keys.isEmpty && invitation.keys.isEmpty)
    await restarted.prepareKeychain(for: "install-2", defaults: defaults)
    precondition(sync.keys == [one, two, one, two] && browser.keys == ["102", "102"])
    precondition(member.keys.isEmpty && invitation.keys.isEmpty)
    let inviteOnly = client()
    inviteOnly.profile.invitationAccount = viewer
    await inviteOnly.prepareKeychain(for: "install-3", defaults: defaults)
    precondition(invitation.keys.isEmpty && inviteOnly.inbox.viewer == nil)
    print("Foreground keychain preparation, cancellation, account scope and reinstallation passed")
  }

  static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let remote = root.appendingPathComponent("sync.git")
    let address = "git@github.com:Example/Work.git"
    try await checkCombinedKeychain(root)
    await checkKeychainPreparation(root)
    try checkTokenLinks()
    try await checkSavedRepositoryTokens()
    checkAssigneeChoices()
    try await checkPeople(root, address: address)
    try await checkInvitations(root, address: address)
    try await checkInbox(root, address: address)
    try await checkInvitationJoin(root, address: address)
    try await checkBrowserLogin(root)
    try await checkRotation(root)
    try checkAccountSignOut(root)
    try await checkStoryUpdates(root)
    try await checkMultipleRepositories(root)
    try await checkRepositoryAssociationFlows(root)
    try await checkStoryIsolation(root)
    try await checkLeaving(root)
    let password = "test-only-\(UUID().uuidString)"
    let keysA = TestSecrets()
    let keysB = TestSecrets()
    func device(_ name: String, keys: TestSecrets, poll: Duration = .seconds(90)) -> Store {
      let service = SyncService(secrets: keys) { folder, input in
        precondition(input == address)
        return try GitStore(folder: folder.appendingPathComponent("cache"), remote: remote.path)
      }
      let store = Store(
        root: root.appendingPathComponent(name),
        syncService: service, poll: poll)
      precondition(store.workspace != nil)
      store.monitorRepository()
      return store
    }
    func add(_ store: Store, _ name: String) {
      let wasIncoming = store.hasSyncUpdate
      precondition(store.change("new", ["name": name, "day": "2026-12-15", "due": 1439, "priority": 1]))
      precondition(store.hasLocalChanges && store.hasSyncUpdate == wasIncoming)
    }
    func saved(_ store: Store) throws -> RemoteVersion {
      try store.syncService.load(root: store.root, address: address, password: password)
    }
    let a = device("one", keys: keysA)
    precondition(!a.hasSyncUpdate)
    precondition(a.change("project", ["name": "Second shared story"]))
    a.select(a.workspace!.repos[0].id)
    let fresh = SyncInfo(address: address, needsPull: false, storyIDs: a.workspace!.stories.map(\.id))
    try await a.enableSync(fresh, password: password)
    await a.checkForUpdates()
    let git = try a.syncService.open(a.root, address)
    let empty = try git.remoteHead()
    precondition(empty == nil && a.sync.head == nil && a.hasLocalChanges && !a.hasSyncUpdate)
    try await a.submitChanges()
    precondition(a.sync.head != nil && !a.hasSyncUpdate && !a.hasLocalChanges)
    let persisted = try String(contentsOf: a.file, encoding: .utf8)
    precondition(!persisted.contains(password))
    let first = a.sync.head
    precondition(a.change("theme", ["name": "dark"]))
    a.select(a.workspace!.repos[1].id)
    await a.checkForUpdates()
    let duplicate = try await a.submitChanges()
    precondition(!duplicate && !a.hasLocalChanges && !a.hasSyncUpdate && a.sync.head == first)
    for i in 1...4 { add(a, "burst-\(i)") }
    await a.checkForUpdates()
    let beforeNoOp = keysA.readCount
    let noUpdate = try await a.previewUpdate(a.sync)
    precondition(keysA.readCount == beforeNoOp)
    let unsubmitted = try saved(a)
    precondition(
      noUpdate == nil && unsubmitted.head == first && !unsubmitted.content.contains("burst-"))
    precondition(!a.hasSyncUpdate && a.hasLocalChanges)
    let reads = keysA.readCount
    let upload = Task { try await a.submitChanges() }
    try await wait("explicit submission started") { keysA.readCount > reads }
    add(a, "during upload")
    let sent = try await upload.value
    let during = try saved(a)
    precondition(sent && during.head != first && during.head == a.sync.head)
    precondition(!during.content.contains("during upload") && a.hasLocalChanges && !a.hasSyncUpdate)
    try await a.submitChanges()
    let version = try saved(a)
    let snapshot = try a.query("repos")
    precondition(first != a.sync.head && version.head == a.sync.head && version.content == snapshot)
    precondition(snapshot.contains("during upload") && !a.hasSyncUpdate)
    print(
      "Manual initial submission, no-op, edit burst, concurrent edit and own-head suppression passed"
    )

    let b = device("two", keys: keysB)
    let joining = SyncInfo(address: address, needsPull: true)
    let collaborator = device("ownership", keys: TestSecrets())
    try await collaborator.enableSync(joining, password: password, accepting: version)
    try await checkStoryOwnership(collaborator, version: version)
    do {
      try await b.enableSync(joining, password: "wrong-password-test", accepting: version)
      fatalError("Accepted wrong password")
    } catch {}
    precondition(keysB.read(address) == nil && b.sync.address == nil)
    try await b.enableSync(joining, password: password, accepting: version)
    let selected = b.workspace!.selection
    let task = a.workspace!.branch.tasks[0]
    precondition(a.change("remove", ["id": task.id], undo: "undo"))
    try await a.submitChanges()
    let deletedHead = a.sync.head
    a.undo()
    precondition(a.sync.head == deletedHead && a.hasLocalChanges && !a.hasSyncUpdate)
    try await a.submitChanges()
    precondition(a.sync.hash == Vault.hash(snapshot))
    add(a, "incoming")
    try await a.submitChanges()
    b.draft = "do not replace"
    let beforeCheck = keysB.readCount
    let fetched = b.root.appendingPathComponent("cache/FETCH_HEAD")
    let oldFetch = try Data(contentsOf: fetched)
    await b.checkForUpdates()
    let afterCheck = try Data(contentsOf: fetched)
    precondition(keysB.readCount == beforeCheck && oldFetch == afterCheck)
    precondition(b.hasSyncUpdate && b.draft == "do not replace" && b.sync.head == version.head)
    b.draft = ""
    let incoming = try await b.previewUpdate(b.sync)!
    let beforeApply = try b.query("repos")
    precondition(b.hasSyncUpdate && beforeApply == snapshot && b.sync.head == version.head)
    let backups = b.root.appendingPathComponent("Backups")
    let existing = try FileManager.default.contentsOfDirectory(atPath: backups.path)
    try await b.enableSync(b.sync, password: "", accepting: incoming)
    let files = try FileManager.default.contentsOfDirectory(atPath: backups.path)
    let added = files.filter { !existing.contains($0) }
    precondition(added.count == 1)
    let backup = try Data(contentsOf: backups.appendingPathComponent(added[0]))
    let restored = try Vault.open(backup, password: password)
    precondition(restored == snapshot && b.workspace!.selection == selected)
    precondition(!b.hasSyncUpdate && b.sync.incomingHead == nil && b.sync.head == a.sync.head)
    print(
      "Wrong password, undo, metadata-only checks, retained preview badge and encrypted backup passed"
    )

    let away = root.appendingPathComponent("offline.git")
    try FileManager.default.moveItem(at: remote, to: away)
    add(b, "offline update")
    await b.checkForUpdates()
    precondition(b.checkError != nil && !b.hasSyncUpdate)
    do {
      try await b.submitChanges()
      fatalError("Submission succeeded offline")
    } catch {}
    precondition(b.hasLocalChanges && !b.hasSyncUpdate)
    try FileManager.default.moveItem(at: away, to: remote)
    await b.checkForUpdates()
    let afterReconnect = try saved(b)
    precondition(b.checkError == nil && !b.hasSyncUpdate && afterReconnect.head == a.sync.head)
    try await b.submitChanges()
    precondition(!b.hasSyncUpdate)
    add(a, "other device")
    do {
      try await a.submitChanges()
      fatalError("Overwrote a new remote commit")
    } catch {}
    let untouched = try saved(a)
    let local = try a.query("repos")
    precondition(untouched.head == b.sync.head && !untouched.content.contains("other device"))
    precondition(
      local.contains("other device") && !local.contains("offline update") && a.hasSyncUpdate)
    add(b, "newer than preview")
    try await b.submitChanges()
    do {
      try await a.enableSync(a.sync, password: "", accepting: untouched)
      fatalError("Accepted a stale preview")
    } catch {}
    do {
      try await a.submitChanges(replacing: untouched.head)
      fatalError("Overwrote an unreviewed remote version")
    } catch {}
    let newVersion = try await a.previewUpdate(a.sync)!
    precondition(a.hasSyncUpdate && newVersion.head == b.sync.head)
    try await a.enableSync(a.sync, password: "", accepting: newVersion)
    precondition(a.sync.head == b.sync.head && !a.hasSyncUpdate)
    add(a, "cancelled on disconnect")
    await a.disconnectRepository()
    try await Task.sleep(for: .milliseconds(250))
    let after = try saved(a)
    precondition(after.head == b.sync.head && keysA.read(address) == nil && a.sync.address == nil)
    precondition(!a.hasLocalChanges && !a.hasSyncUpdate)
    print(
      "Offline manual retry, conflict protection, stale preview, accepting remote and disconnect passed"
    )

    let cold = Store(root: b.root)
    precondition(cold.change("new", ["name": "pending at exit", "day": "2026-12-15", "due": 1439]))
    let restarted = device("two", keys: keysB)
    await restarted.checkForUpdates()
    let unchanged = try saved(restarted)
    precondition(!unchanged.content.contains("pending at exit") && restarted.hasLocalChanges)
    precondition(!restarted.hasSyncUpdate)
    keysB.remove(address)
    await restarted.checkForUpdates()
    precondition(!restarted.hasSyncUpdate)
    do {
      try await restarted.submitChanges()
      fatalError("Submitted without a keychain secret")
    } catch is SyncService.NeedsPassword {}
    precondition(!restarted.hasSyncUpdate && restarted.hasLocalChanges)
    try await restarted.enableSync(restarted.sync, password: password)
    precondition(!restarted.hasSyncUpdate && restarted.hasLocalChanges)
    try await restarted.submitChanges()
    let final = try saved(restarted)
    precondition(final.content.contains("pending at exit"))
    print("No submission on restart or unlock, manual keychain recovery passed")

    let listener = device("listener", keys: TestSecrets(), poll: .milliseconds(200))
    try await listener.enableSync(joining, password: password, accepting: final)
    add(restarted, "background only")
    try await restarted.submitChanges()
    try await wait("periodic notification without user input") { listener.hasSyncUpdate }
    let latest = try listener.query("repos")
    precondition(!latest.contains("background only") && listener.sync.head == final.head)
    let persistedBadge = Store(root: listener.root)
    precondition(persistedBadge.hasSyncUpdate)
    let pending = try await listener.previewUpdate(listener.sync)!
    precondition(pending.content.contains("background only") && listener.hasSyncUpdate)
    try await listener.enableSync(listener.sync, password: "", accepting: pending)
    let updated = try listener.query("repos")
    precondition(updated.contains("background only") && !listener.hasSyncUpdate)
    add(listener, "manual conflict choice")
    add(restarted, "reviewed")
    try await restarted.submitChanges()
    let review = try await listener.previewUpdate(listener.sync)!
    try await listener.submitChanges(replacing: review.head)
    await listener.checkForUpdates()
    let chosen = try saved(listener)
    precondition(
      chosen.content.contains("manual conflict choice") && chosen.head == listener.sync.head)
    precondition(!listener.hasSyncUpdate && !listener.hasLocalChanges)
    let reopened = Store(root: listener.root)
    precondition(!reopened.hasSyncUpdate && !reopened.hasLocalChanges)
    var legacy = reopened.sync.dictionary
    legacy["unread"] = true
    precondition(reopened.change("sync", ["sync": legacy]))
    precondition(!reopened.hasSyncUpdate)
    print(
      "Periodic notification without auto-pull, persistent badge, manual update and reviewed submission passed"
    )

    // Publish the later edit first. An earlier status edit must not win even
    // when that device subsequently edits the deadline and submits last.
    let early = device("early", keys: TestSecrets())
    let late = device("late", keys: TestSecrets())
    try await early.enableSync(joining, password: password, accepting: chosen)
    try await late.enableSync(joining, password: password, accepting: chosen)
    let shared = early.workspace!.branch.tasks.first { $0.status == 0 }!
    func move(_ store: Store, _ status: Int) {
      precondition(store.change("move", ["id": shared.id, "status": status]))
    }
    func current(_ store: Store) -> Item {
      store.workspace!.branch.tasks.first { $0.id == shared.id }!
    }
    move(early, 1)
    try await Task.sleep(for: .milliseconds(15))
    move(late, 2)
    add(late, "late-only")
    try await late.submitChanges()
    precondition(early.change("schedule", ["id": shared.id, "day": "2027-03-08", "due": 715]))
    add(early, "early-only")
    let earlySnapshot = try early.query("repos")
    // Exercise recovery of the exact base after cache eviction.
    try FileManager.default.moveItem(
      at: early.root.appendingPathComponent("cache"), to: root.appendingPathComponent("evicted"))
    let firstReview = try await early.previewUpdate(early.sync)!
    let noWrite = try early.query("repos")
    precondition(noWrite == earlySnapshot && early.hasSyncUpdate && early.hasLocalChanges)
    precondition(early.mergeReview?.result.remoteWins == 1)
    add(early, "after review")
    do {
      try await early.submitChanges(replacing: firstReview.head)
      fatalError("Submitted a merge after the local version changed")
    } catch {}
    let refreshed = try await early.previewUpdate(early.sync)!
    add(late, "remote after review")
    try await late.submitChanges()
    do {
      try await early.submitChanges(replacing: refreshed.head)
      fatalError("Submitted a merge after the remote version changed")
    } catch {}
    let ready = try await early.previewUpdate(early.sync)!
    try await early.submitChanges(replacing: ready.head)
    let published = try saved(early)
    let combined = try early.query("repos")
    precondition(combined == published.content && !early.hasLocalChanges && !early.hasSyncUpdate)
    for title in ["early-only", "late-only", "after review", "remote after review"] {
      precondition(combined.contains(title))
    }
    precondition(current(early).status == 2 && current(early).day == "2027-03-08")
    precondition(current(early).due == 715 && current(early).createdAt == shared.createdAt)
    let pull = try await late.previewUpdate(late.sync)!
    try await late.enableSync(late.sync, password: "", accepting: pull)
    precondition(current(early) == current(late))

    // Now the last edit is local. Accept without pushing, then restart and
    // explicitly submit the merged workspace.
    move(late, 1)
    try await Task.sleep(for: .milliseconds(15))
    move(early, 0)
    try await late.submitChanges()
    let localReview = try await early.previewUpdate(early.sync)!
    precondition(early.mergeReview?.result.localWins == 1)
    try await early.enableSync(early.sync, password: "", accepting: localReview)
    let savedBeforeSubmit = try saved(early)
    precondition(current(early).status == 0 && early.hasLocalChanges && !early.hasSyncUpdate)
    precondition(savedBeforeSubmit.content == localReview.content)
    let resumed = Store(root: early.root, syncService: early.syncService)
    precondition(resumed.hasLocalChanges && current(resumed).status == 0)
    try await resumed.submitChanges()
    let sentAgain = try saved(resumed)
    let afterRestart = try resumed.query("repos")
    precondition(sentAgain.content == afterRestart && !resumed.hasLocalChanges)
    print("Field timestamps, both submission orders, stale previews, base recovery and manual merge passed")
  }
}

// Legacy fixtures only. The application no longer creates or reads manual tokens.
enum CollaborationTokenKind: CaseIterable {
  case fineGrained, classic

  init?(savedToken: String) {
    if savedToken.hasPrefix("github_pat_") { self = .fineGrained }
    else if savedToken.hasPrefix("ghp_") { self = .classic }
    else { return nil }
  }

  var settingsURL: URL {
    switch self {
    case .fineGrained: URL(string: "https://github.com/settings/personal-access-tokens")!
    case .classic: URL(string: "https://github.com/settings/tokens")!
    }
  }

  func creationURL(for repo: GitHubRepository) -> URL {
    var page = URLComponents(string: "https://github.com")!
    switch self {
    case .fineGrained:
      // GitHub can preselect the resource owner, but not an individual repository.
      page.path = "/settings/personal-access-tokens/new"
      page.queryItems = [
        URLQueryItem(name: "name", value: "Daypick " + repo.name.prefix(32)),
        URLQueryItem(name: "description", value: "Daypick collaborators for " + repo.path),
        URLQueryItem(name: "target_name", value: repo.owner),
        URLQueryItem(name: "metadata", value: "read"),
        URLQueryItem(name: "expires_in", value: "30")
      ]
    case .classic:
      page.path = "/settings/tokens/new"
      page.queryItems = [
        URLQueryItem(name: "description", value: "Daypick collaborators"),
        URLQueryItem(name: "scopes", value: "repo,read:org")
      ]
    }
    return page.url!
  }
}

extension MemberService {
  func savedRepositoryToken(for repo: GitHubRepository) async throws -> CollaborationTokenKind? {
    let secrets = secrets
    do {
      return try await Task.detached {
        try secrets.read(repo.path, allowingInteraction: false).flatMap(CollaborationTokenKind.init(savedToken:))
      }.value
    } catch {
      throw Issue(L("无法从本机钥匙串读取 GitHub 令牌。"))
    }
  }
}
