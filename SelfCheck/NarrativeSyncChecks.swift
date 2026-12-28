#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    static func narrativeSyncAndPruningCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 验证 replaceManuscript 重置叙事锚点/同步进度并清除旧书阅读定位与书签，只读会话拒绝覆盖。
            .mainActor("narrative.replaceManuscriptResetsReaderState", lane: .serialUserDefaults) {
                try SelfCheckRunner.withTempDirectory("narrative-sync") { root in
                    let files = FileStore(root: root)

                    let projectID = "narrative-reset-\(UUID().uuidString)"
                    let posKey = ReaderStorageKey.position(projectID)
                    let bkmKey = ReaderStorageKey.bookmark(projectID)
                    UserDefaults.standard.set(128, forKey: posKey)
                    UserDefaults.standard.set(64, forKey: bkmKey)
                    defer {
                        UserDefaults.standard.removeObject(forKey: posKey)
                        UserDefaults.standard.removeObject(forKey: bkmKey)
                    }

                    let session = ProjectSession(
                        project: Project(id: projectID, title: "叙事同步校验"),
                        payload: ProjectPayload(manuscript: "旧正文第一段。"),
                        store: files
                    )
                    defer { session.invalidatePendingSaves() }
                    var ws = session.narrative.ensureState()
                    ws.anchorIndex = AnchorIndex(
                        version: 3,
                        anchors: [
                            MechanicalAnchor(
                                id: "anc_old",
                                kind: .location,
                                surfaceText: "旧码头",
                                span: TextSpanAnchor.make(utf16Start: 0, utf16Length: 3, quote: "旧码头")
                            )
                        ],
                        indexedUTF16Length: 10
                    )
                    ws.syncedManuscriptUTF16Offset = 128
                    session.narrative.noteUpdated(ws)

                    session.replaceManuscript("全新导入的正文。")
                    let resetWS = session.narrative.ensureState()
                    try SelfCheckRunner.expect(resetWS.anchorIndex.anchors.isEmpty, "replaceManuscript 应清零叙事锚点索引")
                    try SelfCheckRunner.expectEqual(resetWS.syncedManuscriptUTF16Offset, 0, "replaceManuscript 应清零同步进度")
                    try SelfCheckRunner.expect(UserDefaults.standard.object(forKey: posKey) == nil, "应清除旧书阅读定位")
                    try SelfCheckRunner.expect(UserDefaults.standard.object(forKey: bkmKey) == nil, "应清除旧书书签")

                    // 只读保护会话不得允许整段替换正文或清空旧书阅读状态。
                    let readOnlyID = "narrative-readonly-\(UUID().uuidString)"
                    let readOnlyPosKey = ReaderStorageKey.position(readOnlyID)
                    UserDefaults.standard.set(96, forKey: readOnlyPosKey)
                    defer { UserDefaults.standard.removeObject(forKey: readOnlyPosKey) }
                    let readOnlySession = ProjectSession(
                        project: Project(id: readOnlyID, title: "只读保护"),
                        payload: ProjectPayload(manuscript: "受损前的旧正文。"),
                        store: files,
                        readOnly: true
                    )
                    readOnlySession.replaceManuscript("不应覆盖")
                    try SelfCheckRunner.expectEqual(readOnlySession.manuscript, "受损前的旧正文。", "只读保护会话应拒绝 replaceManuscript")
                    try SelfCheckRunner.expectEqual(UserDefaults.standard.integer(forKey: readOnlyPosKey), 96, "只读保护会话不得清除阅读定位")
                    return "导入正文重置锚点与阅读键 + 只读保护 ok"
                }
            },

            // 验证非 BMP 代理对真实页起点切片无偏移漂移。
            .concurrent("narrative.readerOffsetAlignment") {
                let pages = [
                    "第零页甲乙丙丁戊己庚",
                    "第一页子丑寅卯辰巳午未",
                    "第二页终章落幕",
                ]
                let source = ReaderPageSource(
                    pageCount: pages.count,
                    pageSize: 12,
                    pageStartOffsets: [0, 10, 21],
                    loader: { idx in pages[idx] }
                )
                try SelfCheckRunner.expectEqual(
                    source.text(in: NSRange(location: 8, length: 6)),
                    "己庚第一页子",
                    "不等长分页应按 pageStartOffsets 精确定位跨页切片"
                )
                return "不等长页起点定位 ok"
            },

            // 验证分段同步切片（断点续切、前情重叠、按段落切分不丢字、到达末尾返回空）。
            .mainActor("narrative.watermarkChunkSync") {
                let paragraph1 = String(repeating: "雾港夜雨敲打着旧码头。", count: 8)
                let paragraph2 = String(repeating: "林昭翻检灯塔铜锁。", count: 8)
                let paragraph3 = String(repeating: "沈清秋推门走进茶室。", count: 8)
                let fullText = [paragraph1, paragraph2, paragraph3].joined(separator: "\n\n")
                let nsFull = fullText as NSString

                let allChunks = NarrativeSyncPipeline.splitIntoSyncChunks(
                    fullText: fullText,
                    startUTF16: 0,
                    targetChunkUTF16: 120,
                    contextOverlapUTF16: 30
                )
                try SelfCheckRunner.expect(allChunks.count >= 2, "应切出至少 2 段")
                try SelfCheckRunner.expectEqual(allChunks.map(\.text).joined(), fullText, "分段切片应完整拼回全文")
                try SelfCheckRunner.expect(allChunks[0].leadingContext.isEmpty, "首段不应携带前情")
                try SelfCheckRunner.expect(!allChunks[1].leadingContext.isEmpty, "续段应携带上段末尾的只读前情")
                try SelfCheckRunner.expect(allChunks[0].text.contains(allChunks[1].leadingContext), "续段前情应来自上段正文")

                let resumeStart = allChunks[0].utf16End
                let resumedChunks = NarrativeSyncPipeline.splitIntoSyncChunks(
                    fullText: fullText,
                    startUTF16: resumeStart,
                    targetChunkUTF16: 120
                )
                try SelfCheckRunner.expectEqual(resumedChunks.first?.utf16Start, resumeStart, "断点续切起点应精确衔接")
                try SelfCheckRunner.expectEqual(resumedChunks.map(\.text).joined(), nsFull.substring(from: resumeStart), "断点续切应拼回未同步尾部")

                let emptyAtTail = NarrativeSyncPipeline.splitIntoSyncChunks(
                    fullText: fullText,
                    startUTF16: nsFull.length,
                    targetChunkUTF16: 120
                )
                try SelfCheckRunner.expect(emptyAtTail.isEmpty, "同步位置到达末尾时不应再生成切片")
                return "分段全书同步切片 + 前情重叠 ok"
            },

            // 验证宿主层显式换场识别、消息自动收起与折叠边界收敛。
            .mainActor("narrative.sceneBreakPrefixAndAutoPrune") {
                try SelfCheckRunner.withTempDirectory("auto-prune") { root in
                    let files = FileStore(root: root)
                    try SelfCheckRunner.expect(CommitCoordinator.hasExplicitSceneBreakPrefix("第十二章 雾散之后\n正文内容"), "应识别分章标题")
                    try SelfCheckRunner.expect(CommitCoordinator.hasExplicitSceneBreakPrefix("***\n新的一天"), "应识别分隔符")
                    try SelfCheckRunner.expect(!CommitCoordinator.hasExplicitSceneBreakPrefix("他推开窗看了一眼外面的雨。"), "不应误判普通句段")

                    let manualMsg = ChatMessage(
                        id: "m_manual",
                        role: .assistant,
                        content: "手工气泡",
                        contextMode: .summaryOnly,
                        prunedSummary: "保留作者手写摘要"
                    )
                    let payload = ProjectPayload(
                        manuscript: "前情。新场正文。",
                        messages: [
                            manualMsg,
                            ChatMessage(id: "m_old1", role: .user, content: "旧场指令一"),
                            ChatMessage(id: "m_old2", role: .assistant, content: "旧场回复二"),
                            ChatMessage(id: "m_new", role: .assistant, content: "新场回复三"),
                        ]
                    )
                    let session = ProjectSession(
                        project: Project(id: "auto-prune-book", title: "自动剪枝验证"),
                        payload: payload,
                        store: files,
                        readOnly: true
                    )
                    var ws = session.narrative.ensureState()
                    ws.reFoldBoundary = ReFoldBoundary(
                        boundaryTurnIndex: 3,
                        stride: 3,
                        foldedStepNotes: [1: "[已折叠步骤 #1]"]
                    )
                    session.narrative.noteUpdated(ws)

                    let prunedCount = session.conversation.autoPruneMessagesBefore(
                        messageID: "m_new",
                        bridgeSummary: "[次日清晨] 旧场冲突已收尾。"
                    )
                    try SelfCheckRunner.expectEqual(prunedCount, 2, "应自动收起 2 条前场消息")
                    try SelfCheckRunner.expectEqual(session.conversation.messages[0].prunedSummary, "保留作者手写摘要", "手工摘要应保留")
                    try SelfCheckRunner.expectEqual(session.conversation.messages[1].contextMode, .excluded, "旧用户消息应标为 excluded")
                    try SelfCheckRunner.expectEqual(session.conversation.messages[2].contextMode, .summaryOnly, "旧助手消息应标为 summaryOnly")
                    try SelfCheckRunner.expectEqual(session.conversation.messages[2].prunedSummary, "[次日清晨] 旧场冲突已收尾。", "桥接摘要应写入")
                    try SelfCheckRunner.expectEqual(session.conversation.messages[3].contextMode, .normal, "新场消息应保持 normal")
                    try SelfCheckRunner.expect((session.narrative.state?.reFoldBoundary.boundaryTurnIndex ?? -1) <= 1, "ReFoldBoundary 应收敛")
                    return "显式换场识别 + 自动换场收起 ok"
                }
            },
        ]
    }
}
#endif
