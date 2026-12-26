import CoreModelKit
import Foundation

/// `/models` 接口下发的模型思考能力元数据。
public struct RemoteThinkingSpec: Codable, Equatable, Sendable {
    public var supportsReasoning: Bool
    public var levels: [ThinkingLevel]?
    public var canDisable: Bool?

    public init(supportsReasoning: Bool, levels: [ThinkingLevel]? = nil, canDisable: Bool? = nil) {
        self.supportsReasoning = supportsReasoning
        self.levels = levels
        self.canDisable = canDisable
    }
}

/// 运行时模型能力缓存：持久化 `/models` 接口返回的思考能力（线程安全）。
public final class ModelThinkingCache: Sendable {
    public static let shared = ModelThinkingCache()

    private static let configuredFileName = LockedState<String>(
        initialState: "model_thinking_specs.json"
    )

    /// `queueLabel` 保留应用层既有配置签名；落盘改由后台 `Task` 串行排空，不再创建专用串行队列。
    public static func configure(fileName: String, queueLabel: String) {
        _ = queueLabel
        configuredFileName.withLock { $0 = fileName }
    }

    private struct PersistedSnapshot: Codable, Equatable, Sendable {
        var specs: [String: RemoteThinkingSpec]
        var contextWindows: [String: Int]
    }

    private struct State: Sendable {
        var specs: [String: RemoteThinkingSpec]
        var contextWindows: [String: Int]
        var pendingSnapshot: PersistedSnapshot?
        var isPersisting = false
    }

    private let fileURL: URL
    private let state: LockedState<State>

    public init(fileURL: URL? = nil) {
        let fileName = Self.configuredFileName.withLock { $0 }
        let resolvedURL = fileURL ?? Self.defaultFileURL(fileName: fileName)
        let loaded: PersistedSnapshot
        if let data = try? Data(contentsOf: resolvedURL),
           let saved = try? JSONDecoder().decode(PersistedSnapshot.self, from: data) {
            loaded = saved
        } else {
            loaded = PersistedSnapshot(specs: [:], contextWindows: [:])
        }
        self.fileURL = resolvedURL
        self.state = LockedState(
            initialState: State(specs: loaded.specs, contextWindows: loaded.contextWindows)
        )
    }

    public func record(providerID: String, model: String, spec: RemoteThinkingSpec) {
        recordBatch(providerID: providerID, specs: [model: spec], replaceProvider: false)
    }

    public func recordBatch(
        providerID: String,
        specs: [String: RemoteThinkingSpec],
        contextWindows: [String: Int] = [:],
        replaceProvider: Bool = true
    ) {
        let prefix = "\(providerID)|"
        var shouldStartPersist = false
        state.withLock { state in
            var changed = false
            if replaceProvider {
                let previousSpecCount = state.specs.count
                state.specs = state.specs.filter { !$0.key.hasPrefix(prefix) }
                if state.specs.count != previousSpecCount {
                    changed = true
                }
                let previousWindowCount = state.contextWindows.count
                state.contextWindows = state.contextWindows.filter { !$0.key.hasPrefix(prefix) }
                if state.contextWindows.count != previousWindowCount {
                    changed = true
                }
            }
            for (model, spec) in specs {
                let key = Self.cacheKey(providerID: providerID, model: model)
                if state.specs[key] != spec {
                    state.specs[key] = spec
                    changed = true
                }
            }
            for (model, window) in contextWindows where window >= 1024 {
                let key = Self.cacheKey(providerID: providerID, model: model)
                if state.contextWindows[key] != window {
                    state.contextWindows[key] = window
                    changed = true
                }
            }
            if changed {
                state.pendingSnapshot = PersistedSnapshot(
                    specs: state.specs,
                    contextWindows: state.contextWindows
                )
                if !state.isPersisting {
                    state.isPersisting = true
                    shouldStartPersist = true
                }
            }
        }
        if shouldStartPersist {
            drainPendingSnapshots()
        }
    }

    public func hasCachedSpecs(providerID: String) -> Bool {
        let prefix = "\(providerID)|"
        return state.withLock { state in
            state.specs.keys.contains { $0.hasPrefix(prefix) }
        }
    }

    public func spec(providerID: String, model: String) -> RemoteThinkingSpec? {
        let key = Self.cacheKey(providerID: providerID, model: model)
        return state.withLock { state in
            state.specs[key]
        }
    }

    public func contextWindow(providerID: String, model: String) -> Int? {
        let key = Self.cacheKey(providerID: providerID, model: model)
        return state.withLock { state in
            state.contextWindows[key]
        }
    }

    private static func defaultFileURL(fileName: String) -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return directory.appendingPathComponent(fileName)
    }

    /// 后台任务串行排空最新快照；同一时刻仅存在一个排空循环，写盘期间不持有状态锁。
    private func drainPendingSnapshots() {
        Task.detached(priority: .utility) { [self] in
            while let snapshot = takePendingSnapshot() {
                Self.write(snapshot, to: fileURL)
            }
        }
    }

    private func takePendingSnapshot() -> PersistedSnapshot? {
        state.withLock { state in
            guard let snapshot = state.pendingSnapshot else {
                state.isPersisting = false
                return nil
            }
            state.pendingSnapshot = nil
            return snapshot
        }
    }

    private static func write(_ snapshot: PersistedSnapshot, to url: URL) {
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? encoded.write(to: url, options: .atomic)
    }

    private static func cacheKey(providerID: String, model: String) -> String {
        "\(providerID)|\(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }
}

/// 从 `/models` 响应提取模型列表并同步匹配思考能力。
public enum RemoteModelMetadataExtractor {
    private static let reasoningParamTokens: Set<String> = [
        "reasoning", "include_reasoning", "thinking", "reasoning_effort",
    ]

    private struct ReasoningResolution {
        var supportsReasoning: Bool?
        var canDisable: Bool?
        var levels: Set<ThinkingLevel> = []
    }

    public static func parseOpenAIStyleModels(
        from data: Data,
        providerID: String,
        cache: ModelThinkingCache = .shared
    ) throws -> [String] {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let list = root["data"]?.arrayValue else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(
            list,
            idTransform: { $0["id"]?.stringValue },
            providerID: providerID,
            cache: cache
        )
    }

    public static func parseGeminiModels(
        from data: Data,
        providerID: String,
        cache: ModelThinkingCache = .shared
    ) throws -> [String] {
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
            providerID: providerID,
            cache: cache
        )
    }

    private static func extractList(
        _ items: [JSONValue],
        idTransform: (JSONValue) -> String?,
        providerID: String,
        cache: ModelThinkingCache
    ) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        var specs: [String: RemoteThinkingSpec] = [:]
        var contextWindows: [String: Int] = [:]
        for item in items {
            guard let raw = idTransform(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if let spec = extractSpec(from: item) {
                specs[raw] = spec
            }
            if let window = extractContextWindow(from: item) {
                contextWindows[raw] = window
            }
            if seen.insert(raw).inserted {
                ids.append(raw)
            }
        }
        cache.recordBatch(
            providerID: providerID,
            specs: specs,
            contextWindows: contextWindows
        )
        return ids.sorted()
    }

    /// 从上游 `/models` 单条模型记录中提取上下文窗口长度（token）。
    public static func extractContextWindow(from item: JSONValue) -> Int? {
        let candidates: [Int?] = [
            item["context_length"]?.intValue,
            item["context_window"]?.intValue,
            item["max_context_length"]?.intValue,
            item["max_input_tokens"]?.intValue,
            item["inputTokenLimit"]?.intValue,
            item["input_token_limit"]?.intValue,
            item["top_provider"]?["context_length"]?.intValue,
            item["capabilities"]?["context_window"]?.intValue,
        ]
        return candidates.compactMap { $0 }.first { $0 >= 1024 }
    }

    public static func extractSpec(from item: JSONValue) -> RemoteThinkingSpec? {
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
