@testable import AppBundle
import Common
import XCTest

@MainActor
final class TreeMenuDropTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    func testJoinWindows() {
        var windows: [TestWindow] = []
        let workspace = Workspace.get(byName: name)
        workspace.rootTilingContainer.apply {
            for id in 0 ..< 5 { windows.append(TestWindow.new(id: UInt32(id), parent: $0)) }
        }
        performTreeDrop(dragged: ObjectIdentifier(windows[1]), target: .join(anchor: ObjectIdentifier(windows[0])))
        performTreeDrop(dragged: ObjectIdentifier(windows[3]), target: .join(anchor: ObjectIdentifier(windows[2])))
        performTreeDrop(dragged: ObjectIdentifier(windows[4]), target: .after(anchor: ObjectIdentifier(windows[3])))
        workspace.normalizeContainers()
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([
            .v_tiles([.window(0), .window(1)]),
            .v_tiles([.window(2), .window(3), .window(4)]),
        ]))
    }

    func testMoveIntoContainerAndBefore() {
        let workspace = Workspace.get(byName: name)
        var container: TilingContainer! = nil
        var window2: TestWindow! = nil
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            container = TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1, index: INDEX_BIND_LAST).apply {
                TestWindow.new(id: 1, parent: $0)
            }
            window2 = TestWindow.new(id: 2, parent: $0)
        }
        performTreeDrop(dragged: ObjectIdentifier(window2), target: .into(container: ObjectIdentifier(container)))
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([
            .window(0),
            .v_tiles([.window(1), .window(2)]),
        ]))
        performTreeDrop(dragged: ObjectIdentifier(container), target: .before(anchor: ObjectIdentifier(workspace.rootTilingContainer.children[0])))
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([
            .v_tiles([.window(1), .window(2)]),
            .window(0),
        ]))
    }

    func testCantDropContainerIntoItself() {
        let workspace = Workspace.get(byName: name)
        var container: TilingContainer! = nil
        var inner: TestWindow! = nil
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            container = TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1, index: INDEX_BIND_LAST).apply {
                inner = TestWindow.new(id: 1, parent: $0)
                TestWindow.new(id: 2, parent: $0)
            }
        }
        assertEquals(canPerformTreeDrop(dragged: ObjectIdentifier(container), target: .join(anchor: ObjectIdentifier(inner))), false)
        assertEquals(canPerformTreeDrop(dragged: ObjectIdentifier(container), target: .into(container: ObjectIdentifier(container))), false)
        assertEquals(canPerformTreeDrop(dragged: ObjectIdentifier(workspace.rootTilingContainer), target: .workspace(name: "b")), false)
    }

    func testMoveToOtherWorkspace() {
        let workspace = Workspace.get(byName: name)
        let other = Workspace.get(byName: "other")
        var window1: TestWindow! = nil
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            window1 = TestWindow.new(id: 1, parent: $0)
        }
        performTreeDrop(dragged: ObjectIdentifier(window1), target: .workspace(name: "other"))
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([.window(0)]))
        assertEquals(other.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
    }
}
