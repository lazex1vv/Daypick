import Foundation

struct LogEntry: Codable, Equatable, Identifiable {
  let id: String
  var title: String
  let branch, kind: String
  var source: String?
  var task: Item?
  var author: ChangeAuthor?
  var count: Int?

  func displayKind(_ columns: [BoardColumn]) -> String {
    guard kind.hasPrefix("移至") else { return L(kind) }
    let destination = String(kind.dropFirst(2))
    let column = columns.first { $0.id == task?.status && $0.name == destination }
    return L("移至%1$@", column?.displayName ?? destination)
  }

  var displayTitle: String {
    guard task == nil, let start = title.firstIndex(of: "「"),
      let end = title.lastIndex(of: "」"), start < end else { return title }
    let name = String(title[title.index(after: start)..<end])
    switch kind {
    case "root": return title.hasPrefix("创建主线") ? L("创建主线「%1$@」", name) : L("创建故事「%1$@」", name)
    case "fork": return L("创建支线「%1$@」", name)
    case "merge": return L("合并「%1$@」到主线", name)
    case "completed": return L("完成支线「%1$@」", name)
    case "deleted": return L("删除支线「%1$@」", name)
    default: return title
    }
  }

  // Translate generated labels only. A task title belongs to the user.
  var displayed: Self {
    guard task == nil else { return self }
    var entry = self
    func prefix(_ old: String, _ new: String) {
      if entry.title.hasPrefix(old) { entry.title = new + entry.title.dropFirst(old.count) }
    }
    if kind == "root" { prefix("创建事务", "创建空间") }
    if kind == "fork" { prefix("从主线创建", "从任务创建分支") }
    prefix("创建空间", "创建故事")
    prefix("从任务创建分支", "创建支线")
    for verb in ["合并", "完成", "删除"] { prefix(verb + "分支", verb + "支线") }
    if entry.title.hasSuffix("到空间任务") { entry.title = entry.title.dropLast(5) + "到主线" }
    return entry
  }
}

struct BranchLine: Codable, Equatable, Identifiable {
  let id, name: String
  let merged, completed: Bool
  let forkKey: String?
  let index, colorSlot: Int
  let slots: [String: [Item]]
  var rejoinsMain: Bool { completed || merged }
}
struct GraphData: Codable, Equatable {
  var dates = [String]()
  var rows = [BranchLine]()
}
struct BranchDetail: Codable, Equatable {
  let timeline: GraphData
  let events: [LogEntry]
}

extension Workspace {
  func detail(overview: Bool, assignees: Set<Int64> = []) -> BranchDetail {
    let line = space
    let active = overview ? line.branches : [branch]
    var archived = overview ? line.history.filter { $0.state == "completed" } : []
    var inherited = [String: Set<String>]()
    for b in active { inherited[b.id] = Set((b.base ?? []).map(\.id)) }
    if !archived.isEmpty {
      // A closed legacy fork can contain copies from another main line in the same story.
      var main = Set<String>()
      for other in storyLines {
        main.formUnion(other.tasks.map(\.id))
        for event in other.events where event.branch == "main" {
          if let id = event.task?.id { main.insert(id) }
        }
      }
      for i in archived.indices {
        let branch = archived[i].id
        let moved = Set(line.events.compactMap { $0.branch == branch && $0.kind == "移入" ? $0.task?.id : nil })
        let copies = main.subtracting(moved)
        inherited[branch] = copies
        archived[i].tasks?.removeAll { copies.contains($0.id) }
      }
    }
    let selected = active[0].id
    let events = line.events.filter { event in
      guard overview || event.branch == selected else { return false }
      guard let task = event.task else { return true }
      return inherited[event.branch]?.contains(task.id) != true
    }
    let graph = line.timeline(active: active, archived: archived,
      events: events.filter { inherited[$0.branch] != nil }, assignees: assignees)
    let visibleEvents = assignees.isEmpty ? events : events.filter { $0.task?.matchesAssignees(assignees) == true }
    return BranchDetail(timeline: graph, events: visibleEvents.reversed().map(\.displayed))
  }
}

extension Space {
  private struct Track {
    let id, name: String
    let tasks: [Item]
    let fallback: String?
    let merged, completed: Bool
  }

  func timeline(active: [Branch], archived: [Archive], events: [LogEntry],
    assignees: Set<Int64> = []
  ) -> GraphData {
    var forks = [String: Int](), added = [String: Int]()
    var created = [String: Int64](), first = [String: String]()
    var snapshots = [String: [String: Item]]()
    var transferred = [String: Set<String>]()
    for entry in events {
      if entry.kind == "fork" { forks[entry.branch] = forks.count }
      guard let task = entry.task else { continue }
      if added[task.id] == nil { added[task.id] = added.count }
      if created[task.id] == nil { created[task.id] = task.createdAt }
      if entry.branch == "main" { continue }
      if first[entry.branch] == nil { first[entry.branch] = task.id }
      if entry.kind == "移入" || entry.kind == "移出" { transferred[entry.branch, default: []].insert(task.id) }
      snapshots[entry.branch, default: [:]][task.id] = entry.kind == "删除" || entry.kind == "移出" ? nil : task
    }
    // A concurrent edit on the previous line can arrive after the move event.
    // Keep that snapshot in history, but draw only the merged task on its current line.
    for branch in active {
      guard let ids = transferred[branch.id] else { continue }
      for id in ids { snapshots[branch.id]?[id] = nil }
      for item in branch.ownTasks where ids.contains(item.id) { snapshots[branch.id, default: [:]][item.id] = item }
    }
    var tracks = active.map { b in
      Track(id: b.id, name: b.id == "main" ? displayLineTitle : b.name, tasks: b.tasks,
        fallback: b.id == "main" ? nil : b.ownTasks.first?.id, merged: false, completed: false)
    }
    tracks += archived.filter { $0.state != "deleted" }.map { b in
      Track(id: b.id, name: b.name, tasks: b.tasks ?? [], fallback: b.tasks?.first?.id,
        merged: b.state == nil, completed: b.state == "completed")
    }
    // Fork order controls the lane even after completion. Rank only affects the board.
    tracks[1...].sort { (forks[$0.id] ?? .max) < (forks[$1.id] ?? .max) }
    for track in tracks {
      for item in track.tasks where created[item.id] == nil { created[item.id] = item.createdAt }
    }
    func key(_ id: String) -> String { created[id].map(String.init) ?? "unknown" }
    var dates = Set<String>()
    var rows = [BranchLine]()
    for (index, track) in tracks.enumerated() {
      let items = track.id == "main" || track.completed
        ? track.tasks : Array(snapshots[track.id, default: [:]].values)
      let visible = items.filter { $0.matchesAssignees(assignees) }
      let slots = Dictionary(grouping: visible, by: { key($0.id) }).mapValues {
        $0.sorted { (added[$0.id] ?? .max) < (added[$1.id] ?? .max) }
      }
      dates.formUnion(slots.keys)
      let forkKey = (first[track.id] ?? track.fallback).map(key)
      if index > 0, let forkKey { dates.insert(forkKey) }
      rows.append(BranchLine(id: track.id, name: track.name, merged: track.merged,
        completed: track.completed, forkKey: forkKey, index: index, colorSlot: colorSlot(track.id), slots: slots))
    }
    func position(_ i: Int) -> Int { i.isMultiple(of: 2) ? i / 2 : -(i + 1) / 2 }
    rows.sort { position($0.index) < position($1.index) }
    return GraphData(dates: dates.sorted { (Int64($0) ?? .min) < (Int64($1) ?? .min) }, rows: rows)
  }
}
