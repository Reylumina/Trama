import Foundation
import os

/// 后台执行租约：持有平台申请到的执行额度，结束时由持有方释放。
@MainActor
protocol BackgroundTaskLease: AnyObject {
    func end()
}

/// 平台后台执行提供方：由应用入口注入，Core 只依赖此协议而不接触 UIKit。
protocol BackgroundExecutionProvider: Sendable {
    @MainActor
    func beginTask(
        name: String,
        onExpire: @escaping @MainActor (_ finish: @escaping @MainActor () -> Void) -> Void
    ) -> any BackgroundTaskLease
}

/// 后台执行注册表：未注册平台实现时返回无操作租约，保证纯逻辑执行与自检可用。
enum BackgroundExecution {
    private struct State: Sendable {
        var provider: (any BackgroundExecutionProvider)?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func register(_ provider: any BackgroundExecutionProvider) {
        state.withLock { $0.provider = provider }
    }

    @MainActor
    static func beginTask(
        name: String,
        onExpire: @escaping @MainActor (_ finish: @escaping @MainActor () -> Void) -> Void
    ) -> any BackgroundTaskLease {
        let provider = state.withLock { $0.provider }
        return provider?.beginTask(name: name, onExpire: onExpire)
            ?? NoopBackgroundTaskLease()
    }

    /// 申请一段后台执行租约；调用方在收尾时调用 `lease.end()`。
    @MainActor
    static func begin(
        _ name: String,
        onExpire: @escaping @MainActor (_ finish: @escaping @MainActor () -> Void) -> Void = { finish in finish() }
    ) -> any BackgroundTaskLease {
        beginTask(name: name, onExpire: onExpire)
    }
}

@MainActor
private final class NoopBackgroundTaskLease: BackgroundTaskLease {
    func end() {}
}
