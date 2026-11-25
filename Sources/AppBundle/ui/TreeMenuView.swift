import AppKit
import Common
import SwiftUI

private let treeCoordinateSpace = "aerospaceTree"
private let indentWidth: CGFloat = 14

/// Workspaces and their window trees. Rows can be dragged to rearrange the tree:
/// - drop on the top/bottom edge of a row to place the node before/after it
/// - drop in the middle of a window to join both windows into a new container (like `join-with`)
/// - drop in the middle of a container, or on a workspace, to move the node into it
@MainActor
struct TreeMenuView: View {
    @EnvironmentObject var viewModel: TrayMenuModel
    let token: RunSessionGuard

    @State private var rowFrames: [TreeRowId: CGRect] = [:]
    @State private var dragged: ObjectIdentifier? = nil
    @State private var dragLocation: CGPoint = .zero
    @State private var dropTarget: TreeDropTarget? = nil

    var body: some View {
        let rows = viewModel.workspaceTrees.flatMap(flattenWorkspace)
        VStack(alignment: .leading, spacing: 1) {
            ForEach(rows) { row in
                rowView(row)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(
                            key: TreeRowFramesKey.self,
                            value: [row.id: proxy.frame(in: .named(treeCoordinateSpace))],
                        )
                    })
            }
            if dragged != nil {
                Text(dropTarget.map(describe) ?? "Drop on a window, container or workspace")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
            }
        }
        .coordinateSpace(name: treeCoordinateSpace)
        .onPreferenceChange(TreeRowFramesKey.self) { rowFrames = $0 }
        .overlay(alignment: .topLeading) { dragGhost }
        .task(id: rows.compactMap(\.node?.windowId)) { await refreshTreeWindowTitles() }
    }

    // MARK: Rows

    @ViewBuilder
    private func rowView(_ row: TreeRow) -> some View {
        switch row.content {
            case .workspace(let workspace): workspaceRow(workspace, rowId: row.id)
            case .node(let node, let depth): nodeRow(node, depth: depth, rowId: row.id)
        }
    }

    private func workspaceRow(_ workspace: WorkspaceTreeViewModel, rowId: TreeRowId) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .opacity(workspace.isFocused ? 1 : 0)
                .frame(width: 12)
            Text(workspace.name)
                .font(.system(.body, design: .monospaced).weight(.semibold))
            if workspace.isVisible && !workspace.isFocused {
                Text("visible").font(.caption).foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 8)
            if !workspace.isEffectivelyEmpty, case .container(let orientation, let layout) = workspace.root.kind {
                let isFloating = workspace.root.children.isEmpty
                layoutMenu(
                    current: isFloating ? nil : (orientation, layout),
                    isFloating: isFloating,
                    select: { layout, orientation in run { setTreeContainerLayout(workspace.root.id, layout: layout, orientation: orientation) } },
                    toggleFloating: { run { await toggleTreeWorkspaceFloating(workspace.name) } },
                )
            }
        }
        .modifier(TreeRowChrome(
            isHighlighted: false,
            isDropTarget: dropTarget == .workspace(name: workspace.name),
            dropEdge: nil,
            isDragged: false,
        ))
        .onTapGesture {
            run { _ = Workspace.get(byName: workspace.name).focusWorkspace() }
        }
        .padding(.top, 4)
    }

    private func nodeRow(_ node: TreeNodeViewModel, depth: Int, rowId: TreeRowId) -> some View {
        HStack(spacing: 6) {
            indentGuides(depth)
            switch node.kind {
                case .window(let windowId, let appName, let bundlePath, let isFloating):
                    appIcon(bundlePath)
                    Text(appName).lineLimit(1).layoutPriority(1)
                    if let title = viewModel.windowTitles[windowId], title != appName {
                        Text(title).lineLimit(1).truncationMode(.tail).foregroundStyle(Color.secondary)
                    }
                    Spacer(minLength: 8)
                    if isFloating && !isInFloatGroup(node) {
                        Text("floating").font(.caption).foregroundStyle(Color.secondary)
                    }
                    Button {
                        run { await toggleTreeWindowFloating(windowId) }
                    } label: {
                        Image(systemName: isFloating ? "rectangle.split.2x1" : "macwindow.on.rectangle")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.secondary)
                    .help(isFloating ? "Tile window" : "Float window")
                case .container(let orientation, let layout):
                    Image(systemName: layoutSymbol(orientation, layout))
                        .frame(width: 16)
                    Text(layoutTitle(orientation, layout)).foregroundStyle(Color.secondary)
                    Spacer(minLength: 8)
                    layoutMenu(
                        current: (orientation, layout),
                        isFloating: false,
                        select: { layout, orientation in run { setTreeContainerLayout(node.id, layout: layout, orientation: orientation) } },
                        toggleFloating: { run { floatTreeContainer(node.id) } },
                    )
                case .floatGroup(let orientation, let layout):
                    Image(systemName: "macwindow.on.rectangle")
                        .frame(width: 16)
                    Text("Floating · " + layoutTitle(orientation, layout).lowercased()).foregroundStyle(Color.secondary)
                    Spacer(minLength: 8)
                    layoutMenu(
                        current: nil,
                        isFloating: true,
                        select: { layout, orientation in run { await tileTreeFloatGroup(node.id, layout: layout, orientation: orientation) } },
                        toggleFloating: { run { await tileTreeFloatGroup(node.id) } },
                    )
            }
        }
        .modifier(TreeRowChrome(
            isHighlighted: node.isFocused,
            isDropTarget: dropTarget == .join(anchor: node.id) || dropTarget == .into(container: node.id),
            dropEdge: dropTarget == .before(anchor: node.id) ? .top : dropTarget == .after(anchor: node.id) ? .bottom : nil,
            isDragged: dragged == node.id,
        ))
        .onTapGesture {
            switch node.kind {
                case .window(let windowId, _, _, _):
                    run { focusTreeWindow(windowId) }
                case .container(let orientation, let layout):
                    run { setTreeContainerLayout(node.id, layout: layout, orientation: orientation.opposite) }
                case .floatGroup:
                    break
            }
        }
        .gesture(dragGesture(node.id), including: node.isFloatGroup ? .none : .all)
    }

    private func indentGuides(_ depth: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(0 ..< depth, id: \.self) { _ in
                Rectangle()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 1)
                    .padding(.leading, 5)
                    .padding(.trailing, indentWidth - 6)
            }
        }
        .padding(.leading, 12)
    }

    private func appIcon(_ bundlePath: String?) -> some View {
        Group {
            if let bundlePath {
                Image(nsImage: NSWorkspace.shared.icon(forFile: bundlePath)).resizable()
            } else {
                Image(systemName: "macwindow").resizable()
            }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: 16, height: 16)
    }

    private func layoutMenu(
        current: (Orientation, Layout)?,
        isFloating: Bool,
        select: @escaping (Layout, Orientation) -> Void,
        toggleFloating: @escaping () -> Void,
    ) -> some View {
        Menu {
            ForEach(allLayouts, id: \.title) { option in
                Button {
                    select(option.layout, option.orientation)
                } label: {
                    Toggle(isOn: .constant(current.map { $0 == option.orientation && $1 == option.layout } == true)) {
                        Label(option.title, systemImage: layoutSymbol(option.orientation, option.layout))
                    }
                }
            }
            Divider()
            Button(action: toggleFloating) {
                Toggle(isOn: .constant(isFloating)) {
                    Label("Floating", systemImage: "macwindow.on.rectangle")
                }
            }
        } label: {
            Image(systemName: current.map { layoutSymbol($0, $1) } ?? "macwindow.on.rectangle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change container layout")
    }

    @ViewBuilder
    private var dragGhost: some View {
        if let dragged, let row = viewModel.workspaceTrees.flatMap(flattenWorkspace).first(where: { $0.node?.id == dragged }), let node = row.node {
            Text(describe(node))
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.6)))
                .fixedSize()
                .offset(x: dragLocation.x + 12, y: dragLocation.y - 10)
                .allowsHitTesting(false)
        }
    }

    // MARK: Drag and drop

    private func dragGesture(_ id: ObjectIdentifier) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(treeCoordinateSpace))
            .onChanged { value in
                dragged = id
                dragLocation = value.location
                dropTarget = resolveDropTarget(dragged: id, at: value.location)
            }
            .onEnded { value in
                let target = resolveDropTarget(dragged: id, at: value.location)
                dragged = nil
                dropTarget = nil
                if let target {
                    run {
                        await prepareTreeDropOfFloatingWindow(id)
                        performTreeDrop(dragged: id, target: target)
                    }
                }
            }
    }

    private func resolveDropTarget(dragged: ObjectIdentifier, at location: CGPoint) -> TreeDropTarget? {
        guard let (rowId, frame) = rowFrames.first(where: { $0.value.minY <= location.y && location.y < $0.value.maxY }) else { return nil }
        let fraction = (location.y - frame.minY) / max(frame.height, 1)
        let target: TreeDropTarget? = switch rowId {
            case .workspace(let name):
                .workspace(name: name)
            case .node(_, isWindow: _, isFloating: true):
                nil
            case .node(let id, let isWindow, isFloating: false):
                switch fraction {
                    case ..<0.3: .before(anchor: id)
                    case 0.7...: .after(anchor: id)
                    default: isWindow ? .join(anchor: id) : .into(container: id)
                }
        }
        guard let target, canPerformTreeDrop(dragged: dragged, target: target) else { return nil }
        return target
    }

    private func describe(_ target: TreeDropTarget) -> String {
        let nodes = Dictionary(
            viewModel.workspaceTrees.flatMap(flattenWorkspace).compactMap(\.node).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        func name(_ id: ObjectIdentifier) -> String { nodes[id].map(describe) ?? "?" }
        return switch target {
            case .before(let id): "Place before \(name(id))"
            case .after(let id): "Place after \(name(id))"
            case .join(let id): "Join with \(name(id)) in a new container"
            case .into(let id): "Move into \(name(id))"
            case .workspace(let workspace): "Move to workspace \(workspace)"
        }
    }

    private func describe(_ node: TreeNodeViewModel) -> String {
        switch node.kind {
            case .window(_, let appName, _, _): appName
            case .container(let orientation, let layout): layoutTitle(orientation, layout).lowercased() + " container"
            case .floatGroup: "floating group"
        }
    }

    private func isInFloatGroup(_ node: TreeNodeViewModel) -> Bool {
        viewModel.workspaceTrees.contains { $0.floatingWindows.contains { group in group.isFloatGroup && group.children.contains(node) } }
    }

    private func run(_ body: @escaping @MainActor () async -> Void) {
        let token = token
        Task.startUnstructured {
            try await runLightSession(.menuBarButton, token) { await body() }
        }
    }
}

// MARK: Row model

private enum TreeRowId: Hashable {
    case workspace(String)
    case node(ObjectIdentifier, isWindow: Bool, isFloating: Bool)
}

private struct TreeRow: Identifiable {
    enum Content {
        case workspace(WorkspaceTreeViewModel)
        case node(TreeNodeViewModel, depth: Int)
    }
    let content: Content

    var id: TreeRowId {
        switch content {
            case .workspace(let workspace): .workspace(workspace.name)
            case .node(let node, _): .node(node.id, isWindow: node.windowId != nil, isFloating: node.isFloating)
        }
    }
    var node: TreeNodeViewModel? {
        if case .node(let node, _) = content { node } else { nil }
    }
}

private func flattenWorkspace(_ workspace: WorkspaceTreeViewModel) -> [TreeRow] {
    func flatten(_ node: TreeNodeViewModel, depth: Int) -> [TreeRow] {
        [TreeRow(content: .node(node, depth: depth))] + node.children.flatMap { flatten($0, depth: depth + 1) }
    }
    // The root container is represented by the workspace row
    return [TreeRow(content: .workspace(workspace))] +
        workspace.root.children.flatMap { flatten($0, depth: 0) } +
        workspace.floatingWindows.flatMap { flatten($0, depth: 0) }
}

private struct TreeRowFramesKey: PreferenceKey {
    static let defaultValue: [TreeRowId: CGRect] = [:]
    static func reduce(value: inout [TreeRowId: CGRect], nextValue: () -> [TreeRowId: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: Styling

private struct TreeRowChrome: ViewModifier {
    let isHighlighted: Bool
    let isDropTarget: Bool
    let dropEdge: VerticalEdge?
    let isDragged: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isHighlighted ? Color.accentColor.opacity(0.25) : isHovered ? Color.primary.opacity(0.08) : Color.clear),
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .opacity(isDropTarget ? 1 : 0),
            )
            .overlay(alignment: dropEdge == .top ? .top : .bottom) {
                if dropEdge != nil {
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
            }
            .opacity(isDragged ? 0.4 : 1)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

private struct LayoutOption {
    let layout: Layout
    let orientation: Orientation
    var title: String { layoutTitle(orientation, layout) }
}

private let allLayouts: [LayoutOption] = [
    LayoutOption(layout: .tiles, orientation: .h),
    LayoutOption(layout: .tiles, orientation: .v),
    LayoutOption(layout: .accordion, orientation: .h),
    LayoutOption(layout: .accordion, orientation: .v),
]

private func layoutTitle(_ orientation: Orientation, _ layout: Layout) -> String {
    switch (orientation, layout) {
        case (.h, .tiles): "Horizontal tiles"
        case (.v, .tiles): "Vertical tiles"
        case (.h, .accordion): "Horizontal accordion"
        case (.v, .accordion): "Vertical accordion"
    }
}

private func layoutSymbol(_ orientation: Orientation, _ layout: Layout) -> String {
    switch (orientation, layout) {
        case (.h, .tiles): "rectangle.split.3x1"
        case (.v, .tiles): "rectangle.split.1x2"
        case (.h, .accordion): "square.stack.3d.forward.dottedline"
        case (.v, .accordion): "square.stack.3d.up"
    }
}
