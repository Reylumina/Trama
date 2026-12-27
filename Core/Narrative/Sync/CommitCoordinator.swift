import Foundation
import CoreNarrativeKit

/// 正文采纳落盘回执：绑定本次追加生成的剧情节点与退回基准，支持系统撤销/重做同步回滚时间线头与三账本现状。
struct NarrativeCommitReceipt {
    let projectID: String
    let previousHeadNodeID: String
    let committedNodeID: String
    let committedNode: PlotNode
    let previousAnchorIndex: AnchorIndex
    let previousSyncedOffset: Int
    let acceptedText: String
    let pageIndex: Int
    let baseUTF16Offset: Int
    let previousSceneBoundaryOffset: Int?
    let committedSceneBoundaryOffset: Int?
}

/// 写作台「采纳后落盘」协调器：
/// 仅在作者插入或追加正文后提交剧情节点并执行本地锚定、文风检查与后台增量抽取，
/// 未采纳气泡与候选变体不写入剧情图。
@MainActor
enum CommitCoordinator {

    private static var chapterBreakRegex: Regex<Substring> {
        #/^(?:第[零一二三四五六七八九十百千万0-9]+[章节回幕卷部篇]|序章|楔子|尾声)/#
    }

    /// 采纳正文后的同步落盘主入口，并将符合条件的节拍登记至待同步队列按需后台提取。
    @discardableResult
    static func commitAcceptedProse(
        _ text: String,
        sourceMessageID: String?,
        insertionUTF16Offset: Int,
        session: ProjectSession,
        store: AppStore,
        persistSynchronously: Bool = false
    ) -> NarrativeCommitReceipt? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var workspace = session.narrative.ensureState()
        let previousHeadID = workspace.storyGraph.headNodeID
        let stateBeforeCommit = workspace.currentState()
        let previousAnchorIndex = workspace.anchorIndex
        let previousSyncedOffset = workspace.syncedManuscriptUTF16Offset
        let knownEntities = stateBeforeCommit.entityPages.values.sorted { $0.id < $1.id }

        let pageSize = max(1, FileStore.bodyPageSize)
        let safeOffset = max(0, insertionUTF16Offset)
        let insertedUTF16Length = (text as NSString).length
        let totalUTF16Length = session.manuscriptUTF16Length
        let startPage = min(
            max(0, safeOffset / pageSize),
            max(0, max(0, totalUTF16Length - 1) / pageSize)
        )

        AnchorExtractor.appendPage(
            text,
            pageIndex: startPage,
            baseUTF16Offset: safeOffset,
            knownEntities: knownEntities,
            to: &workspace.anchorIndex
        )

        let leadingRange = (text as NSString).range(of: trimmed)
        let leadingUTF16 = leadingRange.location == NSNotFound ? 0 : leadingRange.location
        let lintReport = ProseStyleLinter.lint(
            trimmed,
            pageIndex: startPage,
            baseUTF16Offset: safeOffset + leadingUTF16
        )
        session.narrative.updateStyleLint(lintReport)

        let nodeID = "commit_\(UUID().uuidString)"
        let anchor = TextSpanAnchor.make(
            pageIndex: startPage,
            utf16Start: safeOffset,
            utf16Length: insertedUTF16Length,
            quote: String(trimmed.prefix(80)),
            paragraphText: trimmed
        )
        let summarySnippet = NarrativeSyncPipeline.compactLineSnippet(trimmed, limit: 32)
        let nodeDelta = PlotNodeDelta(
            pyramidPatch: NarrativePyramidPatch(anchorIndexVersion: workspace.anchorIndex.version)
        )
        let node = PlotNode(
            id: nodeID,
            parentID: previousHeadID,
            origin: .userCommit,
            summary: summarySnippet.isEmpty ? "采纳正文" : "采纳正文：\(summarySnippet)",
            manuscriptAnchor: anchor,
            sourceMessageID: sourceMessageID,
            delta: nodeDelta
        )

        do {
            try workspace.storyGraph.appendNode(node)
            workspace.applyLedgerDelta(nodeDelta, sourceNodeID: nodeID)
        } catch {
            return nil
        }

        if trimmed.count >= NarrativeConfig.Sync.commitMinimumChars, !workspace.pendingSyncNodeIDs.contains(nodeID) {
            workspace.pendingSyncNodeIDs.append(nodeID)
        }

        session.narrative.noteUpdated(
            workspace,
            persistSynchronously: persistSynchronously
        )

        let previousSceneBoundaryOffset = session.sceneBoundaryOffset
        var committedSceneBoundaryOffset = previousSceneBoundaryOffset
        if store.settings.autoSceneContextPruning,
           hasExplicitSceneBreakPrefix(trimmed),
           safeOffset > (session.sceneBoundaryOffset ?? 0) {
            session.setSceneBoundaryOffset(safeOffset)
            committedSceneBoundaryOffset = safeOffset
        }

        let receipt = NarrativeCommitReceipt(
            projectID: session.project.id,
            previousHeadNodeID: previousHeadID,
            committedNodeID: nodeID,
            committedNode: node,
            previousAnchorIndex: previousAnchorIndex,
            previousSyncedOffset: previousSyncedOffset,
            acceptedText: text,
            pageIndex: startPage,
            baseUTF16Offset: safeOffset,
            previousSceneBoundaryOffset: previousSceneBoundaryOffset,
            committedSceneBoundaryOffset: committedSceneBoundaryOffset
        )

        if store.settings.sleepTimeStateSync, trimmed.count >= NarrativeConfig.Sync.commitMinimumChars {
            let commitGeneration = ProjectPersistenceRuntime.advanceCommitGeneration(for: session.project.id)
            NarrativeSyncPipeline.scheduleColdDeltaSync(
                excerpt: trimmed,
                nodeID: nodeID,
                pageIndex: startPage,
                baseUTF16Offset: safeOffset,
                session: session,
                store: store,
                commitGeneration: commitGeneration
            )
        }
        return receipt
    }

    /// 撤销对应采纳提交：取消后台同步、保留期间手动编辑的修订补丁并剪除该提交节点后重放状态。
    static func undoCommit(_ receipt: NarrativeCommitReceipt, session: ProjectSession) {
        cancelPendingSync(projectID: receipt.projectID)
        guard var workspace = session.narrative.state else { return }
        let orphanedAmendments = workspace.storyGraph.nodes[receipt.committedNodeID]?.amendments ?? []
        workspace.pendingSyncNodeIDs.removeAll { $0 == receipt.committedNodeID }
        _ = workspace.storyGraph.pruneSubtree { $0.id == receipt.committedNodeID }
        if workspace.storyGraph.nodes[receipt.previousHeadNodeID] != nil {
            workspace.storyGraph.headNodeID = receipt.previousHeadNodeID
        }
        if !orphanedAmendments.isEmpty,
           var parentNode = workspace.storyGraph.nodes[workspace.storyGraph.headNodeID] {
            parentNode.amendments.append(contentsOf: orphanedAmendments)
            workspace.storyGraph.nodes[parentNode.id] = parentNode
        }
        workspace.realignLedgersToHead()
        workspace.anchorIndex = receipt.previousAnchorIndex
        workspace.syncedManuscriptUTF16Offset = min(
            workspace.syncedManuscriptUTF16Offset,
            receipt.previousSyncedOffset
        )
        session.setSceneBoundaryOffset(receipt.previousSceneBoundaryOffset)
        session.narrative.noteUpdated(workspace)
    }

    /// 判断采纳正文首行是否带有显式换场或分章标记（零延迟本地边界识别）。
    static func hasExplicitSceneBreakPrefix(_ text: String) -> Bool {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        guard !firstLine.isEmpty else { return false }
        if firstLine == "***" || firstLine == "---" || firstLine == "===" || firstLine == "——" {
            return true
        }
        if firstLine.hasPrefix("# ") {
            return true
        }
        return firstLine.firstMatch(of: chapterBreakRegex) != nil
    }

    /// 重做对应采纳提交：将已撤销的剧情节拍放回图谱、恢复机械锚点，并在增量尚未抽取时重新入队待同步。
    static func redoCommit(
        _ receipt: NarrativeCommitReceipt,
        session: ProjectSession,
        store: AppStore? = nil
    ) {
        let commitGeneration = ProjectPersistenceRuntime.advanceCommitGeneration(for: receipt.projectID)
        guard var workspace = session.narrative.state else { return }
        do {
            let trimmed = receipt.acceptedText.trimmingCharacters(in: .whitespacesAndNewlines)
            var needsColdSync = false
            if workspace.storyGraph.nodes[receipt.committedNodeID] == nil {
                let restored = receipt.committedNode
                try workspace.storyGraph.appendNode(restored)
                workspace.applyLedgerDelta(restored.delta, sourceNodeID: restored.id)
                if restored.delta.factEvents.isEmpty,
                   restored.delta.episodicEvents.isEmpty,
                   restored.delta.threadEvents.isEmpty,
                   trimmed.count >= NarrativeConfig.Sync.commitMinimumChars {
                    needsColdSync = true
                    if !workspace.pendingSyncNodeIDs.contains(restored.id) {
                        workspace.pendingSyncNodeIDs.append(restored.id)
                    }
                }
            } else if let existing = workspace.storyGraph.nodes[receipt.committedNodeID] {
                workspace.storyGraph.headNodeID = existing.id
                workspace.realignLedgersToHead()
            }
            let knownEntities = workspace.currentState().entityPages.values.sorted { $0.id < $1.id }
            AnchorExtractor.appendPage(
                receipt.acceptedText,
                pageIndex: receipt.pageIndex,
                baseUTF16Offset: receipt.baseUTF16Offset,
                knownEntities: knownEntities,
                to: &workspace.anchorIndex
            )
            session.setSceneBoundaryOffset(receipt.committedSceneBoundaryOffset)
            session.narrative.noteUpdated(workspace)
            if needsColdSync,
               let store,
               store.settings.sleepTimeStateSync {
                NarrativeSyncPipeline.scheduleColdDeltaSync(
                    excerpt: trimmed,
                    nodeID: receipt.committedNodeID,
                    pageIndex: receipt.pageIndex,
                    baseUTF16Offset: receipt.baseUTF16Offset,
                    session: session,
                    store: store,
                    commitGeneration: commitGeneration
                )
            }
        } catch {
            NarrativeSyncPipeline.logFailure(
                error,
                mode: .incrementalCommit,
                stage: "重做采纳提交",
                projectID: receipt.projectID
            )
        }
    }

    static func cancelPendingSync(projectID: String) {
        _ = ProjectPersistenceRuntime.advanceCommitGeneration(for: projectID)
        Task {
            await ProjectPersistenceRuntime.cancelScheduledTask(projectID: projectID)
        }
    }
}
