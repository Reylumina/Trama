import CoreContextKit
import CoreModelKit
import Foundation
import XCTest

final class CoreContextKitTests: XCTestCase {

    func testTokenEstimatorMatchesExpectedFormula() {
        XCTAssertEqual(TokenEstimator.estimate("你好"), 9)
        XCTAssertEqual(TokenEstimator.estimate("abc"), 8)
        XCTAssertEqual(TokenEstimator.estimate(""), 6)
        XCTAssertEqual(TokenEstimator.contextWindow(for: "deepseek-flash"), 1_000_000)
        XCTAssertEqual(TokenEstimator.contextWindow(for: "unknown-model"), 64_000)
    }

    func testPromptBudgetEnforcesSafetyMargin() throws {
        let plan = try PromptBudget.make(
            inputBudgetTokens: 32_768,
            reservedOutputTokens: 30_000,
            model: "deepseek-flash"
        )
        XCTAssertEqual(plan.effectiveInputBudget, 32_768)

        XCTAssertThrowsError(
            try PromptBudget.make(
                inputBudgetTokens: 8_000,
                reservedOutputTokens: 8_000,
                model: "unknown-model",
                contextWindowOverride: 8_192
            )
        )
    }

    func testThinkTagStreamSplitterHandlesSplitTags() {
        var splitter = ThinkTagStreamSplitter()
        let events = splitter.push("<thi")
            + splitter.push("nk>思考内容</th")
            + splitter.push("ink>\n正文开始")
            + splitter.finish()
        XCTAssertEqual(events, [.reasoning("思考内容"), .delta("正文开始")])

        var crlfSplitter = ThinkTagStreamSplitter()
        let crlfEvents = crlfSplitter.push("<th")
            + crlfSplitter.push("ink>思考</think>\r\n正文")
            + crlfSplitter.finish()
        XCTAssertEqual(crlfEvents, [.reasoning("思考"), .delta("正文")])

        let stripped = ThinkTagStreamSplitter.stripThinkTags(from: "<think>\n内部推演</think>\n真正正文内容")
        XCTAssertEqual(stripped.reasoning, "内部推演")
        XCTAssertEqual(stripped.prose, "真正正文内容")
    }

    func testReFoldManagerHysteresisAndRestore() {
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
        XCTAssertGreaterThan(first.foldedTurnCount, 0)
        XCTAssertEqual(first.foldedTurnCount % 4, 0)

        var appended = history
        appended.append(.user("补问一句"))
        appended.append(.assistant("补答一句"))
        let second = ReFoldManager.apply(
            history: appended,
            boundary: first.updatedBoundary,
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        XCTAssertEqual(second.updatedBoundary.boundaryTurnIndex, first.updatedBoundary.boundaryTurnIndex)

        let restored = ReFoldManager.restoreTurns(stepRange: "0-1", from: history)
        XCTAssertTrue(restored.contains("第0轮："))
        XCTAssertTrue(restored.contains("回复0："))
    }
}
