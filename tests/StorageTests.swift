import CryptoKit
import Foundation

enum StorageTests {
  static func run(root: URL) throws {
    try CommandReplayTests.run(root)
    try merges(root)
    try validate()
    try tagMetadata()
    try transfers()
    try lineArchives()
    try rankAndDates()
    try backup(root)
  }

  private static func lineArchives() throws {
    typealias Value = OrderedJSON
    let storage = WorkspaceStorage()
    var line = try Value(encoding: SampleWorkspace.blank("Archive"))
    line["futureField"] = .string("retained")
    let base = Value.array([line])
    var archived = line
    archived["lineArchivedAt"] = .number("700")
    var renamed = line
    renamed["name"] = .string("Renamed story")
    renamed["nameChangedAt"] = .number("800")
    for (left, right) in [(archived, renamed), (renamed, archived)] {
      let result = try WorkspaceMerge().merge(base: base, local: .array([left]), remote: .array([right]))
      let merged = try Value(result["content"].text!).rows[0]
      precondition(merged["lineArchivedAt"].integer == 700 && merged["name"] == renamed["name"])
      precondition(merged["futureField"] == line["futureField"])
    }
    var invalid = archived
    invalid["lineArchivedAt"] = .number("0")
    precondition((try? WorkspaceValidation.validate(.array([invalid]))) == nil)
    var sample = try Value(encoding: SampleWorkspace.make()[0])
    sample["lineArchivedAt"] = .number("700")
    precondition((try? WorkspaceValidation.validate(.array([sample]))) == nil)
    var work = line, lanes = line["branches"].rows
    lanes[0]["tasks"] = sample["branches"].rows[0]["tasks"]
    work["branches"] = .array(lanes)
    for (left, right) in [(archived, work), (work, archived)] {
      precondition((try? WorkspaceMerge().merge(base: base, local: .array([left]), remote: .array([right]))) == nil)
    }
    work["lineArchivedAt"] = .number("700")
    precondition((try? WorkspaceValidation.validate(.array([work]))) == nil)
    var active = try Value(encoding: SampleWorkspace.blank("Archive"))
    active["spaceId"] = line["id"]
    active["lineName"] = .string("Active")
    let raw: Value = ["repos": .array([archived, active]),
      "selection": ["repoId": line["id"], "branchId": .string("main")]]
    let loaded = try Value(storage.run(raw.json, "load"))
    precondition(loaded["selection"]["repoId"] == active["id"] && loaded["repos"] == raw["repos"])
    print("Archived main line validation, merge, conflicting work and active selection recovery passed")
  }

  private static func transfers() throws {
    typealias Value = OrderedJSON
    let storage = WorkspaceStorage()
    func apply(_ json: Value, _ action: LocalAction, _ fields: [String: Any], _ now: Int64) throws -> Value {
      let state = try JSONDecoder().decode(Workspace.self, from: Data(json.json.utf8))
      var command = LocalCommands(state, author: ChangeAuthor(github: nil, localName: "Alex"), now: now)
      try command.run(action, fields)
      return try Value(storage.commit(json.json, previous: state, commands: command))
    }
    var base = try Value(storage.run("", "load"))
    var lines = base["repos"].rows, branches = lines[0]["branches"].rows
    var tasks = branches[0]["tasks"].rows
    tasks[0]["future"] = ["field": .string("retain")]
    branches[0]["tasks"] = .array(tasks)
    lines[0]["branches"] = .array(branches)
    base["repos"] = .array(lines)
    let main = Selection(repoId: lines[0].id, branchId: "main")
    let lane = Selection(repoId: main.repoId, branchId: branches[1].id)
    let id = tasks[0].id
    let moved = try apply(base, .transferTask, ["id": id, "owner": main, "target": lane], 500)
    let result = moved["repos"].rows[0]
    precondition(result["branches"].rows[1]["tasks"].rows[0]["future"] == tasks[0]["future"])
    precondition(result["events"].rows.last!["task"]["future"] == tasks[0]["future"])
    precondition(result["events"].rows.last!["author"]["localName"].text == "Alex")
    precondition(result["branches"].rows[0]["taskEdits"][id]["removed"].integer == 500)
    precondition(result["branches"].rows[1]["taskEdits"][id]["added"].integer == 500)
    let updated = try apply(base, .schedule, ["id": id, "day": "2029-04-15", "due": 555], 600)
    func merge(_ left: Value, _ right: Value) throws -> Value {
      let merged = try WorkspaceMerge().merge(base: base["repos"], local: left["repos"], remote: right["repos"])
      return try Value(merged["content"].text!)
    }
    for (left,right) in [(moved, updated), (updated, moved)] {
      let merged = try merge(left, right)
      let combined = merged.rows[0]["branches"].rows
      precondition(combined[0]["tasks"].rows.byID[id] == nil)
      precondition(combined[1]["taskEdits"][id]["added"].integer == 500)
      let task = combined[1]["tasks"].rows.byID[id]!
      precondition(task["due"].integer == 555 && task["day"].text == "2029-04-15")
      precondition(task["future"] == tasks[0]["future"])
      let state = try JSONDecoder().decode(Workspace.self, from: Data(base.overlay(["repos": merged]).json.utf8))
      let row = state.detail(overview: true).timeline.rows.first { $0.id == lane.branchId }!
      precondition(row.slots.values.joined().first { $0.id == id }?.due == 555)
    }
    let another = try apply(base, .branch, ["name": "Alternate"], 550)
    let other = Selection(repoId: main.repoId, branchId: another["selection"]["branchId"].text!)
    let selected = try apply(another, .select, ["repo": main.repoId], 570)
    let competing = try apply(selected, .transferTask, ["id": id, "owner": main, "target": other], 600)
    precondition((try? merge(moved, competing)) == nil)
    let first = try apply(base, .renameBranch, ["repo": main.repoId, "id": lane.branchId, "name": "First"], 700)
    let second = try apply(base, .renameBranch, ["repo": main.repoId, "id": lane.branchId, "name": "Second"], 800)
    for (left, right) in [(first, second), (second, first)] {
      let combined = try merge(left, right).rows[0]["branches"].rows[1]
      precondition(combined["name"].text == "Second" && combined["nameChangedAt"].integer == 800)
    }
    print("Task transfer metadata, concurrent edits, competing destinations and branch rename merge passed")
  }

  static func tagMetadata() throws {
    let storage = WorkspaceStorage()
    var data = try OrderedJSON(storage.run("", "load"))
    var lines = data["repos"].rows, branches = lines[0]["branches"].rows, tasks = branches[0]["tasks"].rows
    tasks[0]["tags"] = try OrderedJSON(#"[{"name":"Alpha","color":"red","extra":{"v":5}}]"#)
    branches[0]["tasks"] = .array(tasks)
    lines[0]["branches"] = .array(branches)
    data["repos"] = .array(lines)
    let state = try JSONDecoder().decode(Workspace.self, from: Data(data.json.utf8))
    let target = state.tagTarget(TaskTag(name: "Alpha", color: "red"))
    var command = LocalCommands(state, author: ChangeAuthor(github: nil, localName: "Local"))
    try command.manageTag(TagChange(target: target, replacement: TaskTag(name: "Beta", color: "green")))
    let result = try OrderedJSON(storage.commit(data.json, previous: state, commands: command))
    let updated = result["repos"].rows[0]
    let tag = updated["branches"].rows[0]["tasks"].rows[0]["tags"].rows[0]
    precondition(tag["name"].text == "Beta" && tag["extra"]["v"].integer == 5)
    precondition(updated["events"].rows.last!["task"]["tags"].rows[0] == tag)
  }

  static func merges(_ root: URL) throws {
    let lines = try String(contentsOf: root.appendingPathComponent("merges.jsonl"), encoding: .utf8)
      .split(separator: "\n")
    precondition(lines.count == 35)
    for (i, line) in lines.enumerated() {
      let sample = try OrderedJSON(String(line))
      do {
        let actual = try WorkspaceMerge().merge(base: sample["base"], local: sample["local"], remote: sample["remote"])
        precondition(sample["error"] == .missing, "Accepted merge conflict at \(i)")
        for key in ["localWins","remoteWins","ties"] { precondition(actual[key] == sample[key], "Merge \(i) \(key)") }
        let expected = try JSONSerialization.jsonObject(with: Data(sample["result"].json.utf8)) as! NSArray
        let result = try JSONSerialization.jsonObject(with: Data(actual["content"].text!.utf8)) as! NSArray
        precondition(result == expected, "Merged data mismatch at \(i)")
      } catch {
        precondition(sample["error"].text == error.localizedDescription, "Merge \(i): \(error)")
      }
    }
    print("All 35 previous three-way merge results, conflicts and winner counts matched")
  }

  static func validate() throws {
    typealias Value = OrderedJSON
    let source = #"{"z":"👩🏽‍💻\n\u0000\\\"","unknown":[null,true,-0.1,1e-7],"a":"x/y"}"#
    let result = try Value(source)
    precondition(result.json.utf8.elementsEqual(source.utf8))
    for raw in ["", "{", "[1,]", #"{"a":0,"a":1}"#, "1e", "01", "false true", "1e999", "\"\\",
      String(repeating: "[", count: 200) + String(repeating: "]", count: 200)] {
      precondition((try? Value(raw)) == nil)
    }
    let storage = WorkspaceStorage()
    precondition((try? storage.run("{}", "repos")) == nil)
    precondition((try? storage.run("", "visible", ["content": "null"])) == nil)
    let state = try Value(storage.run("", "load"))
    let repo = state["repos"].rows[0]
    try WorkspaceValidation.validate(state["repos"])
    let main = repo["branches"].rows[0]
    func reject(_ line: Value) {
      precondition((try? WorkspaceValidation.validate(.array([line]))) == nil)
    }
    var invalidPreset = repo
    invalidPreset["tagPresets"] = ["work": ["tagChangedAt": .number("0")]]
    reject(invalidPreset)
    invalidPreset["tagPresets"] = try Value(#"{"work":{"tagChangedAt":1,"tag":{"name":"A","color":"bad"}}}"#)
    reject(invalidPreset)
    for invalid in ["{}", "[]", "[1]", #"[{"id":"a"}]"#] {
      precondition((try? WorkspaceValidation.validate(Value(invalid))) == nil)
    }
    for (key, value) in [("status","999"), ("rank","true"), ("due","1440"), ("priority","3"),
      ("createdAt","-2"), ("id","42"), ("day",#""2025-02-29""#),
      ("assignee",#"{"id":1,"login":"invalid/login"}"#),
      ("assignee",#"{"id":1,"login":"valid","token":"bad"}"#), ("additionalAssignees","[]"),
      ("tags",#"[{"name":"New","color":"red"},{"name":"new","color":"blue"}]"#),
      ("tags",#"[{"name":"bad","color":"transparent"}]"#)] {
      var tasks = main["tasks"].rows, branches = repo["branches"].rows, invalid = repo
      tasks[0][key] = try Value(value)
      branches[0]["tasks"] = .array(tasks)
      invalid["branches"] = .array(branches)
      reject(invalid)
    }
    for author in [#"{"localName":""}"#, #"{"github":{"id":0,"login":"bad"}}"#,
      #"{"localName":"x","github":{"id":1,"login":"ok"}}"#] {
      var events = repo["events"].rows, invalid = repo
      events[0]["author"] = try Value(author)
      invalid["events"] = .array(events)
      reject(invalid)
    }
    for order in ["[2,1,1]", "[0,1]", "[0,1,2,14]", "null"] {
      var invalid = repo
      invalid["columnOrder"] = try Value(order)
      invalid["columnOrderChangedAt"] = .number("12")
      reject(invalid)
    }
    print("Ordered JSON, import validation, membership, tags, dates, events and column IDs passed")
  }

  static func rankAndDates() throws {
    let storage = WorkspaceStorage()
    var sample = try OrderedJSON(storage.run("", "load"))
    var repos = sample["repos"].rows, branches = repos[0]["branches"].rows
    var tasks = branches[0]["tasks"].rows
    tasks[0]["rank"] = .number("0.000001")
    branches[0]["tasks"] = .array(tasks)
    repos[0]["branches"] = .array(branches)
    sample["repos"] = .array(repos)
    let state = try JSONDecoder().decode(Workspace.self, from: Data(sample.json.utf8))
    var command = LocalCommands(state, author: ChangeAuthor(github: nil, localName: "版本对照"))
    try command.run(.schedule, ["id": tasks[0].id, "day": "2028-02-29", "due": 123])
    let next = try OrderedJSON(storage.commit(sample.json, previous: state, commands: command))
    let main = next["repos"].rows[0]["branches"].rows[0]
    precondition(main["tasks"].rows[0]["rank"] == .number("0.000001"))
    precondition(main["taskEdits"][tasks[0].id]["position"] == .missing)
    precondition(main["taskEdits"][tasks[0].id]["deadline"].positiveTime)
    for value in [true, "1", 1.5] as [Any] {
      precondition((try? command.run(.new, ["name": "无效列 今天", "column": value])) == nil)
      precondition((try? command.run(.moveColumn, ["id": 1, "target": value])) == nil)
    }

    let today = "2026-12-31"
    func parse(_ text: String) -> EntryHint { EntryHint.parse(text, today: today) }
    precondition(Clock.key(Clock.first(Clock.date("2027-01-01"), .weekOfYear)) == "2026-12-28")
    precondition(parse("评审首页 明天 15:00 P1 // 带上两版方案") ==
      EntryHint(title: "评审首页", notes: "带上两版方案", day: "2027-01-01", due: 900, priority: 0))
    precondition(parse("讨论 P1 方案 p3 2028-02-29 0：00") ==
      EntryHint(title: "讨论 P1 方案", notes: "", day: "2028-02-29", due: 0, priority: 2))
    precondition(parse("申请 2027-02-29").error?.contains("日期") == true)
    precondition(parse("跑步 24:01").error?.contains("时间") == true)
    precondition(parse("明天").title == "明天")
    precondition(priorityOrder.map { priorities[$0] } == ["低", "中", "高"])
    for (name, level) in [("低", 2), ("中", 1), ("高", 0)] {
      precondition(parse("确认 高 分辨率 明天 15:00 " + name + " // 保留 中") ==
        EntryHint(title: "确认 高 分辨率", notes: "保留 中", day: "2027-01-01", due: 900, priority: level))
      precondition(parse("交付 " + name + " 今天").priority == level)
      precondition(parse(name).title == name)
    }
    precondition(parse("评审中 明天").title == "评审中" && parse("评审中 明天").priority == nil)

    var items = Array(state.branch.tasks.prefix(4))
    for (index, day) in ["2024-02-29", "2024-02-29", "2025-01-01", ""].enumerated() {
      items[index].day = day
      items[index].priority = index == 1 ? 0 : 1
    }
    func heat(_ year: String, filter: Int = -1) -> HeatmapTasks {
      HeatmapTasks(items, yearOf: Clock.date(year + "-01-01"), filter: filter, selectedDay: nil)
    }
    precondition(heat("2024").counts == ["2024-02-29": 2])
    precondition(heat("2024").items.filter { $0.day.isEmpty }.count == 1)
    precondition(heat("2024", filter: 0).deadlineCount == 1 && heat("2025").deadlineCount == 1)
    print("Fractional ranks, invalid drops, priority shortcuts, leap days and year boundaries passed")
  }

  static func backup(_ root: URL) throws {
    let bytes = try Data(contentsOf: root.appendingPathComponent("native.enc"))
    let text = try String(contentsOf: root.appendingPathComponent("workspace.json"), encoding: .utf8)
    let expected = try OrderedJSON(text)["repos"].json
    let password = "备份测试密钥-é-daypick"
    for word in [password, "设计工作室", "首页改版评审"] {
      precondition(bytes.range(of: Data(word.utf8)) == nil)
    }
    let sealed = try Vault.seal(expected, password: password)
    precondition(bytes.prefix(32) != sealed.prefix(32))
    for index in [0, 4, 24, 32, bytes.count-1] {
      var corrupt = bytes
      corrupt[index] ^= 1
      precondition((try? Vault.open(corrupt, password: password)) == nil)
    }
    precondition((try? Vault.seal(expected, password: "1234")) == nil)
    let clear = try Vault.open(Data(base64Encoded: bytes.base64EncodedString())!, password: password)
    precondition(clear == expected && Vault.hash(clear) != Vault.hash("[]"))
    // Recreate the original binary vector byte for byte, using its recorded salt and nonce.
    let reference = try Data(contentsOf: root.appendingPathComponent("reference.enc"))
    let header = reference.prefix(32)
    let box = try AES.GCM.seal(Data(("{\"version\":1,\"repos\":" + expected + "}").utf8),
      using: Vault.key(password, salt: header.subdata(in: 4..<20)),
      nonce: AES.GCM.Nonce(data: header.suffix(12)), authenticating: header)
    precondition(header + box.ciphertext + box.tag == reference)
    print("Legacy DPK1 test vector, plaintext isolation, fresh nonce and tamper checks passed")
  }
}
