import SwiftUI

extension Color {
  static func branch(_ slot: Int) -> Color {
    switch slot {
    case 0: return .orange
    case 1: return .blue
    case 2: return .teal
    case 3: return .indigo
    case 4: return .pink
    default:
      let degrees = 65 + (45 + Double(slot - 5) * 177.508).truncatingRemainder(dividingBy: 295)
      return Color(hue: degrees / 360, saturation: 0.73, brightness: 0.78)
    }
  }
}

extension Item {
  func taskLabel(_ columns: [BoardColumn], origin: String? = nil, assigneeLabels: String) -> String {
    let tagNames = tags?.map(\.name).joined(separator: L("、")) ?? ""
    return [
      title, columns.column(status).displayName, origin ?? "", assignees.isEmpty ? "" : L("负责人 ") + assigneeLabels,
      L("%1$@优先级", L(priorities[priority])), stamp, tagNames, notes,
    ]
    .filter { !$0.isEmpty }.joined(separator: L("，"))
  }
}

extension BranchLine {
  var color: Color { completed ? .gray : .branch(colorSlot) }
}

// A completed lane has a final task snapshot even when the last event is missing.
struct TaskSnapshot: Identifiable {
  let id, branch: String
  let task: Item
}

private struct PlotBounds: PreferenceKey {
  static var defaultValue: Anchor<CGRect>? { nil }
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = nextValue() ?? value
  }
}

// A positioned marker has a layout frame as wide as the plot. Reveal its
// actual centre in the native scroll view without moving the vertical offset.
private struct GraphViewport: NSViewRepresentable {
  let width: CGFloat
  let selectedX: CGFloat?

  final class Probe: NSView {
    var previousWidth: CGFloat = 0
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  func makeNSView(context: Context) -> Probe { Probe() }

  func updateNSView(_ view: Probe, context: Context) {
    defer { view.previousWidth = width }
    guard width < view.previousWidth, let x = selectedX, let scroll = view.enclosingScrollView else { return }
    let clip = scroll.contentView
    var rect = clip.bounds
    guard x < rect.minX + view.previousWidth, x + 32 > rect.minX + width else { return }
    rect.origin.x = x + 32 - width
    clip.scroll(to: clip.constrainBoundsRect(rect).origin)
    scroll.reflectScrolledClipView(clip)
  }
}

struct BranchGraph: View {
  @Environment(\.boardColumns) private var columns
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovered: GraphNode?
  @State private var layout = GraphLayout()
  @Environment(\.colorScheme) private var scheme
  @EnvironmentObject var store: Store
  let space: Space
  let assignees: Set<Int64>
  let selectedID: String?
  @Binding var snapshot: TaskSnapshot?
  let inspect: (String) -> Void
  @State private var log = false
  @State private var events = [LogEntry]()
  var body: some View {
    VStack(spacing: 16) {
      TaskActionBar {
        Switcher(title: L("主支线图"), options: [false, true], selection: $log) {
          $0 ? L("变更记录") : L("时间线")
        }
        Spacer(minLength: 0)
      }
      Group {
        if log {
          history
        } else {
          VStack(spacing: 12) {
            timeline
            legend
          }
        }
      }.id(store.workspace?.selection)
    }
    .onChange(of: log) { snapshot = nil }
    .onChange(of: assignees) { if let workspace = store.workspace { load(workspace) } }
    .onChange(of: Localization.shared.language) { if let workspace = store.workspace { load(workspace) } }
    .onReceive(store.$workspace) { workspace in
      if let workspace { load(workspace) }
    }
  }
  private var legend: some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
      GridRow {
        Text(L("任务状态")).fontWeight(.medium).foregroundStyle(.secondary)
        FadingScrollView(.horizontal) {
          HStack(spacing: 18) {
            ForEach(columns) { list in
              HStack(spacing: 5) {
                TaskStatusIcon(status: list.id, size: 14)
                Text(list.displayName)
                Text("\(layout.statusCounts[list.id, default: 0])").monospacedDigit()
                  .foregroundStyle(.secondary)
              }
              .fixedSize().accessibilityElement(children: .combine)
            }
          }.padding(.horizontal, 8)
        }.frame(height: 22)
      }
      GridRow {
        Text(L("分支颜色")).fontWeight(.medium).foregroundStyle(.secondary)
        FadingScrollView(.horizontal) {
          HStack(spacing: 4) {
            ForEach(layout.rows.sorted { $0.index < $1.index }) { row in
              branchKey(row)
            }
          }
        }
        .frame(height: 30)
      }
    }
    .font(DaypickStyle.body)
    .padding(.horizontal, 6)
  }

  private func branchKey(_ row: BranchLine) -> some View {
    HStack(spacing: 6) {
      Capsule().frame(width: 21, height: 2.5)
        .overlay(alignment: .trailing) { Circle().frame(width: 6, height: 6) }
        .foregroundStyle(row.color)
      Text(row.name)
      Text("\(layout.nodes[row.id]?.count ?? 0)").monospacedDigit().foregroundStyle(.secondary)
      if row.rejoinsMain {
        Text(row.merged ? L("已合并") : L("已完成")).foregroundStyle(.secondary)
      }
    }
    .foregroundStyle(row.completed ? Color.secondary : Color.primary)
    .fixedSize().padding(.horizontal, 8).frame(height: 26)
    .accessibilityElement(children: .combine)
    .help(!row.completed && row.index != 0 && row.forkKey == nil ? L("%1$@ · 等待首个任务", row.name) : row.name)
  }

  func load(_ workspace: Workspace) {
    let detail = workspace.detail(overview: workspace.selection.branchId == "main", assignees: assignees)
    layout = GraphLayout(detail.timeline)
    hovered = nil
    events = detail.events
  }
  var history: some View {
    FadingScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(events) { e in
          let branch = e.source ?? e.branch
          let authorName = e.author.map { store.profile.displayName($0, for: store.storyRepository) }
          let color = layout.rows.first { $0.id == branch }?.color ?? .branch(space.colorSlot(branch))
          HStack(spacing: 16) {
            Image(systemName: e.kind == "merge" ? "arrow.triangle.merge" : "circle.fill").font(
              .caption
            ).foregroundStyle(color)
            Text(space.name(branch)).foregroundStyle(.secondary).lineLimit(1).frame(
              width: 120, alignment: .leading)
            if let t = e.task {
              Text(e.displayKind(columns)).foregroundStyle(.secondary).fixedSize()
              VStack(alignment: .leading, spacing: 3) {
                Button(t.title) {
                  guard store.flushInspector() else { return }
                  snapshot = TaskSnapshot(id: e.id, branch: e.branch, task: t)
                  inspect(t.id)
                }
                .buttonStyle(.plain).lineLimit(1)
                .foregroundStyle(snapshot?.id == e.id && selectedID != nil ? Color.accentColor : .primary)
                if let authorName {
                  Text(L("更新人 ") + authorName)
                    .font(DaypickStyle.detail).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(authorName)
                }
              }
              TagDots(tags: t.tags ?? [], limit: 2)
              Spacer()
              Text(columns.column(t.status).displayName).lineLimit(1).foregroundStyle(statusTint(t.status))
              Text(t.stamp).frame(width: 120, alignment: .trailing)
            } else {
              Text(e.displayTitle).fontWeight(.medium)
              if let authorName {
                Text(authorName).font(DaypickStyle.detail).foregroundStyle(.secondary)
              }
            }
          }.padding(.horizontal, 10).frame(height: e.task == nil ? 44 : 54)
        }
      }
    }
  }
  private var timeline: some View {
    GeometryReader { proxy in
      // Keep the axis and canvas on the same layout while changing branches.
      let layout = self.layout
      let header: CGFloat = layout.dates.isEmpty ? 0 : 36
      let viewport = CGSize(width: proxy.size.width, height: max(0, proxy.size.height - header))
      let spacing = GraphSpacing(viewport: viewport, layout: layout)
      let height = CGFloat(layout.rows.count) * spacing.lane
      let selected = selectedID.flatMap { id in
        layout.nodes.values.joined().first {
          $0.item.id == id && (snapshot == nil || snapshot?.branch == $0.line)
        }
      }
      ScrollView([.horizontal, .vertical]) {
        ZStack(alignment: .topLeading) {
          lines(layout, spacing: spacing)
          ForEach(Array(layout.rows.enumerated()), id: \.element.id) { i, row in
            ForEach(layout.nodes[row.id] ?? []) { node in
              marker(node, on: row)
                .position(x: spacing.x(node), y: spacing.y(i))
            }
          }
        }
        .frame(width: spacing.width, height: height)
        .background {
          GraphViewport(width: viewport.width, selectedX: selected.map(spacing.x))
        }
        .anchorPreference(key: PlotBounds.self, value: .bounds) { $0 }
        .frame(minHeight: viewport.height)
      }
      .padding(.top, header)
      .overlayPreferenceValue(PlotBounds.self) { bounds in
        GeometryReader { geo in
          if let bounds {
            let plot = geo[bounds]
            if header > 0 {
              timeAxis(layout, spacing: spacing, offset: plot.minX, width: geo.size.width)
                .frame(width: geo.size.width, height: header, alignment: .topLeading)
                .clipped()
            }
            if let hovered, store.panel == nil, spacing.centers.indices.contains(hovered.column),
              let i = layout.rows.firstIndex(where: { $0.id == hovered.line })
            {
              let x = plot.minX + spacing.x(hovered)
              let y = plot.minY + spacing.y(i)
              if x >= 0 && x <= geo.size.width && y >= header && y <= geo.size.height {
                let owner = Selection(repoId: space.id, branchId: hovered.line)
                let item = store.inspectorItem(hovered.item, owner: owner)
                preview(item, origin: layout.rows[i].name, x: x, y: y, size: geo.size)
                  .id(hovered.id)
                  .transition(.opacity.combined(with: .scale(scale: 0.97)))
              }
            }
          }
        }
      }
    }
    .onDisappear { hovered = nil }
  }

  private func timeAxis(_ layout: GraphLayout, spacing: GraphSpacing, offset: CGFloat, width: CGFloat)
    -> some View
  {
    let ticks = spacing.dayTicks(layout, offset: offset, width: width)
    let undated = spacing.undatedTicks(layout, offset: offset, width: width)
    return ZStack(alignment: .topLeading) {
      Rectangle().fill(Color.primary.opacity(0.18)).frame(height: 1).offset(y: 7)
      if let first = undated.first, let last = undated.last {
        let end = min(width, (ticks.first?.x ?? (width + 38)) - 38)
        if end >= 80 {
          Text(L("未记录创建时间")).font(DaypickStyle.detail)
            .foregroundStyle(Color.primary.opacity(0.58)).fixedSize()
            .position(x: min(max(40, (first + last) / 2), end - 40), y: 24)
        }
        ForEach(undated, id: \.self) { x in
          Circle().fill(Color.primary.opacity(0.32)).frame(width: 4, height: 4)
            .position(x: x, y: 7.5)
        }
      }
      ForEach(ticks) { tick in
        let tickColor: Color = tick.today ? .orange : (scheme == .dark ? .white : .black)
        if let day = tick.day {
          Text(day).font(DaypickStyle.body.weight(.medium).monospacedDigit())
            .foregroundStyle(tickColor.opacity(tick.today ? 1 : 0.78))
            .frame(width: 78).lineLimit(1).minimumScaleFactor(0.88)
            .position(x: min(max(tick.x, day.count > 5 ? 39 : 18), width - (day.count > 5 ? 39 : 18)), y: 24)
        }
        RoundedRectangle(cornerRadius: 1).fill(tickColor.opacity(tick.day == nil ? 0.36 : 0.65))
          .frame(width: tick.day == nil ? 1 : 2, height: tick.day == nil ? 5 : 10)
          .frame(width: 36, height: 14).contentShape(Rectangle())
          .help(tick.date.formatted(.dateTime.locale(Localization.shared.locale).weekday(.wide).year().month(.wide).day()))
          .position(x: tick.x, y: 7.5)
      }
    }
  }

  private func marker(_ node: GraphNode, on row: BranchLine) -> some View {
    let owner = Selection(repoId: space.id, branchId: row.id)
    let item = store.inspectorItem(node.item, owner: owner)
    let selected = selectedID == item.id && (snapshot == nil || snapshot?.branch == row.id)
    let active = selected || hovered?.id == node.id
    let tint = row.completed ? Color.gray : statusTint(item.status)
    return Button {
      guard store.flushInspector() else { return }
      hovered = nil
      if row.rejoinsMain || store.workspace?.taskScope.owners[item.id] != owner {
        snapshot = TaskSnapshot(id: node.id, branch: row.id, task: item)
      } else {
        snapshot = nil
      }
      inspect(item.id)
    } label: {
      ZStack {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(tint.opacity(active ? 0.18 : 0)).frame(width: 34, height: 34)
        TaskStatusIcon(status: item.status, size: 20)
          .grayscale(row.completed ? 1 : 0)
          .padding(2)
          .background(scheme == .dark ? Color(white: 0.15) : Color.white,
            in: .rect(cornerRadius: 8, style: .continuous))
          .scaleEffect(active ? 1.12 : 1)
      }
      .frame(width: 36, height: 36)
      .contentShape(Rectangle())
      .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: active)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(item.taskLabel(columns, origin: row.name, assigneeLabels: store.assigneeLabels(item.assignees)) + (row.completed ? L("，支线已完成，只读") : ""))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .onHover { inside in
      guard inside || hovered?.id == node.id else { return }
      withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
        hovered = inside ? node : nil
      }
    }
  }

  private func preview(_ item: Item, origin: String, x: CGFloat, y: CGFloat, size: CGSize)
    -> some View
  {
    return Color.clear.overlay(alignment: .topLeading) {
      Card(item: item, origin: origin, lift: .drop(color: .black.opacity(0.18), radius: 12, y: 5))
        .frame(width: max(0, min(260, size.width - 16)))
        .fixedSize(horizontal: false, vertical: true)
        .alignmentGuide(.leading) { d in
          -max(8, min(x - d.width / 2, size.width - d.width - 8))
        }
        .alignmentGuide(.top) { d in
          let above = y - d.height - 21
          let top = above >= 8 ? above : min(y + 21, size.height - d.height - 8)
          return -max(8, top)
        }
    }.allowsHitTesting(false).accessibilityHidden(true)
  }

  private func lines(_ layout: GraphLayout, spacing: GraphSpacing) -> some View {
    Canvas { ctx, size in
      let base = spacing.y(layout.main)
      let end = size.width - 6
      for (i, row) in layout.rows.enumerated() {
        let y = spacing.y(i)
        var path = Path()
        var endpoint = CGPoint(x: end, y: y)
        // Track zero is the spine, including a branch viewed on its own.
        if row.index == 0 {
          path.move(to: CGPoint(x: 6, y: y))
        } else {
          guard let turn = spacing.path(row: i, layout: layout) else { continue }
          path.move(to: CGPoint(x: turn.origin, y: base))
          path.connectLane(to: CGPoint(x: turn.join, y: y))
          if let first = layout.nodes[row.id]?.first, spacing.x(first) < turn.join {
            path.addLine(to: CGPoint(x: spacing.x(first), y: y))
          }
          if let after = turn.returnStart, let finish = turn.returnEnd {
            path.addLine(to: CGPoint(x: after, y: y))
            endpoint = CGPoint(x: finish, y: base)
            path.connectLane(to: endpoint)
          }
        }
        if !row.rejoinsMain { path.addLine(to: endpoint) }
        ctx.stroke(
          path, with: .color(row.color.opacity(0.75)),
          style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
        ctx.fill(
          Path(ellipseIn: CGRect(x: endpoint.x - 3, y: endpoint.y - 3, width: 6, height: 6)),
          with: .color(row.color))
      }
    }.allowsHitTesting(false)
  }
}

private extension Path {
  // Horizontal tangents at both ends keep forks and merges smooth at every zoom.
  mutating func connectLane(to point: CGPoint) {
    guard let start = currentPoint else { return }
    let dx = (point.x - start.x) * 0.42
    addCurve(
      to: point, control1: CGPoint(x: start.x + dx, y: start.y),
      control2: CGPoint(x: point.x - dx, y: point.y))
  }
}
