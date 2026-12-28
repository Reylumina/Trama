#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    static func narrativeCacheAndToolCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 验证未采纳草稿与候选变体隔离、采纳提交保留同页锚点与文风体检、撤销与重做同步回滚头节点。
            .mainActor("narrative.commitOnSelectAndBranchRollback") {
                try SelfCheckRunner.withTempDirectory("commit") { root in
                    let files = FileStore(root: root)

                    let project = Project(id: "commit-book", title: "雾港铁锚")
                    try files.saveProject(project)
                    var settings = AppSettings()
                    settings.sleepTimeStateSync = false
                    try files.saveSettings(settings)

                    let store = AppStore(fileStore: files)
                    let initialPage0 = "第一章 雨夜\n林昭提着灯走过石阶。\n\n"
                    let assistantDraft =
                        "林昭走上栈桥时，檐角冷雨顺着帽檐滴落。他仿佛某种宿命般不由得停住，"
                        + "面前这个旧木箱不是铁锁，而是青铜暗扣——这一切令他迟疑。"
                    var draftMsg = ChatMessage(id: "m_draft", role: .assistant, content: assistantDraft)
                    draftMsg.variants.append("林昭跨过积水，一言未发。")
                    let payload = ProjectPayload(
                        manuscript: initialPage0,
                        messages: [
                            ChatMessage(id: "m_user", role: .user, content: "续写走上栈桥"),
                            draftMsg,
                        ]
                    )
                    try files.savePayload(payload, projectID: project.id)
                    try files.saveBody(initialPage0, chapters: [], projectID: project.id)

                    let session = store.openSession(for: project)
                    let linEntity = EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "守码头人")
                    _ = try session.narrative.commitDelta(
                        PlotNodeDelta(entityPageUpserts: [linEntity]),
                        summary: "初始化人物"
                    )
                    var seeded = session.narrative.ensureState()
                    AnchorExtractor.appendPage(
                        initialPage0,
                        pageIndex: 0,
                        baseUTF16Offset: 0,
                        knownEntities: [linEntity],
                        to: &seeded.anchorIndex
                    )
                    session.narrative.noteUpdated(seeded, persistSynchronously: true)
                    let baseline = session.narrative.ensureState()
                    let baselineNodeCount = baseline.storyGraph.nodes.count
                    let baselineHead = baseline.storyGraph.headNodeID

                    try SelfCheckRunner.expectEqual(
                        session.narrative.state?.storyGraph.nodes.count,
                        baselineNodeCount,
                        "未采纳气泡与多变体绝不能提前修改剧情节点数"
                    )
                    try SelfCheckRunner.expectEqual(
                        session.narrative.state?.storyGraph.headNodeID,
                        baselineHead,
                        "未采纳气泡与多变体绝不能提前修改 headNodeID"
                    )

                    let appendReceipt = session.appendToManuscript(assistantDraft)
                    let commitReceipt = try SelfCheckRunner.expectUnwrap(
                        CommitCoordinator.commitAcceptedProse(
                            appendReceipt.text,
                            sourceMessageID: "m_draft",
                            insertionUTF16Offset: appendReceipt.location,
                            session: session,
                            store: store,
                            persistSynchronously: true
                        ),
                        "采纳正文提交应返回有效回执"
                    )

                    let committedWS = session.narrative.state
                    let anchorEntities = committedWS?.anchorIndex.anchors.compactMap(\.canonicalEntityID) ?? []
                    try SelfCheckRunner.expectEqual(committedWS?.storyGraph.nodes.count, baselineNodeCount + 1, "采纳提交后应追加剧情节点")
                    try SelfCheckRunner.expectEqual(committedWS?.storyGraph.headNodeID, commitReceipt.committedNodeID, "headNodeID 应指向新提交节点")
                    try SelfCheckRunner.expect(anchorEntities.count >= 2, "应保留同页既有机械锚点并追加新锚点 (actual=\(anchorEntities.count))")
                    try SelfCheckRunner.expect(session.narrative.latestStyleLint?.flaggedSpans.isEmpty == false, "应记录旁白文风体检结果")

                    guard case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: project.id) else {
                        throw SelfCheckRunner.Failure(message: "采纳后磁盘应可读取最新叙事状态")
                    }
                    try SelfCheckRunner.expectEqual(reloaded.storyGraph.headNodeID, commitReceipt.committedNodeID, "采纳提交后应同步持久化叙事状态")

                    _ = session.undoLastBodyAppend()
                    CommitCoordinator.undoCommit(commitReceipt, session: session)
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.headNodeID, baselineHead, "撤销采纳后 headNodeID 应退回基线")
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.nodes.count, baselineNodeCount, "撤销采纳后节点数应还原")
                    try SelfCheckRunner.expect(session.narrative.state?.storyGraph.nodes[commitReceipt.committedNodeID] == nil, "撤销采纳后应修剪对应节拍")
                    try SelfCheckRunner.expectEqual(session.manuscript, initialPage0, "撤销采纳后正文应还原")

                    let redoReceipt = session.insertIntoManuscript(appendReceipt.text, at: appendReceipt.location)
                    CommitCoordinator.redoCommit(commitReceipt, session: session)
                    try SelfCheckRunner.expectEqual(redoReceipt.location, appendReceipt.location, "重做提交插入位置应一致")
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.headNodeID, commitReceipt.committedNodeID, "重做提交后 headNodeID 应恢复")
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.nodes.count, baselineNodeCount + 1, "重做提交后节点数应恢复")
                    return "采纳保护 + 同页锚点保留 + 撤销重做 ok"
                }
            },
        ]
    }
}
#endif
