import SwiftUI

extension View {
    // Runs `action` with the new value whenever `value` changes. The
    // one-parameter `onChange` is deprecated from iOS 17 and macOS 14, and its
    // replacement doesn't exist on macOS 13, which we still support.
    @ViewBuilder
    public func onValueChange<V: Equatable>(of value: V,
                                            perform action: @escaping (V) -> Void) -> some View {
#if os(macOS)
        if #available(macOS 14, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
#else
        onChange(of: value) { _, newValue in action(newValue) }
#endif
    }
}
