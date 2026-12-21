import CryptoKit
import Foundation

struct Issue: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct GitHubRepository: Equatable {
  let owner: String
  let name: String
  var path: String { "\(owner)/\(name)" }
  var ssh: String { "git@github.com:\(path).git" }
  var https: String { "https://github.com/\(path).git" }
  var webURL: URL { URL(string: "https://github.com/\(path)")! }
  var avatarURL: URL { URL(string: "https://github.com/\(owner).png?size=80")! }

  init(_ input: String) throws {
    let pattern =
      #"^(?:https://github\.com/|git@github\.com:)?([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9_.-]{1,104})/?$"#
    let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let match = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]).firstMatch(
        in: input, range: NSRange(input.startIndex..., in: input)),
      let owner = Range(match.range(at: 1), in: input),
      let name = Range(match.range(at: 2), in: input)
    else {
      throw Issue(L("请输入「所有者/仓库名」或 GitHub 仓库地址，不要包含密码或令牌。"))
    }
    var repo = String(input[name])
    if repo.hasSuffix(".git") { repo.removeLast(4) }
    guard !["", ".", ".."].contains(repo) else { throw Issue(L("仓库名称无效。")) }
    guard repo.count <= 100 else { throw Issue(L("仓库名称过长。")) }
    self.owner = String(input[owner])
    self.name = repo
  }
}

// /usr/bin/git can be a launcher even on a Mac with no developer tools.
// Never invoke that launcher from a background check before a real Git is available.
enum GitTools {
  static func available() -> Bool {
    guard let directory = try? select("--print-path") else { return false }
    return available(developerDirectory: directory, executable: FileManager.default.isExecutableFile(atPath:))
  }

  static func available(developerDirectory: String, executable: (String) -> Bool) -> Bool {
    guard developerDirectory.hasPrefix("/"), executable("/usr/bin/git") else { return false }
    let git = URL(fileURLWithPath: developerDirectory).appendingPathComponent("usr/bin/git")
    return executable(git.path)
  }

  static func requestInstallation() throws {
    _ = try select("--install")
  }

  private static func select(_ argument: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    process.arguments = [argument]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw Issue(L("无法启动系统安装器。请检查「系统设置 → 通用 → 软件更新」，或从 Apple 下载命令行工具。"))
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// Git runs in the C locale. Never surface stderr: it may include URLs or credentials.
enum GitFailure: LocalizedError {
  case authorization, httpsCredentials, sshKey, hostKey, denied, notFound
  case dns, timeout, network, tls, rateLimit, server, cache, revision, read, write

  var errorDescription: String? {
    switch self {
    case .authorization: L("GitHub 登录已失效。")
    case .httpsCredentials: L("GitHub 未接受本机的 HTTPS 凭据。")
    case .sshKey: L("SSH 验证失败，请检查密钥和仓库权限。")
    case .hostKey: L("无法验证 GitHub 的 SSH 主机密钥。")
    case .denied: L("GitHub 拒绝访问，请检查仓库或组织权限。")
    case .notFound: L("找不到仓库或没有读取权限。")
    case .dns: L("无法解析 GitHub 地址，请检查网络或 DNS。")
    case .timeout: L("连接 GitHub 超时，请稍后重试。")
    case .network: L("无法连接 GitHub，请检查网络或代理。")
    case .tls: L("无法验证 GitHub 的安全连接，请检查证书或代理。")
    case .server: L("GitHub 服务暂时不可用，请稍后重试。")
    case .cache: L("无法读写本机 Git 缓存，请检查磁盘空间和权限。")
    case .revision: L("找不到同步版本，请确认仓库历史是否已更改。")
    case .read: L("Git 读取仓库失败，请稍后重试。")
    case .write: L("Git 提交更新失败，请稍后重试。")
    case .rateLimit: L("GitHub 请求次数已达上限，请稍后重试。")
    }
  }

  static func classify(_ diagnostic: String, operation: String, browserAuth: Bool) -> Self {
    let text = diagnostic.lowercased()
    func has(_ patterns: String...) -> Bool { patterns.contains(where: text.contains) }
    func http(_ code: Int) -> Bool {
      has("returned error: \(code)", "http \(code)", "http/2 \(code)", "http/1.1 \(code)")
    }
    if has("no space left", "disk quota", "read-only file system", "unable to create", "cannot lock ref",
           "insufficient permission for adding an object", "unable to write", "index.lock") { return .cache }
    guard ["ls-remote", "fetch", "push"].contains(operation) else { return .cache }
    if has("host key verification failed", "remote host identification has changed") { return .hostKey }
    if has("permission denied (publickey", "no supported authentication methods") { return .sshKey }
    if has("could not resolve host", "could not resolve hostname", "name or service not known") { return .dns }
    if has("timed out", "timeout", "operation too slow") || http(408) { return .timeout }
    if has("certificate", "ssl connect error", "tls handshake", "ssl_connect") { return .tls }
    if http(429) || has("rate limit", "too many requests") { return .rateLimit }
    if http(404) || has("repository not found") { return .notFound }
    if http(403) || has("write access to repository not granted", "denied to ", "saml sso") { return .denied }
    if http(401) || has("authentication failed", "invalid username or token", "bad credentials",
                        "could not read username", "could not read password", "terminal prompts disabled") {
      return browserAuth ? .authorization : .httpsCredentials
    }
    if has("returned error: 5", "http 5", "internal server error", "service unavailable") { return .server }
    if has("failed to connect", "couldn't connect", "could not resolve proxy", "network is unreachable",
           "connection refused", "connection reset", "connection closed", "early eof", "proxy connect",
           "unable to access") { return .network }
    if has("not our ref", "unadvertised object", "couldn't find remote ref") { return .revision }
    return operation == "push" ? .write : .read
  }
}

// Drain concurrently with stdout so neither pipe can stall the child.
private final class GitDiagnostics: @unchecked Sendable {
  private let finished = DispatchGroup()
  private var bytes = Data()

  init(_ file: FileHandle) {
    finished.enter()
    DispatchQueue.global().async { [self] in
      defer { finished.leave() }
      while true {
        let chunk = file.readData(ofLength: 8192)
        if chunk.isEmpty { break }
        bytes.append(chunk.prefix(16384 - bytes.count))
      }
    }
  }

  func read() -> String {
    finished.wait()
    return String(decoding: bytes, as: UTF8.self)
  }
}

struct GitStore {
  private static let cacheInit = NSLock()
  static let branch = "refs/heads/daypick-sync"
  static let filename = "daypick.enc"
  let folder: URL
  let remote: String
  var browserToken: String?
  var resolveBrowserToken: (@Sendable (_ rejected: String?) throws -> String)?

  #if DAYPICK_TEST
  static func connect(input: String, open: (String) throws -> GitStore) throws
    -> (address: String, needsPull: Bool)
  {
    let target = try probe(input: input, open: open)
    if target.exists { _ = try target.git.readSnapshot() }
    return (target.address, target.exists)
  }

  // Only retry transport errors over HTTPS. A bad snapshot or passphrase must not trigger a fallback.
  static func probe(input: String, open: (String) throws -> GitStore) throws
    -> (address: String, git: GitStore, exists: Bool)
  {
    let repo = try GitHubRepository(input)
    var address = repo.ssh
    var git = try open(address)
    let exists: Bool
    do {
      exists = try git.hasSnapshot()
    } catch {
      if input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("git@") {
        throw error
      }
      address = repo.https
      git = try open(address)
      exists = try git.hasSnapshot()
    }
    return (address, git, exists)
  }
  #endif

  init(root: URL, address: String) throws {
    let repo = try GitHubRepository(address)
    let url = address == repo.https ? repo.https : repo.ssh
    let id = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    try self.init(folder: root.appendingPathComponent("GitCache/" + id), remote: url)
  }
  // The local transport is only available to the isolated integration tests.
  init(folder: URL, remote: String) throws {
    #if !DAYPICK_TEST
      let repo = try GitHubRepository(remote)
      guard remote == repo.ssh || remote == repo.https else { throw Issue(L("仓库地址无效。")) }
    #endif
    guard GitTools.available() else {
      throw Issue(L("未检测到系统 Git。请打开「GitHub 仓库同步」安装命令行工具。"))
    }
    self.folder = folder
    self.remote = remote
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // The first manual submit and the ref monitor can open this cache together.
    try Self.cacheInit.withLock {
      if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("HEAD").path) {
        _ = try run(["init", "--bare", "--quiet", "--template="])
      }
    }
  }
  // Keep authorization out of argv, git config, URLs and the system credential helper.
  private func usesRemote(_ args: [String]) -> Bool {
    remote.hasPrefix("https://github.com/") && args.contains(remote)
      && ["ls-remote", "fetch", "push"].contains(args.first ?? "")
  }

  func browserAuthorization(for args: [String]) -> (option: String, header: String)? {
    guard let browserToken, usesRemote(args) else { return nil }
    let value = Data("x-access-token:\(browserToken)".utf8).base64EncodedString()
    return ("--config-env=http.\(remote).extraHeader=DAYPICK_GIT_AUTH", "Authorization: Basic " + value)
  }

  @discardableResult
  private func run(_ args: [String], input: Data? = nil) throws -> Data {
    try withAuthorization(for: args) { try $0.runOnce(args, input: input) }
  }

  func withAuthorization<T>(for args: [String], perform: (GitStore) throws -> T) throws -> T {
    guard usesRemote(args), let resolveBrowserToken else { return try perform(self) }
    var attempt = self
    attempt.resolveBrowserToken = nil
    let token = try resolveBrowserToken(nil)
    attempt.browserToken = token
    do { return try perform(attempt) }
    catch GitFailure.authorization {
      attempt.browserToken = try resolveBrowserToken(token)
      return try perform(attempt)
    }
  }

  private func runOnce(_ args: [String], input: Data?) throws -> Data {
    let process = Process()
    process.currentDirectoryURL = folder
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = [
      "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never", "-c",
      "protocol.ssh.allow=always",
    ]
    if remote.hasPrefix("https://github.com/") {
      // Git may request "store" or "erase" after authentication. Never change existing credentials.
      process.arguments?.append(contentsOf: [
        "-c", "protocol.https.allow=always", "-c", "http.followRedirects=false",
        "-c", "http.lowSpeedLimit=1", "-c", "http.lowSpeedTime=30",
        "-c", "credential.helper=",
      ])
      if browserToken == nil {
        process.arguments?.append(contentsOf: ["-c",
          #"credential.helper=!f() { if test "$1" = get; then git credential-osxkeychain get; fi; }; f"#])
      }
    }
    #if DAYPICK_TEST
      process.arguments?.append(contentsOf: ["-c", "protocol.file.allow=always"])
    #endif
    var env = [
      "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
      "GIT_SSH_COMMAND":
        "/usr/bin/ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=12 -o ServerAliveInterval=12 -o ServerAliveCountMax=2",
      "GIT_AUTHOR_NAME": "Daypick", "GIT_COMMITTER_NAME": "Daypick",
      "GIT_AUTHOR_EMAIL": "sync@daypick.invalid", "GIT_COMMITTER_EMAIL": "sync@daypick.invalid",
    ]
    env["SSH_AUTH_SOCK"] = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
    let authorization = browserAuthorization(for: args)
    if let authorization {
      env["DAYPICK_GIT_AUTH"] = authorization.header
      process.arguments?.append(authorization.option)
    }
    process.arguments?.append(contentsOf: args)
    process.environment = env
    let out = Pipe()
    let err = Pipe()
    let stdin = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = input == nil ? FileHandle.nullDevice : stdin.fileHandleForReading
    do { try process.run() } catch { throw Issue(L("请检查本机 Git 和命令行工具是否可用。")) }
    let errors = GitDiagnostics(err.fileHandleForReading)
    if let input {
      try stdin.fileHandleForWriting.write(contentsOf: input)
      try stdin.fileHandleForWriting.close()
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw GitFailure.classify(errors.read(), operation: args.first ?? "", browserAuth: authorization != nil)
    }
    return data
  }
  private func text(_ args: [String], input: Data? = nil) throws -> String {
    String(decoding: try run(args, input: input), as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
  }
  static func envelope(_ bytes: Data) throws {
    guard bytes.count > 48, bytes.count <= 32 * 1024 * 1024, bytes.starts(with: Data("DPK1".utf8))
    else { throw Issue(L("仅支持 32 MB 以内的 Daypick 加密文件。")) }
  }
  func versionTags() throws -> [String] {
    let refs = try text(["ls-remote", "--tags", "--refs", remote])
    return refs.split(separator: "\n").compactMap { line in
      let fields = line.split(separator: "\t")
      guard fields.count == 2, fields[1].hasPrefix("refs/tags/") else { return nil }
      return String(fields[1].dropFirst("refs/tags/".count))
    }
  }

  func remoteHead() throws -> String? {
    let refs = try text(["ls-remote", "--refs", remote, Self.branch])
    if refs.isEmpty { return nil }
    let parts = refs.split(separator: "\t")
    guard parts.count == 2, parts[1] == Self.branch,
      parts[0].range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil
    else { throw Issue(L("无法确认仓库版本。")) }
    return String(parts[0])
  }
  func hasSnapshot() throws -> Bool { try remoteHead() != nil }
  #if DAYPICK_TEST
  func fetch() throws -> [String: String] {
    guard try hasSnapshot() else { return ["head": ""] }
    return try readSnapshot()
  }
  func readSnapshot() throws -> [String: String] {
    try run(["fetch", "--quiet", "--no-tags", "--depth=1", remote, Self.branch])
    let head = try text(["rev-parse", "--verify", "FETCH_HEAD^{commit}"])
    let bytes = try snapshotData(at: head)
    return ["head": head, "data": bytes.base64EncodedString()]
  }
  #endif

  // A depth-one fetch may leave the previous snapshot only in the local object
  // cache. Recover just that commit if needed, without disturbing FETCH_HEAD.
  func baseSnapshot(_ head: String) throws -> Data {
    guard head.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil
    else { throw Issue(L("上次同步的版本号无效。")) }
    if (try? run(["cat-file", "-e", head + "^{commit}"])) == nil {
      try run(["fetch", "--quiet", "--no-tags", "--depth=1", "--no-write-fetch-head", remote, head])
    }
    return try snapshotData(at: head)
  }

  private func snapshotData(at head: String) throws -> Data {
    let path = head + ":" + Self.filename
    guard try text(["ls-tree", "--name-only", head]) == Self.filename,
      let size = Int(try text(["cat-file", "-s", path])), size <= 32 * 1024 * 1024
    else { throw Issue(L("远端分支包含其他文件或格式不匹配，已停止同步。")) }
    let bytes = try run(["cat-file", "blob", path])
    try Self.envelope(bytes)
    return bytes
  }
  #if DAYPICK_TEST
  func push(_ bytes: Data, base: String) throws -> String {
    try Self.envelope(bytes)
    if !base.isEmpty {
      guard base.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
        try text(["rev-parse", "--verify", "FETCH_HEAD^{commit}"]) == base
      else { throw Issue(L("远端已变化，请重新拉取。")) }
    }
    let head = try encryptedCommit(bytes, parent: base)
    try publish(head, base: base)
    return head
  }
  #endif

  // Build a private chain locally. Only the final encrypted directory is ever
  // advertised as the branch head, guarded by the exact head that we read.
  func encryptedCommit(_ bytes: Data, parent base: String) throws -> String {
    try Self.envelope(bytes)
    guard base.isEmpty || Self.validObject(base) else { throw Issue(L("仓库状态已变更。")) }
    let blob = try text(["hash-object", "-w", "--stdin"], input: bytes)
    let tree = try text(["mktree"], input: Data("100644 blob \(blob)\t\(Self.filename)\n".utf8))
    return try text(
      ["commit-tree", tree] + (base.isEmpty ? [] : ["-p", base]) + ["-m", "Encrypted snapshot"])
  }

  static func validObject(_ id: String) -> Bool {
    id.utf8.count == 40 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  func publish(_ head: String, base: String) throws {
    guard Self.validObject(head), base.isEmpty || Self.validObject(base) else { throw Issue(L("仓库状态已变更。")) }
    try run([
      "push", "--quiet", "--force-with-lease=" + Self.branch + ":" + base, remote,
      head + ":" + Self.branch,
    ])
  }
}
