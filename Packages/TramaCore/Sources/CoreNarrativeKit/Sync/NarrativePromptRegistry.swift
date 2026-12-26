import CoreModelKit
import Foundation

/// 集中托管叙事抽取相关的 System Prompt。
/// 实体类型列表与 `facts.attribute` 规范白名单分别由 `EntityKind.allCases`
/// 与 `FactAttribute` 单源键定义动态生成，避免提示词与代码定义漂移。
public enum NarrativePromptRegistry {

    // MARK: - 单源白名单

    private struct FactAttributeEntry {
        let key: String
        let note: String
        let placeholder: String?
    }

    private struct KindAttributeSpec {
        let kind: EntityKind
        let entries: [FactAttributeEntry]
    }

    private static let kindAttributeSpecs: [KindAttributeSpec] = [
        KindAttributeSpec(
            kind: .character,
            entries: [
                FactAttributeEntry(key: FactAttribute.Key.location, note: "当前位置", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.possession, note: "持有物", placeholder: "<物件>"),
                FactAttributeEntry(key: FactAttribute.Key.condition, note: "伤势/身体/情绪", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.goal, note: "当前目标", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.status, note: "当前处境", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.relation, note: "对某人的关系态度", placeholder: "<对象名>"),
            ]
        ),
        KindAttributeSpec(
            kind: .location,
            entries: [
                FactAttributeEntry(key: FactAttribute.Key.layout, note: "空间格局", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.atmosphere, note: "环境氛围", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.access, note: "出入限制", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.status, note: "当前状态", placeholder: nil),
            ]
        ),
        KindAttributeSpec(
            kind: .artifact,
            entries: [
                FactAttributeEntry(key: FactAttribute.Key.owner, note: "持有者", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.location, note: "所在位置", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.capability, note: "用途/能力", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.cost, note: "触发代价或损耗", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.status, note: "当前状态", placeholder: nil),
            ]
        ),
        KindAttributeSpec(
            kind: .lore,
            entries: [
                FactAttributeEntry(key: FactAttribute.Key.rule, note: "机制与铁律", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.faction, note: "势力/阵营", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.history, note: "历史渊源", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.exception, note: "规则例外", placeholder: nil),
                FactAttributeEntry(key: FactAttribute.Key.status, note: "当前状态", placeholder: nil),
            ]
        ),
    ]

    /// 实体类型枚举的管道分隔形式（如 `character|location|artifact|lore`）。
    public static var entityKindPattern: String {
        EntityKind.allCases.map(\.rawValue).joined(separator: "|")
    }

    /// 实体类型的反引号斜杠分隔列表（如 `` `character` / `location` / ... ``）。
    public static var entityKindSlashList: String {
        EntityKind.allCases.map { "`\($0.rawValue)`" }.joined(separator: " / ")
    }

    /// 实体类型的中文枚举说明（如 `` `character`（人物）、...与 `lore`（世界观） ``）。
    public static var entityKindDescriptions: String {
        let items = EntityKind.allCases.map { "`\($0.rawValue)`（\($0.displayName)）" }
        guard let last = items.last else { return "" }
        if items.count == 1 { return last }
        return items.dropLast().joined(separator: "、") + "与" + last
    }

    /// 指定实体分类对应的规范事实属性键。
    public static func canonicalFactAttributeKeys(for kind: EntityKind) -> [String] {
        kindAttributeSpecs.first { $0.kind == kind }?.entries.map(\.key) ?? []
    }

    /// 全部实体分类使用到的规范事实属性键（按分类顺序，可能重复）。
    public static var allCanonicalFactAttributeKeys: [String] {
        kindAttributeSpecs.flatMap { $0.entries.map(\.key) }
    }

    private static var annotatedWhitelistBullets: String {
        kindAttributeSpecs.map { spec in
            let items = spec.entries.map { entry -> String in
                let annotated = entry.placeholder.map { "`\(entry.key)` 或 `\(entry.key):\($0)`" } ?? "`\(entry.key)`"
                return "\(annotated)（\(entry.note)）"
            }
            return "- `\(spec.kind.rawValue)`：" + items.joined(separator: "、")
        }
        .joined(separator: "；\n")
    }

    private static var inlineWhitelistText: String {
        kindAttributeSpecs.map { spec in
            let items = spec.entries.map { entry -> String in
                entry.placeholder.map { "`\(entry.key)`（或 `\(entry.key):\($0)`）" } ?? "`\(entry.key)`"
            }
            return "`\(spec.kind.rawValue)` 用 " + items.joined(separator: " / ")
        }
        .joined(separator: "；")
    }

    // MARK: - 增量抽取 Prompt

    public static var deltaExtractionSystemPrompt: String {
        """
        【任务】
        从「本段新增正文」中抽取已明确发生的叙事状态变更（新实体、持久化事实、角色认知、剧情事件、伏笔迁移与场次切换）。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"new_entities":[{"name":"","kind":"\(entityKindPattern)","identity":"","aliases":[""],"trigger_keywords":[""],"quote":""}],"facts":[{"entity_id":"","attribute":"","value":"","quote":"","retracted":false}],"negated_fact_ids":[""],"beliefs":[{"belief_id":"","character_id":"","topic":"","believed_truth":"","knows_secret":false,"quote":""}],"negated_belief_ids":[""],"threads":[{"thread_id":"","action":"plant|ready|enacted|satisfied|invalidated|update","goal":"","activation_cue":"","recurrence":"once|recurring","related_entity_ids":[""],"quote":""}],"events":[{"id":"","title":"","arc":"","scene":"","participants":[""],"cause":"","development":"","outcome":"","status":"ongoing|resolved","quote":""}],"scene_card":"","scene_transition":{"shifted":false,"previous_layer":"canon_ongoing|canon_closed|subjective_insert","time_anchor":"","neutral_bridge":""}}

        【硬性约束】
        1. 严禁输出未来计划、待办或创作建议，只记录「本段新增正文」中已明确发生的变更。
        2. 引用已有对象必须使用下方短编号：实体填 `"E1"`（本轮新建实体填 `"NEW:实体名"`），认知填 `"B1"`，进行中事件填 `"EV1"`，伏笔填 `"T1"`；严禁将不同人物混用同一短编号。
        3. `new_entities` 仅收录不在已知列表内且正文有明确专名的新实体，严格区分 \(entityKindSlashList)（戏外写作规范不归入 `lore`）。
        4. 严禁把无归属泛称或临时称谓（如「师父」「掌柜」「小二」「侍卫」「黑衣人」「少年」「老者」「哥哥」「医生」「警官」「路人」）单独建档或写入任何实体的 `aliases`。
        5. `new_entities`、`facts`、`beliefs`、`events` 必须附上本段正文逐字短引用 `quote`；找不到原文依据时留空或省略，禁止编造。
        6. `facts.attribute` 严格使用规范英文键：\(inlineWhitelistText)。严禁将瞬时动作、修辞或单句试探写入 `facts`。
        7. `beliefs` 仅在正文明确写出亲眼目睹、听闻、阅读、欺瞒、误判或知情转变时记录；更新已有认知必须在 `belief_id` 填 `"B1"` 原位覆盖，不得换词重复新建。
        8. `events` 仅记录实质性剧情推进：延续进行中事件必须复用 `"EV1"` 且不擅改原标题，只补充新增的 `development` / `outcome`；`participants` 仅填参与人物短编号；若「近期已完结事件」在本段仅被提及或复盘，严禁重开新事件；因果收束时设 `status` 为 `"resolved"`。
        9. `threads` 推进或收束优先复用 `"T1"`；一次性伏笔（`once`）彻底兑现时直接设 `action` 为 `"satisfied"`。
        10. 若本段明确推翻或使下方「当前近况」/「当前认知」失效，将对应短编号填入 `negated_fact_ids` / `negated_belief_ids`。
        11. `scene_transition` 仅在发生明确时间跳跃、地点转移、视角切换或冲突完结时置 `shifted: true`；`time_anchor` 保留明确时间线索；`neutral_bridge` 用 1 句客观中性事实概括前情结果。若本段属于主观心理、梦境或回忆插曲，将 `previous_layer` 设为 `"subjective_insert"`，且不得向 `facts` 或当前主线 `events` 写入客观变更。
        12. 若某类无变更，对应数组返回 `[]`。
        """
    }

    public static var plotExtractionSystemPrompt: String {
        """
        【任务】
        基于已定型的实体列表，从「本段新增正文」中抽取剧情事件、角色认知变化、伏笔状态迁移与叙事层级信号。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"events":[{"id":"","title":"","arc":"","scene":"","participants":[""],"cause":"","development":"","outcome":"","status":"ongoing|resolved","quote":""}],"beliefs":[{"belief_id":"","character_id":"","topic":"","believed_truth":"","knows_secret":false,"quote":""}],"negated_belief_ids":[""],"threads":[{"thread_id":"","action":"plant|ready|enacted|satisfied|invalidated|update","goal":"","activation_cue":"","recurrence":"once|recurring","related_entity_ids":[""],"quote":""}],"scene_card":"","scene_transition":{"shifted":false,"previous_layer":"canon_ongoing|canon_closed|subjective_insert","time_anchor":"","neutral_bridge":""}}

        【硬性约束】
        1. 严禁输出未来计划、待办或创作建议，也不需要重建实体档案或零散属性。
        2. 引用已知对象必须填写对应短编号（实体 `"E1"`、认知 `"B1"`、进行中事件 `"EV1"`、伏笔 `"T1"`）。
        3. `events` 以有剧情意义的场景事件为单位，用连贯叙述概括 `cause` / `development` / `outcome`（避免逐句流水账）；延续进行中事件必须复用 `"EV1"` 且不擅改原标题，只补充本段新增发展或结局；`participants` 仅填参与人物短编号；「近期已完结事件」在本段仅被提及或复盘时禁止重开；因果收束时设 `status` 为 `"resolved"`。
        4. `beliefs` 严格区分客观事实与角色认知，仅在正文明确写出目睹、听闻、阅读、欺瞒、误判或知情转变且能附上原文逐字短引用 `quote` 时记录，不得把“未提及某人”臆断为不知情；更新已有认知须填 `belief_id: "B1"` 原位覆盖，失效或公开为常识的认知将 `"B1"` 填入 `negated_belief_ids`。
        5. `threads` 区分计划与已兑现动作；一次性伏笔（`once`）彻底兑现时设 `action` 为 `"satisfied"`，有推进则用 `"ready"` / `"enacted"` / `"update"`。
        6. 每条 `events` 与 `beliefs` 必须附上本段正文逐字短引用 `quote`；若某类无变更则返回 `[]`。
        7. 若本段属于主观心理、梦境或回忆插曲而未改变当前现实主线，将 `scene_transition.previous_layer` 设为 `"subjective_insert"`，不要把梦境或回忆写入主线 `events`。
        """
    }

    // MARK: - 档案抽取与整理 Prompt

    public static func entityExtractionSystemPrompt(
        targetKind: EntityKind? = nil,
        includeFacts: Bool = false
    ) -> String {
        let kindScopeInstruction: String
        if let targetKind {
            kindScopeInstruction = "本次只需重点提取并完善分类为 `\(targetKind.rawValue)`（\(targetKind.displayName)）的条目。"
        } else {
            kindScopeInstruction = "请区分正文中活跃的四类档案：\(entityKindDescriptions)。"
        }

        let schemaLine: String
        let factsInstruction: String
        if includeFacts {
            schemaLine = #"{"entities":[{"id":"","changed":true,"kind":"\#(entityKindPattern)","name":"","aliases":[""],"trigger_keywords":[""],"activation_mode":"mentioned|always","identity":"","summary":"","voice_profile":"","hard_boundaries":[""]}],"facts":[{"entity_id":"","attribute":"","value":"","quote":"","retracted":false}],"negated_fact_ids":[""]}"#
            factsInstruction = """
            7. `facts` 仅记录「本段待提取正文」中明确发生的持久化状态变化，属性键 `attribute` 必须严格选用以下规范英文键：
            \(annotatedWhitelistBullets)。
               严禁把推门、倒茶、质问、转身等瞬时动作、修辞比喻或单句试探话术写入 `facts`。
            8. 每条 `facts` 的 `entity_id` 必须填已有实体短编号（如 `"E1"`）或本轮新建实体的 `"NEW:实体名"`，并附上本段正文逐字短引用 `quote`；无精确状态变化时返回 `[]`。
            9. 若本段正文明确推翻、完成或使下方「当前近况」中的某条记录失效（如已离开旧地点、旧目标已完成、物件已交出），请将对应短编号填入 `negated_fact_ids`（如 `["F1"]`）。
            """
        } else {
            schemaLine = #"{"entities":[{"id":"","changed":true,"kind":"\#(entityKindPattern)","name":"","aliases":[""],"trigger_keywords":[""],"activation_mode":"mentioned|always","identity":"","summary":"","voice_profile":"","hard_boundaries":[""]}]}"#
            factsInstruction = ""
        }

        return """
        【任务】
        从「本段待提取正文」中提取并更新四类设定档案\(includeFacts ? "及持久化动态事实" : "")。\(kindScopeInstruction)

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        \(schemaLine)

        【分类与字段定义（各字段分工独立，禁止互相抄写）】
        - `character`（人物）：有自主行动或视角的角色。`identity` 写核心身份、职务与立场；`summary` 只写稳定性格、价值观与长期背景（不写当前位置、瞬时动作或单场处境）；`voice_profile` 写说话口吻与用词习惯；`hard_boundaries` 写人物底线与不可违背的原则。
        - `location`（地点）：具体物理场所。`identity` 写位置与所属区域；`summary` 写相对稳定的空间布局与环境特色；`hard_boundaries` 写地形或准入限制；`voice_profile` 留空。
        - `artifact`（物件）：可持有或使用的道具、信物与器物。`identity` 写归属或来历；`summary` 写外观特征与核心用途；`hard_boundaries` 写触发条件、代价或损耗限制；`voice_profile` 留空。
        - `lore`（世界观）：世界内的力量体系、宗门势力、社会制度、历史事件或自然法则（不得将戏外作者写作规范归入 `lore`）。`identity` 写所属类别；`summary` 写机制与内容；`hard_boundaries` 写不可违背的规则与例外；`trigger_keywords` 填正文中能触发该词条的关键词（不重复名称本身）；仅作用于全局的基础铁律设 `activation_mode` 为 `"always"`，其余保持 `"mentioned"`。

        【硬性约束】
        1. 引用已有档案时，必须在 `id` 填写对应短编号（如 `"E1"`）并确认 `name` 与该档案一致，严禁把不同人物合并到同一短编号。若档案无需修改，设 `"changed": false` 或省略；仅在出现持久性设定变化或新信息时设 `"changed": true`，对有变化的字段输出融合旧信息后的完整精炼快照，未变化字段留空 `""`。
        2. 严禁跨分类复用同名档案（如同名地点与势力须分别建档）。
        3. 严禁把无归属泛称或临时称谓（如「师父」「掌柜」「小二」「侍卫」「黑衣人」「少年」「老者」「哥哥」「医生」「警官」「路人」）单独建档或写入任何实体的 `aliases`。
        4. 本段新出现且有明确专名的重要实体可新建档案（`id` 留空，`"changed": true`），内容必须严格依据「本段待提取正文」，不得重复新建仅出现在只读前情中的实体，也不得臆造。
        5. `summary` 控制在 1 至 3 句凝练概括（不超过 \(NarrativeConfig.EntityFieldLimit.summary) 字）；非 `character` 分类禁止填写 `voice_profile`。
        6. 若某类无新增或变化，对应数组返回 `[]`。
        \(factsInstruction)
        """
    }

    public static var consolidationSystemPrompt: String {
        """
        【任务】
        对本轮同步后的实体档案与活跃近况执行去重、精简与失效清理。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"entities":[{"id":"","changed":true,"identity":"","summary":"","voice_profile":"","hard_boundaries":[""]}],"negated_fact_ids":[""]}

        【硬性约束】
        1. 严禁虚构正文中不存在的新设定；必须使用下方给定的短编号（如 `"E1"`、`"F1"`）。
        2. 消除 `identity`、`summary`、`voice_profile` 之间的重复表达与同义复述，修整断句残片；若某实体已足够干净，设 `"changed": false` 或省略。
        3. `character.summary` 仅保留稳定性格、价值观与长期背景，剔除过时的位置、短期目标或瞬时动作；无需改动的字段留空 `""` 即可保留原值。
        4. 核查每个实体下方的「当前近况」（`F1/F2…`）：将已被后续剧情推翻、早已完成、彼此矛盾或误记为近况的瞬时动作编号填入 `negated_fact_ids`（如 `["F1","F3"]`）。
        5. 仅整理档案与近况，不得生成或改动任何剧情线事件。
        """
    }
}
