import CoreNarrativeKit
#if DEBUG
import CoreModelKit
import Foundation

/// 自检用的 JSON 全量备份样本。
enum ArchiveFixture {

    static let firstProjectID = "p-fixture-1"
    static let secondProjectID = "p-fixture-2"

    static func tramaFullBackup() throws -> Data {
        var settings = AppSettings()
        settings.globalPreset = "FIXTURE_PRESET"
        settings.aiFlavorRules = "FIXTURE_FLAVOR"
        settings.inputBudgetTokens = 100_000
        settings.reservedOutputTokens = 8_192
        settings.skills = [Skill(id: "skill-1", name: "测试技能", content: "FIXTURE_SKILL", enabled: true)]
        settings.universeEntries = [UniverseEntry(id: "wb-global", title: "共享设定", body: "共享世界书正文", enabled: true)]
        settings.corpusLibraries = [
            CorpusLibrary(
                id: "corpus-1",
                name: "FIXTURE_CORPUS",
                entries: [CorpusEntry(source: "sample", title: "节选一", text: "冷雨顺着檐角滴落。")],
                enabled: true
            )
        ]
        settings.corpusEnabled = true

        var msg1 = ChatMessage(id: "m-assistant-1", role: .assistant, content: "版本二（选中）")
        msg1.variants = ["版本一", "版本二（选中）"]
        msg1.selectedVariant = 1

        let firstPayload = ProjectPayload(
            manuscript: "第一章 雾港\n\n夜色沉沉。\n\n第二章 雨夜\n\n灯火微明。",
            messages: [
                ChatMessage(id: "m-user-1", role: .user, content: "第一轮要求"),
                msg1,
            ],
            readerOffset: 12,
            readerBookmarkOffset: 34,
            enabledUniverseEntryIDs: ["wb-global"],
            requestSnapshots: [RequestSnapshot(modelId: "m1", omittedHistoryMessages: 3)]
        )
        var firstNarrative = NarrativeState(storyGraph: StoryGraph.makeInitial())
        _ = firstNarrative.applyLedgerDelta(
            PlotNodeDelta(
                entityPageUpserts: [
                    EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "旧书店店主"),
                    EntityPage(id: "c_shen", kind: .character, name: "沈默", identity: "访客"),
                    EntityPage(id: "l_port", kind: .location, name: "雾港", summary: "旧码头"),
                ]
            ),
            sourceNodeID: firstNarrative.storyGraph.headNodeID
        )

        let first = Archive.ProjectBackup(
            project: Project(id: firstProjectID, title: "雾港夜行"),
            payload: firstPayload,
            universeEntries: settings.universeEntries,
            narrative: firstNarrative
        )
        let second = Archive.ProjectBackup(
            project: Project(id: secondProjectID, title: "旧稿", trashedAt: Date(timeIntervalSince1970: 1_700_000_000)),
            payload: ProjectPayload(manuscript: "旧稿正文"),
            universeEntries: []
        )

        return try Archive.makeFullArchive(
            settings: settings,
            projects: [first, second],
            activeProjectID: firstProjectID
        )
    }
}
#endif
