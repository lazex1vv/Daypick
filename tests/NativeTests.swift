import Foundation

@main struct NativeTests {
  @MainActor private static func checkBranchDetails(root: URL, original: Space) throws {
    let dir = root.appendingPathComponent("branch-detail")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: root.appendingPathComponent("workspace.json"),
      to: dir.appendingPathComponent("workspace.json"))
    let store = Store(root: dir)
    let raw = try store.query("repos")
    let main = original.branches[0], a = original.branches[1], b = original.branches[2]
    precondition(main.ownTasks == main.tasks && main.ownTasks.count == 8)
    precondition(a.tasks.count == 7 && b.tasks.count == 8)
    precondition(a.ownTasks.count == 2 && b.ownTasks.count == 2)
    let inherited = b.tasks.first { main.tasks.contains($0) }!
    store.select(original.id, b.id)
    precondition(store.workspace!.branch.ownTasks == b.ownTasks)
    store.select(original.id, a.id)
    precondition(store.workspace!.branch.ownTasks == a.ownTasks)
    let untouched = try store.query("repos")
    precondition(raw == untouched)
    store.select(original.id, b.id)
    precondition(store.change("move", ["id": inherited.id, "status": 2]))
    let own = store.workspace!.branch.ownTasks
    precondition(own == b.ownTasks && !own.contains { $0.id == inherited.id })
    struct Detail: Decodable {
      struct Timeline: Decodable {
        struct Track: Decodable { let id, name: String; let index, colorSlot: Int }
        let rows: [Track]
      }
      let timeline: Timeline
    }
    let overview = try store.read("lineDetail", as: Detail.self).timeline.rows
    let solo = try store.read("branchDetail", as: Detail.self).timeline.rows
    precondition(solo.count == 1 && solo[0].index == 0 && solo[0].id == b.id && solo[0].name == b.name)
    precondition(solo[0].colorSlot == original.colorSlot(b.id))
    precondition(solo[0].colorSlot == overview.first { $0.id == b.id }?.colorSlot)
    precondition(solo[0].colorSlot != original.colorSlot(a.id) && solo[0].colorSlot != 0)
    let detail = try store.query("branchDetail")
    precondition(own.allSatisfy { detail.contains($0.id) })
    precondition(!detail.contains(inherited.id) && !detail.contains(a.id))
    store.select(original.id)
    precondition(store.workspace!.branch.ownTasks == main.tasks)
    precondition(store.change("branch", ["name": "空支线"]))
    precondition(store.workspace!.branch.ownTasks.isEmpty)
    let empty = try store.read("branchDetail", as: Detail.self).timeline.rows
    precondition(empty.count == 1 && empty[0].index == 0)
    precondition(empty[0].id == store.workspace!.branch.id)
    precondition(!overview.contains { $0.colorSlot == empty[0].colorSlot })
    store.composerDeadline = Clock.date("2026-12-15", 1439)
    store.draft = main.tasks[0].title
    store.add()
    let added = store.workspace!.branch.ownTasks
    precondition(added.count == 1 && added[0].id != main.tasks[0].id)
    precondition(store.workspace!.space.tasks == main.tasks)
    print("Selected branch tasks, legacy copies, empty branches and independent additions passed")
  }

  @MainActor private static func checkMainOverview(root: URL) throws {
    let dir = root.appendingPathComponent("main-overview")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: root.appendingPathComponent("workspace.json"),
      to: dir.appendingPathComponent("workspace.json"))
    let store = Store(root: dir)
    let w = store.workspace!
    let line = w.space
    let a = line.branches[1], b = line.branches[2]
    let task = a.ownTasks[0]
    let scope = w.taskScope
    precondition(scope.tasks.count == 12 && line.taskCount == 12)
    precondition(scope.origins.count == 4 && scope.origins[task.id] == a.name)
    precondition(scope.tasks == line.tasks + a.ownTasks + b.ownTasks)
    let graph = try store.query("lineDetail")
    precondition(scope.tasks.allSatisfy { graph.contains($0.id) })
    precondition(!graph.contains(w.repos[1].tasks[0].id))
    precondition(store.change("edit", ["id":task.id, "name":"从主线编辑", "day":"", "due":1439, "priority":0, "notes":""]))
    precondition(store.change("move", ["id":task.id, "status":1]))
    precondition(store.change("schedule", ["id":task.id, "day":"2026-12-16", "due":620]))
    let after = store.workspace!
    precondition(after.selection == w.selection && after.space.tasks == line.tasks)
    precondition(after.space.branches[2].tasks == b.tasks)
    let edited = after.space.branches[1].ownTasks.first { $0.id == task.id }!
    precondition(edited.title == "从主线编辑" && edited.status == 1 && edited.due == 620)
    precondition(store.change("remove", ["id":task.id], undo:"撤销"))
    precondition(store.workspace!.taskScope.tasks.count == 11 && store.workspace!.space.tasks == line.tasks)
    store.undo()
    store.select(line.id, a.id)
    precondition(store.workspace!.taskScope.tasks.count == 2)
    precondition(store.workspace!.taskScope.tasks.contains(edited))
    precondition(store.workspace!.taskScope.origins.isEmpty)
    store.select(line.id, b.id)
    precondition(store.workspace!.taskScope.tasks == b.ownTasks)
    store.select(line.id)
    precondition(store.workspace!.taskScope.tasks.count == 12)
    precondition(store.change("newLine", ["space":line.storyID, "name":"同一故事的独立主线"]))
    precondition(store.workspace!.taskScope.tasks.isEmpty)
    store.select(line.id)
    precondition(store.workspace!.taskScope.tasks.count == 12)
    print("Main line overview, origin routing, undo and sibling isolation passed")
  }

  private static func checkAssigneeFilter(_ original: Workspace) {
    var workspace = original
    let index = workspace.repos.firstIndex { $0.id == workspace.space.id }!
    let alice = GitHubMember(id: 101, login: "test-alice")
    let bob = GitHubMember(id: 102, login: "test-bob")
    let chris = GitHubMember(id: 103, login: "test-chris")
    workspace.repos[index].branches[0].tasks[0].assignees = [alice, bob]
    workspace.repos[index].branches[0].tasks[1].assignees = [chris]
    let expected = Set(workspace.space.tasks.prefix(2).map(\.id))
    let selection: Set<Int64> = [bob.id, chris.id]
    let scope = TaskScope(workspace.space, selected: workspace.branch, assignees: selection)
    precondition(Set(scope.tasks.map(\.id)) == expected)
    precondition(Set(scope.owners.keys) == expected)
    precondition(scope.boardItem(nil, filter: -1).map { expected.contains($0.id) } == true)
    let timeline = workspace.detail(overview: true, assignees: selection).timeline
    precondition(Set(timeline.rows.flatMap { $0.slots.values.joined().map(\.id) }) == expected)
    precondition(timeline.rows.map(\.forkKey) == workspace.detail(overview: true).timeline.rows.map(\.forkKey))
  }

  @MainActor static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    try await checkAvatarCache(root: root)
    let store = Store(root: root)
    guard let w = store.workspace else { throw Issue(store.error ?? "load failed") }
    let json = try store.query("repos")
    let pass = "备份测试密钥-e\u{301}-daypick"
    let reference = try Data(contentsOf: root.appendingPathComponent("reference.enc"))
    let clear = try Vault.open(reference, password: pass)
    precondition(json == clear)
    let native = try Vault.seal(json, password: pass)
    try native.write(to: root.appendingPathComponent("native.enc"))
    var tampered = native
    tampered[42] ^= 1
    precondition((try? Vault.open(tampered, password: pass)) == nil)
    precondition((try? Vault.open(native, password: "wrong-password-test")) == nil)
    precondition(w.branch.tasks.count == 8)
    try StorageTests.run(root: root)
    try MigrationTests.run(root: root)
    try checkBranchDetails(root: root, original: w.space)
    try checkMainOverview(root: root)
    checkAssigneeFilter(w)
    precondition(store.change("branch", ["name": "独立分支"]))
    store.draft = "准备评审 明天 11:30 P1 // 评审材料"
    store.add()
    let b = store.workspace!.branch
    let t = b.tasks[0]
    precondition(t.title == "准备评审" && t.due == 690 && t.priority == 0 && t.notes == "评审材料")
    precondition(store.change("move", ["id": t.id, "status": 1]))
    precondition(store.workspace!.branch.tasks.first { $0.id == t.id }!.status == 1)
    precondition(store.change("schedule", ["id": t.id, "day": "2026-12-20", "due": 600]))
    let graph = try store.query("timeline")
    precondition(graph.contains("2026-12-20"))
    store.closeBranch(false, true)
    precondition(store.workspace!.space.history[0].tasks!.allSatisfy { $0.status == 2 })
    precondition(store.workspace!.branch.tasks == w.branch.tasks)
    store.undo()
    precondition(store.workspace!.branch.id == b.id)
    precondition(store.change("merge", ["choices": [String: String]()]))
    let restored = Store(root: root)
    precondition(restored.workspace!.branch.tasks.count == 9)
    precondition(restored.workspace!.space.history.first?.id == b.id)
    let before = try Data(contentsOf: store.file)
    precondition(!store.change("replace", ["content": "[]", "sync": [:]]))
    let after = try Data(contentsOf: store.file)
    precondition(before == after)
    let initial = restored.workspace!.space
    let first = initial.tasks[0]
    let second = initial.tasks[1]
    let foreign = restored.workspace!.repos[1].tasks[0]
    precondition(!restored.change("branch", ["name": "无效", "parentTaskId": foreign.id]))
    precondition(restored.change("branch", ["name": "来源测试", "parentTaskId": first.id]))
    let linked = restored.workspace!.branch
    precondition(linked.tasks == initial.tasks)
    let groups = restored.workspace!.space.branchGroups
    precondition(groups[first.id]?.contains { $0.id == linked.id } == true)
    precondition(groups[second.id]?.contains { $0.id == linked.id } != true)
    precondition(restored.change("branch", ["name": "旧版分支"]))
    let legacy = restored.workspace!.branch
    precondition(restored.workspace!.space.branchGroups[nil]?.first?.id == legacy.id)
    func link(_ branch: String, _ task: Item) -> Bool {
      restored.change("linkBranch", ["repo": initial.id, "id": branch, "parentTaskId": task.id])
    }
    precondition(!link("main", first))
    precondition(!link(legacy.id, foreign))
    precondition(link(legacy.id, first))
    precondition(restored.workspace!.branch.tasks == legacy.tasks)
    let reload = Store(root: root)
    let children = reload.workspace!.space.branchGroups[first.id]!.map(\.id)
    precondition(children.contains(legacy.id) && children.contains(linked.id))
    reload.select(initial.id)
    precondition(reload.change("remove", ["id": first.id], undo: "移除来源"))
    precondition(reload.workspace!.space.branchGroups[nil]?.map(\.id) == children)
    reload.undo()
    precondition(reload.workspace!.space.branchGroups[first.id]?.map(\.id) == children)
    let origin = CGPoint(x: 30, y: 14)
    precondition(MenuAim.contains(CGPoint(x: 125, y: 71), from: origin, right: 174, height: 126))
    precondition(!MenuAim.contains(CGPoint(x: 36, y: 51), from: origin, right: 174, height: 126))
    precondition(!MenuAim.contains(CGPoint(x: 22, y: 12), from: origin, right: 174, height: 126))
    let storyID = reload.workspace!.space.storyID
    precondition(reload.change("newLine", ["space": storyID, "name": "第二条主线"]))
    precondition(reload.workspace!.lines.count == 2)
    precondition(reload.workspace!.stories.count == 2)
    precondition(reload.change("new", ["name": "主线独有", "priority": 1, "day": "2026-12-15", "due": 1439]))
    precondition(reload.change("branch", ["name": "并行支线"]))
    precondition(reload.workspace!.branch.tasks.isEmpty)
    precondition(reload.workspace!.space.tasks.count == 1)
    precondition(reload.change("deleteSpace", ["space": storyID], undo: "删除故事"))
    precondition(reload.workspace!.stories.count == 1)
    reload.undo()
    precondition(reload.workspace!.lines.count == 2)
    precondition(reload.workspace!.branch.name == "并行支线")
    let allStories = try reload.query("repos")
    let repo = try GitHubRepository("Example/Private")
    precondition(reload.setRepository((repo.ssh, true)))
    let linkedStore = Store(root: root)
    precondition(linkedStore.sync.repository == repo && linkedStore.sync.needsPull == true)
    let encrypted = try Vault.seal(linkedStore.query("repos"), password: pass)
    let opened = try Vault.open(encrypted, password: pass)
    let validated = try linkedStore.query("preview", ["content": opened])
    precondition(validated == allStories && !validated.contains(repo.ssh))
    let synced = SyncInfo(address: repo.ssh, head: "abc", hash: Vault.hash(allStories), time: 1234)
    precondition(linkedStore.change("sync", ["sync": synced.dictionary]))
    precondition(linkedStore.sync.needsPull == nil && linkedStore.sync.time == 1234)
    precondition(linkedStore.setRepository(nil))
    let offline = Store(root: root)
    let stillLocal = try offline.query("repos")
    precondition(offline.sync.dictionary.isEmpty && stillLocal == allStories)
    precondition(offline.setRepository((repo.https, false)))
    precondition(offline.sync.address == repo.https && offline.sync.head == nil && offline.sync.hash == nil)
    precondition(offline.sync.time == nil && offline.sync.needsPull == false)
    print("Full workspace encryption, repository settings, disconnect and reconnect passed")
    try testComposer(root: root)
    try testTagManagement(root: root)
    testBoardCreation(root: root)
    let drafts = Store(root: root.appendingPathComponent("update-drafts"))
    precondition(drafts.change("project", ["name": "草稿隔离"]))
    let stories = drafts.workspace!.stories
    precondition(stories.count >= 2 && !drafts.hasAnyTaskDraft)
    let initialLine = drafts.workspace!.space.id
    let otherLine = drafts.workspace!.repos.first { $0.storyID != drafts.workspace!.space.storyID }!
    drafts.draft = "重启前保留草稿"
    drafts.select(otherLine.id)
    precondition(!drafts.hasTaskDraft && drafts.hasAnyTaskDraft)
    drafts.select(initialLine)
    precondition(drafts.draft == "重启前保留草稿")
    drafts.draft = ""
    precondition(!drafts.hasAnyTaskDraft)
    try testSidebarActions(root: root)
    try testTaskTransfers(root: root)
    try testLineArchives(root: root)
    testBoardInspector(root: root)
    testGraphInspector(root: root)
    testDateInspectors(root: root)
    testHeatmapGroups()
    testGraphSpacing()
    testGraphTimeAxis()
    testGraphDays()
    testCompressedGraph()
    try await testInspectorAutosave(root: root)
    testBoardReflow()
    testBoardEdges()
    testColumnDrag(root: root)
    print("Story navigation, parallel branches and menu aim passed")
    print("Task branch grouping, linking, persistence and orphan recovery passed")
    print("Native workspace, branch, task, persistence and vault checks passed")
  }

  @MainActor private static func testColumnDrag(root: URL) {
    let step = BoardMetrics.step
    let slide = ColumnDrag(source: 1, translation: 2 * step, count: 5)
    precondition(slide.target == 3)
    precondition((0..<5).map(slide.shift) == [0, 0, -step, -step, 0])
    let left = ColumnDrag(source: 2, translation: -4 * step, count: 4)
    precondition(left.target == 0 && (0..<4).map(left.shift) == [step, step, 0, 0])
    precondition(ColumnDrag(source: 0, translation: step * 0.49, count: 3).target == 0)
    precondition(ColumnDrag(source: 0, translation: step * 0.51, count: 3).target == 1)
    precondition(ColumnDrag(source: 1, translation: 5 * step, count: 3).target == 2)
    precondition(BoardMetrics.index(at: 2 * step + 18, count: 4) == 2)
    precondition(BoardMetrics.index(at: 4 * step + 18, count: 4) == nil)
    precondition(BoardMetrics.index(at: -1, count: 4) == nil)
    let viewport = CGSize(width: 2 * step, height: 460)
    func next(_ x: CGFloat, _ scrollX: CGFloat) -> Int? {
      BoardMetrics.nextIndex(pointer: CGPoint(x: x, y: 24), viewport: viewport, scrollX: scrollX, count: 5)
    }
    precondition(next(8, 0) == nil && next(8, step) == 0)
    precondition(next(viewport.width - 8, step) == 3)
    precondition(next(viewport.width - 8, 3 * step) == nil)
    precondition(next(viewport.width / 2, step) == nil && next(-1, step) == nil)

    let folder = root.appendingPathComponent("list-order")
    let store = Store(root: folder)
    let original = store.workspace!.taskScope.tasks
    precondition(store.change("moveColumn", ["id": 2, "target": 0]))
    precondition(store.workspace!.space.boardColumns.map(\.id) == [2, 0, 1])
    precondition(store.workspace!.taskScope.boardItem(nil, filter: -1)?.status == 2)
    precondition(store.change("saveColumn", ["name": "空列表", "icon": "tray"]))
    let extra = store.workspace!.space.boardColumns.last!.id
    precondition(store.change("moveColumn", ["id": extra, "target": 0]))
    let restored = Store(root: folder)
    precondition(restored.workspace!.space.boardColumns.map(\.id) == [2, extra, 0, 1])
    precondition(restored.workspace!.taskScope.tasks == original)
    print("Board list positions, edge scrolling, independent task status and persisted order passed")
  }

  private static func testBoardEdges() {
    let size = CGSize(width: 600, height: 400)
    let far = BoardMetrics.edgeSpeed(2, extent: size.width)
    let near = BoardMetrics.edgeSpeed(40, extent: size.width)
    precondition(far < near && near < 0)
    precondition(BoardMetrics.edgeSpeed(598, extent: size.width) == -far)
    precondition(BoardMetrics.edgeSpeed(300, extent: size.width) == 0)
    precondition(BoardMetrics.edgeSpeed(0, extent: 0) == 0)
    precondition(BoardMetrics.edgeSpeed(398, extent: size.height) > 0)
    precondition(BoardMetrics.edgeSpeed(2, extent: size.height) < 0)

    // Even a sub-point of remaining travel must be scrollable at both limits.
    let left = CGPoint(x: 2, y: 20), right = CGPoint(x: 598, y: 20)
    let end = 5 * BoardMetrics.step - BoardMetrics.gap - size.width
    precondition(BoardMetrics.nextIndex(pointer: left, viewport: size, scrollX: 0.5, count: 5) == 0)
    precondition(BoardMetrics.nextIndex(pointer: right, viewport: size, scrollX: end - 0.5, count: 5) == 4)
    precondition(BoardMetrics.nextIndex(pointer: right, viewport: size, scrollX: end, count: 5) == nil)
    precondition(BoardMetrics.nextIndex(pointer: right, viewport: size, scrollX: 0, count: 2) == nil)
    precondition(BoardMetrics.nextIndex(pointer: CGPoint(x: 598, y: -1), viewport: size, scrollX: 0, count: 5) == nil)

    precondition(BoardMetrics.fadeLength(hidden: -5, extent: 600) == 0)
    precondition(BoardMetrics.fadeLength(hidden: 9, extent: 600) == 9)
    precondition(BoardMetrics.fadeLength(hidden: 120, extent: 80) == 20)
    precondition(BoardMetrics.previewOrigin(-100, length: 256, extent: 600) == 0)
    precondition(BoardMetrics.previewOrigin(100, length: 256, extent: 600) == 100)
    precondition(BoardMetrics.previewOrigin(520, length: 256, extent: 600) == 344)
    precondition(BoardMetrics.previewOrigin(390, length: 80, extent: 400) == 320)
    print("Board edge acceleration, scroll limits, preview placement and fades passed")
  }

  private static func testBoardReflow() {
    func card(_ id: String, _ status: Int = 0) -> Item {
      Item(id: id, title: id, notes: "", day: "", due: 1439, priority: 1, status: status, rank: 0)
    }
    let source = [card("a"), card("b"), card("c"), card("d")]
    let target = [card("e", 1), card("f", 1)]
    let frames = ["a": 60, "b": 92, "c": 74, "d": 60, "e": 82, "f": 62].mapValues {
      CGRect(x: 0, y: 0, width: 200, height: $0)
    }
    func preview(_ destination: Int?, before: String?, in column: Int = 0) -> BoardReflow {
      let drag = CardDrag(task: source[1], translation: .zero, column: destination, before: before)
      return BoardReflow(
        column == 0 ? source : column == 1 ? target : [], status: column, drag: drag, frames: frames)
    }
    let step = 92 + BoardReflow.spacing
    let unchanged = preview(0, before: "c")
    precondition(unchanged.shifts.isEmpty && unchanged.slotY == 60 + BoardReflow.spacing)
    let above = preview(0, before: "a")
    precondition(above.shifts == ["a": step] && above.slotY == 0)
    let below = preview(0, before: "d")
    precondition(below.shifts == ["c": -step] && below.slotY == 134 + 2 * BoardReflow.spacing)
    let last = preview(0, before: nil)
    precondition(last.shifts == ["c": -step, "d": -step] && last.extraHeight == 0)
    precondition(last.slotY == 194 + 3 * BoardReflow.spacing)
    let leaving = preview(1, before: "f")
    precondition(leaving.shifts == last.shifts && leaving.slotY == nil)
    let receiving = preview(1, before: "f", in: 1)
    precondition(receiving.shifts == ["f": step] && receiving.slotY == 82 + BoardReflow.spacing)
    precondition(receiving.height == 92 && receiving.extraHeight == step)
    let empty = preview(2, before: nil, in: 2)
    precondition(empty.slotY == 0 && empty.extraHeight == 92 && empty.shifts.isEmpty)
    let cancelled = preview(nil, before: nil)
    precondition(cancelled.slotY == nil && cancelled.extraHeight == 0 && cancelled.shifts.isEmpty)
    print("Board drag spacing, variable heights, ordering, empty columns and cancellation passed")
  }

  @MainActor private static func testBoardCreation(root: URL) {
    let folder = root.appendingPathComponent("board-creation")
    let store = Store(root: folder)
    precondition(store.change("branch", ["name": "列内添加"]))
    let target = store.workspace!.selection
    for column in [1, 1, 2, 0] {
      let previous = store.workspace!.branch.ownTasks
      store.draft = "第\(previous.count)张 明天 15:00 P1"
      store.add(in: column)
      let tasks = store.workspace!.branch.ownTasks
      precondition(tasks.count == previous.count + 1 && store.workspace!.selection == target)
      let card = tasks[0]
      precondition(card.status == column && card.priority == 0 && card.due == 900)
      precondition(previous.allSatisfy { $0.status != column || $0.rank > card.rank })
      precondition(!store.hasTaskDraft && store.error == nil)
    }
    let restored = Store(root: folder)
    precondition(restored.workspace!.branch.ownTasks.map(\.status) == [0, 2, 1, 1])
    precondition(priorityOrder.map { priorities[$0] } == ["低", "中", "高"])
    for (label, expected) in [("低", 2), ("中", 1), ("高", 0)] {
      restored.draft = "审核材料 明天 10:00 " + label + " // 校对"
      precondition(restored.draftPriority == expected)
      restored.add()
      let created = restored.workspace!.branch.ownTasks[0]
      precondition(created.title == "审核材料" && created.notes == "校对")
      precondition(created.priority == expected && created.due == 600 && restored.priority == 1)
    }
    restored.draft = "发布 明天 高"
    restored.draftPriority = 2
    restored.add()
    let saved = Store(root: folder).workspace!.branch.ownTasks
    precondition(saved.prefix(4).map(\.priority) == [2, 0, 1, 2] && saved[0].title == "发布")
    print("Board column creation, repeated entry and persistence passed")
  }

  @MainActor static func testBoardInspector(root: URL) {
    let store = Store(root: root.appendingPathComponent("inspector"))
    let line = store.workspace!.space
    precondition(store.change("branch", ["name": "详情归属"]))
    let owner = store.workspace!.selection
    precondition(store.workspace!.taskScope.boardItem(nil, filter: -1) == nil)
    store.draft = "编辑测试"
    store.composerDeadline = Clock.date("2026-12-15", 1439)
    store.add()
    let task = store.workspace!.branch.ownTasks[0]
    store.select(line.id)
    let scope = store.workspace!.taskScope
    precondition(scope.owners[task.id] == owner)
    precondition(scope.boardItem(task.id, filter: -1) == task)
    precondition(scope.boardItem(task.id, filter: (task.priority + 1) % 3)?.id != task.id)
    let first = scope.tasks.min { ($0.status, $0.rank) < ($1.status, $1.rank) }
    precondition(scope.boardItem("removed", filter: -1) == first)
    var edited = task
    edited.title = "  更新卡片  "
    edited.notes = "详情备注"
    edited.deadline = Clock.date("2027-12-15", 680)
    edited.selectedTags = [TaskTag(name: "评审", color: "red")]
    edited.priority = 0
    let draft = TaskDraft(original: task, item: edited)
    precondition(!draft.matches(edited))
    precondition(store.change("move", ["id": task.id, "status": 1]))
    let moved = store.workspace!.taskScope.boardItem(task.id, filter: -1)!
    precondition(draft.matches(moved) && store.saveTask(draft.item))
    precondition(store.workspace!.selection.repoId == line.id && store.workspace!.space.tasks == line.tasks)
    store.select(owner.repoId, owner.branchId)
    let saved = store.workspace!.branch.ownTasks[0]
    precondition(saved.title == "更新卡片" && saved.notes == edited.notes && saved.status == 1)
    precondition(saved.priority == 0 && saved.tags == edited.tags && saved.deadline == edited.deadline)
    precondition(!draft.matches(saved) && store.workspace!.taskScope.owners[task.id] == owner)
    edited.deadline = nil
    edited.selectedTags = []
    precondition(edited.day.isEmpty && edited.due == 1439 && edited.tags == nil)
    edited.title = "  "
    precondition(!store.saveTask(edited))
    print("Board inspector selection, branch ownership, draft conflict and saving after drag passed")
  }

  private static func testGraphTimeAxis() {
    let now = Clock.date("2027-01-02", 720)
    func key(_ date: Date) -> String { String(Int64(date.timeIntervalSince1970 * 1000)) }
    var axis = GraphTimeAxis()
    axis.append(key: "unknown", columns: 0..<1)
    precondition(axis.isEmpty)
    let first = Clock.date("2026-12-31", 1439)
    axis.append(key: key(first), columns: 1..<3)
    axis.append(key: key(first.addingTimeInterval(57)), columns: 3..<4)
    axis.append(key: key(Clock.date("2027-01-01")), columns: 4..<5)
    axis.append(key: key(Clock.date("2027-01-01", 62)), columns: 5..<6)
    axis.append(key: key(Clock.date("2027-01-02", 62)), columns: 6..<7)
    let centers: [CGFloat] = [46, 122, 198, 274, 461, 537, 613]
    precondition(axis.undatedTicks(centers: centers, offset: 0, width: 660) == [46])
    precondition(axis.undatedTicks(centers: centers, offset: -118, width: 350).isEmpty)
    var legacy = GraphTimeAxis()
    legacy.append(key: "unknown", columns: 0..<6)
    precondition(legacy.undatedTicks(centers: centers, offset: -118, width: 350) == [4, 80, 156, 343])
    precondition(legacy.ticks(centers: centers, offset: 0, width: 660).isEmpty)
    let all = axis.ticks(centers: centers, offset: 0, width: 660, now: now)
    precondition(all.map(\.x) == Array(centers.dropFirst()))
    precondition(all.compactMap(\.day) == ["2026/12/31", "1月1日", "今天"])
    precondition(all.compactMap(\.time) == ["23:59", "00:00", "01:02", "01:02"])
    precondition(all.filter(\.today).map(\.id) == [6])
    // The first and last ticks barely peek in. Labels move to fully visible columns.
    let part = axis.ticks(centers: centers, offset: -118, width: 350, now: now)
    precondition(part.map(\.x) == [4, 80, 156, 343])
    precondition(part.map(\.day) == [nil, "2026/12/31", nil, nil])
    precondition(part.map(\.time) == [nil, "23:59", nil, nil])
    precondition(part[2].date == first.addingTimeInterval(57))
    print("Graph creation dates, shared minutes, year boundaries and scrolling passed")
  }

  private static func testGraphDays() {
    let today = Clock.date("2026-12-15")
    func key(_ day: String, _ minutes: Int) -> String {
      String(Int64(Clock.date(day, minutes).timeIntervalSince1970 * 1000))
    }
    let a = key("2026-12-01", 540), b = key("2026-12-01", 600), c = key("2026-12-01", 1020)
    func task(_ id: String, _ day: String, _ due: Int = 600) -> Item {
      Item(id: id, title: id, notes: "", day: day, due: due, priority: 1, status: 0, rank: 0)
    }
    let main = BranchLine(id: "main", name: "主线", merged: false, completed: false, forkKey: nil,
      index: 0, colorSlot: 0, slots: [b: [task("B", "2026-12-01")], c: [task("C", "2026-12-05")]])
    func branch(_ items: [Item], closed: Bool = false, solo: Bool = false) -> BranchLine {
      BranchLine(id: "side", name: "支线", merged: false, completed: closed, forkKey: a,
        index: solo ? 0 : 1, colorSlot: 1, slots: [a: items])
    }
    let screen = CGSize(width: 900, height: 400)
    let layout = GraphLayout(GraphData(dates: [a,b,c], rows: [branch([task("A", "2026-12-02")]), main]))
    let plot = GraphSpacing(viewport: screen, layout: layout)
    let ticks = plot.dayTicks(layout, offset: 0, width: screen.width, now: today)
    precondition(ticks.map { Clock.key($0.date) } ==
      ["2026-12-01", "2026-12-02", "2026-12-05"])
    precondition(ticks.compactMap(\.day) == ["12.1", "12.2", "12.5"] && ticks.allSatisfy { $0.time == nil })
    let points = Dictionary(uniqueKeysWithValues: layout.nodes.values.joined().map { ($0.item.id, plot.x($0)) })
    precondition(points["B"] == ticks[0].x && points["A"] == ticks[1].x && points["C"] == ticks[2].x)
    let compact = GraphSpacing(viewport: CGSize(width: 588, height: 400), layout: layout)
    precondition(compact.width == 588 && compact.centers.last! <= compact.width - 36)
    let fork = plot.path(row: 0, layout: layout)!
    precondition(fork.origin == ticks[0].x && abs(fork.join - fork.origin - plot.runs[0]!) < 0.001)
    precondition(ticks[1].x - fork.join >= GraphSpacing.clearance && ticks[2].x - ticks[1].x == 88)
    let visible = plot.dayTicks(layout, offset: -ticks[1].x + 40, width: 320, now: today)
    precondition(visible.map(\.id) == [1, 4] && visible.first?.x == 40 && visible.first?.day == "12.2")

    let shared = [task("late", "2026-12-03", 1200), task("early", "2026-12-03", 480)]
    let solo = GraphLayout(GraphData(dates: [a], rows: [branch(shared, solo: true)]))
    let straight = GraphSpacing(viewport: screen, layout: solo)
    let nodes = solo.nodes["side"]!
    precondition(straight.turns.isEmpty && nodes.map(\.item.id) == ["early", "late"])
    precondition(straight.x(nodes[1]) - straight.x(nodes[0]) >= 36)
    let sharedTicks = straight.dayTicks(solo, offset: 0, width: screen.width, now: today)
    precondition(sharedTicks.count == 2 && sharedTicks.last?.x == (straight.x(nodes[1]) + straight.x(nodes[0])) / 2)
    let done = GraphLayout(GraphData(dates: [a,b,c], rows: [branch(shared, closed: true), main]))
    let closed = GraphSpacing(viewport: screen, layout: done)
    let pairedTicks = closed.dayTicks(done, offset: 0, width: screen.width, now: today)
    let step = pairedTicks[1].x - pairedTicks[0].x
    precondition(zip(pairedTicks, pairedTicks.dropFirst()).allSatisfy { abs($1.x - $0.x - step) < 0.001 })
    let turn = closed.path(row: 0, layout: done)!
    precondition(turn.origin == closed.centers[0] && turn.returnStart! > closed.x(done.nodes["side"]!.last!))
    precondition(turn.returnEnd! > turn.returnStart! && turn.returnEnd! < closed.width)

    let old = BranchLine(id: "main", name: "旧任务", merged: false, completed: false, forkKey: nil,
      index: 0, colorSlot: 0, slots: ["unknown": [task("legacy", "2026-12-23")], a: [task("undated", "")]])
    let legacy = GraphLayout(GraphData(dates: ["unknown",a], rows: [old]))
    let partial = GraphSpacing(viewport: screen, layout: legacy)
    precondition(partial.undatedTicks(legacy, offset: 0, width: 900).count == 1)
    precondition(partial.dayTicks(legacy, offset: 0, width: 900, now: today).compactMap(\.day) == ["12.1"])
    let far = GraphLayout(GraphData(dates: [a], rows: [branch([task("long", "2050-01-01")], solo: true)]))
    let sparse = GraphSpacing(viewport: screen, layout: far)
    precondition(sparse.centers.count == 2 && far.days.last! > 8000)
    let right = sparse.dayTicks(far, offset: 900 - sparse.width, width: 900, now: today)
    precondition(sparse.width == screen.width && sparse.centers[1] - sparse.centers[0] == 88)
    precondition(right.map(\.day) == ["12.1", "2050.1.1"])
    print("Graph deadline placement, shared days, fork, return, scrolling and legacy dates passed")
  }

  private static func testCompressedGraph() {
    let start = Clock.date("2026-12-15", 540)
    let key = String(Int64(start.timeIntervalSince1970 * 1000))
    func task(_ id: String, _ day: String) -> Item {
      Item(id: id, title: id, notes: "", day: day, due: 600, priority: 1, status: 0, rank: 0)
    }
    func layout(_ items: [Item]) -> GraphLayout {
      let main = BranchLine(id: "main", name: "主线", merged: false, completed: false,
        forkKey: nil, index: 0, colorSlot: 0, slots: [key: items])
      return GraphLayout(GraphData(dates: [key], rows: [main]))
    }
    let wide = CGSize(width: 1600, height: 400)
    let end = task("end", "2026-12-31")
    let pair = layout([end])
    let plot = GraphSpacing(viewport: wide, layout: pair)
    let nextDay = GraphSpacing(viewport: wide, layout: layout([task("next", "2026-12-16")]))
    precondition(pair.days == [0, 16] && plot.centers == nextDay.centers)
    precondition(plot.centers == [756, 844] && plot.width == wide.width)
    let ticks = plot.dayTicks(pair, offset: 0, width: wide.width, now: Clock.date("2026-12-20"))
    precondition(ticks.map(\.day) == ["12.15", "12.31"] && !ticks.contains(where: \.today))
    precondition(pair.nodes["main"]!.count == 1 && pair.nodes["main"]![0].item == end)
    precondition(plot.x(pair.nodes["main"]![0]) == ticks[1].x)

    let dates = layout([end, task("new", "2027-01-05"), task("middle", "2026-12-18"),
      task("feb", "2027-02-28"), task("same", "2026-12-31")])
    let multi = GraphSpacing(viewport: CGSize(width: 240, height: 400), layout: dates)
    let all = multi.dayTicks(dates, offset: 0, width: multi.width, now: start)
    precondition(all.map(\.day) == ["12.15", "12.18", "12.31", "2027.1.5", "2.28"])
    precondition(all.map(\.x) == multi.centers && multi.width == 42 + 4 * 88 + 42)
    precondition(dates.nodes["main"]!.map(\.item.id) == ["middle", "end", "same", "new", "feb"])
    let scrolled = multi.dayTicks(dates, offset: 160 - multi.width, width: 160, now: start)
    precondition(scrolled.map(\.day) == ["2027.1.5", "2.28"] && scrolled.map(\.x) == [30, 118])

    let crowded = layout((0..<6).map { task("item\($0)", "2026-12-15") } + [end])
    let dense = GraphSpacing(viewport: wide, layout: crowded)
    let icons = crowded.nodes["main"]!.map(dense.x)
    precondition(icons.count == 7 && zip(icons, icons.dropFirst()).allSatisfy { $1 - $0 >= 40 })
    precondition(dense.dayTicks(crowded, offset: 0, width: wide.width, now: start).map(\.day) == ["12.15", "12.31"])
    print("Compressed graph, occupied columns, equal deadlines, month and year gaps passed")
  }

  private static func testGraphSpacing() {
    let narrow = CGSize(width: 360, height: 500)
    let graph = GraphSpacing(viewport: narrow, columns: 5, rows: 4, main: 2, turns: [
      0: .init(fork: 0, merge: 4), 1: .init(fork: 2, merge: nil), 3: .init(fork: 1, merge: 1),
    ])
    let x = graph.centers
    let outer = graph.runs[0]!, inner = graph.runs[1]!
    // Both turns of the outer branch must fit, even at the first and last time ticks.
    precondition(outer > abs(graph.y(0) - graph.y(2)) && inner > graph.lane)
    precondition(x[0] - GraphSpacing.clearance - outer > 6)
    precondition(x[4] + GraphSpacing.clearance + outer < graph.width - 6)
    // Adjacent forks and returns share a gap without crossing either icon's hit area.
    precondition(x[2] - x[1] >= inner + 36 - 0.001)
    precondition(x[2] - x[1] > x[3] - x[2])
    precondition(zip(x, x.dropFirst()).allSatisfy { $1 > $0 })
    let solo = GraphSpacing(viewport: narrow, columns: 2, rows: 1, main: 0, turns: [:])
    precondition(solo.runs.isEmpty && solo.width == narrow.width)
    let empty = GraphSpacing(viewport: narrow, columns: 0, rows: 2, main: 1,
      turns: [0: .init(fork: 0, merge: 0)])
    precondition(empty.centers[0] > empty.runs[0]!)
    precondition(empty.width - empty.centers[0] > empty.runs[0]!)
    print("Branch curves, shared gaps, edge turns and empty archived tracks passed")
  }

  @MainActor static func testGraphInspector(root: URL) {
    let store = Store(root: root.appendingPathComponent("graph-inspector"))
    let main = store.workspace!.selection
    precondition(store.change("branch", ["name": "详情支线"]))
    let owner = store.workspace!.selection
    store.draft = "支线任务"
    store.composerDeadline = Clock.date("2026-12-15", 1439)
    store.add()
    let task = store.workspace!.branch.ownTasks[0]
    store.select(main.repoId)
    store.filter = (task.priority + 1) % 3
    let scope = store.workspace!.taskScope
    precondition(scope.inspectorItem(task.id, page: .board, filter: store.filter)?.id != task.id)
    store.page = .graph
    precondition(store.page.supportsInspector)
    precondition(scope.inspectorItem(task.id, page: store.page, filter: store.filter) == task)
    store.editInspector(task.id, owner: scope.owners[task.id]!, \.title, to: "图中修改")
    store.page = .board
    precondition(store.workspace!.selection == main)
    precondition(!store.workspace!.space.tasks.contains { $0.id == task.id })
    store.select(owner.repoId, owner.branchId)
    precondition(store.workspace!.branch.ownTasks.first?.title == "图中修改")
    print("Graph inspector ignores board filters and saves to the originating branch on navigation")
  }

  @MainActor private static func testDateInspectors(root: URL) {
    let folder = root.appendingPathComponent("date-inspectors")
    let store = Store(root: folder)
    let main = store.workspace!.selection
    precondition(store.change("branch", ["name": "排期支线"]))
    let owner = store.workspace!.selection
    store.draft = "跨月任务"
    store.composerDeadline = Clock.date("2032-01-02", 660)
    store.add()
    let task = store.workspace!.branch.ownTasks[0]
    store.select(main.repoId)
    func selected(undated: Bool = false) -> Item? {
      store.workspace!.taskScope.inspectorItem(
        task.id, page: store.page, filter: store.filter, day: store.day,
        period: store.period, undated: undated)
    }
    store.page = .calendar
    precondition(store.page.supportsInspector)
    store.filter = (task.priority + 1) % 3
    store.day = Clock.date("2031-12-31")
    store.period = 0
    precondition(selected() == nil)
    // The next month's visible spillover days must still open the clicked task.
    for period in [1, 2] {
      store.period = period
      precondition(selected() == task)
    }
    store.day = task.date
    store.period = 0
    precondition(selected() == task && store.workspace!.taskScope.owners[task.id] == owner)
    store.editInspector(task.id, owner: owner, \.title, to: "日历修改")
    store.page = .heat
    precondition(store.page.supportsInspector && selected() == nil)
    store.filter = task.priority
    precondition(selected()?.title == "日历修改")
    store.day = Clock.add(task.date, 1)
    precondition(selected() == nil)
    store.day = task.date
    store.editInspector(task.id, owner: owner, \.deadline, to: nil)
    precondition(selected() == nil && selected(undated: true)?.id == task.id)
    store.editInspector(task.id, owner: owner, \.notes, to: "热力图修改")
    store.page = .calendar
    precondition(selected() == nil && store.workspace!.selection == main)
    let restored = Store(root: folder)
    restored.select(owner.repoId, owner.branchId)
    let saved = restored.workspace!.branch.ownTasks[0]
    precondition(saved.title == "日历修改" && saved.notes == "热力图修改" && saved.deadline == nil)
    print("Calendar and heatmap inspector selection, filtering and branch autosave passed")
  }

  private static func testHeatmapGroups() {
    let ada = GitHubMember(id: 71, login: "ada")
    let ben = GitHubMember(id: 72, login: "Ben")
    func task(_ id: String, _ day: String, _ due: Int, _ level: Int, _ status: Int,
      _ people: [GitHubMember] = []) -> Item {
      var task = Item(id: id, title: id, notes: "", day: day, due: due,
        priority: level, status: status, rank: 0)
      task.assignees = people
      return task
    }
    let columns = [BoardColumn(id: 103, name: "复核", icon: "eye"),
      BoardColumn.defaults[2], BoardColumn.defaults[0], BoardColumn.defaults[1]]
    let date = Clock.date("2026-12-15")
    let all = [
      task("无日期", "", 1439, 2, 0),
      task("两人", "2026-12-15", 960, 0, 103, [ben, ada]),
      task("下一年", "2027-01-01", 0, 1, 1, [ben]),
      task("当天较早", "2026-12-15", 600, 1, 2, [ada]),
      task("次日", "2026-12-16", 600, 0, 0, [ben]),
    ]
    let year = HeatmapTasks(all, yearOf: date, filter: -1, selectedDay: nil)
    precondition(year.deadlineCount == 3 && year.counts["2026-12-15"] == 2)
    precondition(year.items.map(\.id) == ["当天较早", "两人", "次日", "无日期"])
    let people = year.sections(by: .assignee, columns: columns)
    precondition(people.map(\.id) == [.assignee(71), .assignee(72), .assignee(nil)])
    precondition(people.map { $0.tasks.map(\.id) } == [["当天较早", "两人"], ["两人", "次日"], ["无日期"]])
    let levels = year.sections(by: .priority, columns: columns)
    precondition(levels.map(\.id) == [.priority(2), .priority(1), .priority(0)])
    precondition(levels.map { $0.tasks.count } == [1, 1, 2])
    let statuses = year.sections(by: .status, columns: columns)
    precondition(statuses.map(\.id) == [.status(103), .status(2), .status(0)])
    precondition(statuses[2].tasks.map(\.id) == ["次日", "无日期"])
    let day = HeatmapTasks(all, yearOf: date, filter: 0, selectedDay: Clock.key(date))
    precondition(day.items.map(\.id) == ["两人"] && day.deadlineCount == 2)
    precondition(day.counts[Clock.key(date)] == 1 && day.sections(by: .assignee, columns: columns).count == 2)
    let empty = HeatmapTasks(all, yearOf: date, filter: -1, selectedDay: "2026-12-31")
    precondition(HeatmapDimension.allCases.allSatisfy { empty.sections(by: $0, columns: columns).isEmpty })
    let participants = [ada, ben, GitHubMember(id: 73, login: "cam"), GitHubMember(id: 74, login: "dee")]
    let start = Clock.date("2026-12-01", 540)
    let longTasks = participants.map { member in
      var item = Item(id: member.login, createdAt: Int64(start.timeIntervalSince1970 * 1000),
        title: member.login, notes: "", day: "2026-12-13", due: 960, priority: 1, status: 0, rank: 0)
      item.assignees = [member]
      return item
    }
    let middle = HeatmapTasks(longTasks, yearOf: date, filter: -1, selectedDay: "2026-12-07")
    precondition(middle.counts.count == 13 && middle.counts.values.allSatisfy { $0 == 4 })
    precondition(middle.items.count == 4 && middle.deadlineCount == 4)
    precondition((0...13).map(middle.heatLevel(for:)) == [0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4])
    let noMatch = HeatmapTasks(longTasks, yearOf: date, filter: 0, selectedDay: nil)
    precondition(noMatch.counts.isEmpty && noMatch.heatLevel(for: 4) == 1)
    let unassigned = HeatmapTasks([], yearOf: date, filter: -1, selectedDay: nil)
    precondition(unassigned.heatLevel(for: 1) == unassigned.heatLevel(for: 2))

    var spanning = longTasks[0]
    spanning.day = "2027-01-02"
    let before = HeatmapTasks([spanning], yearOf: date, filter: -1, selectedDay: "2026-12-31")
    let after = HeatmapTasks([spanning], yearOf: Clock.date("2027-01-02"), filter: -1, selectedDay: nil)
    precondition(before.counts.count == 31 && before.deadlineCount == 0 && before.items == [spanning])
    precondition(after.counts == ["2027-01-01": 1, "2027-01-02": 1] && after.deadlineCount == 1)
    spanning.day = "2026-11-30"
    let earlier = HeatmapTasks([spanning], yearOf: date, filter: -1, selectedDay: nil)
    precondition(earlier.counts == ["2026-11-30": 1] && earlier.deadlineCount == 1)
    print("Heatmap date selection, task ranges, counts, grouping, and team-based color bands passed")
  }

  @MainActor static func testInspectorAutosave(root: URL) async throws {
    struct Event: Decodable {
      let task: Item?
      let author: ChangeAuthor?
    }
    let directory = root.appendingPathComponent("autosave")
    let store = Store(root: directory)
    precondition(store.profile.localAuthor == nil)
    let line = store.workspace!.space
    let main = store.workspace!.selection
    let other = line.tasks[0]
    precondition(store.change("branch", ["name": "自动保存测试"]))
    let owner = store.workspace!.selection
    store.draft = "原任务 明天"
    store.add()
    let task = store.workspace!.branch.ownTasks[0]
    store.select(line.id)
    func current() -> Item { store.workspace!.taskScope.tasks.first { $0.id == task.id }! }
    func history() throws -> [Event] { try store.read("history", as: [Event].self) }
    let before = try history().count
    for title in ["新", "新的", "新的 名称  "] {
      store.editInspector(task.id, owner: owner, \.title, to: title)
    }
    precondition(store.inspectorItem(task, owner: owner).title == "新的 名称")
    precondition(store.inspectorItem(other, owner: main) == other)
    let during = try history().count
    precondition(during == before)
    try await Task.sleep(for: .milliseconds(650))
    let changes = try history()
    precondition(current().title == "新的 名称" && changes.count == before + 1)
    precondition(changes.first?.task == current() && changes.first?.author == nil)
    let saved = Store(root: directory)
    precondition(saved.workspace?.taskScope.tasks.first { $0.id == task.id } == current())
    store.editInspector(task.id, owner: owner, \.title, to: "    ")
    store.editInspector(task.id, owner: owner, \.title, to: current().title)
    precondition(store.flushInspector())
    let noOp = try history().count
    precondition(noOp == changes.count)
    store.editInspector(task.id, owner: owner, \.notes, to: "保存备注")
    store.editInspector(task.id, owner: owner, \.priority, to: 0)
    let tags = [TaskTag(name: "核对", color: "green")]
    let date = Clock.date("2027-02-17", 680)
    store.editInspector(task.id, owner: owner, \.selectedTags, to: tags)
    store.editInspector(task.id, owner: owner, \.deadline, to: date)
    precondition(current().notes == "保存备注" && current().priority == 0)
    precondition(current().selectedTags == tags && current().deadline == date)
    store.editInspector(task.id, owner: owner, \.deadline, to: nil)
    store.editInspector(task.id, owner: owner, \.selectedTags, to: [])
    precondition(current().deadline == nil && current().tags == nil)
    store.editInspector(task.id, owner: owner, \.title, to: "拖动前的名称")
    precondition(store.change("move", ["id": task.id, "status": 1]))
    precondition(current().status == 1 && current().title == "拖动前的名称")
    store.editInspector(task.id, owner: owner, \.notes, to: "切换前的备注")
    store.editInspector(other.id, owner: main, \.notes, to: "另一张卡片")
    precondition(current().notes == "切换前的备注")
    store.page = .graph
    precondition(store.workspace!.space.tasks[0].notes == "另一张卡片")
    store.page = .board
    store.editInspector(task.id, owner: owner, \.notes, to: "切换支线前")
    store.select(owner.repoId, owner.branchId)
    precondition(store.workspace!.branch.ownTasks[0].notes == "切换支线前")
    store.editInspector(task.id, owner: main, \.title, to: "错误归属")
    store.editInspector(task.id, owner: owner, \.notes, to: "")
    store.panel = .backup
    precondition(current().notes.isEmpty && current().title == "拖动前的名称")
    store.panel = nil
    store.editInspector(task.id, owner: owner, \.notes, to: "删除前")
    precondition(store.change("remove", ["id": task.id], undo: "已删除"))
    store.undo()
    precondition(current().notes == "删除前" && store.error == nil)
    let final = try store.query("repos")
    try await Task.sleep(for: .milliseconds(500))
    let restored = try Store(root: directory).query("repos")
    precondition(final == restored)
    print("Inspector live preview, batched history, immediate fields, navigation and undo passed")
  }

  @MainActor static func testSidebarActions(root: URL) throws {
    let store = Store(root: root.appendingPathComponent("sidebar"))
    let first = store.workspace!.space
    precondition(store.change("branch", ["name": "正在浏览"]))
    let selected = store.workspace!.selection
    precondition(store.change("newLine", ["space": first.storyID, "name": "第二主线"]))
    precondition(store.change("branch", ["name": "菜单目标"]))
    let target = store.workspace!.selection
    store.select(first.id, selected.branchId)
    store.filter = 2
    store.draft = "尚未提交"
    store.taskTarget = target
    store.closeBranch(true, false, target: target)
    precondition(store.workspace!.selection == selected && store.filter == 2)
    precondition(store.workspace!.lines.last!.history.first?.id == target.branchId)
    precondition(store.taskTarget == nil && store.draft == "尚未提交")
    store.undo()
    store.taskTarget = target
    precondition(store.change("moveBranch", [
      "repo": target.repoId, "id": target.branchId, "target": first.id,
    ]))
    precondition(store.workspace!.selection == selected && store.filter == 2)
    precondition(store.taskTarget == Selection(repoId: first.id, branchId: target.branchId))
  }

  @MainActor static func testTaskTransfers(root: URL) throws {
    let folder = root.appendingPathComponent("task-transfers")
    let store = Store(root: folder)
    let original = store.workspace!.space
    let main = Selection(repoId: original.id, branchId: "main")
    let branch = Selection(repoId: original.id, branchId: original.branches[1].id)
    let old = original.branches[1]
    precondition(store.change("renameBranch", ["repo": original.id, "id": old.id, "name": "  Review  "]))
    let renamed = store.workspace!.space.branches[1]
    precondition(renamed.name == "Review" && renamed.id == old.id && renamed.tasks == old.tasks)
    precondition(renamed.colorSlot == old.colorSlot && store.workspace!.selection == main)
    precondition(!store.change("renameBranch", ["repo": original.id, "id": old.id, "name": " "]))
    precondition(!store.change("renameBranch", ["repo": original.id, "id": "main", "name": "Bad"]))
    precondition(store.change("branch", ["name": "Other"]))
    let other = store.workspace!.selection
    precondition(!store.change("renameBranch", ["repo": original.id, "id": other.branchId, "name": "Review"]))
    precondition(store.change("newLine", ["name": "Second", "space": original.storyID]))
    let second = store.workspace!.selection
    precondition(store.change("branch", ["name": "Target"]))
    let target = store.workspace!.selection
    precondition(store.change("project", ["name": "Unrelated"]))
    let outside = store.workspace!.selection
    store.select(original.id)
    precondition(store.change("saveColumn", ["name": "QA", "icon": "flag"]))
    let custom = store.workspace!.space.boardColumns.last!.id
    let task = original.tasks[0]
    precondition(store.change("move", ["id": task.id, "status": custom]))
    store.editInspector(task.id, owner: main, \.notes, to: "pending text")
    func move(_ from: Selection, _ to: Selection) -> Bool {
      store.change("transferTask", ["owner": from, "target": to, "id": task.id], undo: "Moved")
    }
    precondition(move(main, branch))
    precondition(store.workspace!.selection == main && store.workspace!.taskScope.owners[task.id] == branch)
    precondition(move(branch, other))
    let timeline = store.workspace!.detail(overview: true).timeline
    let appearances = timeline.rows.filter { $0.slots.values.joined().contains { $0.id == task.id } }
    precondition(appearances.map(\.id) == [other.branchId])
    precondition(!move(branch, target) && !move(other, outside))
    precondition(move(other, target))
    precondition(store.workspace!.selection == target)
    let moved = store.workspace!.branch.tasks[0]
    precondition(moved.id == task.id && moved.createdAt == task.createdAt && moved.notes == "pending text")
    precondition(moved.status == custom && moved.tags == task.tags && moved.assignees == task.assignees)
    precondition(store.workspace!.space.boardColumns.last?.id == custom)
    let reopened = Store(root: folder)
    precondition(reopened.workspace!.branch.tasks.first == moved)
    store.undo()
    precondition(store.workspace!.selection == main && store.workspace!.taskScope.owners[task.id] == other)
    precondition(store.workspace!.taskScope.tasks.first { $0.id == task.id }?.notes == "pending text")
    store.select(second.repoId)
    precondition(store.change("saveColumn", ["name": "QA", "icon": "flag"]))
    let otherCustom = store.workspace!.space.boardColumns.last!.id
    precondition(otherCustom != custom)
    store.select(original.id)
    precondition(move(other, second))
    precondition(store.workspace!.space.tasks[0].status == otherCustom)
    precondition(store.workspace!.selection == second && move(second, target))
    store.closeBranch(false, true, target: target)
    let archive = store.workspace!.detail(overview: true).timeline.rows.first { $0.id == target.branchId }
    precondition(archive?.slots.values.joined().contains { $0.id == task.id } == true)
    precondition(!store.change("renameBranch", ["repo": second.repoId, "id": target.branchId, "name": "Closed"]))
    precondition(!move(second, target))
    print("Branch editing, same-story transfers, inspector drafts, graph, undo and archive passed")
  }

  @MainActor static func testLineArchives(root: URL) throws {
    let folder = root.appendingPathComponent("line-archives")
    let store = Store(root: folder)
    let initial = store.workspace!.space
    let main = Selection(repoId: initial.id, branchId: "main")
    let child = Selection(repoId: initial.id, branchId: initial.branches[1].id)
    func archive(_ id: String) -> Bool { store.change("archiveLine", ["repo": id], undo: "Archived") }
    func assertUnchanged(_ json: String) throws {
      let after = try store.query("repos")
      precondition(after == json)
    }
    let first = try store.query("repos")
    precondition(!archive(initial.id))
    try assertUnchanged(first)
    for task in initial.tasks where task.status != 2 {
      precondition(store.change("move", ["id": task.id, "status": 2]))
    }
    precondition(!archive(initial.id)) // The branch is still active.
    store.select(initial.id, child.branchId)
    for task in store.workspace!.branch.tasks where task.status != 2 {
      precondition(store.change("move", ["id": task.id, "status": 2]))
    }
    precondition(!archive(initial.id)) // All cards done is not enough.
    store.closeBranch(false, false, target: child)
    let task = initial.tasks[0]
    precondition(store.change("move", ["id": task.id, "status": 0]))
    precondition(!archive(initial.id)) // No branches left but an unfinished card.
    precondition(store.change("move", ["id": task.id, "status": 2]))
    let before = try store.query("repos")
    let events = store.workspace!.space.events
    store.draft = "Keep my draft"
    precondition(archive(initial.id))
    precondition(store.workspace!.lines.isEmpty && store.workspace!.stories.count == 1)
    precondition(store.workspace!.taskScope.tasks.isEmpty && store.taskTarget == nil)
    precondition(store.draft == "Keep my draft" && store.workspace!.archivedLines[0].events == events)
    let toast = store.toast!
    precondition(toast.kind == .undo && toast.text == "Archived")
    store.undo(from: toast.id)
    precondition(store.toast == nil)
    try assertUnchanged(before)
    precondition(store.taskTarget == main && store.workspace!.lines.count == 1)
    precondition(archive(initial.id))
    let archived = try store.query("repos")
    store.undo(from: toast.id)
    try assertUnchanged(archived)
    let reopened = Store(root: folder)
    precondition(reopened.workspace!.lines.isEmpty && reopened.taskTarget == nil)
    precondition(reopened.workspace!.archivedLines.first?.history.first?.id == child.branchId)
    precondition(!archive(initial.id))
    precondition(!store.change("move", ["id": task.id, "status": 0]))
    precondition(!store.change("remove", ["id": task.id]))
    precondition(!store.change("new", ["name": "Forbidden 明天"]))
    precondition(!store.change("branch", ["name": "Forbidden"]))
    precondition(!store.change("saveColumn", ["name": "Forbidden", "icon": "flag"]))
    precondition(!store.change("renameLine", ["space": initial.storyID, "repo": initial.id, "name": "Forbidden"]))
    try assertUnchanged(archived)
    precondition(store.change("newLine", ["space": initial.storyID, "name": "Next"]))
    let next = store.workspace!.selection
    precondition(next != main && store.taskTarget == next && store.draft == "Keep my draft")
    precondition(store.workspace!.lines.map(\.id) == [next.repoId])
    precondition(store.change("new", ["name": "Transfer 明天"]))
    let active = store.workspace!.branch.tasks[0]
    precondition(!store.change("transferTask", ["id": active.id, "owner": next, "target": main]))
    precondition(store.change("newLine", ["space": initial.storyID, "name": "Third"]))
    let third = store.workspace!.selection
    store.select(initial.id)
    precondition(store.workspace!.selection == next)
    store.taskTarget = third
    precondition(archive(third.repoId))
    precondition(store.workspace!.selection == next && store.taskTarget == nil)
    precondition(store.workspace!.archivedLines.count == 2)
    store.undo()
    precondition(store.change("move", ["id": active.id, "status": 2]))
    precondition(archive(next.repoId))
    precondition(store.workspace!.selection == third && store.taskTarget == third)
    let restored = Store(root: folder)
    precondition(restored.workspace!.selection == third && restored.workspace!.lines.count == 1)
    store.showToast("Sync", kind: .progress)
    precondition(store.toast?.kind == .progress && store.notice?.kind == .undo)
    print("Main line completion guards, toast undo, last-line empty state, draft, archives and navigation passed")
  }

  @MainActor static func testTagManagement(root: URL) throws {
    let folder = root.appendingPathComponent("tag-management")
    let store = Store(root: folder)
    let old = TaskTag(name: "Review", color: "red")
    let other = TaskTag(name: "Keep", color: "blue")
    let updated = TaskTag(name: "Final", color: "purple")
    func add(_ title: String, _ tags: [TaskTag]) {
      precondition(store.change("new", ["name": title, "day": "2028-03-01", "tags": tags.map(\.fields)]))
    }
    func change(_ from: TaskTag, _ to: TaskTag?) -> Bool {
      store.manageTag(TagChange(target: store.workspace!.tagTarget(from), replacement: to))
    }
    precondition(store.change("project", ["name": "Other story"]))
    let foreign = store.workspace!.space.id
    add("Foreign", [old])
    precondition(store.change("project", ["name": "Tag scope"]))
    let story = store.workspace!.space.id
    store.tags = [old]
    let draftOnly = try Data(contentsOf: store.file)
    precondition(change(old, updated) && store.tags == [updated])
    precondition(change(updated, nil) && store.tags.isEmpty)
    let afterDraft = try Data(contentsOf: store.file)
    precondition(afterDraft == draftOnly)
    add("Main", [other, old])
    let main = store.workspace!.space.tasks[0]
    precondition(store.change("branch", ["name": "Fork", "parentTaskId": main.id]))
    add("Fork task", [TaskTag(name: "REVIEW", color: "green")])
    let stale = store.workspace!.tagTarget(old)
    precondition(stale.uses.count == 2)
    precondition(store.change("newLine", ["space": story, "name": "Second line"]))
    add("Second", [old, other])
    precondition(store.change("branch", ["name": "Archived"]))
    add("Closed", [old])
    precondition(store.change("completed", ["all": true]))
    let selection = store.workspace!.selection
    let before = try OrderedJSON(store.query("repos")).rows.byID
    store.draft = "Unsubmitted"
    store.tags = [old, other]
    precondition(!store.manageTag(TagChange(target: stale, replacement: nil)))
    precondition(!change(old, TaskTag(name: "kEeP", color: "pink")))
    precondition(!change(old, TaskTag(name: "  ", color: "pink")))
    precondition(!change(old, TaskTag(name: "Valid", color: "invalid")))
    let unchanged = try OrderedJSON(store.query("repos")).rows.byID
    precondition(before == unchanged && store.tags == [old, other])
    store.error = nil
    precondition(change(old, updated))
    precondition(store.workspace!.selection == selection && store.tags == [updated, other])
    let lines = store.workspace!.lines
    var expected = main
    expected.selectedTags = [other, updated]
    precondition(lines[0].tasks == [expected])
    let branch = lines[0].branches[1]
    precondition(branch.ownTasks[0].tags == [updated] && branch.base == [main] && branch.tasks.last == main)
    precondition(lines[1].tasks[0].tags == [updated, other] && lines[1].history[0].tasks![0].tags == [old])
    let after = try OrderedJSON(store.query("repos")).rows.byID
    precondition(before[foreign] == after[foreign])
    let previous = before[story]!["events"].rows
    precondition(Array(after[story]!["events"].rows.prefix(previous.count)) == previous)
    let clocks = after[story]!["branches"].rows[0]["taskEdits"][main.id]
    precondition(clocks["tags"].positiveTime && clocks["title"] == .missing && clocks["position"] == .missing)
    let recolored = TaskTag(name: updated.name, color: "teal")
    precondition(change(updated, recolored))
    precondition(store.workspace!.tagTarget(recolored).uses.map(\.tag) == Array(repeating: recolored, count: 3))
    precondition(change(recolored, nil))
    precondition(store.draft == "Unsubmitted" && store.tags == [other])
    let preset = store.workspace!.tagChoices().first { $0.name == L("工作") }!
    precondition(change(preset, updated))
    let reload = Store(root: folder)
    precondition(reload.workspace!.tagChoices().contains(updated) && !reload.workspace!.tagChoices().contains(preset))
    precondition(reload.manageTag(TagChange(target: reload.workspace!.tagTarget(updated), replacement: nil)))
    let saved = Store(root: folder).workspace!
    precondition(!saved.tagChoices().contains(preset) && !saved.tagChoices().contains(updated))
    precondition(saved.tagOptions == [other] && saved.lines[0].tasks[0].tags == [other])
    precondition(saved.lines[0].branches[1].ownTasks[0].tags == nil && saved.lines[1].tasks[0].tags == [other])
    precondition(saved.lines[1].history[0].tasks![0].tags == [old])
    precondition(saved.repos.first { $0.id == foreign }!.tasks[0].tags == [old])
    print("Story tag edits, safe removal, drafts, fork and archive isolation, clocks and preset persistence passed")
  }

  @MainActor static func testComposer(root: URL) throws {
    let folder = root.appendingPathComponent("composer")
    let store = Store(root: folder)
    // Two untagged stories keep the composer isolation checks independent of onboarding.
    precondition(store.change("project", ["name": "Foreign"]))
    precondition(store.change("project", ["name": "Composer"]))
    precondition(store.change("new", ["name": "Existing", "day": "2028-02-28", "due": 600]))
    let first = store.workspace!.space
    let foreign = store.workspace!.repos[1]
    precondition(store.change("newLine", ["space": first.storyID, "name": "主线二"]))
    let second = store.workspace!.space
    precondition(store.change("branch", ["name": "仅测试新增"]))
    let branch = store.workspace!.branch
    precondition(branch.tasks.isEmpty && second.tasks.isEmpty)
    store.select(first.id)
    let tags = [TaskTag(name: "设计", color: "red"), TaskTag(name: "评审", color: "blue")]
    let title = "检查交付"
    store.draft = title
    store.tags = tags
    store.priority = 2
    store.composerDeadline = Clock.date("2028-02-29", 1439)
    let before = try Data(contentsOf: store.file)
    store.taskTarget = Selection(repoId: second.id, branchId: branch.id)
    store.composerDeadline = nil
    store.add()
    let afterRejected = try Data(contentsOf: store.file)
    precondition(afterRejected == before && store.error?.contains("截止时间") == true)
    precondition(store.draft == title && store.tags == tags && store.priority == 2)
    precondition(store.taskTarget == Selection(repoId: second.id, branchId: branch.id))
    store.error = nil
    store.composerDeadline = Clock.date("2028-02-29", 1439)
    for bad in [
      nil, Selection(repoId: first.id, branchId: branch.id),
      Selection(repoId: second.id, branchId: "missing"),
      Selection(repoId: foreign.id, branchId: "main"),
    ] {
      store.taskTarget = bad
      store.add()
      let data = try Data(contentsOf: store.file)
      precondition(store.error != nil && data == before)
      precondition(store.draft == title && store.tags == tags && store.priority == 2)
      store.error = nil
    }
    store.taskTarget = Selection(repoId: second.id, branchId: branch.id)
    precondition(store.workspace!.space.id == first.id)
    store.add()
    let added = store.workspace!.branch.tasks[0]
    precondition(store.workspace!.branch.id == branch.id && added.title == title)
    precondition(
      store.workspace!.space.id == second.id && added.tags == tags && added.priority == 2)
    precondition(added.day == "2028-02-29" && added.due == 1439 && added.status == 0)
    precondition(store.workspace!.space.tasks == second.tasks)
    precondition(store.workspace!.lines[0].tasks == first.tasks)
    precondition(store.tags.isEmpty && store.priority == 1 && store.deadline == nil)
    precondition(store.taskTarget == Selection(repoId: second.id, branchId: branch.id))
    let saved = Store(root: folder)
    precondition(saved.workspace!.branch.tasks[0] == added && saved.taskTarget == store.taskTarget)
    precondition(saved.workspace!.tagOptions == tags)
    precondition(
      saved.change(
        "edit",
        [
          "id": added.id, "name": added.title, "notes": "已确认", "day": "", "due": 1439,
          "priority": 0, "tags": [tags[1].fields],
        ]))
    let edited = saved.workspace!.branch.tasks[0]
    precondition(edited.priority == 0 && edited.tags == [tags[1]] && edited.day.isEmpty)
    saved.taskTarget = Selection(repoId: first.id, branchId: "main")
    saved.page = .calendar
    saved.day = Clock.date("2027-01-31")
    precondition(saved.composerDeadline == Clock.date("2027-01-31", 1439))
    saved.composerDeadline = nil
    saved.draft = "留在主线 P1"
    precondition(saved.draftPriority == 0)
    let beforeClear = try saved.query("repos")
    saved.add()
    let afterClear = try saved.query("repos")
    precondition(saved.error?.contains("截止时间") == true && beforeClear == afterClear)
    precondition(saved.draft == "留在主线 P1" && saved.composerDeadline == nil)
    saved.error = nil
    saved.composerDeadline = Clock.date("2027-01-31", 0)
    saved.add()
    var calendarTask = saved.workspace!.space.tasks[0]
    precondition(calendarTask.day == "2027-01-31" && calendarTask.due == 0)
    // Clearing stays available when editing an existing task.
    calendarTask.deadline = nil
    precondition(saved.saveTask(calendarTask))
    let task = saved.workspace!.space.tasks[0]
    precondition(task.title == "留在主线" && task.day.isEmpty && task.priority == 0)
    precondition(saved.workspace!.branch.id == "main" && saved.workspace!.space.id == first.id)
    precondition(saved.workspace!.lines[1].branches[1].tasks == [edited])
    saved.select(second.id, branch.id)
    precondition(saved.change("merge", ["choices": [String: String]()]))
    precondition(saved.workspace!.space.tasks == [edited])
    precondition(saved.workspace!.lines[0].tasks == [task] + first.tasks)
    let json = try saved.query("repos")
    let pass = "roundtrip-composer"
    let clear = try Vault.open(Vault.seal(json, password: pass), password: pass)
    let preview = try saved.query("preview", ["content": clear])
    precondition(json == preview)
    let restored = Store(root: folder)
    precondition(restored.taskTarget == nil)
    restored.select(foreign.id)
    precondition(restored.taskTarget == Selection(repoId: foreign.id, branchId: "main"))
    precondition(restored.workspace!.tagOptions.isEmpty)
    restored.select(first.id)
    precondition(restored.taskTarget == nil)
    restored.taskTarget = Selection(repoId: first.id, branchId: "main")
    restored.draft = "准备材料 2027-01-12 11:30 P1 // 评审"
    precondition(restored.composerDeadline == Clock.date("2027-01-12", 690))
    precondition(restored.draftPriority == 0)
    restored.draftPriority = 2
    precondition(restored.composerDeadline == Clock.date("2027-01-12", 690))
    restored.composerDeadline = nil
    let original = try restored.query("repos")
    restored.add()
    let rejected = try restored.query("repos")
    precondition(rejected == original && restored.error?.contains("截止时间") == true)
    precondition(restored.composerDeadline == nil && restored.draftPriority == 2)
    precondition(restored.draft == "准备材料 // 评审")
    restored.error = nil
    restored.composerDeadline = Clock.date("2027-01-13", 700)
    restored.add()
    var scheduled = restored.workspace!.branch.tasks[0]
    precondition(scheduled.day == "2027-01-13" && scheduled.due == 700)
    scheduled.deadline = nil
    precondition(restored.saveTask(scheduled))
    let manual = restored.workspace!.branch.tasks[0]
    precondition(manual.title == "准备材料" && manual.notes == "评审")
    precondition(manual.day.isEmpty && manual.priority == 2 && restored.draftPriority == nil)
    precondition(restored.workspace!.space.boardColumns == BoardColumn.defaults)
    precondition(restored.change("saveColumn", ["name": "复查", "icon": "eye"]))
    let review = restored.workspace!.space.boardColumns.last!
    restored.draft = "复查交付"
    restored.composerDeadline = Clock.date("2027-01-20", 540)
    restored.add(in: review.id)
    precondition(restored.workspace!.branch.tasks.first?.status == review.id)
    precondition(restored.change("saveColumn", ["id": review.id, "name": "检查", "icon": "flag"]))
    let reopened = Store(root: folder)
    let savedColumn = reopened.workspace!.space.boardColumns.last!
    precondition(savedColumn.id == review.id && savedColumn.name == "检查" && savedColumn.icon == "flag")
    precondition(reopened.workspace!.branch.tasks.first?.status == review.id)
    print("Native column placement, editing and persistence passed")
    print(
      "Composer routing, tags, priority, date clearing, persistence and encrypted round trip passed"
    )
  }
}
