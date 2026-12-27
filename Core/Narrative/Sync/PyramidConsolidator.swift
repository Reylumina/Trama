import CoreModelKit
import Foundation
import CoreNarrativeKit

/// 分层记忆金字塔滚动巩固器：
/// 将溢出的场拍卡滚动合并为阶段/章节摘要（`closedPlotlines`），
/// 并将溢出的阶段摘要滚动合成为全书卷纲（`volumeOneLiners`），保持上下文常量预算且有确定性离线回退。
enum PyramidConsolidator {

    private struct RollupRule<Root>: Sendable {
        let source: WritableKeyPath<Root, [String]> & Sendable
        let destination: WritableKeyPath<Root, [String]> & Sendable
        let threshold: Int
        let retainedCount: Int
        let fallbackMaxChars: Int
        let buildMessages: @Sendable ([String]) -> [LLMMessage]
        let makePatch: @Sendable (String, Int) -> NarrativePyramidPatch

        func needsRollup(in root: Root) -> Bool {
            root[keyPath: source].count >= threshold
        }

        func pendingItems(in root: Root) -> [String] {
            let items = root[keyPath: source]
            guard items.count >= threshold else { return [] }
            let consumeCount = max(1, items.count - retainedCount)
            return Array(items.prefix(consumeCount))
        }

        func apply(summary: String, consumedCount: Int, to root: inout Root) {
            let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanSummary.isEmpty, consumedCount > 0 else { return }

            var sourceItems = root[keyPath: source]
            let removeCount = min(consumedCount, sourceItems.count)
            if removeCount > 0 {
                sourceItems.removeFirst(removeCount)
                root[keyPath: source] = sourceItems
            }

            var destinationItems = root[keyPath: destination]
            if !destinationItems.contains(cleanSummary) {
                destinationItems.append(cleanSummary)
                root[keyPath: destination] = destinationItems
            }
        }
    }

    private static let sceneRule = RollupRule<NarrativePyramid>(
        source: \.recentSceneCards,
        destination: \.closedPlotlines,
        threshold: NarrativeConfig.Pyramid.sceneCardRollupThreshold,
        retainedCount: NarrativeConfig.Pyramid.retainedRecentSceneCards,
        fallbackMaxChars: NarrativeConfig.Pyramid.sceneSummaryMaxChars,
        buildMessages: { PyramidConsolidator.buildSceneRollupMessages(cards: $0) },
        makePatch: { summary, consumedCount in
            NarrativePyramidPatch(
                addedClosedPlotlines: [summary],
                consumedRecentSceneCardsCount: consumedCount
            )
        }
    )

    private static let volumeRule = RollupRule<NarrativePyramid>(
        source: \.closedPlotlines,
        destination: \.volumeOneLiners,
        threshold: NarrativeConfig.Pyramid.plotlineRollupThreshold,
        retainedCount: NarrativeConfig.Pyramid.retainedRecentPlotlines,
        fallbackMaxChars: NarrativeConfig.Pyramid.volumeSummaryMaxChars,
        buildMessages: { PyramidConsolidator.buildVolumeRollupMessages(plotlines: $0) },
        makePatch: { summary, consumedCount in
            NarrativePyramidPatch(
                addedVolumeOneLiners: [summary],
                consumedClosedPlotlinesCount: consumedCount
            )
        }
    )

    private static let rollupRules: [RollupRule<NarrativePyramid>] = [
        PyramidConsolidator.sceneRule,
        PyramidConsolidator.volumeRule,
    ]

    static func needsSceneRollup(in pyramid: NarrativePyramid) -> Bool {
        sceneRule.needsRollup(in: pyramid)
    }

    static func needsVolumeRollup(in pyramid: NarrativePyramid) -> Bool {
        volumeRule.needsRollup(in: pyramid)
    }

    static func pendingSceneCardsForRollup(in pyramid: NarrativePyramid) -> [String] {
        sceneRule.pendingItems(in: pyramid)
    }

    static func pendingPlotlinesForRollup(in pyramid: NarrativePyramid) -> [String] {
        volumeRule.pendingItems(in: pyramid)
    }

    static func buildSceneRollupMessages(cards: [String]) -> [LLMMessage] {
        buildRollupMessages(
            system: """
            【任务】将连续场拍记录合并为紧凑、客观的阶段摘要。
            【约束】
            1. 保留核心事件因果、关键地点与人物关系变化，采用平实的事实叙述。
            2. 控制在 \(NarrativeConfig.Pyramid.sceneSummaryMaxChars) 字以内，仅输出一至两句纯文本正文。
            """,
            items: cards
        )
    }

    static func buildVolumeRollupMessages(plotlines: [String]) -> [LLMMessage] {
        buildRollupMessages(
            system: """
            【任务】将按时间推进的阶段情节合并为全书卷纲脉络。
            【约束】
            1. 保留核心主线推进、关键决策与主要矛盾转折，高度概括。
            2. 控制在 \(NarrativeConfig.Pyramid.volumeSummaryMaxChars) 字以内，仅输出纯文本正文。
            """,
            items: plotlines
        )
    }

    private static func buildRollupMessages(system: String, items: [String]) -> [LLMMessage] {
        let user = items.enumerated().map { idx, text in
            "\(idx + 1). \(text)"
        }.joined(separator: "\n")
        return [.system(system), .user(user)]
    }

    static func deterministicFallbackSummary(_ items: [String], maxChars: Int) -> String {
        let cleaned = items
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty, maxChars > 0 else { return "" }
        let joined = cleaned.joined(separator: "；")
        guard joined.count > maxChars else { return joined }
        let keep = max(1, maxChars - 1)
        return String(joined.prefix(keep)) + "…"
    }

    static func applySceneRollup(
        summary: String,
        consumedCount: Int,
        to pyramid: inout NarrativePyramid
    ) {
        sceneRule.apply(summary: summary, consumedCount: consumedCount, to: &pyramid)
    }

    static func applyVolumeRollup(
        summary: String,
        consumedCount: Int,
        to pyramid: inout NarrativePyramid
    ) {
        volumeRule.apply(summary: summary, consumedCount: consumedCount, to: &pyramid)
    }
}

@MainActor
extension PyramidConsolidator {

    /// 依次滚动合并溢出的场拍卡与阶段摘要，仅在当前金字塔前缀未被并发修改时提交结果。
    static func consolidatePyramidIfNeeded(
        context: WorldRequestContext,
        session: ProjectSession
    ) async {
        for rule in rollupRules {
            await consolidate(
                rule: rule,
                context: context,
                session: session
            )
        }
    }

    private static func consolidate(
        rule: RollupRule<NarrativePyramid>,
        context: WorldRequestContext,
        session: ProjectSession
    ) async {
        guard !Task.isCancelled, let workspace = session.narrative.state else { return }
        let items = rule.pendingItems(in: workspace.pyramid)
        guard !items.isEmpty else { return }
        let projectID = session.project.id
        let expectedGeneration = ProjectPersistenceRuntime.currentCommitGeneration(for: projectID)

        let summary = await rollupSummary(
            items: items,
            messages: rule.buildMessages(items),
            fallbackMaxChars: rule.fallbackMaxChars,
            context: context
        )
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled,
              ProjectPersistenceRuntime.isCurrentCommitGeneration(expectedGeneration, for: projectID),
              !cleanSummary.isEmpty,
              var latest = session.narrative.state else { return }
        let currentPrefix = Array(latest.pyramid[keyPath: rule.source].prefix(items.count))
        guard currentPrefix == items else { return }

        let patch = rule.makePatch(cleanSummary, items.count)
        if (try? latest.amendHeadLedger(PlotNodeDelta(pyramidPatch: patch))) != nil {
            session.narrative.noteUpdated(latest)
        }
    }

    private static func rollupSummary(
        items: [String],
        messages: [LLMMessage],
        fallbackMaxChars: Int,
        context: WorldRequestContext
    ) async -> String {
        do {
            let raw = try await context.completePlainText(
                messages,
                temperature: NarrativeConfig.Sync.deltaTemperature
            )
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return clean
            }
        } catch {
            // 任一次滚动失败均退回确定性摘要，避免阻塞后续同步批次。
        }
        return deterministicFallbackSummary(items, maxChars: fallbackMaxChars)
    }
}
