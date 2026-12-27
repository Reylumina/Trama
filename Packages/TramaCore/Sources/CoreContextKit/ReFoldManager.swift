import CoreModelKit
import Foundation

/// 历史交互流分块可逆折叠的计算结果。
public struct ReFoldPlan: Equatable, Sendable {
    public var messages: [LLMMessage]
    public var updatedBoundary: ReFoldBoundary
    public var foldedTurnCount: Int
    public var deduplicatedToolCount: Int

    public init(
        messages: [LLMMessage],
        updatedBoundary: ReFoldBoundary,
        foldedTurnCount: Int,
        deduplicatedToolCount: Int
    ) {
        self.messages = messages
        self.updatedBoundary = updatedBoundary
        self.foldedTurnCount = foldedTurnCount
        self.deduplicatedToolCount = deduplicatedToolCount
    }
}

/// 对话历史分块可逆折叠边界：保留前部前缀稳定性并记录按步恢复存根。
public struct ReFoldBoundary: Codable, Hashable, Sendable {
    public enum StrideDefault: DefaultValueProvider {
        public static let defaultValue = 4
    }

    @DefaultZero public var boundaryTurnIndex: Int
    @Default<StrideDefault> public var stride: Int
    @DefaultEmptyIntStringMap public var foldedStepNotes: [Int: String]
    @DefaultEmptyIntStringMap public var deduplicatedStubs: [Int: String]

    public init(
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

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedBoundary = try c.decode(Default<ZeroIntDefault>.self, forKey: .boundaryTurnIndex).wrappedValue
        let decodedStride = try c.decode(Default<StrideDefault>.self, forKey: .stride).wrappedValue
        let decodedNotes = try c.decode(Default<EmptyIntStringMapDefault>.self, forKey: .foldedStepNotes).wrappedValue
        let decodedStubs = try c.decode(Default<EmptyIntStringMapDefault>.self, forKey: .deduplicatedStubs).wrappedValue
        self.init(
            boundaryTurnIndex: decodedBoundary,
            stride: decodedStride,
            foldedStepNotes: decodedNotes,
            deduplicatedStubs: decodedStubs
        )
    }

    /// 删改、撤回或重插历史消息后，清理受影响轮次及之后的折叠边界与存根，避免错位覆盖后续消息。
    public mutating func invalidate(fromTurnIndex turnIndex: Int) {
        if turnIndex <= 0 {
            boundaryTurnIndex = 0
            foldedStepNotes = [:]
            deduplicatedStubs = [:]
            return
        }
        let safeStride = max(1, stride)
        boundaryTurnIndex = min(boundaryTurnIndex, (turnIndex / safeStride) * safeStride)
        foldedStepNotes = foldedStepNotes.filter { $0.key < boundaryTurnIndex }
        let stubLimit = boundaryTurnIndex == 0 ? 0 : turnIndex
        deduplicatedStubs = deduplicatedStubs.filter { $0.key < stubLimit }
    }
}

/// 对话流可逆折叠器，Trama 与 Muse 共用。
public enum ReFoldManager {

    /// 活跃历史窗口统一上限（token）。
    public static let maxHistoryHorizonTokens = 64_000
    /// 折叠低水位比例：触发折叠后将窗口压至 65% 以下，减少满窗附近的缓存失效。
    public static let hysteresisLowWaterRatio = 0.65

    public static func adaptiveHorizonTokens(
        effectiveInputBudget: Int
    ) -> Int {
        min(max(1_024, effectiveInputBudget), maxHistoryHorizonTokens)
    }

    public static func lowWaterTokens(for horizon: Int) -> Int {
        max(512, Int((Double(horizon) * hysteresisLowWaterRatio).rounded()))
    }

    public static func apply(
        history: [LLMMessage],
        boundary: ReFoldBoundary,
        effectiveInputBudget: Int,
        allowRestoreTool: Bool = true,
        restoreToolHint: String? = "可调用 restore_turn 复原"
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

        let maxBoundary = max(0, working.count - 1)
        // 避免滑窗边界切在孤立 tool 结果处，保持 assistant(toolCalls) -> tool 配对完整，且至少保留最后一条消息。
        while boundaryIdx > 0 && boundaryIdx < maxBoundary && working[boundaryIdx].role == .tool {
            boundaryIdx += 1
        }
        // 跳过边界首位的孤立 assistant/tool，让活跃窗口从完整 user 轮次开始；若推进到末尾则回退至当前 tool 组起点或 maxBoundary。
        while boundaryIdx > 0,
              boundaryIdx < maxBoundary,
              working[boundaryIdx].role == .assistant || working[boundaryIdx].role == .tool {
            boundaryIdx += 1
        }
        if boundaryIdx > maxBoundary {
            boundaryIdx = maxBoundary
        }
        while boundaryIdx > 0, working[boundaryIdx].role == .tool {
            boundaryIdx -= 1
        }

        nextBoundary.deduplicatedStubs = [:]
        var seenToolOutputs: [String: Int] = [:]
        var toolContextByCallID: [String: String] = [:]
        // 仅在活跃窗口内去重，避免活跃步骤引用已被折叠出窗口的早期步骤；短通用输出不去重。
        for idx in working.indices where idx >= boundaryIdx {
            if working[idx].role == .assistant, let calls = working[idx].toolCalls {
                for call in calls {
                    toolContextByCallID[call.id] = "\(call.functionName)\u{1F}\(call.arguments)"
                }
                continue
            }
            guard working[idx].role == .tool else { continue }
            let normalized = working[idx].content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized.count >= 12 else { continue }
            let contextKey = working[idx].toolCallID.flatMap { toolContextByCallID[$0] } ?? ""
            let dedupKey = "\(contextKey)\u{1E}\(normalized)"
            if let firstIdx = seenToolOutputs[dedupKey] {
                working[idx].content = "[重复工具结果，内容同步骤 #\(firstIdx)]"
                nextBoundary.deduplicatedStubs[idx] = "step:\(firstIdx)"
                deduplicatedToolCount += 1
            } else {
                seenToolOutputs[dedupKey] = idx
            }
        }

        nextBoundary.boundaryTurnIndex = boundaryIdx
        nextBoundary.deduplicatedStubs = nextBoundary.deduplicatedStubs.filter {
            $0.key < working.count && $0.key >= boundaryIdx
        }
        nextBoundary.foldedStepNotes = [:]

        guard boundaryIdx > 0 else {
            return ReFoldPlan(
                messages: working,
                updatedBoundary: nextBoundary,
                foldedTurnCount: 0,
                deduplicatedToolCount: deduplicatedToolCount
            )
        }

        let restoreHint: String
        if allowRestoreTool, let hint = restoreToolHint, !hint.isEmpty {
            restoreHint = " · \(hint)"
        } else {
            restoreHint = ""
        }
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

    /// 按步骤编号或闭区间从无损原始历史中恢复完整交互文本。
    public static func restoreTurns(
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
            var body = msg.content
            if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let calls = msg.toolCalls, !calls.isEmpty {
                body = calls.map { "工具调用 \($0.functionName)(\($0.arguments))" }.joined(separator: "\n")
            }
            lines.append("[步骤 #\(idx) · \(msg.role)]\n\(body)")
        }
        return lines.joined(separator: "\n\n")
    }
}
