// Runs async operations one at a time, in the order they were added.
@MainActor
final class SerialTaskChain {
    private var last: Task<Void, Never>?

    @discardableResult
    func add(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let task = Task { [previous = last] in
            await previous?.value
            await operation()
        }
        last = task
        return task
    }
}
