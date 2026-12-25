import Foundation

/// 跨平台线程安全状态容器（基于 `NSLock`），用于在 Swift 6 严格并发下替代 Apple 专属的 `OSAllocatedUnfairLock`。
public final class LockedState<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    public init(initialState: State) {
        self.state = initialState
    }

    @discardableResult
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}
