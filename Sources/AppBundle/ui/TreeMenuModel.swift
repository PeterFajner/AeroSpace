import AppKit
import Common

/// Immutable snapshot of a workspace tree that is safe to render in the tray menu
struct WorkspaceTreeViewModel: Hashable, Identifiable {
    let name: String
    let isFocused: Bool
    let isVisible: Bool
    let root: TreeNodeViewModel
    let floatingWindows: [TreeNodeViewModel]
    var id: String { name }
    var isEffectivelyEmpty: Bool { root.children.isEmpty && floatingWindows.isEmpty }
}

struct TreeNodeViewModel: Hashable, Identifiable {
    enum Kind: Hashable {
        case window(windowId: UInt32, appName: String, bundlePath: String?, isFloating: Bool)
        case container(orientation: Orientation, layout: Layout)
        /// Windows that were floated together from a container, see ``FloatGroup``
        case floatGroup(orientation: Orientation, layout: Layout)
    }
    let id: ObjectIdentifier
    let kind: Kind
    let isFocused: Bool
    let children: [TreeNodeViewModel]

    var windowId: UInt32? {
        if case .window(let windowId, _, _, _) = kind { windowId } else { nil }
    }
    var isFloating: Bool {
        switch kind {
            case .window(_, _, _, let isFloating): isFloating
            case .floatGroup: true
            case .container: false
        }
    }
    var isFloatGroup: Bool {
        if case .floatGroup = kind { true } else { false }
    }
    var windowIdsRecursive: [UInt32] {
        (windowId.map { [$0] } ?? []) + children.flatMap(\.windowIdsRecursive)
    }
}

extension Workspace {
    @MainActor func toTreeViewModel(focus: LiveFocus) -> WorkspaceTreeViewModel {
        WorkspaceTreeViewModel(
            name: name,
            isFocused: focus.workspace == self,
            isVisible: isVisible,
            root: rootTilingContainer.toTreeViewModel(focus: focus),
            floatingWindows: floatingTreeViewModels(focus: focus),
        )
    }

    @MainActor private func floatingTreeViewModels(focus: LiveFocus) -> [TreeNodeViewModel] {
        let floating = floatingWindows
        var grouped: Set<UInt32> = []
        let groups: [TreeNodeViewModel] = floatGroups.compactMap { group in
            let windows = group.windowIds.compactMap { id in floating.first { $0.windowId == id } }
            if windows.isEmpty { return nil }
            grouped.formUnion(windows.map(\.windowId))
            return TreeNodeViewModel(
                id: ObjectIdentifier(group),
                kind: .floatGroup(orientation: group.orientation, layout: group.layout),
                isFocused: false,
                children: windows.map { $0.toTreeViewModel(focus: focus) },
            )
        }
        return groups + floating.filter { !grouped.contains($0.windowId) }.map { $0.toTreeViewModel(focus: focus) }
    }
}

extension TreeNode {
    @MainActor fileprivate func toTreeViewModel(focus: LiveFocus) -> TreeNodeViewModel {
        let kind: TreeNodeViewModel.Kind = switch nodeCases {
            case .window(let window):
                .window(
                    windowId: window.windowId,
                    appName: window.app.name ?? "Unknown app",
                    bundlePath: window.app.bundlePath,
                    isFloating: window.parent is FloatingWindowsContainer,
                )
            case .tilingContainer(let container):
                .container(orientation: container.orientation, layout: container.layout)
            case .workspace,
                 .macosMinimizedWindowsContainer,
                 .macosHiddenAppsWindowsContainer,
                 .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer,
                 .floatingWindowsContainer:
                dieT("Unexpected node in the tiling tree: \(self)")
        }
        return TreeNodeViewModel(
            id: ObjectIdentifier(self),
            kind: kind,
            isFocused: focus.windowOrNil == self,
            children: children.map { $0.toTreeViewModel(focus: focus) },
        )
    }
}

@MainActor func refreshTreeWindowTitles() async {
    var titles: [UInt32: String] = [:]
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) {
        if let title = try? await window.getTitle(.cancellable), !title.isEmpty {
            titles[window.windowId] = title
        }
    }
    if TrayMenuModel.shared.windowTitles != titles {
        TrayMenuModel.shared.windowTitles = titles
    }
}

// MARK: Drag and drop

enum TreeDropTarget: Hashable {
    /// Place the dragged node right before/after the `anchor` node, in the anchor's parent
    case before(anchor: ObjectIdentifier)
    case after(anchor: ObjectIdentifier)
    /// Wrap the dragged node and the `anchor` window in a new container (like `join-with`)
    case join(anchor: ObjectIdentifier)
    /// Append the dragged node to the end of the container
    case into(container: ObjectIdentifier)
    /// Append the dragged node to the end of the workspace root container
    case workspace(name: String)
}

@MainActor private func findTilingNode(_ id: ObjectIdentifier) -> TreeNode? {
    func find(_ node: TreeNode) -> TreeNode? {
        if ObjectIdentifier(node) == id { return node }
        for child in node.children {
            if let found = find(child) { return found }
        }
        return nil
    }
    for workspace in Workspace.all {
        if let found = find(workspace.rootTilingContainer) { return found }
        if let found = workspace.floatingWindows.first(where: { ObjectIdentifier($0) == id }) { return found }
    }
    return nil
}

/// Returns false if the drop is not possible (e.g. dropping a container into itself)
@MainActor func canPerformTreeDrop(dragged draggedId: ObjectIdentifier, target: TreeDropTarget) -> Bool {
    guard let dragged = findTilingNode(draggedId), (dragged as? TilingContainer)?.isRootContainer != true else { return false }
    let anchor: TreeNode? = switch target {
        case .before(let id), .after(let id), .join(let id), .into(let id): findTilingNode(id)
        case .workspace(let name): Workspace.all.first(where: { $0.name == name })?.rootTilingContainer
    }
    guard let anchor else { return false }
    // Can't drop a node onto itself or into its own subtree
    if anchor.parentsWithSelf.contains(where: { $0 === dragged }) { return false }
    // Floating windows aren't part of the tree, so they can't be anchors
    if anchor.parent is FloatingWindowsContainer { return false }
    // AeroSpace can't move windows between native Spaces
    if isNativeSpacesMode && anchor.nodeWorkspace != dragged.nodeWorkspace { return false }
    switch target {
        case .before, .after:
            return anchor.parent is TilingContainer
        case .join:
            return anchor is Window && anchor.parent is TilingContainer
        case .into, .workspace:
            return anchor is TilingContainer
    }
}

@MainActor func performTreeDrop(dragged draggedId: ObjectIdentifier, target: TreeDropTarget) {
    guard canPerformTreeDrop(dragged: draggedId, target: target), let dragged = findTilingNode(draggedId) else { return }
    switch target {
        case .before(let anchorId), .after(let anchorId):
            guard let anchor = findTilingNode(anchorId) else { return }
            dragged.unbindFromParent()
            guard let parent = anchor.parent, let anchorIndex = anchor.ownIndex else { return }
            let index = if case .after = target { anchorIndex + 1 } else { anchorIndex }
            dragged.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: index)
        case .join(let anchorId):
            guard let anchor = findTilingNode(anchorId) else { return }
            dragged.unbindFromParent()
            guard let anchorParent = anchor.parent as? TilingContainer else { return }
            let anchorBinding = anchor.unbindFromParent()
            let newParent = TilingContainer(
                parent: anchorBinding.parent,
                adaptiveWeight: anchorBinding.adaptiveWeight,
                anchorParent.orientation.opposite,
                .tiles,
                index: anchorBinding.index,
            )
            anchor.bind(to: newParent, adaptiveWeight: WEIGHT_AUTO, index: 0)
            dragged.bind(to: newParent, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        case .into(let containerId):
            guard let container = findTilingNode(containerId) as? TilingContainer else { return }
            dragged.bind(to: container, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        case .workspace(let name):
            guard let workspace = Workspace.all.first(where: { $0.name == name }) else { return }
            dragged.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
    }
}

@MainActor func setTreeContainerLayout(_ id: ObjectIdentifier, layout: Layout, orientation: Orientation) {
    guard let container = findTilingNode(id) as? TilingContainer else { return }
    container.layout = layout
    container.changeOrientation(orientation)
}

// MARK: Floating

/// Windows that were floated together from a container. Remembered, so that the group can be tiled back
/// into the same kind of container, at the same place
@MainActor final class FloatGroup {
    let orientation: Orientation
    let layout: Layout
    let windowIds: [UInt32]
    /// nil if the group was the workspace root container
    weak var parent: TilingContainer?
    let index: Int
    let weight: CGFloat

    init(orientation: Orientation, layout: Layout, windowIds: [UInt32], parent: TilingContainer?, index: Int, weight: CGFloat) {
        self.orientation = orientation
        self.layout = layout
        self.windowIds = windowIds
        self.parent = parent
        self.index = index
        self.weight = weight
    }
}

@MainActor private var floatGroups: [FloatGroup] = []

@MainActor private func forgetFloatGroup(of windowId: UInt32) {
    floatGroups.removeAll { $0.windowIds.contains(windowId) }
}

/// Floats every window of the container (or of the whole workspace, if it's the root container)
@MainActor func floatTreeContainer(_ id: ObjectIdentifier) {
    guard let container = findTilingNode(id) as? TilingContainer, let workspace = container.nodeWorkspace else { return }
    let windows = container.allLeafWindowsRecursive
    if windows.isEmpty { return }
    windows.forEach { forgetFloatGroup(of: $0.windowId) }
    let parent = container.isRootContainer ? nil : container.parent as? TilingContainer
    floatGroups.append(FloatGroup(
        orientation: container.orientation,
        layout: container.layout,
        windowIds: windows.map(\.windowId),
        parent: parent,
        index: container.ownIndex ?? 0,
        weight: parent.map { container.getWeight($0.orientation) } ?? WEIGHT_AUTO,
    ))
    // Windows keep their current frames, they just stop being tiled
    for window in windows {
        _ = window.bindAsFloatingWindow(to: workspace)
    }
}

/// Tiles the group back into a container. `layout`/`orientation` override the remembered ones
@MainActor func tileTreeFloatGroup(_ id: ObjectIdentifier, layout: Layout? = nil, orientation: Orientation? = nil) async {
    guard let group = floatGroups.first(where: { ObjectIdentifier($0) == id }) else { return }
    floatGroups.removeAll { $0 === group }
    let windows = group.windowIds.compactMap { Window.get(byId: $0) }.filter { $0.parent is FloatingWindowsContainer }
    guard let workspace = windows.first?.nodeWorkspace else { return }
    for window in windows {
        window.lastFloatingSize = (try? await window.getAxSize(.cancellable)) ?? window.lastFloatingSize
    }
    let root = workspace.rootTilingContainer
    let target: TilingContainer
    if let parent = group.parent, parent.isBound, parent.nodeWorkspace == workspace {
        target = TilingContainer(
            parent: parent,
            adaptiveWeight: group.weight,
            orientation ?? group.orientation,
            layout ?? group.layout,
            index: min(group.index, parent.children.count),
        )
    } else if group.parent == nil && root.children.isEmpty {
        // The whole workspace was floated, and nothing was tiled since then
        root.layout = layout ?? group.layout
        root.changeOrientation(orientation ?? group.orientation)
        target = root
    } else {
        target = TilingContainer(parent: root, adaptiveWeight: WEIGHT_AUTO, orientation ?? group.orientation, layout ?? group.layout, index: INDEX_BIND_LAST)
    }
    for window in windows {
        window.bind(to: target, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
    }
}

/// Floats all tiled windows of the workspace, or tiles everything back if the workspace is already fully floating
@MainActor func toggleTreeWorkspaceFloating(_ name: String) async {
    guard let workspace = Workspace.all.first(where: { $0.name == name }) else { return }
    if !workspace.rootTilingContainer.children.isEmpty {
        floatTreeContainer(ObjectIdentifier(workspace.rootTilingContainer))
        return
    }
    let groups = floatGroups.filter { group in group.windowIds.contains { id in workspace.floatingWindows.contains { $0.windowId == id } } }
    for group in groups {
        await tileTreeFloatGroup(ObjectIdentifier(group))
    }
    for window in workspace.floatingWindows {
        await toggleTreeWindowFloating(window.windowId)
    }
}

/// Same as `layout floating tiling` for the given window
@MainActor func toggleTreeWindowFloating(_ windowId: UInt32) async {
    guard let window = Window.get(byId: windowId), let workspace = window.nodeWorkspace else { return }
    forgetFloatGroup(of: windowId)
    switch window.parent {
        case is FloatingWindowsContainer:
            window.lastFloatingSize = (try? await window.getAxSize(.cancellable)) ?? window.lastFloatingSize
            try? await window.relayoutWindow(on: workspace, .cancellable, forceTile: true)
        case is TilingContainer:
            _ = window.bindAsFloatingWindow(to: workspace)
            if let size = window.lastFloatingSize { window.setAxFrame(nil, size) }
        default:
            break
    }
}

/// Must be called before a floating window is dropped into the tree
@MainActor func prepareTreeDropOfFloatingWindow(_ id: ObjectIdentifier) async {
    guard let window = findTilingNode(id) as? Window, window.parent is FloatingWindowsContainer else { return }
    forgetFloatGroup(of: window.windowId)
    window.lastFloatingSize = (try? await window.getAxSize(.cancellable)) ?? window.lastFloatingSize
}

@MainActor func focusTreeWorkspace(_ name: String) {
    if isNativeSpacesMode {
        if let workspace = Workspace.existing(byName: name) { _ = switchToNativeSpace(workspace) }
    } else {
        _ = Workspace.get(byName: name).focusWorkspace()
    }
}

@MainActor func focusTreeWindow(_ windowId: UInt32) {
    _ = Window.get(byId: windowId)?.focusWindow()
}
