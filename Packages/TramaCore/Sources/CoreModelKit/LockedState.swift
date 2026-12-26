import Synchronization

/// 跨平台线程安全状态容器，基于 Swift 6 标准库 `Synchronization.Mutex`。
public final class LockedState<State: Sendable>: Sendable {
    private let mutex: Mutex<State>

    public init(initialState: State) {
        self.mutex = Mutex(initialState)
    }

    @discardableResult
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        try mutex.withLock { state in
            try body(&state)
        }
    }
}
