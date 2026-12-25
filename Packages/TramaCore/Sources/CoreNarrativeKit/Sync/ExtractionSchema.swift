import CoreModelKit
import Foundation

/// 结构化输出解析共用错误类型。
public enum StructuredOutputParseError: Error, LocalizedError, Equatable {
    case noJSON
    case invalidStructure(String)

    public var errorDescription: String? {
        switch self {
        case .noJSON:
            return "模型响应中未找到有效 JSON 对象"
        case .invalidStructure(let detail):
            return "结构化 JSON 无效：\(detail)"
        }
    }
}

public typealias DeltaParseError = StructuredOutputParseError

/// 叙事结构化抽取统一 `Decodable` 协议层。
public enum ExtractionSchema {

    /// 直接对候选 `{...}` 片段执行 `JSONDecoder` 解码；首段失败时顺延尝试后续候选对象。
    public static func decode<T: Decodable>(
        _ type: T.Type,
        from raw: String,
        invalidMessage: String = "无法解析为合法 JSON 对象"
    ) throws -> T {
        let decoder = JSONDecoder()
        var lastError: Error?

        let scan = JSONExtract.firstMatchingSlice(in: raw, allowArrays: false) { _, data -> T? in
            do {
                return try decoder.decode(T.self, from: data)
            } catch {
                lastError = error
                return nil
            }
        }

        if let decoded = scan.result {
            return decoded
        }
        guard scan.sawCandidate else {
            throw StructuredOutputParseError.noJSON
        }
        if let lastError {
            throw StructuredOutputParseError.invalidStructure("\(invalidMessage)（\(lastError.localizedDescription)）")
        }
        throw StructuredOutputParseError.invalidStructure(invalidMessage)
    }

    /// 统计并丢弃非预期臆断键值的轻量占位解码器。
    public struct SpeculativePayload: Decodable {
        public let count: Int

        private struct IgnoredItem: Decodable {}

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let list = try? container.decode([IgnoredItem].self) {
                count = list.count
            } else {
                count = 1
            }
        }
    }

    // MARK: - 实体 / 事实 / 认知 / 伏笔 / 事件 / 换场 DTO

    public struct EntityItemDTO: Decodable {
        @Trimmed var id: String
        public var changed: Bool?
        @Trimmed var kind: String
        @Trimmed var name: String
        @DelimitedStringList var aliases: [String]
        @DelimitedStringList var triggerKeywords: [String]
        @TrimmedLowercased var activationMode: String
        @Trimmed var identity: String
        @Trimmed var summary: String
        @Trimmed var voiceProfile: String
        @DelimitedStringList var hardBoundaries: [String]
        @Trimmed var quote: String

        private enum CodingKeys: String, CodingKey {
            case id, changed, kind, name, aliases, identity, summary, quote
            case triggerKeywords = "trigger_keywords"
            case activationMode = "activation_mode"
            case voiceProfile = "voice_profile"
            case hardBoundaries = "hard_boundaries"
        }
    }

    public struct FactItemDTO: Decodable {
        @Trimmed var entityID: String
        @Trimmed var attribute: String
        @Trimmed var value: String
        @Trimmed var quote: String
        @LenientDefault<FalseDefault> var retracted: Bool

        private enum CodingKeys: String, CodingKey {
            case entityID = "entity_id"
            case attribute, value, quote, retracted
        }
    }

    public struct BeliefItemDTO: Decodable {
        @Trimmed var beliefID: String
        @Trimmed var characterID: String
        @Trimmed var topic: String
        @Trimmed var believedTruth: String
        @LenientDefault<FalseDefault> var knowsSecret: Bool
        @Trimmed var quote: String

        private enum CodingKeys: String, CodingKey {
            case beliefID = "belief_id"
            case characterID = "character_id"
            case topic
            case believedTruth = "believed_truth"
            case knowsSecret = "knows_secret"
            case quote
        }
    }

    public struct ThreadItemDTO: Decodable {
        @Trimmed var threadID: String
        @TrimmedLowercased var action: String
        @Trimmed private var goalRaw: String
        @Trimmed private var activationCueRaw: String
        @TrimmedLowercased var recurrence: String
        private var relatedEntityIDsRaw: [String]?
        @Trimmed var quote: String

        public var goal: String? { goalRaw.isEmpty ? nil : goalRaw }
        public var activationCue: String? { activationCueRaw.isEmpty ? nil : activationCueRaw }
        public var relatedEntityIDs: [String]? {
            relatedEntityIDsRaw.map(DelimitedStringList.normalize)
        }

        private enum CodingKeys: String, CodingKey {
            case threadID = "thread_id"
            case action, recurrence, quote
            case goalRaw = "goal"
            case activationCueRaw = "activation_cue"
            case relatedEntityIDsRaw = "related_entity_ids"
        }
    }

    public struct EventItemDTO: Decodable {
        @Trimmed var id: String
        @Trimmed var title: String
        @Trimmed var arc: String
        @Trimmed var scene: String
        @DelimitedStringList var participants: [String]
        @Trimmed var cause: String
        @Trimmed var development: String
        @Trimmed var outcome: String
        @TrimmedLowercased var status: String
        @Trimmed var quote: String
    }

    public struct SceneTransitionDTO: Decodable {
        @LenientDefault<FalseDefault> var shifted: Bool
        @TrimmedLowercased var previousLayer: String
        @Trimmed var timeAnchor: String
        @Trimmed var neutralBridge: String

        private enum CodingKeys: String, CodingKey {
            case shifted
            case previousLayer = "previous_layer"
            case timeAnchor = "time_anchor"
            case neutralBridge = "neutral_bridge"
        }
    }

    // MARK: - 顶层响应 DTO

    public struct EntityExtractionResponseDTO: Decodable {
        private var rawEntities: [LenientElement<EntityItemDTO>]?
        @LossyArray public var facts: [FactItemDTO]
        @DelimitedStringList var negatedFactIDs: [String]

        public var hasEntitiesKey: Bool { rawEntities != nil }
        public var entities: [EntityItemDTO] { rawEntities?.compactMap(\.value) ?? [] }

        private enum CodingKeys: String, CodingKey {
            case rawEntities = "entities"
            case facts
            case negatedFactIDs = "negated_fact_ids"
        }
    }

    public struct DeltaResponseDTO: Decodable {
        private var rawNewEntities: [LenientElement<EntityItemDTO>]?
        private var rawFacts: [LenientElement<FactItemDTO>]?
        private var rawNegatedFactIDs: [String]?
        private var rawBeliefs: [LenientElement<BeliefItemDTO>]?
        private var rawNegatedBeliefIDs: [String]?
        private var rawThreads: [LenientElement<ThreadItemDTO>]?
        private var rawEvents: [LenientElement<EventItemDTO>]?
        private var rawSceneCard: String?
        public let sceneTransition: SceneTransitionDTO?

        // 仅用于统计并丢弃违规臆断输出
        private var todo: SpeculativePayload?
        private var todos: SpeculativePayload?
        private var nextStep: SpeculativePayload?
        private var nextSteps: SpeculativePayload?
        private var plan: SpeculativePayload?
        private var plans: SpeculativePayload?
        private var futurePlans: SpeculativePayload?
        private var suggestions: SpeculativePayload?

        public var hasAnyPlotKey: Bool {
            rawEvents != nil || rawBeliefs != nil || rawNegatedBeliefIDs != nil
                || rawThreads != nil || rawSceneCard != nil || sceneTransition != nil
        }

        public var hasAnyDeltaKey: Bool {
            hasAnyPlotKey || rawNewEntities != nil || rawFacts != nil || rawNegatedFactIDs != nil
        }

        public var speculativeCount: Int {
            [todo, todos, nextStep, nextSteps, plan, plans, futurePlans, suggestions]
                .reduce(0) { $0 + ($1?.count ?? 0) }
        }

        public var newEntities: [EntityItemDTO] { rawNewEntities?.compactMap(\.value) ?? [] }
        public var facts: [FactItemDTO] { rawFacts?.compactMap(\.value) ?? [] }
        public var negatedFactIDs: [String] { DelimitedStringList.normalize(rawNegatedFactIDs ?? []) }
        public var beliefs: [BeliefItemDTO] { rawBeliefs?.compactMap(\.value) ?? [] }
        public var negatedBeliefIDs: [String] { DelimitedStringList.normalize(rawNegatedBeliefIDs ?? []) }
        public var threads: [ThreadItemDTO] { rawThreads?.compactMap(\.value) ?? [] }
        public var events: [EventItemDTO] { rawEvents?.compactMap(\.value) ?? [] }
        public var sceneCard: String { (rawSceneCard ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

        private enum CodingKeys: String, CodingKey {
            case rawNewEntities = "new_entities"
            case rawFacts = "facts"
            case rawNegatedFactIDs = "negated_fact_ids"
            case rawBeliefs = "beliefs"
            case rawNegatedBeliefIDs = "negated_belief_ids"
            case rawThreads = "threads"
            case rawEvents = "events"
            case rawSceneCard = "scene_card"
            case sceneTransition = "scene_transition"
            case todo, todos, plan, plans, suggestions
            case nextStep = "next_step"
            case nextSteps = "next_steps"
            case futurePlans = "future_plans"
        }
    }

    public struct DedupeResolutionDTO: Decodable {
        public var id: Int?
        @LenientDefault<NegOneIntDefault> var duplicateCandidateID: Int
        @LenientDefault<NegOneIntDefault> var mergeWithNewID: Int
        @Trimmed var canonicalName: String
        @DelimitedStringList var aliases: [String]

        private enum CodingKeys: String, CodingKey {
            case id, aliases
            case duplicateCandidateID = "duplicate_candidate_id"
            case mergeWithNewID = "merge_with_new_id"
            case canonicalName = "canonical_name"
        }
    }

    public struct DedupeResponseDTO: Decodable {
        private var rawResolutions: [LenientElement<DedupeResolutionDTO>]?
        public var resolutions: [DedupeResolutionDTO]? { rawResolutions?.map(\.value).compactMap { $0 } }

        private enum CodingKeys: String, CodingKey {
            case rawResolutions = "resolutions"
        }
    }
}
