import SwiftUI
import Observation
import DJukeboxCommon

public enum QueueMoveDirection: Equatable, Sendable {
    case toPhone, toServer
}

// The one move button: which way it moves, and how it looks right now.
struct QueueMoveButton: Equatable {
    let direction: QueueMoveDirection
    let title: String
    var isEnabled = true
    // why it is disabled
    var reason: String?
    // what a running move is doing
    var progress: String?
    var canCancel = false

    // `running` is the direction of the move under way, which decides the button
    // whatever the queues do meanwhile. `device` is "iPhone" or "iPad".
    static func shown(queue: PlayingQueueType, isEmpty: Bool,
                      running: QueueMoveDirection?, state: QueueTransfer.State,
                      isFindingServer: Bool, isCarPlayConnected: Bool,
                      device: String) -> QueueMoveButton?
    {
        func button(_ direction: QueueMoveDirection) -> QueueMoveButton {
            QueueMoveButton(direction: direction,
                            title: direction == .toPhone ? "Move to \(device)" : "Move to Server")
        }
        if let running, state.isRunning {
            var moving = button(running)
            moving.isEnabled = false
            if case .moving = state {
                moving.progress = "Moving…"
            } else {
                moving.progress = isFindingServer ? "Finding the server…" : "Preparing…"
                moving.canCancel = true
            }
            return moving
        }
        guard !isEmpty else { return nil }
        var idle = button(queue == .remote ? .toPhone : .toServer)
        if idle.direction == .toServer, isCarPlayConnected {
            idle.isEnabled = false
            idle.reason = "Not while CarPlay is connected"
        }
        return idle
    }
}

// What to ask before a move replaces the queue at its destination.
struct QueueReplaceConfirmation: Equatable {
    let title: String
    let message: String

    init(_ direction: QueueMoveDirection, server: AudioTrack?, phone: AudioTrack?, device: String) {
        func top(_ track: AudioTrack?) -> String {
            track.map { "“\($0.Title)” by \($0.Artist)" } ?? "a song that isn't known here"
        }
        let serverSide = server.map { "The server's queue starts with \(top($0))." }
            ?? "The server's queue is now empty."
        let phoneSide = "This \(device)'s queue starts with \(top(phone))."
        switch direction {
        case .toPhone:
            title = "Replace the queue on this \(device)?"
            message = "\(serverSide) \(phoneSide) The queue on this \(device) will be discarded."
        case .toServer:
            title = "Replace the queue on the server?"
            message = "\(phoneSide) \(serverSide) The queue on the server will be discarded."
        }
    }
}

extension QueueTransfer.State {
    var isRunning: Bool {
        switch self {
        case .idle, .failed: return false
        case .preparing, .needsPairing, .needsConfirmation, .moving: return true
        }
    }
}

// Starts moves and keeps hold of the one under way, which has to outlive the
// client: a move to the server ends by replacing it.
@MainActor
@Observable
public final class QueueTransferControl {
    private var current: QueueTransfer?
    private(set) var direction: QueueMoveDirection = .toPhone
    @ObservationIgnored private let browser: ServerBrowser
    // reports how the last step ended
    @ObservationIgnored private(set) var following: Task<Void, Never>?

    public init(browser: ServerBrowser) {
        self.browser = browser
    }

    var running: QueueTransfer? {
        guard let current, current.state.isRunning else { return nil }
        return current
    }

    func start(_ direction: QueueMoveDirection, with transfer: QueueTransfer) {
        guard running == nil else { return }
        current = transfer
        self.direction = direction
        switch direction {
        case .toPhone: transfer.moveToPhone()
        case .toServer: transfer.moveToServer(using: browser)
        }
        follow(transfer)
    }

    func confirm() {
        guard let running else { return }
        running.confirm()
        follow(running)
    }

    func cancel() {
        running?.cancel()
    }

    // CarPlay plays the phone's queue, so it mustn't be sent away.
    public func carPlayConnected() {
        if direction == .toServer { cancel() }
    }

    // A failure, or songs the server left out, go to the error banner of
    // whichever client is on screen by then.
    private func follow(_ transfer: QueueTransfer) {
        let direction = direction
        let task = transfer.task
        following = Task { [browser] in
            await task?.value
            let fetcher = browser.currentClient?.trackFetcher
            var message: String?
            if case .failed(let failure) = transfer.state {
                message = failure
            } else if direction == .toServer, transfer.state == .idle {
                message = fetcher?.queueTransfer.droppedSongs
            }
            guard var message else { return }
            // report() ends it with a period of its own
            if message.hasSuffix(".") { message.removeLast() }
            fetcher?.report(message)
        }
    }
}

// The move button, or nothing when there is no queue to move.
public struct QueueTransferButton: View {
    var control: QueueTransferControl
    var trackFetcher: TrackFetcher
    let isCarPlayConnected: Bool

    public init(control: QueueTransferControl, trackFetcher: TrackFetcher, isCarPlayConnected: Bool) {
        self.control = control
        self.trackFetcher = trackFetcher
        self.isCarPlayConnected = isCarPlayConnected
    }

    private var button: QueueMoveButton? {
        let transfer = control.running ?? trackFetcher.queueTransfer
        let isEmpty = trackFetcher.currentTrack == nil && trackFetcher.pendingTracks.isEmpty
        // after a lost reply the server's queue is empty, but can still be had
        let recoverable = trackFetcher.queueType == .remote && transfer.canRecover
        return .shown(queue: trackFetcher.queueType, isEmpty: isEmpty && !recoverable,
                      running: control.running == nil ? nil : control.direction,
                      state: transfer.state, isFindingServer: transfer.isFindingServer,
                      isCarPlayConnected: isCarPlayConnected, device: queueMoveDevice())
    }

    public var body: some View {
        if let button {
            VStack(spacing: 2) {
                HStack(spacing: 10) {
                    Button {
                        control.start(button.direction, with: trackFetcher.queueTransfer)
                    } label: {
                        Text(button.progress ?? button.title)
                            .underline(button.isEnabled)
                            .foregroundStyle(button.isEnabled ? DJTheme.neonCyan : DJTheme.textSecondary)
                    }
                    .disabled(!button.isEnabled)

                    if button.progress != nil {
                        ProgressView()
                    }
                    if button.canCancel {
                        Button {
                            control.cancel()
                        } label: {
                            Text("Cancel").underline().foregroundStyle(DJTheme.neonMagenta)
                        }
                    }
                }
                if let reason = button.reason {
                    Text(reason).font(.caption).foregroundStyle(DJTheme.textSecondary)
                }
            }
        }
    }
}

// The pairing screen and the confirmation a move may ask for. Attach above
// anything that is rebuilt when the client is replaced.
public struct QueueTransferPrompts: ViewModifier {
    var control: QueueTransferControl

    public init(control: QueueTransferControl) {
        self.control = control
    }

    private var pairing: PairingClient? {
        if case .needsPairing(let pairing) = control.running?.state { return pairing }
        return nil
    }

    private var confirmation: QueueReplaceConfirmation? {
        guard case .needsConfirmation(let server, let phone) = control.running?.state else { return nil }
        return QueueReplaceConfirmation(control.direction, server: server, phone: phone,
                                        device: queueMoveDevice())
    }

    public func body(content: Content) -> some View {
        content
            .alert(confirmation?.title ?? "",
                   // only its buttons close it, and each changes the state
                   isPresented: Binding(get: { confirmation != nil }, set: { _ in }),
                   presenting: confirmation) { _ in
                Button("Cancel", role: .cancel) { control.cancel() }
                Button("Replace", role: .destructive) { control.confirm() }
            } message: { confirmation in
                Text(confirmation.message)
            }
            .sheet(isPresented: Binding(get: { pairing != nil },
                                        // closed by the user, not by pairing finishing
                                        set: { if !$0, pairing != nil { control.cancel() } })) {
                if let pairing {
                    VStack {
                        PairingEntryView(pairing)
                        Button("Cancel") { control.cancel() }
                            .padding(.bottom)
                    }
                    .background(DJTheme.screenGradient)
                    .preferredColorScheme(.dark)
                }
            }
    }
}

@MainActor
private func queueMoveDevice() -> String {
    layoutIsLarge() ? "iPad" : "iPhone"
}
