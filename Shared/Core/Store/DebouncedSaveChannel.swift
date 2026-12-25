import Foundation

/// 主线程防抖与串行写盘通道：统一封装防抖任务、单飞状态、待补写合并、代次防串写与完成等待器。
@MainActor
final class DebouncedSaveChannel<Queued> {
    private let debounceInterval: Duration
    private var debounceTask: Task<Void, Never>?
    private(set) var isInFlight = false
    private(set) var queued: Queued?
    private(set) var generation = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var hasPendingTask: Bool { debounceTask != nil }

    init(debounceInterval: Duration) {
        self.debounceInterval = debounceInterval
    }

    func schedule(onFire: @escaping @MainActor () -> Void) {
        debounceTask?.cancel()
        let interval = debounceInterval
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, self != nil else { return }
            onFire()
        }
    }

    func cancelDebounce() {
        debounceTask?.cancel()
        debounceTask = nil
    }

    func enqueue(_ value: Queued, merge: (Queued?, Queued) -> Queued) {
        queued = merge(queued, value)
    }

    func clearQueued() {
        queued = nil
    }

    func takeQueued() -> Queued? {
        defer { queued = nil }
        return queued
    }

    func beginInFlight() -> Int {
        cancelDebounce()
        isInFlight = true
        return generation
    }

    func endInFlight() {
        isInFlight = false
        resumeWaiters()
    }

    /// 取消挂起防抖、递增代次使在途回调失效、清空排队项并唤醒所有等待方。
    func invalidateAndReset() {
        cancelDebounce()
        generation &+= 1
        isInFlight = false
        queued = nil
        resumeWaiters()
    }

    func waitForCompletion() async {
        guard isInFlight else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resumeWaiters() {
        guard !waiters.isEmpty else { return }
        let current = waiters
        waiters.removeAll()
        for waiter in current {
            waiter.resume()
        }
    }
}

extension DebouncedSaveChannel where Queued == Void {
    func enqueue() {
        queued = ()
    }

    func takeFlag() -> Bool {
        takeQueued() != nil
    }
}
