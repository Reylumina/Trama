import CoreLLMKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class ProviderEditorViewModel {
    struct ModelMetadataSummary: Equatable, Sendable {
        var providerID: String = ""
        var model: String = ""
        var modelCount: Int = 0
        var remoteSpec: RemoteThinkingSpec?
    }

    private let store: AppStore
    private let onSaved: () -> Void

    private(set) var original: ProviderSetting
    var draft: ProviderSetting {
        didSet {
            if draft != oldValue {
                refreshStoredKey()
                refreshModelMetadata()
            }
        }
    }
    var keyInput: String = ""
    private(set) var statusText: String?
    private(set) var statusKind: AppStatusLine.Kind = .info
    private(set) var isBusy = false
    private(set) var isTesting = false
    private(set) var models: [String] = []
    private(set) var storedKey: String = ""
    private(set) var modelMetadataSummary = ModelMetadataSummary()
    private(set) var thinkingCapability: ThinkingCapability

    init(store: AppStore, provider: ProviderSetting, onSaved: @escaping () -> Void) {
        self.store = store
        self.onSaved = onSaved
        self.original = provider
        self.draft = provider
        self.thinkingCapability = provider.thinkingCapability(cache: store.credentials.environment.thinkingCache)
        refreshStoredKey()
        refreshModelMetadata()
    }

    var hasStoredKey: Bool {
        !storedKey.isEmpty
    }

    var storedKeyDisplay: String {
        storedKey.isEmpty ? "未填写" : Self.maskKey(storedKey)
    }

    var hapticsEnabled: Bool {
        store.settings.hapticsEnabled
    }

    var isActive: Bool {
        store.settings.activeProviderID == draft.id
    }

    var hasChanges: Bool {
        draft != original || !keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveKey: String {
        let typed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? storedKey : typed
    }

    /// 常见 `sk-` Key 显示为 `sk-••••1234`；空串原样返回。
    static func maskKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefix = trimmed.hasPrefix("sk-") ? "sk-" : String(trimmed.prefix(2))
        let suffix = trimmed.count > 4 ? String(trimmed.suffix(4)) : ""
        return prefix + "••••" + suffix
    }

    // MARK: - 编辑

    func applyPreset(_ preset: OpenAICompatiblePreset) {
        let previous = draft.resolvedPreset ?? .custom
        let previousStoredKey = storedKey
        draft.preset = preset
        if let proto = draft.wireProtocol, !preset.supportedWireProtocols.contains(proto) {
            draft.wireProtocol = .chatCompletions
        }
        if preset == .custom {
            // 从内置预设切回「自定义」时清空预设地址与模型，避免残留干扰。
            if previous != .custom {
                draft.baseURL = ""
                draft.model = ""
            }
        } else {
            draft.baseURL = preset.baseURL(for: draft.effectiveWireProtocol)
            if !preset.defaultModel.isEmpty {
                draft.model = preset.defaultModel
            }
        }
        models = []
        let isPersisted = store.settings.providers.contains { $0.id == draft.id }
        if isPersisted && storedKey != previousStoredKey {
            keyInput = ""
        }
        draft.thinkingLevel = draft.effectiveThinkingLevel(cache: store.credentials.environment.thinkingCache)
        refreshModelMetadata(modelCount: 0)
    }

    func applyWireProtocol(_ wireProtocol: OpenAIWireProtocol) {
        draft.applyWireProtocol(wireProtocol)
        draft.thinkingLevel = draft.effectiveThinkingLevel(cache: store.credentials.environment.thinkingCache)
    }

    func pickModel(_ model: String) {
        draft.model = model
        draft.thinkingLevel = draft.effectiveThinkingLevel(cache: store.credentials.environment.thinkingCache)
    }

    // MARK: - 网络

    /// 基于当前编辑中的配置构建临时客户端，不修改当前生效的 AI 服务商。
    private func makeClient() throws -> any LLMClient {
        try store.makeClient(for: draft, apiKeyOverride: effectiveKey)
    }

    func prefetchModelMetadata() async {
        guard !draft.requiresAPIKey || hasStoredKey else { return }
        guard !store.credentials.environment.thinkingCache.hasCachedSpecs(providerID: draft.id) else {
            refreshModelMetadata()
            return
        }
        guard let client = try? makeClient() else { return }
        let list = try? await client.listModels()
        guard !Task.isCancelled else { return }
        if models.isEmpty, let list, !list.isEmpty {
            models = list
        }
        refreshModelMetadata(modelCount: list?.count)
    }

    func testConnection() async {
        guard !isBusy else { return }
        isTesting = true
        isBusy = true
        statusText = "正在测试连接…"
        statusKind = .progress
        defer {
            isBusy = false
            isTesting = false
        }
        do {
            let client = try makeClient()
            try await client.testConnection()
            guard !Task.isCancelled else { return }
            let typed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            statusText = typed.isEmpty ? "连接成功" : "连接成功（点保存后写入 API Key）"
            statusKind = .success
        } catch {
            guard !Task.isCancelled else { return }
            statusText = "连接失败：\(error.localizedDescription)"
            statusKind = .failure
        }
    }

    /// 读取服务端模型列表；成功拿到非空列表时返回 true，由视图弹出选择器。
    func fetchModels() async -> Bool {
        guard !isBusy else { return false }
        if draft.requiresAPIKey, effectiveKey.isEmpty {
            statusText = "先填 API Key，再读取模型列表"
            statusKind = .failure
            return false
        }
        isBusy = true
        statusText = "正在读取模型列表…"
        statusKind = .progress
        defer { isBusy = false }
        do {
            let client = try makeClient()
            let list = try await client.listModels()
            guard !Task.isCancelled else { return false }
            return applyLoadedModels(list)
        } catch {
            guard !Task.isCancelled else { return false }
            statusText = "读取失败：\(error.localizedDescription)"
            statusKind = .failure
            return false
        }
    }

    private func applyLoadedModels(_ list: [String]) -> Bool {
        models = list
        if list.isEmpty {
            refreshModelMetadata(modelCount: 0)
            statusText = "服务端没有返回任何模型"
            statusKind = .failure
            return false
        }
        if draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let first = list.first {
            draft.model = first
        }
        draft.thinkingLevel = draft.effectiveThinkingLevel(cache: store.credentials.environment.thinkingCache)
        refreshModelMetadata(modelCount: list.count)
        statusText = "读取到 \(list.count) 个模型"
        statusKind = .success
        return true
    }

    private func refreshStoredKey() {
        storedKey = store.credentials.apiKey(for: draft)
    }

    private func refreshThinkingCapability() {
        thinkingCapability = draft.thinkingCapability(cache: store.credentials.environment.thinkingCache)
    }

    private func refreshModelMetadata(modelCount: Int? = nil) {
        let model = draft.resolvedModel
        modelMetadataSummary = ModelMetadataSummary(
            providerID: draft.id,
            model: model,
            modelCount: modelCount ?? modelMetadataSummary.modelCount,
            remoteSpec: store.credentials.environment.thinkingCache.spec(providerID: draft.id, model: model)
        )
        refreshThinkingCapability()
    }

    // MARK: - 保存与管理

    @discardableResult
    private func commit() -> Bool {
        var normalized = draft
        normalized.baseURL = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.baseURL.isEmpty {
            normalized.baseURL = normalized.preset?.baseURL(for: normalized.effectiveWireProtocol)
                ?? normalized.kind.defaultBaseURL
        }
        normalized.model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.thinkingLevel = normalized.effectiveThinkingLevel(cache: store.credentials.environment.thinkingCache)
        guard let url = URL(string: normalized.baseURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              !(url.host?.isEmpty ?? true)
        else {
            statusText = "Base URL 格式无效，请填写 http:// 或 https:// 开头的地址"
            statusKind = .failure
            return false
        }
        draft = normalized

        store.upsertProvider(draft)
        let typed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            store.setAPIKey(typed, for: draft)
            keyInput = ""
        }
        refreshStoredKey()
        return true
    }

    @discardableResult
    func save() -> Bool {
        guard commit() else { return false }
        original = draft
        onSaved()
        return true
    }

    @discardableResult
    func activate() -> Bool {
        draft.enabled = true
        guard commit() else { return false }
        store.selectActiveProvider(id: draft.id)
        original = draft
        onSaved()
        statusText = "已设为当前AI服务商"
        statusKind = .success
        return true
    }

    func clearKey() {
        store.setAPIKey("", for: draft)
        keyInput = ""
        refreshStoredKey()
        statusText = "已清除这个AI服务商的 Key"
        statusKind = .success
    }
}
