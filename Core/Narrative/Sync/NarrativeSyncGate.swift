import Foundation

/// 叙事同步门控：按 projectID 串行化后台增量、手动补抽与全书同步，并管理防抖任务生命周期。
actor NarrativeSyncGate {
    static let shared = NarrativeSyncGate()

    private struct ScheduledTask {
        let token: UUID
        let task: Task<Void, Never>
    }

    private var lockedProjects: Set<String> = []
    private var lockWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var scheduledTasks: [String: ScheduledTask] = [:]

    func withLock<T>(
        projectID: String,
        operation: @escaping @MainActor () async throws -> T
    ) async rethrows -> T {
        await acquire(projectID)
        defer { release(projectID) }
        return try await operation()
    }

    func scheduleDebouncedTask(
        projectID: String,
        delay: Duration = NarrativeConfig.Sync.debounceInterval,
        backgroundTaskName: String,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) {
        scheduledTasks.removeValue(forKey: projectID)?.task.cancel()

        let token = UUID()
        let task = Task { @MainActor in
            let lease = BackgroundExecution.beginTask(name: backgroundTaskName) {
                Task { await self.cancelScheduledTask(projectID: projectID, token: token) }
            }
            defer { lease.end() }

            do {
                try await Task.sleep(for: delay)
            } catch {
                await self.finishScheduledTask(projectID: projectID, token: token)
                return
            }
            guard !Task.isCancelled else {
                await self.finishScheduledTask(projectID: projectID, token: token)
                return
            }

            await operation()
            await self.finishScheduledTask(projectID: projectID, token: token)
        }
        scheduledTasks[projectID] = ScheduledTask(token: token, task: task)
    }

    func cancelScheduledTask(projectID: String) {
        scheduledTasks.removeValue(forKey: projectID)?.task.cancel()
    }

    private func acquire(_ projectID: String) async {
        if lockedProjects.insert(projectID).inserted {
            return
        }
        await withCheckedContinuation { continuation in
            lockWaiters[projectID, default: []].append(continuation)
        }
    }

    private func release(_ projectID: String) {
        guard var waiters = lockWaiters[projectID], !waiters.isEmpty else {
            lockedProjects.remove(projectID)
            return
        }
        let next = waiters.removeFirst()
        if waiters.isEmpty {
            lockWaiters.removeValue(forKey: projectID)
        } else {
            lockWaiters[projectID] = waiters
        }
        next.resume()
    }

    private func cancelScheduledTask(projectID: String, token: UUID) {
        guard scheduledTasks[projectID]?.token == token else { return }
        scheduledTasks.removeValue(forKey: projectID)?.task.cancel()
    }

    private func finishScheduledTask(projectID: String, token: UUID) {
        guard scheduledTasks[projectID]?.token == token else { return }
        scheduledTasks.removeValue(forKey: projectID)
    }
}
