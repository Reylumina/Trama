import CoreModelKit
import Foundation
import Observation
#if canImport(OSLog)
import OSLog
#endif

/// Token 用量账本子存储：集中管理账本读写与异步串行写盘持久化。
@MainActor
@Observable
final class TokenUsageStore {
    #if canImport(OSLog)
    private static let logger = Logger(subsystem: "Trama", category: "TokenUsageStore")
    #endif

    private(set) var ledger: TokenUsageLedger
    let fileStore: FileStore
    private let persistQueue = DispatchQueue(label: "com.trama.token-usage.persist", qos: .utility)
    @ObservationIgnored private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var hasPendingPersist = false

    init(fileStore: FileStore = FileStore()) {
        self.fileStore = fileStore
        self.ledger = fileStore.loadTokenUsageLedger()
    }

    /// 记录一次调用的 Token 用量并异步写盘；无有效用量时返回 false。
    @discardableResult
    func record(
        provider: String = "",
        model: String = "",
        promptTokens: Int,
        completionTokens: Int,
        cachedTokens: Int
    ) -> Bool {
        let promptPart = max(0, promptTokens)
        let completionPart = max(0, completionTokens)
        let cachedPart = min(promptPart, max(0, cachedTokens))
        guard promptPart + completionPart > 0 else { return false }
        ledger.record(
            provider: provider,
            model: model,
            promptTokens: promptPart,
            completionTokens: completionPart,
            cachedTokens: cachedPart
        )
        schedulePersist()
        return true
    }

    /// 清空账本并异步写盘。
    func reset() {
        ledger = TokenUsageLedger()
        schedulePersist()
    }

    /// 从磁盘重新加载账本。
    func reload() {
        ledger = fileStore.loadTokenUsageLedger()
    }

    private func schedulePersist() {
        if persistTask != nil {
            hasPendingPersist = true
            return
        }
        startPersistTask()
    }

    private func startPersistTask() {
        let snapshot = ledger
        let store = fileStore
        let queue = persistQueue
        persistTask = Task(priority: .utility) { [weak self] in
            let writeError = await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
                queue.async {
                    do {
                        try store.saveTokenUsageLedger(snapshot)
                        continuation.resume(returning: nil)
                    } catch {
                        continuation.resume(returning: error)
                    }
                }
            }
            guard let self else { return }
            if let writeError {
                #if canImport(OSLog)
                Self.logger.error("保存 Token 用量账本失败: \(writeError.localizedDescription, privacy: .public)")
                #endif
            }
            self.persistTask = nil
            if self.hasPendingPersist {
                self.hasPendingPersist = false
                self.startPersistTask()
            }
        }
    }
}
