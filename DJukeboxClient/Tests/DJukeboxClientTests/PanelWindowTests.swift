#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import DJukeboxClient

@MainActor
struct PanelWindowTests {
    private let layoutURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("PanelLayout-\(UUID().uuidString).json")

    // No window is put on screen, and the real layout file is left alone.
    private func makeController() -> PanelWindowController {
        let browser = ServerBrowser(initialQueueType: .remote, autoFallbackToLocal: true, searchTimeout: 0.2, environment: makeEnvironment())
        let controller = PanelWindowController(browser: browser) { _, _ in AnyView(EmptyView()) }
        controller.layoutURL = layoutURL
        controller.showWindow = { _ in }
        controller.orderedWindows = { [] }
        return controller
    }

    private func closeAll(_ controller: PanelWindowController) {
        for id in Array(controller.windows.keys) { controller.closeWindow(id) }
    }

    private func kinds(_ node: LayoutNode) -> [PanelKind] {
        switch node {
        case .leaf(let panel): return [panel.kind]
        case .split(_, _, let children, _): return children.flatMap { kinds($0) }
        }
    }

    @Test func layoutSurvivesClosingEveryWindow() throws {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let first = makeController()
        first.restoreWindows()
        first.newWindow(root: .leaf(Panel(.history)))
        let history = try #require(first.models.values.first { kinds($0.root) == [.history] }?.id)
        let other = try #require(first.windows.keys.first { $0 != history })
        first.closeWindow(other)
        first.closeWindow(history)
        #expect(first.windows.isEmpty)

        let relaunched = makeController()
        relaunched.restoreWindows()
        #expect(Array(relaunched.windows.keys) == [history])
        #expect(relaunched.models[history].map { kinds($0.root) } == [.history])
        closeAll(relaunched)
    }

    @Test func reopensOnlyWhenNoWindowIsOpen() {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let controller = makeController()
        controller.restoreWindows()
        let ids = Set(controller.windows.keys)
        #expect(!controller.reopenWindowsIfNoneOpen())
        closeAll(controller)
        #expect(controller.reopenWindowsIfNoneOpen())
        #expect(Set(controller.windows.keys) == ids)
        #expect(controller.primaryWindow != nil)
        closeAll(controller)
    }

    @Test func closedWindowIsFreed() async throws {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let controller = makeController()
        weak var window: NSWindow?
        weak var model: PanelWindowModel?
        autoreleasepool {
            controller.restoreWindows()
            window = controller.primaryWindow
            model = controller.models.values.first
            #expect(window != nil)
            closeAll(controller)
        }
        for _ in 0..<200 where window != nil || model != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(window == nil)
        #expect(model == nil)
    }

    @Test func closedPanelIsNotADropTarget() throws {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let controller = makeController()
        let panel = Panel(.history)
        let id = controller.newWindow(root: .split(id: UUID(), axis: .vertical,
                                                   children: [.leaf(panel), .leaf(Panel(.allSearch))],
                                                   fractions: [0.5, 0.5]))
        let window = try #require(controller.windows[id])
        controller.orderedWindows = { [window] }
        let point = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let frames = [id: [panel.id: CGRect(x: -5000, y: -5000, width: 10000, height: 10000)]]
        func target() -> DropTarget? {
            controller.computeDropTarget(screenPoint: point, draggingPanelID: nil,
                                         excludeWindow: nil, leafFrames: frames)
        }
        #expect(target()?.leafID == panel.id)
        let model = try #require(controller.models[id])
        model.root = try #require(model.root.removingLeaf(id: panel.id))
        #expect(target() == nil)
        closeAll(controller)
    }

    @Test func frontmostWindowIsTheDropTarget() throws {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let controller = makeController()
        let a = Panel(.history), b = Panel(.allSearch)
        let first = controller.newWindow(root: .leaf(a))
        let second = controller.newWindow(root: .leaf(b))
        let windowA = try #require(controller.windows[first])
        let windowB = try #require(controller.windows[second])
        let point = CGPoint(x: windowA.frame.midX, y: windowA.frame.midY)
        let everywhere = CGRect(x: -5000, y: -5000, width: 10000, height: 10000)
        let frames = [first: [a.id: everywhere], second: [b.id: everywhere]]
        for (order, expected) in [([windowA, windowB], first), ([windowB, windowA], second)] {
            controller.orderedWindows = { order }
            let target = controller.computeDropTarget(screenPoint: point, draggingPanelID: nil,
                                                      excludeWindow: nil, leafFrames: frames)
            #expect(target?.windowID == expected)
        }
        closeAll(controller)
    }
}
#endif
