import CryptoKit
import Darwin
import Foundation

struct StagedUpdate {
  let id: UUID
  let target: URL
  let from, to: AppVersion
  var folder: URL {
    target.deletingLastPathComponent().appendingPathComponent(".daypick-update-" + id.uuidString, isDirectory: true)
  }
  var candidate: URL { folder.appendingPathComponent("Daypick.app", isDirectory: true) }

  static func run(_ path: String, _ args: [String], failure: String) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = args
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try task.run()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { throw UpdateIssue.message(failure) }
  }

  static func check(_ app: URL, version: AppVersion) throws {
    guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
      let info = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil) as? [String: Any],
      info["CFBundleIdentifier"] as? String == "app.daypick.desktop",
      info["CFBundlePackageType"] as? String == "APPL",
      info["CFBundleExecutable"] as? String == "Daypick",
      AppVersion(info: info) == version else {
      throw UpdateIssue.message(L("应用标识或版本与 Tag 不符，已停止安装。"))
    }
    if let minimum = info["LSMinimumSystemVersion"] as? String {
      let os = ProcessInfo.processInfo.operatingSystemVersion
      let current = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
      guard current.compare(minimum, options: .numeric) != .orderedAscending else {
        throw UpdateIssue.message(L("该版本需要 macOS %1$@ 或更高版本。", minimum))
      }
    }
    #if arch(arm64)
      let architecture = CPU_TYPE_ARM64
    #else
      let architecture = CPU_TYPE_X86_64
    #endif
    guard Bundle(url: app)?.executableArchitectures?.contains(NSNumber(value: architecture)) == true else {
      throw UpdateIssue.message(L("安装包不支持这台 Mac 的芯片架构。"))
    }
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], failure: L("应用签名校验失败。"))
  }

  static func prepare(zip: Data, signature: Data, publicKey: Data, target: URL,
    from: AppVersion, to: AppVersion) throws -> Self {
    guard from.canUpdate(to: to) else { throw UpdateIssue.message(L("只能安装比当前更新的版本。")) }
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
    guard key.isValidSignature(signature, for: zip) else {
      throw UpdateIssue.message(L("安装包的发布签名无效，已停止安装。"))
    }
    let update = Self(id: UUID(), target: target, from: from, to: to)
    let fm = FileManager.default
    try check(target, version: from)
    guard !target.path.contains("/AppTranslocation/"), target.pathExtension == "app",
      fm.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
      throw UpdateIssue.message(L("无法覆盖当前位置，请将 Daypick 移到个人「应用程序」文件夹后重新打开。"))
    }
    // Keep both apps on the same volume. A swap never leaves the install location empty.
    try fm.createDirectory(at: update.folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      let archive = update.folder.appendingPathComponent("download.zip")
      try zip.write(to: archive, options: .withoutOverwriting)
      try run("/usr/bin/ditto", ["-x", "-k", archive.path, update.folder.path], failure: L("无法展开更新包。"))
      try fm.removeItem(at: archive)
      try check(update.candidate, version: to)
      return update
    } catch {
      update.discard()
      throw error
    }
  }

  func discard() { try? FileManager.default.removeItem(at: folder) }

  // The installed helper performs the exchange only after the host finishes saving and exits.
  func launchHelper() throws -> Process {
    let process = Process()
    process.executableURL = target.appendingPathComponent("Contents/Helpers/DaypickInstaller")
    process.arguments = [String(getpid()), id.uuidString, from.description, to.description]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    return process
  }

  private func swap() throws {
    guard renamex_np(target.path, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
      throw UpdateIssue.message(L("无法交换应用包，请检查安装位置的写入权限。"))
    }
  }

  func install(launch: (URL) throws -> Void) throws {
    guard from.canUpdate(to: to) else { throw UpdateIssue.message(L("版本已变化，请重新检查更新。")) }
    try Self.check(target, version: from)
    try Self.check(candidate, version: to)
    try swap()
    do {
      try Self.check(target, version: to)
      try launch(target)
    } catch {
      do { try swap() }
      catch { throw UpdateIssue.message(L("无法恢复原版本，旧版仍保存在 %1$@。", candidate.path)) }
      throw UpdateIssue.message(L("无法启动更新，已恢复原版本。"))
    }
    // Only remove the previous bundle after macOS accepts the new launch.
    discard()
  }
}
