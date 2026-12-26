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

    @Test(arguments: [
        Panel(.albums, binding: .artist("Artist")),
        Panel(.songs, binding: .album(artist: "Artist", album: "Album")),
    ])
    func tornOutPanelKeepsItsBinding(panel: Panel) throws {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let controller = makeController()
        let id = controller.newWindow(root: .split(id: UUID(), axis: .vertical,
                                                   children: [.leaf(panel), .leaf(Panel(.allSearch))],
                                                   fractions: [0.5, 0.5]))
        controller.tearOutPanel(panel, fromWindow: id, at: CGPoint(x: 100, y: 800))
        let torn = try #require(controller.models.values.first { $0.id != id })
        guard case .leaf(let moved) = torn.root else {
            Issue.record("the new window should hold one panel")
            return
        }
        #expect(moved.kind == panel.kind)
        #expect(moved.binding == panel.binding)
        closeAll(controller)
    }

    @Test(arguments: [true, false])
    func rowDragWithNoTargetOpensAWindowOnlyOnTheDesktop(insideAWindow: Bool) throws {
        defer { try? FileManager.default.removeItem(at: layoutURL) }
        let controller = makeController()
        let id = controller.newWindow(root: .leaf(Panel(.history)))
        let window = try #require(controller.windows[id])
        controller.orderedWindows = { [window] }
        let point = insideAWindow
            ? CGPoint(x: window.frame.midX, y: window.frame.midY)
            : CGPoint(x: window.frame.maxX + 50, y: window.frame.midY)
        let session = controller.dragSession
        session.begin(from: .zero) { .create(panel: Panel(.albums, binding: .artist("Artist"))) }
        session.end(screenPoint: point)
        #expect(controller.windows.count == (insideAWindow ? 1 : 2))
        closeAll(controller)
    }

    @Test func aNewGestureReplacesTheCancelledOnesPayload() {
        let session = PanelDragSession()
        let cancelled = Panel(.albums), kept = Panel(.songs), next = Panel(.history)
        func dragged() -> UUID? {
            guard case .create(let panel) = session.payload else { return nil }
            return panel.id
        }
        session.begin(from: .zero) { .create(panel: cancelled) }
        session.begin(from: .zero) { .create(panel: kept) }   // same gesture, next tick
        #expect(dragged() == cancelled.id)
        session.begin(from: CGPoint(x: 10, y: 20)) { .create(panel: next) }
        #expect(dragged() == next.id)
    }

    // Leaf frames are global; the overlay starts below the window's header.
    @Test(arguments: [
        (DropZone.center, CGRect(x: 200, y: 30, width: 400, height: 300)),
        (.left, CGRect(x: 200, y: 30, width: 200, height: 300)),
        (.right, CGRect(x: 400, y: 30, width: 200, height: 300)),
        (.top, CGRect(x: 200, y: 30, width: 400, height: 150)),
        (.bottom, CGRect(x: 200, y: 180, width: 400, height: 150)),
    ])
    func dropIndicatorIsInTheOverlaysSpace(zone: DropZone, expected: CGRect) {
        let leaf = CGRect(x: 210, y: 90, width: 400, height: 300)
        #expect(zone.indicatorRect(leaf: leaf, overlayOrigin: CGPoint(x: 10, y: 60)) == expected)
    }

    // A centre swap between two single-panel windows puts another panel in the
    // same place in the view tree, without changing its frame.
    @Test func aPanelSwappedIntoPlaceReportsItsFrame() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("panel-swap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = Client(serverURL: "http://127.0.0.1:1", token: "tok",
                            initialQueueType: .local,
                            restoring: RuntimeState(isPaused: true, isOffline: false,
                                                    playingQueue: .local),
                            environment: makeEnvironment(), onUnauthorized: nil,
                            makeLocalTracks: {
            LocalTracks(trackFinder: $0, directory: dir, scanDisk: false)
        })
        defer { client.shutdown() }
        client.trackFetcher.persistsOnQueueChange = false

        let first = Panel(.history), second = Panel(.allSearch)
        let model = PanelWindowModel(id: UUID(), root: .leaf(first),
                                     frame: CGRect(x: 0, y: 0, width: 400, height: 300), seed: nil)
        let session = PanelDragSession()
        let context = PanelContext(windowID: model.id, browseClient: client,
                                   sharedClient: client) { _, _ in AnyView(EmptyView()) }
        // never put on screen
        let window = NSWindow(contentRect: model.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SwappableLayout(model: model, context: context)
            .environmentObject(session))
        defer { window.close() }

        func reported(_ panel: Panel) async throws -> Bool {
            for _ in 0..<200 where session.frame(window: model.id, leaf: panel.id) == nil {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            return session.frame(window: model.id, leaf: panel.id) != nil
        }
        #expect(try await reported(first))
        model.root = .leaf(second)
        #expect(try await reported(second))
    }
}

private struct SwappableLayout: View {
    @ObservedObject var model: PanelWindowModel
    let context: PanelContext

    var body: some View {
        LayoutView(root: model.root, context: context) { model.root = $0 }
    }
}
#endif
