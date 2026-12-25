import Foundation
import os

/// `/models` 接口下发的模型思考能力元数据。
struct RemoteThinkingSpec: Codable, Equatable {
    var supportsReasoning: Bool
    var levels: [ThinkingLevel]?
    var canDisable: Bool?
}

/// 运行时模型能力缓存：持久化 `/models` 接口返回的思考能力（线程安全）。
final class ModelThinkingCache: @unchecked Sendable {
    static let shared = ModelThinkingCache()

    private static let fileName = AppRuntimeIdentity.thinkingCacheFileName
    private let ioQueue = DispatchQueue(label: AppRuntimeIdentity.thinkingCacheQueueLabel, qos: .utility)
    private let fileURL: URL
    private let specMap: OSAllocatedUnfairLock<[String: RemoteThinkingSpec]>

    init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL
        let loaded: [String: RemoteThinkingSpec]
        if let data = try? Data(contentsOf: resolvedURL),
           let saved = try? JSONDecoder().decode([String: RemoteThinkingSpec].self, from: data) {
            loaded = saved
        } else {
            loaded = [:]
        }
        self.fileURL = resolvedURL
        self.specMap = OSAllocatedUnfairLock(initialState: loaded)
    }

    func record(providerID: String, model: String, spec: RemoteThinkingSpec) {
        recordBatch(providerID: providerID, specs: [model: spec], replaceProvider: false)
    }

    func recordBatch(
        providerID: String,
        specs: [String: RemoteThinkingSpec],
        replaceProvider: Bool = true
    ) {
        let prefix = "\(providerID)|"
        specMap.withLock { map in
            var changed = false
            if replaceProvider {
                let previousCount = map.count
                map = map.filter { !$0.key.hasPrefix(prefix) }
                if map.count != previousCount {
                    changed = true
                }
            }
            for (model, spec) in specs {
                let key = Self.cacheKey(providerID: providerID, model: model)
                if map[key] != spec {
                    map[key] = spec
                    changed = true
                }
            }
            if changed {
                enqueuePersist(map)
            }
        }
    }

    func hasCachedSpecs(providerID: String) -> Bool {
        let prefix = "\(providerID)|"
        return specMap.withLock { map in
            map.keys.contains { $0.hasPrefix(prefix) }
        }
    }

    func spec(providerID: String, model: String) -> RemoteThinkingSpec? {
        let key = Self.cacheKey(providerID: providerID, model: model)
        return specMap.withLock { map in
            map[key]
        }
    }

    private static var defaultFileURL: URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return directory.appendingPathComponent(fileName)
    }

    /// 调用方需持有 `specMap` 锁，保证后台写盘顺序与内存状态变更顺序一致。
    private func enqueuePersist(_ snapshot: [String: RemoteThinkingSpec]) {
        let url = fileURL
        ioQueue.async {
            guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? encoded.write(to: url, options: .atomic)
        }
    }

    private static func cacheKey(providerID: String, model: String) -> String {
        "\(providerID)|\(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }
}

/// 从 `/models` 响应提取模型列表并同步匹配思考能力。
enum RemoteModelMetadataExtractor {
    private static let reasoningParamTokens: Set<String> = [
        "reasoning", "include_reasoning", "thinking", "reasoning_effort",
    ]

    static func parseOpenAIStyleModels(from data: Data, providerID: String) throws -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(list, idTransform: { $0["id"] as? String }, providerID: providerID)
    }

    static func parseGeminiModels(from data: Data, providerID: String) throws -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["models"] as? [[String: Any]] else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(
            list,
            idTransform: { item in
                guard let name = item["name"] as? String else { return nil }
                return name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            },
            providerID: providerID
        )
    }

    private static func extractList(
        _ items: [[String: Any]],
        idTransform: ([String: Any]) -> String?,
        providerID: String
    ) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        var specs: [String: RemoteThinkingSpec] = [:]
        for item in items {
            guard let raw = idTransform(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if let spec = extractSpec(from: item) {
                specs[raw] = spec
            }
            if seen.insert(raw).inserted {
                ids.append(raw)
            }
        }
        ModelThinkingCache.shared.recordBatch(providerID: providerID, specs: specs)
        return ids.sorted()
    }

    static func extractSpec(from item: [String: Any]) -> RemoteThinkingSpec? {
        let capabilities = item["capabilities"] as? [String: Any]
        let thinkingObj = item["thinking"] as? [String: Any]
        let reasoningObj = item["reasoning"] as? [String: Any]
        let capThinking = capabilities?["thinking"] as? [String: Any]
        let capEffort = capabilities?["effort"] as? [String: Any]

        let supportedParams = item["supported_parameters"] as? [String]
        let loweredParams = Set((supportedParams ?? []).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let paramsMentionReasoning = !loweredParams.isDisjoint(with: reasoningParamTokens)
        var supportsReasoning: Bool?
        if paramsMentionReasoning {
            supportsReasoning = true
        }
        if supportsReasoning == nil {
            supportsReasoning = firstBool(
                in: [item, capabilities, thinkingObj, reasoningObj],
                keys: ["thinking", "reasoning", "supports_thinking", "supports_reasoning", "supported", "enabled"]
            )
        }

        let mandatory = firstBool(in: [reasoningObj, thinkingObj, item], keys: ["mandatory"])
        var canDisable: Bool?
        if let mandatory {
            if mandatory {
                canDisable = false
                supportsReasoning = true
            } else {
                canDisable = true
            }
        }

        if let reasoningObj,
           supportsReasoning == nil,
           ["supported_efforts", "default_effort", "default_enabled", "mandatory", "supports_max_tokens"]
               .contains(where: { reasoningObj[$0] != nil }) {
            supportsReasoning = true
        }

        if let capSupported = capThinking?["supported"] as? Bool {
            supportsReasoning = capSupported
        }
        if let disabledSupported = ((capThinking?["types"] as? [String: Any])?["disabled"] as? [String: Any])?["supported"] as? Bool {
            canDisable = disabledSupported
        }

        var levelSet = Set<ThinkingLevel>()
        if let capEffort {
            for (key, value) in capEffort {
                guard let level = ThinkingLevel.parse(key), level != .off else { continue }
                let isSupported = (value as? Bool == true)
                    || ((value as? [String: Any])?["supported"] as? Bool == true)
                if isSupported {
                    levelSet.insert(level)
                }
            }
            if !levelSet.isEmpty {
                supportsReasoning = true
            }
        }

        let rawEfforts = firstStringArray(
            in: [item, capabilities, thinkingObj, reasoningObj],
            keys: [
                "supported_efforts", "thinking_levels", "reasoning_efforts",
                "supported_reasoning_efforts", "levels", "efforts",
            ]
        )
        if let rawEfforts, !rawEfforts.isEmpty {
            for raw in rawEfforts {
                guard let level = ThinkingLevel.parse(raw) else { continue }
                if level == .off {
                    if mandatory != true {
                        canDisable = true
                    }
                } else {
                    levelSet.insert(level)
                }
            }
            if !levelSet.isEmpty {
                supportsReasoning = true
            }
        }

        let hasRichMetadata = reasoningObj != nil
            || capThinking != nil
            || capEffort != nil
            || rawEfforts != nil
        if supportedParams != nil, !paramsMentionReasoning, !hasRichMetadata {
            supportsReasoning = false
        }

        guard let supports = supportsReasoning else { return nil }
        var parsedLevels: [ThinkingLevel]?
        if !levelSet.isEmpty {
            parsedLevels = levelSet.sorted { $0.rank < $1.rank }
        }
        return RemoteThinkingSpec(supportsReasoning: supports, levels: parsedLevels, canDisable: canDisable)
    }

    private static func firstBool(in dicts: [[String: Any]?], keys: [String]) -> Bool? {
        dicts.lazy.compactMap { $0 }.compactMap { dict in
            keys.lazy.compactMap { dict[$0] as? Bool }.first
        }.first
    }

    private static func firstStringArray(in dicts: [[String: Any]?], keys: [String]) -> [String]? {
        dicts.lazy.compactMap { $0 }.compactMap { dict in
            keys.lazy.compactMap { dict[$0] as? [String] }.first
        }.first
    }
}
