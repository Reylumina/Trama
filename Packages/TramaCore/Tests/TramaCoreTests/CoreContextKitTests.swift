import CoreContextKit
import CoreModelKit
import Foundation
import Testing

@Suite("CoreContextKit")
struct CoreContextKitTests {

    @Test(
        "TokenEstimator 按码点权重与固定开销估算",
        arguments: [("你好", 9), ("abc", 8), ("", 6)]
    )
    func tokenEstimatorMatchesExpectedFormula(text: String, expected: Int) {
        #expect(TokenEstimator.estimate(text) == expected)
    }

    @Test(
        "TokenEstimator 返回已知与未知模型的默认上下文窗口",
        arguments: [("deepseek-flash", 1_000_000), ("unknown-model", 64_000)]
    )
    func tokenEstimatorContextWindow(model: String, expected: Int) {
        #expect(TokenEstimator.contextWindow(for: model) == expected)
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
            model: "deepseek-flash"
        )
        #expect(plan.effectiveInputBudget == 32_768)

        #expect(throws: (any Error).self) {
            try PromptBudget.make(
                inputBudgetTokens: 8_000,
                reservedOutputTokens: 8_000,
                model: "unknown-model",
                contextWindowOverride: 8_192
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
    }
}
