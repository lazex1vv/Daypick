import AppKit

func launch(_ app: URL) throws {
  try StagedUpdate.run("/usr/bin/open", ["-n", app.path], failure: L("无法打开 Daypick。"))
}

let args = CommandLine.arguments
guard args.count == 5, let parent = Int32(args[1]), parent > 1, let id = UUID(uuidString: args[2]),
  let from = AppVersion(args[3]), let to = AppVersion(args[4]), from.canUpdate(to: to) else { exit(1) }
let host = URL(fileURLWithPath: args[0]).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent()
let update = StagedUpdate(id: id, target: host, from: from, to: to)
for _ in 0..<600 {
  if kill(parent, 0) == -1 && errno == ESRCH { break }
  usleep(100_000)
}
guard kill(parent, 0) == -1 && errno == ESRCH else { exit(1) }
do {
  try update.install(launch: launch)
} catch {
  if (try? StagedUpdate.check(host, version: from)) != nil {
    update.discard()
    try? launch(host)
  }
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  app.activate(ignoringOtherApps: true)
  let alert = NSAlert()
  alert.messageText = L("Daypick 更新未完成")
  alert.informativeText = error.localizedDescription
  alert.runModal()
  exit(1)
}
