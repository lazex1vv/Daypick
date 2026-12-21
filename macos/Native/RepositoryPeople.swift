import Foundation

struct MemberDirectory: Codable, Sendable {
  let path: String
  let viewer: GitHubMember
  let members: [GitHubMember]
  let fetched: Date
  var roles: [String: String]? = nil
  var usesBrowserAuthorization: Bool? = nil
  var administersRepository: Bool? = nil
}

struct RepositoryManagementCheck: Equatable {
  let address: String
  let viewerID: Int64
  let fetched: Date
}

struct RepositoryAccessSnapshot {
  let directory: MemberDirectory
  var pending: [RepositoryInvitation]?
  var canWrite = false
  var outgoingError: String?
}

enum RepositoryAccessTab: CaseIterable, Hashable {
  case collaborators, invitations

  func visible(in snapshot: RepositoryAccessSnapshot?) -> Self {
    snapshot?.pending == nil ? .collaborators : self
  }
}

// A signature is display metadata only. It never replaces GitHub identity,
// permissions, or the attribution stored on a task or event.
struct RepositorySignature: Codable, Equatable, Sendable {
  let id: Int64
  let name: String

  static func valid(_ name: String) -> Bool {
    !name.isEmpty && name.clean == name && name.utf16.count <= 40 &&
      name.rangeOfCharacter(from: .controlCharacters) == nil &&
      !name.unicodeScalars.contains { $0.properties.isBidiControl }
  }
}

// Local preferences and pending changes stay on this Mac. Only an explicitly
// saved signature can be added to the repository's encrypted directory.
struct CollaborationProfile: Codable {
  var repositoryNames: [String: String]?
  var repositoryNameOwners: [String: Int64]?
  var pendingSignatures: [String: RepositorySignature]?
  var sharedSignatures: [String: [String: String]]?
  var directory: MemberDirectory?
  var otherDirectories: [MemberDirectory]?
  var joinedRepositories: [String: [String]]?
  // Local invitation provenance survives connecting via system Git. Never use
  // it to grant authorship, repository permissions or story ownership.
  var invitationConnections: [String: Int64]?
  // Browser identity is independent of each repository's verified roster.
  var pendingLoginUpgrade: Bool?
  var pendingBrowserRepositories: [String: Int64]?
  var oauthOnly: Bool?
  var browserAccount: GitHubMember?
  var browserClientID: String?
  var browserRepositories: [String]?
  var browserRepositoryAccess: Bool?
  var browserCollaborationAccess: Bool?
  // Removing local collaboration must survive reopening a repository that still uses OAuth for sync.
  var pausedCollaboration: [String: Int64]?

  var hasBrowserRepositoryAccess: Bool {
    browserRepositoryAccess ?? (browserRepositories?.isEmpty == false)
  }

  // Legacy logins requested repo alone. Preserve that scope on renewal.
  var browserAccess: GitHubOAuth.Access {
    guard hasBrowserRepositoryAccess else { return .invitations }
    return browserCollaborationAccess == true ? .collaboration : .repository
  }

  mutating func allowBrowser(for repo: GitHubRepository) {
    browserRepositories = Set((browserRepositories ?? []) + [repo.path.lowercased()]).sorted()
  }

  var loginClientID: String {
    GitHubOAuth.bundledID.isEmpty ? browserClientID ?? "" : GitHubOAuth.bundledID
  }

  func usesBrowser(for address: String) -> Bool {
    guard browserAccount != nil, let repo = try? GitHubRepository(address),
      address == repo.https else { return false }
    return browserRepositories?.contains(repo.path.lowercased()) == true
  }

  var directories: [MemberDirectory] { [directory].compactMap { $0 } + (otherDirectories ?? []) }

  func repositoryName(for repository: GitHubRepository?) -> String? {
    guard let key = repository?.path.lowercased() else { return nil }
    if let owner = repositoryNameOwners?[key], owner != browserAccount?.id { return nil }
    guard let name = repositoryNames?[key], RepositorySignature.valid(name) else { return nil }
    return name
  }

  func displayNames(for repository: GitHubRepository?) -> [String: String] {
    let path = repository?.path.lowercased()
    var names = path.flatMap { sharedSignatures?[$0] } ?? [:]
    let verifiedViewer = path.flatMap { path in
      directories.first { $0.path.lowercased() == path }?.viewer
    }
    guard let viewer = browserAccount ?? verifiedViewer else { return names }
    let key = String(viewer.id)
    if let path {
      let owner = repositoryNameOwners?[path]
      if let pending = pendingSignatures?[path], pending.id == viewer.id {
        names[key] = pending.name
      } else if let local = repositoryNames?[path],
        owner == viewer.id || (owner == nil && verifiedViewer?.id == viewer.id && names[key] == nil) {
        names[key] = local
      }
    }
    return names
  }

  func displayName(_ member: GitHubMember, for repository: GitHubRepository?) -> String {
    member.displayName(using: displayNames(for: repository))
  }

  func displayName(_ author: ChangeAuthor, for repository: GitHubRepository?) -> String {
    author.github.map { displayName($0, for: repository) } ?? author.label
  }

  func repositoryOwnerName(_ repository: GitHubRepository) -> String {
    let directory = directories.first { $0.path.caseInsensitiveCompare(repository.path) == .orderedSame }
    let candidates = [browserAccount, directory?.viewer].compactMap { $0 } + (directory?.members ?? [])
    let owner = candidates.first { $0.login.caseInsensitiveCompare(repository.owner) == .orderedSame }
    return owner.map { displayName($0, for: repository) } ?? "@" + repository.owner
  }

  mutating func setDirectory(_ memberList: MemberDirectory?, for repo: GitHubRepository, current: Bool) {
    let key = repo.path.lowercased()
    otherDirectories?.removeAll { $0.path.lowercased() == key }
    if current {
      directory = memberList
    } else if let memberList {
      otherDirectories = (otherDirectories ?? []) + [memberList]
    }
  }

  func members(for info: SyncInfo) -> MemberDirectory? {
    guard let path = info.repository?.path.lowercased() else { return nil }
    return directories.first { $0.path.lowercased() == path }
  }

  func accountID(for info: SyncInfo) -> Int64? {
    guard let path = info.repository?.path.lowercased() else { return nil }
    if let viewer = members(for: info)?.viewer { return viewer.id }
    if let id = invitationConnections?[path] { return id }
    if let address = info.address, usesBrowser(for: address) { return browserAccount?.id }
    // A legacy SSH/HTTPS connection alone does not identify a GitHub user.
    return nil
  }

  mutating func align(with workspace: Workspace) {
    let paths = Set(workspace.connections.compactMap { $0.repository?.path.lowercased() })
    pendingSignatures = pendingSignatures?.filter { paths.contains($0.key) }
    sharedSignatures = sharedSignatures?.filter { paths.contains($0.key) }
    pendingBrowserRepositories = pendingBrowserRepositories?.filter { paths.contains($0.key) }
    invitationConnections = invitationConnections?.filter { paths.contains($0.key) }
    pausedCollaboration = pausedCollaboration?.filter { paths.contains($0.key) }
    let kept = workspace.connections.compactMap { members(for: $0) }
    let path = workspace.currentConnection?.repository?.path.lowercased()
    directory = kept.first { $0.path.lowercased() == path }
    let others = kept.filter { $0.path.lowercased() != path }
    otherDirectories = others.isEmpty ? nil : others
  }
  // A dedicated invitation token never grants authorship or story ownership.
  var invitationAccount: GitHubMember?

  var localAuthor: ChangeAuthor? {
    browserAccount.map { ChangeAuthor(github: $0, localName: nil) }
  }

  // Login alone does not verify repository membership.
  func repositoryAuthor(for info: SyncInfo) -> ChangeAuthor? {
    if let viewer = members(for: info)?.viewer {
      return ChangeAuthor(github: viewer, localName: nil)
    }
    return repositoryName(for: info.repository).map { ChangeAuthor(github: nil, localName: $0) }
  }

  func save(to root: URL) throws {
    try JSONEncoder().encode(self).write(
      to: root.appendingPathComponent("collaboration.json"), options: .atomic)
  }
  static func load(from root: URL, workspace: Workspace?) -> Self {
    guard let data = try? Data(contentsOf: root.appendingPathComponent("collaboration.json")),
      var profile = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
    let valid = profile.directories.filter { $0.viewer.valid && $0.members.allSatisfy(\.valid) }
    profile.directory = nil
    profile.otherDirectories = valid
    if let workspace { profile.align(with: workspace) }
    if profile.invitationAccount?.valid != true { profile.invitationAccount = nil }
    if profile.browserAccount?.valid != true {
      profile.browserAccount = nil
      profile.browserRepositories = nil
      profile.browserRepositoryAccess = nil
      profile.browserCollaborationAccess = nil
    } else if profile.browserRepositoryAccess == nil && profile.hasBrowserRepositoryAccess {
      profile.browserRepositoryAccess = true
    }
    return profile
  }
}

extension GitHubMember {
  func displayName(using names: [String: String]) -> String {
    guard let name = names[String(id)], RepositorySignature.valid(name) else { return label }
    return name
  }
}

// Never put display names in the GitHub roster or task snapshots.
struct AssigneeChoice: Identifiable {
  let member: GitHubMember
  let label: String
  let available: Bool
  var id: Int64 { member.id }

  static func rows(directory: MemberDirectory?, names: [String: String], selection: [GitHubMember], search: String) -> [Self] {
    let members = directory?.members ?? []
    let ids = Set(members.map(\.id))
    let previous = selection.filter { !ids.contains($0.id) }
    let query = search.clean
    return (previous + members).compactMap { member in
      let label = member.displayName(using: names)
      guard query.isEmpty || label.localizedCaseInsensitiveContains(query) ||
        member.label.localizedCaseInsensitiveContains(query) else { return nil }
      return Self(member: member, label: label, available: ids.contains(member.id))
    }
  }

  func toggle(in selection: inout [GitHubMember]) {
    if selection.contains(where: { $0.id == id }) {
      selection.removeAll { $0.id == id }
    } else if available {
      selection.append(member)
    }
  }
}

// Access metadata is confined to the local roster, never copied into task snapshots.
private struct CollaboratorRow: Decodable {
  let id: Int64
  let login: String
  let role_name: String?
  let permissions: [String: Bool]?
  var user: GitHubMember { GitHubMember(id: id, login: login) }
  var role: String {
    if let role_name, !role_name.isEmpty { return role_name }
    return ["admin", "maintain", "push", "triage", "pull"].first { permissions?[$0] == true } ?? ""
  }
  var administers: Bool? {
    if let admin = permissions?["admin"] { return admin }
    if role == "admin" { return true }
    if ["maintain", "write", "push", "triage", "read", "pull"].contains(role) { return false }
    return nil
  }
}

struct RepositoryInvitation: Decodable, Identifiable, Sendable {
  let id: Int64
  let invitee: GitHubMember?
  let permissions: String?
  var label: String { invitee?.label ?? L("邀请 #%1$@", id) }
}

enum InvitationAction: Identifiable {
  case send(GitHubMember)
  case cancel(RepositoryInvitation)
  var id: String {
    switch self {
    case .send(let user): "send-\(user.id)"
    case .cancel(let invitation): "cancel-\(invitation.id)"
    }
  }
}

private final class GitHubSession: NSObject, URLSessionTaskDelegate {
  static let shared = GitHubSession()
  let session = URLSession(configuration: .ephemeral)
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

struct MemberService: Sendable {
  typealias InvalidCredential = GitHubOAuth.InvalidCredential
  let sessions = GitHubSessions()

  struct OutgoingInvitationsUnavailable: LocalizedError {
    var errorDescription: String? {
      L("查看已发出的邀请需要仓库管理权限。")
    }
  }

  var browserSecrets: any SyncSecrets = SyncKeychain(
    service: (Bundle.main.bundleIdentifier ?? "app.daypick.desktop") + ".github-oauth", scope: .account)
  var secrets: any SyncSecrets = SyncKeychain(
    service: (Bundle.main.bundleIdentifier ?? "app.daypick.desktop") + ".github-members")
  var invitationSecrets: any SyncSecrets = SyncKeychain(
    service: (Bundle.main.bundleIdentifier ?? "app.daypick.desktop") + ".github-invitations", scope: .account)
  var fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
    try await GitHubSession.shared.session.data(for: request, delegate: GitHubSession.shared)
  }

  func request(
    _ path: String, token: GitHubCredential, method: String = "GET", accepting: [Int] = [200], apiVersion: String? = nil
  ) async throws -> (data: Data, status: Int, more: Bool) {
    try Task.checkCancellation()
    let current = try await sessions.resolve(token, service: self)
    do {
      return try await requestOnce(path, token: current, method: method, accepting: accepting, apiVersion: apiVersion)
    } catch is InvalidCredential {
      try Task.checkCancellation()
      let next = try await sessions.resolve(token, service: self, rejected: current)
      return try await requestOnce(path, token: next, method: method, accepting: accepting, apiVersion: apiVersion)
    }
  }

  private func requestOnce(
    _ path: String, token: String, method: String, accepting: [Int], apiVersion: String?
  ) async throws -> (data: Data, status: Int, more: Bool) {
    try Task.checkCancellation()
    guard let url = URL(string: "https://api.github.com/" + path) else { throw Issue(L("GitHub 地址无效。")) }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
    request.httpMethod = method
    request.setValue("Daypick", forHTTPHeaderField: "User-Agent")
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue(apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
    if method == "PUT" {
      // GitHub defaults to write access and requires zero length when omitting parameters.
      request.setValue("0", forHTTPHeaderField: "Content-Length")
    }
    let (data, response) = try await fetch(request)
    guard let http = response as? HTTPURLResponse else { throw Issue(L("GitHub 响应异常。")) }
    let status = http.statusCode
    if accepting.contains(status) {
      return (data, status, http.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") == true)
    }
    if status == 429 || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
      throw Issue(L("GitHub 请求次数已达上限，请稍后重试。"))
    }
    let listsOutgoingInvitations = method == "GET" && url.path.hasPrefix("/repos/") &&
      url.path.hasSuffix("/invitations")
    switch status {
    case 401: throw InvalidCredential()
    case 404 where path.hasPrefix("user/repository_invitations/"):
      throw Issue(L("邀请已失效或无法访问，请刷新收到的邀请。"))
    case 403 where path.hasPrefix("user/repository_invitations"), 404 where path.hasPrefix("user/repository_invitations"):
      throw Issue(L("无法访问收到的邀请，请检查 GitHub 登录权限。"))
    case let status where (status == 403 || status == 404) && listsOutgoingInvitations:
      throw OutgoingInvitationsUnavailable()
    case 404 where path.hasPrefix("users/"): throw Issue(L("找不到该 GitHub 用户，请检查用户名。"))
    case 404 where method == "DELETE": throw Issue(L("邀请可能已失效或被接受，请刷新列表。"))
    case 403, 404:
      if method != "GET" {
        throw Issue(L("请检查仓库管理权限和组织的邀请限制。"))
      }
      throw Issue(L("无法读取 GitHub 数据，请检查仓库和登录权限。"))
    case 422: throw Issue(L("GitHub 未接受邀请，请刷新列表并检查用户名、邀请限额及组织限制。"))
    default: throw Issue(L("GitHub 无法完成操作，请刷新后再试。"))
    }
  }

  func pages<Row: Decodable>(_ path: String, token: GitHubCredential, as: Row.Type) async throws -> [Row] {
    var result = [Row]()
    for page in 1...100 {
      let response = try await request("\(path)?per_page=100&page=\(page)", token: token)
      let rows = try JSONDecoder().decode([Row].self, from: response.data)
      result += rows
      if !response.more { return result }
      if rows.isEmpty { break }
    }
    throw Issue(L("GitHub 列表未能完整加载。"))
  }

  func viewer(token: GitHubCredential) async throws -> GitHubMember {
    let account = try await request("user", token: token)
    let viewer = try JSONDecoder().decode(GitHubMember.self, from: account.data)
    guard viewer.valid else { throw Issue(L("无法确认 GitHub 用户。")) }
    return viewer
  }

  func verifyAccess(to repo: GitHubRepository, token: GitHubCredential) async throws {
    _ = try await request("repos/\(repo.path)", token: token)
  }

  func load(_ repo: GitHubRepository, token: GitHubCredential) async throws -> MemberDirectory {
    let viewer = try await viewer(token: token)
    let rows = try await pages("repos/\(repo.path)/collaborators", token: token, as: CollaboratorRow.self)
    var roles = [String: String]()
    var members = [GitHubMember]()
    for row in rows {
      let user = row.user
      guard user.valid, roles[String(user.id)] == nil else { continue }
      roles[String(user.id)] = row.role
      members.append(user)
    }
    members.sort { $0.login.localizedCaseInsensitiveCompare($1.login) == .orderedAscending }
    return MemberDirectory(path: repo.path, viewer: viewer, members: members, fetched: Date(), roles: roles,
      administersRepository: rows.first { $0.id == viewer.id }?.administers)
  }

  func canWriteInvitations(_ repo: GitHubRepository, token: GitHubCredential, directory: MemberDirectory) async throws -> Bool {
    guard directory.path.lowercased() == repo.path.lowercased(), directory.administersRepository == true else { return false }
    // A successful invitation listing proves read access only. This read-only API
    // requires repository admin and Administration: write for fine-grained tokens.
    let response = try await request("repos/\(repo.path)/interaction-limits/pulls/creation-cap",
      token: token, accepting: [200, 403, 404, 405], apiVersion: "2026-03-10")
    return response.status == 200
  }

  func pending(_ repo: GitHubRepository, token: GitHubCredential) async throws -> [RepositoryInvitation] {
    var seen = Set<Int64>()
    return try await pages("repos/\(repo.path)/invitations", token: token, as: RepositoryInvitation.self)
      .filter { $0.id > 0 && seen.insert($0.id).inserted }
  }

  func lookup(_ text: String, token: GitHubCredential) async throws -> GitHubMember {
    let login = text.clean.hasPrefix("@") ? String(text.clean.dropFirst()) : text.clean
    guard !login.hasPrefix("github_pat_"), !login.hasPrefix("ghp_"),
      login.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$"#, options: .regularExpression) != nil
    else { throw Issue(L("请输入完整的 GitHub 用户名。")) }
    let response = try await request("users/\(login)", token: token)
    let account = try JSONDecoder().decode(GitHubMember.self, from: response.data)
    guard account.valid, account.login.caseInsensitiveCompare(login) == .orderedSame else {
      throw Issue(L("GitHub 账号已变更，请重新查找。"))
    }
    return account
  }

  fileprivate func apply(_ action: InvitationAction, repo: GitHubRepository, token: GitHubCredential) async throws -> String {
    let path = "repos/\(repo.path)"
    switch action {
    case .send(let user):
      guard user.valid else { throw Issue(L("GitHub 账号无效。")) }
      let response = try await request("\(path)/collaborators/\(user.login)", token: token,
        method: "PUT", accepting: [201, 204])
      return response.status == 201 ? L("已邀请 %1$@，等待对方接受。", user.label) : L("GitHub 已确认 %1$@ 有仓库访问权限。", user.label)
    case .cancel(let invitation):
      guard invitation.id > 0 else { throw Issue(L("邀请编号无效。")) }
      _ = try await request("\(path)/invitations/\(invitation.id)", token: token,
        method: "DELETE", accepting: [204])
      return L("已撤销给 %1$@ 的邀请。", invitation.label)
    }
  }
}

extension Store {
  var storyRepository: GitHubRepository? {
    workspace.flatMap { $0.connection(for: $0.space.storyID)?.repository }
  }

  func displayName(_ member: GitHubMember) -> String {
    profile.displayName(member, for: storyRepository)
  }

  func accountLabel(_ member: GitHubMember, for repository: GitHubRepository?) -> String {
    let name = profile.displayName(member, for: repository)
    return name == member.label ? name : "\(name) (\(member.label))"
  }

  func assigneeLabels(_ members: [GitHubMember]) -> String {
    let names = profile.displayNames(for: storyRepository)
    return members.map { $0.displayName(using: names) }.joined(separator: L("、"))
  }

  var browserAccountForCollaboration: GitHubMember? {
    profile.browserAccess == .collaboration ? profile.browserAccount : nil
  }

  func canReuseLoginForMembers(at address: String) -> Bool {
    guard let account = browserAccountForCollaboration, let info = connection(address),
      let path = info.repository?.path.lowercased(), profile.members(for: info) == nil,
      profile.usesBrowser(for: address), profile.accountID(for: info) == account.id
    else { return false }
    return profile.pausedCollaboration?[path] != account.id
  }

  func signatureViewer(for address: String) -> GitHubMember? {
    guard let info = connection(address), let directory = profile.members(for: info),
      directory.usesBrowserAuthorization == true, !rejectedCredentials.contains(address),
      browserAccountForCollaboration?.id == directory.viewer.id else { return nil }
    return directory.viewer
  }

  func pendingSignature(for address: String) -> RepositorySignature? {
    guard let key = connection(address)?.repository?.path.lowercased(),
      let signature = profile.pendingSignatures?[key], signature.id == signatureViewer(for: address)?.id,
      RepositorySignature.valid(signature.name) else { return nil }
    return signature
  }

  func cacheSignatures(_ names: [String: String], for path: String, sent: RepositorySignature? = nil) {
    let key = path.lowercased()
    let acknowledged = sent != nil && profile.pendingSignatures?[key] == sent
    guard acknowledged || (profile.sharedSignatures?[key] ?? [:]) != names else { return }
    var next = profile
    if acknowledged { next.pendingSignatures?[key] = nil }
    var cache = next.sharedSignatures ?? [:]
    cache[key] = names.isEmpty ? nil : names
    next.sharedSignatures = cache
    do { try next.save(to: root); profile = next }
    catch { self.error = error.localizedDescription }
  }

  func setRepositoryName(_ value: String, for address: String, sharingAs viewer: GitHubMember? = nil) throws {
    let name = value.clean
    guard RepositorySignature.valid(name)
    else { throw Issue(L("请输入 1 至 40 个字符的署名。")) }
    var next = profile
    guard let repo = connection(address)?.repository else { throw Issue(L("仓库状态已变更。")) }
    var names = next.repositoryNames ?? [:]
    let path = repo.path.lowercased()
    if let viewer {
      guard signatureViewer(for: address)?.id == viewer.id else {
        throw Issue(L("GitHub 身份已更换，请重新验证。"))
      }
      var pending = next.pendingSignatures ?? [:]
      pending[path] = RepositorySignature(id: viewer.id, name: name)
      next.pendingSignatures = pending
    } else {
      next.pendingSignatures?[path] = nil
    }
    var owners = next.repositoryNameOwners ?? [:]
    owners[path] = viewer?.id ?? profile.browserAccount?.id
    next.repositoryNameOwners = owners
    names[path] = name
    next.repositoryNames = names
    try next.save(to: root)
    profile = next
  }

  private func managementCheck(for address: String) -> RepositoryManagementCheck? {
    guard let info = connection(address), let directory = profile.members(for: info),
      directory.administersRepository == true,
      directory.usesBrowserAuthorization == true, browserAccountForCollaboration?.id == directory.viewer.id
    else { return nil }
    return RepositoryManagementCheck(address: address, viewerID: directory.viewer.id, fetched: directory.fetched)
  }

  func canManageCollaborators(for address: String) -> Bool {
    guard let check = managementCheck(for: address) else { return false }
    return confirmedRepositoryManagers[address] == check
  }

  func hasCollaboratorAccess(for address: String, snapshot: RepositoryAccessSnapshot?) -> Bool {
    guard let snapshot, snapshot.pending != nil, snapshot.canWrite,
      let current = connection(address).flatMap(profile.members),
      current.path == snapshot.directory.path, current.viewer.id == snapshot.directory.viewer.id,
      current.fetched == snapshot.directory.fetched else { return false }
    return canManageCollaborators(for: address)
  }

  @discardableResult func verifyRepositoryManagement(for address: String, allowingInteraction: Bool) async throws -> Bool {
    guard let check = managementCheck(for: address), let info = connection(address),
      let repo = info.repository, let directory = profile.members(for: info)
    else {
      confirmedRepositoryManagers[address] = nil
      return false
    }
    do {
      let token = try await memberToken(for: repo, allowingInteraction: allowingInteraction)
      let allowed = try await memberService.canWriteInvitations(repo, token: token, directory: directory)
      try Task.checkCancellation()
      guard managementCheck(for: address) == check else { return false }
      confirmedRepositoryManagers[address] = allowed ? check : nil
      return allowed
    } catch {
      if !Task.isCancelled && managementCheck(for: address) == check {
        confirmedRepositoryManagers[address] = nil
      }
      throw error
    }
  }

  @discardableResult
  func openRepositoryAccess(_ address: String) -> Task<Void, Never>? {
    guard let info = connection(address) else {
      showToast(L("仓库状态已变更。"), kind: .warning)
      return nil
    }
    let reuse = canReuseLoginForMembers(at: address)
    if rejectedCredentials.contains(address) || browserAccountForCollaboration == nil ||
      (profile.members(for: info) == nil && !reuse) {
      guard !busy else { return nil }
      preparedAccess = nil
      panel = .repositoryAccess(address)
      return nil
    }
    return loadBeforeOpening(L("正在读取 GitHub 参与者…")) { [self] () async throws -> RepositoryAccessSnapshot? in
      do {
        try await refreshMembers(usingBrowserAuthorization: reuse, for: address)
        guard let verified = connection(address).flatMap(profile.members) else {
          throw Issue(L("仓库状态已变更。"))
        }
        return try await repositoryAccessSnapshot(for: address, directory: verified)
      } catch is MemberService.InvalidCredential {
        try Task.checkCancellation()
        guard connection(address) != nil else { throw Issue(L("仓库状态已变更。")) }
        rejectedCredentials.insert(address)
        confirmedRepositoryManagers[address] = nil
        return nil
      }
    } present: { [self] result in
      preparedAccess = result
      panel = .repositoryAccess(address)
    }
  }

  func repositoryAccessSnapshot(for address: String, directory: MemberDirectory) async throws -> RepositoryAccessSnapshot {
    guard let repo = connection(address)?.repository else { throw Issue(L("仓库状态已变更。")) }
    var result = RepositoryAccessSnapshot(directory: directory)
    guard directory.administersRepository == true else { return result }
    let token = try await memberToken(for: repo)
    do {
      result.pending = try await memberService.pending(repo, token: token)
      result.canWrite = try await verifyRepositoryManagement(for: address, allowingInteraction: true)
      if !result.canWrite {
        result.outgoingError = L("尚未确认此账号和凭据有发送或撤销邀请的权限。")
      }
    } catch let access as MemberService.OutgoingInvitationsUnavailable {
      try Task.checkCancellation()
      guard connection(address).flatMap(profile.members)?.fetched == directory.fetched else {
        throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。"))
      }
      confirmedRepositoryManagers[address] = nil
      result.outgoingError = access.localizedDescription
    }
    try Task.checkCancellation()
    guard connection(address).flatMap(profile.members)?.fetched == directory.fetched else {
      throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。"))
    }
    return result
  }

  func memberToken(for repo: GitHubRepository, allowingInteraction: Bool = true) async throws -> GitHubCredential {
    guard let target = connections.first(where: { $0.repository == repo }),
      let address = target.address, let directory = profile.members(for: target)
    else { throw Issue(L("请先验证 GitHub 身份。")) }
    guard directory.usesBrowserAuthorization == true else { throw MemberService.InvalidCredential() }
    let browser = directory.viewer
    let token = try await readMemberToken(browser: browser, allowingInteraction: allowingInteraction)
    guard let current = connection(address).flatMap(profile.members), current.fetched == directory.fetched,
      current.viewer.id == directory.viewer.id, current.usesBrowserAuthorization == directory.usesBrowserAuthorization
    else { throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。")) }
    return token
  }

  private func readMemberToken(browser: GitHubMember, allowingInteraction: Bool = true) async throws -> GitHubCredential {
    guard browserAccountForCollaboration?.id == browser.id else {
      throw Issue(L("此仓库的 GitHub 登录授权已失效，请重新验证仓库协作权限。"))
    }
    let saved = try await memberService.browserCredential(for: browser.id, interactive: allowingInteraction)
    guard browserAccountForCollaboration?.id == browser.id else {
      throw MemberService.InvalidCredential()
    }
    return saved
  }

  func manageInvitation(_ action: InvitationAction, for repo: GitHubRepository,
    confirmedViewerID: Int64? = nil) async throws -> String {
    let token = try await memberToken(for: repo)
    guard let target = connections.first(where: { $0.repository == repo }), let address = target.address,
      let verified = profile.members(for: target), confirmedViewerID == nil || confirmedViewerID == verified.viewer.id
    else { throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。")) }
    let viewer = verified.viewer
    // GitHub's add endpoint can also change an existing collaborator's role.
    // Recheck the confirmed identity and both lists immediately before a write.
    let directory = try await memberService.load(repo, token: token)
    guard directory.viewer.id == viewer.id else { throw Issue(L("GitHub 身份已更换，请重新验证。")) }
    guard try await memberService.canWriteInvitations(repo, token: token, directory: directory) else {
      throw Issue(L("尚未确认此账号和凭据有发送或撤销邀请的权限。"))
    }
    let current = try await memberService.pending(repo, token: token)
    switch action {
    case .send(let user):
      guard !current.contains(where: { $0.invitee?.id == user.id }) else {
        throw Issue(L("该用户已有待接受的邀请，请刷新列表。"))
      }
      let found = try await memberService.lookup(user.login, token: token)
      guard found == user else { throw Issue(L("GitHub 账号已变更，请重新查找。")) }
      guard viewer.id != user.id, !directory.members.contains(where: {
        $0.id == user.id || $0.login.caseInsensitiveCompare(user.login) == .orderedSame
      }) else { throw Issue(L("该用户已经是仓库协作者，无需邀请。")) }
    case .cancel(let invitation):
      guard current.contains(where: {
        $0.id == invitation.id && $0.invitee?.id == invitation.invitee?.id
      }) else { throw Issue(L("邀请可能已失效或被接受，请刷新列表。")) }
    }
    try Task.checkCancellation()
    guard let current = connection(address).flatMap(profile.members), current.viewer.id == viewer.id,
      current.fetched == verified.fetched, current.usesBrowserAuthorization == verified.usesBrowserAuthorization else {
      throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。"))
    }
    return try await memberService.apply(action, repo: repo, token: token)
  }

  func refreshMembers(usingBrowserAuthorization: Bool = false,
    for address: String? = nil) async throws {
    let target: SyncInfo
    if let address {
      guard let linked = connection(address)
      else { throw Issue(L("仓库状态已变更。")) }
      target = linked
    } else {
      target = sync
    }
    guard let targetAddress = target.address, let repo = target.repository else {
      throw Issue(L("请先连接 GitHub 仓库。"))
    }
    if loadingMembers {
      if usingBrowserAuthorization || address != nil { throw Issue(L("正在读取 GitHub 参与者…")) }
      return
    }
    loadingMembersAddress = targetAddress
    defer { loadingMembersAddress = nil }
    let previous = profile.members(for: target)
    guard let browser = browserAccountForCollaboration else { throw MemberService.InvalidCredential() }
    let credential: GitHubCredential
    if usingBrowserAuthorization {
      guard previous == nil else { throw Issue(L("仓库状态已变更。")) }
      credential = try await readMemberToken(browser: browser)
    } else {
      credential = try await memberToken(for: repo)
    }
    var directory = try await memberService.load(repo, token: credential)
    try Task.checkCancellation()
    let current = profile.members(for: target)
    guard connection(targetAddress)?.repository == repo, address != nil || sync.repository == repo,
      current?.viewer.id == previous?.viewer.id, current?.usesBrowserAuthorization == previous?.usesBrowserAuthorization else {
      throw Issue(L("仓库已切换，请重新选择。"))
    }
    guard directory.viewer.id == browser.id, browserAccountForCollaboration?.id == browser.id,
      previous == nil || previous?.viewer.id == directory.viewer.id else {
      throw Issue(L("GitHub 身份已更换，请重新验证。"))
    }
    directory.usesBrowserAuthorization = true
    var next = profile
    next.setDirectory(directory, for: repo, current: sync.repository == repo)
    next.pausedCollaboration?[repo.path.lowercased()] = nil
    try next.save(to: root)
    rejectedCredentials.remove(targetAddress)
    profile = next
    // Preserve a removed assignee until the user explicitly reassigns or clears the draft.
    if sync.repository == repo {
      let refreshed = Dictionary(uniqueKeysWithValues: directory.members.map { ($0.id, $0) })
      draftAssignees = draftAssignees.map { refreshed[$0.id] ?? $0 }
    }
  }

  func clearMembers(for address: String? = nil) throws {
    let target = try address.map {
      guard let info = connection($0) else { throw Issue(L("仓库状态已变更。")) }
      return info
    } ?? sync
    guard let repo = target.repository, let directory = profile.members(for: target) else { return }
    var next = profile
    next.setDirectory(nil, for: repo, current: sync.repository == repo)
    if let account = profile.browserAccount {
      var paused = next.pausedCollaboration ?? [:]
      paused[repo.path.lowercased()] = account.id
      next.pausedCollaboration = paused
    }
    try next.save(to: root)
    if directory.usesBrowserAuthorization != true {
      do { try memberService.secrets.remove(directory.path) }
      catch {
        try profile.save(to: root)
        throw Issue(L("无法移除本机钥匙串中的 GitHub 令牌。"))
      }
    }
    profile = next
    if sync.repository == repo { draftAssignee = nil }
  }
}
