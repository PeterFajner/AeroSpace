import AppKit
import Common

// Persists the window tree to disk, so that it survives AeroSpace restarts and reboots.
//
// - The layout is saved (debounced) every time the tree changes, and once more before termination
// - On startup, saved windows are matched to live windows by window id (AeroSpace restart while apps keep running),
//   then by app bundle id + title, then by app bundle id alone (apps were relaunched, e.g. after a reboot)
// - Apps keep launching for a while after login, that's why the restore stays pending for `restoreGracePeriod`.
//   Saving is paused until the restore is done, so that a half-restored layout doesn't overwrite the saved one

struct SavedLayout: Codable, Equatable {
    var version: Int = 1
    var focusedWorkspace: String?
    var focusedWindowId: UInt32?
    var workspaces: [SavedWorkspace]
}

struct SavedWorkspace: Codable, Equatable {
    var name: String
    var root: SavedNode
    var floatingWindows: [SavedNode]
}

/// Either a window (`windowId != nil`) or a tiling container
struct SavedNode: Codable, Equatable {
    var weight: Double
    // Window
    var windowId: UInt32? = nil
    var appBundleId: String? = nil
    var appName: String? = nil
    var title: String? = nil
    // Container
    var orientation: String? = nil
    var layout: String? = nil
    var children: [SavedNode]? = nil

    var isWindow: Bool { windowId != nil }
}

private let restoreGracePeriod: Duration = .seconds(120)
private let saveDebounce: Duration = .seconds(2)

var savedLayoutUrl: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.orDie()
        .appending(path: "AeroSpace/layout.json")
}

// MARK: Save

@MainActor private var lastScheduledLayout: SavedLayout? = nil
@MainActor private var saveTask: Task<(), any Error>? = nil
@MainActor private var knownTitles: [UInt32: String] = [:]
/// Set when macOS is about to log out / shut down. Apps start closing their windows, which must not be persisted
@MainActor private var isSavingFrozen = false

@MainActor func initLayoutPersistence() {
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
            saveLayoutNow()
            isSavingFrozen = true
        }
    }
}

@MainActor private var canSaveLayout: Bool {
    !isUnitTest && !isSavingFrozen && pendingRestore == nil && !isScreenLocked()
}

/// Called at the end of every refresh session
@MainActor func scheduleLayoutSave() {
    guard canSaveLayout else { return }
    let layout = captureLayout(titles: [:])
    if layout == lastScheduledLayout { return }
    lastScheduledLayout = layout
    saveTask?.cancel()
    saveTask = Task.startUnstructured { @MainActor in
        try await Task.sleep(for: saveDebounce)
        for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) {
            if let title = try? await window.getTitle(.cancellable), !title.isEmpty {
                knownTitles[window.windowId] = title
            }
        }
        try checkCancellation()
        guard canSaveLayout else { return }
        writeLayout(captureLayout(titles: knownTitles))
    }
}

/// Synchronous save with the last known titles. Used right before termination
@MainActor func saveLayoutNow() {
    guard canSaveLayout else { return }
    saveTask?.cancel()
    writeLayout(captureLayout(titles: knownTitles))
}

@MainActor private func writeLayout(_ layout: SavedLayout) {
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: savedLayoutUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(layout).write(to: savedLayoutUrl, options: .atomic)
    } catch {
        eprint("Failed to save the layout: \(error)")
    }
}

@MainActor func captureLayout(titles: [UInt32: String]) -> SavedLayout {
    func save(_ node: TreeNode, weight: CGFloat) -> SavedNode {
        switch node.tilingTreeNodeCasesOrDie() {
            case .window(let window):
                return SavedNode(
                    weight: weight,
                    windowId: window.windowId,
                    appBundleId: window.app.rawAppBundleId,
                    appName: window.app.name,
                    title: titles[window.windowId],
                )
            case .tilingContainer(let container):
                return SavedNode(
                    weight: weight,
                    orientation: container.orientation == .h ? "h" : "v",
                    layout: container.layout.rawValue,
                    children: container.children.map { save($0, weight: $0.getWeight(container.orientation)) },
                )
        }
    }
    return SavedLayout(
        focusedWorkspace: focus.workspace.name,
        focusedWindowId: focus.windowOrNil?.windowId,
        workspaces: Workspace.all
            .filter { !$0.isEffectivelyEmpty }
            .map { workspace in
                SavedWorkspace(
                    name: workspace.name,
                    root: save(workspace.rootTilingContainer, weight: 1),
                    floatingWindows: workspace.floatingWindows.map { save($0, weight: 1) },
                )
            },
    )
}

private func isScreenLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return session["CGSSessionScreenIsLocked"] as? Bool == true
}

// MARK: Restore

private struct PendingRestore {
    let layout: SavedLayout
    let deadline: ContinuousClock.Instant
    /// Flat list of saved windows in DFS order. Index in this array is the "slot"
    let slots: [SavedNode]
    /// slot -> live window id
    var assignments: [Int: UInt32] = [:]
    var isFirstApply = true
}

@MainActor private var pendingRestore: PendingRestore? = nil

/// Returns true if there is a saved layout to restore
@MainActor func loadSavedLayoutForRestore() -> Bool {
    guard !isUnitTest, let data = try? Data(contentsOf: savedLayoutUrl) else { return false }
    guard let layout = try? JSONDecoder().decode(SavedLayout.self, from: data) else {
        eprint("Can't parse saved layout \(savedLayoutUrl.path)")
        return false
    }
    startLayoutRestore(layout)
    return pendingRestore != nil
}

@MainActor func startLayoutRestore(_ layout: SavedLayout) {
    func windows(_ node: SavedNode) -> [SavedNode] {
        node.isWindow ? [node] : (node.children ?? []).flatMap(windows)
    }
    let slots = layout.workspaces.flatMap { windows($0.root) + $0.floatingWindows }
    pendingRestore = slots.isEmpty ? nil : PendingRestore(layout: layout, deadline: .now + restoreGracePeriod, slots: slots)
}

/// Called on startup and then on every refresh session while the restore is pending
@MainActor func applyPendingLayoutRestore() async {
    guard var restore = pendingRestore else { return }
    defer {
        if restore.assignments.count == restore.slots.count || ContinuousClock.now > restore.deadline {
            pendingRestore = nil
        } else {
            pendingRestore = restore
        }
    }

    let liveWindows = Workspace.all.flatMap(\.allLeafWindowsRecursive)
        .filter { $0.parent is TilingContainer || $0.parent is FloatingWindowsContainer }
    let liveIds = Set(liveWindows.map(\.windowId))
    restore.assignments = restore.assignments.filter { liveIds.contains($0.value) }
    let assignmentsBefore = restore.assignments

    var unassigned = liveWindows.filter { !restore.assignments.values.contains($0.windowId) }
    func assign(_ isMatch: (SavedNode, Window) -> Bool) {
        for (slot, saved) in restore.slots.enumerated() where restore.assignments[slot] == nil {
            if let index = unassigned.firstIndex(where: { isMatch(saved, $0) }) {
                restore.assignments[slot] = unassigned.remove(at: index).windowId
            }
        }
    }
    assign { saved, live in saved.windowId == live.windowId && saved.appBundleId == live.app.rawAppBundleId }
    var liveTitles: [UInt32: String] = [:]
    for window in unassigned {
        liveTitles[window.windowId] = try? await window.getTitle(.cancellable)
    }
    assign { saved, live in saved.appBundleId != nil && saved.appBundleId == live.app.rawAppBundleId && saved.title != nil && saved.title == liveTitles[live.windowId] }
    assign { saved, live in saved.appBundleId != nil && saved.appBundleId == live.app.rawAppBundleId }

    if restore.assignments == assignmentsBefore && !restore.isFirstApply { return }
    rebuildTrees(restore)

    if restore.isFirstApply {
        restore.isFirstApply = false
        let focusedSlot = restore.slots.firstIndex { $0.windowId == restore.layout.focusedWindowId }
        if let focusedSlot, let windowId = restore.assignments[focusedSlot], let window = Window.get(byId: windowId) {
            _ = window.focusWindow()
        } else if let name = restore.layout.focusedWorkspace {
            _ = Workspace.get(byName: name).focusWorkspace()
        }
    }
}

@MainActor private func rebuildTrees(_ restore: PendingRestore) {
    var slot = 0
    func nextWindow() -> Window? {
        defer { slot += 1 }
        return restore.assignments[slot].flatMap { Window.get(byId: $0) }
    }
    /// Returns number of restored windows in the subtree
    func countAssigned(_ node: SavedNode, from start: Int) -> Int {
        var current = start
        func visit(_ node: SavedNode) -> Int {
            if node.isWindow {
                defer { current += 1 }
                return restore.assignments[current] != nil ? 1 : 0
            }
            return (node.children ?? []).reduce(0) { $0 + visit($1) }
        }
        return visit(node)
    }
    func windowCount(_ node: SavedNode) -> Int {
        node.isWindow ? 1 : (node.children ?? []).reduce(0) { $0 + windowCount($1) }
    }
    func build(_ children: [SavedNode], into parent: TilingContainer) {
        var index = 0
        for child in children {
            if child.isWindow {
                if let window = nextWindow() {
                    window.bind(to: parent, adaptiveWeight: child.weight, index: index)
                    index += 1
                }
            } else if countAssigned(child, from: slot) > 0 {
                let container = TilingContainer(
                    parent: parent,
                    adaptiveWeight: child.weight,
                    child.orientation == "v" ? .v : .h,
                    child.layout.flatMap { $0.parseLayout() } ?? .tiles,
                    index: index,
                )
                index += 1
                build(child.children ?? [], into: container)
            } else {
                slot += windowCount(child)
            }
        }
    }
    for saved in restore.layout.workspaces {
        let workspace = Workspace.get(byName: saved.name)
        let root = workspace.rootTilingContainer
        if countAssigned(saved.root, from: slot) > 0 {
            root.layout = saved.root.layout.flatMap { $0.parseLayout() } ?? root.layout
            root.changeOrientation(saved.root.orientation == "v" ? .v : .h)
        }
        build(saved.root.children ?? [], into: root)
        for _ in saved.floatingWindows {
            _ = nextWindow()?.bindAsFloatingWindow(to: workspace)
        }
    }
}
