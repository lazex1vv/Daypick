import CryptoKit
import Foundation

@main struct UpdateTests {
  static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let target = root.appendingPathComponent("0.2.1/Daypick.app")
    let old = AppVersion("0.2.1")!, new = AppVersion("v0.10.0")!
    precondition(new > old && new == AppVersion("0.10.0"))
    precondition(AppVersion.latest(["v0.9.7", "0.10.0", "v1.0.0-rc1", "docs", "1.8"]) == "0.10.0")
    for invalid in ["1.0.0/..", "v01.0.0", "-1.2.3", "v.1.0", "0.99.1-beta.1", "v2.0.0+build"] {
      precondition(AppVersion(invalid) == nil)
    }
    let beta2 = AppVersion("0.10.0-beta-2")!, beta10 = AppVersion("v0.10.0-beta-10")!
    let betaTags = ["v0.10.0-beta-2", "v0.10.0-beta-10", "v0.2.1"]
    precondition(beta2 < beta10 && beta10 < new && new > old)
    precondition(beta10.description == "0.10.0-beta-10")
    precondition(AppVersion.latest(betaTags, includingBeta: false) == "v0.2.1")
    precondition(AppVersion.latest(betaTags) == "v0.10.0-beta-10")
    precondition(AppVersion.latest(betaTags, includingBeta: true) == "v0.10.0-beta-10")
    precondition(AppVersion.latest(betaTags + ["0.10.0"], includingBeta: true) == "0.10.0")
    precondition(old.canUpdate(to: beta10) && !new.canUpdate(to: beta10))
    let suite = "daypick.update.tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = UpdatePreferences(defaults: defaults)
    prefs.skip("v0.10.0-beta-10")
    prefs.skip("v0.10.0")
    precondition(UpdatePreferences(defaults: UserDefaults(suiteName: suite)!).skippedBeta == beta10)
    precondition(AppVersion.latest(betaTags + ["0.9.0"], skippingBetaThrough: prefs.skippedBeta) == "0.9.0")
    precondition(AppVersion.latest(betaTags + ["0.10.0"], skippingBetaThrough: prefs.skippedBeta) == "0.10.0")
    precondition(AppVersion.latest(betaTags + ["0.10.0-beta-11"], skippingBetaThrough: prefs.skippedBeta) == "0.10.0-beta-11")
    precondition(beta2.canUpdate(to: beta10) && beta10.canUpdate(to: new))
    precondition(!beta10.canUpdate(to: beta2) && !beta2.canUpdate(to: beta2))
    for invalid in ["0.10.0-beta", "0.10.0-beta-0", "0.10.0-beta-02", "0.10.0-beta-+2",
                    "v0.10.0-beta-2-beta-3", "v0.10.0-beta-2.1", "v0.10.0-beta--3"] {
      precondition(AppVersion(invalid) == nil)
    }
    var info = ["CFBundleShortVersionString": "0.10.0", "CFBundleVersion": "2"]
    precondition(AppVersion(info: info) == new)
    info["DaypickUpdateChannel"] = "beta"
    precondition(AppVersion(info: info) == beta2)
    info["CFBundleVersion"] = "10"
    precondition(AppVersion(info: info) == beta10)
    info["CFBundleVersion"] = nil
    precondition(AppVersion(info: info) == nil)
    precondition(GitHubUpdate.website.absoluteString == "https://github.com/ltfishchan/Daypick/releases")
    let source = GitHubUpdate(fetch: { request in
      precondition(request.url!.path == "/repos/ltfishchan/Daypick/tags")
      precondition(request.url!.host == "api.github.com" && request.value(forHTTPHeaderField: "Authorization") == nil)
      let page = request.url!.query!.hasSuffix("page=1")
      let names = page ? Array(repeating: ["name": "v0.9.0"], count: 100) : [["name": "v0.10.0"]]
      return (try JSONSerialization.data(withJSONObject: names), 200)
    }, ssh: { preconditionFailure("Public checks must never use Git credentials") })
    let result = try await source.latest(allowSSH: false)
    precondition(result.tag == "v0.10.0" && !result.viaSSH)
    let privateRepo = GitHubUpdate(fetch: { _ in (Data(), 404) }, ssh: {
      try GitStore(folder: root.appendingPathComponent("cache"), remote: root.appendingPathComponent("source").path)
        .versionTags()
    })
    do {
      _ = try await privateRepo.latest(allowSSH: false)
      preconditionFailure("Silent lookup must not use SSH")
    } catch UpdateIssue.access {}
    let tags = try await privateRepo.latest(allowSSH: true, includingBeta: false)
    precondition(tags.tag == "v0.10.0" && tags.viaSSH)
    guard case .current = try await source.checkVersion(current: new),
      case .needsAccess(_, let privateTag) = try await privateRepo.checkVersion(current: old),
      privateTag == "v1.0.0-beta-10" else { fatalError("Missing current or private release state") }
    guard case .needsAccess(_, let privateBeta) = try await privateRepo.checkVersion(current: beta2),
      privateBeta == "v1.0.0-beta-10" else { fatalError("Missing private beta tag") }
    let offline = GitHubUpdate(fetch: { _ in throw URLError(.notConnectedToInternet) })
    do {
      _ = try await offline.checkVersion(current: old)
      fatalError("Failed checks must not present an update")
    } catch let failure as URLError { precondition(failure.code == .notConnectedToInternet) }
    var redirect = URLRequest(url: URL(string: "https://release-assets.githubusercontent.com/example")!)
    redirect.setValue("Bearer test-only", forHTTPHeaderField: "Authorization")
    let redirected = ReleaseRedirects.checked(redirect)
    precondition(redirected != nil && redirected?.value(forHTTPHeaderField: "Authorization") == nil)
    redirect.url = URL(string: "https://github.com.example.invalid/update")
    precondition(ReleaseRedirects.checked(redirect) == nil)
    let apiRedirect = URL(string: "https://api.github.com/repositories/123/tags?per_page=100&page=1")!
    redirect.url = apiRedirect
    redirect.setValue("fixture=1", forHTTPHeaderField: "Cookie")
    guard let clean = ReleaseRedirects.checked(redirect) else { fatalError("Rejected GitHub API redirect") }
    precondition(clean.url == apiRedirect && clean.value(forHTTPHeaderField: "Authorization") == nil)
    precondition(clean.value(forHTTPHeaderField: "Cookie") == nil && !clean.httpShouldHandleCookies)
    redirect.httpMethod = "POST"
    precondition(ReleaseRedirects.checked(redirect) == nil)
    redirect.httpMethod = "GET"
    for invalid in ["http://api.github.com/repos", "https://api.github.com.example.invalid/repos",
                    "https://example.invalid@api.github.com/repos", "https://api.github.com:8443/repos",
                    "https://api.github.com@example.invalid/repos", "https://other.github.com/repos"] {
      redirect.url = URL(string: invalid)!
      precondition(ReleaseRedirects.checked(redirect) == nil)
    }

    let zip = try Data(contentsOf: root.appendingPathComponent("update.zip"))
    let key = Curve25519.Signing.PrivateKey()
    let signature = try key.signature(for: zip)
    func mock(_ extra: String = "", prerelease: Bool = false) -> GitHubUpdate {
      GitHubUpdate(token: "temp", fetch: { request in
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer temp")
        switch request.url!.lastPathComponent {
        case "tags": return (Data(#"[{"name":"v0.10.0"}]"#.utf8), 200)
        case "v0.10.0":
          let json = """
          {"tag_name":"v0.10.0","draft":false,"prerelease":\(prerelease),"assets":[
            {"id":31,"name":"Daypick-macOS.zip","size":\(zip.count),"state":"uploaded"}\(extra)]}
          """
          return (Data(json.utf8), 200)
        case "31": return (zip, 200)
        case "32": return (signature, 200)
        default: preconditionFailure("Unexpected request")
        }
      })
    }
    let attached = #",{"id":32,"name":"Daypick-macOS.zip.sig","size":64,"state":"uploaded"}"#
    for invalid in [mock(), mock(attached, prerelease: true), mock(attached + attached)] {
      let rejected = try? await invalid.release("v0.10.0")
      precondition(rejected == nil)
    }
    func betaFeed(prerelease: Bool = true, draft: Bool = false, preferences: UpdatePreferences = UpdatePreferences()) -> GitHubUpdate {
      GitHubUpdate(preferences: preferences, fetch: { request in
        if request.url!.lastPathComponent == "tags" {
          return (try JSONSerialization.data(withJSONObject: betaTags.map { ["name": $0] }), 200)
        }
        precondition(request.url!.lastPathComponent == "v0.10.0-beta-10")
        let record = """
        {"tag_name":"v0.10.0-beta-10","draft":\(draft),"prerelease":\(prerelease),"assets":[
        {"id":31,"name":"Daypick-macOS.zip","size":123,"state":"uploaded"}\(attached)]}
        """
        return (Data(record.utf8), 200)
      })
    }
    guard case .current = try await betaFeed(preferences: prefs).checkVersion(current: old),
      case .available(let firstBeta) = try await betaFeed().checkVersion(current: old),
      firstBeta.tag == "v0.10.0-beta-10",
      case .available(let nextBeta) = try await betaFeed().checkVersion(current: beta2),
      nextBeta.tag == "v0.10.0-beta-10",
      case .available(let finalRelease) = try await mock(attached).checkVersion(current: beta10),
      finalRelease.tag == "v0.10.0" else { fatalError("Unexpected update channel") }
    for invalid in [betaFeed(prerelease: false), betaFeed(draft: true)] {
      let result = try? await invalid.checkVersion(current: beta2)
      precondition(result == nil)
    }
    let api = mock(attached)
    guard case .available(let checked) = try await api.checkVersion(current: old),
      checked.tag == "v0.10.0", checked.zip.id == 31, checked.signature.id == 32 else {
      fatalError("Opening the update panel requires both assets")
    }
    let release = try await api.release("v0.10.0")
    let data = try await api.download(release)
    precondition(data.0 == zip && data.1 == signature)
    func prepare(_ bytes: Data, to: AppVersion) throws -> StagedUpdate {
      try StagedUpdate.prepare(zip: bytes, signature: data.1, publicKey: key.publicKey.rawRepresentation,
        target: target, from: old, to: to)
    }
    let betaTarget = root.appendingPathComponent("0.10.0-beta-2/Daypick.app")
    let betaZip = try Data(contentsOf: root.appendingPathComponent("beta.zip"))
    func stageBeta(_ bytes: Data, from: AppVersion, to: AppVersion) throws -> StagedUpdate {
      try StagedUpdate.prepare(zip: bytes, signature: key.signature(for: bytes),
        publicKey: key.publicKey.rawRepresentation, target: from == old ? target : betaTarget,
        from: from, to: to)
    }
    let first = try stageBeta(betaZip, from: old, to: beta10)
    try StagedUpdate.check(first.candidate, version: beta10)
    first.discard()
    precondition((try? stageBeta(betaZip, from: beta2, to: new)) == nil)
    precondition((try? stageBeta(zip, from: beta2, to: beta10)) == nil)
    precondition((try? stageBeta(betaZip, from: beta2, to: AppVersion("0.10.0-beta-11")!)) == nil)
    try stageBeta(betaZip, from: beta2, to: beta10).install { _ in }
    try StagedUpdate.check(betaTarget, version: beta10)
    try stageBeta(zip, from: beta10, to: new).install { _ in }
    try StagedUpdate.check(betaTarget, version: new)
    print("Beta channel filtering, numeric ordering, signed beta upgrade and stable promotion passed")
    let untouched = root.appendingPathComponent("0.2.1/workspace.json")
    try Data("must remain unchanged".utf8).write(to: untouched)
    precondition((try? prepare(zip + Data([0]), to: new)) == nil)
    precondition((try? prepare(zip, to: old)) == nil)
    precondition((try? prepare(zip, to: AppVersion("0.1.0")!)) == nil)
    precondition((try? prepare(zip, to: AppVersion("1.0.0")!)) == nil)
    // A blocking sheet must prevent the helper and the quit request. When dismissal
    // is delayed, termination may only be requested after the last sheet is gone.
    let blocked = try prepare(zip, to: new)
    do {
      try await blocked.restart(timeout: .zero, isModal: { true },
        terminate: { preconditionFailure("Quit with a sheet attached") },
        canQuit: { preconditionFailure("Reached handoff with a sheet attached") })
      preconditionFailure("Ignored blocked application")
    } catch UpdateIssue.message(let reason) {
      precondition(reason.contains("未能退出"))
    }
    precondition(!FileManager.default.fileExists(atPath: blocked.folder.path))

    let vetoed = try prepare(zip, to: new)
    var checks = 0, quitRequests = 0
    do {
      try await vetoed.restart(timeout: .milliseconds(350), isModal: {
        checks += 1
        return checks == 1
      }, terminate: {
        precondition(checks == 2)
        quitRequests += 1 // Simulate AppKit refusing to exit.
      }, canQuit: { true })
      preconditionFailure("Ignored refused termination")
    } catch UpdateIssue.message(let reason) {
      precondition(reason.contains("未能退出"))
    }
    precondition(quitRequests == 1 && !FileManager.default.fileExists(atPath: vetoed.folder.path))
    try StagedUpdate.check(target, version: old)

    let draft = try prepare(zip, to: new)
    do {
      try await draft.restart(isModal: { false },
        terminate: { preconditionFailure("Quit with a new draft") }, canQuit: { false })
      preconditionFailure("Ignored draft")
    } catch UpdateIssue.message(let reason) {
      precondition(reason.contains("未能退出"))
    }
    precondition(!FileManager.default.fileExists(atPath: draft.folder.path))
    print("Modal timeout, delayed sheet dismissal, draft recheck and termination veto passed")

    let cancelled = try prepare(data.0, to: new)
    cancelled.discard()
    try StagedUpdate.check(target, version: old)
    let damaged = try prepare(data.0, to: new)
    try Data("damaged".utf8).write(to: damaged.candidate.appendingPathComponent("Contents/MacOS/Daypick"))
    do {
      try damaged.install { _ in preconditionFailure("Launched damaged bundle") }
      preconditionFailure("Invalid code signature accepted")
    } catch {}
    damaged.discard()
    let rollback = try prepare(data.0, to: new)
    var attempts = 0
    do {
      try rollback.install { _ in attempts += 1; throw Issue("Simulated launch failure") }
      preconditionFailure("No rollback after failure")
    } catch {}
    precondition(attempts == 1)
    try StagedUpdate.check(target, version: old)
    rollback.discard()
    let success = try prepare(data.0, to: new)
    try success.install { app in
      precondition(app == target)
      try StagedUpdate.run(app.appendingPathComponent("Contents/MacOS/Daypick").path, [], failure: "launch failed")
    }
    try StagedUpdate.check(target, version: new)
    let retained = try String(contentsOf: untouched, encoding: .utf8)
    precondition(retained == "must remain unchanged" && !FileManager.default.fileExists(atPath: success.folder.path))
    print("GitHub tags, private SSH fallback, asset access, signatures, downgrade, cancellation, swap and rollback passed")
  }
}
