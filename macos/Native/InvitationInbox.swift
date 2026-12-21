import Foundation
import Observation

// Incoming invitations belong to a user, not to the currently connected repository.
struct ReceivedInvitation: Decodable, Equatable, Identifiable, Sendable {
  struct Repository: Decodable, Equatable, Sendable {
    let full_name: String
  }
  let id: Int64
  let repository: Repository
  let inviter: GitHubMember?
  let invitee: GitHubMember?
  let permissions: String?
  var path: String { repository.full_name }
}

enum InvitationDecision: String, Sendable { case accept = "PATCH", decline = "DELETE" }

extension MemberService {
  func received(by account: GitHubMember, token: GitHubCredential) async throws -> [ReceivedInvitation] {
    let rows = try await pages("user/repository_invitations", token: token, as: ReceivedInvitation.self)
    var seen = Set<Int64>()
    return rows.filter {
      $0.id > 0 && ($0.invitee == nil || $0.invitee?.id == account.id)
        && (try? GitHubRepository($0.path)) != nil && seen.insert($0.id).inserted
    }
  }

  func respond(to invitation: ReceivedInvitation, decision: InvitationDecision, token: GitHubCredential) async throws {
    guard invitation.id > 0 else { throw Issue(L("邀请编号无效。")) }
    _ = try await request("user/repository_invitations/\(invitation.id)", token: token,
      method: decision.rawValue, accepting: [204])
  }
}

@MainActor @Observable final class InvitationInbox {
  private struct Source: Equatable {
    let viewer: GitHubMember
  }

  private let service: MemberService
  private let poll: Duration
  private var source: Source?
  private(set) var generation = UUID()
  private(set) var items = [ReceivedInvitation]()
  private(set) var refreshing = false
  private(set) var responding: Int64?
  private(set) var error: String?
  private(set) var needsBrowserReauthorization = false
  private(set) var response: (decision: InvitationDecision, path: String)?
  func clearResult() { response = nil }
  var viewer: GitHubMember? { source?.viewer }

  init(service: MemberService, poll: Duration) {
    self.service = service
    self.poll = poll
  }

  func configure(_ profile: CollaborationProfile) {
    let next = profile.browserAccount.map { Source(viewer: $0) }
    guard source != next else { return }
    source = next
    generation = UUID()
    items = []
    error = nil
    needsBrowserReauthorization = false
    response = nil
    refreshing = false
    responding = nil
  }

  // A new login for the same viewer supersedes in-flight checks of the old token.
  fileprivate func didAuthorize(_ invitations: [ReceivedInvitation]) {
    generation = UUID()
    refreshing = false
    items = invitations
    error = nil
    needsBrowserReauthorization = false
  }

  // The owning view cancels this task on logout, account changes and window close.
  func monitor() async {
    let current = generation
    while source != nil && current == generation && !Task.isCancelled {
      await refresh(allowingKeychainInteraction: false)
      do { try await Task.sleep(for: poll) } catch { return }
    }
  }

  private func credential(_ source: Source, allowingKeychainInteraction: Bool) async throws -> GitHubCredential {
    try await service.browserCredential(for: source.viewer.id, interactive: allowingKeychainInteraction)
  }

  func refresh(allowingKeychainInteraction: Bool = true) async {
    guard let source, !refreshing, responding == nil else { return }
    let current = generation
    refreshing = true
    defer { if current == generation { refreshing = false } }
    do {
      let token = try await credential(source, allowingKeychainInteraction: allowingKeychainInteraction)
      if try await service.viewer(token: token).id != source.viewer.id {
        throw MemberService.InvalidCredential()
      }
      guard current == generation, !Task.isCancelled else { return }
      let list = try await service.received(by: source.viewer, token: token)
      guard current == generation, !Task.isCancelled else { return }
      items = list
      error = nil
      needsBrowserReauthorization = false
    } catch {
      // Offline checks must not silently dismiss known invitations.
      guard current == generation, !Task.isCancelled else { return }
      self.error = error.localizedDescription
      needsBrowserReauthorization = error is MemberService.InvalidCredential
    }
  }

  func respond(_ decision: InvitationDecision, to invite: ReceivedInvitation) async {
    guard let source, responding == nil else { return }
    guard items.contains(invite) else {
      error = L("邀请已变更或失效，请检查最新列表。")
      return
    }
    // Invalidate an older in-flight poll so it cannot put a handled invitation back.
    let current = UUID()
    generation = current
    refreshing = false
    responding = invite.id
    response = nil
    error = nil
    defer { if current == generation { responding = nil } }
    do {
      let token = try await credential(source, allowingKeychainInteraction: true)
      guard try await service.viewer(token: token).id == source.viewer.id else {
        throw Issue(L("GitHub 账号已变更，请重新验证。"))
      }
      let list = try await service.received(by: source.viewer, token: token)
      guard generation == current, !Task.isCancelled else { return }
      items = list
      guard list.contains(invite) else { throw Issue(L("邀请已变更或失效，请检查最新列表。")) }
      try await service.respond(to: invite, decision: decision, token: token)
      guard generation == current else { return }
      items.removeAll { $0.id == invite.id }
      response = (decision, invite.path)
      needsBrowserReauthorization = false
    } catch {
      guard generation == current else { return }
      self.error = error.localizedDescription
      needsBrowserReauthorization = error is MemberService.InvalidCredential
    }
  }
}

extension Store {
  func authorizeGitHub(_ oauth: GitHubOAuth, repository path: String? = nil, renew: Bool = false,
    showCode: @MainActor (String) -> Void) async throws {
    guard !requiresCredentialCleanup else { throw Issue(L("无法移除本机钥匙串中的 GitHub 令牌。")) }
    let current = profile.browserAccount
    let generation = inbox.generation
    let repository = try path.map(GitHubRepository.init)
    func canAuthorize(_ repo: GitHubRepository) -> Bool {
      awaitingConnection.contains(where: { $0.caseInsensitiveCompare(repo.path) == .orderedSame }) ||
        connections.contains(where: { $0.repository?.path.lowercased() == repo.path.lowercased() })
    }
    func checkCurrentAccount() throws {
      try Task.checkCancellation()
      guard generation == inbox.generation, inbox.responding == nil, profile.browserAccount == current else {
        throw Issue(L("GitHub 账号已变更，请重新验证。"))
      }
    }
    let secrets = memberService.browserSecrets
    if let repo = repository {
      guard oauth.access != .invitations, let current, oauth.clientID == profile.loginClientID,
        canAuthorize(repo) else { throw Issue(L("邀请已变更或失效，请检查最新列表。")) }
      if !renew && oauth.access == profile.browserAccess {
        do {
          let saved = try await memberService.browserCredential(for: current.id)
          let verified = try await memberService.viewer(token: saved)
          guard verified.id == current.id else {
            throw Issue(L("请使用 %1$@ 的 GitHub 账号授权。", current.label))
          }
          try await memberService.verifyAccess(to: repo, token: saved)
          try checkCurrentAccount()
          guard canAuthorize(repo) else { throw Issue(L("邀请已变更或失效，请检查最新列表。")) }
          var next = profile
          next.allowBrowser(for: repo)
          try next.save(to: root)
          profile = next
          return
        } catch is MemberService.InvalidCredential {
          try checkCurrentAccount()
        }
      }
    } else if renew {
      guard current != nil, oauth.access == profile.browserAccess, oauth.clientID == profile.loginClientID else {
        throw Issue(L("GitHub 账号已变更，请重新验证。"))
      }
    } else if current != nil {
      guard oauth.access == .collaboration, profile.browserAccess != .collaboration,
        oauth.clientID == profile.loginClientID, sync.repository != nil else {
        throw Issue(L("GitHub 账号已变更，请重新验证。"))
      }
    }
    try checkCurrentAccount()
    if let repository, !canAuthorize(repository) {
      throw Issue(L("邀请已变更或失效，请检查最新列表。"))
    }
    let grant = try await oauth.authorize(showCode: showCode)
    let token = GitHubCredential.direct(grant.token)
    let account = try await memberService.viewer(token: token)
    if let current, current.id != account.id { throw Issue(L("请使用 %1$@ 的 GitHub 账号授权。", current.label)) }
    let invitations = try await memberService.received(by: account, token: token)
    if let repository { try await memberService.verifyAccess(to: repository, token: token) }
    try checkCurrentAccount()
    var next = profile
    if next.pendingLoginUpgrade == true, oauth.access != .invitations {
      for info in connections {
        if let repo = info.repository, info.address == repo.https,
          next.pendingBrowserRepositories?[repo.path.lowercased()] == account.id {
          next.allowBrowser(for: repo)
        }
      }
    }
    next.pendingBrowserRepositories = nil
    next.pendingLoginUpgrade = nil
    next.oauthOnly = true
    next.browserAccount = account
    next.browserClientID = oauth.clientID
    next.browserRepositoryAccess = oauth.access != .invitations
    next.browserCollaborationAccess = oauth.access == .collaboration
    if let repository {
      guard canAuthorize(repository) else {
        throw Issue(L("邀请已变更或失效，请检查最新列表。"))
      }
      next.allowBrowser(for: repository)
    }
    let key = String(account.id)
    let previous = try secrets.read(key)
    try secrets.write(grant.session?.encoded() ?? grant.token, for: key)
    do { try next.save(to: root) }
    catch {
      if let previous { try secrets.write(previous, for: key) } else { try secrets.remove(key) }
      throw error
    }
    profile = next
    rejectedCredentials.removeAll()
    inbox.didAuthorize(invitations)
  }

  func signOutGitHub() throws {
    guard let account = profile.browserAccount else { return }
    var next = profile
    next.browserAccount = nil
    next.browserRepositories = nil
    next.browserRepositoryAccess = nil
    next.browserCollaborationAccess = nil
    try next.save(to: root)
    do { try memberService.browserSecrets.remove(String(account.id)) }
    catch {
      try profile.save(to: root)
      throw Issue(L("无法移除本机钥匙串中的 GitHub 令牌。"))
    }
    profile = next
  }

  var awaitingConnection: [String] {
    guard let id = inbox.viewer?.id else { return [] }
    let known = Set(connections.compactMap { $0.repository?.path.lowercased() })
    return (profile.joinedRepositories?[String(id)] ?? []).filter {
      !known.contains($0.lowercased()) && (try? GitHubRepository($0)) != nil
    }
  }

  @discardableResult
  func openInvitationInbox() -> Task<Void, Never>? {
    guard !busy, inbox.responding == nil else { return nil }
    guard inbox.viewer != nil, !inbox.needsBrowserReauthorization else {
      panel = .receivedInvitations
      return nil
    }
    let generation = inbox.generation
    return loadBeforeOpening(L("正在检查邀请…")) { [self] in
      if inbox.refreshing {
        // Join a foreground or background refresh rather than opening on its old list.
        while inbox.refreshing && inbox.generation == generation {
          try await Task.sleep(for: .milliseconds(40))
        }
      } else {
        await inbox.refresh()
      }
      guard generation == inbox.generation else { throw CancellationError() }
      if let error = inbox.error { throw Issue(error) }
    } present: { [self] in panel = .receivedInvitations }
  }

  func respondToInvitation(_ decision: InvitationDecision, to invite: ReceivedInvitation) async {
    guard let user = inbox.viewer, inbox.responding == nil else { return }
    await inbox.respond(decision, to: invite)
    guard decision == .accept, inbox.viewer == user, inbox.response?.decision == .accept,
      inbox.response?.path == invite.path, inbox.error == nil,
      !connections.contains(where: { $0.repository?.path.lowercased() == invite.path.lowercased() })
    else { return }
    var updated = profile
    var joined = updated.joinedRepositories ?? [:]
    let key = String(user.id)
    let existing = joined[key]?.first { $0.lowercased() == invite.path.lowercased() }
    if existing == nil {
      joined[key, default: []].append(invite.path)
      updated.joinedRepositories = joined
      profile = updated
      do { try updated.save(to: root) } catch { self.error = error.localizedDescription }
    }
    if case .receivedInvitations = panel, !Task.isCancelled {
      await openSync(.join(existing ?? invite.path))?.value
    }
  }

  func verifiedLoginToken(for account: GitHubMember) async throws -> GitHubCredential {
    guard profile.browserAccount == account, profile.hasBrowserRepositoryAccess else {
      throw MemberService.InvalidCredential()
    }
    let token = try await memberService.browserCredential(for: account.id)
    guard try await memberService.viewer(token: token).id == account.id,
      profile.browserAccount == account else { throw MemberService.InvalidCredential() }
    return token
  }

  // Called only after the user explicitly selects this repository in the
  // connection form. Do not try SSH or another user's Git credentials on error.
  func probeWithLogin(_ repo: GitHubRepository) async throws -> (address: String, exists: Bool) {
    guard let account = browserAccountForCollaboration else { throw MemberService.InvalidCredential() }
    let generation = inbox.generation
    let token = try await verifiedLoginToken(for: account)
    try await memberService.verifyAccess(to: repo, token: token)
    try Task.checkCancellation()
    guard generation == inbox.generation, browserAccountForCollaboration == account,
      !connections.contains(where: { $0.repository?.path.lowercased() == repo.path.lowercased() })
    else { throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。")) }
    let root = root, service = syncService, member = memberService
    let exists = try await gitWork {
      var git = try service.open(root, repo.https)
      if git.remote == repo.https { member.authorize(&git, with: token) }
      return try git.hasSnapshot()
    }
    try Task.checkCancellation()
    guard generation == inbox.generation, browserAccountForCollaboration == account,
      !connections.contains(where: { $0.repository?.path.lowercased() == repo.path.lowercased() })
    else { throw Issue(L("仓库或账号已切换，请重新打开仓库权限面板。")) }
    var next = profile
    next.allowBrowser(for: repo)
    try next.save(to: root)
    profile = next
    return (repo.https, exists)
  }

  func probeInvitation(_ path: String) async throws -> (address: String, exists: Bool) {
    guard let account = inbox.viewer, awaitingConnection.contains(path) else {
      throw Issue(L("邀请已变更或失效，请检查最新列表。"))
    }
    let https = try GitHubRepository(path).https
    guard profile.usesBrowser(for: https) else { throw MemberService.InvalidCredential() }
    let root = root, service = syncService
    let result = try await gitWork {
      (https, try service.open(root, https).hasSnapshot())
    }
    guard inbox.viewer == account, awaitingConnection.contains(path) else {
      throw Issue(L("邀请已变更或失效，请检查最新列表。"))
    }
    return result
  }

}
