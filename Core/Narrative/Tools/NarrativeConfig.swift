import Foundation

/// 叙事抽取、状态归约与同步调度的集中命名常量，消除各文件散落的魔法数字。
enum NarrativeConfig {

    /// 实体档案各文本字段最大长度（字符数）。
    enum EntityFieldLimit {
        static let identity = 160
        static let summary = 240
        static let voiceProfile = 140
        static let directoryBrief = 36
        static let threadGoalBrief = 60
    }

    /// 提示词注入已知实体的按类独立保底配额。
    enum EntityPromptQuota {
        static let byKind: [EntityKind: Int] = [
            .character: 30,
            .location: 12,
            .artifact: 10,
            .lore: 10,
        ]
        static let focusedKindMinimum = 40
        static let factsPerEntity = 8
        static let deltaFactsPerEntity = 6
        static let beliefsPerCharacter = 4
        static let activeEvents = 12
        static let recentResolvedEvents = 4
        static let consolidationEntities = 12
        static let entityAnchorCharacters = 40
        static let plotEntityAnchorCharacters = 36
        static let resolvedEventOutcomeCharacters = 48
        static let threadEvidenceCharacters = 40
    }

    /// 提示词事件摘要截断长度。
    enum EventPromptClip {
        static let cause = 56
        static let development = 80
    }

    /// 全书与增量同步切块、前情重叠与采样参数。
    enum Sync {
        static let chunkTargetUTF16 = 3_500
        static let chunkMinBoundaryRatio = 0.65
        static let leadingContextUTF16 = 600
        static let paragraphAlignWindowUTF16 = 120
        static let commitMinimumChars = 40
        static let deltaTemperature = 0.15
        static let dedupeTemperature = 0.1
        static let stageMaxTokens = 4_096
        static let dedupeMaxTokens = 2_048
        static let debounceInterval: Duration = .milliseconds(1_500)
    }

    /// 分层记忆金字塔滚动归并阈值与保留数量。
    enum Pyramid {
        static let sceneCardRollupThreshold = 6
        static let plotlineRollupThreshold = 10
        static let retainedRecentSceneCards = 2
        static let retainedRecentPlotlines = 2
        static let sceneSummaryMaxChars = 120
        static let volumeSummaryMaxChars = 150
    }

    /// 终态档案整理触发阈值。
    enum Consolidation {
        static let minTouchCount = 2
        static let minFactCount = 4
    }

    /// 离线记忆审计与安全整理阈值。
    enum MemoryAudit {
        static let summaryLengthLimit = EntityFieldLimit.summary
        static let summaryCompactTarget = EntityFieldLimit.summary
        static let hardBoundaryCountLimit = 12
        static let activeFactCountLimit = 16
        static let conflictWarningTrimLimit = 2
        static let readyThreadAgeThreshold = 6
        static let pendingThreadAgeThreshold = 12
    }
}
