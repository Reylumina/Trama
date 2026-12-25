import CoreTextKit
import Foundation
import XCTest

final class CoreTextKitTests: XCTestCase {

    func testUTF16BoundarySurrogateAndTail() {
        let emoji = "甲😀乙"
        let ns = NSString(string: emoji)
        // '甲'(1) + '😀'(2) + '乙'(1) = 4 UTF-16 code units
        XCTAssertEqual(ns.length, 4)
        XCTAssertEqual(UTF16Boundary.alignBackward(2, in: ns), 1)
        XCTAssertEqual(UTF16Boundary.alignForward(2, in: ns), 3)
        XCTAssertEqual(UTF16Boundary.alignEndExcludingDanglingLead(2, in: ns), 1)
        XCTAssertEqual(UTF16Boundary.codePointTail("甲乙丙丁戊", limit: 3), "丙丁戊")
    }

    func testChapterScannerAndBodyBlocks() {
        let manuscript = """
        第一章 雨夜车站

        暴雨敲打着旧车站的铁皮棚顶，铜钥匙在掌心发凉。

        Chapter 2 The Clocktower

        钟楼的指针停在午夜前五分。
        """
        let chapters = ChapterScanner.scan(manuscript)
        XCTAssertEqual(chapters.map(\.title), ["第一章 雨夜车站", "Chapter 2 The Clocktower"])

        let blocks = BodyBlockIndex.blocks(from: manuscript)
        XCTAssertEqual(blocks.count, 4)
        let ns = NSString(string: manuscript)
        XCTAssertEqual(ns.substring(with: blocks[0].range), "第一章 雨夜车站")
        XCTAssertEqual(ns.substring(with: blocks[3].range), "钟楼的指针停在午夜前五分。")
    }

    func testBM25FEngineRanksFieldWeightHigher() {
        let specs = [
            BM25FEngine.FieldSpec(name: "title", weight: 3.0, b: 0.35),
            BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75),
        ]
        let docs = [
            BM25FEngine.Document(id: "bodyOnly", fields: ["title": ["雨夜"], "body": ["铜钥匙", "车站", "铁门"]]),
            BM25FEngine.Document(id: "titleHit", fields: ["title": ["铜钥匙"], "body": ["旧钟楼"]]),
        ]
        let hits = BM25FEngine.rank(
            documents: docs,
            fieldSpecs: specs,
            queryTerms: [BM25FEngine.QueryTerm(token: "铜钥匙", weight: 1.0)],
            minScore: 0.01,
            limit: 2
        )
        XCTAssertEqual(hits.first?.id, "titleHit")
    }

    func testNarrativeTextUtilitiesDeduplicationAndTrimming() {
        let merged = NarrativeTextUtilities.appendUniqueSentences(
            "林渊站在旧钟楼下。雨水打湿了风衣。",
            "雨水打湿了风衣！他握紧铜钥匙。",
            separator: ""
        )
        XCTAssertEqual(merged, "林渊站在旧钟楼下。雨水打湿了风衣。\n他握紧铜钥匙。")

        let trimmed = NarrativeTextUtilities.trimToSentenceBoundary(
            "林渊站在旧钟楼下。雨水打湿了风衣。他握紧铜钥匙。",
            maxLength: 18
        )
        XCTAssertEqual(trimmed, "林渊站在旧钟楼下。雨水打湿了风衣。")
    }

    func testPromptTemplateSinglePassAvoidsDoubleSubstitution() {
        let rendered = PromptTemplate.render(
            "A={{a}} B={{b}}",
            ["a": "{{b}}", "b": "REAL"]
        )
        XCTAssertEqual(rendered, "A={{b}} B=REAL")
    }
}
