import AppKit
import Common

// Keeps Workspaces in sync with native macOS Spaces. See NativeSpaces.swift

@MainActor private var lastActiveSpaceId: UInt64? = nil
/// Windows that AeroSpace has just moved to another monitor. macOS moves them to the Space of that monitor only
/// once their frame is changed, so their Space must not be trusted for a while
@MainActor private var windowIdToSpaceGraceDeadline: [UInt32: ContinuousClock.Instant] = [:]
private let spaceGracePeriod: Duration = .seconds(2)

@MainActor func resetNativeSpacesStateForTests() {
    lastActiveSpaceId = nil
    windowIdToSpaceGraceDeadline = [:]
}

/// Called in every refresh session
@MainActor func syncNativeSpaces() async {
    guard isNativeSpacesMode, let snapshot = nativeSpacesApi.snapshot() else { return }
    bindWorkspacesToSpaces(snapshot)
    showCurrentSpaces(snapshot)
    await moveWindowsToTheirSpaces(snapshot)
}

extension Workspace {
    @MainActor static func existing(byName name: String) -> Workspace? {
        all.first { $0.name == name }
    }

    @MainActor fileprivate static func existing(bySlot slot: SpaceSlot) -> Workspace? {
        all.first { $0.spaceSlot == slot }
    }
}

@MainActor private func bindWorkspacesToSpaces(_ snapshot: NativeSpacesSnapshot) {
    let slots = snapshot.entries.map(\.slot).toSet()
    let activeWorkspace = snapshot.activeSpaceId
        .flatMap { snapshot.entries(spaceId: $0).first }
        .flatMap { Workspace.existing(bySlot: $0.slot) }
    // The Space was removed. macOS moves its windows to another Space, they will follow it
    for workspace in Workspace.all where workspace.spaceSlot.map({ !slots.contains($0) }) == true {
        workspace.spaceSlot = nil
        if let activeWorkspace {
            for window in workspace.allLeafWindowsRecursive {
                moveWindow(window, to: activeWorkspace)
            }
        }
    }

    var renames: [Workspace: String] = [:]
    for entry in snapshot.entries {
        let workspace: Workspace = if let existing = Workspace.existing(bySlot: entry.slot) {
            existing
        } else if let holder = Workspace.existing(byName: entry.name), holder.spaceSlot == nil {
            holder // E.g. the stub workspace created on startup
        } else if Workspace.existing(byName: entry.name) == nil {
            Workspace.get(byName: entry.name)
        } else {
            // The name is held by another Space that is going to be renamed
            Workspace.get(byName: "\(entry.name)~space\(entry.slot.spaceId)")
        }
        workspace.spaceSlot = entry.slot
        workspace.assignedMonitorPoint = entry.monitorPoint
        renames[workspace] = entry.name
    }
    Workspace.rename(renames)
}

@MainActor private func showCurrentSpaces(_ snapshot: NativeSpacesSnapshot) {
    let monitors = monitors
    for entry in snapshot.visibleEntries {
        guard let workspace = Workspace.existing(bySlot: entry.slot),
              let monitor = monitors.first(where: { $0.rect.topLeftCorner == entry.monitorPoint }) else { continue }
        if monitor.activeWorkspace != workspace {
            _ = monitor.setActiveWorkspace(workspace)
        }
    }
    // Only follow the change of the active Space. Otherwise, focusing a window on another Space would be undone
    // before macOS gets a chance to switch the Space
    if snapshot.activeSpaceId != lastActiveSpaceId {
        lastActiveSpaceId = snapshot.activeSpaceId
        let candidates = snapshot.activeSpaceId.map { snapshot.entries(spaceId: $0) } ?? []
        let focusedMonitorPoint = focus.workspace.workspaceMonitor.rect.topLeftCorner
        let entry = candidates.first { $0.monitorPoint == focusedMonitorPoint } ?? candidates.first
        if let entry, let workspace = Workspace.existing(bySlot: entry.slot), focus.workspace != workspace {
            _ = workspace.focusWorkspace()
        }
    }
}

/// E.g. the user dragged the window to another Space in Mission Control
@MainActor private func moveWindowsToTheirSpaces(_ snapshot: NativeSpacesSnapshot) async {
    let now = ContinuousClock.now
    windowIdToSpaceGraceDeadline = windowIdToSpaceGraceDeadline.filter { $0.value > now }
    for window in Workspace.all.flatMap(\.allLeafWindowsRecursive) {
        guard let workspace = window.nodeWorkspace,
              window.parent is TilingContainer || window.parent is FloatingWindowsContainer,
              window.windowId != currentlyManipulatedWithMouseWindowId,
              windowIdToSpaceGraceDeadline[window.windowId] == nil
        else { continue }
        let spaceIds = nativeSpacesApi.spaceIds(windowId: window.windowId)
        guard let spaceId = spaceIds.singleOrNil(), workspace.spaceSlot?.spaceId != spaceId else { continue }
        let center = snapshot.entries(spaceId: spaceId).count > 1 ? try? await window.getCenter(.nonCancellable) : nil
        guard let entry = snapshot.entry(windowSpaceIds: spaceIds, windowCenter: center),
              let target = Workspace.existing(bySlot: entry.slot) else { continue }
        moveWindow(window, to: target)
    }
}

@MainActor private func moveWindow(_ window: Window, to workspace: Workspace) {
    switch window.parent {
        case is FloatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case is TilingContainer:
            let mruWindow = workspace.mostRecentWindowRecursive
            if let mruWindow, let parent = mruWindow.parent as? TilingContainer, mruWindow != window {
                window.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: mruWindow.ownIndex.orDie() + 1)
            } else {
                window.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            }
        case is MacosHiddenAppsWindowsContainer:
            window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
        case is MacosFullscreenWindowsContainer:
            window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
        default:
            break
    }
}

/// The Workspace of the Space the window is on. nil if the window isn't on exactly one user Space
@MainActor func nativeSpaceWorkspace(windowId: UInt32, windowCenter: CGPoint?) -> Workspace? {
    guard isNativeSpacesMode, let snapshot = nativeSpacesApi.snapshot() else { return nil }
    guard let entry = snapshot.entry(windowSpaceIds: nativeSpacesApi.spaceIds(windowId: windowId), windowCenter: windowCenter) else { return nil }
    if let workspace = Workspace.existing(bySlot: entry.slot) { return workspace }
    bindWorkspacesToSpaces(snapshot) // The Space was created after the last refresh
    return Workspace.existing(bySlot: entry.slot)
}

/// AeroSpace must never move windows of Spaces that aren't visible. Returns nil if any workspace can be laid out
@MainActor func currentSpaceIdsForLayout() -> Set<UInt64>? {
    guard isNativeSpacesMode else { return nil }
    return nativeSpacesApi.snapshot()?.currentSpaceIds ?? []
}

extension Workspace {
    @MainActor func canBeLaidOut(currentSpaceIds: Set<UInt64>?) -> Bool {
        guard let currentSpaceIds else { return true }
        guard let spaceSlot else { return false }
        return currentSpaceIds.contains(spaceSlot.spaceId)
    }
}

/// A window that is alive, but isn't visible to AX because it's on a Space that isn't visible
@MainActor func isWindowOnHiddenSpace(_ windowId: UInt32) -> Bool {
    guard isNativeSpacesMode, let snapshot = nativeSpacesApi.snapshot() else { return false }
    let spaceIds = nativeSpacesApi.spaceIds(windowId: windowId)
    return !spaceIds.isEmpty && !spaceIds.contains(where: snapshot.currentSpaceIds.contains)
}

/// The window is bound to a workspace of another monitor. Wait until macOS moves it to the Space of that monitor
@MainActor func expectWindowToChangeSpace(_ window: Window) {
    if isNativeSpacesMode {
        windowIdToSpaceGraceDeadline[window.windowId] = .now + spaceGracePeriod
    }
}

/// Switches to the Space with the "Switch to Desktop N" macOS shortcut. Returns an error message on failure
@MainActor func switchToNativeSpace(_ workspace: Workspace) -> String? {
    guard let slot = workspace.spaceSlot,
          let entry = nativeSpacesApi.snapshot()?.entries.first(where: { $0.slot == slot })
    else { return "Workspace '\(workspace.name)' isn't a macOS Desktop" }
    return nativeSpacesApi.switchToDesktop(entry.desktopNumber)
}

let nativeSpacesUnsupportedMessage = "is not supported with native macOS Spaces. Use Mission Control to move windows and Desktops"
