@testable import AppBundle
import Common
import XCTest

@MainActor
final class FakeNativeSpacesApi: NativeSpacesApi {
    var displays: [NativeDisplay]
    var activeSpaceId: UInt64?
    var windowSpaces: [UInt32: [UInt64]] = [:]
    var switchedToDesktops: [Int] = []
    var hiddenSpaceWindows: [pid_t: Set<UInt32>] = [:]

    init(spaces: [UInt64], current: UInt64, fullscreen: [UInt64] = []) {
        displays = []
        activeSpaceId = nil
        setSpaces(spaces, current: current, fullscreen: fullscreen)
    }

    func setSpaces(_ spaces: [UInt64], current: UInt64, fullscreen: [UInt64] = []) {
        displays = [NativeDisplay(
            monitorPoints: [mainMonitor.rect.topLeftCorner],
            currentSpaceId: current,
            spaces: spaces.map { NativeSpace(id: $0, isUserSpace: !fullscreen.contains($0)) },
        )]
        activeSpaceId = current
    }

    var isEnabled: Bool { true }
    func snapshot() -> NativeSpacesSnapshot? { NativeSpacesSnapshot(displays, activeSpaceId: activeSpaceId) }
    func spaceIds(windowId: UInt32) -> [UInt64] { windowSpaces[windowId] ?? [] }
    func switchToDesktop(_ desktopNumber: Int) -> String? {
        switchedToDesktops.append(desktopNumber)
        return nil
    }
    func windowsOnHiddenSpaces(_ snapshot: NativeSpacesSnapshot) -> [pid_t: Set<UInt32>] { hiddenSpaceWindows }
}

@MainActor
final class NativeSpacesTest: XCTestCase {
    private var api: FakeNativeSpacesApi! = nil

    override func setUp() async throws {
        setUpWorkspacesForTests()
        api = FakeNativeSpacesApi(spaces: [10, 20, 30], current: 10)
        nativeSpacesApi = api
    }

    override func tearDown() async throws {
        nativeSpacesApi = DisabledNativeSpacesApi()
    }

    private func sync() async {
        await syncNativeSpaces()
        Workspace.garbageCollectUnusedWorkspaces()
    }

    private func workspace(spaceId: UInt64) -> Workspace? {
        Workspace.all.first { $0.spaceSlot?.spaceId == spaceId }
    }

    func testSnapshotNamesUserSpacesAcrossDisplays() {
        let snapshot = NativeSpacesSnapshot([
            NativeDisplay(monitorPoints: [CGPoint(x: 0, y: 0)], currentSpaceId: 2, spaces: [
                NativeSpace(id: 1, isUserSpace: true),
                NativeSpace(id: 2, isUserSpace: false), // Fullscreen app
                NativeSpace(id: 3, isUserSpace: true),
            ]),
            NativeDisplay(monitorPoints: [CGPoint(x: 1920, y: 0)], currentSpaceId: 4, spaces: [
                NativeSpace(id: 4, isUserSpace: true),
            ]),
        ], activeSpaceId: 4)
        assertEquals(snapshot.entries.map(\.name), ["1", "2", "3"])
        assertEquals(snapshot.entries.map(\.slot.spaceId), [1, 3, 4])
        assertEquals(snapshot.entries.map(\.desktopNumber), [1, 2, 3])
        assertEquals(snapshot.visibleEntries.map(\.name), ["3"])
        assertEquals(snapshot.currentSpaceIds, [2, 4])
        assertEquals(snapshot.entry(windowSpaceIds: [3], windowCenter: nil)?.name, "2")
        assertNil(snapshot.entry(windowSpaceIds: [2], windowCenter: nil)) // Fullscreen app Space
        assertNil(snapshot.entry(windowSpaceIds: [], windowCenter: nil)) // Minimized
        assertNil(snapshot.entry(windowSpaceIds: [1, 3], windowCenter: nil)) // Sticky
    }

    func testSnapshotSharedSpacesGetWorkspacePerMonitor() {
        let main = CGPoint(x: 0, y: 0)
        let second = CGPoint(x: 1920, y: 0)
        let snapshot = NativeSpacesSnapshot([
            NativeDisplay(monitorPoints: [main, second], currentSpaceId: 1, spaces: [
                NativeSpace(id: 1, isUserSpace: true),
                NativeSpace(id: 2, isUserSpace: true),
            ]),
        ], activeSpaceId: 1)
        assertEquals(snapshot.entries.map(\.name), ["1", "1@2", "2", "2@2"])
        assertEquals(snapshot.visibleEntries.map(\.name), ["1", "1@2"])
        assertEquals(snapshot.entry(windowSpaceIds: [2], windowCenter: CGPoint(x: 2000, y: 100))?.name, "2@2")
    }

    func testSyncBindsWorkspacesToSpaces() async {
        await sync()
        assertEquals(Workspace.all.map(\.name), ["1", "2", "3"])
        assertEquals(Workspace.all.map { $0.spaceSlot?.spaceId }, [10, 20, 30])
        assertEquals(focus.workspace.name, "1")
        assertEquals(mainMonitor.activeWorkspace.name, "1")
        assertEquals(Workspace.existing(byName: "2")?.isVisible, false)
    }

    func testActiveSpaceChangeChangesVisibleAndFocusedWorkspace() async {
        await sync()
        api.setSpaces([10, 20, 30], current: 20)
        await sync()
        assertEquals(mainMonitor.activeWorkspace.spaceSlot?.spaceId, 20)
        assertEquals(focus.workspace.name, "2")
    }

    func testFocusIsOnlyCorrectedWhenActiveSpaceChanges() async {
        await sync()
        let other = workspace(spaceId: 20)!
        let window = TestWindow.new(id: 1, parent: other.rootTilingContainer)
        api.windowSpaces[1] = [20]
        // E.g. `focus --window-id 1`. macOS hasn't switched the Space yet
        assertTrue(window.focusWindow())
        await sync()
        assertEquals(focus.windowOrNil?.windowId, 1)
        assertEquals(mainMonitor.activeWorkspace.spaceSlot?.spaceId, 10) // Still shows the current Space
    }

    func testReorderingSpacesKeepsTrees() async {
        await sync()
        let first = workspace(spaceId: 10)!
        let second = workspace(spaceId: 20)!
        TestWindow.new(id: 1, parent: first.rootTilingContainer)
        TestWindow.new(id: 2, parent: second.rootTilingContainer)
        api.windowSpaces = [1: [10], 2: [20]]

        api.setSpaces([20, 10, 30], current: 10) // Swapped in Mission Control
        await sync()
        assertEquals(first.name, "2")
        assertEquals(second.name, "1")
        assertEquals(first.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(second.rootTilingContainer.layoutDescription, .h_tiles([.window(2)]))
        assertEquals(focus.workspace, first)
        assertEquals(focus.workspace.name, "2")
        assertEquals(Workspace.get(byName: "1"), second)
    }

    func testRemovedSpaceWindowsFollowTheirNewSpace() async {
        await sync()
        let removed = workspace(spaceId: 30)!
        TestWindow.new(id: 1, parent: removed.rootTilingContainer)
        TestWindow.new(id: 2, parent: removed.floatingWindowsContainer)
        api.windowSpaces = [1: [20], 2: [20]] // macOS moved them to another Space

        api.setSpaces([10, 20], current: 10)
        await sync()
        assertEquals(Workspace.all.map(\.name), ["1", "2"])
        let target = workspace(spaceId: 20)!
        assertEquals(target.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(target.floatingWindows.map(\.windowId), [2])
    }

    func testNewSpaceAppears() async {
        await sync()
        let third = workspace(spaceId: 30)!
        TestWindow.new(id: 1, parent: third.rootTilingContainer)
        api.windowSpaces = [1: [30]]
        api.setSpaces([10, 40, 20, 30], current: 10)
        await sync()
        assertEquals(Workspace.all.map(\.name), ["1", "2", "3", "4"])
        assertEquals(workspace(spaceId: 40)?.name, "2")
        assertEquals(third.name, "4")
        assertEquals(third.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
    }

    func testWindowDraggedToAnotherSpaceMovesToItsWorkspace() async {
        await sync()
        let first = workspace(spaceId: 10)!
        let second = workspace(spaceId: 20)!
        TestWindow.new(id: 1, parent: first.rootTilingContainer)
        TestWindow.new(id: 2, parent: first.rootTilingContainer)
        TestWindow.new(id: 3, parent: first.floatingWindowsContainer)
        TestWindow.new(id: 4, parent: second.rootTilingContainer)
        api.windowSpaces = [1: [10], 2: [20], 3: [20], 4: [20]]
        await sync()
        assertEquals(first.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(second.rootTilingContainer.layoutDescription, .h_tiles([.window(4), .window(2)]))
        assertEquals(second.floatingWindows.map(\.windowId), [3])
    }

    func testWindowsWithoutSingleUserSpaceAreLeftAlone() async {
        api.setSpaces([10, 20, 30, 99], current: 10, fullscreen: [99])
        await sync()
        let first = workspace(spaceId: 10)!
        TestWindow.new(id: 1, parent: first.rootTilingContainer) // Minimized / hidden app: no Space
        TestWindow.new(id: 2, parent: first.rootTilingContainer) // Sticky: all Spaces
        TestWindow.new(id: 3, parent: first.rootTilingContainer) // Fullscreen app Space
        api.windowSpaces = [2: [10, 20, 30], 3: [99]]
        await sync()
        assertEquals(first.rootTilingContainer.layoutDescription, .h_tiles([.window(1), .window(2), .window(3)]))
    }

    func testWindowExpectedToChangeSpaceIsNotMovedBack() async {
        await sync()
        let first = workspace(spaceId: 10)!
        let second = workspace(spaceId: 20)!
        let window = TestWindow.new(id: 1, parent: second.rootTilingContainer)
        api.windowSpaces = [1: [10]]
        expectWindowToChangeSpace(window)
        await sync()
        assertEquals(second.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        assertTrue(first.isEffectivelyEmpty)
    }

    func testOnlyCurrentSpacesCanBeLaidOut() async {
        await sync()
        let current = currentSpaceIdsForLayout()
        assertEquals(current, [10])
        assertTrue(workspace(spaceId: 10)!.canBeLaidOut(currentSpaceIds: current))
        assertFalse(workspace(spaceId: 20)!.canBeLaidOut(currentSpaceIds: current))
        assertFalse(Workspace.get(byName: "virtual").canBeLaidOut(currentSpaceIds: current))

        nativeSpacesApi = DisabledNativeSpacesApi()
        assertNil(currentSpaceIdsForLayout())
        assertTrue(Workspace.get(byName: "virtual").canBeLaidOut(currentSpaceIds: nil))
    }

    func testWindowOnHiddenSpaceIsNotDead() {
        api.windowSpaces = [1: [20], 2: [10]]
        assertTrue(isWindowOnHiddenSpace(1))
        assertFalse(isWindowOnHiddenSpace(2))
        assertFalse(isWindowOnHiddenSpace(3)) // Closed (or minimized)
    }

    func testNewWindowWorkspaceIsItsSpace() async {
        await sync()
        api.windowSpaces = [1: [20]]
        assertEquals(nativeSpaceWorkspace(windowId: 1, windowCenter: nil)?.name, "2")
        api.windowSpaces = [2: [50]]
        api.setSpaces([10, 20, 30, 50], current: 10) // The Space was created after the last refresh
        assertEquals(nativeSpaceWorkspace(windowId: 2, windowCenter: nil)?.name, "4")
        assertNil(nativeSpaceWorkspace(windowId: 3, windowCenter: nil))
    }

    func testWorkspaceCommandSwitchesDesktop() async {
        await sync()
        let result = await parseCommand("workspace 3").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(api.switchedToDesktops, [3])
        assertEquals(focus.workspace.name, "1") // macOS will report the Space change

        let unknown = await parseCommand("workspace foo").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(unknown.exitCode.rawValue, 2)
        assertEquals(unknown.stderr, ["Workspace 'foo' isn't a macOS Desktop"])

        let next = await parseCommand("workspace next").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(next.exitCode.rawValue, 0)
        assertEquals(api.switchedToDesktops, [3, 2])
    }

    func testWorkspaceBackAndForthSwitchesDesktop() async {
        await sync()
        api.setSpaces([10, 20, 30], current: 30)
        await sync()
        _prevFocusedWorkspaceName = "1"
        let result = await parseCommand("workspace-back-and-forth").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(api.switchedToDesktops, [1])
    }

    func testCommandsThatMoveBetweenSpacesAreUnsupported() async {
        await sync()
        _ = TestWindow.new(id: 1, parent: workspace(spaceId: 10)!.rootTilingContainer).focusWindow()
        for command in ["move-node-to-workspace 2", "move-workspace-to-monitor next", "summon-workspace 2"] {
            let result = await parseCommand(command).cmdOrDie.run(.defaultEnv, .emptyStdin)
            assertEquals(result.exitCode.rawValue, 2)
            assertEquals(result.stderr.singleOrNil()?.contains("not supported with native macOS Spaces"), true)
        }
        assertEquals(workspace(spaceId: 10)!.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
    }

    func testTreeDropBetweenSpacesIsDisallowed() async {
        await sync()
        let first = workspace(spaceId: 10)!
        let second = workspace(spaceId: 20)!
        let window1 = TestWindow.new(id: 1, parent: first.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: first.rootTilingContainer)
        let window3 = TestWindow.new(id: 3, parent: second.rootTilingContainer)
        assertFalse(canPerformTreeDrop(dragged: ObjectIdentifier(window1), target: .workspace(name: "2")))
        assertFalse(canPerformTreeDrop(dragged: ObjectIdentifier(window1), target: .join(anchor: ObjectIdentifier(window3))))
        assertTrue(canPerformTreeDrop(dragged: ObjectIdentifier(window1), target: .after(anchor: ObjectIdentifier(window2))))
        performTreeDrop(dragged: ObjectIdentifier(window1), target: .join(anchor: ObjectIdentifier(window2)))
        assertEquals(first.rootTilingContainer.layoutDescription, .h_tiles([.v_tiles([.window(2), .window(1)])]))
        assertEquals(second.rootTilingContainer.layoutDescription, .h_tiles([.window(3)]))
    }

    func testLayoutRestoreKeepsWindowsOnTheirSpaces() async {
        await sync()
        let first = workspace(spaceId: 10)!
        let second = workspace(spaceId: 20)!
        first.rootTilingContainer.apply {
            TilingContainer(parent: $0, adaptiveWeight: 1, .v, .accordion, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 1, parent: $0)
                TestWindow.new(id: 2, parent: $0)
            }
        }
        let saved = captureLayout(titles: [:])
        api.windowSpaces = [1: [10], 2: [20]]

        // After a restart: window 1 is still on its Space, window 2 is on another Space now
        for window in first.allLeafWindowsRecursive {
            window.unbindFromParent()
        }
        first.normalizeContainers()
        TestWindow.new(id: 1, parent: first.rootTilingContainer)
        TestWindow.new(id: 2, parent: second.rootTilingContainer)
        startLayoutRestore(saved)
        await applyPendingLayoutRestore()
        assertEquals(first.rootTilingContainer.layoutDescription, .h_tiles([.v_accordion([.window(1)])]))
        assertEquals(second.rootTilingContainer.layoutDescription, .h_tiles([.window(2)]))
    }

    func testPersistentWorkspacesAreIgnored() async {
        config.persistentWorkspaces = ["1", "2", "3", "4", "mail"]
        await sync()
        assertEquals(Workspace.all.map(\.name), ["1", "2", "3"])
    }

    func testRestoreOfHiddenSpaceWaitsUntilTheSpaceIsVisible() async {
        await sync()
        let first = workspace(spaceId: 10)!
        let second = workspace(spaceId: 20)!
        TestWindow.new(id: 1, parent: first.rootTilingContainer)
        second.rootTilingContainer.apply {
            TilingContainer(parent: $0, adaptiveWeight: 1, .v, .accordion, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 2, parent: $0)
                TestWindow.new(id: 3, parent: $0)
            }
        }
        let saved = captureLayout(titles: [:])

        // After a restart, the windows of the hidden Space aren't known yet, and the grace period is over
        for window in second.allLeafWindowsRecursive {
            window.unbindFromParent()
        }
        second.normalizeContainers()
        startLayoutRestore(saved, deadline: .now - .seconds(1))
        await applyPendingLayoutRestore()
        assertEquals(layoutRestoreWaitingWorkspaces(), ["2"])
        // The saved layout of the waiting workspace isn't overwritten
        assertEquals(captureLayoutToSave(titles: [:]).workspaces.map(\.name).sorted(), ["1", "2"])
        assertEquals(captureLayoutToSave(titles: [:]).workspaces.first { $0.name == "2" }, saved.workspaces.first { $0.name == "2" })

        // The windows show up (discovered, or the Space was visited)
        TestWindow.new(id: 2, parent: second.rootTilingContainer)
        TestWindow.new(id: 3, parent: second.rootTilingContainer)
        await applyPendingLayoutRestore()
        assertEquals(second.rootTilingContainer.layoutDescription, .h_tiles([.v_accordion([.window(2), .window(3)])]))
        assertEquals(layoutRestoreWaitingWorkspaces(), [])
    }

    func testRestoreOfVisitedSpaceStopsWaiting() async {
        await sync()
        let second = workspace(spaceId: 20)!
        TestWindow.new(id: 2, parent: second.rootTilingContainer)
        let saved = captureLayout(titles: [:])
        second.allLeafWindowsRecursive.forEach { $0.unbindFromParent() }
        startLayoutRestore(saved, deadline: .now - .seconds(1))
        await applyPendingLayoutRestore()
        assertEquals(layoutRestoreWaitingWorkspaces(), ["2"])

        api.setSpaces([10, 20, 30], current: 20)
        await sync()
        await applyPendingLayoutRestore() // Remembers that the Space is visible
        assertEquals(layoutRestoreWaitingWorkspaces(), ["2"]) // Windows of the Space may still be being detected
        assertEquals(layoutRestoreWaitingWorkspaces(now: .now + .seconds(11)), [])
    }

    func testHiddenSpaceWindowDiscoveryBookkeeping() {
        var discovery = HiddenSpaceWindowDiscovery()
        let onHiddenSpaces: [pid_t: Set<UInt32>] = [1: [10, 11], 2: [20]]
        assertEquals(discovery.windowsToLookFor(onHiddenSpaces, known: [11, 20]), [1: [10]])

        discovery.record(lookedFor: [10, 12], found: [12], probedCount: 500)
        assertTrue(discovery.hasPending)
        let max = Int(AxElementIdScan.maxElementId)
        discovery.record(lookedFor: [10], found: [], probedCount: 500 + max - 1)
        assertEquals(discovery.undiscoverable, [])
        discovery.record(lookedFor: [10], found: [], probedCount: 500 + max)
        assertEquals(discovery.undiscoverable, [10])
        assertFalse(discovery.hasPending)
        assertEquals(discovery.windowsToLookFor(onHiddenSpaces, known: []), [1: [11], 2: [20]])
    }

    func testAxElementIdScanWrapsAround() {
        var scan = AxElementIdScan()
        let ids = (0 ..< Int(AxElementIdScan.maxElementId) + 2).map { _ in scan.next() }
        assertEquals(ids.prefix(2), [0, 1])
        assertEquals(ids.suffix(3), [AxElementIdScan.maxElementId - 1, 0, 1])
        assertEquals(scan.probedCount, Int(AxElementIdScan.maxElementId) + 2)
    }
}
