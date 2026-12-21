import Foundation

@main struct GitTests {
  static func main() throws {
    let cases: [(String, GitFailure)] = [
      ("fatal: unable to access 'https://github.com/Example/Repo': The requested URL returned error: 401", .authorization),
      ("remote: Invalid username or token.\nfatal: Authentication failed", .authorization),
      ("fatal: could not read Username for 'https://github.com': terminal prompts disabled", .authorization),
      ("remote: Repository not found.\nfatal: Authentication failed", .notFound),
      ("error: RPC failed; HTTP 403 curl 22", .denied),
      ("remote: Write access to repository not granted.", .denied),
      ("fatal: unable to access '…': The requested URL returned error: 404", .notFound),
      ("fatal: unable to access '…': Could not resolve host: github.com", .dns),
      ("Failed to connect to github.com port 443: Operation timed out", .timeout),
      ("Failed to connect to github.com port 443: Connection refused", .network),
      ("SSL certificate problem: unable to get local issuer certificate", .tls),
      ("Host key verification failed.", .hostKey), ("Permission denied (publickey).", .sshKey),
      ("returned error: 429", .rateLimit), ("HTTP 503", .server),
      ("No space left on device", .cache), ("upload-pack: not our ref", .revision),
      ("unexpected failure", .read),
    ]
    for (diagnostic, expected) in cases {
      let result = GitFailure.classify(diagnostic + " private-marker", operation: "fetch", browserAuth: true)
      precondition(result == expected && !result.localizedDescription.contains("private-marker"), diagnostic)
    }
    precondition(GitFailure.classify("HTTP 401", operation: "ls-remote", browserAuth: false) == .httpsCredentials)
    precondition(GitFailure.classify("HTTP 401", operation: "push", browserAuth: true) == .authorization)
    precondition(GitFailure.classify("", operation: "push", browserAuth: true) == .write)
    precondition(GitFailure.classify("", operation: "cat-file", browserAuth: false) == .cache)
    print("Git failure classification and redaction passed")
    let developer = "/Library/Developer/CommandLineTools"
    let shimOnly = { (path: String) in path == "/usr/bin/git" }
    precondition(!GitTools.available(developerDirectory: developer, executable: shimOnly))
    precondition(!GitTools.available(developerDirectory: "", executable: { _ in true }))
    for path in [developer, "/Applications/Xcode.app/Contents/Developer"] {
      let installed = Set(["/usr/bin/git", path + "/usr/bin/git"])
      precondition(GitTools.available(developerDirectory: path, executable: installed.contains))
    }
    print("Git launcher, missing developer tools, Command Line Tools and Xcode detection passed")
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let pass = "test-only-daypick"
    for label in ["A", "B", "C"] {
      var lines = SampleWorkspace.make(today: "2026-12-14")
      lines[0].name = "private-demo-" + label
      let encrypted = try Vault.seal(OrderedJSON(encoding: lines).json, password: pass)
      try encrypted.write(to: root.appendingPathComponent(label + ".enc"))
    }
    func data(_ name: String) throws -> Data {
      try Data(contentsOf: root.appendingPathComponent(name + ".enc"))
    }
    func store(_ name: String) throws -> GitStore {
      try GitStore(
        folder: root.appendingPathComponent(name),
        remote: root.appendingPathComponent("remote.git").path)
    }
    func rejected(_ work: () throws -> Void) {
      do {
        try work()
        fatalError("Operation was not rejected")
      } catch {}
    }
    for value in [
      "https://name:token@github.com/abc/def", "file:///private/tmp/other",
      "git@invalid.com:abc/def", "https://github.com/X/../key", "-oProxyCommand",
      "https://github.com/X/Y?token=x", "https://notgithub.com/X/Y", "foo/.git", "foo/..",
      "foo/bar/tree/main", "bad owner/test", "git@github.com:owner/repo#main", "name/ab\nc",
    ] {
      rejected { _ = try GitHubRepository(value).ssh }
    }
    let url = try GitHubRepository("https://github.com/Example/AppData").ssh
    precondition(url == "git@github.com:Example/AppData.git")
    let repository = try GitHubRepository(" Example/AppData ")
    let ssh = try GitHubRepository(url)
    let https = try GitHubRepository(repository.https)
    precondition(ssh == repository && https == repository)
    precondition(repository.path == "Example/AppData")
    precondition(repository.webURL.absoluteString == "https://github.com/Example/AppData")
    precondition(repository.avatarURL.absoluteString == "https://github.com/Example.png?size=80")
    let a = try store("one")
    let b = try store("two")
    let missing = try GitStore(
      folder: root.appendingPathComponent("missing"),
      remote: root.appendingPathComponent("not-a-repo.git").path)
    var attempts: [String] = []
    let fresh = try GitStore.connect(input: repository.path) { address in
      attempts.append(address)
      return address == url ? missing : a
    }
    precondition(!fresh.needsPull && attempts == [url, repository.https])
    rejected { _ = try GitStore.connect(input: url) { _ in missing } }
    rejected { _ = try GitStore.connect(input: repository.path) { _ in missing } }
    let empty = try a.fetch()
    precondition(empty["head"] == "")
    rejected { _ = try a.push(Data("plain text".utf8), base: "") }
    let first = try a.push(data("A"), base: "")
    let existing = try GitStore.connect(input: repository.path) { address in
      precondition(address == url)
      return b
    }
    precondition(existing.needsPull)
    let one = try a.fetch()
    let two = try b.fetch()
    let bytes = try data("A")
    precondition(
      one["head"] == first && two["head"] == first && two["data"] == bytes.base64EncodedString())
    let second = try b.push(data("B"), base: first)
    rejected { _ = try a.push(data("C"), base: first) }
    rejected { _ = try a.push(data("C"), base: "") }
    let last = try a.fetch()
    precondition(last["head"] == second)
    let content = try Vault.open(Data(base64Encoded: last["data"]!)!, password: pass)
    let decoded = try WorkspaceValidation.validate(OrderedJSON(content))
    precondition(decoded.first?["name"].text == "private-demo-B")
    print("Encrypted remote snapshot and conflict protection passed")
    print("Repository validation, first connection, HTTPS fallback, reconnect and conflicts passed")
  }
}
