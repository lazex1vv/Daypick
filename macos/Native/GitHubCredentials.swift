import Foundation

// Only an already verified, saved login may rotate. A device login being
// verified must never fall back to a different credential on a 401.
enum GitHubCredential: Equatable, Sendable {
  case direct(String)
  case saved(account: String, id: UUID)
}

actor GitHubSessions {
  private var rotations = [UUID: Task<String, Error>]()
  private var invalid = Set<UUID>()

  func resolve(_ credential: GitHubCredential, service: MemberService, rejected: String? = nil) async throws -> String {
    switch credential {
    case .direct(let token):
      guard rejected == nil, GitHubOAuth.validToken(token) else { throw GitHubOAuth.InvalidCredential() }
      return token
    case .saved(let key, let id):
      guard !invalid.contains(id) else { throw GitHubOAuth.InvalidCredential() }
      if let active = rotations[id] { return try await active.value }
      let secrets = service.browserSecrets
      guard let previous = try secrets.read(key, allowingInteraction: false),
        let session = try? JSONDecoder().decode(GitHubOAuth.Session.self, from: Data(previous.utf8)),
        session.id == id, GitHubOAuth.validToken(session.token) else { throw GitHubOAuth.InvalidCredential() }
      // A concurrent request may have rotated the rejected token already.
      if let rejected {
        if rejected != session.token { return session.token }
      } else if session.expires.timeIntervalSinceNow > 300 {
        return session.token
      }
      // Finish persisting both tokens even if the original caller goes away.
      let task = Task {
        let oauth = GitHubOAuth(clientID: session.clientID, access: session.access, fetch: service.fetch)
        let next = try await oauth.refresh(session)
        guard try secrets.replace(previous, with: next.encoded(), for: key) else {
          throw GitHubOAuth.InvalidCredential()
        }
        return next.token
      }
      rotations[id] = task
      defer { rotations[id] = nil }
      do { return try await task.value }
      catch is GitHubOAuth.InvalidCredential {
        invalid.insert(id)
        throw GitHubOAuth.InvalidCredential()
      }
    }
  }
}

extension MemberService {
  func credential(for id: Int64, interactive: Bool) throws -> GitHubCredential {
    let key = String(id)
    let value: String?
    do { value = try browserSecrets.read(key, allowingInteraction: interactive) }
    catch { throw Issue(L("无法从本机钥匙串读取 GitHub 令牌。")) }
    guard let value else { throw InvalidCredential() }
    if GitHubOAuth.validToken(value) { return .direct(value) }
    guard let session = try? JSONDecoder().decode(GitHubOAuth.Session.self, from: Data(value.utf8)) else {
      throw InvalidCredential()
    }
    return .saved(account: key, id: session.id)
  }

  func browserCredential(for id: Int64, interactive: Bool = true) async throws -> GitHubCredential {
    try await Task.detached { try credential(for: id, interactive: interactive) }.value
  }

  func authorize(_ git: inout GitStore, with credential: GitHubCredential) {
    switch credential {
    case .direct(let token): git.browserToken = token
    case .saved:
      git.resolveBrowserToken = { rejected in
        let result = GitTokenResult()
        Task.detached {
          do { result.finish(.success(try await sessions.resolve(credential, service: self, rejected: rejected))) }
          catch is InvalidCredential { result.finish(.failure(GitFailure.authorization)) }
          catch { result.finish(.failure(error)) }
        }
        return try result.wait()
      }
    }
  }
}

// Only the synchronous Git worker waits here. HTTP and rotation stay async.
private final class GitTokenResult: @unchecked Sendable {
  private let ready = DispatchSemaphore(value: 0)
  private var result: Result<String, Error>?
  func finish(_ result: Result<String, Error>) {
    self.result = result
    ready.signal()
  }
  func wait() throws -> String {
    ready.wait()
    return try result!.get()
  }
}
