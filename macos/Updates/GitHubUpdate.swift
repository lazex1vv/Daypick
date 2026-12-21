import Foundation

// No task repository, collaboration credentials or workspace state enter these requests.
struct GitHubUpdate {
  static let repository = "ltfishchan/Daypick"
  static let archive = "Daypick-macOS.zip"
  static let website = URL(string: "https://github.com/" + repository + "/releases")!
  static let maximumBytes = 64 * 1024 * 1024

  enum Check {
    case current(String)
    case needsAccess(String, tag: String?)
    case available(Download)

    var availableTag: String? {
      switch self {
      case .available(let release): release.tag
      case .needsAccess(_, let tag): tag
      case .current: nil
      }
    }
  }

  func checkVersion(current: AppVersion? = .installed) async throws -> Check {
    guard let current else { throw UpdateIssue.message(L("无法识别当前版本。")) }
    do {
      let result = try await latest(allowSSH: true)
      try Task.checkCancellation()
      guard let tag = result.tag, let version = AppVersion(tag) else {
        return .current(L("仓库暂无适用于当前版本的标签。"))
      }
      guard current.canUpdate(to: version) else { return .current(L("你正在使用最新版本。")) }
      if result.viaSSH {
        return .needsAccess(L("发现新版本 %1$@。读取私有 Release 的安装包需要单独授权。", tag), tag: tag)
      }
      return .available(try await release(tag))
    } catch UpdateIssue.access {
      return .needsAccess(UpdateIssue.access.localizedDescription, tag: nil)
    }
  }

  struct Asset: Decodable {
    let id: Int64
    let name, state: String
    let size: Int
  }
  struct Release: Decodable {
    let tag_name: String
    let draft, prerelease: Bool
    let assets: [Asset]
  }
  struct Download {
    let tag: String
    let zip, signature: Asset
  }
  private struct Tag: Decodable { let name: String }
  typealias Fetch = (URLRequest) async throws -> (Data, Int)
  let token: String
  let preferences: UpdatePreferences
  let fetch: Fetch
  let ssh: () throws -> [String]

  init(token: String = "", preferences: UpdatePreferences = UpdatePreferences(), fetch: @escaping Fetch = GitHubUpdate.request,
    ssh: @escaping () throws -> [String] = GitHubUpdate.privateTags) {
    self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    self.preferences = preferences
    self.fetch = fetch
    self.ssh = ssh
  }

  static func privateTags() throws -> [String] {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let remote = "git@github.com:" + repository + ".git"
    return try GitStore(folder: directory, remote: remote).versionTags()
  }

  static func request(_ request: URLRequest) async throws -> (Data, Int) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 120
    let session = URLSession(configuration: config, delegate: ReleaseRedirects(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (url, response) = try await session.download(for: request)
    defer { try? FileManager.default.removeItem(at: url) }
    guard let http = response as? HTTPURLResponse else { throw UpdateIssue.message(L("GitHub 没有返回有效响应。")) }
    guard http.statusCode == 200 else { return (Data(), http.statusCode) }
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max
    guard size <= maximumBytes else { throw UpdateIssue.message(L("GitHub 返回的文件过大。")) }
    return (try Data(contentsOf: url, options: .mappedIfSafe), http.statusCode)
  }

  private func get(_ path: String, binary: Bool = false) async throws -> Data {
    try Task.checkCancellation()
    let endpoint = URL(string: "https://api.github.com/repos/\(Self.repository)/\(path)")!
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
    request.setValue("Daypick-macOS", forHTTPHeaderField: "User-Agent")
    request.setValue(binary ? "application/octet-stream" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
    if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    let (data, status) = try await fetch(request)
    switch status {
    case 200: return data
    case 401: throw UpdateIssue.access
    case 404 where path.hasPrefix("tags?"): throw UpdateIssue.access
    case 404: throw UpdateIssue.message(L("该 Tag 暂无可下载的 Release，或当前账号无权读取附件。"))
    case 403, 429: throw UpdateIssue.message(L("GitHub 暂时限制了访问，请检查仓库读取权限或稍后重试。"))
    default: throw UpdateIssue.message(L("无法访问 GitHub（HTTP %1$@）。", status))
    }
  }

  // Tag listing order is independent of numeric version order.
  func latest(allowSSH: Bool, includingBeta: Bool = true) async throws -> (tag: String?, viaSSH: Bool) {
    func select(_ tags: [String]) -> String? {
      AppVersion.latest(tags, includingBeta: includingBeta, skippingBetaThrough: preferences.skippedBeta)
    }
    var names = [String]()
    do {
      for page in 1...100 {
        let data = try await get("tags?per_page=100&page=\(page)")
        let rows = try JSONDecoder().decode([Tag].self, from: data)
        names.append(contentsOf: rows.map(\.name))
        if rows.count < 100 { return (select(names), false) }
      }
      throw UpdateIssue.message(L("发布标签过多，无法可靠判断最新版本。"))
    } catch UpdateIssue.access where allowSSH && token.isEmpty {
      do { return (try select(ssh()), true) }
      catch { throw UpdateIssue.access }
    }
  }

  func release(_ tag: String) async throws -> Download {
    guard let version = AppVersion(tag) else { throw UpdateIssue.message(L("版本标签无效。")) }
    let info = try await get("releases/tags/" + tag)
    let record = try JSONDecoder().decode(Release.self, from: info)
    guard record.tag_name == tag, !record.draft, record.prerelease == version.isBeta else {
      throw UpdateIssue.message(L("该版本尚未发布，或发布类型与标签不符。"))
    }
    func asset(_ name: String) throws -> Asset {
      let matches = record.assets.filter { $0.name == name && $0.state == "uploaded" }
      guard matches.count == 1, let file = matches.first, file.id > 0, file.size > 0,
        file.size <= Self.maximumBytes else { throw UpdateIssue.message(L("Release 缺少有效的 %1$@。", name)) }
      return file
    }
    return try Download(tag: tag, zip: asset(Self.archive), signature: asset(Self.archive + ".sig"))
  }

  func download(_ release: Download) async throws -> (Data, Data) {
    guard release.signature.size == 64 else { throw UpdateIssue.message(L("更新签名的长度无效。")) }
    func file(_ asset: Asset) async throws -> Data {
      let bytes = try await get("releases/assets/\(asset.id)", binary: true)
      guard bytes.count == asset.size else { throw UpdateIssue.message(L("下载不完整，请重试。")) }
      return bytes
    }
    let signature = try await file(release.signature)
    return (try await file(release.zip), signature)
  }
}

final class ReleaseRedirects: NSObject, URLSessionTaskDelegate {
  static func checked(_ request: URLRequest) -> URLRequest? {
    guard request.httpMethod == "GET", let url = request.url, url.scheme == "https", let host = url.host?.lowercased(),
      url.user == nil, url.password == nil, url.port == nil || url.port == 443,
      host == "api.github.com" || host == "github.com" || host.hasSuffix(".githubusercontent.com")
    else { return nil }
    // Repository transfers redirect to api.github.com/repositories/<id>. Never forward credentials.
    var clean = request
    clean.setValue(nil, forHTTPHeaderField: "Authorization")
    clean.setValue(nil, forHTTPHeaderField: "Cookie")
    clean.httpShouldHandleCookies = false
    return clean
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(Self.checked(request))
  }
}
