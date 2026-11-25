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
    }
    let id: ObjectIdentifier
    let kind: Kind
    let isFocused: Bool
    let children: [TreeNodeViewModel]

    var windowId: UInt32? {
        if case .window(let windowId, _, _, _) = kind { windowId } else { nil }
    }
    var isFloatingWindow: Bool {
        if case .window(_, _, _, let isFloating) = kind { isFloating } else { false }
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
            floatingWindows: floatingWindows.map { $0.toTreeViewModel(focus: focus) },
        )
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

@MainActor func focusTreeWindow(_ windowId: UInt32) {
    _ = Window.get(byId: windowId)?.focusWindow()
}
