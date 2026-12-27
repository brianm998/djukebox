//
//  PanelWindowController.swift
//  DJukeboxClient
//
//  Owns the macOS workspace windows for the dockable-panel UI. Replaces the old
//  ad-hoc `windows` array in TrackList: restores windows from the saved layout at
//  launch, spawns new ones (menu / tear-out), and persists the arrangement
//  (window frames + panel trees) as the user rearranges.
//

#if os(macOS)
import SwiftUI
import AppKit
import Combine
import DJukeboxCommon

/// Per-window live layout state. The controller owns it; the window's SwiftUI
/// root observes it. Menu edits and drag edits both mutate `root`.
@MainActor
public final class PanelWindowModel: ObservableObject, Identifiable {
    public let id: UUID
    @Published public var root: LayoutNode
    /// Last known frame (kept in sync from the window delegate for persistence).
    public var frame: CGRect
    /// One-shot browse seeding for torn-out artist/album windows (not persisted).
    public let seed: ((TrackFetcher) -> Void)?

    init(id: UUID, root: LayoutNode, frame: CGRect, seed: ((TrackFetcher) -> Void)?) {
        self.id = id
        self.root = root
        self.frame = frame
        self.seed = seed
    }
}

@MainActor
public final class PanelWindowController: NSObject, NSWindowDelegate, ObservableObject {
    private let browser: ServerBrowser
    private let makeView: @MainActor (Panel, Client) -> AnyView
    private(set) var models: [UUID: PanelWindowModel] = [:]
    private(set) var windows: [UUID: NSWindow] = [:]
    private var saveTask: Task<Void, Never>?

    public let dragSession = PanelDragSession()
    // Replaced by tests, which must not touch the real layout file or put windows
    // on screen. `layoutURL` comes from the browser's environment.
    var layoutURL: URL?
    var showWindow: (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }
    /// The windows on screen, frontmost first.
    var orderedWindows: () -> [NSWindow] = { NSApplication.shared.orderedWindows.filter(\.isVisible) }
    public private(set) weak var primaryWindow: NSWindow? {
        didSet { primaryWindowID = primaryWindow.flatMap { windowID($0) } }
    }
    /// Id of the primary window; the only one that presents the pairing sheet.
    @Published public private(set) var primaryWindowID: UUID?

    /// The single pair-request poller shared by every window. Nil when there is
    /// no connected client or the client is offline/local (no server to poll).
    @Published public private(set) var pairingMonitor: PairingMonitor?
    private var monitoredClient: ObjectIdentifier?
    private var browserObserver: AnyCancellable?

    public init(browser: ServerBrowser,
                makeView: @escaping @MainActor (Panel, Client) -> AnyView) {
        self.browser = browser
        self.makeView = makeView
        self.layoutURL = browser.environment.panelLayoutURL
        super.init()
        dragSession.controller = self
        // `state` changes whenever the connected client is replaced.
        browserObserver = browser.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.syncPairingMonitor() }
            }
        syncPairingMonitor()
    }

    /// Make the monitor match `browser.currentClient`: one monitor per connected
    /// client, restarted when the client is replaced, dropped when offline.
    public func syncPairingMonitor() {
        guard let client = browser.currentClient,
              !client.serverConnection.url.isEmpty else {
            pairingMonitor?.stop()
            pairingMonitor = nil
            monitoredClient = nil
            return
        }
        let id = ObjectIdentifier(client)
        if id == monitoredClient, pairingMonitor != nil { return }
        pairingMonitor?.stop()
        let monitor = PairingMonitor(server: client.serverConnection)
        monitor.start()
        pairingMonitor = monitor
        monitoredClient = id
    }

    public var isConnected: Bool { browser.currentClient != nil }

    // MARK: - Launch / reset

    public func restoreWindows() {
        let store = LayoutStore.load(from: layoutURL) ?? LayoutStore.defaultStore(frame: Self.defaultFrame())
        let toOpen = store.windows.isEmpty
            ? [WindowLayout(frame: Self.defaultFrame(), root: .defaultLayout())]
            : store.windows
        for layout in toOpen {
            openWindow(id: layout.id, root: layout.root.normalized(), frame: layout.frame, seed: nil)
        }
        primaryWindow = toOpen.first.flatMap { windows[$0.id] }
    }

    /// Bring the saved layout back once every window has been closed (the Dock
    /// icon was clicked). False if a window is still open, even a minimized one.
    @discardableResult
    public func reopenWindowsIfNoneOpen() -> Bool {
        guard windows.isEmpty else { return false }
        restoreWindows()
        return true
    }

    public func resetToDefault() {
        LayoutStorage.clear(at: layoutURL)
        for (id, window) in windows {
            window.delegate = nil
            window.close()
            dragSession.removeWindow(id)
        }
        windows.removeAll()
        models.removeAll()
        let layout = WindowLayout(frame: Self.defaultFrame(), root: .defaultLayout())
        openWindow(id: layout.id, root: layout.root, frame: layout.frame, seed: nil)
        primaryWindow = windows[layout.id]
        persist()
    }

    // MARK: - Window creation

    @discardableResult
    public func newWindow(root: LayoutNode,
                          at screenOrigin: CGPoint? = nil,
                          size: NSSize = NSSize(width: 900, height: 700),
                          seed: ((TrackFetcher) -> Void)? = nil) -> UUID {
        let id = UUID()
        var frame = Self.defaultFrame(size: size)
        if let origin = screenOrigin {
            frame.origin = CGPoint(x: origin.x, y: origin.y - size.height)
        }
        openWindow(id: id, root: root, frame: frame, seed: seed)
        persist()
        return id
    }

    private func openWindow(id: UUID, root: LayoutNode, frame: CGRect,
                            seed: ((TrackFetcher) -> Void)?) {
        let model = PanelWindowModel(id: id, root: root, frame: frame, seed: seed)
        models[id] = model

        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "DJukebox"
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(id.uuidString)
        window.delegate = self

        let root = PanelWindowRoot(model: model, browser: browser, controller: self, makeView: makeView)
        window.contentView = NSHostingView(rootView: root.motionEnabled())

        if frame.width < 120 || frame.height < 120 {
            window.setContentSize(NSSize(width: 900, height: 700))
            window.center()
        } else {
            window.setFrame(frame, display: false)
        }
        showWindow(window)
        windows[id] = window
    }

    // MARK: - Edits (menu / UI)

    /// Add a panel to the key window (or the only window) and persist.
    public func addPanel(_ kind: PanelKind) {
        guard let model = keyModel() else { return }
        model.root = model.root.appending(Panel(kind))
        persist()
    }

    private func keyModel() -> PanelWindowModel? {
        if let raw = NSApp.keyWindow?.identifier?.rawValue,
           let id = UUID(uuidString: raw),
           let model = models[id] {
            return model
        }
        return models.values.first
    }

    // MARK: - Tear-out (drag a panel / artist / album out to a new window)

    func isInsideAnyWindow(_ screenPoint: CGPoint) -> Bool {
        windowUnder(screenPoint) != nil
    }

    /// Move a panel out of its window into a fresh window at the drop point. A
    /// drop that lands inside an existing window is left alone (in-window /
    /// cross-window docking is Milestone 2).
    public func tearOutPanel(_ panel: Panel, fromWindow windowID: UUID, at screenPoint: CGPoint) {
        guard !isInsideAnyWindow(screenPoint) else { return }
        guard let model = models[windowID] else { return }
        // If it's the only panel in the window, it already has its own window.
        guard let newRoot = model.root.removingLeaf(id: panel.id) else { return }
        model.root = newRoot
        newWindow(root: .leaf(Panel(panel.kind, binding: panel.binding)), at: screenPoint,
                  size: NSSize(width: 380, height: 500))
    }

    /// Insert a NEW (bound) panel — from dragging an artist/album — into a window
    /// at the drop target. Edge zones split the target leaf; center just adds it
    /// beside (a brand-new panel has nothing to swap with).
    public func handleCreate(_ panel: Panel, target: DropTarget) {
        defer {
            windows[target.windowID].map(showWindow)
            persist()
        }
        guard let dst = models[target.windowID],
              let bPanel = dst.root.panel(withID: target.leafID) else { return }
        let newLeaf = LayoutNode.leaf(panel)
        let bLeaf = LayoutNode.leaf(bPanel)
        let splitAxis: LayoutAxis
        let children: [LayoutNode]
        switch target.zone {
        case .center: splitAxis = .horizontal; children = [bLeaf, newLeaf]
        case .left:   splitAxis = .horizontal; children = [newLeaf, bLeaf]
        case .right:  splitAxis = .horizontal; children = [bLeaf, newLeaf]
        case .top:    splitAxis = .vertical;   children = [newLeaf, bLeaf]
        case .bottom: splitAxis = .vertical;   children = [bLeaf, newLeaf]
        }
        dst.root = dst.root.replacingLeaf(id: target.leafID,
                                          with: .split(id: UUID(), axis: splitAxis,
                                                       children: children, fractions: [0.5, 0.5]))
    }

    // MARK: - Docking (Milestone 2: drop onto a window)

    /// Which window/leaf/zone the given screen point is over (nil = empty desktop).
    /// `draggingPanelID` (a moving panel) and `excludeWindow` (window-merge source)
    /// suppress a target so you can't drop onto yourself.
    func computeDropTarget(screenPoint: CGPoint,
                           draggingPanelID: UUID?,
                           excludeWindow: UUID?,
                           leafFrames: [UUID: [UUID: CGRect]]) -> DropTarget? {
        guard let (winID, window) = windowUnder(screenPoint) else { return nil }
        if let excludeWindow, winID == excludeWindow { return nil }
        guard let local = windowLocalPoint(screenPoint, window: window),
              let root = models[winID]?.root,
              // a closed or moved panel leaves its last frame behind
              let frames = leafFrames[winID]?.filter({ root.panel(withID: $0.key) != nil })
        else { return nil }
        guard let (leafID, rect) = frames.first(where: { $0.value.contains(local) }) else { return nil }
        if let draggingPanelID, leafID == draggingPanelID { return nil }
        return DropTarget(windowID: winID, leafID: leafID, zone: zone(for: local, in: rect))
    }

    /// Merge an entire window's panel tree into a target window at the drop point,
    /// then close the source window.
    public func handleMerge(sourceWindowID: UUID, target: DropTarget) {
        guard sourceWindowID != target.windowID,
              let source = models[sourceWindowID],
              let dst = models[target.windowID],
              let bPanel = dst.root.panel(withID: target.leafID) else { return }
        let sourceRoot = source.root
        let bLeaf = LayoutNode.leaf(bPanel)
        let splitAxis: LayoutAxis
        let children: [LayoutNode]
        switch target.zone {
        case .center: splitAxis = .horizontal; children = [bLeaf, sourceRoot]
        case .left:   splitAxis = .horizontal; children = [sourceRoot, bLeaf]
        case .right:  splitAxis = .horizontal; children = [bLeaf, sourceRoot]
        case .top:    splitAxis = .vertical;   children = [sourceRoot, bLeaf]
        case .bottom: splitAxis = .vertical;   children = [bLeaf, sourceRoot]
        }
        dst.root = dst.root.replacingLeaf(id: target.leafID,
                                          with: .split(id: UUID(), axis: splitAxis,
                                                       children: children, fractions: [0.5, 0.5]))
        closeWindow(sourceWindowID)
        windows[target.windowID].map(showWindow)
        persist()
    }

    /// Apply a drop: edge zones split the target leaf; center swaps the two panels.
    func handleDrop(panel: Panel, from sourceID: UUID, target: DropTarget) {
        guard panel.id != target.leafID else { return }   // self-drop
        defer {
            windows[target.windowID].map(showWindow)
            persist()
        }

        if target.zone == .center {
            if sourceID == target.windowID {
                models[sourceID]?.root = models[sourceID]?.root.swappingPanels(panel.id, target.leafID) ?? models[sourceID]!.root
            } else if let src = models[sourceID], let dst = models[target.windowID],
                      let a = src.root.panel(withID: panel.id),
                      let b = dst.root.panel(withID: target.leafID) {
                src.root = src.root.settingPanel(id: panel.id, to: b)
                dst.root = dst.root.settingPanel(id: target.leafID, to: a)
            }
            return
        }

        // Edge zone → split the target leaf, inserting the moved panel beside it.
        let axis: LayoutAxis = (target.zone == .left || target.zone == .right) ? .horizontal : .vertical
        let movedFirst = (target.zone == .left || target.zone == .top)
        let movedLeaf = LayoutNode.leaf(panel)

        guard let dst = models[target.windowID],
              let bPanel = dst.root.panel(withID: target.leafID) else { return }
        let split = LayoutNode.split(id: UUID(), axis: axis,
                                     children: movedFirst ? [movedLeaf, .leaf(bPanel)] : [.leaf(bPanel), movedLeaf],
                                     fractions: [0.5, 0.5])

        if sourceID == target.windowID {
            // Remove the moved panel first, then re-insert beside the target.
            guard let removed = dst.root.removingLeaf(id: panel.id) else { return }
            dst.root = removed.replacingLeaf(id: target.leafID, with: split)
        } else {
            guard let src = models[sourceID] else { return }
            dst.root = dst.root.replacingLeaf(id: target.leafID, with: split)
            if let newSource = src.root.removingLeaf(id: panel.id) {
                src.root = newSource
            } else {
                closeWindow(sourceID)   // source emptied by the move
            }
        }
    }

    func closeWindow(_ id: UUID) {
        windows[id]?.close()   // triggers windowWillClose → cleanup
    }

    // The frontmost of our windows at this point.
    private func windowUnder(_ point: CGPoint) -> (UUID, NSWindow)? {
        for window in orderedWindows() where window.frame.contains(point) {
            if let id = windowID(window), windows[id] === window {
                return (id, window)
            }
        }
        return nil
    }

    /// Screen point → SwiftUI global (top-left) space of the window's content view.
    private func windowLocalPoint(_ screenPoint: CGPoint, window: NSWindow) -> CGPoint? {
        guard let content = window.contentView else { return nil }
        let inWindow = window.convertPoint(fromScreen: screenPoint)
        let inContent = content.convert(inWindow, from: nil)
        return content.isFlipped
            ? inContent
            : CGPoint(x: inContent.x, y: content.bounds.height - inContent.y)
    }

    private func zone(for p: CGPoint, in rect: CGRect) -> DropZone {
        guard rect.width > 0, rect.height > 0 else { return .center }
        let fx = (p.x - rect.minX) / rect.width
        let fy = (p.y - rect.minY) / rect.height
        let edge = 0.28
        if fx > edge && fx < 1 - edge && fy > edge && fy < 1 - edge { return .center }
        let distances: [(DropZone, CGFloat)] = [(.left, fx), (.right, 1 - fx), (.top, fy), (.bottom, 1 - fy)]
        return distances.min(by: { $0.1 < $1.1 })?.0 ?? .center
    }

    // MARK: - Persistence

    // With no window open there is nothing to save: the file keeps the last
    // layout that had one.
    public func persist() {
        guard !models.isEmpty else { return }
        saveTask?.cancel()
        let snapshot = currentLayout()
        let url = layoutURL
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await snapshot.save(to: url)
        }
    }

    private func currentLayout() -> LayoutStore {
        LayoutStore(windows: models.values.map { model in
            WindowLayout(id: model.id,
                         frame: windows[model.id]?.frame ?? model.frame,
                         root: model.root)
        })
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windowID(window) else { return }
        if windows.count == 1 {
            // the last window: save it while it is still here
            saveTask?.cancel()
            currentLayout().saveNow(to: layoutURL)
        }
        window.delegate = nil
        windows[id] = nil
        models[id] = nil
        dragSession.removeWindow(id)
        if primaryWindow == nil || primaryWindow == window {
            primaryWindow = windows.values.first
        }
        persist()
    }

    public func windowDidResize(_ notification: Notification) { syncFrame(notification); persist() }
    public func windowDidMove(_ notification: Notification) { syncFrame(notification); persist() }

    private func syncFrame(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windowID(window) else { return }
        models[id]?.frame = window.frame
    }

    private func windowID(_ window: NSWindow) -> UUID? {
        guard let raw = window.identifier?.rawValue else { return nil }
        return UUID(uuidString: raw)
    }

    // MARK: - Helpers

    static func defaultFrame(size: NSSize = NSSize(width: 1000, height: 760)) -> CGRect {
        if let screen = NSScreen.main {
            let vis = screen.visibleFrame
            return CGRect(x: vis.midX - size.width / 2,
                          y: vis.midY - size.height / 2,
                          width: size.width, height: size.height)
        }
        return CGRect(x: 100, y: 100, width: size.width, height: size.height)
    }
}
#endif
