import SwiftUI

struct Sidebar: View {
  @EnvironmentObject private var store: Store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Namespace private var highlight
  let workspace: Workspace

  var body: some View {
    let lines = workspace.lines
    VStack(spacing: 4) {
      HStack {
        Text(L("主线")).font(DaypickStyle.heading).foregroundStyle(.primary.opacity(0.66))
        Spacer()
        Button {
          store.panel = .create(.line(workspace.space.storyID))
        } label: {
          Image(systemName: "plus").frame(width: 26, height: 26)
        }.buttonStyle(MenuRow()).accessibilityLabel(L("新建主线")).help(L("新建主线"))
      }.padding(.leading, 13).padding(.trailing, 4).padding(.top, 3)
      FadingScrollView {
        VStack(spacing: 2) {
          if !lines.isEmpty {
            VStack(spacing: 2) {
              ForEach(lines) { line in
                LineTree(
                  line: line, lines: lines, highlight: highlight,
                  selected: workspace.selection.repoId == line.id ? workspace.selection.branchId : nil)
              }
            }
            .background {
              RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(.tint.opacity(0.15))
                .matchedGeometryEffect(id: "selection", in: highlight, isSource: false)
                .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: workspace.selection)
          }
          if !workspace.archivedLines.isEmpty {
            ArchivedLines(lines: workspace.archivedLines, empty: lines.isEmpty)
          }
        }
        .padding(.bottom, 6)
      }.scrollIndicators(.hidden).id(workspace.space.storyID)
    }
    .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }
}

private struct ArchivedLines: View {
  @EnvironmentObject private var store: Store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let lines: [Space]
  let empty: Bool
  @State private var expanded = false

  var body: some View {
    VStack(spacing: 0) {
      Button {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { expanded.toggle() }
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "chevron.right").font(.caption).rotationEffect(.degrees(expanded ? 90 : 0))
          Label(L("已归档主线"), systemImage: "archivebox")
          Spacer()
          Text(String(lines.count)).font(.caption).monospacedDigit()
        }.padding(.horizontal, 10).frame(height: DaypickStyle.menuRow)
      }
      disclosure(expanded) {
        ForEach(lines) { line in
          Button {
            if store.flushInspector() { store.panel = .lineArchive(line) }
          } label: {
            Label(line.displayLineTitle, systemImage: "checkmark.circle")
              .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
              .padding(.leading, 30).frame(height: DaypickStyle.menuRow)
          }.help(line.displayLineTitle)
        }
      }
    }.buttonStyle(MenuRow()).foregroundStyle(.secondary)
      .onChange(of: empty, initial: true) { if empty { expanded = true } }
  }
}

struct MenuRow: ButtonStyle {
  var selected = false
  @State private var hovered = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .contentShape(Rectangle())
      .background(
        .primary.opacity(configuration.isPressed ? 0.10 : hovered ? 0.055 : 0),
        in: .rect(cornerRadius: 11)
      )
      .background(.tint.opacity(selected ? 0.15 : 0), in: .rect(cornerRadius: 11))
      .onHover { hovered = $0 }
      .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

private struct LineTree: View {
  @EnvironmentObject private var store: Store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let line: Space
  let lines: [Space]
  let highlight: Namespace.ID
  let selected: String?
  @State private var open = false
  @State private var showArchive = false

  private let lineHeight: CGFloat = 28

  private var disclosureMotion: Animation? {
    reduceMotion ? nil : .smooth(duration: 0.30)
  }

  @ViewBuilder private func selectionAnchor(_ active: Bool) -> some View {
    if active {
      Color.clear.matchedGeometryEffect(id: "selection", in: highlight)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      SidebarRow(count: line.taskCount, menuLabel: L("%1$@的主线操作", line.displayLineTitle)) {
        Button {
          withAnimation(disclosureMotion) { open.toggle() }
        } label: {
          Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary).rotationEffect(.degrees(open ? 90 : 0))
            .frame(width: 26, height: lineHeight)
        }.buttonStyle(MenuRow()).accessibilityLabel(open ? L("收起%1$@", line.displayLineTitle) : L("展开%1$@", line.displayLineTitle))
        Button {
          if selected == "main" {
            withAnimation(disclosureMotion) { open.toggle() }
          } else {
            store.select(line.id)
          }
        } label: {
          HStack(spacing: 8) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
              .foregroundStyle(selected == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            Text(line.displayLineTitle).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 0)
          }.frame(height: lineHeight)
        }
        .buttonStyle(MenuRow()).help(line.displayLineTitle)
        .accessibilityAddTraits(selected == "main" ? .isSelected : [])
        .contextMenu { mainActions() }
      } actions: { dismiss in
        mainActions(dismiss)
      }
      .background { selectionAnchor(selected == "main" || (!open && selected != nil)) }
      disclosure(open) {
        ForEach(line.branches.dropFirst()) { branch in
          SidebarRow(count: branch.ownTasks.count, menuLabel: L("%1$@的支线操作", branch.name)) {
            Button {
              if selected != branch.id { store.select(line.id, branch.id) }
            } label: {
              HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch").frame(width: 16)
                  .foregroundStyle(Color.branch(line.colorSlot(branch.id)))
                Text(branch.name).lineLimit(1)
                Spacer(minLength: 0)
              }.padding(.leading, 10).frame(height: DaypickStyle.menuRow)
            }.buttonStyle(MenuRow()).help(branch.name)
              .accessibilityAddTraits(selected == branch.id ? .isSelected : [])
          } actions: { dismiss in
            BranchMenu(
              repo: line.id, branch: branch, destinations: lines.filter { $0.id != line.id },
              dismiss: dismiss)
          }
          .background { selectionAnchor(open && selected == branch.id) }
          .padding(.leading, 22)
        }
        let archives = line.history.filter { $0.state != "deleted" }
        if !archives.isEmpty {
          Button {
            withAnimation(disclosureMotion) { showArchive.toggle() }
          } label: {
            HStack {
              Image(systemName: "archivebox")
              Text(L("归档"))
              Spacer()
              count(archives.count)
            }.foregroundStyle(.secondary).padding(.horizontal, 10).frame(
              height: DaypickStyle.menuRow)
          }.buttonStyle(MenuRow()).padding(.leading, 22)
          disclosure(showArchive) {
            ForEach(archives) { item in
              Button {
                store.panel = .archive(item)
              } label: {
                Text(item.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                  .foregroundStyle(item.state == "completed" ? Color.secondary : Color.primary)
                  .padding(.horizontal, 10).frame(height: DaypickStyle.menuRow)
              }.buttonStyle(MenuRow()).padding(.leading, 42)
            }
          }
        }
      }
    }
    .onChange(of: selected, initial: true) { old, current in
      guard current != nil, !open else { return }
      withAnimation(old == current ? nil : disclosureMotion) { open = true }
    }
  }

  @ViewBuilder private func mainActions(_ dismiss: @escaping () -> Void = {}) -> some View {
    Button(L("新建支线…"), systemImage: "plus") {
      dismiss()
      store.panel = .create(.branch(line))
    }
    Button(L("编辑主线…"), systemImage: "pencil") {
      dismiss()
      store.panel = .create(.editLine(line))
    }
    Button(L("完成主线…"), systemImage: "checkmark.circle") {
      dismiss()
      if store.flushInspector(), let current = store.workspace?.lines.first(where: { $0.id == line.id }) {
        store.panel = .lineArchive(current)
      }
    }
  }

  private func count(_ value: Int) -> some View {
    Text(String(value)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
  }
}

private func disclosure<Rows: View>(_ expanded: Bool, @ViewBuilder rows: () -> Rows) -> some View {
  RevealLayout(progress: expanded ? 1 : 0) {
    VStack(spacing: 1, content: rows).padding(.top, 1)
  }
  .clipped()
  .contentShape(Rectangle())
  .opacity(expanded ? 1 : 0)
  .allowsHitTesting(expanded)
  .accessibilityHidden(!expanded)
  .disabled(!expanded)
}

private struct SidebarRow<Content: View, Actions: View>: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovered = false
  @State private var showing = false
  let count: Int
  let menuLabel: String
  @ViewBuilder let content: Content
  @ViewBuilder let actions: (@escaping () -> Void) -> Actions

  var body: some View {
    let visible = hovered || showing
    HStack(spacing: 0) {
      content
      Button {
        showing.toggle()
      } label: {
        ZStack {
          Text(String(count)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            .opacity(visible ? 0 : 1)
          Image(systemName: "ellipsis").opacity(visible ? 1 : 0)
        }
        .frame(minWidth: 32, minHeight: DaypickStyle.menuRow)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: visible)
      }
      .buttonStyle(MenuRow())
      .accessibilityLabel(menuLabel).accessibilityValue(L("%1$@ 项任务", count)).help(menuLabel)
      .popover(isPresented: $showing, arrowEdge: .trailing) {
        VStack(alignment: .leading, spacing: 0) {
          actions { showing = false }
        }
        .labelStyle(BranchActionLabel())
        .buttonStyle(MenuRow())
        .font(DaypickStyle.body).fontDesign(.rounded)
        .frame(width: 156).padding(DaypickStyle.menuPadding)
        .onExitCommand { showing = false }
      }
    }
    .contentShape(Rectangle())
    .onHover { hovered = $0 }
  }
}

private struct BranchMenu: View {
  @EnvironmentObject private var store: Store
  let repo: String
  let branch: Branch
  let destinations: [Space]
  let dismiss: () -> Void

  var body: some View {
    Button(L("编辑支线…"), systemImage: "pencil") {
      dismiss()
      store.panel = .create(.editBranch(repo, branch))
    }
    if !destinations.isEmpty {
      Menu {
        ForEach(destinations) { target in
          Button(target.displayLineTitle) {
            dismiss()
            store.change(
              "moveBranch", ["repo": repo, "id": branch.id, "target": target.id], undo: L("支线已移动"))
          }
        }
      } label: {
        HStack(spacing: 0) {
          Label(L("移至主线"), systemImage: "arrow.right")
          Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            .padding(.trailing, 9).accessibilityHidden(true)
        }.contentShape(Rectangle())
      }
      .menuStyle(.button).menuIndicator(.hidden)
    }
    BranchActions(repo: repo, branch: branch, dismissMenu: dismiss)
  }
}

private struct BranchActionLabel: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 8) {
      configuration.icon.frame(width: 16)
      configuration.title
      Spacer(minLength: 0)
    }.padding(.horizontal, 10).frame(height: DaypickStyle.menuRow)
  }
}

// Keep rows at their natural size and animate only the visible height.
struct RevealLayout: Layout {
  var progress: CGFloat
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let rows = subviews.first else { return .zero }
    let size = rows.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
    return CGSize(width: size.width, height: size.height * min(max(progress, 0), 1))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: bounds.width, height: nil))
  }
}
