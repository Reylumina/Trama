import CoreModelKit
import Foundation
import Observation
import CoreLLMKit

/// 服务商凭据与客户端协作者：集中维护 API Key 内存缓存、Keychain 读写与 LLM 客户端构造。
@MainActor
@Observable
final class ProviderCredentialCenter {
    @ObservationIgnored private var apiKeyCache: [String: String] = [:]
    private(set) var revision = 0

    /// 返回服务商绑定的钥匙串账号：具名服务端点各自独立存储 Key。
    func keyAccount(for provider: ProviderSetting) -> String {
        if provider.kind == .openAICompatible,
           let preset = provider.resolvedPreset,
           preset != .custom {
            return "\(provider.id).\(preset.rawValue)"
        }
        return provider.id
    }

    func apiKey(for provider: ProviderSetting) -> String {
        apiKey(for: keyAccount(for: provider))
    }

    func apiKey(for providerID: String) -> String {
        if let cached = apiKeyCache[providerID] { return cached }
        return Keychain.get(Keychain.account(for: providerID)) ?? ""
    }

    /// 写入 Keychain 并刷新缓存；失败时返回 false。
    @discardableResult
    func setAPIKey(_ key: String, for provider: ProviderSetting) -> Bool {
        setAPIKey(key, for: keyAccount(for: provider))
    }

    @discardableResult
    func setAPIKey(_ key: String, for providerID: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Keychain.set(trimmed, for: Keychain.account(for: providerID)) else {
            return false
        }
        apiKeyCache[providerID] = trimmed
        revision += 1
        return true
    }

    func hasAnyAPIKey(providers: [ProviderSetting]) -> Bool {
        _ = revision
        return providers.contains { !$0.requiresAPIKey || !apiKey(for: $0).isEmpty }
    }

    func isProviderConfigured(_ provider: ProviderSetting) -> Bool {
        _ = revision
        guard provider.enabled else { return false }
        let base = provider.wireBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = provider.resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        return !base.isEmpty && !model.isEmpty && (!provider.requiresAPIKey || !key.isEmpty)
    }

    /// 供应方列表变化（新增/覆盖）后把缓存补齐。已有缓存不重复读钥匙串。
    func refresh(providers: [ProviderSetting]) {
        for provider in providers {
            let account = keyAccount(for: provider)
            if apiKeyCache[account] == nil {
                apiKeyCache[account] = Keychain.get(Keychain.account(for: account)) ?? ""
            }
            if provider.kind == .openAICompatible {
                if apiKeyCache[provider.id] == nil {
                    apiKeyCache[provider.id] = Keychain.get(Keychain.account(for: provider.id)) ?? ""
                }
                for preset in OpenAICompatiblePreset.allCases where preset != .custom {
                    let presetAccount = "\(provider.id).\(preset.rawValue)"
                    if apiKeyCache[presetAccount] == nil {
                        apiKeyCache[presetAccount] = Keychain.get(Keychain.account(for: presetAccount)) ?? ""
                    }
                }
            }
        }
    }

    /// 仅更新内存缓存，不触碰 Keychain；供模拟器测试供应方使用。
    func setEphemeralAPIKey(_ key: String, for providerID: String) {
        apiKeyCache[providerID] = key
    }

    func makeClient(
        for provider: ProviderSetting?,
        apiKeyOverride: String? = nil,
        onUsage: @escaping @Sendable (LLMUsageRecord) -> Void = { _ in }
    ) throws -> any LLMClient {
        guard let provider else {
            throw LLMError.notConfigured
        }
        let key = apiKeyOverride ?? apiKey(for: provider)
        return try LLMClientFactory.makeClient(
            for: provider,
            apiKey: key,
            onUsage: onUsage
        )
    }
}
