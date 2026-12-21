import Foundation

struct Change: Codable, Equatable, Identifiable {
  let id, kind: String
  let conflict: Bool
  let base, local, target: Item?
}

extension Space {
  func changes(_ branch: Branch) -> [Change] {
    let before = branch.base ?? []
    func keyed(_ items: [Item]) -> [String: Item] {
      Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }
    let bases = keyed(before), edits = keyed(branch.tasks), current = keyed(tasks)
    var seen = Set<String>()
    return (before + branch.tasks).compactMap { item in
      let id = item.id
      guard seen.insert(id).inserted else { return nil }
      let base = bases[id], local = edits[id], target = current[id]
      guard local != base, local != target else { return nil }
      return Change(id: id, kind: local == nil ? "删除" : base == nil ? "新增" : "修改",
        conflict: base != target, base: base, local: local, target: target)
    }
  }

  mutating func pinSlots() {
    for i in branches.indices.dropFirst() where branches[i].colorSlot == nil { branches[i].colorSlot = i }
    for i in history.indices where history[i].colorSlot == nil { history[i].colorSlot = branches.count + i }
  }
}

extension LocalCommands {
  private var nextBranchSlot: Int {
    var used = Set<Int>()
    for line in state.lines {
      for (i, b) in line.branches.enumerated() { used.insert(b.colorSlot ?? i) }
      for (i, b) in line.history.enumerated() { used.insert(b.colorSlot ?? (line.branches.count + i)) }
    }
    var slot = 1
    while used.contains(slot) { slot += 1 }
    return slot
  }

  mutating func branch(_ action: LocalAction, _ fields: [String: Any]) throws {
    let repo = fields["repo"] as? String ?? state.space.id
    let id = fields["id"] as? String ?? (fields["repo"] == nil ? state.branch.id : "")
    let parent = fields["parentTaskId"] as? String
    if action == .linkBranch {
      guard var line = state.repos.first(where: { $0.id == repo }), id != "main",
        let i = line.branches.firstIndex(where: { $0.id == id }) else { throw Issue(L("请选择有效支线")) }
      guard line.tasks.contains(where: { $0.id == parent }) else { throw Issue(L("请选择当前故事的任务")) }
      line.branches[i].parentTaskId = parent
      replace(line)
      select(repo, id)
      return
    }
    var line = state.repos[try self.line(repo)]
    if action == .renameBranch {
      guard id != "main", let index = line.branches.firstIndex(where: { $0.id == id }) else {
        throw Issue(L("支线已变更，请重新选择。"))
      }
      let name = try fields.required("name", as: String.self).clean
      guard !name.isEmpty else { throw Issue(L("名称不能为空")) }
      guard line.branches[index].name != name else { return }
      guard !line.branches.dropFirst().contains(where: { $0.name == name }) else {
        throw Issue(L("支线名称已存在"))
      }
      line.branches[index].name = name
      line.branches[index].nameChangedAt = now
      replace(line)
      return
    }
    line.pinSlots()
    if action == .branch {
      let name: String = try fields.required("name")
      guard !line.branches.dropFirst().contains(where: { $0.name == name }) else { throw Issue(L("支线名称已存在")) }
      if let parent, !line.tasks.contains(where: { $0.id == parent }) { throw Issue(L("请选择当前空间的任务")) }
      let base = parent == nil ? [] : line.tasks
      let branch = Branch(base: base, id: makeID(), name: name, tasks: base, parentTaskId: parent,
        parallel: parent == nil ? true : nil, colorSlot: nextBranchSlot)
      let title = (parent == nil ? "创建支线" : "从任务创建分支") + "「" + name + "」"
      line.branches.append(branch)
      line.events.append(LogEntry(id: makeID(), title: title, branch: branch.id, kind: "fork"))
      replace(line)
      select(repo, branch.id)
      return
    }
    guard let index = line.branches.indices.dropFirst().first(where: { line.branches[$0].id == id }) else {
      throw Issue(action == .moveBranch ? L("请选择同一故事的另一条主线") : L("请选择有效分支"))
    }
    let source = line.branches.remove(at: index)
    let selected = state.selection == Selection(repoId: repo, branchId: id)
    if action == .moveBranch {
      guard var target = state.lines.first(where: { $0.id == fields["target"] as? String }), target.id != repo
      else { throw Issue(L("请选择同一故事的另一条主线")) }
      guard !target.branches.contains(where: { $0.name == source.name || $0.id == id }),
        !target.history.contains(where: { $0.id == id }) else { throw Issue(L("目标主线已有同名支线")) }
      let events = line.events.filter { $0.branch == id }
      let tasks = source.tasks + (source.base ?? []) + events.compactMap(\.task)
      try includeColumns(line, in: &target, statuses: Set(tasks.map(\.status)))
      target.pinSlots()
      movedBranch = Selection(repoId: repo, branchId: id)
      var moved = source
      moved.parentTaskId = nil
      target.branches.append(moved)
      target.events += events
      line.events.removeAll { $0.branch == id }
      replace(target)
      if selected { select(target.id, id) }
    } else {
      let archive: Archive
      if action == .merge {
        archive = try integrate(source, into: &line, choices: fields["choices"] as? [String: String] ?? [:])
      } else {
        archive = try close(source, in: &line, action: action, all: fields["all"] as? Bool)
      }
      line.history.insert(archive, at: 0)
      if selected { select(repo) }
    }
    replace(line)
  }

  private mutating func integrate(_ source: Branch, into line: inout Space, choices: [String: String]) throws -> Archive {
    let changes = line.changes(source)
    var count = 0
    var tasks = line.tasks
    for change in changes {
      if change.conflict {
        if choices[change.id] == "main" { continue }
        guard choices[change.id] == "branch" else { throw Issue(L("请选择冲突版本")) }
      }
      if change.local != nil { integratedFrom[change.id] = source.id }
      if let i = tasks.firstIndex(where: { $0.id == change.id }) {
        if let local = change.local { tasks[i] = local } else { tasks.remove(at: i) }
      } else if let local = change.local { tasks.append(local) }
      count += 1
    }
    line.branches[0].tasks = tasks
    line.events.append(event("main", "merge", "合并「\(source.name)」到空间任务", source: source.id, count: count))
    return Archive(id: source.id, name: source.name, colorSlot: source.colorSlot, count: count)
  }

  private func close(_ source: Branch, in line: inout Space, action: LocalAction, all: Bool?) throws -> Archive {
    let completed = action == .completed
    var tasks = source.tasks
    var rank = tasks.lazy.filter { $0.status == 2 }.map(\.rank).max() ?? -1
    for i in tasks.indices where tasks[i].status != 2 {
      if !completed && all == false { break }
      guard all == true else { throw Issue(L("请确认如何处理未完成任务")) }
      rank += 1
      tasks[i].status = 2
      tasks[i].rank = rank
      line.events.append(event(source.id, "移至" + line.boardColumns.column(2).name, tasks[i].title, task: tasks[i]))
    }
    let title = (completed ? "完成" : "删除") + "分支「" + source.name + "」"
    line.events.append(event(source.id, action.rawValue, title))
    return Archive(id: source.id, name: source.name, state: action.rawValue, colorSlot: source.colorSlot,
      tasks: completed ? tasks : nil, count: tasks.count)
  }
}
