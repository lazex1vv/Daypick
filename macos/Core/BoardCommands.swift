import Foundation

extension LocalCommands {
  // JSON numbers bridge through NSNumber, including booleans.
  private func boardInteger(_ value: Any?) -> Int? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n as? Int
  }

  func checkedColumns(_ columns: [BoardColumn]) throws -> [BoardColumn] {
    var names = Set<String>()
    for c in columns {
      guard !c.name.isEmpty, c.name == c.name.clean, !c.name.contains("\n"), !c.name.contains("\r")
      else { throw Issue(L("请填写列表名称")) }
      guard names.insert(c.name.lowercased()).inserted else { throw Issue(L("列表名称已存在")) }
      guard BoardColumn.icons.contains(where: { $0.0 == c.icon }) else { throw Issue(L("请选择列表图标")) }
    }
    return columns
  }

  func includeColumns(_ source: Space, in target: inout Space, statuses: Set<Int>) throws {
    let columns = target.columns ?? BoardColumn.defaults
    let existing = Set(columns.map(\.id))
    let missing = (source.columns ?? BoardColumn.defaults).filter {
      statuses.contains($0.id) && !existing.contains($0.id)
    }
    if !missing.isEmpty { target.columns = try checkedColumns(columns + missing) }
  }

  mutating func column(_ action: LocalAction, _ fields: [String: Any]) throws {
    var line = state.space
    if action == .moveColumn {
      var ids = line.boardColumns.map(\.id)
      guard let id = boardInteger(fields["id"]), let target = boardInteger(fields["target"]),
        let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: target)
      else { throw Issue(L("看板列表已变化，请重新拖动。")) }
      if from == to { return }
      ids.remove(at: from)
      ids.insert(id, at: to)
      line.columnOrder = ids
      line.columnOrderChangedAt = now
    } else {
      var lists = line.columns ?? BoardColumn.defaults
      let title = try fields.required("name", as: String.self).clean
      let icon: String = try fields.required("icon")
      if fields["id"] != nil {
        let id: Int = try fields.required("id")
        guard let i = lists.firstIndex(where: { $0.id == id }) else { throw Issue(L("请选择有效的看板列")) }
        if lists[i].name == title && lists[i].icon == icon { return }
        if lists[i].name != title { lists[i].nameChangedAt = now }
        if lists[i].icon != icon { lists[i].iconChangedAt = now }
        lists[i].name = title
        lists[i].icon = icon
      } else {
        // A 48-bit offline ID and the same five-color rotation as older clients.
        var id: Int
        repeat {
          let prefix = makeID().replacingOccurrences(of: "-", with: "").prefix(12)
          guard let random = Int(prefix, radix: 16) else { throw Issue(L("无法创建看板列")) }
          id = random * 5 + 3 + (lists.count - 3) % 5
        } while lists.contains { $0.id == id }
        lists.append(BoardColumn(id: id, name: title, icon: icon, nameChangedAt: now, iconChangedAt: now))
      }
      line.columns = try checkedColumns(lists)
    }
    replace(line)
  }

  private func applyDetails(_ fields: [String: Any], to task: inout Item) throws {
    guard (0...2).contains(task.priority), !task.title.clean.isEmpty else { throw Issue(L("请检查任务名称和优先级")) }
    guard (0..<1440).contains(task.due), task.day.isEmpty || EntryHint.validDay(task.day)
    else { throw Issue(L("请输入有效的截止时间")) }
    if let value = fields["tags"] {
      guard let rows = value as? [[String: String]] else { throw Issue(L("请检查标签名称和颜色")) }
      var seen = Set<String>()
      task.selectedTags = try rows.map { row in
        guard let name = row["name"], !name.clean.isEmpty, seen.insert(name.clean.lowercased()).inserted,
          let color = row["color"], TaskTag.colors.contains(color)
        else { throw Issue(L("请检查标签名称和颜色")) }
        return TaskTag(name: name, color: color)
      }
    }
    guard fields["assignees"] != nil || fields["assignee"] != nil else { return }
    func members(_ value: Any) throws -> [GitHubMember] {
      guard let rows = value as? [[String: Any]] else { throw Issue(L("负责人无效，请重新选择。")) }
      var seen = Set<Int64>()
      return try rows.map { row in
        let id = row["id"] as? Int64 ?? (row["id"] as? Int).map(Int64.init)
        guard row.count == 2, let id, let login = row["login"] as? String,
          seen.insert(id).inserted else { throw Issue(L("负责人无效，请重新选择。")) }
        let member = GitHubMember(id: id, login: login)
        guard member.valid else { throw Issue(L("负责人无效，请重新选择。")) }
        return member
      }
    }
    let single = fields["assignee"].flatMap { $0 is NSNull ? nil : [$0] } ?? []
    let selected = try members(fields["assignees"] ?? single)
    let allowed = try members(fields["collaborators"] ?? []) + task.assignees
    guard selected.allSatisfy({ allowed.contains($0) }) else {
      throw Issue(L("负责人不在当前仓库的协作者名单中，请重新选择。"))
    }
    task.assignees = selected
  }

  mutating func createTask(_ fields: [String: Any]) throws {
    var target = state.selection
    if let raw = fields["destination"] {
      guard let pair = raw as? [String: String], let repo = pair["repoId"], let branch = pair["branchId"]
      else { throw Issue(L("支线已变更，请重新选择。")) }
      target = Selection(repoId: repo, branchId: branch)
    }
    var line = state.repos[try self.line(target.repoId)]
    guard let i = line.branches.firstIndex(where: { $0.id == target.branchId }) else {
      throw Issue(L("支线已变更，请重新选择。"))
    }
    let entry = EntryHint.parse(try fields.required("name"), today: today)
    guard let title = entry.title, !title.isEmpty else { throw Issue(entry.error ?? L("请输入任务名称")) }
    let fallback = fields["day"] as? String ?? ""
    let day = entry.day ?? (fallback.isEmpty && entry.due != nil ? today : fallback)
    guard !day.isEmpty else { throw Issue(L("请设置截止时间")) }
    guard let due = entry.due ?? boardInteger(fields["due"] ?? 1439),
      EntryHint.validDay(day), (0..<1440).contains(due) else { throw Issue(L("请输入有效的截止时间")) }
    guard let column = boardInteger(fields["column"] ?? 0) else { throw Issue(L("请选择有效的看板列")) }
    if line.id != state.space.id { try includeColumns(state.space, in: &line, statuses: [column]) }
    guard line.boardColumns.contains(where: { $0.id == column }) else { throw Issue(L("请选择有效的看板列")) }
    let scope = TaskScope(line, selected: line.branches[i])
    let top = scope.tasks.lazy.filter { $0.status == column }.map(\.rank).min() ?? 1
    var task = Item(id: makeID(), createdAt: now, title: title, notes: entry.notes ?? "", day: day,
      due: due,
      priority: entry.priority ?? fields["priority"] as? Int ?? 1, status: column, rank: top - 1)
    try applyDetails(fields, to: &task)
    line.branches[i].tasks.insert(task, at: 0)
    line.events.append(event(target.branchId, "新增", title, task: task))
    replace(line)
    state.selection = target
  }

  mutating func transferTask(_ fields: [String: Any]) throws {
    let id: String = try fields.required("id")
    let owner: Selection = try fields.required("owner")
    let target: Selection = try fields.required("target")
    var source = state.space
    guard state.taskScope.owners[id] == owner,
      let from = source.branches.firstIndex(where: { $0.id == owner.branchId }),
      let index = source.branches[from].tasks.firstIndex(where: { $0.id == id })
    else { throw Issue(L("任务已变更，请重新选择。")) }
    guard owner != target else { return }
    let sameLine = source.id == target.repoId
    let destination = try line(target.repoId)
    var task = source.branches[from].tasks.remove(at: index)
    source.events.append(event(owner.branchId, "移出", task.title, task: task))
    var result = sameLine ? source : state.repos[destination]
    guard let to = result.branches.firstIndex(where: { $0.id == target.branchId }) else {
      throw Issue(L("所选主线或支线已不存在"))
    }
    guard !result.branches[to].tasks.contains(where: { $0.id == id }),
      result.branches[to].base?.contains(where: { $0.id == id }) != true,
      !result.branches.contains(where: { $0.ownTasks.contains { $0.id == id } })
    else { throw Issue(L("目标线上已有此任务或其历史副本，无法移动。")) }
    if !sameLine {
      // Independently created custom lists can have the same name but different IDs.
      // Never map a custom status onto a renamed built-in completion column.
      let columns = result.boardColumns
      if !columns.contains(where: { $0.id == task.status }) {
        let name = source.boardColumns.column(task.status).name.lowercased()
        if let match = columns.first(where: { $0.id >= 3 && $0.name.lowercased() == name }) {
          task.status = match.id
        } else {
          try includeColumns(source, in: &result, statuses: [task.status])
        }
      }
      let overview = TaskScope(result, selected: result.branches[0])
      let status = task.status
      task.rank = (overview.tasks.lazy.filter { $0.status == status }.map(\.rank).min() ?? 0) - 1
      replace(source)
    }
    result.branches[to].tasks.insert(task, at: 0)
    result.events.append(event(target.branchId, "移入", task.title, task: task))
    transfer = (id, owner, target)
    replace(result)
    if !sameLine || state.selection.branchId != "main" { state.selection = target }
  }

  mutating func updateTask(_ action: LocalAction, _ fields: [String: Any]) throws {
    let id: String = try fields.required("id")
    var line = state.space
    let scope = state.branch.id == "main" ? state.taskScope : nil
    let owner = scope?.owners[id]?.branchId ?? state.branch.id
    guard let i = line.branches.firstIndex(where: { $0.id == owner }),
      let j = line.branches[i].tasks.firstIndex(where: { $0.id == id })
    else { throw Issue(L("任务已变更，请重新选择。")) }
    let old = line.branches[i].tasks[j]
    var task = old
    var kind = "编辑"
    switch action {
    case .remove:
      kind = "删除"
      line.branches[i].tasks.remove(at: j)
    case .move:
      guard let status = boardInteger(fields["status"]), let list = line.boardColumns.first(where: { $0.id == status })
      else { throw Issue(L("请选择有效的看板列")) }
      guard let rank = line.placement(of: old, in: i, scope: scope, status: status,
        before: fields["before"] as? String) else { return }
      kind = old.status == status ? "调整顺序" : "移至" + list.name
      task.status = status
      task.rank = rank
    case .edit, .schedule:
      task.day = try fields.required("day")
      task.due = try fields.required("due")
      if action == .edit {
        task.title = try fields.required("name")
        task.notes = try fields.required("notes")
        task.priority = try fields.required("priority")
      }
      try applyDetails(fields, to: &task)
    default: throw Issue(L("未知任务操作"))
    }
    if action != .remove {
      guard task != old else { return }
      line.branches[i].tasks[j] = task
    }
    line.events.append(event(owner, kind, task.title, task: task))
    replace(line)
  }
}

private extension Space {
  mutating func placement(of task: Item, in owner: Int, scope: TaskScope?, status: Int,
    before: String?) -> Double? {
    let column = (scope?.tasks ?? branches[owner].tasks).filter { $0.status == status }.sorted { $0.rank < $1.rank }
    let others = column.filter { $0.id != task.id }
    let index = others.firstIndex { $0.id == before } ?? others.count
    if column.indices.contains(index), column[index].id == task.id { return nil }
    let left = index > 0 ? others[index - 1].rank : nil
    let right = index < others.count ? others[index].rank : nil
    guard let left else { return (right ?? 1) - 1 }
    guard let right else { return left + 1 }
    let midpoint = (left + right) / 2
    if left < midpoint && midpoint < right { return midpoint }

    // Equal ranks after offline inserts: re-space only visible originals, never legacy fork copies.
    let offset = task.rank == Double(index * 2 - 1) ? 1 : 0
    let ranks = Dictionary(uniqueKeysWithValues: others.enumerated().map { ($1.id, Double($0 * 2 + offset)) })
    for b in branches.indices where scope != nil || b == owner {
      for t in branches[b].tasks.indices {
        let id = branches[b].tasks[t].id
        if let rank = ranks[id], scope == nil || scope?.owners[id]?.branchId == branches[b].id {
          branches[b].tasks[t].rank = rank
        }
      }
    }
    return Double(index * 2 - 1 + offset)
  }
}
