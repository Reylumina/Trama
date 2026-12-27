import CoreModelKit
import Foundation

/// 单项目持久化与后台同步运行时（`actor`）。
///
/// 按 `projectID` 串行化异步磁盘 I/O、防抖任务与提交闸门，
/// 并维护单调递增的提交代次与写入令牌。
actor ProjectPersistenceRuntime {

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct ScheduledTask {
        let token: UUID
        let task: Task<Void, Never>
    }

    private struct GenerationState: Sendable {
        var commitGeneration: UInt64 = 0
        var writeToken: UInt64 = 0
    }

    private static let runtimes = LockedState<[String: ProjectPersistenceRuntime]>(initialState: [:])
    private static let generations = LockedState<[String: GenerationState]>(initialState: [:])

    let projectID: String
    private var isLocked = false
    private var lockWaiters: [Waiter] = []
    private var scheduledTask: ScheduledTask?

    init(projectID: String) {
        self.projectID = projectID
    }

    static func runtime(for projectID: String) -> ProjectPersistenceRuntime {
        runtimes.withLock { table in
            if let existing = table[projectID] { return existing }
            let created = ProjectPersistenceRuntime(projectID: projectID)
            table[projectID] = created
            return created
        }
    }

    /// 推进写令牌、取消防抖任务并移除运行时实例，防止已删除或回收项目的过期写入落盘。
    static func remove(projectID: String) {
        let removed = runtimes.withLock { table in
            table.removeValue(forKey: projectID)
        }
        generations.withLock { table in
            var state = table[projectID] ?? GenerationState()
            state.commitGeneration &+= 1
            state.writeToken &+= 1
            table[projectID] = state
        }
        if let removed {
            Task { await removed.cancelScheduledTask() }
        }
    }

    /// 仅移除空闲运行时实例，保留代次与写令牌以防缓存驱逐后仍能识别过期写入。
    static func removeRuntime(for projectID: String) {
        let removed = runtimes.withLock { table in
            table.removeValue(forKey: projectID)
        }
        if let removed {
            Task { await removed.cancelScheduledTask() }
        }
    }

    // MARK: - 提交代次与写入令牌（无锁瞬时读取，避免跨 actor 同步阻塞）

    nonisolated static func currentCommitGeneration(for projectID: String) -> UInt64 {
        generations.withLock { $0[projectID]?.commitGeneration ?? 0 }
    }

    @discardableResult
    nonisolated static func advanceCommitGeneration(for projectID: String) -> UInt64 {
        generations.withLock { table in
            var state = table[projectID] ?? GenerationState()
            state.commitGeneration &+= 1
            table[projectID] = state
            return state.commitGeneration
        }
    }

    nonisolated static func isCurrentCommitGeneration(
        _ generation: UInt64,
        for projectID: String
    ) -> Bool {
        currentCommitGeneration(for: projectID) == generation
    }

    nonisolated static func currentWriteToken(for projectID: String) -> UInt64 {
        generations.withLock { $0[projectID]?.writeToken ?? 0 }
    }

    @discardableResult
    nonisolated static func advanceWriteToken(for projectID: String) -> UInt64 {
        generations.withLock { table in
            var state = table[projectID] ?? GenerationState()
            state.writeToken &+= 1
            table[projectID] = state
            return state.writeToken
        }
    }

    nonisolated static func isCurrentWriteToken(
        _ token: UInt64,
        for projectID: String
    ) -> Bool {
        currentWriteToken(for: projectID) == token
    }

    // MARK: - 串行磁盘 I/O

    /// 在单项目 actor 上串行执行同步磁盘读写，防止跨任务写交错。
    func performIO<T: Sendable>(_ work: @Sendable () throws -> T) throws -> T {
        try work()
    }

    // MARK: - 异步互斥闸门

    static func withLock<T: Sendable>(
        projectID: String,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await runtime(for: projectID).withLock(operation: operation)
    }

    func withLock<T: Sendable>(
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    // MARK: - 防抖任务调度

    static func scheduleDebouncedTask(
        projectID: String,
        delay: Duration,
        backgroundTaskName: String,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) async {
        await runtime(for: projectID).scheduleDebouncedTask(
            delay: delay,
            backgroundTaskName: backgroundTaskName,
            operation: operation
        )
    }

    func scheduleDebouncedTask(
        delay: Duration,
        backgroundTaskName: String,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) {
        scheduledTask?.task.cancel()

        let token = UUID()
        let task = Task { @MainActor in
            let lease = BackgroundExecution.beginTask(name: backgroundTaskName) { finish in
                Task {
                    await self.cancelScheduledTask(token: token)
                    await MainActor.run { finish() }
                }
            }
            defer { lease.end() }

            do {
                try await Task.sleep(for: delay)
            } catch {
                await self.finishScheduledTask(token: token)
                return
            }
            guard !Task.isCancelled else {
                await self.finishScheduledTask(token: token)
                return
            }

            await operation()
            await self.finishScheduledTask(token: token)
        }
        scheduledTask = ScheduledTask(token: token, task: task)
    }

    static func cancelScheduledTask(projectID: String) async {
        await runtime(for: projectID).cancelScheduledTask()
    }

    func cancelScheduledTask() {
        scheduledTask?.task.cancel()
        scheduledTask = nil
    }

    private func acquire() async throws {
        if Task.isCancelled {
            throw CancellationError()
        }
        if !isLocked {
            isLocked = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    lockWaiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    private func cancelWaiter(id waiterID: UUID) {
        guard let index = lockWaiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = lockWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        guard !lockWaiters.isEmpty else {
            isLocked = false
            return
        }
        let next = lockWaiters.removeFirst()
        next.continuation.resume()
    }

    private func cancelScheduledTask(token: UUID) {
        guard scheduledTask?.token == token else { return }
        scheduledTask?.task.cancel()
        scheduledTask = nil
    }

    private func finishScheduledTask(token: UUID) {
        guard scheduledTask?.token == token else { return }
        scheduledTask = nil
    }
}
