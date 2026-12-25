import Foundation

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
}

/// 写作台「采纳后落盘」协调器：
/// 仅在作者插入或追加正文后提交剧情节点并执行本地锚定、文风检查与后台增量抽取，
/// 未采纳气泡与候选变体不写入剧情图。
@MainActor
enum CommitCoordinator {

    static let deltaExtractionTemperature: Double = NarrativeConfig.Sync.deltaTemperature
    static var syncTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private static var lockedProjects: Set<String> = []
    private static var lockWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private static let chapterBreakRegex: NSRegularExpression = {
        let pattern = #"^(第[零一二三四五六七八九十百千万0-9]+[章节回幕卷部篇]|序章|楔子|尾声)"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    /// 按书目串行化后台同步、手动补抽与全书同步，避免并发重复应用增量与双倍折叠金字塔。
    static func withProjectSyncLock<T>(
        projectID: String,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        while lockedProjects.contains(projectID) {
            await withCheckedContinuation { continuation in
                lockWaiters[projectID, default: []].append(continuation)
            }
        }
        lockedProjects.insert(projectID)
        defer {
            lockedProjects.remove(projectID)
            if var waiters = lockWaiters[projectID], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    lockWaiters.removeValue(forKey: projectID)
                } else {
                    lockWaiters[projectID] = waiters
                }
                next.resume()
            }
        }
        return try await operation()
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

        var workspace = session.ensureNarrativeState()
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
        workspace.latestStyleLint = lintReport

        let nodeID = "commit_\(UUID().uuidString)"
        let anchor = TextSpanAnchor.make(
            pageIndex: startPage,
            utf16Start: safeOffset,
            utf16Length: insertedUTF16Length,
            quote: String(trimmed.prefix(80)),
            paragraphText: trimmed
        )
        let summarySnippet = compactLineSnippet(trimmed, limit: 32)
        let nodeDelta = PlotNodeDelta(
            pyramidPatch: NarrativePyramidPatch(anchorIndexVersion: workspace.anchorIndex.version)
        )
        let node = PlotNode(
            id: nodeID,
            parentID: previousHeadID,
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

        session.noteNarrativeStateUpdated(
            workspace,
            persistSynchronously: persistSynchronously
        )

        let previousSceneBoundaryOffset = session.payload.sceneBoundaryOffset
        if store.settings.autoSceneContextPruning,
           hasExplicitSceneBreakPrefix(trimmed),
           safeOffset > (session.payload.sceneBoundaryOffset ?? 0) {
            session.setSceneBoundaryOffset(safeOffset)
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
            previousSceneBoundaryOffset: previousSceneBoundaryOffset
        )

        if store.settings.sleepTimeStateSync, trimmed.count >= NarrativeConfig.Sync.commitMinimumChars {
            scheduleColdDeltaSync(
                excerpt: trimmed,
                nodeID: nodeID,
                pageIndex: startPage,
                baseUTF16Offset: safeOffset,
                session: session,
                store: store
            )
        }
        return receipt
    }

    /// 撤销对应采纳提交：取消后台同步、剪除该提交节点并重放状态（保留期间手动编辑的实体档案）。
    static func undoCommit(_ receipt: NarrativeCommitReceipt, session: ProjectSession) {
        cancelPendingSync(projectID: receipt.projectID)
        guard var workspace = session.narrativeState else { return }
        workspace.pendingSyncNodeIDs.removeAll { $0 == receipt.committedNodeID }
        _ = workspace.storyGraph.pruneSubtree { $0.id == receipt.committedNodeID }
        if workspace.storyGraph.nodes[receipt.previousHeadNodeID] != nil {
            workspace.storyGraph.headNodeID = receipt.previousHeadNodeID
        }
        workspace.realignLedgersToHead()
        workspace.anchorIndex = receipt.previousAnchorIndex
        workspace.syncedManuscriptUTF16Offset = min(
            workspace.syncedManuscriptUTF16Offset,
            receipt.previousSyncedOffset
        )
        session.setSceneBoundaryOffset(receipt.previousSceneBoundaryOffset)
        session.noteNarrativeStateUpdated(workspace)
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
        let range = NSRange(location: 0, length: (firstLine as NSString).length)
        return chapterBreakRegex.firstMatch(in: firstLine, range: range) != nil
    }

    /// 重做对应采纳提交：将已撤销的剧情节拍放回图谱、恢复机械锚点，并在增量尚未抽取时重新入队待同步。
    static func redoCommit(_ receipt: NarrativeCommitReceipt, session: ProjectSession) {
        guard var workspace = session.narrativeState else { return }
        do {
            let trimmed = receipt.acceptedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if workspace.storyGraph.nodes[receipt.committedNodeID] == nil {
                let restored = receipt.committedNode
                try workspace.storyGraph.appendNode(restored)
                workspace.applyLedgerDelta(restored.delta, sourceNodeID: restored.id)
                if restored.delta.factEvents.isEmpty,
                   restored.delta.episodicEvents.isEmpty,
                   restored.delta.threadEvents.isEmpty,
                   trimmed.count >= NarrativeConfig.Sync.commitMinimumChars,
                   !workspace.pendingSyncNodeIDs.contains(restored.id) {
                    workspace.pendingSyncNodeIDs.append(restored.id)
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
            session.noteNarrativeStateUpdated(workspace)
        } catch {
            return
        }
    }

    static func cancelPendingSync(projectID: String) {
        syncTasks[projectID]?.task.cancel()
        syncTasks[projectID] = nil
    }

    /// 按需规划下一步 2-3 个剧情分支选项（不修改任何账本，仅返回候选方案供作者抉择）。
    static func suggestNextChoices(
        session: ProjectSession,
        store: AppStore,
        desiredCount: Int = 3,
        excludedTitles: [String] = [],
        preferredAxes: [StoryDirectionAxis] = []
    ) async throws -> [StoryChoice] {
        guard let provider = store.settings.activeProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForActiveProvider()
        let workspace = session.ensureNarrativeState()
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
        let messages = StoryChoicePlanner.buildPlanningMessages(
            state: state,
            manuscriptTail: tail,
            desiredCount: desiredCount,
            context: planningContext
        )
        let request = LLMRequest(
            model: provider.resolvedModel,
            messages: messages,
            stream: false,
            temperature: StoryChoicePlanner.recommendedTemperature,
            maxTokens: max(provider.maxTokens, 2_048),
            failOnLength: true
        )
        let raw = try await client.complete(request)
        return try StoryChoicePlanner.parseChoices(from: raw, limit: desiredCount)
    }
}
