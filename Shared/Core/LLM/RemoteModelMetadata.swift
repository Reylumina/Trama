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
        let snapshot: [String: RemoteThinkingSpec]? = specMap.withLock { map in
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
                return map
            }
            return nil
        }
        if let snapshot {
            enqueuePersist(snapshot)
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

    /// 在锁外派发后台串行写盘；快照已拷贝，写盘期间不持有 `specMap` 锁。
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

    private struct ReasoningResolution {
        var supportsReasoning: Bool?
        var canDisable: Bool?
        var levels: Set<ThinkingLevel> = []
    }

    static func parseOpenAIStyleModels(from data: Data, providerID: String) throws -> [String] {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let list = root["data"]?.arrayValue else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(list, idTransform: { $0["id"]?.stringValue }, providerID: providerID)
    }

    static func parseGeminiModels(from data: Data, providerID: String) throws -> [String] {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let list = root["models"]?.arrayValue else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(
            list,
            idTransform: { item in
                guard let name = item["name"]?.stringValue else { return nil }
                return name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            },
            providerID: providerID
        )
    }

    private static func extractList(
        _ items: [JSONValue],
        idTransform: (JSONValue) -> String?,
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

    static func extractSpec(from item: JSONValue) -> RemoteThinkingSpec? {
        let capabilities = item["capabilities"]?.objectValue
        let thinkingObj = item["thinking"]?.objectValue
        let reasoningObj = item["reasoning"]?.objectValue
        let capThinking = capabilities?["thinking"]?.objectValue
        let capEffort = capabilities?["effort"]?.objectValue

        let supportedParams = stringArray(from: item["supported_parameters"])
        let loweredParams = Set((supportedParams ?? []).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let paramsMentionReasoning = !loweredParams.isDisjoint(with: reasoningParamTokens)
        let mandatory = firstBool(
            in: [reasoningObj, thinkingObj, item.objectValue],
            keys: ["mandatory"]
        )
        let rawEfforts = firstStringArray(
            in: [item.objectValue, capabilities, thinkingObj, reasoningObj],
            keys: [
                "supported_efforts", "thinking_levels", "reasoning_efforts",
                "supported_reasoning_efforts", "levels", "efforts",
            ]
        )

        let hasRichMetadata = reasoningObj != nil
            || capThinking != nil
            || capEffort != nil
            || rawEfforts != nil

        var resolution = ReasoningResolution(
            supportsReasoning: paramsMentionReasoning ? true : nil,
            canDisable: nil
        )
        applyFallbackReasoningFlag(
            &resolution,
            dicts: [item.objectValue, capabilities, thinkingObj, reasoningObj]
        )
        applyMandatory(mandatory, to: &resolution)
        applyReasoningObjectSignal(reasoningObj, to: &resolution)
        applyCapabilitySignals(capThinking, to: &resolution)
        applyCapEffort(capEffort, to: &resolution)
        applyRawEfforts(rawEfforts, mandatory: mandatory, to: &resolution)
        gateOnSupportedParameters(
            supportedParams: supportedParams,
            paramsMentionReasoning: paramsMentionReasoning,
            hasRichMetadata: hasRichMetadata,
            to: &resolution
        )

        guard let supportsReasoning = resolution.supportsReasoning else { return nil }
        let parsedLevels = resolution.levels.isEmpty
            ? nil
            : resolution.levels.sorted { $0.rank < $1.rank }
        return RemoteThinkingSpec(
            supportsReasoning: supportsReasoning,
            levels: parsedLevels,
            canDisable: resolution.canDisable
        )
    }

    private static func applyFallbackReasoningFlag(
        _ resolution: inout ReasoningResolution,
        dicts: [[String: JSONValue]?]
    ) {
        guard resolution.supportsReasoning == nil else { return }
        resolution.supportsReasoning = firstBool(
            in: dicts,
            keys: ["thinking", "reasoning", "supports_thinking", "supports_reasoning", "supported", "enabled"]
        )
    }

    private static func applyMandatory(
        _ mandatory: Bool?,
        to resolution: inout ReasoningResolution
    ) {
        guard let mandatory else { return }
        if mandatory {
            resolution.canDisable = false
            resolution.supportsReasoning = true
        } else {
            resolution.canDisable = true
        }
    }

    private static func applyReasoningObjectSignal(
        _ reasoningObj: [String: JSONValue]?,
        to resolution: inout ReasoningResolution
    ) {
        guard let reasoningObj, resolution.supportsReasoning == nil else { return }
        let richKeys = [
            "supported_efforts", "default_effort", "default_enabled", "mandatory", "supports_max_tokens",
        ]
        if richKeys.contains(where: { reasoningObj[$0] != nil }) {
            resolution.supportsReasoning = true
        }
    }

    private static func applyCapabilitySignals(
        _ capThinking: [String: JSONValue]?,
        to resolution: inout ReasoningResolution
    ) {
        guard let capThinking else { return }
        if let capSupported = capThinking["supported"]?.boolValue {
            resolution.supportsReasoning = capSupported
        }
        if let disabledSupported = capThinking["types"]?["disabled"]?["supported"]?.boolValue {
            resolution.canDisable = disabledSupported
        }
    }

    private static func applyCapEffort(
        _ capEffort: [String: JSONValue]?,
        to resolution: inout ReasoningResolution
    ) {
        guard let capEffort else { return }
        for (key, value) in capEffort {
            guard let level = ThinkingLevel.parse(key), level != .off else { continue }
            let isSupported = value.boolValue == true
                || value["supported"]?.boolValue == true
            if isSupported {
                resolution.levels.insert(level)
            }
        }
        if !resolution.levels.isEmpty {
            resolution.supportsReasoning = true
        }
    }

    private static func applyRawEfforts(
        _ rawEfforts: [String]?,
        mandatory: Bool?,
        to resolution: inout ReasoningResolution
    ) {
        guard let rawEfforts, !rawEfforts.isEmpty else { return }
        for raw in rawEfforts {
            guard let level = ThinkingLevel.parse(raw) else { continue }
            if level == .off {
                if mandatory != true {
                    resolution.canDisable = true
                }
            } else {
                resolution.levels.insert(level)
            }
        }
        if !resolution.levels.isEmpty {
            resolution.supportsReasoning = true
        }
    }

    private static func gateOnSupportedParameters(
        supportedParams: [String]?,
        paramsMentionReasoning: Bool,
        hasRichMetadata: Bool,
        to resolution: inout ReasoningResolution
    ) {
        guard supportedParams != nil, !paramsMentionReasoning, !hasRichMetadata else { return }
        resolution.supportsReasoning = false
    }

    private static func firstBool(in dicts: [[String: JSONValue]?], keys: [String]) -> Bool? {
        dicts.lazy.compactMap { $0 }.compactMap { dict in
            keys.lazy.compactMap { dict[$0]?.boolValue }.first
        }.first
    }

    private static func firstStringArray(in dicts: [[String: JSONValue]?], keys: [String]) -> [String]? {
        dicts.lazy.compactMap { $0 }.compactMap { dict in
            keys.lazy.compactMap { stringArray(from: dict[$0]) }.first
        }.first
    }

    private static func stringArray(from value: JSONValue?) -> [String]? {
        guard let array = value?.arrayValue else { return nil }
        let strings = array.compactMap(\.stringValue)
        return strings.count == array.count ? strings : nil
    }
}
