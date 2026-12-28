import CoreTextKit
import Foundation
import Testing

@Suite("CoreTextKit", .tags(.text))
struct CoreTextKitTests {

    @Test("UTF-16 代理对边界对齐与码点尾切片")
    func utf16BoundarySurrogateAndTail() {
        let emoji = "甲😀乙"
        let ns = NSString(string: emoji)
        #expect(ns.length == 4)
        #expect(UTF16Boundary.alignBackward(2, in: ns) == 1)
        #expect(UTF16Boundary.alignForward(2, in: ns) == 3)
        #expect(UTF16Boundary.alignEndExcludingDanglingLead(2, in: ns) == 1)
        #expect(UTF16Boundary.codePointTail("甲乙丙丁戊", limit: 3) == "丙丁戊")
    }

    @Test("章节扫描与正文块索引")
    func chapterScannerAndBodyBlocks() {
        let manuscript = """
        第一章 雨夜车站

        暴雨敲打着旧车站的铁皮棚顶，铜钥匙在掌心发凉。

        Chapter 2 The Clocktower

        钟楼的指针停在午夜前五分。
        """
        let chapters = ChapterScanner.scan(manuscript)
        #expect(chapters.map(\.title) == ["第一章 雨夜车站", "Chapter 2 The Clocktower"])

        let blocks = BodyBlockIndex.blocks(from: manuscript)
        #expect(blocks.count == 4)
        let ns = NSString(string: manuscript)
        #expect(ns.substring(with: blocks[0].range) == "第一章 雨夜车站")
        #expect(ns.substring(with: blocks[3].range) == "钟楼的指针停在午夜前五分。")
    }

    @Test("章节扫描兼容多语种、IF、Markdown 并过滤误判")
    func chapterScannerHandlesMultilingualIFMarkdownAndFalsePositives() {
        let text = """
        # 序章 归来
        正文段落。
        第一卷 第一章 · 码头
        正文。
        **第二章：谁的错？（上）**
        「第三章不能这样写。」
        第四章还没看完，他便合上了书。
        If he knew the truth
        卷二 暗潮
        番外一 旧梦
        终章 落幕
        IF章 另一种结局
        IF线：分歧点
        IF 2 平行分支
        CHAPTER 5: Dawn
        Chapter Twenty-One: The Return
        Part Three
        Prologue
        ## 自定义分节标题
        一、紧贴正文的列表项不误判

        一、独立成段的中文序号章
        随便一行
        """
        #expect(
            ChapterScanner.scan(text).map(\.title) == [
                "序章 归来",
                "第一卷 第一章 · 码头",
                "第二章：谁的错？（上）",
                "卷二 暗潮",
                "番外一 旧梦",
                "终章 落幕",
                "IF章 另一种结局",
                "IF线：分歧点",
                "IF 2 平行分支",
                "CHAPTER 5: Dawn",
                "Chapter Twenty-One: The Return",
                "Part Three",
                "Prologue",
                "自定义分节标题",
                "一、独立成段的中文序号章",
            ]
        )
    }

    @Test("BM25F 提升标题字段权重排名")
    func bm25fEngineRanksFieldWeightHigher() {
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
        #expect(hits.first?.id == "titleHit")
    }

    @Test("BM25F 倒排索引与全量排序及作用域统计一致")
    func bm25fInvertedIndexMatchesRankAndScopedStats() {
        let specs = [
            BM25FEngine.FieldSpec(name: "title", weight: 3.0, b: 0.35),
            BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75),
        ]
        let docs = [
            BM25FEngine.Document(
                id: "bodyOnly",
                fields: ["title": ["雨夜"], "body": ["铜钥匙", "车站", "铁门"]],
                recencyBias: 0.2
            ),
            BM25FEngine.Document(
                id: "titleHit",
                fields: ["title": ["铜钥匙"], "body": ["旧钟楼"]],
                recencyBias: 0.8
            ),
            BM25FEngine.Document(
                id: "rain",
                fields: ["title": ["雨夜"], "body": ["旧钟楼", "铜钥匙"]],
                recencyBias: 0.0
            ),
        ]
        let query = [
            BM25FEngine.QueryTerm(token: "铜钥匙", weight: 1.0),
            BM25FEngine.QueryTerm(token: "old", weight: 0.0),
            BM25FEngine.QueryTerm(token: "旧钟楼", weight: 0.7),
        ]
        let index = BM25FEngine.InvertedIndex(documents: docs, fieldSpecs: specs)

        #expect(index.documentCount == docs.count)
        #expect(index.postings["铜钥匙"]?.count == 3)
        #expect(index.postings["铜钥匙"]?.documentIndices == [0, 1, 2])
        #expect(index.postings["铜钥匙"]?.fieldCount == 2)
        #expect(index.avgFieldLength["title"] == 1.0)
        #expect(index.avgFieldLength["body"] == 2.0)

        let indexedHits = index.search(queryTerms: query, minScore: 0.01, limit: 10)
        let rankedHits = BM25FEngine.rank(
            documents: docs,
            fieldSpecs: specs,
            queryTerms: query,
            minScore: 0.01,
            limit: 10
        )
        #expect(indexedHits == rankedHits)
        #expect(indexedHits.first?.id == "titleHit")

        let scopedQuery = [BM25FEngine.QueryTerm(token: "旧钟楼", weight: 1.0)]
        let scopedIndexed = index.search(
            queryTerms: scopedQuery,
            minScore: 0.0,
            limit: 10,
            documentIndexRange: 1..<3
        )
        let scopedRanked = BM25FEngine.rank(
            documents: Array(docs[1...2]),
            fieldSpecs: specs,
            queryTerms: scopedQuery,
            minScore: 0.0,
            limit: 10
        )
        #expect(scopedIndexed.map(\.id) == scopedRanked.map(\.id))
        #expect(scopedIndexed.map(\.score) == scopedRanked.map(\.score))
        #expect(
            index.search(
                queryTerms: [BM25FEngine.QueryTerm(token: "不存在", weight: 1.0)],
                minScore: 0.0,
                limit: 10
            ).isEmpty
        )
    }

    @Test("PromptTemplate 单遍替换避免二次插值")
    func promptTemplateSinglePassAvoidsDoubleSubstitution() {
        let rendered = PromptTemplate.render(
            "A={{a}} B={{b}}",
            ["a": "{{b}}", "b": "REAL"]
        )
        #expect(rendered == "A={{b}} B=REAL")
    }

    @Test("UTF-16 向前对齐兼容末尾代理对")
    func utf16AlignForwardHandlesTrailingSurrogate() {
        let ns = "A😀" as NSString
        #expect(ns.length == 3)
        #expect(UTF16Boundary.alignForward(2, in: ns) == 3)
    }

    @Test("BM25F 钳制越界文档频次并保持分数有限")
    func bm25fClampsOutOfRangeDocumentFrequency() {
        let stats = BM25FEngine.CorpusStats(
            documentCount: 1,
            fieldTokenTotals: ["body": 2],
            fieldNonEmptyCounts: ["body": 1],
            documentFrequencies: ["foo": 5],
            fieldSpecs: [BM25FEngine.FieldSpec(name: "body", weight: 1.0)]
        )
        let score = BM25FEngine.score(
            termFrequencies: ["body": ["foo": 1]],
            fieldLengths: ["body": 2],
            queryTerms: [BM25FEngine.QueryTerm(token: "foo")],
            stats: stats,
            fieldSpecs: [BM25FEngine.FieldSpec(name: "body", weight: 1.0)]
        )
        #expect(score != nil)
        #expect(score?.isFinite == true)
    }

    @Test("章节扫描匹配中文逗号与无空格章标题")
    func chapterScannerMatchesChineseCommaAndNoSpaceTitles() {
        let sample = """
        第一章 你好，世界
        正文内容。
        第二章初入江湖
        正文内容。
        第三章【风起】
        正文内容。
        """
        let chapters = ChapterScanner.scan(sample)
        #expect(chapters.count == 3)
        #expect(chapters[0].title == "第一章 你好，世界")
        #expect(chapters[1].title == "第二章初入江湖")
        #expect(chapters[2].title == "第三章【风起】")
    }
}
