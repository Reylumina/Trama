import Foundation
import Observation

/// 可纳入会话生命周期管理的项目会话契约。
@MainActor
protocol ManagedProjectSession: AnyObject {
    var isDirty: Bool { get }
    var hasPendingAuxSave: Bool { get }
    var isStreaming: Bool { get }
    func flushPendingStreamDelta()
    func saveNowAndWait() async
    func cancelBackgroundWork()
    func invalidatePendingSaves()
}

extension ManagedProjectSession {
    var hasPendingAuxSave: Bool { false }
    var isStreaming: Bool { false }
    func flushPendingStreamDelta() {}
    func cancelBackgroundWork() {}
    func invalidatePendingSaves() {}
}

/// 会话生命周期注册表：作为 `activeProjectID` 唯一真相源，集中管理活跃书稿、会话缓存、后台写盘与项目级世界任务。
@MainActor
@Observable
final class SessionLifecycleRegistry<Session: ManagedProjectSession> {
    var activeProjectID: String?
    @ObservationIgnored private var sessions: [String: Session] = [:]
    @ObservationIgnored private var worldTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    init() {}

    func session(for projectID: String) -> Session? {
        sessions[projectID]
    }

    func store(_ session: Session, for projectID: String) {
        sessions[projectID] = session
    }

    func remove(for projectID: String) {
        sessions[projectID] = nil
    }

    /// 进入后台或失去活跃状态前，将防抖窗口内未保存的编辑内容立即写盘。
    func flushDirtySessions() async {
        for session in sessions.values
        where session.isDirty || session.hasPendingAuxSave {
            await session.saveNowAndWait()
        }
    }

    /// 同步向系统申请后台执行时间，先同步冲刷活跃流式增量，再异步把所有脏会话写盘完成后归还租约。
    ///
    /// `begin` 必须在 `scenePhase == .background` 回调中同步注册，不能推迟到异步
    /// `Task` 内，否则系统可能在任务启动前即挂起进程导致数据丢失。
    func beginBackgroundFlush() {
        let lease = BackgroundExecution.begin("flush-sessions")
        for session in sessions.values {
            session.flushPendingStreamDelta()
        }
        Task { @MainActor [weak self] in
            defer { lease.end() }
            await self?.flushDirtySessions()
        }
    }

    /// 仅保留指定书稿的会话缓存；其余先持久化落盘再释放内存。
    func trimCache(keeping keepIDs: Set<String>) async {
        let evicted = sessions.keys.filter { !keepIDs.contains($0) && $0 != activeProjectID }
        for id in evicted {
            guard let session = sessions[id], !session.isStreaming else { continue }
            if session.isDirty || session.hasPendingAuxSave {
                await session.saveNowAndWait()
            }
            // await 之后重检实例身份、活跃书稿、保留集合、流式与脏状态，避免驱逐竞态或丢弃失败保存。
            guard sessions[id] === session,
                  id != activeProjectID,
                  !keepIDs.contains(id),
                  !session.isStreaming,
                  !session.isDirty,
                  !session.hasPendingAuxSave
            else { continue }
            sessions.removeValue(forKey: id)
            ProjectPersistenceRuntime.removeRuntime(for: id)
        }
    }

    /// 登记运行中的世界任务；同书目同一时刻仅允许单项任务。
    /// 返回的令牌供收尾方核对，仅移除自身登记的条目。
    @discardableResult
    func registerWorldTask(_ task: Task<Void, Never>, for projectID: String) -> UUID {
        worldTasks[projectID]?.task.cancel()
        let token = UUID()
        worldTasks[projectID] = (token, task)
        return token
    }

    /// 任务收尾：只有令牌与登记一致时才移除。
    func finishWorldTask(for projectID: String, token: UUID) {
        guard worldTasks[projectID]?.token == token else { return }
        worldTasks[projectID] = nil
    }

    /// 切书/删书时取消该项目在跑的世界任务。
    func cancelWorldTask(for projectID: String) {
        worldTasks[projectID]?.task.cancel()
        worldTasks[projectID] = nil
    }
}
