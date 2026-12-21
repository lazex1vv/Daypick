import Foundation

// Only store overrides. Unmodified suggestions follow the display language.
// An absent tag in an override means the suggestion was explicitly deleted.
struct TagPreset: Codable {
  let tag: TaskTag?
  let tagChangedAt: Int64
}

struct TagTarget: Equatable {
  struct Use: Equatable {
    let owner: Selection
    let taskID: String
    let tag: TaskTag
  }

  let storyID: String
  let tag: TaskTag
  let presets: [String: TaskTag]
  let uses: [Use]
}

struct TagChange {
  let target: TagTarget
  let replacement: TaskTag?

  func applying(to tags: [TaskTag]) -> [TaskTag] {
    tags.compactMap { $0.id == target.tag.id ? replacement : $0 }
  }
}

extension Workspace {
  fileprivate var presetLine: Space {
    storyLines.first { $0.id == space.storyID } ?? storyLines[0]
  }

  private var presets: [(key: String, tag: TaskTag)] {
    let overrides = presetLine.tagPresets ?? [:]
    return [
      ("work", TaskTag(name: L("工作"), color: "blue")),
      ("personal", TaskTag(name: L("生活"), color: "green")),
      ("study", TaskTag(name: L("学习"), color: "purple")),
      ("followUp", TaskTag(name: L("跟进"), color: "orange")),
    ].compactMap { key, original in
      guard let override = overrides[key] else { return (key, original) }
      return override.tag.map { (key, $0) }
    }
  }

  func tagChoices(extra: [TaskTag] = []) -> [TaskTag] {
    var seen = Set<String>()
    return (tagOptions + extra + presets.map(\.tag)).filter { seen.insert($0.id).inserted }
  }

  func tagTarget(_ tag: TaskTag) -> TagTarget {
    var uses = [TagTarget.Use]()
    for line in lines {
      for branch in line.branches {
        let owner = Selection(repoId: line.id, branchId: branch.id)
        for task in branch.ownTasks {
          if let match = task.selectedTags.first(where: { $0.id == tag.id }) {
            uses.append(.init(owner: owner, taskID: task.id, tag: match))
          }
        }
      }
    }
    let matches = presets.filter { $0.tag.id == tag.id }.map { ($0.key, $0.tag) }
    return TagTarget(storyID: space.storyID, tag: tag, presets: Dictionary(uniqueKeysWithValues: matches), uses: uses)
  }

  func validateTagChange(_ change: TagChange) throws {
    let target = change.target
    // A sync may have changed the story or the affected tasks during confirmation.
    guard tagTarget(target.tag) == target else {
      throw Issue(L("标签或关联任务已变更，请重新选择。"))
    }
    if let tag = change.replacement {
      guard !tag.name.isEmpty, tag.name == tag.name.clean, TaskTag.colors.contains(tag.color)
      else { throw Issue(L("请检查标签名称和颜色")) }
      guard tag.id == target.tag.id || !tagChoices().contains(where: { $0.id == tag.id })
      else { throw Issue(L("标签名称已存在")) }
    }
  }
}

extension LocalCommands {
  mutating func manageTag(_ change: TagChange) throws {
    try state.validateTagChange(change)
    let target = change.target
    tagChange = change
    let byOwner = Dictionary(grouping: target.uses, by: \.owner)
    let presetLine = state.presetLine.id
    // Story-wide presets stay on the original line even once its tasks are read-only.
    for var line in state.storyLines where !line.isArchived || line.id == presetLine {
      var changed = false
      if line.id == presetLine && !target.presets.isEmpty {
        var overrides = line.tagPresets ?? [:]
        for key in target.presets.keys {
          overrides[key] = TagPreset(tag: change.replacement, tagChangedAt: now)
        }
        line.tagPresets = overrides
        changed = true
      }
      for i in line.branches.indices {
        let owner = Selection(repoId: line.id, branchId: line.branches[i].id)
        guard let uses = byOwner[owner] else { continue }
        let ids = Set(uses.map(\.taskID))
        for j in line.branches[i].tasks.indices where ids.contains(line.branches[i].tasks[j].id) {
          var task = line.branches[i].tasks[j]
          task.selectedTags = change.applying(to: task.selectedTags)
          guard task != line.branches[i].tasks[j] else { continue }
          line.branches[i].tasks[j] = task
          line.events.append(event(owner.branchId, "编辑", task.title, task: task))
          changed = true
        }
      }
      if changed { replace(line) }
    }
  }
}
