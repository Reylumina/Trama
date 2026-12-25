import Foundation

/// 叙事结构化抽取统一 `Decodable` 协议层：
/// 严格对齐提示词约定的 snake_case JSON Schema，使用标准 `CodingKeys` 解码，不保留多键别名兜底。
enum ExtractionSchema {

    /// 提取响应中的首个合法 JSON 对象并解码为目标 DTO。
    static func decode<T: Decodable>(
        _ type: T.Type,
        from raw: String,
        invalidMessage: String = "无法解析为合法 JSON 对象"
    ) throws -> T {
        guard let jsonString = NarrativeJSONScanner.extractFirstJSONObject(from: raw) else {
            throw DeltaParseError.noJSON
        }
        guard let data = jsonString.data(using: .utf8) else {
            throw DeltaParseError.invalidStructure(invalidMessage)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw DeltaParseError.invalidStructure("\(invalidMessage)（\(error.localizedDescription)）")
        }
    }

    /// 逐元素容错数组解码：忽略单条畸形元素，避免拖垮整批抽取。
    private struct Lenient<Wrapped: Decodable>: Decodable {
        let value: Wrapped?

        init(from decoder: Decoder) throws {
            value = try? Wrapped(from: decoder)
        }
    }

    private static func trimmed(_ raw: String?) -> String {
        (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeStringList<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [String] {
        if let list = try? container.decodeIfPresent([String].self, forKey: key) {
            return EntityResolver.deduplicatedNonEmptyStrings(list)
        }
        if let single = try? container.decodeIfPresent(String.self, forKey: key) {
            let parts = single.components(separatedBy: CharacterSet(charactersIn: "、,，;；\n"))
            return EntityResolver.deduplicatedNonEmptyStrings(parts)
        }
        return []
    }

    // MARK: - 实体 / 事实 / 认知 / 伏笔 / 事件 / 换场 DTO

    struct EntityItemDTO: Decodable {
        let id: String
        let changed: Bool?
        let kind: String
        let name: String
        let aliases: [String]
        let triggerKeywords: [String]
        let activationMode: String
        let identity: String
        let summary: String
        let voiceProfile: String
        let hardBoundaries: [String]
        let quote: String

        private enum CodingKeys: String, CodingKey {
            case id, changed, kind, name, aliases, identity, summary, quote
            case triggerKeywords = "trigger_keywords"
            case activationMode = "activation_mode"
            case voiceProfile = "voice_profile"
            case hardBoundaries = "hard_boundaries"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .id))
            changed = try? c.decodeIfPresent(Bool.self, forKey: .changed)
            kind = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .kind))
            name = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .name))
            aliases = ExtractionSchema.decodeStringList(from: c, forKey: .aliases)
            triggerKeywords = ExtractionSchema.decodeStringList(from: c, forKey: .triggerKeywords)
            activationMode = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .activationMode)).lowercased()
            identity = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .identity))
            summary = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .summary))
            voiceProfile = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .voiceProfile))
            hardBoundaries = ExtractionSchema.decodeStringList(from: c, forKey: .hardBoundaries)
            quote = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .quote))
        }
    }

    struct FactItemDTO: Decodable {
        let entityID: String
        let attribute: String
        let value: String
        let quote: String
        let retracted: Bool

        private enum CodingKeys: String, CodingKey {
            case entityID = "entity_id"
            case attribute, value, quote, retracted
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            entityID = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .entityID))
            attribute = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .attribute))
            value = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .value))
            quote = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .quote))
            retracted = (try? c.decodeIfPresent(Bool.self, forKey: .retracted)) ?? false
        }
    }

    struct BeliefItemDTO: Decodable {
        let beliefID: String
        let characterID: String
        let topic: String
        let believedTruth: String
        let knowsSecret: Bool
        let quote: String

        private enum CodingKeys: String, CodingKey {
            case beliefID = "belief_id"
            case characterID = "character_id"
            case topic
            case believedTruth = "believed_truth"
            case knowsSecret = "knows_secret"
            case quote
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            beliefID = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .beliefID))
            characterID = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .characterID))
            topic = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .topic))
            believedTruth = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .believedTruth))
            knowsSecret = (try? c.decodeIfPresent(Bool.self, forKey: .knowsSecret)) ?? false
            quote = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .quote))
        }
    }

    struct ThreadItemDTO: Decodable {
        let threadID: String
        let action: String
        let goal: String?
        let activationCue: String?
        let recurrence: String
        let relatedEntityIDs: [String]?
        let quote: String

        private enum CodingKeys: String, CodingKey {
            case threadID = "thread_id"
            case action, goal, recurrence, quote
            case activationCue = "activation_cue"
            case relatedEntityIDs = "related_entity_ids"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            threadID = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .threadID))
            action = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .action)).lowercased()
            let g = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .goal))
            goal = g.isEmpty ? nil : g
            let cue = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .activationCue))
            activationCue = cue.isEmpty ? nil : cue
            recurrence = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .recurrence)).lowercased()
            if c.contains(.relatedEntityIDs),
               let arr = try? c.decodeIfPresent([String].self, forKey: .relatedEntityIDs) {
                relatedEntityIDs = EntityResolver.deduplicatedNonEmptyStrings(arr)
            } else {
                relatedEntityIDs = nil
            }
            quote = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .quote))
        }
    }

    struct EventItemDTO: Decodable {
        let id: String
        let title: String
        let arc: String
        let scene: String
        let participants: [String]
        let cause: String
        let development: String
        let outcome: String
        let status: String
        let quote: String

        private enum CodingKeys: String, CodingKey {
            case id, title, arc, scene, participants, cause, development, outcome, status, quote
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .id))
            title = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .title))
            arc = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .arc))
            scene = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .scene))
            participants = EntityResolver.deduplicatedNonEmptyStrings((try? c.decodeIfPresent([String].self, forKey: .participants)) ?? [])
            cause = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .cause))
            development = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .development))
            outcome = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .outcome))
            status = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .status)).lowercased()
            quote = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .quote))
        }
    }

    struct SceneTransitionDTO: Decodable {
        let shifted: Bool
        let previousLayer: String
        let timeAnchor: String
        let neutralBridge: String

        private enum CodingKeys: String, CodingKey {
            case shifted
            case previousLayer = "previous_layer"
            case timeAnchor = "time_anchor"
            case neutralBridge = "neutral_bridge"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            shifted = (try? c.decodeIfPresent(Bool.self, forKey: .shifted)) ?? false
            previousLayer = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .previousLayer)).lowercased()
            timeAnchor = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .timeAnchor))
            neutralBridge = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .neutralBridge))
        }
    }

    // MARK: - 顶层响应 DTO

    struct EntityExtractionResponseDTO: Decodable {
        let hasEntitiesKey: Bool
        let entities: [EntityItemDTO]
        let facts: [FactItemDTO]
        let negatedFactIDs: [String]

        private enum CodingKeys: String, CodingKey {
            case entities, facts
            case negatedFactIDs = "negated_fact_ids"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hasEntitiesKey = c.contains(.entities)
            entities = ((try? c.decodeIfPresent([Lenient<EntityItemDTO>].self, forKey: .entities)) ?? []).compactMap(\.value)
            facts = ((try? c.decodeIfPresent([Lenient<FactItemDTO>].self, forKey: .facts)) ?? []).compactMap(\.value)
            negatedFactIDs = EntityResolver.deduplicatedNonEmptyStrings((try? c.decodeIfPresent([String].self, forKey: .negatedFactIDs)) ?? [])
        }
    }

    struct DeltaResponseDTO: Decodable {
        let hasAnyDeltaKey: Bool
        let hasAnyPlotKey: Bool
        let speculativeCount: Int
        let newEntities: [EntityItemDTO]
        let facts: [FactItemDTO]
        let negatedFactIDs: [String]
        let beliefs: [BeliefItemDTO]
        let negatedBeliefIDs: [String]
        let threads: [ThreadItemDTO]
        let events: [EventItemDTO]
        let sceneCard: String
        let sceneTransition: SceneTransitionDTO?

        private enum CodingKeys: String, CodingKey {
            case newEntities = "new_entities"
            case facts
            case negatedFactIDs = "negated_fact_ids"
            case beliefs
            case negatedBeliefIDs = "negated_belief_ids"
            case threads
            case events
            case sceneCard = "scene_card"
            case sceneTransition = "scene_transition"
            // 仅用于统计并丢弃违规臆断输出
            case todo, todos, plan, plans, suggestions
            case nextStep = "next_step"
            case nextSteps = "next_steps"
            case futurePlans = "future_plans"
        }

        private struct IgnoredItem: Decodable {
            init(from decoder: Decoder) throws {}
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hasAnyPlotKey = c.contains(.events) || c.contains(.beliefs) || c.contains(.negatedBeliefIDs)
                || c.contains(.threads) || c.contains(.sceneCard) || c.contains(.sceneTransition)
            hasAnyDeltaKey = hasAnyPlotKey || c.contains(.newEntities) || c.contains(.facts) || c.contains(.negatedFactIDs)

            var specCount = 0
            let specKeys: [CodingKeys] = [.todo, .todos, .nextStep, .nextSteps, .plan, .plans, .futurePlans, .suggestions]
            for key in specKeys where c.contains(key) {
                if let list = try? c.decode([IgnoredItem].self, forKey: key) {
                    specCount += list.count
                } else {
                    specCount += 1
                }
            }
            speculativeCount = specCount

            newEntities = ((try? c.decodeIfPresent([Lenient<EntityItemDTO>].self, forKey: .newEntities)) ?? []).compactMap(\.value)
            facts = ((try? c.decodeIfPresent([Lenient<FactItemDTO>].self, forKey: .facts)) ?? []).compactMap(\.value)
            negatedFactIDs = EntityResolver.deduplicatedNonEmptyStrings((try? c.decodeIfPresent([String].self, forKey: .negatedFactIDs)) ?? [])
            beliefs = ((try? c.decodeIfPresent([Lenient<BeliefItemDTO>].self, forKey: .beliefs)) ?? []).compactMap(\.value)
            negatedBeliefIDs = EntityResolver.deduplicatedNonEmptyStrings((try? c.decodeIfPresent([String].self, forKey: .negatedBeliefIDs)) ?? [])
            threads = ((try? c.decodeIfPresent([Lenient<ThreadItemDTO>].self, forKey: .threads)) ?? []).compactMap(\.value)
            events = ((try? c.decodeIfPresent([Lenient<EventItemDTO>].self, forKey: .events)) ?? []).compactMap(\.value)
            sceneCard = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .sceneCard))
            sceneTransition = try? c.decodeIfPresent(SceneTransitionDTO.self, forKey: .sceneTransition)
        }
    }

    struct DedupeResolutionDTO: Decodable {
        let id: Int?
        let duplicateCandidateID: Int
        let mergeWithNewID: Int
        let canonicalName: String
        let aliases: [String]

        private enum CodingKeys: String, CodingKey {
            case id, aliases
            case duplicateCandidateID = "duplicate_candidate_id"
            case mergeWithNewID = "merge_with_new_id"
            case canonicalName = "canonical_name"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(Int.self, forKey: .id)
            duplicateCandidateID = (try? c.decodeIfPresent(Int.self, forKey: .duplicateCandidateID)) ?? -1
            mergeWithNewID = (try? c.decodeIfPresent(Int.self, forKey: .mergeWithNewID)) ?? -1
            canonicalName = ExtractionSchema.trimmed(try? c.decodeIfPresent(String.self, forKey: .canonicalName))
            aliases = EntityResolver.deduplicatedNonEmptyStrings((try? c.decodeIfPresent([String].self, forKey: .aliases)) ?? [])
        }
    }

    struct DedupeResponseDTO: Decodable {
        let resolutions: [DedupeResolutionDTO]?

        private enum CodingKeys: String, CodingKey {
            case resolutions
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            resolutions = (try? c.decodeIfPresent([Lenient<DedupeResolutionDTO>].self, forKey: .resolutions))?.compactMap(\.value)
        }
    }
}
