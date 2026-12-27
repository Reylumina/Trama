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

/// 运行时模型能力缓存：持久化 `/models` 接口返回的思考能力与上下文窗口（线程安全）。
public final class ModelThinkingCache: Sendable {
    public static let shared = ModelThinkingCache()

    private struct PersistedSnapshot: Codable, Equatable, Sendable {
        var specs: [String: RemoteThinkingSpec]
        var contextWindows: [String: Int]
    }

    private struct State: Sendable {
        var specs: [String: RemoteThinkingSpec]
        var contextWindows: [String: Int]
    }

    private actor PersistenceWriter {
        private let fileURL: URL
        private var pendingSnapshot: PersistedSnapshot?
        private var activeTask: Task<Void, Never>?

        init(fileURL: URL) {
            self.fileURL = fileURL
        }

        func enqueue(_ snapshot: PersistedSnapshot) {
            pendingSnapshot = snapshot
            if activeTask == nil {
                activeTask = Task(priority: .utility) { [weak self] in
                    await self?.drainLoop()
                }
            }
        }

        func flush() async {
            while let task = activeTask {
                await task.value
            }
        }

        private func drainLoop() async {
            while let snapshot = pendingSnapshot {
                pendingSnapshot = nil
                ModelThinkingCache.write(snapshot, to: fileURL)
            }
            activeTask = nil
        }
    }

    private let fileURL: URL
    private let state: LockedState<State>
    private let writer: PersistenceWriter
    private let pendingEnqueueTask = LockedState<Task<Void, Never>?>(initialState: nil)

    public init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL(fileName: "model_thinking_specs.json")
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
        self.writer = PersistenceWriter(fileURL: resolvedURL)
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
        let snapshotToWrite: PersistedSnapshot? = state.withLock { state in
            let nextSpecs = Self.updatedSlice(
                existing: state.specs,
                prefix: prefix,
                incoming: specs,
                replaceProvider: replaceProvider
            )
            let filteredWindows = contextWindows.filter { $0.value >= 1024 }
            let nextWindows = Self.updatedSlice(
                existing: state.contextWindows,
                prefix: prefix,
                incoming: filteredWindows,
                replaceProvider: replaceProvider
            )
            guard nextSpecs != state.specs || nextWindows != state.contextWindows else {
                return nil
            }
            state.specs = nextSpecs
            state.contextWindows = nextWindows
            return PersistedSnapshot(
                specs: nextSpecs,
                contextWindows: nextWindows
            )
        }
        if let snapshotToWrite {
            let writer = self.writer
            pendingEnqueueTask.withLock { previous in
                let prior = previous
                let next = Task(priority: .utility) {
                    if let prior { await prior.value }
                    await writer.enqueue(snapshotToWrite)
                }
                previous = next
            }
        }
    }

    private static func updatedSlice<V: Equatable>(
        existing: [String: V],
        prefix: String,
        incoming: [String: V],
        replaceProvider: Bool
    ) -> [String: V] {
        var next = replaceProvider
            ? existing.filter { !$0.key.hasPrefix(prefix) }
            : existing
        for (model, value) in incoming {
            let key = "\(prefix)\(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            next[key] = value
        }
        return next
    }

    /// 等待所有挂起的缓存写盘完成，供测试与生命周期收尾使用。
    public func flush() async {
        let enqueue = pendingEnqueueTask.withLock { $0 }
        await enqueue?.value
        await writer.flush()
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

/// `/models` 响应纯解析结果，不含任何全局缓存写入副作用。
public struct ExtractedModelList: Sendable, Equatable {
    public var ids: [String]
    public var specs: [String: RemoteThinkingSpec]
    public var contextWindows: [String: Int]

    public init(
        ids: [String],
        specs: [String: RemoteThinkingSpec] = [:],
        contextWindows: [String: Int] = [:]
    ) {
        self.ids = ids
        self.specs = specs
        self.contextWindows = contextWindows
    }
}

/// 从 `/models` 响应纯解码模型列表、思考能力与上下文窗口。
public enum RemoteModelMetadataExtractor {
    private static let reasoningParamTokens: Set<String> = [
        "reasoning", "include_reasoning", "thinking", "reasoning_effort",
    ]

    private struct ReasoningResolution {
        var supportsReasoning: Bool?
        var canDisable: Bool?
        var levels: Set<ThinkingLevel> = []
    }

    // MARK: - 轻量 Decodable 线格式（避免 JSONValue 多分支试错解码抛错）

    private struct OpenAIModelsEnvelope: Decodable {
        let data: [LenientModelRecord]
    }

    private struct GeminiModelsEnvelope: Decodable {
        let models: [LenientModelRecord]
    }

    /// 容错包裹器：单条模型记录存在非预期字段类型时仅跳过该条，避免整份 `/models` 列表解码失败。
    private struct LenientModelRecord: Decodable {
        let value: ModelRecord?

        init(from decoder: Decoder) throws {
            self.value = try? ModelRecord(from: decoder)
        }
    }

    private struct TopProviderRecord: Decodable {
        let context_length: Int?

        private enum CodingKeys: String, CodingKey {
            case context_length
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.context_length = try? c.decodeIfPresent(Int.self, forKey: .context_length)
        }
    }

    private struct EffortSupportValue: Decodable {
        let boolValue: Bool?
        let supported: Bool?

        private enum CodingKeys: String, CodingKey {
            case supported
        }

        init(from decoder: Decoder) throws {
            if let container = try? decoder.singleValueContainer(),
               let flag = try? container.decode(Bool.self) {
                self.boolValue = flag
                self.supported = nil
                return
            }
            if let keyed = try? decoder.container(keyedBy: CodingKeys.self) {
                self.boolValue = nil
                self.supported = try? keyed.decodeIfPresent(Bool.self, forKey: .supported)
                return
            }
            self.boolValue = nil
            self.supported = nil
        }

        var isSupported: Bool {
            boolValue == true || supported == true
        }
    }

    private struct CapThinkingDisabledRecord: Decodable {
        let supported: Bool?

        private enum CodingKeys: String, CodingKey {
            case supported
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.supported = try? c.decodeIfPresent(Bool.self, forKey: .supported)
        }
    }

    private struct CapThinkingTypesRecord: Decodable {
        let disabled: CapThinkingDisabledRecord?

        private enum CodingKeys: String, CodingKey {
            case disabled
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.disabled = try? c.decodeIfPresent(CapThinkingDisabledRecord.self, forKey: .disabled)
        }
    }

    private struct CapThinkingRecord: Decodable {
        let supported: Bool?
        let types: CapThinkingTypesRecord?

        private enum CodingKeys: String, CodingKey {
            case supported, types
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.supported = try? c.decodeIfPresent(Bool.self, forKey: .supported)
            self.types = try? c.decodeIfPresent(CapThinkingTypesRecord.self, forKey: .types)
        }
    }

    private struct CapabilitiesRecord: Decodable, EffortListProviding {
        let context_window: Int?
        let thinking: CapThinkingRecord?
        let effort: [String: EffortSupportValue]?
        let supported_efforts: [String]?
        let thinking_levels: [String]?
        let reasoning_efforts: [String]?
        let supported_reasoning_efforts: [String]?
        let levels: [String]?
        let efforts: [String]?

        private enum CodingKeys: String, CodingKey {
            case context_window, thinking, effort
            case supported_efforts, thinking_levels, reasoning_efforts, supported_reasoning_efforts
            case levels, efforts
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.context_window = try? c.decodeIfPresent(Int.self, forKey: .context_window)
            self.thinking = try? c.decodeIfPresent(CapThinkingRecord.self, forKey: .thinking)
            self.effort = try? c.decodeIfPresent([String: EffortSupportValue].self, forKey: .effort)
            self.supported_efforts = try? c.decodeIfPresent([String].self, forKey: .supported_efforts)
            self.thinking_levels = try? c.decodeIfPresent([String].self, forKey: .thinking_levels)
            self.reasoning_efforts = try? c.decodeIfPresent([String].self, forKey: .reasoning_efforts)
            self.supported_reasoning_efforts = try? c.decodeIfPresent([String].self, forKey: .supported_reasoning_efforts)
            self.levels = try? c.decodeIfPresent([String].self, forKey: .levels)
            self.efforts = try? c.decodeIfPresent([String].self, forKey: .efforts)
        }
    }

    private struct ReasoningFlagOrObject: Decodable, EffortListProviding {
        let boolValue: Bool?
        let isJSONObject: Bool
        let supported: Bool?
        let enabled: Bool?
        let mandatory: Bool?
        let default_effort: String?
        let default_enabled: Bool?
        let supports_max_tokens: Bool?
        let supported_efforts: [String]?
        let thinking_levels: [String]?
        let reasoning_efforts: [String]?
        let supported_reasoning_efforts: [String]?
        let levels: [String]?
        let efforts: [String]?

        private enum CodingKeys: String, CodingKey {
            case supported, enabled, mandatory, default_effort, default_enabled, supports_max_tokens
            case supported_efforts, thinking_levels, reasoning_efforts, supported_reasoning_efforts
            case levels, efforts
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let flag = try? single.decode(Bool.self) {
                self.boolValue = flag
                self.isJSONObject = false
                self.supported = nil
                self.enabled = nil
                self.mandatory = nil
                self.default_effort = nil
                self.default_enabled = nil
                self.supports_max_tokens = nil
                self.supported_efforts = nil
                self.thinking_levels = nil
                self.reasoning_efforts = nil
                self.supported_reasoning_efforts = nil
                self.levels = nil
                self.efforts = nil
                return
            }
            if let keyed = try? decoder.container(keyedBy: CodingKeys.self) {
                self.boolValue = nil
                self.isJSONObject = true
                self.supported = try? keyed.decodeIfPresent(Bool.self, forKey: .supported)
                self.enabled = try? keyed.decodeIfPresent(Bool.self, forKey: .enabled)
                self.mandatory = try? keyed.decodeIfPresent(Bool.self, forKey: .mandatory)
                self.default_effort = try? keyed.decodeIfPresent(String.self, forKey: .default_effort)
                self.default_enabled = try? keyed.decodeIfPresent(Bool.self, forKey: .default_enabled)
                self.supports_max_tokens = try? keyed.decodeIfPresent(Bool.self, forKey: .supports_max_tokens)
                self.supported_efforts = try? keyed.decodeIfPresent([String].self, forKey: .supported_efforts)
                self.thinking_levels = try? keyed.decodeIfPresent([String].self, forKey: .thinking_levels)
                self.reasoning_efforts = try? keyed.decodeIfPresent([String].self, forKey: .reasoning_efforts)
                self.supported_reasoning_efforts = try? keyed.decodeIfPresent([String].self, forKey: .supported_reasoning_efforts)
                self.levels = try? keyed.decodeIfPresent([String].self, forKey: .levels)
                self.efforts = try? keyed.decodeIfPresent([String].self, forKey: .efforts)
                return
            }
            self.boolValue = nil
            self.isJSONObject = false
            self.supported = nil
            self.enabled = nil
            self.mandatory = nil
            self.default_effort = nil
            self.default_enabled = nil
            self.supports_max_tokens = nil
            self.supported_efforts = nil
            self.thinking_levels = nil
            self.reasoning_efforts = nil
            self.supported_reasoning_efforts = nil
            self.levels = nil
            self.efforts = nil
        }

        var isObjectPresent: Bool { isJSONObject }

        var hasRichReasoningKeys: Bool {
            supported_efforts != nil
                || default_effort != nil
                || default_enabled != nil
                || mandatory != nil
                || supports_max_tokens != nil
        }

    }

    private struct ModelRecord: Decodable, EffortListProviding {
        let id: String?
        let name: String?
        let context_length: Int?
        let context_window: Int?
        let max_context_length: Int?
        let max_input_tokens: Int?
        let inputTokenLimit: Int?
        let input_token_limit: Int?
        let top_provider: TopProviderRecord?
        let capabilities: CapabilitiesRecord?
        let thinking: ReasoningFlagOrObject?
        let reasoning: ReasoningFlagOrObject?
        let supports_thinking: Bool?
        let supports_reasoning: Bool?
        let supported_parameters: [String]?
        let mandatory: Bool?
        let supported_efforts: [String]?
        let thinking_levels: [String]?
        let reasoning_efforts: [String]?
        let supported_reasoning_efforts: [String]?
        let levels: [String]?
        let efforts: [String]?

        private enum CodingKeys: String, CodingKey {
            case id, name, context_length, context_window, max_context_length, max_input_tokens
            case inputTokenLimit, input_token_limit, top_provider, capabilities
            case thinking, reasoning, supports_thinking, supports_reasoning, supported_parameters
            case mandatory, supported_efforts, thinking_levels, reasoning_efforts
            case supported_reasoning_efforts, levels, efforts
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try? c.decodeIfPresent(String.self, forKey: .id)
            self.name = try? c.decodeIfPresent(String.self, forKey: .name)
            self.context_length = try? c.decodeIfPresent(Int.self, forKey: .context_length)
            self.context_window = try? c.decodeIfPresent(Int.self, forKey: .context_window)
            self.max_context_length = try? c.decodeIfPresent(Int.self, forKey: .max_context_length)
            self.max_input_tokens = try? c.decodeIfPresent(Int.self, forKey: .max_input_tokens)
            self.inputTokenLimit = try? c.decodeIfPresent(Int.self, forKey: .inputTokenLimit)
            self.input_token_limit = try? c.decodeIfPresent(Int.self, forKey: .input_token_limit)
            self.top_provider = try? c.decodeIfPresent(TopProviderRecord.self, forKey: .top_provider)
            self.capabilities = try? c.decodeIfPresent(CapabilitiesRecord.self, forKey: .capabilities)
            self.thinking = try? c.decodeIfPresent(ReasoningFlagOrObject.self, forKey: .thinking)
            self.reasoning = try? c.decodeIfPresent(ReasoningFlagOrObject.self, forKey: .reasoning)
            self.supports_thinking = try? c.decodeIfPresent(Bool.self, forKey: .supports_thinking)
            self.supports_reasoning = try? c.decodeIfPresent(Bool.self, forKey: .supports_reasoning)
            self.supported_parameters = try? c.decodeIfPresent([String].self, forKey: .supported_parameters)
            self.mandatory = try? c.decodeIfPresent(Bool.self, forKey: .mandatory)
            self.supported_efforts = try? c.decodeIfPresent([String].self, forKey: .supported_efforts)
            self.thinking_levels = try? c.decodeIfPresent([String].self, forKey: .thinking_levels)
            self.reasoning_efforts = try? c.decodeIfPresent([String].self, forKey: .reasoning_efforts)
            self.supported_reasoning_efforts = try? c.decodeIfPresent([String].self, forKey: .supported_reasoning_efforts)
            self.levels = try? c.decodeIfPresent([String].self, forKey: .levels)
            self.efforts = try? c.decodeIfPresent([String].self, forKey: .efforts)
        }

        var extractedContextWindow: Int? {
            let candidates: [Int?] = [
                context_length,
                context_window,
                max_context_length,
                max_input_tokens,
                inputTokenLimit,
                input_token_limit,
                top_provider?.context_length,
                capabilities?.context_window,
            ]
            return candidates.compactMap { $0 }.first { $0 >= 1024 }
        }
    }

    // MARK: - 公开纯解析接口

    public static func parseOpenAIStyleModels(from data: Data) throws(LLMError) -> ExtractedModelList {
        guard let envelope = try? JSONDecoder().decode(OpenAIModelsEnvelope.self, from: data) else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(envelope.data.compactMap(\.value), idTransform: { $0.id })
    }

    public static func parseGeminiModels(from data: Data) throws(LLMError) -> ExtractedModelList {
        guard let envelope = try? JSONDecoder().decode(GeminiModelsEnvelope.self, from: data) else {
            throw LLMError.decoding("模型列表结构不符合预期")
        }
        return extractList(envelope.models.compactMap(\.value)) { item in
            guard let name = item.name else { return nil }
            return name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
        }
    }

    private static func extractList(
        _ items: [ModelRecord],
        idTransform: (ModelRecord) -> String?
    ) -> ExtractedModelList {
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
            if let window = item.extractedContextWindow {
                contextWindows[raw] = window
            }
            if seen.insert(raw).inserted {
                ids.append(raw)
            }
        }
        return ExtractedModelList(ids: ids.sorted(), specs: specs, contextWindows: contextWindows)
    }

    private static func extractSpec(from item: ModelRecord) -> RemoteThinkingSpec? {
        let supportedParams = item.supported_parameters
        let loweredParams = Set((supportedParams ?? []).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let paramsMentionReasoning = !loweredParams.isDisjoint(with: reasoningParamTokens)
        let mandatory = firstNonNil([
            item.reasoning?.mandatory,
            item.thinking?.mandatory,
            item.mandatory,
        ])
        let rawEfforts = firstNonNil([
            item.firstEffortList,
            item.capabilities?.firstEffortList,
            item.thinking?.firstEffortList,
            item.reasoning?.firstEffortList,
        ])

        let hasRichMetadata = (item.reasoning?.isObjectPresent == true)
            || item.capabilities?.thinking != nil
            || item.capabilities?.effort != nil
            || rawEfforts != nil

        var resolution = ReasoningResolution(
            supportsReasoning: paramsMentionReasoning ? true : nil,
            canDisable: nil
        )
        // 仅在专用 thinking/reasoning 子对象内检查 supported/enabled，避免误读模型顶层状态字段。
        if resolution.supportsReasoning == nil {
            resolution.supportsReasoning = firstNonNil([
                item.thinking?.boolValue,
                item.reasoning?.boolValue,
                item.supports_thinking,
                item.supports_reasoning,
                item.thinking?.supported,
                item.thinking?.enabled,
                item.reasoning?.supported,
                item.reasoning?.enabled,
            ])
        }
        applyMandatory(mandatory, to: &resolution)
        if let reasoning = item.reasoning, reasoning.isObjectPresent,
           resolution.supportsReasoning == nil, reasoning.hasRichReasoningKeys {
            resolution.supportsReasoning = true
        }
        applyCapabilitySignals(item.capabilities?.thinking, to: &resolution)
        applyCapEffort(item.capabilities?.effort, to: &resolution)
        applyRawEfforts(rawEfforts, mandatory: mandatory, to: &resolution)
        if supportedParams != nil, !paramsMentionReasoning, !hasRichMetadata {
            resolution.supportsReasoning = false
        }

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

    private static func applyCapabilitySignals(
        _ capThinking: CapThinkingRecord?,
        to resolution: inout ReasoningResolution
    ) {
        guard let capThinking else { return }
        if let capSupported = capThinking.supported {
            resolution.supportsReasoning = capSupported
        }
        if let disabledSupported = capThinking.types?.disabled?.supported {
            resolution.canDisable = disabledSupported
        }
    }

    private static func applyCapEffort(
        _ capEffort: [String: EffortSupportValue]?,
        to resolution: inout ReasoningResolution
    ) {
        guard let capEffort else { return }
        for (key, value) in capEffort {
            guard let level = ThinkingLevel.parse(key), level != .off else { continue }
            if value.isSupported {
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

    private static func firstNonNil<T>(_ candidates: [T?]) -> T? {
        candidates.compactMap { $0 }.first
    }
}

private protocol EffortListProviding {
    var supported_efforts: [String]? { get }
    var thinking_levels: [String]? { get }
    var reasoning_efforts: [String]? { get }
    var supported_reasoning_efforts: [String]? { get }
    var levels: [String]? { get }
    var efforts: [String]? { get }
}

private extension EffortListProviding {
    var firstEffortList: [String]? {
        [
            supported_efforts,
            thinking_levels,
            reasoning_efforts,
            supported_reasoning_efforts,
            levels,
            efforts,
        ].compactMap { $0 }.first
    }
}
