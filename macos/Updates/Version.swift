import Foundation

struct AppVersion: Comparable, CustomStringConvertible {
  private let parts: [Int]
  let beta: Int?
  var isBeta: Bool { beta != nil }

  static var installed: Self? {
    Bundle.main.infoDictionary.flatMap { Self(info: $0) }
  }

  // macOS keeps a numeric short version. The beta sequence is always the build number.
  init?(info: [String: Any]) {
    guard let base = info["CFBundleShortVersionString"] as? String,
      !base.hasPrefix("v"), !base.contains("-") else { return nil }
    if let channel = info["DaypickUpdateChannel"] {
      guard channel as? String == "beta", let build = info["CFBundleVersion"] as? String else { return nil }
      self.init(base + "-beta-" + build)
    } else {
      self.init(base)
    }
  }

  init?(_ value: String) {
    let components = value.dropFirst(value.hasPrefix("v") ? 1 : 0).components(separatedBy: "-beta-")
    guard components.count <= 2 else { return nil }
    let fields = components[0].split(separator: ".", omittingEmptySubsequences: false)
    guard fields.count == 3 else { return nil }
    let numbers = fields.compactMap { Int($0) }
    guard numbers.count == 3, zip(fields, numbers).allSatisfy({ $1 >= 0 && String($1) == $0 }) else { return nil }
    parts = numbers
    if components.count == 2 {
      guard let n = Int(components[1]), n > 0, String(n) == components[1] else { return nil }
      beta = n
    } else {
      beta = nil
    }
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    if lhs.parts != rhs.parts { return lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    guard let left = lhs.beta else { return false }
    guard let right = rhs.beta else { return true }
    return left < right
  }

  var description: String {
    parts.map(String.init).joined(separator: ".") + (beta.map { "-beta-\($0)" } ?? "")
  }

  func canUpdate(to next: Self) -> Bool {
    next > self
  }

  static func latest(_ tags: [String], includingBeta: Bool = true, skippingBetaThrough skipped: Self? = nil) -> String? {
    tags.compactMap { tag -> (Self, String)? in
      guard let version = Self(tag), includingBeta || !version.isBeta else { return nil }
      if version.isBeta, let skipped, skipped.isBeta, version <= skipped { return nil }
      return (version, tag)
    }.max { $0.0 < $1.0 }?.1
  }
}

struct UpdatePreferences {
  var defaults: UserDefaults = .standard
  private let key = "skippedDaypickBeta"

  var skippedBeta: AppVersion? {
    guard let tag = defaults.string(forKey: key), let version = AppVersion(tag), version.isBeta else { return nil }
    return version
  }

  func skip(_ tag: String) {
    guard let version = AppVersion(tag), version.isBeta else { return }
    defaults.set(version.description, forKey: key)
  }
}

enum UpdateIssue: LocalizedError {
  case access
  case message(String)
  var errorDescription: String? {
    switch self {
    case .access: return L("无法公开读取 Daypick 发布仓库。请使用有读取权限的 GitHub 账号。")
    case .message(let text): return text
    }
  }
}
