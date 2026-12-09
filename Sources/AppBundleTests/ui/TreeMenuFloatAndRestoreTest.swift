@testable import AppBundle
import Common
import XCTest

@MainActor
final class TreeMenuFloatAndRestoreTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    func testFloatAndTileBackContainer() async {
        let workspace = Workspace.get(byName: name)
        var container: TilingContainer! = nil
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            container = TilingContainer(parent: $0, adaptiveWeight: 1, .v, .accordion, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 1, parent: $0)
                TestWindow.new(id: 2, parent: $0)
            }
            TestWindow.new(id: 3, parent: $0)
        }
        floatTreeContainer(ObjectIdentifier(container))
        workspace.normalizeContainers() // Normally happens in the refresh session
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([.window(0), .window(3)]))
        assertEquals(workspace.floatingWindows.map(\.windowId), [1, 2])

        let group = workspace.toTreeViewModel(focus: focus).floatingWindows.singleOrNil()
        assertEquals(group?.isFloatGroup, true)
        await tileTreeFloatGroup(group!.id)
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([
            .window(0),
            .v_accordion([.window(1), .window(2)]),
            .window(3),
        ]))
        assertEquals(workspace.floatingWindows.count, 0)
    }

    func testToggleWorkspaceFloating() async {
        let workspace = Workspace.get(byName: name)
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            TestWindow.new(id: 1, parent: $0)
        }
        await toggleTreeWorkspaceFloating(name)
        assertEquals(workspace.rootTilingContainer.children.count, 0)
        assertEquals(workspace.floatingWindows.count, 2)
        await toggleTreeWorkspaceFloating(name)
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([.window(0), .window(1)]))
    }

    func testRestoreSavedLayout() async {
        let workspace = Workspace.get(byName: name)
        workspace.rootTilingContainer.apply {
            TilingContainer(parent: $0, adaptiveWeight: 3, .v, .accordion, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 0, parent: $0)
                TestWindow.new(id: 1, parent: $0)
            }
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 2, parent: $0)
                TestWindow.new(id: 3, parent: $0)
            }
        }
        let saved = captureLayout(titles: [:])

        // Simulate AeroSpace restart: all windows end up flat on another workspace
        let other = Workspace.get(byName: "other")
        for window in workspace.allLeafWindowsRecursive {
            window.bind(to: other.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        }
        workspace.normalizeContainers()
        assertEquals(workspace.isEffectivelyEmpty, true)

        startLayoutRestore(saved)
        await applyPendingLayoutRestore()
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([
            .v_accordion([.window(0), .window(1)]),
            .v_tiles([.window(2), .window(3)]),
        ]))
        assertEquals(workspace.rootTilingContainer.children.first?.hWeight, 3)
        assertEquals(other.isEffectivelyEmpty, true)
    }
}

@MainActor
final class PinnedLayoutTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }
    override func tearDown() async throws { unpinLayout() }

    func testReappearedWindowsGoBackToPinnedPlaces() async {
        let workspace = Workspace.get(byName: name)
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            TilingContainer(parent: $0, adaptiveWeight: 1, .v, .accordion, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 1, parent: $0)
                TestWindow.new(id: 2, parent: $0)
            }
        }
        await pinCurrentLayout()

        // The app is quit: its windows disappear. Then it's reopened: new windows (new ids) appear floating elsewhere
        for window in workspace.allLeafWindowsRecursive { window.unbindFromParent() }
        workspace.normalizeContainers()
        await applyPinnedLayoutToNewWindows()
        let other = Workspace.get(byName: "other")
        for id: UInt32 in [10, 11, 12] {
            TestWindow.new(id: id, parent: other.floatingWindowsContainer)
        }
        await applyPinnedLayoutToNewWindows()
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([
            .window(10),
            .v_accordion([.window(11), .window(12)]),
        ]))
        assertEquals(other.isEffectivelyEmpty, true)
    }
}
