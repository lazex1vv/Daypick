import SwiftUI

struct AssigneeFilter: View {
  @EnvironmentObject private var store: Store
  let workspace: Workspace
  @Binding var selected: Set<Int64>
  @State private var open = false

  var body: some View {
    let count = selected.count
    let label = count == 0 ? L("按人员筛选") : L("按人员筛选，已选 %1$@ 人", count)
    Button { open.toggle() } label: {
      Image(systemName: "line.3.horizontal.decrease.circle")
        .symbolVariant(count > 0 ? .fill : .none)
        .foregroundStyle(count > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .font(.system(size: 15, weight: .medium))
        .modifier(ToolbarTarget())
    }
    .buttonStyle(.plain)
    .help(label)
    .accessibilityLabel(label)
    .popover(isPresented: $open, arrowEdge: .bottom) {
      picker(count: count)
    }
  }

  private var members: [GitHubMember] {
    var byID = [Int64: GitHubMember]()
    for line in workspace.storyLines {
      for task in line.branches.flatMap(\.ownTasks) {
        for member in task.assignees { byID[member.id] = member }
      }
    }
    for member in store.assigneeDirectory?.members ?? [] { byID[member.id] = member }
    let viewer = store.inbox.viewer
    if let viewer { byID.removeValue(forKey: viewer.id) }
    let others = byID.values.sorted {
      let order = store.displayName($0).localizedStandardCompare(store.displayName($1))
      return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
    }
    return (viewer.map { [$0] } ?? []) + others
  }

  private func picker(count: Int) -> some View {
    let rows = members
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(L("按人员筛选")).font(DaypickStyle.heading)
        Spacer()
        if count > 0 {
          Button(L("清除筛选")) {
            guard store.flushInspector() else { return }
            selected.removeAll()
          }
          .buttonStyle(.plain)
          .foregroundStyle(.tint)
        }
      }
      .padding(.horizontal, 6)
      .frame(height: DaypickStyle.menuRow)

      if rows.isEmpty {
        Text(L("暂无可筛选人员"))
          .font(DaypickStyle.detail).foregroundStyle(.secondary).padding(.horizontal, 6)
      } else {
        FadingScrollView {
          VStack(spacing: 0) {
            ForEach(rows) { member in
              row(member).help(store.accountLabel(member, for: store.storyRepository))
            }
          }
        }
        .frame(height: CGFloat(min(rows.count, 7)) * DaypickStyle.menuRow)
      }
    }
    .font(DaypickStyle.body)
    .padding(DaypickStyle.menuPadding)
    .frame(width: 235)
  }

  private func toggle(_ id: Int64) {
    if selected.remove(id) == nil { selected.insert(id) }
  }

  private func row(_ member: GitHubMember) -> some View {
    let checked = selected.contains(member.id)
    return Button {
      if store.flushInspector() { toggle(member.id) }
    } label: {
      HStack(spacing: 8) {
        GitHubAvatar(member: member, size: 18).accessibilityHidden(true)
        Text(store.displayName(member)).lineLimit(1)
        Spacer(minLength: 8)
        if checked {
          Image(systemName: "checkmark").foregroundStyle(.tint)
            .accessibilityHidden(true)
        }
      }
      .padding(.horizontal, 6)
      .frame(height: DaypickStyle.menuRow)
      .contentShape(Rectangle())
    }
    .buttonStyle(MenuRow(selected: checked))
  }
}
