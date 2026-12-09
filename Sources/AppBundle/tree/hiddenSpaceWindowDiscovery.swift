import AppKit
import Common

// kAXWindowsAttribute only returns windows of the visible Spaces. Windows of other Spaces are found with
// CGWindowList + CGSCopySpacesForWindows, and their AX elements are obtained by probing AX element ids
// (see MacApp.discoverWindows). They are bound to the workspaces of their Spaces right away, but they are laid out
// only when their Space becomes visible

/// Bookkeeping of windows that are known to exist on hidden Spaces, but whose AX elements aren't found yet
struct HiddenSpaceWindowDiscovery {
    /// Window id -> the number of AX element ids probed in its app, when the window was first looked for
    private var firstProbedCount: [UInt32: Int] = [:]
    /// Windows whose AX elements weren't found after probing all AX element ids. They will be detected as usual once
    /// their Space becomes visible
    private(set) var undiscoverable: Set<UInt32> = []

    func windowsToLookFor(_ windowsOnHiddenSpaces: [pid_t: Set<UInt32>], known: Set<UInt32>) -> [pid_t: Set<UInt32>] {
        windowsOnHiddenSpaces
            .mapValues { $0.subtracting(known).subtracting(undiscoverable) }
            .filter { !$0.value.isEmpty }
    }

    mutating func record(lookedFor: Set<UInt32>, found: [UInt32], probedCount: Int) {
        for windowId in found {
            firstProbedCount.removeValue(forKey: windowId)
        }
        for windowId in lookedFor.subtracting(found) {
            let first = firstProbedCount[windowId] ?? probedCount
            firstProbedCount[windowId] = first
            if probedCount - first >= Int(AxElementIdScan.maxElementId) {
                undiscoverable.insert(windowId)
                firstProbedCount.removeValue(forKey: windowId)
            }
        }
    }

    /// Windows that are still being looked for
    var hasPending: Bool { !firstProbedCount.isEmpty }
}

@MainActor private var discovery = HiddenSpaceWindowDiscovery()
@MainActor private var lastDiscovery: (date: ContinuousClock.Instant, currentSpaceIds: Set<UInt64>)? = nil
@MainActor private var isFollowUpScheduled = false
private let discoveryInterval: Duration = .seconds(1)

@MainActor func resetHiddenSpaceWindowDiscoveryForTests() {
    discovery = HiddenSpaceWindowDiscovery()
    lastDiscovery = nil
}

/// Called in every complete refresh session, after the windows that AX sees are registered
@MainActor func discoverWindowsOnHiddenSpaces() async throws {
    guard isNativeSpacesMode, let snapshot = nativeSpacesApi.snapshot() else { return }
    let now = ContinuousClock.now
    if !isStartup, let lastDiscovery, lastDiscovery.currentSpaceIds == snapshot.currentSpaceIds,
       now - lastDiscovery.date < discoveryInterval
    {
        return
    }
    lastDiscovery = (now, snapshot.currentSpaceIds)
    let lookFor = discovery.windowsToLookFor(
        nativeSpacesApi.windowsOnHiddenSpaces(snapshot),
        known: MacWindow.allWindowsMap.keys.toSet(),
    )
    let budget: Duration = isStartup ? .seconds(1) : .milliseconds(100)
    let results = try await withThrowingTaskGroup(of: (pid_t, Set<UInt32>, [UInt32], Int).self) { group in
        for (pid, windowIds) in lookFor where MacApp.allAppsMap[pid] != nil { // Only apps that AeroSpace manages
            group.addTask { @Sendable @MainActor in
                guard let app = MacApp.allAppsMap[pid] else { return (pid, windowIds, [], 0) }
                let (found, probedCount) = try await app.discoverWindows(windowIds, budget: budget, .cancellable)
                return (pid, windowIds, found, probedCount)
            }
        }
        var results: [(pid_t, Set<UInt32>, [UInt32], Int)] = []
        for try await result in group {
            results.append(result)
        }
        return results
    }
    for (pid, lookedFor, found, probedCount) in results {
        guard let app = MacApp.allAppsMap[pid] else { continue }
        discovery.record(lookedFor: lookedFor, found: found, probedCount: probedCount)
        for windowId in found {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
        }
    }
    if discovery.hasPending && !isFollowUpScheduled {
        isFollowUpScheduled = true
        Task.startUnstructured { @MainActor in
            try? await Task.sleep(for: discoveryInterval)
            isFollowUpScheduled = false
            if TrayMenuModel.shared.isEnabled { scheduleCancellableCompleteRefreshSession(.windowDiscovery) }
        }
    }
}
