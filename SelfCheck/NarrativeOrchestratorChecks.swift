#if DEBUG
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeOrchestratorAndHygieneChecks() {
        // 验证 Apple 平台 NLTokenizer 分词不产生跨词伪 bigram（纯核心抽取配额、grounding 与只读工具已由 TramaCoreTests 覆盖）。
        SelfCheckRunner.check("narrative.appleNLTokenizer") {
            let segmentedWords = ManuscriptIndex.tokenize("林昭在城隍庙找到青铜令牌")
            try SelfCheckRunner.expect(segmentedWords.contains("城隍庙"), "Apple NLTokenizer 分词应包含「城隍庙」(actual=\(segmentedWords))")
            try SelfCheckRunner.expect(!segmentedWords.contains("庙找"), "Apple NLTokenizer 分词不应产生跨词伪 bigram「庙找」")
            return "Apple NLTokenizer 分词 ok"
        }

        // 验证重置本书状态清空叙事设定、剧情、规则、对话与定位状态，完整保留正文与章节。
        SelfCheckRunner.check("narrative.resetBookStatePreservesManuscript") {
            try SelfCheckRunner.withTempDirectory("reset-book") { root in
                let files = FileStore(root: root)
                let projectID = "reset-book-\(UUID().uuidString)"
                let chapter = Chapter(title: "第一章", location: 0)
                let dirtyPayload = ProjectPayload(
                    manuscript: "第一章 雨夜。\n\n林昭推门而入。",
                    chapters: [chapter],
                    messages: [ChatMessage(role: .user, content: "续写")],
                    continuationAnchor: 5,
                    sceneBoundaryOffset: 4,
                    composerDraft: "草稿"
                )
                let session = ProjectSession(
                    project: Project(id: projectID, title: "重置测试"),
                    payload: dirtyPayload,
                    store: files
                )
                session.conversation.requestSnapshots = [RequestSnapshot(modelId: "m1")]
                let sampleEntity = EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "谨慎")
                _ = try session.narrative.commitDelta(
                    PlotNodeDelta(
                        entityPageUpserts: [sampleEntity]
                    ),
                    summary: "初始化设定"
                )

                session.resetBookState()

                let resetState = session.narrative.ensureState().currentState()
                try SelfCheckRunner.expect(
                    session.manuscript == "第一章 雨夜。\n\n林昭推门而入。"
                        && session.chapters == [chapter]
                        && resetState.entityPages.isEmpty
                        && resetState.activeFacts.isEmpty
                        && session.conversation.messages.isEmpty
                        && session.narrative.styleTemplate.isEmpty
                        && session.conversation.requestSnapshots.isEmpty
                        && session.continuationAnchor == nil
                        && session.sceneBoundaryOffset == nil
                        && session.conversation.composerDraft.isEmpty,
                    "重置本书应保留正文与章节，并彻底清空档案、剧情、世界书与对话状态"
                )
                return "重置本书状态（保留正文）ok"
            }
        }
    }
}
#endif
