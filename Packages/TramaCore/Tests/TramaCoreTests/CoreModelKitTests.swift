import CoreModelKit
import Foundation
import XCTest

final class CoreModelKitTests: XCTestCase {

    private struct SampleConfig: Codable, Equatable {
        @DefaultTrue var enabled: Bool
        @DefaultEmptyString var label: String
        @LossyArray var tags: [String]
        @DelimitedStringList var aliases: [String]
    }

    func testCodableWrappersDefaultsAndLossyDecoding() throws {
        let json = Data(#"{"tags":["a", 123, "b"], "aliases":"阿渊、林师兄，阿渊"}"#.utf8)
        let decoded = try JSONDecoder().decode(SampleConfig.self, from: json)
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.label, "")
        XCTAssertEqual(decoded.tags, ["a", "b"])
        XCTAssertEqual(decoded.aliases, ["阿渊", "林师兄"])
    }

    func testJSONValueDistinguishesBoolFromInt() {
        let parsed = JSONValue.parse(#"{"flag":true,"count":42,"ratio":1.5,"name":"muse"}"#)
        XCTAssertEqual(parsed?["flag"]?.boolValue, true)
        XCTAssertNil(parsed?["flag"]?.intValue)
        XCTAssertEqual(parsed?["count"]?.intValue, 42)
        XCTAssertNil(parsed?["count"]?.boolValue)
        XCTAssertEqual(parsed?["ratio"]?.doubleValue, 1.5)
        XCTAssertEqual(parsed?["name"]?.stringValue, "muse")
    }

    func testAppToastSupportsStringLiteralAndInterpolation() {
        let count = 3
        let toast: AppToast = "已删除 \(count) 条记录"
        XCTAssertEqual(toast.message, "已删除 3 条记录")
    }

    func testTokenUsageLedgerAggregatesAndClampsCachedTokens() {
        var ledger = TokenUsageLedger()
        ledger.record(provider: "deepseek", model: "deepseek-flash", promptTokens: 1000, completionTokens: 200, cachedTokens: 1500)
        XCTAssertEqual(ledger.totalPromptTokens, 1000)
        XCTAssertEqual(ledger.totalCompletionTokens, 200)
        XCTAssertEqual(ledger.totalCachedTokens, 1000)
        XCTAssertEqual(ledger.totalRequests, 1)
    }
}
