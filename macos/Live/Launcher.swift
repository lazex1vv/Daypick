#!/usr/bin/xcrun swift
// Developer-only launcher. Only the view library changes during a preview session.
import Foundation

private let fm = FileManager.default
private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()
private let temp = fm.temporaryDirectory.appendingPathComponent("daypick-live-" + UUID().uuidString)
private let app = temp.appendingPathComponent("Daypick Live.app")
private let contents = app.appendingPathComponent("Contents")
private let bin = contents.appendingPathComponent("MacOS/Daypick Live")
private let libs = contents.appendingPathComponent("Frameworks")
private let resources = contents.appendingPathComponent("Resources")
private let shared = ["Store.swift", "Vault.swift", "RepositorySync.swift", "StorySync.swift", "RepositoryPeople.swift", "GitHubCredentials.swift", "InvitationInbox.swift", "AvatarCache.swift"]
  .map { "macos/Native/" + $0 }

private struct LaunchError: LocalizedError {
  let errorDescription: String?
}

private func run(_ tool: String, _ args: [String]) throws {
  let task = Process()
  task.executableURL = URL(fileURLWithPath: tool)
  task.arguments = args
  try task.run()
  task.waitUntilExit()
  if task.terminationStatus != 0 { throw LaunchError(errorDescription: "\(tool) 退出码 \(task.terminationStatus)") }
}

private func swift(_ args: [String]) throws {
  #if arch(arm64)
  let arch = "arm64"
  #else
  let arch = "x86_64"
  #endif
  try run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", "-target", arch + "-apple-macos14.0",
    "-parse-as-library", "-j", "6"] + args)
}

private var link: [String] {
  ["-I", temp.path, "-L", libs.path, "-lDaypickCore", "-Xlinker", "-rpath", "-Xlinker",
    "@executable_path/../Frameworks"]
}

private func sources(_ folder: String) throws -> [String] {
  try fm.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".swift") }.sorted().map { folder + "/" + $0 }
}

private func imported(_ path: String) throws -> String {
  let dest = temp.appendingPathComponent("Live_" + URL(fileURLWithPath: path).lastPathComponent)
  let header = "@testable import DaypickCore\n#sourceLocation(file: \(String(reflecting: path)), line: 1)\n"
  try (header + String(contentsOfFile: path, encoding: .utf8) + "\n").write(to: dest, atomically: true, encoding: .utf8)
  return dest.path
}

private func buildHost() throws {
  for folder in [bin.deletingLastPathComponent(), libs] {
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  }
  try fm.copyItem(at: root.appendingPathComponent("macos/Resources"), to: resources)
  let icon = root.appendingPathComponent("dist/macos/Daypick.app/Contents/Resources/Daypick.icns")
  if fm.fileExists(atPath: icon.path) {
    try fm.copyItem(at: icon, to: resources.appendingPathComponent("Daypick.icns"))
  }
  let info = try String(contentsOfFile: "macos/Info.plist", encoding: .utf8)
    .replacingOccurrences(of: "app.daypick.desktop", with: "app.daypick.live")
    .replacingOccurrences(of: ">Daypick<", with: ">Daypick Live<")
  try info.write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
  let core = try sources("macos/Core") + sources("macos/Updates") + shared +
    ["macos/Live/Contract.swift", "macos/LanguageMenu.swift", "macos/WorkspaceStorage.swift", "macos/Git.swift"]
  try swift(["-emit-library", "-emit-module", "-enable-testing", "-module-name", "DaypickCore",
    "-emit-module-path", temp.appendingPathComponent("DaypickCore.swiftmodule").path,
    "-Xlinker", "-install_name", "-Xlinker", "@rpath/libDaypickCore.dylib"] + core +
    ["-o", libs.appendingPathComponent("libDaypickCore.dylib").path])
  try swift(link + ["-D", "DAYPICK_LIVE", imported("macos/main.swift"), "macos/Live/Host.swift", "-o", bin.path])
  try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
}

private struct Revision: Equatable {
  var core = [String: Date]()
  var views = [String: Date]()

  init() throws {
    let files = try sources("macos/Native") + sources("macos/Core") + sources("macos/Updates") +
      ["macos/main.swift", "macos/LanguageMenu.swift", "macos/WorkspaceStorage.swift", "macos/Git.swift"] +
      sources("macos/Live")
    for path in files {
      let stamp = try fm.attributesOfItem(atPath: path)[.modificationDate] as? Date
      if (path.hasPrefix("macos/Native/") && !shared.contains(path)) || path == "macos/Live/Factory.swift" {
        views[path] = stamp
      } else { core[path] = stamp }
    }
  }

  func compile(_ generation: Int) throws {
    let start = Date()
    let module = "DaypickViews\(generation)"
    let files = try views.keys.sorted().map(imported)
    try swift(link + ["-emit-library", "-module-name", module] + files +
      ["-o", temp.appendingPathComponent(module + ".dylib").path])
    // Never load a generation built from files that changed mid-compile.
    guard try Revision().views == views else { return }
    try String(generation).write(to: temp.appendingPathComponent("ready"), atomically: true, encoding: .utf8)
    print("界面编译 #\(generation) · \(String(format: "%.1f", -start.timeIntervalSinceNow))s")
  }
}

private func launch() throws {
  guard fm.changeCurrentDirectoryPath(root.path) else { throw LaunchError(errorDescription: "找不到项目目录") }
  try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? fm.removeItem(at: temp) }
  try buildHost()
  if CommandLine.arguments.contains("--check") {
    let revision = try Revision()
    try revision.compile(1)
    try revision.compile(2)
    try run("/usr/bin/codesign", ["--verify", "--strict", app.path])
    let checker = temp.appendingPathComponent("check")
    try swift(link + ["-Xlinker", "-rpath", "-Xlinker", libs.path,
      "macos/Live/Check.swift", "-o", checker.path])
    try run(checker.path, [1, 2].map { temp.appendingPathComponent("DaypickViews\($0).dylib").path })
    return
  }
  let client = Process()
  client.executableURL = bin
  try client.run()
  let signals = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler { if client.isRunning { client.terminate() } }
    source.resume()
    return source
  }
  defer { signals.forEach { $0.cancel() } }
  var previous: Revision?
  var generation = 0
  while client.isRunning {
    do {
      let next = try Revision()
      if let previous, previous.core != next.core { print("核心逻辑有变更，请重启预览。") }
      let changed = previous?.views != next.views
      previous = next
      if changed {
        generation += 1
        try next.compile(generation)
      }
    } catch {
      print(error.localizedDescription + "\n保留上次预览，修正并保存后自动重试。")
    }
    Thread.sleep(forTimeInterval: 0.35)
  }
  client.waitUntilExit()
  if client.terminationStatus != 0 { throw LaunchError(errorDescription: "预览已退出") }
}

do {
  if !CommandLine.arguments.contains("--check") { print("正在启动 Daypick Live，使用独立预览工作区…") }
  try launch()
} catch {
  FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
  exit(1)
}
