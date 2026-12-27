import CoreContextKit
import CoreLLMKit
import CoreModelKit
import Foundation
import Testing

@Suite("CoreContextKit", .tags(.context))
struct CoreContextKitTests {

    @Test(
        "TokenEstimator 按码点权重与固定开销估算",
        arguments: [("你好", 9), ("abc", 8), ("", 6)]
    )
    func tokenEstimatorMatchesExpectedFormula(text: String, expected: Int) {
        #expect(TokenEstimator.estimate(text) == expected)
    }

    @Test func tokenEstimatorScalarsAndSlices() {
        let whitespaceValues: [UInt32] = [
            0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D,
            0x0085, 0x00A0, 0x1680,
            0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005,
            0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
            0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
        ]
        let nonWhitespaceValues: [UInt32] = [
            0x200B, 0x200C, 0x200D, 0xFEFF,
            0x21, 0x2E, 0x2C,
            0xFF0C, 0x3002, 0xFF01, 0xFF1F, 0x201C, 0x201D,
        ]
        let whitespaceScalars = whitespaceValues.compactMap { Unicode.Scalar($0) }
        let nonWhitespaceScalars = nonWhitespaceValues.compactMap { Unicode.Scalar($0) }
        #expect(whitespaceScalars.count == 25)
        for scalar in (whitespaceScalars + nonWhitespaceScalars) where scalar.value != 0x200B {
            let isWhitespace = CharacterSet.whitespacesAndNewlines.contains(scalar)
            #expect((TokenEstimator.weight(of: scalar) == 0.2) == isWhitespace)
        }
        #expect(whitespaceScalars.allSatisfy { TokenEstimator.weight(of: $0) == 0.2 })
        #expect(nonWhitespaceScalars.allSatisfy { TokenEstimator.weight(of: $0) == 0.6 })

        let messages: [LLMMessage] = [
            .system("系统前缀，保留缓存。"),
            .user("雨夜码头，灯火未熄！"),
            .assistant("他合上账册，望向窗外。"),
            .toolResult(callID: "tc_1", content: "第三页：盐引去向不明。"),
            .user("继续写。"),
        ]
        let slice = messages[1...]
        #expect(TokenEstimator.estimate(messages: slice) == TokenEstimator.estimate(messages: Array(slice)))
        #expect(TokenEstimator.estimate(messages: messages[...]) == TokenEstimator.estimate(messages: messages))
        #expect(TokenEstimator.estimate(messages: slice) < TokenEstimator.estimate(messages: messages))
    }

    @Test func promptBudgetEnforcesSafetyMargin() throws {
        let plan = try PromptBudget.make(
            inputBudgetTokens: 32_768,
            reservedOutputTokens: 30_000,
            contextWindow: 64_000
        )
        #expect(plan.effectiveInputBudget == 32_768)

        let followModel = try PromptBudget.make(
            inputBudgetTokens: 0,
            reservedOutputTokens: 30_000,
            contextWindow: 1_000_000
        )
        #expect(followModel.effectiveInputBudget == 1_000_000 - 30_000 - 1_024)

        #expect(throws: (any Error).self) {
            try PromptBudget.make(
                inputBudgetTokens: 8_000,
                reservedOutputTokens: 8_000,
                contextWindow: 8_192
            )
        }
    }

    @Test func thinkTagStreamSplitterHandlesSplitTagsAndCRLF() {
        var splitter = ThinkTagStreamSplitter()
        let events = splitter.push("<thi")
            + splitter.push("nk>思考内容</th")
            + splitter.push("ink>\n正文开始")
            + splitter.finish()
        #expect(events == [.reasoning("思考内容"), .delta("正文开始")])

        var crlfSplitter = ThinkTagStreamSplitter()
        let crlfEvents = crlfSplitter.push("<th")
            + crlfSplitter.push("ink>思考</think>\r\n正文")
            + crlfSplitter.finish()
        #expect(crlfEvents == [.reasoning("思考"), .delta("正文")])

        let stripped = ThinkTagStreamSplitter.stripThinkTags(from: "<think>\n内部推演</think>\n真正正文内容")
        #expect(stripped.reasoning == "内部推演")
        #expect(stripped.prose == "真正正文内容")
    }

    @Test func reFoldManagerHysteresisRestoreAndInvalidation() {
        let body = String(repeating: "旧事", count: 500)
        var history: [LLMMessage] = []
        for turn in 0..<30 {
            history.append(.user("第\(turn)轮：" + body))
            history.append(.assistant("回复\(turn)：" + body))
        }
        let first = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        #expect(first.foldedTurnCount > 0)
        #expect(first.foldedTurnCount % 4 == 0)

        var appended = history
        appended.append(.user("补问一句"))
        appended.append(.assistant("补答一句"))
        let second = ReFoldManager.apply(
            history: appended,
            boundary: first.updatedBoundary,
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        #expect(second.updatedBoundary.boundaryTurnIndex == first.updatedBoundary.boundaryTurnIndex)

        var boundary = ReFoldBoundary(
            boundaryTurnIndex: 3,
            stride: 3,
            foldedStepNotes: [0: "[已折叠步骤 #0]", 2: "[已折叠步骤 #2]"],
            deduplicatedStubs: [1: "step:0"]
        )
        boundary.invalidate(fromTurnIndex: 2)
        #expect(boundary.boundaryTurnIndex == 0)
        #expect(boundary.foldedStepNotes.isEmpty)
        #expect(boundary.deduplicatedStubs.isEmpty)

        let restored = ReFoldManager.restoreTurns(stepRange: "0-1", from: history)
        #expect(restored.contains("第0轮："))
        #expect(restored.contains("回复0："))

        let horizon = ReFoldManager.adaptiveHorizonTokens(effectiveInputBudget: 100_000)
        #expect(ReFoldManager.maxHistoryHorizonTokens == 64_000)
        #expect(horizon == 64_000)
        #expect(ReFoldManager.adaptiveHorizonTokens(effectiveInputBudget: 24_000) == 24_000)
        #expect(ReFoldManager.lowWaterTokens(for: horizon) == 41_600)

        let alignedHistory: [LLMMessage] = [
            .user("第零轮：" + String(repeating: "雨夜码头旧事。", count: 35)),
            .assistant("第零轮回复：" + String(repeating: "码头风声未歇。", count: 35)),
            .toolResult(callID: "tc_0", content: "工具返回：" + String(repeating: "旧账册记录。", count: 35)),
            .user("第一轮：" + String(repeating: "查验旧船契。", count: 35)),
            .assistant("第一轮回复：" + String(repeating: "核对签押。", count: 35)),
            .toolResult(callID: "tc_1", content: "工具返回：" + String(repeating: "签押无误。", count: 35)),
            .user("最近一轮：继续追问。" + String(repeating: "灯火未熄。", count: 35)),
            .assistant("最近回复：暂不回应。" + String(repeating: "雨声渐急。", count: 35)),
            .user("保留一。"),
            .assistant("保留一回复。"),
            .user("保留二。"),
            .assistant("保留二回复。"),
        ]
        let aligned = ReFoldManager.apply(
            history: alignedHistory,
            boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 4),
            effectiveInputBudget: 1_024,
            allowRestoreTool: false
        )
        #expect(aligned.updatedBoundary.boundaryTurnIndex == 6)
        #expect(aligned.foldedTurnCount == 6)
        #expect(aligned.messages.count > 1)
        #expect(aligned.messages[1].role == .user)
        #expect(aligned.messages[1].content.hasPrefix("最近一轮"))
    }

    @Test("ReFold 禁用恢复工具时跨折叠边界不得留下悬空工具存根")
    func reFoldNoDanglingToolStub() {
        let duplicateOutput = "第 12 页：" + String(repeating: "旧码头账册记录盐引去向。", count: 14)
        let history: [LLMMessage] = [
            .user("第零轮：" + String(repeating: "旧日船契。", count: 60)),
            .assistant("第一轮：" + String(repeating: "码头往事。", count: 60)),
            .toolResult(callID: "tc_old", content: duplicateOutput),
            .user("第二轮：" + String(repeating: "核对账册。", count: 8)),
            .assistant("第二轮回复：" + String(repeating: "查验细节。", count: 8)),
            .toolResult(callID: "tc_new", content: duplicateOutput),
            .user("最近第一轮。"),
            .assistant("最近回复一。"),
            .user("最近第二轮。"),
            .assistant("最近回复二。"),
            .user("最近第三轮。"),
            .assistant("最近回复三。"),
        ]
        let plan = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 3),
            effectiveInputBudget: 1_024,
            allowRestoreTool: false
        )
        let joined = plan.messages.map(\.content).joined(separator: "\n")
        #expect(plan.updatedBoundary.boundaryTurnIndex >= 3)
        #expect(plan.deduplicatedToolCount == 0)
        #expect(plan.deduplicatedToolCount == 0 && plan.updatedBoundary.deduplicatedStubs.isEmpty)
        #expect(!joined.contains("重复工具结果"))
        #expect(!joined.contains("step:2"))
        #expect(joined.contains("旧码头账册记录盐引去向"))
    }

    @Test("WorldDigest 按 token 预算切段并保留准确的全文码点范围")
    func worldDigestChunkRanges() {
        let line = "第一卷 雨夜\n她把伞收起来，走进书店。\n\n"
        let source = String(repeating: line, count: 12)
        let chunks = WorldDigest.chunks(of: source, tokenBudget: 24, overlapTokens: 6)
        #expect(chunks.count > 1)
        let scalars = Array(source.unicodeScalars)
        for chunk in chunks {
            #expect(chunk.startCodePoint >= 0 && chunk.endCodePoint <= scalars.count)
            #expect(chunk.startCodePoint < chunk.endCodePoint)
            let slice = String(String.UnicodeScalarView(scalars[chunk.startCodePoint..<chunk.endCodePoint]))
            #expect(slice == chunk.text)
        }
        #expect(chunks.first?.startCodePoint == 0)
        #expect(chunks.last?.endCodePoint == scalars.count)
    }

    @Test("ReFoldManager 在 allowRestoreTool=true 时仍不跨折叠边界去重活跃窗口工具结果")
    func reFoldDoesNotDeduplicateAcrossFoldBoundaryWhenRestoreEnabled() {
        let duplicateOutput = "第 12 页：" + String(repeating: "旧码头账册记录盐引去向。", count: 14)
        let history: [LLMMessage] = [
            .user("第零轮：" + String(repeating: "旧日船契。", count: 60)),
            .assistant("第一轮：" + String(repeating: "码头往事。", count: 60)),
            .toolResult(callID: "tc_old", content: duplicateOutput),
            .user("第二轮：" + String(repeating: "核对账册。", count: 8)),
            .assistant("第二轮回复：" + String(repeating: "查验细节。", count: 8)),
            .toolResult(callID: "tc_new", content: duplicateOutput),
            .user("最近第一轮。"),
            .assistant("最近回复一。"),
            .user("最近第二轮。"),
            .assistant("最近回复二。"),
            .user("最近第三轮。"),
            .assistant("最近回复三。"),
        ]
        let plan = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 3),
            effectiveInputBudget: 1_024,
            allowRestoreTool: true
        )
        let joined = plan.messages.map(\.content).joined(separator: "\n")
        #expect(plan.updatedBoundary.boundaryTurnIndex >= 3)
        #expect(plan.deduplicatedToolCount == 0)
        #expect(plan.updatedBoundary.deduplicatedStubs.isEmpty)
        #expect(!joined.contains("重复工具结果"))
        #expect(joined.contains("旧码头账册记录盐引去向"))
    }

    @Test("ReFoldBoundary 默认 stride 为 4 且 ReFoldManager 保护尾部 tool 消息")
    func reFoldStrideAndToolTailProtection() throws {
        let emptyJSON = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(ReFoldBoundary.self, from: emptyJSON)
        #expect(decoded.stride == 4)

        let call = LLMToolCall(id: "c1", functionName: "lookup", arguments: "{}")
        let history: [LLMMessage] = [
            .user(String(repeating: "前情内容", count: 400)),
            .assistant(String(repeating: "回应内容", count: 400)),
            .assistantToolCalls([call]),
            .toolResult(callID: "c1", content: "OK"),
        ]
        let plan = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(boundaryTurnIndex: 2, stride: 1),
            effectiveInputBudget: 1_024
        )
        #expect(!plan.messages.isEmpty)
        #expect(plan.messages.last?.role == .tool)
    }
}
