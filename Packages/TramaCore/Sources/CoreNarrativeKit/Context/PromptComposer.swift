import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 将写作上下文按固定顺序组装为 system 侧提示词块。
///
/// 装配顺序决定上下文语义，历史消息由后续编排追加。
public enum PromptComposer {

    /// Tier 0 静态前缀的区块装配入口：提示词预览与实际发送共用同一份区块与渲染结果。
    public static func tierZeroBlocks(
        globalPreset: String,
        skills: [Skill],
        aiFlavorRules: String,
        universes: [UniverseEntry] = [],
        imitationTemplate: String = "",
        alwaysOnLorePages: [EntityPage] = []
    ) -> [PromptBlock] {
        var blocks: [PromptBlock] = []
        let cleanPreset = globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if let block = globalPresetBlock(cleanPreset) {
            blocks.append(block)
        }
        let hasGlobalPreset = !cleanPreset.isEmpty
        for skill in skills {
            if let block = skillBlock(
                id: skill.id,
                name: skill.name,
                content: skill.renderedContent(hasGlobalPreset: hasGlobalPreset),
                enabled: skill.enabled
            ) {
                blocks.append(block)
            }
        }
        if let block = aiFlavorRulesBlock(aiFlavorRules) {
            blocks.append(block)
        }
        for universe in universes where universe.enabled {
            if let block = universeBlock(
                id: universe.id,
                name: universe.title,
                content: universe.body
            ) {
                blocks.append(block)
            }
        }
        if let block = imitationTemplateBlock(imitationTemplate) {
            blocks.append(block)
        }
        if let block = alwaysOnLoreBlock(pages: alwaysOnLorePages) {
            blocks.append(block)
        }
        return blocks
    }

    private static func globalPresetBlock(_ raw: String) -> PromptBlock? {
        let preset = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preset.isEmpty else { return nil }
        return PromptBlock(
            key: "preset:global",
            category: .preset,
            title: "全局预设",
            body: preset,
            hasOwnHeading: true
        )
    }

    private static func skillBlock(
        id: String,
        name: String,
        content: String,
        enabled: Bool = true
    ) -> PromptBlock? {
        guard enabled,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return PromptBlock(
            key: "skill:" + id,
            category: .skill,
            title: "技能：" + name,
            body: PromptTemplate.render(PromptLibrary.skillBlockTemplate, [
                "技能名": name,
                "技能内容": content,
            ]),
            hasOwnHeading: true
        )
    }

    private static func aiFlavorRulesBlock(_ raw: String) -> PromptBlock? {
        let rules = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rules.isEmpty else { return nil }
        return PromptBlock(
            key: "preference:style",
            category: .skill,
            title: "全局审查规则",
            body: PromptTemplate.render(PromptLibrary.stylePreferenceTemplate, [
                "aiFlavorRules": rules,
            ])
        )
    }

    private static func universeBlock(
        id: String,
        name: String,
        content: String
    ) -> PromptBlock? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty || !cleanBody.isEmpty else { return nil }
        let displayName = cleanName.isEmpty ? "共享世界书" : cleanName
        return PromptBlock(
            key: "universe:" + id,
            category: .worldbook,
            title: displayName,
            body: PromptTemplate.render(PromptLibrary.universeBlockTemplate, [
                "宇宙名": displayName,
                "内容": cleanBody,
            ]),
            hasOwnHeading: true
        )
    }

    private static func imitationTemplateBlock(_ raw: String) -> PromptBlock? {
        let template = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else { return nil }
        return PromptBlock(
            key: "world:imitation-template",
            category: .worldbook,
            title: "本书仿写模板",
            body: PromptTemplate.render(PromptLibrary.imitationTemplateBlockTemplate, [
                "仿写模板正文": template,
            ])
        )
    }

    private static func alwaysOnLoreBlock(pages: [EntityPage]) -> PromptBlock? {
        let activePages = pages
            .filter { $0.enabled && $0.kind == .lore && $0.activationMode == .always }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }
        guard !activePages.isEmpty else { return nil }
        var loreLines = ["【常驻世界观】"]
        for page in activePages.prefix(24) {
            var loreParts: [String] = []
            let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanIdentity.isEmpty { loreParts.append("类别：\(cleanIdentity)") }
            let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanSummary.isEmpty { loreParts.append(cleanSummary) }
            if !page.hardBoundaries.isEmpty {
                loreParts.append("规则：\(page.hardBoundaries.joined(separator: "；"))")
            }
            if loreParts.isEmpty {
                loreLines.append("- \(page.name)")
            } else {
                loreLines.append("- \(page.name)：" + loreParts.joined(separator: "｜"))
            }
        }
        return PromptBlock(
            key: "narrative:always-lore",
            category: .worldbook,
            title: "常驻世界观",
            body: loreLines.joined(separator: "\n"),
            hasOwnHeading: true
        )
    }

    /// 将块拼接为 system 侧文本，块间以空行分隔。
    public static func systemPrompt(from blocks: [PromptBlock]) -> String {
        blocks.map(\.rendered).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    // MARK: - 语料收集

    public static func corpusMessages(
        rules: String,
        fragments: [String],
        categories: [String] = []
    ) -> [LLMMessage] {
        [
            .system(PromptLibrary.corpusSystem),
            .user(PromptLibrary.corpusRequestBody(
                rules: rules.isEmpty ? nil : rules,
                categories: categories,
                fragments: fragments
            )),
        ]
    }
}
