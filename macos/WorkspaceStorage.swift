import CryptoKit
import Foundation

/// Immutable log entries, fork bases and closed snapshots stay in their original
/// representation. Moving a branch is the only operation that reorders old events.
private struct WorkspaceWrite {
  struct Update {
    var line: Space
    var eventOrder: [String]?
    var reuseTasks = [String]()
  }

  let selection: Selection
  let theme: String?
  let order: [String]
  let updates: [Update]
  let movedBranch: Selection?
  let integratedFrom: [String: String]
  let tagChange: TagChange?
  let now: Int64

  init(previous: Workspace, commands: LocalCommands) {
    let next = commands.state
    selection = next.selection
    theme = next.theme
    order = next.repos.map(\.id)
    now = commands.now
    movedBranch = commands.movedBranch
    integratedFrom = commands.integratedFrom
    tagChange = commands.tagChange
    updates = next.repos.filter { commands.touched.contains($0.id) }.map { line in
      var update = Update(line: line)
      guard let old = previous.repos.first(where: { $0.id == line.id }) else { return update }
      if commands.movedBranch == nil {
        update.line.events = Array(line.events.dropFirst(old.events.count))
      } else {
        update.eventOrder = line.events.map(\.id)
        update.line.events = []
      }
      let active = Dictionary(uniqueKeysWithValues: old.branches.map { ($0.id, $0) })
      let closed = Set(old.history.map(\.id))
      for (i, branch) in line.branches.enumerated() {
        guard let previous = active[branch.id] else { continue }
        update.line.branches[i].base = nil
        if previous.tasks == branch.tasks {
          update.reuseTasks.append(branch.id)
          update.line.branches[i].tasks = []
        }
      }
      for i in line.history.indices where closed.contains(line.history[i].id) {
        update.line.history[i].tasks = nil
      }
      return update
    }
  }
}

struct WorkspaceStorage {
  private typealias Value = OrderedJSON

  // Overlay edits on the original record, preserving fields we do not own.
  private func task(_ value: Value, old: Value?, change: TagChange? = nil) -> Value {
    guard let old else { return value }
    var next = old.overlay(value)
    // Preserve existing decimal spelling so a title edit cannot stamp a position change.
    if case .number(let before) = old["rank"], case .number(let after) = value["rank"],
      Double(before) == Double(after) { next["rank"] = old["rank"] }
    for key in ["assignee", "additionalAssignees", "tags"] where value[key] == .missing {
      next[key] = .missing
    }
    if value["assignee"] != .missing {
      next["assignee"] = old["assignee"].overlay(value["assignee"])
    }
    if value["additionalAssignees"].isArray {
      let members = old["additionalAssignees"].rows
      next["additionalAssignees"] = .array(value["additionalAssignees"].rows.enumerated().map { i, member in
        i < members.count ? members[i].overlay(member) : member
      })
    }
    if value["tags"].isArray {
      let tags = old["tags"].rows
      next["tags"] = .array(value["tags"].rows.map { tag in
        if let original = tags.first(where: { $0["name"] == tag["name"] }) { return original.overlay(tag) }
        if let change, change.replacement?.name == tag["name"].text,
          let prior = tags.first(where: { $0["name"].text?.clean.lowercased() == change.target.tag.id }) {
          return prior.overlay(tag)
        }
        return tag
      })
    }
    return next
  }

  private func restore(_ update: WorkspaceWrite.Update, old: Value, patch: WorkspaceWrite,
    moved: Value?, events: [String: Value], incoming: (branch: String, task: Value, clocks: Value)?) throws -> Value {
    func transferred(_ branch: String, _ id: String) -> Value? {
      guard let incoming, incoming.branch == branch, incoming.task.id == id else { return nil }
      return incoming.task
    }
    let line = try Value(encoding: update.line)
    let branches = old["branches"].rows.byID, history = old["history"].rows.byID
    let reused = Set(update.reuseTasks)
    let previous = branches.filter { !reused.contains($0.key) }.mapValues { $0["tasks"].rows.byID }
    var next = old.overlay(line)
    if old["tagPresets"] != .missing { next["tagPresets"] = old["tagPresets"] }
    for entry in line["tagPresets"].members {
      let original = old["tagPresets"][entry.key]
      var override = original.overlay(entry.value)
      let tag = entry.value["tag"]
      override["tag"] = tag == .missing ? .missing : original["tag"].overlay(tag)
      next["tagPresets"][entry.key] = override
    }
    if line["columns"].isArray {
      let columns = old["columns"].rows.byID
      next["columns"] = .array(line["columns"].rows.map { columns[$0.id]?.overlay($0) ?? $0 })
    }
    next["branches"] = .array(line["branches"].rows.map { value in
      let prior = branches[value.id] ?? (moved?.id == value.id ? moved : nil)
      var branch = prior?.overlay(value) ?? value
      branch["parentTaskId"] = value["parentTaskId"]
      if reused.contains(value.id), let prior {
        branch["tasks"] = prior["tasks"]
        return branch
      }
      let originals = previous[value.id] ?? prior?["tasks"].rows.byID ?? branches["main"]?["tasks"].rows.byID ?? [:]
      if value["base"].isArray {
        branch["base"] = prior?["base"] ?? .array(value["base"].rows.map { task($0, old: originals[$0.id]) })
      }
      branch["tasks"] = .array(value["tasks"].rows.map { item in
        let source = value.id == "main" ? patch.integratedFrom[item.id] : nil
        let original = transferred(value.id, item.id) ?? originals[item.id]
        return task(item, old: source.map { previous[$0]?[item.id] } ?? original, change: patch.tagChange)
      })
      if let before = branches[value.id] { WorkspaceMerge.stamp(&branch, previous: before, now: patch.now) }
      if let incoming, incoming.branch == value.id {
        let id = incoming.task.id
        var clocks = incoming.clocks.overlay(branch["taskEdits"][id])
        if let current = branch["tasks"].rows.byID[id],
          current["rank"] != incoming.task["rank"] || current["status"] != incoming.task["status"] {
          clocks["position"] = .number(String(patch.now))
        }
        branch["taskEdits"][id] = clocks
      }
      return branch
    })
    next["history"] = .array(line["history"].rows.map { item in
      var archive = history[item.id]?.overlay(item) ?? item
      if item["tasks"].isArray {
        archive["tasks"] = .array(item["tasks"].rows.map { task($0, old: previous[item.id]?[$0.id]) })
      }
      return archive
    })
    if let ids = update.eventOrder {
      let own = old["events"].rows.byID
      next["events"] = .array(try ids.map { id in
        guard let entry = own[id] ?? events[id] else { throw Value.invalid }
        return entry
      })
    } else {
      let appended = line["events"].rows.map { event in
        var entry = event
        if let branch = event["branch"].text, event["task"] != .missing {
          let id = event["task"].id
          entry["task"] = task(event["task"], old: transferred(branch, id) ?? previous[branch]?[id], change: patch.tagChange)
        }
        return entry
      }
      next["events"] = .array(old["events"].rows + appended)
    }
    return next
  }

  func commit(_ json: String, previous: Workspace, commands: LocalCommands) throws -> String {
    let patch = WorkspaceWrite(previous: previous, commands: commands)
    var workspace = try Value(json)
    var repos = workspace["repos"].rows.byID
    var moved: Value?
    var events = [String: Value]()
    if let source = patch.movedBranch, let line = repos[source.repoId] {
      moved = line["branches"].rows.byID[source.branchId]
      events = line["events"].rows.filter { $0["branch"].text == source.branchId }.byID
    }
    // Read before applying either line, regardless of their order in the workspace.
    var incoming: (branch: String, task: Value, clocks: Value)?
    if let move = commands.transfer {
      guard let source = repos[move.from.repoId]?["branches"].rows.byID[move.from.branchId],
        let item = source["tasks"].rows.byID[move.id]
      else { throw Value.invalid }
      incoming = (move.to.branchId, item, source["taskEdits"][move.id])
    }
    for update in patch.updates {
      let id = update.line.id
      repos[id] = try restore(update, old: repos[id] ?? [:], patch: patch, moved: moved, events: events,
        incoming: commands.transfer?.to.repoId == id ? incoming : nil)
    }
    workspace["repos"] = .array(try patch.order.map { id in
      guard let line = repos[id] else { throw Value.invalid }
      return line
    })
    if !patch.updates.isEmpty { try WorkspaceValidation.validate(workspace["repos"]) }
    workspace["selection"] = try Value(encoding: patch.selection)
    if let theme = patch.theme { workspace["theme"] = .string(theme) }
    return workspace.json
  }

  // Repository addresses and the ID map live only in workspace.json, never in a Git snapshot.
  private func connections(_ workspace: Value) -> [Value] {
    ([workspace["sync"]] + workspace["otherSyncs"].rows).filter { $0["address"].text != nil }
  }

  private func saveConnections(_ rows: [Value], in workspace: inout Value) {
    workspace["initialSampleHash"] = .missing
    workspace["sync"] = rows.first ?? [:]
    workspace["otherSyncs"] = rows.count > 1 ? .array(Array(rows.dropFirst())) : .missing
  }

  private func put(_ info: Value, in workspace: inout Value) {
    var rows = connections(workspace)
    if let i = rows.firstIndex(where: { $0["address"] == info["address"] }) {
      rows[i] = info
    } else {
      rows.append(info)
    }
    saveConnections(rows, in: &workspace)
  }

  private func translate(_ line: Value, using ids: [String: String]) -> Value {
    var copy = line
    for key in ["id", "spaceId"] {
      if let id = line[key].text, let to = ids[id] { copy[key] = .string(to) }
    }
    return copy
  }

  // A missing sharing scope must never default to uploading all stories.
  private func shared(_ workspace: Value, sync: Value) throws -> Value {
    if sync["storyIDs"] == .array([]), sync["selectedOnly"] == .bool(true) || !sync["leftStoryIDs"].rows.isEmpty { return .array([]) }
    let ids = Set(sync["storyIDs"].rows.compactMap(\.text))
    guard sync["address"].text?.isEmpty == false, !ids.isEmpty else {
      throw Issue(L("请先确认仓库的共享故事。"))
    }
    var reverse = [String: String]()
    for field in sync["localIDs"].members {
      guard let local = field.value.text, reverse.updateValue(field.key, forKey: local) == nil
      else { throw Value.invalid }
    }
    let result = Value.array(workspace["repos"].rows.filter { ids.contains($0.storyID) }
      .map { translate($0, using: reverse) })
    try WorkspaceValidation.validate(result)
    return result
  }

  #if DAYPICK_TEST
  // Excluded stories come only from the verified parent. Preserve interleaved lines.
  private func withParent(_ base: Value, active: Value, left: Set<String>) throws -> Value {
    if left.isEmpty { return active }
    let lines = active.rows.filter { !left.contains($0.storyID) }
    var remaining = lines.byID
    var result = [Value]()
    for line in base.rows {
      let current = remaining.removeValue(forKey: line.id)
      if left.contains(line.storyID) { result.append(line) }
      else if let current { result.append(current) }
    }
    result += lines.filter { remaining[$0.id] != nil }
    try WorkspaceValidation.validate(.array(result))
    return .array(result)
  }
  #endif

  private func accept(_ incoming: Value, sync: Value, workspace: inout Value,
    dropSamples: Bool, drafts: [[String]], only: String? = nil) throws {
    let left = Set(sync["leftStoryIDs"].rows.compactMap(\.text))
    let empty = incoming == .array([]) && sync["selectedOnly"] == .bool(true)
    let raw = empty ? [] : try WorkspaceValidation.validate(incoming).filter { !left.contains($0.storyID) }
    let stored = connections(workspace)
    let original = stored.first { $0["address"] == sync["address"] } ?? [:]
    var linked = Set(original["storyIDs"].rows.compactMap(\.text))
    // Explicitly linked local stories are already present in the result.
    if sync["selectedOnly"] == .bool(true) { linked.formUnion(sync["storyIDs"].rows.compactMap(\.text)) }
    var other = Set(stored.filter { $0["address"] != sync["address"] }
      .flatMap { $0["storyIDs"].rows.compactMap(\.text) })
    if let only {
      guard linked.contains(only) else { throw Value.invalid }
      other.formUnion(linked.subtracting([only]))
      linked = [only]
    }
    let reserved = other.union(workspace["repos"].rows.filter { other.contains($0.storyID) }.map(\.id))
    var aliases = [String: String]()
    for field in original["localIDs"].members { aliases[field.key] = field.value.text }
    for line in raw {
      for key in [line.id, line.storyID] where reserved.contains(key) && aliases[key] == nil {
        aliases[key] = UUID().uuidString.lowercased()
      }
    }
    let remote = raw.map { translate($0, using: aliases) }
    if let only, !remote.allSatisfy({ $0.storyID == only }) { throw Value.invalid }
    guard remote.allSatisfy({ !reserved.contains($0.storyID) && !reserved.contains($0.id) })
    else { throw Value.invalid }
    let personal = dropSamples ? [] : workspace["repos"].rows.filter { !linked.contains($0.storyID) }
    var seen = Set<String>()
    let ids = remote.map(\.storyID).filter { seen.insert($0).inserted }
    let occupied = seen.union(remote.map(\.id))
    let collisions = Set(personal.filter { occupied.contains($0.storyID) || occupied.contains($0.id) }.map(\.storyID))
    var duplicates = Set<String>(), copies = [String: String]()
    for id in collisions {
      let draft = drafts.first { $0.count == 2 && $0[0] == id }?.last
      if draft == nil && personal.filter({ $0.storyID == id }) == remote.filter({ $0.storyID == id }) {
        duplicates.insert(id)
      } else {
        copies[id] = draft ?? UUID().uuidString.lowercased()
      }
    }
    var result = remote
    for var line in personal where !duplicates.contains(line.storyID) {
      if let newID = copies[line.storyID] {
        let next = Value.string(line.id == line.storyID ? newID : UUID().uuidString.lowercased())
        if workspace["selection"]["repoId"] == line["id"] { workspace["selection"]["repoId"] = next }
        if line["spaceId"] != .missing { line["spaceId"] = .string(newID) }
        line["id"] = next
      }
      result.append(line)
    }
    if result.isEmpty { result.append(try Value(encoding: SampleWorkspace.blank(L("我的故事")))) }
    if let only {
      // Preserve the order and selection of unrelated stories while updating in place.
      let before = workspace["repos"].rows.prefix { $0.storyID != only }.count
      result.removeFirst(remote.count)
      result.insert(contentsOf: remote, at: min(before, result.count))
    }
    workspace["repos"] = .array(result)
    var info = sync
    if only == nil { info["storyIDs"] = .array(ids.map(Value.string)) }
    if !aliases.isEmpty { info["localIDs"] = try Value(encoding: aliases) }
    put(info, in: &workspace)
  }

  func run(_ json: String, _ action: String, _ fields: [String: Any] = [:]) throws -> String {
    func input(_ key: String) throws -> Value {
      try Value(fields.required(key, as: String.self))
    }
    func syncInfo() throws -> Value {
      let info = try fields.required("sync", as: [String: Any].self)
      let data = try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys, .withoutEscapingSlashes])
      return try Value(String(decoding: data, as: UTF8.self))
    }
    if action == "preview" {
      let repos = try input("content")
      try WorkspaceValidation.validate(repos)
      return repos.json
    }
    if action == "visible" {
      let left = Set(fields["leftStoryIDs"] as? [String] ?? [])
      let content = try input("content")
      guard content.isArray else { throw Value.invalid }
      return Value.array(content.rows.filter { !left.contains($0.storyID) }).json
    }
    var workspace: Value
    if json.isEmpty && action == "load" {
      let sample = try Value(encoding: SampleWorkspace.make())
      // Only mark a brand-new sample. Never infer this from a story title or
      // backfill the marker on an existing workspace or an imported backup.
      let digest = Data(SHA256.hash(data: Data(sample.json.utf8))).base64EncodedString()
      workspace = ["repos": sample, "initialSampleHash": .string(digest), "theme": .string("system"), "sync": [:]]
    } else {
      workspace = try Value(json)
    }
    let target: Value
    if let address = fields["target"] as? String {
      guard let found = connections(workspace).first(where: { $0["address"].text == address })
      else { throw Issue(L("仓库状态已变更。")) }
      target = found
    } else { target = workspace["sync"] }
    switch action {
    case "repos":
      guard workspace["repos"].isArray else { throw Value.invalid }
      return workspace["repos"].json
    case "shared": return try shared(workspace, sync: target).json
    #if DAYPICK_TEST
    case "withParent":
      let left = Set(target["leftStoryIDs"].rows.compactMap(\.text))
      return try withParent(input("base"), active: shared(workspace, sync: target), left: left).json
    case "reconcile":
      let left = Set(target["leftStoryIDs"].rows.compactMap(\.text))
      let base = try input("base"), remote = try input("remote")
      let local = try withParent(base, active: shared(workspace, sync: target), left: left)
      var result = try WorkspaceMerge().merge(base: base, local: local, remote: remote)
      if !left.isEmpty, let content = result["content"].text {
        result["content"] = .string(try withParent(remote, active: Value(content), left: left).json)
      }
      return result.json
    #endif
    case "putConnection":
      put(try syncInfo(), in: &workspace)
      return workspace.json
    case "detach":
      saveConnections(connections(workspace).filter { $0["address"] != target["address"] }, in: &workspace)
      return workspace.json
    case "signOutAccount":
      let addresses: Set<String> = try fields.required("addresses")
      let rows = connections(workspace)
      let removing = rows.filter { addresses.contains($0["address"].text ?? "") }
      let kept = rows.filter { !addresses.contains($0["address"].text ?? "") }
      // storyIDs are local. Remote IDs, left stories and legacy unscoped
      // connections must never cause an unrelated local line to be removed.
      let ids = Set(removing.flatMap { $0["storyIDs"].rows.compactMap(\.text) })
      guard !addresses.isEmpty, removing.count == addresses.count,
        kept.allSatisfy({ ids.isDisjoint(with: $0["storyIDs"].rows.compactMap(\.text)) })
      else { throw Issue(L("仓库状态已变更。")) }
      var lines = workspace["repos"].rows.filter { !ids.contains($0.storyID) }
      if lines.isEmpty { lines = [try Value(encoding: SampleWorkspace.blank(L("我的故事")))] }
      workspace["repos"] = .array(lines)
      saveConnections(kept, in: &workspace)
    case "restoreConnections":
      let saved = try input("current")
      saveConnections(connections(saved), in: &workspace)
      return workspace.json
    #if DAYPICK_TEST || DAYPICK_TEST_FIXTURES
    case "sync":
      workspace["initialSampleHash"] = .missing
      workspace["sync"] = try syncInfo()
      return workspace.json
    #endif
    case "acceptShared":
      try accept(input("content"), sync: syncInfo(), workspace: &workspace,
        dropSamples: fields["dropSamples"] as? Bool == true, drafts: fields["draftCopies"] as? [[String]] ?? [],
        only: fields["only"] as? String)
    case "replace":
      workspace["initialSampleHash"] = .missing
      workspace["otherSyncs"] = .missing
      workspace["repos"] = try input("content")
      workspace["sync"] = try syncInfo()
      if fields["keepSelection"] as? Bool != true { workspace["selection"] = .missing }
    case "load": break
    default: throw Issue(L("未知工作区操作"))
    }
    let lines = try WorkspaceValidation.validate(workspace["repos"])
    let selection = workspace["selection"]
    var selected = lines.first { $0["id"] == selection["repoId"] } ?? lines[0]
    if selected["lineArchivedAt"] != .missing,
      let active = lines.first(where: { $0.storyID == selected.storyID && $0["lineArchivedAt"] == .missing }) {
      selected = active
    }
    let branch = selected["id"] == selection["repoId"]
      ? selected["branches"].rows.first { $0["id"] == selection["branchId"] } : nil
    workspace["selection"] = ["repoId": selected["id"], "branchId": branch?["id"] ?? .string("main")]
    return workspace.json
  }
}
