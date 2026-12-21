import Foundation

/// GitHub OAuth device authorization. Only the short user code goes to the UI.
struct GitHubOAuth: Sendable {
  enum Access: String, Codable, Sendable {
    case invitations = "repo:invite"
    case repository = "repo"
    case collaboration = "repo read:org"

    func isGranted(by scope: String) -> Bool {
      let scopes = Set(scope.split { $0 == "," || $0.isWhitespace })
      switch self {
      case .invitations: return scopes.contains("repo:invite") || scopes.contains("repo")
      case .repository: return scopes.contains("repo")
      case .collaboration:
        return scopes.contains("repo") && !scopes.isDisjoint(with: ["read:org", "write:org", "admin:org"])
      }
    }
  }
  struct InvalidCredential: LocalizedError {
    var errorDescription: String? { L("GitHub 令牌无效或已过期，请重新验证。") }
  }

  // Persist the entire rotating pair in one account entry. A new device login
  // gets a new ID, even when the user signs back in to the same account.
  struct Session: Codable, Sendable {
    let id: UUID
    let clientID: String
    let access: Access
    let token: String
    let expires: Date
    let refreshToken: String
    let refreshExpires: Date

    func encoded() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
  }

  struct Grant {
    let token: String
    let session: Session?
  }

  static func validToken(_ token: String, prefix: String = "gho_") -> Bool {
    token.hasPrefix(prefix) && token.count > prefix.count && !token.contains(where: \.isWhitespace)
  }

  static let signInAccess: Access = .collaboration
  static let verificationURL = URL(string: "https://github.com/login/device")!
  static var bundledID: String {
    Bundle.main.object(forInfoDictionaryKey: "DaypickGitHubClientID") as? String ?? ""
  }

  static func validID(_ id: String) -> Bool {
    (12...32).contains(id.utf8.count) && id.utf8.allSatisfy {
      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
    }
  }

  let clientID: String
  let access: Access
  let fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse)
  var wait: @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

  private struct Reply: Decodable {
    let error, user_code, device_code, verification_uri: String?
    let expires_in, interval: Int?
    let access_token, token_type, scope, refresh_token: String?
    let refresh_token_expires_in: Int?
  }

  private var invalid: Issue { Issue(L("GitHub 授权响应无效，请重试。")) }
  private var expired: Issue { Issue(L("验证码已过期，请重新登录。")) }

  private func post(_ path: String, _ fields: [String: String]) async throws -> Reply {
    try Task.checkCancellation()
    var request = URLRequest(url: URL(string: "https://github.com/login/" + path)!,
      cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue("Daypick", forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var form = URLComponents()
    form.queryItems = [URLQueryItem(name: "client_id", value: clientID)] +
      fields.map { URLQueryItem(name: $0.key, value: $0.value) }
    request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    let (data, response) = try await fetch(request)
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse, http.url == request.url else { throw invalid }
    if http.statusCode == 429 { throw Issue(L("GitHub 请求次数已达上限，请稍后重试。")) }
    let rotating = fields["grant_type"] == "refresh_token"
    if rotating && http.statusCode == 401 { throw InvalidCredential() }
    guard data.count <= 32_768, let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw invalid }
    switch reply.error {
    case "bad_refresh_token" where rotating && http.statusCode < 500: throw InvalidCredential()
    case "access_denied": throw Issue(L("已取消 GitHub 授权。"))
    case "expired_token": throw expired
    case "device_flow_disabled", "incorrect_client_credentials":
      throw Issue(L("请核对 Client ID，并在 GitHub OAuth App 中启用 Device Flow。"))
    case "authorization_pending", "slow_down", nil: break
    default: throw invalid
    }
    guard http.statusCode == 200 || (http.statusCode == 400 && reply.error != nil) else { throw invalid }
    return reply
  }

  func authorize(showCode: @MainActor (String) -> Void) async throws -> Grant {
    guard Self.validID(clientID) else {
      throw Issue(L("请核对 Client ID，并在 GitHub OAuth App 中启用 Device Flow。"))
    }
    let start = ContinuousClock.now
    let grant = try await post("device/code", ["scope": access.rawValue + " offline_access"])
    guard grant.error == nil, grant.verification_uri == Self.verificationURL.absoluteString,
      let code = grant.user_code, code.range(of: #"^[A-Z0-9]{4}-[A-Z0-9]{4}$"#, options: .regularExpression) != nil,
      let device = grant.device_code, !device.isEmpty,
      let lifetime = grant.expires_in, (1...3600).contains(lifetime),
      var interval = grant.interval, (1...lifetime).contains(interval)
    else { throw invalid }
    let deadline = start.advanced(by: .seconds(lifetime))
    await showCode(code)
    while ContinuousClock.now < deadline {
      try Task.checkCancellation()
      guard ContinuousClock.now.advanced(by: .seconds(interval)) < deadline else { throw expired }
      try await wait(interval)
      guard ContinuousClock.now < deadline else { throw expired }
      let result = try await post("oauth/access_token", [
        "device_code": device, "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
      ])
      guard ContinuousClock.now < deadline else { throw expired }
      if result.error == "authorization_pending" { continue }
      if result.error == "slow_down" {
        interval = max(interval + 5, result.interval ?? 0)
        guard interval <= lifetime else { throw expired }
        continue
      }
      return try parseGrant(result, id: UUID())
    }
    throw expired
  }

  private func parseGrant(_ result: Reply, id: UUID) throws -> Grant {
    guard result.error == nil, result.token_type?.lowercased() == "bearer",
      let token = result.access_token, Self.validToken(token) else { throw invalid }
    guard access.isGranted(by: result.scope ?? "") else {
      throw Issue(L("GitHub 未授予所需权限，请重新授权。"))
    }
    if result.expires_in == nil, result.refresh_token == nil, result.refresh_token_expires_in == nil {
      return Grant(token: token, session: nil)
    }
    guard let lifetime = result.expires_in, lifetime > 0,
      let refresh = result.refresh_token, Self.validToken(refresh, prefix: "ghr_"),
      let refreshLifetime = result.refresh_token_expires_in, refreshLifetime > 0 else { throw invalid }
    let now = Date.now
    let session = Session(id: id, clientID: clientID, access: access, token: token,
      expires: now.addingTimeInterval(Double(lifetime)), refreshToken: refresh,
      refreshExpires: now.addingTimeInterval(Double(refreshLifetime)))
    return Grant(token: token, session: session)
  }

  func refresh(_ session: Session) async throws -> Session {
    guard session.refreshExpires > .now, Self.validID(clientID),
      Self.validToken(session.refreshToken, prefix: "ghr_") else { throw InvalidCredential() }
    let result = try await post("oauth/access_token", [
      "grant_type": "refresh_token", "refresh_token": session.refreshToken,
    ])
    guard let scope = result.scope, access.isGranted(by: scope),
      let next = try parseGrant(result, id: session.id).session else { throw InvalidCredential() }
    return next
  }
}
