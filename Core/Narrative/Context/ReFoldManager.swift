import Foundation

/// 历史交互流分块可逆折叠的计算结果。
struct ReFoldPlan: Equatable {
    var messages: [LLMMessage]
    var updatedBoundary: ReFoldBoundary
    var foldedTurnCount: Int
    var deduplicatedToolCount: Int
}

/// 对话历史分块可逆折叠边界：保留前部前缀稳定性并记录按步恢复存根。
struct ReFoldBoundary: Codable, Hashable {
    @DefaultZero var boundaryTurnIndex: Int
    @DefaultOneInt var stride: Int
    @DefaultEmptyIntStringMap var foldedStepNotes: [Int: String]
    @DefaultEmptyIntStringMap var deduplicatedStubs: [Int: String]

    init(
        boundaryTurnIndex: Int = 0,
        stride: Int = 4,
        foldedStepNotes: [Int: String] = [:],
        deduplicatedStubs: [Int: String] = [:]
    ) {
        self.boundaryTurnIndex = max(0, boundaryTurnIndex)
        self.stride = max(1, stride)
        self.foldedStepNotes = foldedStepNotes
        self.deduplicatedStubs = deduplicatedStubs
    }

    private enum CodingKeys: String, CodingKey {
        case boundaryTurnIndex, stride, foldedStepNotes, deduplicatedStubs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedBoundary = try c.decode(Default<ZeroIntDefault>.self, forKey: .boundaryTurnIndex).wrappedValue
        let decodedStride = try c.decode(Default<OneIntDefault>.self, forKey: .stride).wrappedValue
        let decodedNotes = try c.decode(Default<EmptyIntStringMapDefault>.self, forKey: .foldedStepNotes).wrappedValue
        let decodedStubs = try c.decode(Default<EmptyIntStringMapDefault>.self, forKey: .deduplicatedStubs).wrappedValue
        self.init(
            boundaryTurnIndex: decodedBoundary,
            stride: decodedStride,
            foldedStepNotes: decodedNotes,
            deduplicatedStubs: decodedStubs
        )
    }

    /// 历史消息被删改、撤回或重插后，清理从受影响轮次起的折叠边界与存根，防止错位覆盖后续短消息。
    mutating func invalidate(fromTurnIndex turnIndex: Int) {
        if turnIndex <= 0 {
            boundaryTurnIndex = 0
            foldedStepNotes = [:]
            deduplicatedStubs = [:]
            return
        }
        let safeStride = max(1, stride)
        boundaryTurnIndex = min(boundaryTurnIndex, (turnIndex / safeStride) * safeStride)
        foldedStepNotes = foldedStepNotes.filter { $0.key < boundaryTurnIndex }
        deduplicatedStubs = deduplicatedStubs.filter { $0.key < turnIndex }
    }
}

/// 确定性对话流可逆折叠器：通过固定边界步长折叠早期冗余交互与重复工具输出，
/// 保持前部上下文结构稳定以保护前缀缓存，并支持在尾部通过 `restore_turn` 无损复原原文。
enum ReFoldManager {

    /// 活跃历史窗口统一上限（token）。
    static let maxHistoryHorizonTokens = 64_000
    /// 折叠滞回低水位比例：触发折叠后推进到窗口的 65% 以下，避免满窗附近每轮击穿 Tier 1 KV Cache。
    static let hysteresisLowWaterRatio = 0.65

    static func adaptiveHorizonTokens(
        effectiveInputBudget: Int
    ) -> Int {
        min(max(1_024, effectiveInputBudget), maxHistoryHorizonTokens)
    }

    static func lowWaterTokens(for horizon: Int) -> Int {
        max(512, Int((Double(horizon) * hysteresisLowWaterRatio).rounded()))
    }

    static func apply(
        history: [LLMMessage],
        boundary: ReFoldBoundary,
        effectiveInputBudget: Int,
        allowRestoreTool: Bool = true
    ) -> ReFoldPlan {
        guard !history.isEmpty else {
            return ReFoldPlan(
                messages: [],
                updatedBoundary: boundary,
                foldedTurnCount: 0,
                deduplicatedToolCount: 0
            )
        }

        var nextBoundary = boundary
        let stride = max(1, boundary.stride)
        var working = history
        var deduplicatedToolCount = 0

        let recentProtectedCount = min(6, working.count)
        let maxFoldableEnd = max(0, working.count - recentProtectedCount)
        let horizon = adaptiveHorizonTokens(
            effectiveInputBudget: effectiveInputBudget
        )

        var boundaryIdx = min(max(0, (boundary.boundaryTurnIndex / stride) * stride), maxFoldableEnd)
        boundaryIdx = (boundaryIdx / stride) * stride

        // 仅统计当前活跃未折叠窗口 working[boundaryIdx...] 的 token，避免把已滑出窗口的历史重复计入导致每轮推进边界。
        let activeTokens = boundaryIdx < working.count
            ? TokenEstimator.estimate(messages: working[boundaryIdx...])
            : 0
        if activeTokens > horizon {
            let lowWater = lowWaterTokens(for: horizon)
            var estimatedAfterFold = activeTokens
            while boundaryIdx + stride <= maxFoldableEnd, estimatedAfterFold > lowWater {
                let nextIdx = boundaryIdx + stride
                let savedTokens = TokenEstimator.estimate(messages: working[boundaryIdx..<nextIdx])
                boundaryIdx = nextIdx
                estimatedAfterFold = max(0, estimatedAfterFold - savedTokens)
            }
        }

        // 确保滑窗边界不会落在 orphan tool 结果中间，避免破坏 assistant(toolCalls) -> tool 配对。
        while boundaryIdx > 0 && boundaryIdx < working.count && working[boundaryIdx].role == .tool {
            boundaryIdx += 1
        }
        // 尽量跳过边界首位的孤立 assistant/tool，使活跃窗口从完整 user 轮次开始并保留至少一条消息。
        while boundaryIdx > 0,
              boundaryIdx + 1 < working.count,
              working[boundaryIdx].role == .assistant || working[boundaryIdx].role == .tool {
            boundaryIdx += 1
        }

        // 对重复出现的工具返回内容仅保留首次原文，其余替换为指向首次步骤的存根；
        // 禁用工具时只在未折叠窗口内去重，避免存根指向已滑出的步骤。
        nextBoundary.deduplicatedStubs = [:]
        var seenToolOutputs: [String: Int] = [:]
        let dedupStart = allowRestoreTool ? 0 : boundaryIdx
        for idx in working.indices where idx >= dedupStart && working[idx].role == .tool {
            let normalized = working[idx].content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            if let firstIdx = seenToolOutputs[normalized] {
                working[idx].content = "[重复工具结果，内容同步骤 #\(firstIdx)]"
                nextBoundary.deduplicatedStubs[idx] = "step:\(firstIdx)"
                deduplicatedToolCount += 1
            } else {
                seenToolOutputs[normalized] = idx
            }
        }

        nextBoundary.boundaryTurnIndex = boundaryIdx

        // 清理超出当前历史长度或折回边界之外的旧存根，避免撤回/清空对话后键位错配。
        nextBoundary.deduplicatedStubs = nextBoundary.deduplicatedStubs.filter { $0.key < working.count && $0.key >= boundaryIdx }
        nextBoundary.foldedStepNotes = [:]

        guard boundaryIdx > 0 else {
            return ReFoldPlan(
                messages: working,
                updatedBoundary: nextBoundary,
                foldedTurnCount: 0,
                deduplicatedToolCount: deduplicatedToolCount
            )
        }

        // 采用非破坏性滑窗：将 0..<boundaryIdx 折叠为单条紧凑区间提示，尾部交互保留完整原文。
        let restoreHint = allowRestoreTool ? " · 可调用 restore_turn 复原" : ""
        let rangeStub = "[已滑出窗口步骤 #0-\(boundaryIdx - 1)（共 \(boundaryIdx) 条早期交互）\(restoreHint)]"
        nextBoundary.foldedStepNotes[0] = rangeStub

        let remaining = Array(working[boundaryIdx...])
        let resultMessages = [.user(rangeStub)] + remaining

        return ReFoldPlan(
            messages: resultMessages,
            updatedBoundary: nextBoundary,
            foldedTurnCount: boundaryIdx,
            deduplicatedToolCount: deduplicatedToolCount
        )
    }

    /// 按步骤编号或闭区间从无损原始历史中恢复完整交互文本，供尾部追加发送而不破坏前部缓存。
    static func restoreTurns(
        stepRange: String,
        from losslessHistory: [LLMMessage]
    ) -> String {
        guard !losslessHistory.isEmpty else {
            return "当前没有可供恢复的历史交互步骤。"
        }
        let clean = stepRange
            .replacingOccurrences(of: "..", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let parts = clean
            .split(separator: "-")
            .map { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }

        let lower: Int
        let upper: Int
        if parts.count == 1, let single = parts[0] {
            lower = single
            upper = single
        } else if parts.count >= 2, let start = parts[0], let end = parts[1] {
            lower = min(start, end)
            upper = max(start, end)
        } else {
            return "无法解析步骤范围「\(stepRange)」，请传入如 \"2\" 或 \"1-3\" 的步骤编号。"
        }

        let clampedStart = max(0, min(lower, losslessHistory.count - 1))
        let clampedEnd = max(clampedStart, min(upper, losslessHistory.count - 1))
        var lines = ["【恢复的历史步骤 \(clampedStart)-\(clampedEnd)（按需追加于上下文末尾）】"]
        for idx in clampedStart...clampedEnd {
            let msg = losslessHistory[idx]
            lines.append("[步骤 #\(idx) · \(msg.role)]\n\(msg.content)")
        }
        return lines.joined(separator: "\n\n")
    }
}
