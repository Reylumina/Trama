import CoreModelKit
import CoreTextKit
import Foundation
import CoreNarrativeKit

/// 剧情推演候选解析错误。
enum StoryChoiceParseError: Error, LocalizedError, Equatable {
    case noJSON
    case invalidStructure(String)

    var errorDescription: String? {
        switch self {
        case .noJSON:
            return "模型响应中未找到有效 JSON 对象"
        case .invalidStructure(let detail):
            return "结构化 JSON 无效：\(detail)"
        }
    }
}

/// 单条可供作者点选定调的后续剧情分支选项。
struct StoryChoice: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var direction: String
    var tensionHook: String
    var involvedEntityIDs: [String]

    init(
        id: String = UUID().uuidString,
        title: String,
        direction: String,
        tensionHook: String,
        involvedEntityIDs: [String] = []
    ) {
        self.id = id
        self.title = title
        self.direction = direction
        self.tensionHook = tensionHook
        self.involvedEntityIDs = involvedEntityIDs
    }
}

/// 剧情推进方向，随机抽取分配给各候选走向，避免选项趋同。
enum StoryDirectionAxis: String, CaseIterable, Codable, Hashable {
    case proactiveAction
    case epistemicShift
    case externalCatalyst
    case slowBurnSetup
    case stakesEscalation
    case scenePivot

    var label: String {
        switch self {
        case .proactiveAction: return "主动推进"
        case .epistemicShift: return "信息差"
        case .externalCatalyst: return "外部介入"
        case .slowBurnSetup: return "蓄势缓冲"
        case .stakesEscalation: return "压力与取舍"
        case .scenePivot: return "场景切换"
        }
    }

    var directive: String {
        switch self {
        case .proactiveAction:
            return "由在场角色主动采取具体行动或决定，改变当前位置、物品归属或人际关系。"
        case .epistemicShift:
            return "利用既有盲区、隐藏动机或线索制造延迟揭示、起疑或误判，不直接挑明底牌。"
        case .externalCatalyst:
            return "引入环境变化、第三方到场、突发消息或未决事件，打破当前僵局。"
        case .slowBurnSetup:
            return "暂不给出结论，通过具体动作、环境细节或心理变化铺垫情绪与悬念。"
        case .stakesEscalation:
            return "在人物底线内引入现实阻碍、时间限制或两难选择，促使角色表态或行动。"
        case .scenePivot:
            return "收束当前停滞状态，自然过渡到下一时间、地点或叙事焦点。"
        }
    }
}

/// 剧情走向推演上下文，聚焦故事设定、视角盲区与近期作者意图。
struct StoryPlanningContext {
    var globalPreset: String
    var skills: [Skill]
    var universes: [UniverseEntry]
    var povCharacterID: String?
    var recentUserIntents: [String]
    /// 本轮需避开的已展示走向标题，防止重复输出相近方案。
    var excludedTitles: [String]
    /// 预先抽定的推进维度；为空时由规划器自动抽取。
    var preferredAxes: [StoryDirectionAxis]

    init(
        globalPreset: String = "",
        skills: [Skill] = [],
        universes: [UniverseEntry] = [],
        povCharacterID: String? = nil,
        recentUserIntents: [String] = [],
        excludedTitles: [String] = [],
        preferredAxes: [StoryDirectionAxis] = []
    ) {
        self.globalPreset = globalPreset
        self.skills = skills
        self.universes = universes
        self.povCharacterID = povCharacterID
        self.recentUserIntents = recentUserIntents
        self.excludedTitles = excludedTitles
        self.preferredAxes = preferredAxes
    }
}

/// 剧情推演规划器：按不同推进方向生成 2 至 3 条候选下一幕走向。
enum StoryChoicePlanner {

    static let recommendedTemperature: Double = 0.75

    /// 按需规划下一步 2-3 个剧情分支选项（不修改任何账本，仅返回候选方案供作者抉择）。
    @MainActor
    static func suggestNextChoices(
        session: ProjectSession,
        store: AppStore,
        desiredCount: Int = 3,
        excludedTitles: [String] = [],
        preferredAxes: [StoryDirectionAxis] = []
    ) async throws -> [StoryChoice] {
        let requestContext = try WorldRequestContext.make(store: store)
        let workspace = session.narrative.ensureState()
        let state = workspace.currentState()
        let tailSource = session.readManuscriptTail(maxUTF16: 3_000)
        let tail = PromptComposer.codePointTail(tailSource, limit: 2_500)
        let enabledUniverses = store.settings.enabledUniverseEntries(
            for: session.payload.enabledUniverseEntryIDs
        )
        let recentUserIntents = session.payload.messages
            .filter { $0.role == .user }
            .suffix(2)
            .map(\.content)
        let planningContext = StoryPlanningContext(
            globalPreset: store.settings.globalPreset,
            skills: store.settings.skills,
            universes: enabledUniverses,
            povCharacterID: workspace.activePOVCharacterID,
            recentUserIntents: recentUserIntents,
            excludedTitles: excludedTitles,
            preferredAxes: preferredAxes
        )
        let messages = buildPlanningMessages(
            state: state,
            manuscriptTail: tail,
            desiredCount: desiredCount,
            context: planningContext
        )
        let request = WorldRequestContext.request(
            provider: requestContext.provider,
            messages: messages,
            failOnLength: true,
            thinkingIntent: .disabled,
            temperature: recommendedTemperature,
            maxTokens: 2_048
        )
        let raw = try await WorldRequestContext.completeWithBackoff(
            client: requestContext.client,
            request: request
        )
        return try parseChoices(from: raw, limit: desiredCount)
    }

    /// 使用外部随机数生成器抽取互不重复的推进维度，优先轮换尚未展示的维度。
    static func sampleAxes(
        count: Int,
        excluding used: Set<StoryDirectionAxis> = []
    ) -> [StoryDirectionAxis] {
        var rng = SystemRandomNumberGenerator()
        return sampleAxes(count: count, excluding: used, using: &rng)
    }

    static func sampleAxes<G: RandomNumberGenerator>(
        count: Int,
        excluding used: Set<StoryDirectionAxis> = [],
        using generator: inout G
    ) -> [StoryDirectionAxis] {
        let target = min(max(count, 1), StoryDirectionAxis.allCases.count)
        var fresh = StoryDirectionAxis.allCases.filter { !used.contains($0) }
        var recycled = StoryDirectionAxis.allCases.filter { used.contains($0) }
        fresh.shuffle(using: &generator)
        recycled.shuffle(using: &generator)
        return Array((fresh + recycled).prefix(target))
    }

    static func buildPlanningMessages(
        state: NarrativeSnapshot,
        manuscriptTail: String,
        desiredCount: Int = 3,
        context: StoryPlanningContext = StoryPlanningContext()
    ) -> [LLMMessage] {
        let count = min(max(desiredCount, 2), 3)
        let tail = manuscriptTail.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedAxes = selectPlanningAxes(preferred: context.preferredAxes, count: count)
        let systemPrompt = buildSystemPrompt(axes: selectedAxes, count: count)

        var userSections: [String] = []
        if let baseline = buildCreativeBaselineSection(state: state, context: context) {
            userSections.append(baseline)
        }
        userSections.append(contentsOf: buildExcludedAndIntentSections(context: context))
        userSections.append(contentsOf: buildNarrativeStateSections(state: state, tail: tail, context: context))
        userSections.append("【当前正文末尾】\n" + (tail.isEmpty ? "（暂无正文）" : tail))

        return [
            .system(systemPrompt),
            .user(userSections.joined(separator: "\n\n")),
        ]
    }

    private static func selectPlanningAxes(
        preferred: [StoryDirectionAxis],
        count: Int
    ) -> [StoryDirectionAxis] {
        var unique: [StoryDirectionAxis] = []
        for axis in preferred where !unique.contains(axis) {
            unique.append(axis)
            if unique.count >= count { break }
        }
        if unique.count < count {
            unique.append(contentsOf: sampleAxes(count: count - unique.count, excluding: Set(unique)))
        }
        return Array(unique.prefix(count))
    }

    private static func buildSystemPrompt(
        axes: [StoryDirectionAxis],
        count: Int
    ) -> String {
        let slotInstructions = axes.enumerated().map { idx, axis in
            "- 选项 \(idx + 1)（\(axis.label)）：\(axis.directive)"
        }.joined(separator: "\n")

        return """
        【任务】
        紧接「当前正文末尾」的处境，严格遵守全局基调、写作规则、在场角色底线与视角盲区，按下方指定的 \(count) 个推进维度，各构思 1 个结构迥异、可直接用于续写的场景节拍。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"choices":[{"title":"","direction":"","tone_note":"","involved_entity_ids":[""]}]}

        【本批槽位分工（一一对应，不得将同一思路改写为多个选项）】
        \(slotInstructions)

        【硬性约束】
        1. 忠于全局基调、长期写作规则与在场人物底线；日常或舒缓语境下保持生活质感，同时推动局面产生实际变化。
        2. 严禁让处于未知盲区的视角角色凭空知晓未公开的秘密，也不得作出违背既有客观事实的动作。
        3. `direction` 用 40 至 95 字写明具体可执行的场景推进（起始动作、局势变化与收尾落点），侧重事件与行动，不代写大段台词，也不以连续问答填充篇幅。
        4. `title` 用 4 至 10 字概括动作或转折焦点；`tone_note` 用 10 至 24 字说明本幕节奏与描写重心（如「蓄势铺垫，以动作和环境细节为主，减少对白」「借旧线索引发立场分歧」「自然转场，切入新地点」）。
        5. 若提供了「本批避开的已展示方向」，必须给出不同的切入动作或场景变化。
        """
    }

    private static func buildCreativeBaselineSection(
        state: NarrativeSnapshot,
        context: StoryPlanningContext
    ) -> String? {
        var lines: [String] = []
        let cleanPreset = context.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPreset.isEmpty { lines.append(cleanPreset) }
        lines.append(contentsOf: context.skills.filter(\.enabled).compactMap(\.promptBlock))

        for universe in context.universes where universe.enabled {
            let cleanTitle = universe.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = universe.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { continue }
            lines.append(
                PromptTemplate.render(PromptLibrary.universeBlockTemplate, [
                    "宇宙名": cleanTitle.isEmpty ? "共享世界书" : cleanTitle,
                    "内容": cleanBody,
                ])
            )
        }
        let alwaysOnLore = state.entityPages.values
            .filter { $0.enabled && $0.kind == .lore && $0.activationMode == .always }
            .sorted { $0.name < $1.name }
        if !alwaysOnLore.isEmpty {
            let loreText = alwaysOnLore.prefix(12).map { page in
                let detail = !page.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    : page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                return detail.isEmpty ? "- \(page.name)" : "- \(page.name)：\(detail)"
            }.joined(separator: "\n")
            lines.append("【常驻世界观】\n\(loreText)")
        }
        guard !lines.isEmpty else { return nil }
        return "【作者创作基准（必须优先遵守）】\n" + lines.joined(separator: "\n\n")
    }

    private static func buildExcludedAndIntentSections(
        context: StoryPlanningContext
    ) -> [String] {
        var sections: [String] = []
        let cleanExcluded = context.excludedTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanExcluded.isEmpty {
            sections.append(
                "【本批避开的已展示方向（避免重复相近思路）】\n"
                    + cleanExcluded.suffix(9).map { "- \($0)" }.joined(separator: "\n")
            )
        }
        let recentIntents = context.recentUserIntents.suffix(2).compactMap { raw -> String? in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            guard !clean.isEmpty else { return nil }
            let clipped = clean.count > 100 ? String(clean.prefix(100)) + "…" : clean
            return "- \(clipped)"
        }
        if !recentIntents.isEmpty {
            sections.append("【近期作者意图】\n" + recentIntents.joined(separator: "\n"))
        }
        return sections
    }

    private static func buildNarrativeStateSections(
        state: NarrativeSnapshot,
        tail: String,
        context: StoryPlanningContext
    ) -> [String] {
        var sections: [String] = []
        let resolvedPOVID = context.povCharacterID.flatMap {
            state.entityPages[$0]?.enabled == true ? $0 : nil
        }
        let povBlindSpots = state.blindSpotBeliefs(for: resolvedPOVID)

        if let povID = resolvedPOVID, let povPage = state.entityPages[povID] {
            var povLines = [
                "【当前叙事视角（POV：\(povPage.name)）】",
                "- 各选项须立足「\(povPage.name)」的限知视角推进，不越过其感知范围交代他人内心或不在场秘密。",
            ]
            povLines.append(contentsOf: povBlindSpots.map {
                "- 盲区[\($0.topic)]：\($0.believedTruth)（禁止选项提前泄密）"
            })
            sections.append(povLines.joined(separator: "\n"))
        }

        let lowerTail = tail.lowercased()
        let sceneCandidates = state.entityPages.values
            .filter { $0.enabled && !($0.kind == .lore && $0.activationMode == .always) }
            .map { (page: $0, matchesTail: matchesSceneTail($0, inLowercased: lowerTail)) }
            .sorted { lhs, rhs in
                (
                    lhs.matchesTail ? 0 : 1,
                    lhs.page.id == resolvedPOVID ? 0 : 1,
                    -lhs.page.updatedAt.timeIntervalSinceReferenceDate,
                    lhs.page.id
                ) < (
                    rhs.matchesTail ? 0 : 1,
                    rhs.page.id == resolvedPOVID ? 0 : 1,
                    -rhs.page.updatedAt.timeIntervalSinceReferenceDate,
                    rhs.page.id
                )
            }
            .prefix(10)
            .map(\.page)
        if !sceneCandidates.isEmpty {
            let entityLines = sceneCandidates.map {
                formatEntityPersonaLine(
                    page: $0,
                    state: state,
                    povCharacterID: resolvedPOVID,
                    blindSpots: povBlindSpots
                )
            }
            sections.append("【在场及关联角色/设定人设】\n" + entityLines.joined(separator: "\n"))
        }

        let ongoingEvents = state.sortedEpisodicEvents().filter { $0.status == .ongoing }.prefix(5)
        if !ongoingEvents.isEmpty {
            sections.append("【进行中关键事件】\n" + ongoingEvents.map { "- \($0.formattedSummaryLine)" }.joined(separator: "\n"))
        }

        let readyOrPendingThreads = state.threads.values
            .filter { $0.state == .ready || $0.state == .pending }
            .sorted { lhs, rhs in
                (lhs.state == .ready ? 0 : 1, -lhs.updatedAt.timeIntervalSinceReferenceDate, lhs.id)
                    < (rhs.state == .ready ? 0 : 1, -rhs.updatedAt.timeIntervalSinceReferenceDate, rhs.id)
            }
            .prefix(6)
        if !readyOrPendingThreads.isEmpty {
            let lines = readyOrPendingThreads.map { thread in
                let cue = thread.activationCue.isEmpty ? "" : "（触发条件：\(thread.activationCue)）"
                return "- [\(thread.state.rawValue)/\(thread.id)] \(thread.goal)\(cue)"
            }
            sections.append("【可用未决线索（仅在顺理成章时酌情照应）】\n" + lines.joined(separator: "\n"))
        }

        let recentScenes = state.pyramid.recentSceneCards.suffix(4)
        if !recentScenes.isEmpty {
            sections.append("【最近场景卡】\n" + recentScenes.map { "- \($0)" }.joined(separator: "\n"))
        }
        return sections
    }

    private struct ChoiceItemDTO: Decodable {
        @Trimmed var title: String
        @Trimmed var name: String
        @Trimmed var label: String
        @Trimmed var direction: String
        @Trimmed var plot: String
        @Trimmed var summary: String
        @Trimmed var action: String
        @Trimmed var toneNote: String
        @Trimmed var toneNoteCamel: String
        @Trimmed var note: String
        @Trimmed var tensionHook: String
        @Trimmed var tensionHookCamel: String
        @Trimmed var hook: String
        @Trimmed var risk: String
        @DelimitedStringList var involvedEntityIDs: [String]
        @DelimitedStringList var involvedEntityIDsCamel: [String]

        private enum CodingKeys: String, CodingKey {
            case title, name, label, direction, plot, summary, action
            case note, hook, risk
            case toneNote = "tone_note"
            case toneNoteCamel = "toneNote"
            case tensionHook = "tension_hook"
            case tensionHookCamel = "tensionHook"
            case involvedEntityIDs = "involved_entity_ids"
            case involvedEntityIDsCamel = "involvedEntityIDs"
        }

        var resolvedTitle: String {
            [title, name, label].first { !$0.isEmpty } ?? ""
        }

        var resolvedDirection: String {
            [direction, plot, summary, action].first { !$0.isEmpty } ?? ""
        }

        var resolvedToneNote: String {
            [toneNote, toneNoteCamel, note, tensionHook, tensionHookCamel, hook, risk]
                .first { !$0.isEmpty } ?? ""
        }

        var resolvedEntityIDs: [String] {
            involvedEntityIDs.isEmpty ? involvedEntityIDsCamel : involvedEntityIDs
        }
    }

    private struct ChoiceResponseDTO: Decodable {
        private var choices: [LenientElement<ChoiceItemDTO>]?
        private var branches: [LenientElement<ChoiceItemDTO>]?
        private var options: [LenientElement<ChoiceItemDTO>]?

        var items: [ChoiceItemDTO]? {
            (choices ?? branches ?? options)?.compactMap(\.value)
        }
    }

    static func parseChoices(from raw: String, limit: Int = 3) throws -> [StoryChoice] {
        let dto = try decodeChoiceResponse(from: raw)
        guard let rawChoices = dto.items else {
            throw StoryChoiceParseError.invalidStructure("缺少 choices 数组")
        }

        let maxCount = max(1, limit)
        var parsed: [StoryChoice] = []
        var seenTitles = Set<String>()

        for item in rawChoices {
            let title = item.resolvedTitle
            let direction = item.resolvedDirection
            guard !title.isEmpty, !direction.isEmpty else { continue }
            guard seenTitles.insert(title).inserted else { continue }

            parsed.append(
                StoryChoice(
                    id: "choice_\(parsed.count + 1)_\(ContentHash.of(title).prefix(8))",
                    title: title,
                    direction: direction,
                    tensionHook: item.resolvedToneNote,
                    involvedEntityIDs: item.resolvedEntityIDs
                )
            )
            if parsed.count >= maxCount {
                break
            }
        }

        guard !parsed.isEmpty else {
            throw StoryChoiceParseError.invalidStructure("choices 列表为空或缺少必要字段")
        }
        return parsed
    }

    private static func decodeChoiceResponse(from raw: String) throws -> ChoiceResponseDTO {
        let decoder = JSONDecoder()
        var lastError: Error?
        let scan = JSONExtract.firstMatchingSlice(in: raw, allowArrays: false) { _, data in
            do {
                return try decoder.decode(ChoiceResponseDTO.self, from: data)
            } catch {
                lastError = error
                return nil
            }
        }
        if let decoded = scan.result {
            return decoded
        }
        guard scan.sawCandidate else {
            throw StoryChoiceParseError.noJSON
        }
        if let lastError {
            throw StoryChoiceParseError.invalidStructure(
                "分支推演 JSON 结构无效（\(lastError.localizedDescription)）"
            )
        }
        throw StoryChoiceParseError.invalidStructure("分支推演 JSON 结构无效")
    }

    private static func matchesSceneTail(_ page: EntityPage, inLowercased lowerTail: String) -> Bool {
        guard !lowerTail.isEmpty else { return false }
        let cleanName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty, lowerTail.contains(cleanName.lowercased()) {
            return true
        }
        if page.aliases.contains(where: { !$0.isEmpty && lowerTail.contains($0.lowercased()) }) {
            return true
        }
        return page.triggerKeywords.contains { !$0.isEmpty && lowerTail.contains($0.lowercased()) }
    }

    private static func formatEntityPersonaLine(
        page: EntityPage,
        state: NarrativeSnapshot,
        povCharacterID: String?,
        blindSpots: [EpistemicBelief]
    ) -> String {
        var parts: [String] = []
        let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty {
            parts.append("\(page.kind.identityLabel)：\(cleanIdentity)")
        }
        let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty {
            parts.append(
                "\(page.kind.summaryLabel)：\(NarrativeTextUtilities.trimToSentenceBoundary(cleanSummary, maxLength: 140))"
            )
        }
        if page.kind == .character {
            let cleanVoice = page.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanVoice.isEmpty {
                parts.append("说话风格：\(cleanVoice)")
            }
        }
        if !page.hardBoundaries.isEmpty {
            parts.append("\(page.kind.boundariesLabel)：\(page.hardBoundaries.joined(separator: "；"))")
        }
        let filteredFacts = state.visibleFacts(for: page, blindSpots: blindSpots)
            .prefix(4)
            .map { "\(FactAttribute.localized($0.attribute))=\($0.value)" }
        if !filteredFacts.isEmpty {
            parts.append("近况：" + filteredFacts.joined(separator: "；"))
        }
        if page.kind == .character, let povCharacterID, page.id != povCharacterID {
            let publicBeliefs = state.visibleBeliefs(for: page, povCharacterID: povCharacterID)
                .prefix(2)
                .map { "认知[\($0.topic)]：\($0.believedTruth)" }
            if !publicBeliefs.isEmpty {
                parts.append(contentsOf: publicBeliefs)
            }
        }
        return parts.isEmpty
            ? "- [\(page.id)] \(page.name)"
            : "- [\(page.id)] \(page.name)：" + parts.joined(separator: "｜")
    }
}
