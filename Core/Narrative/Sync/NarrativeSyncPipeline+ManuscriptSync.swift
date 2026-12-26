import CoreTextKit
import Foundation
import CoreNarrativeKit

struct ManuscriptSyncChunk: Equatable {
    let text: String
    let utf16Start: Int
    let utf16End: Int
    let leadingContext: String

    init(text: String, utf16Start: Int, utf16End: Int, leadingContext: String = "") {
        self.text = text
        self.utf16Start = utf16Start
        self.utf16End = utf16End
        self.leadingContext = leadingContext
    }
}

struct ManuscriptSyncProgress: Equatable {
    let completedChunks: Int
    let totalChunks: Int
    let entitiesAdded: Int
    let eventsUpdated: Int
    let threadsUpdated: Int
    let stageLabel: String

    init(
        completedChunks: Int,
        totalChunks: Int,
        entitiesAdded: Int,
        eventsUpdated: Int,
        threadsUpdated: Int,
        stageLabel: String = ""
    ) {
        self.completedChunks = completedChunks
        self.totalChunks = totalChunks
        self.entitiesAdded = entitiesAdded
        self.eventsUpdated = eventsUpdated
        self.threadsUpdated = threadsUpdated
        self.stageLabel = stageLabel
    }
}

struct ManuscriptSyncResult: Equatable {
    let processedChunks: Int
    let entitiesAdded: Int
    let factsAdded: Int
    let eventsUpdated: Int
    let threadsUpdated: Int
}

extension NarrativeSyncPipeline {

    /// 按自然段或换行边界切分未同步的正文区间（UTF-16 安全，不截断代理对），并为续段附带按段落对齐的只读前情参考。
    static func splitIntoSyncChunks(
        fullText: String,
        startUTF16: Int,
        targetChunkUTF16: Int = NarrativeConfig.Sync.chunkTargetUTF16,
        contextOverlapUTF16: Int = NarrativeConfig.Sync.leadingContextUTF16
    ) -> [ManuscriptSyncChunk] {
        let ns = fullText as NSString
        let length = ns.length
        guard length > 0 else { return [] }

        var cursor = UTF16Boundary.alignComposedBackward(startUTF16, in: ns)
        guard cursor < length else { return [] }

        let safeTarget = max(1, targetChunkUTF16)
        let safeOverlap = max(0, contextOverlapUTF16)
        var chunks: [ManuscriptSyncChunk] = []

        while cursor < length {
            let safeEnd = findChunkEnd(in: ns, from: cursor, length: length, targetChunkUTF16: safeTarget)
            let slice = ns.substring(with: NSRange(location: cursor, length: safeEnd - cursor))
            if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let leadingContext = extractLeadingContext(in: ns, before: cursor, overlapUTF16: safeOverlap)
                chunks.append(
                    ManuscriptSyncChunk(
                        text: slice,
                        utf16Start: cursor,
                        utf16End: safeEnd,
                        leadingContext: leadingContext
                    )
                )
            }
            cursor = safeEnd
        }

        return chunks
    }

    private static func findChunkEnd(
        in ns: NSString,
        from cursor: Int,
        length: Int,
        targetChunkUTF16: Int
    ) -> Int {
        guard length - cursor > targetChunkUTF16 else { return length }
        let safeMaxEnd = UTF16Boundary.alignComposedEnd(cursor + targetChunkUTF16, in: ns, minEnd: cursor + 1)
        let minBoundary = min(
            safeMaxEnd,
            cursor + Int(Double(targetChunkUTF16) * NarrativeConfig.Sync.chunkMinBoundaryRatio)
        )
        let searchRange = NSRange(location: minBoundary, length: max(0, safeMaxEnd - minBoundary))
        let doubleNewline = ns.range(of: "\n\n", options: .backwards, range: searchRange)
        if doubleNewline.location != NSNotFound {
            return max(cursor + 1, min(length, doubleNewline.location + doubleNewline.length))
        }
        let singleNewline = ns.range(of: "\n", options: .backwards, range: searchRange)
        if singleNewline.location != NSNotFound {
            return max(cursor + 1, min(length, singleNewline.location + singleNewline.length))
        }
        return max(cursor + 1, min(length, safeMaxEnd))
    }

    private static func extractLeadingContext(
        in ns: NSString,
        before cursor: Int,
        overlapUTF16: Int
    ) -> String {
        guard cursor > 0, overlapUTF16 > 0 else { return "" }
        let lastContent = ns.rangeOfCharacter(
            from: .whitespacesAndNewlines.inverted,
            options: .backwards,
            range: NSRange(location: 0, length: cursor)
        )
        guard lastContent.location != NSNotFound else { return "" }
        let trimmedCursor = lastContent.location + lastContent.length
        var safeLeadStart = UTF16Boundary.alignComposedBackward(trimmedCursor - overlapUTF16, in: ns)
        if safeLeadStart > 0 {
            let alignRange = NSRange(
                location: safeLeadStart,
                length: min(NarrativeConfig.Sync.paragraphAlignWindowUTF16, trimmedCursor - safeLeadStart)
            )
            let nl = ns.range(of: "\n", options: [], range: alignRange)
            if nl.location != NSNotFound, nl.location + nl.length < trimmedCursor {
                safeLeadStart = nl.location + nl.length
            }
        }
        return ns.substring(with: NSRange(location: safeLeadStart, length: trimmedCursor - safeLeadStart))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 沿上次同步位置分段抽取出档案、事实、关键事件、伏笔与剧情节点，每段即时落盘以支持断点续跑。
    @discardableResult
    static func syncManuscript(
        session: ProjectSession,
        store: AppStore,
        rescanFromStart: Bool = false,
        targetChunkUTF16: Int = NarrativeConfig.Sync.chunkTargetUTF16,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)? = nil
    ) async throws -> ManuscriptSyncResult {
        let context = try WorldRequestContext.makeForNarrativeSync(store: store)

        let projectID = session.project.id
        return try await NarrativeSyncGate.shared.withLock(projectID: projectID) {
            try await syncManuscriptLocked(
                session: session,
                context: context,
                rescanFromStart: rescanFromStart,
                targetChunkUTF16: targetChunkUTF16,
                onProgress: onProgress
            )
        }
    }

    struct ChunkSyncMetrics {
        var entitiesAdded = 0
        var factsAdded = 0
        var eventsUpdated = 0
        var threadsUpdated = 0
        var newlyCreatedEntityIDs: [String] = []
        var entityTouchCounts: [String: Int] = [:]
    }

    private static func resetWorkspaceForFullRescan(_ workspace: inout NarrativeState) {
        workspace.syncedManuscriptUTF16Offset = 0
        // 仅清理未挂接非同步子节点的老旧同步节点，防止重扫全书时重复堆叠剧情线。
        let isSyncNode: (PlotNode) -> Bool = { $0.origin == .manuscriptSync }
        let prunableSyncIDs = Set(
            workspace.storyGraph.nodes.values
                .filter { node in
                    isSyncNode(node)
                        && !workspace.storyGraph.descendants(of: node.id).contains { !isSyncNode($0) }
                }
                .map(\.id)
        )
        if !prunableSyncIDs.isEmpty {
            _ = workspace.storyGraph.pruneSubtree { prunableSyncIDs.contains($0.id) }
        }
        // 重扫必须同步重置活账本、机械锚点与金字塔，消除旧同步节点的残留状态。
        workspace.realignLedgersToHead()
        workspace.anchorIndex = AnchorIndex()
        workspace.pyramid = NarrativePyramid()
    }

    private static func prepareSyncChunks(
        session: ProjectSession,
        startOffset: Int,
        targetChunkUTF16: Int
    ) -> [ManuscriptSyncChunk] {
        let readFromUTF16 = max(0, startOffset - NarrativeConfig.Sync.leadingContextUTF16)
        let pageSlices = session.readManuscriptPageSlices(fromUTF16: readFromUTF16)
        let sliceBaseOffset = pageSlices.first?.utf16Start ?? 0
        let windowText = pageSlices.map(\.text).joined()
        let relativeStart = max(0, startOffset - sliceBaseOffset)
        return splitIntoSyncChunks(
            fullText: windowText,
            startUTF16: relativeStart,
            targetChunkUTF16: targetChunkUTF16
        ).map { chunk in
            ManuscriptSyncChunk(
                text: chunk.text,
                utf16Start: chunk.utf16Start + sliceBaseOffset,
                utf16End: chunk.utf16End + sliceBaseOffset,
                leadingContext: chunk.leadingContext
            )
        }
    }

    private static func syncManuscriptLocked(
        session: ProjectSession,
        context: WorldRequestContext,
        rescanFromStart: Bool,
        targetChunkUTF16: Int,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)?
    ) async throws -> ManuscriptSyncResult {
        var workspace = session.narrative.ensureState()
        if rescanFromStart {
            resetWorkspaceForFullRescan(&workspace)
            session.narrative.noteUpdated(workspace)
        }

        let fullUTF16Length = session.manuscriptUTF16Length
        let chunks = prepareSyncChunks(
            session: session,
            startOffset: workspace.syncedManuscriptUTF16Offset,
            targetChunkUTF16: targetChunkUTF16
        )
        guard !chunks.isEmpty else {
            if workspace.syncedManuscriptUTF16Offset < fullUTF16Length {
                workspace.syncedManuscriptUTF16Offset = fullUTF16Length
                session.narrative.noteUpdated(workspace)
            }
            return ManuscriptSyncResult(
                processedChunks: 0,
                entitiesAdded: 0,
                factsAdded: 0,
                eventsUpdated: 0,
                threadsUpdated: 0
            )
        }

        var metrics = ChunkSyncMetrics()
        let pageSize = max(1, FileStore.bodyPageSize)
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            try await syncSingleChunk(
                chunk,
                index: index,
                totalCount: chunks.count,
                session: session,
                context: context,
                pageSize: pageSize,
                metrics: &metrics,
                onProgress: onProgress
            )
        }

        return await finalizeSyncBatch(
            chunksCount: chunks.count,
            fullUTF16Length: fullUTF16Length,
            metrics: &metrics,
            session: session,
            context: context,
            onProgress: onProgress
        )
    }

    private static func syncSingleChunk(
        _ chunk: ManuscriptSyncChunk,
        index: Int,
        totalCount: Int,
        session: ProjectSession,
        context: WorldRequestContext,
        pageSize: Int,
        metrics: inout ChunkSyncMetrics,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)?
    ) async throws {
        let nodeID = "sync_\(UUID().uuidString)"
        let pageIndex = max(0, chunk.utf16Start / pageSize)
        let projectID = session.project.id

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: index,
                totalChunks: totalCount,
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: "提取档案"
            )
        )
        let stage1 = try await extractEntityStage(
            chunk: chunk,
            nodeID: nodeID,
            pageIndex: pageIndex,
            session: session,
            context: context,
            projectID: projectID
        )

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: index,
                totalChunks: totalCount,
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: "提取剧情"
            )
        )
        let stage2 = try await extractPlotStage(
            chunk: chunk,
            workingWorkspace: stage1.workingWorkspace,
            context: context,
            projectID: projectID
        )

        let chunkCounts = try commitFullRescanChunk(
            chunk: chunk,
            nodeID: nodeID,
            pageIndex: pageIndex,
            stage1: stage1,
            stage2: stage2,
            session: session
        )
        metrics.newlyCreatedEntityIDs.append(contentsOf: chunkCounts.newEntityIDs)
        metrics.entitiesAdded += chunkCounts.newEntityIDs.count
        metrics.factsAdded += stage1.result.factEvents.count
        metrics.eventsUpdated += chunkCounts.eventsUpdated
        metrics.threadsUpdated += chunkCounts.threadsUpdated
        for upsert in stage1.result.upserts where !upsert.id.isEmpty {
            metrics.entityTouchCounts[upsert.id, default: 0] += 1
        }
        for fact in stage1.result.factEvents where !fact.entityID.isEmpty {
            metrics.entityTouchCounts[fact.entityID, default: 0] += 1
        }

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: index + 1,
                totalChunks: totalCount,
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: ""
            )
        )
    }
}
