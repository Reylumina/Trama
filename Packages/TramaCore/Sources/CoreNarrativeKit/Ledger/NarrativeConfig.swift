import Foundation

/// 叙事抽取、状态归约与同步调度的集中命名常量，消除各文件散落的魔法数字。
public enum NarrativeConfig {

    /// 实体档案各文本字段最大长度（字符数）。
    public enum EntityFieldLimit {
        public static let identity = 160
        public static let summary = 240
        public static let voiceProfile = 140
        public static let directoryBrief = 36
        public static let threadGoalBrief = 60
    }

    /// 提示词注入已知实体的按类独立保底配额。
    public enum EntityPromptQuota {
        public static let byKind: [EntityKind: Int] = [
            .character: 30,
            .location: 12,
            .artifact: 10,
            .lore: 10,
        ]
        public static let focusedKindMinimum = 40
        public static let factsPerEntity = 8
        public static let deltaFactsPerEntity = 6
        public static let beliefsPerCharacter = 4
        public static let activeEvents = 12
        public static let recentResolvedEvents = 4
        public static let consolidationEntities = 12
        public static let entityAnchorCharacters = 40
        public static let plotEntityAnchorCharacters = 36
        public static let resolvedEventOutcomeCharacters = 48
        public static let threadEvidenceCharacters = 40
    }

    /// 提示词事件摘要截断长度。
    public enum EventPromptClip {
        public static let cause = 56
        public static let development = 80
    }

    /// 全书与增量同步切块、前情重叠与采样参数。
    public enum Sync {
        public static let chunkTargetUTF16 = 3_500
        public static let chunkMinBoundaryRatio = 0.65
        public static let leadingContextUTF16 = 600
        public static let paragraphAlignWindowUTF16 = 120
        public static let commitMinimumChars = 40
        public static let deltaTemperature = 0.15
        public static let dedupeTemperature = 0.1
        public static let stageMaxTokens = 4_096
        public static let dedupeMaxTokens = 2_048
        public static let debounceInterval: Duration = .milliseconds(1_500)
    }

    /// 分层记忆金字塔滚动归并阈值与保留数量。
    public enum Pyramid {
        public static let sceneCardRollupThreshold = 6
        public static let plotlineRollupThreshold = 10
        public static let retainedRecentSceneCards = 2
        public static let retainedRecentPlotlines = 2
        public static let sceneSummaryMaxChars = 120
        public static let volumeSummaryMaxChars = 150
    }

    /// 终态档案整理触发阈值。
    public enum Consolidation {
        public static let minTouchCount = 2
        public static let minFactCount = 4
    }

    /// 离线记忆审计与安全整理阈值。
    public enum MemoryAudit {
        public static let summaryLengthLimit = EntityFieldLimit.summary
        public static let summaryCompactTarget = EntityFieldLimit.summary
        public static let hardBoundaryCountLimit = 12
        public static let activeFactCountLimit = 16
        public static let conflictWarningTrimLimit = 2
        public static let readyThreadAgeThreshold = 6
        public static let pendingThreadAgeThreshold = 12
    }
}
