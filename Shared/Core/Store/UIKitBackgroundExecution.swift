import UIKit

/// 将应用级后台执行协议桥接到 `UIApplication` 的系统后台任务额度。
struct UIKitBackgroundExecutionProvider: BackgroundExecutionProvider {
    @MainActor
    func beginTask(
        name: String,
        onExpire: @escaping @MainActor (_ finish: @escaping @MainActor () -> Void) -> Void
    ) -> any BackgroundTaskLease {
        let lease = UIKitBackgroundTaskLease()
        lease.identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            Task { @MainActor in
                onExpire {
                    lease.end()
                }
            }
        }
        return lease
    }
}

@MainActor
private final class UIKitBackgroundTaskLease: BackgroundTaskLease {
    fileprivate var identifier: UIBackgroundTaskIdentifier = .invalid

    func end() {
        let remaining = identifier
        identifier = .invalid
        guard remaining != .invalid else { return }
        UIApplication.shared.endBackgroundTask(remaining)
    }
}
