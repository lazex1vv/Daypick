import Foundation

private actor DeviceServer {
  static let repositoryCredential = "gho_repository"

  var waits = [Int]()
  var requests = 0
  var deviceRequests = 0
  var accepted = false
  private var scope = ""
  private var replies = [String]()
  private var differentAccount = false
  private var rejectNextViewer = false
  private var denyRoster = false
  private var verification = "https://github.com/login/device"

  func record(_ seconds: Int) { waits.append(seconds) }
  func expireCredential() { rejectNextViewer = true }
  func denyCollaboratorList() { denyRoster = true }
  func prepare(_ replies: [String] = [], other: Bool = false, unsafe: Bool = false) {
    self.replies = replies
    differentAccount = other
    verification = unsafe ? "https://example.invalid/login/device" : "https://github.com/login/device"
    waits = []
  }

  func fetch(_ request: URLRequest) throws -> (Data, URLResponse) {
    requests += 1
    let url = request.url!
    let auth = request.value(forHTTPHeaderField: "Authorization")
    precondition(url.scheme == "https" && !url.absoluteString.contains("gho_"))
    var status = 200
    let response: String
    if url.host == "github.com" {
      precondition(request.httpMethod == "POST" && auth == nil && url.query == nil)
      precondition(request.value(forHTTPHeaderField: "Accept") == "application/json")
      let body = String(decoding: request.httpBody!, as: UTF8.self)
      let fields = Dictionary(uniqueKeysWithValues: URLComponents(string: "?\(body)")!.queryItems!.map { ($0.name, $0.value!) })
      precondition(fields["client_id"] == "Ov23li1234567890abcd" && fields["client_secret"] == nil)
      if url.path == "/login/device/code" {
        deviceRequests += 1
        precondition(fields["scope"]!.hasSuffix(" offline_access"))
        scope = String(fields["scope"]!.dropLast(" offline_access".count))
        precondition(fields.count == 2 && ["repo:invite", "repo", "repo read:org"].contains(scope))
        response = #"{"user_code":"AB12-CD34","device_code":"private+device","interval":5,"expires_in":900,"verification_uri":"\#(verification)"}"#
      } else {
        precondition(url.path == "/login/oauth/access_token" && fields["device_code"] == "private+device")
        precondition(fields["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code" && fields.count == 3)
        if !replies.isEmpty {
          response = replies.removeFirst()
        } else {
          let token = scope == "repo:invite" ? "gho_login" : Self.repositoryCredential
          let granted = scope == "repo read:org" ? "read:org,repo" : scope
          response = #"{"access_token":"\#(token)","token_type":"bearer","scope":"\#(granted)"}"#
        }
      }
    } else {
      precondition(url.host == "api.github.com" && request.httpBody == nil)
      precondition(auth == "Bearer gho_login" || auth == "Bearer gho_repository")
      switch (request.httpMethod!, url.path) {
      case ("GET", "/user"):
        if rejectNextViewer {
          rejectNextViewer = false
          status = 401
          response = "{}"
        } else {
          response = differentAccount ? #"{"login":"wrong","id":31}"# : #"{"login":"guest","id":30}"#
        }
      case ("GET", "/user/repository_invitations"):
        response = accepted ? "[]" : #"[{"id":91,"repository":{"full_name":"Example/Invited"},"invitee":{"id":30,"login":"guest"}}]"#
      case ("PATCH", "/user/repository_invitations/91"):
        precondition(!accepted)
        accepted = true
        status = 204
        response = ""
      case ("GET", "/repos/Example/Invited"), ("GET", "/repos/Example/Second"):
        precondition(auth == "Bearer gho_repository")
        response = "{}"
      case ("GET", "/repos/Example/Invited/collaborators"):
        precondition(auth == "Bearer gho_repository")
        status = denyRoster || scope != "repo read:org" ? 403 : 200
        response = status == 403 ? "{}" : #"[{"id":30,"login":"guest","permissions":{"push":true}}]"#
      case ("GET", "/repos/Example/Invited/invitations"):
        precondition(auth == "Bearer gho_repository")
        status = 403
        response = "{}"
      default: fatalError("Unexpected browser login route")
      }
    }
    return (Data(response.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }
}

extension RepositorySyncTests {
  static func checkBrowserLogin(_ root: URL) async throws {
    let server = DeviceServer(), secrets = TestSecrets(), passwords = TestSecrets()
    let member = MemberService(browserSecrets: secrets, secrets: TestSecrets(), invitationSecrets: TestSecrets()) {
      try await server.fetch($0)
    }
    let folder = root.appendingPathComponent("oauth-local"), remote = root.appendingPathComponent("oauth.git")
    let repo = try GitHubRepository("Example/Invited")
    let service = SyncService(secrets: passwords) { dir, address in
      precondition(address == repo.https)
      return try GitStore(folder: dir.appendingPathComponent("objects.git"), remote: remote.path)
    }
    func client() -> Store { Store(root: folder, syncService: service, memberService: member) }
    let id = "Ov23li1234567890abcd"
    func oauth(_ access: GitHubOAuth.Access) -> GitHubOAuth {
      GitHubOAuth(clientID: id, access: access, fetch: member.fetch, wait: { await server.record($0) })
    }
    let local = client()
    let before = try Data(contentsOf: local.file)
    let requests = await server.requests
    precondition(requests == 0 && local.connections.isEmpty && local.inbox.viewer == nil)
    precondition(!GitHubOAuth.validID("") && !GitHubOAuth.validID("ghp_private_secret") && GitHubOAuth.validID(id))
    precondition(GitHubOAuth.Access.collaboration.isGranted(by: "repo read:org"))
    precondition(!GitHubOAuth.Access.collaboration.isGranted(by: "repo:invite,read:org"))
    precondition(!GitHubOAuth.Access.collaboration.isGranted(by: "repo"))
    let login = oauth(.invitations)
    for reply in [#"{"error":"expired_token"}"#, #"{"error":"access_denied"}"#,
      #"{"error":"device_flow_disabled"}"#, #"{"access_token":"gho_wrong","token_type":"bearer","scope":"user"}"#] {
      await server.prepare([reply])
      do {
        try await local.authorizeGitHub(login) { _ in }
        fatalError("Invalid browser authorization succeeded")
      } catch { precondition(secrets.read("30") == nil && local.inbox.viewer == nil) }
    }
    await server.prepare([#"{"access_token":"gho_login","token_type":"bearer","scope":"repo:invite","expires_in":28800}"#])
    do {
      try await local.authorizeGitHub(login) { _ in }
      fatalError("Incomplete rotating credential saved as a permanent login")
    } catch { precondition(secrets.read("30") == nil) }
    await server.prepare(unsafe: true)
    do {
      try await local.authorizeGitHub(login) { _ in fatalError("Untrusted verification URL") }
      fatalError("Bad verification origin")
    } catch { precondition(local.inbox.viewer == nil) }
    await server.prepare()
    var canceled = login
    canceled.wait = { _ in throw CancellationError() }
    do {
      try await local.authorizeGitHub(canceled) { _ in }
      fatalError("Cancelled login persisted")
    } catch is CancellationError {}
    precondition(secrets.read("30") == nil)
    await server.prepare([#"{"error":"authorization_pending"}"#, #"{"error":"slow_down","interval":12}"#])
    try await local.authorizeGitHub(login) { precondition($0 == "AB12-CD34") }
    let waits = await server.waits
    precondition(waits == [5,5,12] && secrets.read("30") == "gho_login")
    let guest = client()
    let after = try Data(contentsOf: guest.file)
    precondition(before == after && guest.inbox.viewer?.id == 30 && guest.connections.isEmpty)
    precondition(guest.profile.browserClientID == id && guest.verifiedViewer == nil)
    precondition(guest.profile.localAuthor?.github?.id == 30 && guest.profile.localAuthor?.localName == nil)
    precondition(guest.profile.repositoryAuthor(for: SyncInfo(address: repo.https)) == nil)
    await guest.inbox.refresh()
    precondition(guest.hasAvatarNotification && guest.inbox.items.count == 1)
    guest.panel = .receivedInvitations
    await guest.respondToInvitation(.accept, to: guest.inbox.items[0])
    guard case .sync(.join(let path)) = guest.panel else { fatalError("Missing join sheet") }
    precondition(path == repo.path && guest.connections.isEmpty && guest.awaitingConnection == [path])
    let access = oauth(.repository)
    await server.prepare(other: true)
    do {
      try await guest.authorizeGitHub(access, repository: path) { _ in }
      fatalError("Account switched during authorization")
    } catch { precondition(secrets.read("30") == "gho_login" && !guest.profile.usesBrowser(for: repo.https)) }
    await server.prepare()
    try await guest.authorizeGitHub(access, repository: path) { _ in }
    precondition(guest.profile.usesBrowser(for: repo.https) && !guest.profile.usesBrowser(for: repo.ssh))
    precondition(guest.profile.hasBrowserRepositoryAccess)
    precondition(guest.browserAccountForCollaboration == nil)
    precondition(!guest.profile.usesBrowser(for: "https://github.com/Example/Other.git"))
    // Prepare the production HTTPS configuration without running any network command.
    let transport = Store(root: folder, syncService: SyncService(secrets: passwords), memberService: member)
    let https = try transport.syncService.open(folder, repo.https)
    let unrelated = try transport.syncService.open(folder, "https://github.com/Example/Other.git")
    precondition(unrelated.browserToken == nil)
    precondition(https.browserAuthorization(for: ["fetch", repo.ssh]) == nil)
    precondition(https.browserAuthorization(for: ["rev-parse", "HEAD"]) == nil)
    for action in ["ls-remote", "fetch", "push"] {
      let auth = https.browserAuthorization(for: [action, repo.https])!
      precondition(auth.option == "--config-env=http.\(repo.https).extraHeader=DAYPICK_GIT_AUTH")
      precondition(auth.header == "Authorization: Basic " + Data("x-access-token:gho_repository".utf8).base64EncodedString())
    }
    let first = SampleWorkspace.blank("First"), second = SampleWorkspace.blank("Second")
    let pass = UUID().uuidString, payload = try OrderedJSON(encoding: [first, second]).json
    let git = try service.open(root, repo.https)
    let head = try git.push(Vault.seal(payload, password: pass), base: "")
    let result = try await guest.probeInvitation(path)
    precondition(result.address == repo.https && result.exists)
    let info = SyncInfo(address: result.address, needsPull: true)
    let catalog = try service.catalog(root: folder, address: repo.https, password: pass)
    precondition(catalog.directory.stories.map(\.id) == [first.id, second.id])
    for scenario in ["edited", "draft"] {
      let dir = root.appendingPathComponent("tutorial-" + scenario)
      let seed = Store(root: dir, syncService: service, memberService: member)
      let tutorial = seed.workspace!.space.id
      if scenario == "edited" {
        precondition(seed.change("new", ["name": "keep me", "day": "2027-01-01"]))
      }
      let local = Store(root: dir, syncService: service, memberService: member)
      if scenario == "draft" { local.draft = "preserve my draft" }
      try await local.updateStories(info, joining: [first.id], password: pass, expected: head)
      precondition(local.workspace!.initialSampleHash == nil)
      precondition(Set(local.workspace!.stories.map(\.id)) == [first.id, tutorial])
      local.select(tutorial)
      if scenario == "edited" { precondition(local.workspace!.space.tasks[0].title == "keep me") }
      else { precondition(local.draft == "preserve my draft") }
    }
    try await guest.updateStories(info, joining: [first.id], password: pass, expected: head)
    precondition(guest.workspace!.stories.map(\.id) == [first.id])
    let finalHead = try git.remoteHead()
    precondition(finalHead == head && guest.connections.count == 1 && guest.awaitingConnection.isEmpty)
    precondition(guest.workspace!.stories.contains { $0.id == first.id })
    precondition(!guest.workspace!.stories.contains { $0.id == second.id })
    let account = guest.inbox.viewer!
    precondition(guest.accountSignOut?.storyIDs == [first.id])
    // An older sync grant can be upgraded explicitly, without losing sync if GitHub grants only repo.
    let collaboration = oauth(.collaboration)
    await server.prepare([#"{"access_token":"gho_incomplete","token_type":"bearer","scope":"repo"}"#])
    do {
      try await guest.authorizeGitHub(collaboration) { _ in }
      fatalError("Missing read:org scope accepted")
    } catch {
      precondition(guest.browserAccountForCollaboration == nil && secrets.read("30") == "gho_repository")
    }
    try await guest.authorizeGitHub(collaboration) { _ in }
    precondition(guest.browserAccountForCollaboration == account && guest.profile.usesBrowser(for: repo.https))
    let shared = try Data(contentsOf: guest.file)
    let profile = try Data(contentsOf: folder.appendingPathComponent("collaboration.json"))
    for data in [shared, profile] {
      let text = String(decoding: data, as: UTF8.self)
      precondition(!text.contains("gho_") && !text.contains("private+device") && !text.contains("AB12-CD34"))
    }
    try guest.signOutGitHub()
    let reopened = client(), saved = try Data(contentsOf: guest.file)
    precondition(saved == shared && reopened.connections.count == 1 && passwords.read(repo.https) == pass)
    precondition(reopened.inbox.viewer == nil && secrets.read("30") == nil && reopened.profile.browserRepositories == nil)
    // A new session can still identify this invitation when OAuth isn't the Git transport.
    reopened.profile.browserAccount = account
    secrets.write("gho_login", for: "30")
    reopened.draft = "shared draft"
    try reopened.signOutAccount(reopened.accountSignOut!)
    let localOnly = client()
    precondition(localOnly.connections.isEmpty && localOnly.inbox.viewer == nil)
    precondition(localOnly.workspace!.stories.count == 1 && localOnly.workspace!.space.name == L("我的故事"))
    precondition(localOnly.workspace!.taskScope.tasks.isEmpty && !reopened.hasAnyTaskDraft)
    precondition(passwords.read(repo.https) == nil && secrets.read("30") == nil)
    let remoteAfterLogout = try git.remoteHead()
    precondition(remoteAfterLogout == head)

    // The login panel requests both repository permissions in a single device authorization.
    let combinedServer = DeviceServer(), combinedSecrets = RepositoryKeys(), memberSecrets = TestSecrets()
    let combinedMember = MemberService(browserSecrets: combinedSecrets, secrets: memberSecrets,
      invitationSecrets: TestSecrets()) { try await combinedServer.fetch($0) }
    let combinedFolder = root.appendingPathComponent("oauth-combined")
    let combined = Store(root: combinedFolder, syncService: service, memberService: combinedMember)
    let combinedAccess = GitHubOAuth(clientID: id, access: GitHubOAuth.signInAccess, fetch: combinedMember.fetch,
      wait: { await combinedServer.record($0) })
    try await combined.authorizeGitHub(combinedAccess) { precondition($0 == "AB12-CD34") }
    precondition(combined.profile.hasBrowserRepositoryAccess && combined.profile.browserRepositories == nil)
    precondition(combined.profile.browserAccess == .collaboration && combined.connections.isEmpty)
    let explicit = Store(root: root.appendingPathComponent("oauth-explicit"), syncService: service,
      memberService: combinedMember)
    explicit.profile = combined.profile
    let probed = try await explicit.probeWithLogin(repo)
    precondition(probed.address == repo.https && probed.exists && explicit.profile.usesBrowser(for: repo.https))
    precondition(!explicit.profile.usesBrowser(for: "https://github.com/Example/Other.git"))
    precondition(explicit.connections.isEmpty && combined.profile.browserRepositories == nil)
    combinedSecrets.write("ghp_not_supported", for: "30")
    do {
      _ = try await explicit.verifiedLoginToken(for: explicit.profile.browserAccount!)
      fatalError("Manual token must not be used for private releases or connections")
    } catch is MemberService.InvalidCredential {}
    combinedSecrets.write("gho_repository", for: "30")
    for original: Int64 in [30, 31] {
      let recovering = Store(root: root.appendingPathComponent("oauth-upgrade-\(original)"),
        syncService: service, memberService: combinedMember)
      precondition(recovering.setRepository((repo.https, false)))
      recovering.profile.oauthOnly = true
      recovering.profile.pendingLoginUpgrade = true
      recovering.profile.pendingBrowserRepositories = [repo.path.lowercased(): original, "example/orphan": original]
      do {
        _ = try recovering.syncService.open(root, repo.https)
        fatalError("Pending upgrade opened Git")
      } catch {}
      let simulated = DeviceServer()
      let restored = GitHubOAuth(clientID: id, access: .collaboration, fetch: { try await simulated.fetch($0) },
        wait: { await simulated.record($0) })
      try await recovering.authorizeGitHub(restored) { precondition($0 == "AB12-CD34") }
      precondition(recovering.profile.pendingLoginUpgrade == nil && recovering.profile.pendingBrowserRepositories == nil)
      precondition(recovering.profile.usesBrowser(for: repo.https) == (original == 30))
      precondition(!recovering.profile.usesBrowser(for: "https://github.com/Example/orphan.git"))
      if original != 30 {
        do {
          _ = try recovering.syncService.open(root, repo.https)
          fatalError("Wrong account could open Git")
        } catch {}
      }
    }
    let combinedRestarted = Store(root: combinedFolder, syncService: service, memberService: combinedMember)
    await combinedRestarted.inbox.refresh()
    precondition(combinedRestarted.inbox.items.count == 1)
    await combinedRestarted.respondToInvitation(.accept, to: combinedRestarted.inbox.items[0])
    try await combinedRestarted.authorizeGitHub(combinedAccess, repository: repo.path) { _ in
      fatalError("Joining prompted for a second device code")
    }
    let unrelatedRepo = try GitHubRepository("Example/Second")
    precondition(combinedRestarted.profile.usesBrowser(for: repo.https))
    precondition(!combinedRestarted.profile.usesBrowser(for: unrelatedRepo.https))
    do {
      try await combinedRestarted.authorizeGitHub(combinedAccess, repository: unrelatedRepo.path) { _ in }
      fatalError("Authorized a repository outside the confirmed connection")
    } catch {}
    combinedRestarted.profile.joinedRepositories = ["30": [repo.path, unrelatedRepo.path]]
    try await combinedRestarted.authorizeGitHub(combinedAccess, repository: unrelatedRepo.path) { _ in
      fatalError("A second repository prompted for another device code")
    }
    precondition(combinedRestarted.profile.usesBrowser(for: unrelatedRepo.https))
    precondition(combinedRestarted.profile.directory == nil)
    try await combinedRestarted.updateStories(info, joining: [first.id], password: pass, expected: head,
      verifyCollaboration: true)
    combinedRestarted.select(first.id)
    precondition(combinedRestarted.profile.directory?.usesBrowserAuthorization == true)
    let deviceRequests = await combinedServer.deviceRequests
    precondition(deviceRequests == 1 && combinedSecrets.read("30") == "gho_repository")
    await combinedServer.expireCredential()
    try await combinedRestarted.authorizeGitHub(combinedAccess, repository: unrelatedRepo.path) {
      precondition($0 == "AB12-CD34")
    }
    let renewedRequests = await combinedServer.deviceRequests
    precondition(renewedRequests == 2 && combinedRestarted.profile.usesBrowser(for: repo.https))

    let collaborationRestarted = Store(root: combinedFolder, syncService: service, memberService: combinedMember)
    precondition(collaborationRestarted.profile.directory?.usesBrowserAuthorization == true)
    let memberToken = try await collaborationRestarted.memberToken(for: repo)
    precondition(memberToken == .direct("gho_repository") && memberSecrets.readCount == 0)
    precondition(!collaborationRestarted.canReuseLoginForMembers(at: repo.https))
    // Simulate an already consented repository whose first roster fetch never finished.
    let savedProfile = collaborationRestarted.profile
    collaborationRestarted.profile.setDirectory(nil, for: repo, current: true)
    precondition(collaborationRestarted.canReuseLoginForMembers(at: repo.https))
    precondition(!collaborationRestarted.canReuseLoginForMembers(at: unrelatedRepo.https))
    collaborationRestarted.profile.browserCollaborationAccess = false
    precondition(!collaborationRestarted.canReuseLoginForMembers(at: repo.https))
    collaborationRestarted.profile.browserCollaborationAccess = true
    collaborationRestarted.profile.browserRepositories = nil
    precondition(!collaborationRestarted.canReuseLoginForMembers(at: repo.https))
    collaborationRestarted.profile = savedProfile
    collaborationRestarted.profile.setDirectory(nil, for: repo, current: true)
    try await collaborationRestarted.refreshMembers(usingBrowserAuthorization: true, for: repo.https)
    precondition(collaborationRestarted.profile.directory?.usesBrowserAuthorization == true)
    let afterReuse = await combinedServer.deviceRequests
    precondition(afterReuse == renewedRequests && memberSecrets.readCount == 0)
    try await collaborationRestarted.refreshMembers()
    await combinedServer.prepare(other: true)
    do {
      try await collaborationRestarted.refreshMembers()
      fatalError("An unexpected account replaced the verified collaborator")
    } catch {
      precondition(collaborationRestarted.verifiedViewer?.id == 30)
    }
    await combinedServer.prepare()
    do {
      _ = try await combinedMember.pending(repo, token: memberToken)
      fatalError("Reported outgoing invitation access for a non-admin")
    } catch is MemberService.OutgoingInvitationsUnavailable {}
    precondition(collaborationRestarted.profile.directory?.viewer.id == 30)

    await combinedServer.expireCredential()
    await collaborationRestarted.inbox.refresh()
    precondition(collaborationRestarted.inbox.needsBrowserReauthorization)
    let target = StoryTarget(address: repo.https, id: first.id)
    let beforeRenewal = try Data(contentsOf: collaborationRestarted.file)
    let approvals = collaborationRestarted.profile.browserRepositories
    for failure in [GitFailure.authorization, .denied, .network, .httpsCredentials] {
      let failing = SyncService(secrets: passwords) { _, _ in throw failure }
      let failed = Store(root: combinedFolder, syncService: failing, memberService: combinedMember)
      await failed.updateStory(target)
      guard let warning = failed.toast else { fatalError("Missing sync warning") }
      precondition(warning.kind == .warning && warning.text.contains(failure.localizedDescription))
      precondition(failed.panel == nil && failed.error == nil && !failed.busy)
      precondition(warning.interactive == (failure == .authorization))
      precondition(failed.beginToastRenewal(warning.id) == (failure == .authorization))
      precondition(!failed.beginToastRenewal(warning.id))
    }
    collaborationRestarted.showSyncFailure(MemberService.InvalidCredential())
    let stale = collaborationRestarted.toast!.id
    collaborationRestarted.showToast("next", kind: .success)
    precondition(!collaborationRestarted.beginToastRenewal(stale))
    collaborationRestarted.rejectedCredentials.insert(repo.https)
    try await collaborationRestarted.authorizeGitHub(combinedAccess, renew: true) { _ in }
    precondition(!collaborationRestarted.inbox.needsBrowserReauthorization)
    precondition(collaborationRestarted.rejectedCredentials.isEmpty)
    let afterRenewal = try Data(contentsOf: collaborationRestarted.file)
    precondition(beforeRenewal == afterRenewal && approvals == collaborationRestarted.profile.browserRepositories)
    await collaborationRestarted.inbox.refresh()
    precondition(!collaborationRestarted.inbox.needsBrowserReauthorization)
    try await collaborationRestarted.refreshMembers()
    try collaborationRestarted.clearMembers()
    precondition(collaborationRestarted.profile.directory == nil && collaborationRestarted.profile.usesBrowser(for: repo.https))
    let afterRemoval = Store(root: combinedFolder, syncService: service, memberService: combinedMember)
    precondition(!afterRemoval.canReuseLoginForMembers(at: repo.https))
    precondition(combinedSecrets.read("30") == "gho_repository" && memberSecrets.readCount == 0)
    do {
      try await collaborationRestarted.refreshMembers()
      fatalError("Used browser credentials without collaboration consent")
    } catch {}
    await combinedServer.denyCollaboratorList()
    do {
      try await collaborationRestarted.refreshMembers(usingBrowserAuthorization: true, for: repo.https)
      fatalError("A denied roster must not be saved as verified")
    } catch is Issue {
      precondition(collaborationRestarted.profile.directory == nil)
    }
    try await collaborationRestarted.updateStories(collaborationRestarted.sync, joining: [second.id], expected: head,
      verifyCollaboration: true)
    precondition(collaborationRestarted.workspace!.stories.contains { $0.id == second.id })
    precondition(collaborationRestarted.profile.directory == nil)
    print("Browser login, device flow, throttling, cancellation, account checks, selective join and logout passed")
  }

  static func checkAccountSignOut(_ root: URL) throws {
    let alice = GitHubMember(id: 31, login: "alice"), bob = GitHubMember(id: 32, login: "bob")
    let passwords = RepositoryKeys(), tokens = RepositoryKeys()
    let browsers = RepositoryKeys(), invitations = RepositoryKeys()
    let folder = root.appendingPathComponent("sign-out")
    func client(_ secrets: any SyncSecrets = tokens) -> Store {
      let members = MemberService(browserSecrets: browsers, secrets: secrets, invitationSecrets: invitations) { _ in
        fatalError("Sign out must not call GitHub")
      }
      let sync = SyncService(secrets: passwords) { _, _ in fatalError("Sign out must not open Git") }
      return Store(root: folder, syncService: sync, memberService: members)
    }
    let seed = client()
    let personal = seed.workspace!.space.id
    precondition(seed.accountSignOut == nil)
    func story(_ name: String) -> String {
      precondition(seed.change("project", ["name": name]))
      return seed.workspace!.space.id
    }
    let a = story("Alice"), b = story("Bob"), c = story("Browser"), unknown = story("Legacy")
    precondition(seed.change("newLine", ["space": a, "name": "Second line"]))
    precondition(seed.change("branch", ["name": "Private to Alice"]))
    let selection = seed.workspace!.selection
    let first = "git@github.com:Host/Team.git", second = "https://github.com/Host/Bob.git"
    let third = "https://github.com/Host/Browser.git", old = "git@github.com:alice/Legacy.git"
    for info in [
      SyncInfo(address: first, storyIDs: [a], leftStoryIDs: [personal], localIDs: [b: a]),
      SyncInfo(address: second, storyIDs: [b]), SyncInfo(address: third, storyIDs: [c]),
      SyncInfo(address: old, storyIDs: [unknown]),
    ] {
      precondition(seed.change("putConnection", ["sync": info.dictionary]))
      passwords.write("pass", for: info.address!)
    }
    seed.profile.browserAccount = alice
    seed.profile.browserRepositories = ["host/browser", "host/bob"]
    seed.profile.invitationAccount = alice
    seed.profile.joinedRepositories = ["31": ["Host/Pending"], "32": ["Host/Other"]]
    seed.profile.directory = MemberDirectory(path: "Host/Team", viewer: alice, members: [alice], fetched: Date())
    seed.profile.otherDirectories = [MemberDirectory(path: "Host/Bob", viewer: bob, members: [bob], fetched: Date())]
    try seed.profile.save(to: folder)
    browsers.write("browser", for: "31")
    invitations.write("invite", for: "31")
    invitations.write("other", for: "32")
    tokens.write("member", for: "Host/Team")
    tokens.write("other", for: "Host/Bob")
    let before = try Data(contentsOf: seed.file)
    struct RejectRemoval: SyncSecrets {
      func read(_ address: String) -> String? { "protected" }
      func write(_ password: String, for address: String) {}
      func remove(_ address: String) throws { throw Issue("mock failure") }
    }
    let failed = client(RejectRemoval())
    do {
      try failed.signOutAccount(failed.accountSignOut!)
      fatalError("Keychain failure ignored")
    } catch { precondition(error.localizedDescription == "mock failure") }
    let store = client()
    precondition(store.inbox.viewer == alice && store.connections.count == 4)
    precondition(browsers.read("31") == "browser" && invitations.read("31") == "invite" && passwords.read(first) == "pass")
    store.requestSignOut()
    let stale = store.pendingSignOut!
    store.pendingSignOut = nil
    precondition(store.connections.count == 4 && browsers.read("31") == "browser")
    store.profile.browserAccount = bob
    precondition((try? store.signOutAccount(stale)) == nil)
    store.profile.browserAccount = alice
    precondition((try? store.signOutAccount(stale)) == nil)
    let unchanged = try Data(contentsOf: store.file)
    precondition(before == unchanged)
    store.select(personal)
    store.draft = "local draft"
    store.tags = [TaskTag(name: "Local", color: "blue")]
    store.select(b)
    store.draft = "other draft"
    store.draftAssignees = [bob]
    store.select(c)
    store.draft = "browser draft"
    store.select(selection.repoId, selection.branchId)
    precondition(store.change("new", ["name": "unsynced", "day": "2027-01-01"], undo: "Undo"))
    store.draft = "active draft"
    let expected = try OrderedJSON(store.query("repos")).rows.filter { ![a, c].contains($0.storyID) }
    let target = store.accountSignOut!
    precondition(target.account == alice && target.addresses == [first, third] && target.storyIDs == [a, c])
    precondition(target.storyNames == ["Alice", "Browser"])
    store.busy = true
    precondition((try? store.signOutAccount(target)) == nil)
    store.busy = false
    try store.signOutAccount(target)
    store.undo()
    let kept = try OrderedJSON(store.query("repos")).rows
    precondition(kept == expected && store.notice == nil && store.workspace!.space.id == personal)
    precondition(store.draft == "local draft" && store.tags.first?.name == "Local")
    precondition(store.inbox.viewer == nil && store.profile.browserAccount == nil && store.profile.invitationAccount == nil)
    precondition(store.profile.joinedRepositories == ["32": ["Host/Other"]])
    precondition(store.connections.compactMap(\.address) == [second, old])
    precondition(passwords.read(first) == nil && passwords.read(third) == nil)
    precondition(passwords.read(second) == "pass" && passwords.read(old) == "pass")
    precondition(browsers.read("31") == nil && invitations.read("31") == nil && tokens.read("Host/Team") == nil)
    precondition(invitations.read("32") == "other" && tokens.read("Host/Bob") == "other")
    store.draft = ""
    store.tags = []
    store.select(b)
    precondition(store.draft == "other draft" && store.draftAssignees == [bob])
    store.draft = ""
    store.draftAssignees = []
    precondition(!store.hasAnyTaskDraft)
    let restarted = client()
    let saved = try OrderedJSON(restarted.query("repos")).rows
    precondition(saved == expected && restarted.accountSignOut == nil)
    restarted.profile.browserAccount = bob
    precondition(restarted.accountSignOut?.addresses == [second])
    try restarted.signOutAccount(restarted.accountSignOut!)
    precondition(restarted.connections.compactMap(\.address) == [old] && restarted.inbox.viewer == nil)
    precondition(restarted.workspace!.stories.map(\.id) == [personal, unknown])
    restarted.profile.browserAccount = alice
    restarted.profile.invitationAccount = alice
    invitations.write("invite", for: "31")
    restarted.draft = "keep"
    let local = try Data(contentsOf: restarted.file)
    try restarted.signOutAccount(restarted.accountSignOut!)
    let after = try Data(contentsOf: restarted.file)
    precondition(local == after && restarted.draft == "keep" && invitations.read("31") == nil)
    print("Account sign-out, stale confirmation, rollback, aliases, private and cross-account drafts passed")
  }
}

private actor RotationServer {
  enum Mode { case normal, offline, revoked, rejectAll, forbidden, logout }
  private var mode = Mode.normal
  private var rotations = 0
  private var requests = 0
  private var next = 0
  func set(_ mode: Mode) { self.mode = mode }
  func check(_ refreshes: Int, _ calls: Int) {
    precondition(refreshes == rotations && requests == calls, "refreshes \(rotations), API calls \(requests)")
  }

  func fetch(_ request: URLRequest, keys: TestSecrets) async throws -> (Data, URLResponse) {
    let url = request.url!
    var status = 200
    let body: String
    if url.host == "github.com" {
      precondition(url.absoluteString == "https://github.com/login/oauth/access_token")
      precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == nil)
      let form = String(decoding: request.httpBody!, as: UTF8.self)
      let fields = URLComponents(string: "?" + form)!.queryItems!
      precondition(Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value!) }) == [
        "client_id": "Ov23li1234567890abcd", "grant_type": "refresh_token", "refresh_token": "ghr_\(next)",
      ])
      rotations += 1
      try await Task.sleep(for: .milliseconds(30))
      if mode == .offline { throw URLError(.notConnectedToInternet) }
      if mode == .revoked {
        status = 400
        body = #"{"error":"bad_refresh_token"}"#
      } else {
        if mode == .logout { keys.remove("30") }
        next += 1
        body = #"{"access_token":"gho_\#(next)","expires_in":28800,"refresh_token":"ghr_\#(next)","refresh_token_expires_in":15897600,"scope":"repo,read:org","token_type":"bearer"}"#
      }
    } else {
      requests += 1
      precondition(url.host == "api.github.com" && url.path == "/user")
      let header = request.value(forHTTPHeaderField: "Authorization")!
      precondition(header == "Bearer gho_\(next)")
      if mode == .rejectAll || next == 1 { status = 401 }
      if mode == .forbidden { status = 403 }
      body = #"{"login":"guest","id":30}"#
    }
    return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }
}

extension RepositorySyncTests {
  static func checkRotation(_ root: URL) async throws {
    let keys = TestSecrets(), device = DeviceServer(), folder = root.appendingPathComponent("oauth-rotation")
    let login = MemberService(browserSecrets: keys) { try await device.fetch($0) }
    let store = Store(root: folder, memberService: login)
    let oauth = GitHubOAuth(clientID: "Ov23li1234567890abcd", access: .collaboration, fetch: login.fetch,
      wait: { await device.record($0) })
    await device.prepare([#"{"access_token":"\#(DeviceServer.repositoryCredential)","expires_in":60,"refresh_token":"ghr_0","refresh_token_expires_in":15897600,"token_type":"bearer","scope":"repo,read:org"}"#])
    try await store.authorizeGitHub(oauth) { _ in }
    let repo = try GitHubRepository("Example/Invited")
    store.profile.allowBrowser(for: repo)
    try store.profile.save(to: folder)
    for file in [store.file, folder.appendingPathComponent("collaboration.json")] {
      let text = try String(contentsOf: file, encoding: .utf8)
      precondition(!text.contains("gho_") && !text.contains("ghr_"))
    }

    // Restart with only the keychain and saved profile. All callers share one rotation.
    let server = RotationServer()
    let member = MemberService(browserSecrets: keys) { try await server.fetch($0, keys: keys) }
    let resumed = Store(root: folder, memberService: member)
    let token = try await member.browserCredential(for: 30, interactive: false)
    try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 0..<8 { group.addTask { try await member.sessions.resolve(token, service: member) } }
      for try await result in group { precondition(result == "gho_1") }
    }
    await server.check(1, 0)
    let viewer = try await member.viewer(token: token)
    precondition(viewer.id == 30)
    await server.check(2, 2)
    let newer = try await member.sessions.resolve(token, service: member, rejected: "gho_1")
    precondition(newer == "gho_2")

    let git = try resumed.syncService.open(folder, repo.https)
    let used = try await gitWork {
      var attempts = [String]()
      try git.withAuthorization(for: ["fetch", repo.https]) { attempt in
        attempts.append(attempt.browserToken!)
        if attempts.count == 1 { throw GitFailure.authorization }
      }
      return attempts
    }
    precondition(used == ["gho_2", "gho_3"])
    await server.check(3, 2)
    await server.set(.forbidden)
    do { _ = try await member.viewer(token: token); fatalError("403 accepted") } catch is Issue {}
    await server.check(3, 3)
    await server.set(.rejectAll)
    do { _ = try await member.viewer(token: token); fatalError("second 401 accepted") }
    catch is MemberService.InvalidCredential {}
    await server.check(4, 5)

    let saved = keys.read("30")!
    await server.set(.offline)
    do { _ = try await member.sessions.resolve(token, service: member, rejected: "gho_4"); fatalError() }
    catch let error as URLError { precondition(error.code == .notConnectedToInternet) }
    precondition(keys.read("30") == saved)
    await server.set(.logout)
    do { _ = try await member.sessions.resolve(token, service: member, rejected: "gho_4"); fatalError() }
    catch is MemberService.InvalidCredential {}
    precondition(keys.read("30") == nil)
    await server.check(6, 5)

    let revoked = RotationServer()
    await revoked.set(.revoked)
    let invalid = MemberService(browserSecrets: keys) { try await revoked.fetch($0, keys: keys) }
    let old = GitHubOAuth.Session(id: UUID(), clientID: oauth.clientID, access: .collaboration,
      token: "gho_expired", expires: .distantPast, refreshToken: "ghr_0", refreshExpires: .distantFuture)
    keys.write(try old.encoded(), for: "30")
    let inbox = Store(root: folder, memberService: invalid).inbox
    for _ in 0..<2 { await inbox.refresh(allowingKeychainInteraction: false) }
    precondition(inbox.needsBrowserReauthorization)
    await revoked.check(1, 0)
  }
}
