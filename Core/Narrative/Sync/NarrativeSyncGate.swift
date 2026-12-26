import Foundation
import os
import CoreNarrativeKit

/// 叙事同步门控：按 projectID 串行化后台增量、手动补抽与全书同步，并管理防抖任务生命周期。
actor NarrativeSyncGate {
    static let shared = NarrativeSyncGate()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct ScheduledTask {
        let token: UUID
        let task: Task<Void, Never>
    }

    private static let commitGenerations = OSAllocatedUnfairLock<[String: UInt64]>(initialState: [:])

    private var lockedProjects: Set<String> = []
    private var lockWaiters: [String: [Waiter]] = [:]
    private var scheduledTasks: [String: ScheduledTask] = [:]

    nonisolated static func currentCommitGeneration(for projectID: String) -> UInt64 {
        commitGenerations.withLock { $0[projectID, default: 0] }
    }

    @discardableResult
    nonisolated static func advanceCommitGeneration(for projectID: String) -> UInt64 {
        commitGenerations.withLock { generations in
            let next = generations[projectID, default: 0] &+ 1
            generations[projectID] = next
            return next
        }
    }

    nonisolated static func isCurrentCommitGeneration(
        _ generation: UInt64,
        for projectID: String
    ) -> Bool {
        currentCommitGeneration(for: projectID) == generation
    }

    func withLock<T: Sendable>(
        projectID: String,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await acquire(projectID)
        defer { release(projectID) }
        try Task.checkCancellation()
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

    private func acquire(_ projectID: String) async throws {
        if Task.isCancelled {
            throw CancellationError()
        }
        if lockedProjects.insert(projectID).inserted {
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    lockWaiters[projectID, default: []].append(
                        Waiter(id: waiterID, continuation: continuation)
                    )
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(projectID: projectID, waiterID: waiterID)
            }
        }
    }

    private func cancelWaiter(projectID: String, waiterID: UUID) {
        guard var waiters = lockWaiters[projectID],
              let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            lockWaiters.removeValue(forKey: projectID)
        } else {
            lockWaiters[projectID] = waiters
        }
        waiter.continuation.resume(throwing: CancellationError())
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
        next.continuation.resume()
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
