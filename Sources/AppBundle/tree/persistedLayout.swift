import AppKit
import Common

// Persists the window tree to disk, so that it survives AeroSpace restarts and reboots.
//
// - The layout is saved (debounced) every time the tree changes, and once more before termination
// - On startup, saved windows are matched to live windows by window id (AeroSpace restart while apps keep running),
//   then by app bundle id + title, then by app bundle id alone (apps were relaunched, e.g. after a reboot)
// - Apps keep launching for a while after login, that's why the restore stays pending for `restoreGracePeriod`.
//   Saving is paused until the restore is done, so that a half-restored layout doesn't overwrite the saved one
// - Workspaces are keyed by name, which is the Desktop number of the native Space. AeroSpace can't move windows
//   between Spaces, so a window is only restored if it's already on the Space of its saved workspace
// - Windows of Spaces that aren't visible may only show up once their Space is visible. That's why the restore of
//   such workspaces stays pending after `restoreGracePeriod`, until `spaceVisitGracePeriod` after the Space was
//   visible. Meanwhile, the saved layout of these workspaces is preserved on save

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
private let spaceVisitGracePeriod: Duration = .seconds(10)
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
    !isUnitTest && !isSavingFrozen && pendingRestore.map { ContinuousClock.now > $0.deadline } != false && !isScreenLocked()
}

/// Keeps the saved layout of the workspaces whose restore is still pending
@MainActor func captureLayoutToSave(titles: [UInt32: String]) -> SavedLayout {
    var layout = captureLayout(titles: titles)
    if let pendingRestore {
        let waiting = pendingRestore.waitingWorkspaces(now: .now)
        layout.workspaces = layout.workspaces.filter { !waiting.contains($0.name) } +
            pendingRestore.layout.workspaces.filter { waiting.contains($0.name) }
    }
    return layout
}

/// Called at the end of every refresh session
@MainActor func scheduleLayoutSave() {
    guard canSaveLayout else { return }
    let layout = captureLayoutToSave(titles: [:])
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
        writeLayout(captureLayoutToSave(titles: knownTitles))
    }
}

/// Synchronous save with the last known titles. Used right before termination
@MainActor func saveLayoutNow() {
    guard canSaveLayout else { return }
    saveTask?.cancel()
    writeLayout(captureLayoutToSave(titles: knownTitles))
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
    let slots: [SavedWindowSlot]
    /// slot -> live window id
    var assignments: [Int: UInt32] = [:]
    var isFirstApply = true
    /// Workspace name -> when it was first seen visible
    var visibleSince: [String: ContinuousClock.Instant] = [:]

    /// Saved workspaces that still wait for their windows
    @MainActor func waitingWorkspaces(now: ContinuousClock.Instant) -> Set<String> {
        let unassigned = slots.indices.filter { assignments[$0] == nil }.map { slots[$0].workspaceName }.toSet()
        if now <= deadline { return unassigned }
        guard isNativeSpacesMode else { return [] }
        return unassigned.filter { name in
            guard Workspace.existing(byName: name)?.spaceSlot != nil else { return false }
            return visibleSince[name].map { now - $0 < spaceVisitGracePeriod } ?? true
        }
    }
}

struct SavedWindowSlot {
    let window: SavedNode
    let workspaceName: String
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

@MainActor func startLayoutRestore(_ layout: SavedLayout, deadline: ContinuousClock.Instant = .now + restoreGracePeriod) {
    let slots = windowSlots(layout)
    pendingRestore = slots.isEmpty ? nil : PendingRestore(layout: layout, deadline: deadline, slots: slots)
}

@MainActor func layoutRestoreWaitingWorkspaces(now: ContinuousClock.Instant = .now) -> Set<String> {
    pendingRestore?.waitingWorkspaces(now: now) ?? []
}

/// Called on startup and then on every refresh session while the restore is pending
@MainActor func applyPendingLayoutRestore() async {
    guard var restore = pendingRestore else { return }
    defer {
        let now = ContinuousClock.now
        for workspace in Workspace.all where workspace.isVisible && restore.visibleSince[workspace.name] == nil {
            restore.visibleSince[workspace.name] = now
        }
        if restore.waitingWorkspaces(now: now).isEmpty {
            pendingRestore = nil
        } else {
            pendingRestore = restore
        }
    }

    let assignmentsBefore = liveAssignments(restore.assignments)
    restore.assignments = await matchWindows(slots: restore.slots, assignments: assignmentsBefore)
    if restore.assignments == assignmentsBefore && !restore.isFirstApply { return }
    rebuildTrees(restore.layout, restore.assignments)

    if restore.isFirstApply {
        restore.isFirstApply = false
        if isNativeSpacesMode { return } // The focus follows macOS
        let focusedSlot = restore.slots.firstIndex { $0.window.windowId == restore.layout.focusedWindowId }
        if let focusedSlot, let windowId = restore.assignments[focusedSlot], let window = Window.get(byId: windowId) {
            _ = window.focusWindow()
        } else if let name = restore.layout.focusedWorkspace {
            _ = Workspace.get(byName: name).focusWorkspace()
        }
    }
}

@MainActor private var liveTreeWindows: [Window] {
    Workspace.all.flatMap(\.allLeafWindowsRecursive)
        .filter { $0.parent is TilingContainer || $0.parent is FloatingWindowsContainer }
}

/// Drops assignments of windows that are gone
@MainActor private func liveAssignments(_ assignments: [Int: UInt32]) -> [Int: UInt32] {
    let liveIds = Set(liveTreeWindows.map(\.windowId))
    return assignments.filter { liveIds.contains($0.value) }
}

/// Assigns live windows to unassigned slots: by window id, then by app + title, then by app
@MainActor private func matchWindows(slots: [SavedWindowSlot], assignments: [Int: UInt32]) async -> [Int: UInt32] {
    var assignments = assignments
    var unassigned = liveTreeWindows.filter { !assignments.values.contains($0.windowId) }
    func assign(_ isMatch: (SavedNode, Window) -> Bool) {
        for (slot, saved) in slots.enumerated() where assignments[slot] == nil {
            let canMove = { (live: Window) in !isNativeSpacesMode || live.nodeWorkspace?.name == saved.workspaceName }
            if let index = unassigned.firstIndex(where: { canMove($0) && isMatch(saved.window, $0) }) {
                assignments[slot] = unassigned.remove(at: index).windowId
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
    return assignments
}

/// Moves the assigned windows to their saved places. Windows that aren't assigned are left where they are
@MainActor private func rebuildTrees(_ layout: SavedLayout, _ assignments: [Int: UInt32]) {
    let assignedIds = Set(assignments.values)
    var slot = 0
    func nextWindow() -> Window? {
        defer { slot += 1 }
        return assignments[slot].flatMap { Window.get(byId: $0) }
    }
    // Returns number of restored windows in the subtree
    func countAssigned(_ node: SavedNode, from start: Int) -> Int {
        var current = start
        func visit(_ node: SavedNode) -> Int {
            if node.isWindow {
                defer { current += 1 }
                return assignments[current] != nil ? 1 : 0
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
    for saved in layout.workspaces {
        // Native Spaces can't be created by AeroSpace
        guard let workspace = isNativeSpacesMode ? Workspace.existing(byName: saved.name) : Workspace.get(byName: saved.name) else {
            slot += windowCount(saved.root) + saved.floatingWindows.count
            continue
        }
        let root = workspace.rootTilingContainer
        // Don't change the root layout under the feet of windows that aren't being restored
        let hasOtherTiledWindows = root.allLeafWindowsRecursive.contains { !assignedIds.contains($0.windowId) }
        if countAssigned(saved.root, from: slot) > 0 && !hasOtherTiledWindows {
            root.layout = saved.root.layout.flatMap { $0.parseLayout() } ?? root.layout
            root.changeOrientation(saved.root.orientation == "v" ? .v : .h)
        }
        build(saved.root.children ?? [], into: root)
        for _ in saved.floatingWindows {
            _ = nextWindow()?.bindAsFloatingWindow(to: workspace)
        }
    }
}

// MARK: Pinned layout

// A layout snapshot that the user pins explicitly. Unlike the autosaved layout, it doesn't change when windows close.
// Whenever windows from the pinned layout reappear (e.g. an app was quit and reopened), the windows of that app are
// moved back to their pinned places.

private struct PinnedLayout {
    let layout: SavedLayout
    let slots: [SavedWindowSlot]
    var assignments: [Int: UInt32]
    /// Right after AeroSpace startup, live windows are matched to the pinned slots without moving them,
    /// so that the pinned layout doesn't override the restored autosaved layout
    var isPrimed: Bool
}

@MainActor private var pinned: PinnedLayout? = nil

var pinnedLayoutUrl: URL { savedLayoutUrl.deletingLastPathComponent().appending(path: "pinned-layout.json") }

private func windowSlots(_ layout: SavedLayout) -> [SavedWindowSlot] {
    func windows(_ node: SavedNode) -> [SavedNode] {
        node.isWindow ? [node] : (node.children ?? []).flatMap(windows)
    }
    return layout.workspaces.flatMap { workspace in
        (windows(workspace.root) + workspace.floatingWindows).map { SavedWindowSlot(window: $0, workspaceName: workspace.name) }
    }
}

/// Chrome web apps have bundle ids like "com.google.Chrome.app.<id>". They live and die together with Chrome
private func appFamily(_ bundleId: String?) -> String? {
    guard let bundleId else { return nil }
    return bundleId.range(of: ".app.").map { String(bundleId[..<$0.lowerBound]) } ?? bundleId
}

@MainActor func loadPinnedLayout() {
    guard !isUnitTest, let data = try? Data(contentsOf: pinnedLayoutUrl),
          let layout = try? JSONDecoder().decode(SavedLayout.self, from: data) else { return }
    setPinnedLayout(layout, assignments: [:], isPrimed: false)
}

@MainActor private func setPinnedLayout(_ layout: SavedLayout?, assignments: [Int: UInt32], isPrimed: Bool) {
    pinned = layout.map { PinnedLayout(layout: $0, slots: windowSlots($0), assignments: assignments, isPrimed: isPrimed) }
    TrayMenuModel.shared.pinnedLayoutDate = pinned == nil ? nil : (try? pinnedLayoutUrl.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
}

@MainActor func pinCurrentLayout() async {
    var titles: [UInt32: String] = [:]
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) {
        titles[window.windowId] = try? await window.getTitle(.cancellable)
    }
    let layout = captureLayout(titles: titles)
    if !isUnitTest {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: pinnedLayoutUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(layout).write(to: pinnedLayoutUrl, options: .atomic)
        } catch {
            eprint("Failed to save the pinned layout: \(error)")
        }
    }
    let slots = windowSlots(layout)
    let assignments = Dictionary(uniqueKeysWithValues: slots.enumerated().compactMap { slot, saved in saved.window.windowId.map { (slot, $0) } })
    setPinnedLayout(layout, assignments: assignments, isPrimed: true)
}

@MainActor func unpinLayout() {
    if !isUnitTest { try? FileManager.default.removeItem(at: pinnedLayoutUrl) }
    setPinnedLayout(nil, assignments: [:], isPrimed: false)
}

/// Moves every window of the pinned layout back to its pinned place
@MainActor func restorePinnedLayout() async {
    guard var state = pinned else { return }
    state.assignments = await matchWindows(slots: state.slots, assignments: liveAssignments(state.assignments))
    state.isPrimed = true
    pinned = state
    rebuildTrees(state.layout, state.assignments)
}

/// Called on every refresh session. Puts reappeared windows (and the rest of their app's windows) back to the pinned places
@MainActor func applyPinnedLayoutToNewWindows() async {
    guard var state = pinned, pendingRestore.map({ ContinuousClock.now > $0.deadline }) != false else { return }
    defer { pinned = state }
    let assignmentsBefore = liveAssignments(state.assignments)
    state.assignments = await matchWindows(slots: state.slots, assignments: assignmentsBefore)
    if !state.isPrimed {
        state.isPrimed = true
        return
    }
    let newSlots = state.assignments.keys.filter { assignmentsBefore[$0] == nil }
    if newSlots.isEmpty { return }
    let families = Set(newSlots.compactMap { appFamily(state.slots[$0].window.appBundleId) })
    rebuildTrees(state.layout, state.assignments.filter { families.contains(appFamily(state.slots[$0.key].window.appBundleId) ?? "") })
}
