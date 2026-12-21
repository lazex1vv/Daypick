import Foundation

/// Validate imports before any models can use positional indexes or unique-key dictionaries.
enum WorkspaceValidation {
  typealias Value = OrderedJSON

  private static func check(_ valid: Bool) throws {
    if !valid { throw Value.invalid }
  }

  private static func unique(_ value: Value) throws -> [Value] {
    var ids = Set<String>()
    try check(value.isArray && value.rows.allSatisfy { $0["id"].text?.isEmpty == false && ids.insert($0.id).inserted })
    return value.rows
  }

  private static func member(_ value: Value) throws -> Int64 {
    guard value.members.count == 2, let id = value["id"].integer, let login = value["login"].text,
      GitHubMember(id: Int64(id), login: login).valid else { throw Value.invalid }
    return Int64(id)
  }

  static func author(_ value: Value) throws {
    try check(value.members.count == 1)
    if let name = value["localName"].text {
      try check(!name.clean.isEmpty && name.utf16.count <= 120 &&
        !name.utf8.contains { $0 < 32 || $0 == 127 })
    } else {
      _ = try member(value["github"])
    }
  }

  private static func task(_ t: Value, statuses: Set<Int>) throws {
    guard t["id"].text?.isEmpty == false, let title = t["title"].text, !title.isEmpty, t["notes"].text != nil,
      let status = t["status"].integer, statuses.contains(status), case .number = t["rank"],
      let priority = t["priority"].integer, priorities.indices.contains(priority),
      let day = t["day"].text, day.isEmpty || EntryHint.validDay(day),
      let time = t["due"].integer, (0..<1440).contains(time),
      t["createdAt"] == .missing || t["createdAt"].positiveTime else { throw Value.invalid }

    if t["assignee"] != .missing || t["additionalAssignees"] != .missing {
      var seen = Set([try member(t["assignee"])])
      let extra = t["additionalAssignees"]
      try check(extra == .missing || extra.isArray)
      for value in extra.rows { try check(seen.insert(try member(value)).inserted) }
    }
    if t["tags"] != .missing {
      try check(t["tags"].isArray)
      var names = Set<String>()
      for tag in t["tags"].rows {
        try check(names.insert(try tagID(tag)).inserted)
      }
    }
  }

  private static func tagID(_ tag: Value) throws -> String {
    guard let name = tag["name"].text?.clean, !name.isEmpty,
      let color = tag["color"].text, TaskTag.colors.contains(color) else { throw Value.invalid }
    return name.lowercased()
  }

  private static func columns(_ line: Value) throws -> Set<Int> {
    var ids = Set<Int>()
    if line["columns"] == .missing {
      ids = Set(BoardColumn.defaults.map(\.id))
    } else {
      let columns = line["columns"].rows
      guard columns.count >= BoardColumn.defaults.count else { throw Issue(L("看板列表不完整")) }
      var names = Set<String>()
      for (index, column) in columns.enumerated() {
        guard let id = column["id"].integer, (0...9_007_199_254_740_991).contains(id),
          ids.insert(id).inserted, index >= BoardColumn.defaults.count || id == index
        else { throw Issue(L("无效的看板列")) }
        guard let name = column["name"].text, !name.isEmpty, name.clean == name,
          !name.contains("\n"), !name.contains("\r") else { throw Issue(L("请填写列表名称")) }
        guard names.insert(name.lowercased()).inserted else { throw Issue(L("列表名称已存在")) }
        guard BoardColumn.icons.contains(where: { $0.0 == column["icon"].text })
        else { throw Issue(L("请选择列表图标")) }
      }
    }
    let order = line["columnOrder"]
    if order != .missing || line["columnOrderChangedAt"] != .missing {
      let listed = Set(order.rows.compactMap(\.integer))
      try check(listed.count == order.rows.count && listed.isSubset(of: ids)
        && BoardColumn.defaults.allSatisfy { listed.contains($0.id) } && line["columnOrderChangedAt"].positiveTime)
    }
    return ids
  }

  @discardableResult static func validate(_ repos: Value) throws -> [Value] {
    let lines = try unique(repos)
    try check(!lines.isEmpty)
    var stories = [String: String]()
    var titles = [String: Set<String>]()
    for line in lines {
      guard let name = line["name"].text, !name.isEmpty else { throw Value.invalid }
      for key in ["spaceId", "lineName"] where line[key] != .missing {
        try check(line[key].text?.isEmpty == false)
      }
      let story = line.storyID
      try check(stories[story] == nil || stories[story] == name)
      stories[story] = name
      try check(titles[story, default: []].insert(line["lineName"].text ?? "默认主线").inserted)
      let statuses = try columns(line)
      if line["tagPresets"] != .missing {
        guard case .object(let presets) = line["tagPresets"] else { throw Value.invalid }
        for override in presets {
          try check(override.value["tagChangedAt"].positiveTime)
          if override.value["tag"] != .missing { _ = try tagID(override.value["tag"]) }
        }
      }
      let branches = try unique(line["branches"])
      let archives = try unique(line["history"])
      let ids = Set((branches + archives).map(\.id))
      try check(branches.first?.id == "main" && ids.count == branches.count + archives.count)
      if line["lineArchivedAt"] != .missing {
        try check(line["lineArchivedAt"].positiveTime && branches.count == 1 &&
          branches[0]["tasks"].rows.allSatisfy { $0["status"].integer == 2 })
      }
      for branch in branches + archives {
        try check(branch["name"].text?.isEmpty == false)
        if branch["colorSlot"] != .missing { try check(branch["colorSlot"].positiveTime) }
      }
      for branch in branches {
        if branch["parentTaskId"] != .missing {
          try check(branch.id != "main" && branch["parentTaskId"].text?.isEmpty == false)
        }
        for value in try unique(branch["tasks"]) { try task(value, statuses: statuses) }
        if branch.id != "main" {
          for value in try unique(branch["base"]) { try task(value, statuses: statuses) }
        }
      }
      var closed = [String: String]()
      for archive in archives {
        let state = archive["state"]
        if state == .missing || state == .null { continue } // Legacy merge archive.
        try check(state.text == "completed" || state.text == "deleted")
        if state.text == "completed" {
          for value in try unique(archive["tasks"]) {
            try task(value, statuses: statuses)
            try check(value["status"].integer == 2)
          }
        }
        closed[archive.id] = state.text
      }
      var known = Set<String>()
      for event in try unique(line["events"]) {
        guard let branch = event["branch"].text, ids.contains(branch), let kind = event["kind"].text,
          !kind.isEmpty, event["title"].text?.isEmpty == false else { throw Value.invalid }
        if event["author"] != .missing { try author(event["author"]) }
        switch kind {
        case "root", "fork":
          try check((kind == "root" ? branch == "main" : known.contains("main")) && known.insert(branch).inserted)
        case "merge":
          try check(branch == "main" && known.contains(event["source"].text ?? ""))
        case "completed", "deleted":
          try check(closed.removeValue(forKey: branch) == kind && event["task"].isAbsent && event["source"].isAbsent)
        default:
          try task(event["task"], statuses: statuses)
          try check(event["source"].isAbsent)
        }
        try check(known.contains(branch))
      }
      try check(known == ids && closed.isEmpty)
    }
    return lines
  }
}

private extension OrderedJSON {
  var isAbsent: Bool { self == .missing || self == .null }
}
