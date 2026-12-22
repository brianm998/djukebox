// Sends values one at a time, in order. A value submitted while a send is in
// flight replaces any other still waiting, so the last one submitted is the last
// one sent.
@MainActor
final class LatestValueSender<Value: Sendable> {
    private var pending: Value?
    private var task: Task<Void, Never>?
    private let send: @MainActor (Value) async -> Void

    init(send: @escaping @MainActor (Value) async -> Void) {
        self.send = send
    }

    func submit(_ value: Value) {
        pending = value
        guard task == nil else { return }
        task = Task {
            while let next = pending {
                pending = nil
                await send(next)
            }
            task = nil
        }
    }

    func waitUntilIdle() async {
        await task?.value
    }
}
