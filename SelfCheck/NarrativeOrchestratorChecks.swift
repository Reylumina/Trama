#if DEBUG
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension SelfCheck {
    static func narrativeOrchestratorAndHygieneCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 验证 Apple 平台 NLTokenizer 分词不产生跨词伪 bigram（纯核心抽取配额、grounding 与只读工具已由 TramaCoreTests 覆盖）。
            .concurrent("narrative.appleNLTokenizer") {
                let segmentedWords = ManuscriptIndex.tokenize("林昭在城隍庙找到青铜令牌")
                try SelfCheckRunner.expect(segmentedWords.contains("城隍庙"), "Apple NLTokenizer 分词应包含「城隍庙」(actual=\(segmentedWords))")
                try SelfCheckRunner.expect(!segmentedWords.contains("庙找"), "Apple NLTokenizer 分词不应产生跨词伪 bigram「庙找」")
                return "Apple NLTokenizer 分词 ok"
            },

            // 验证重置本书状态清空叙事设定、剧情、规则、对话与定位状态，完整保留正文与章节。
            .mainActor("narrative.resetBookStatePreservesManuscript") {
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
                        PlotNodeDelta(entityPageUpserts: [sampleEntity]),
                        summary: "初始化设定"
                    )

                    session.resetBookState()

                    let resetState = session.narrative.ensureState().currentState()
                    try SelfCheckRunner.expectEqual(session.manuscript, "第一章 雨夜。\n\n林昭推门而入。", "重置本书应保留正文")
                    try SelfCheckRunner.expectEqual(session.chapters, [chapter], "重置本书应保留章节")
                    try SelfCheckRunner.expect(resetState.entityPages.isEmpty, "重置本书应清空档案")
                    try SelfCheckRunner.expect(resetState.activeFacts.isEmpty, "重置本书应清空事实")
                    try SelfCheckRunner.expect(session.conversation.messages.isEmpty, "重置本书应清空对话")
                    try SelfCheckRunner.expect(session.narrative.styleTemplate.isEmpty, "重置本书应清空仿写模板")
                    try SelfCheckRunner.expect(session.conversation.requestSnapshots.isEmpty, "重置本书应清空请求快照")
                    try SelfCheckRunner.expectEqual(session.continuationAnchor, nil, "重置本书应清空续写锚点")
                    try SelfCheckRunner.expectEqual(session.sceneBoundaryOffset, nil, "重置本书应清空场景边界")
                    try SelfCheckRunner.expect(session.conversation.composerDraft.isEmpty, "重置本书应清空草稿")
                    return "重置本书状态（保留正文）ok"
                }
            },
        ]
    }
}
#endif
