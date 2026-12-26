import CoreModelKit
import Foundation
import Observation

/// Token 用量账本子存储：集中管理账本读写与写盘持久化。
@MainActor
@Observable
final class TokenUsageStore {
    private(set) var ledger: TokenUsageLedger
    let fileStore: FileStore

    init(fileStore: FileStore = FileStore()) {
        self.fileStore = fileStore
        self.ledger = fileStore.loadTokenUsageLedger()
    }

    /// 记录一次调用的 Token 用量并立即写盘；无有效用量时返回 false。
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
        persist()
        return true
    }

    /// 清空账本并写盘。
    func reset() {
        ledger = TokenUsageLedger()
        persist()
    }

    /// 从磁盘重新加载账本。
    func reload() {
        ledger = fileStore.loadTokenUsageLedger()
    }

    private func persist() {
        try? fileStore.saveTokenUsageLedger(ledger)
    }
}
