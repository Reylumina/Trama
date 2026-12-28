import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import Testing

@Suite("CoreManuscriptIndex", .tags(.narrative, .text))
struct CoreManuscriptIndexTests {

    @Test("中文分词保留 bigram 词元且断句准确拆分")
    func chineseTokenizationAndSentenceSplitting() {
        let segmentedWords = ManuscriptIndex.tokenize("林昭在城隍庙找到青铜令牌")
        let segmentedSentences = NarrativeText.splitSentences("核心性格冷静。他低声道：“你敢么？”说罢起身离开。")
        #expect(segmentedSentences.count >= 2)
        // Linux 无 NLTokenizer，bigram 回退至少应保留连续词元。
        #expect(segmentedWords.contains { $0.contains("城隍") || $0.contains("隍庙") })
    }

    @Test("80 行目录索引预留伏笔并限制单行长度")
    func bookIndexCapsLinesAndReservesThreads() {
        let t0 = Date(timeIntervalSince1970: 1_795_970_000)
        let denseIndexState = NarrativeSnapshot(
            atNodeID: "root",
            pathNodeIDs: ["root"],
            entityPages: Dictionary(uniqueKeysWithValues: (1...90).map { idx in
                let longBio = String(repeating: "旧案追踪线索详情第\(idx)段。", count: 8)
                return ("idx_\(idx)", EntityPage(id: "idx_\(idx)", kind: .character, name: "甲\(idx)", summary: longBio, updatedAt: t0.addingTimeInterval(TimeInterval(idx))))
            }),
            threads: [
                "th_keep": ProspectiveThread(
                    id: "th_keep",
                    goal: "城隍庙地下暗门尚未开启",
                    state: .ready,
                    plantedAtNodeID: "root",
                    updatedAtNodeID: "root",
                    updatedAt: t0
                )
            ]
        )
        let boundedIndex = denseIndexState.bookIndexLines(maxLines: 80)
        #expect(boundedIndex.count == 80)
        #expect(boundedIndex.contains(where: { $0.contains("城隍庙地下暗门尚未开启") }))
        #expect(boundedIndex.allSatisfy { $0.count <= 95 })
    }

    @Test("仅提供中文指令时仍能召回相关历史片段")
    func chineseInstructionRecall() {
        let middleFiller = String(repeating: "城外雨声渐密，石板路泛起微光，茶棚檐角滴水不断。", count: 5)
        let recalled = ManuscriptIndex.recallHistoricalExcerpts(
            fullManuscript: "第一章：老城隍庙的青铜香炉底座刻着一道暗门机关。\n\n\(middleFiller)\n\n第五章：街上行人匆匆走过。",
            activeWindowText: "街上行人匆匆走过。",
            queryTerms: [],
            instructionText: "请紧接写他去城隍庙找暗门机关",
            maxResults: 2,
            maxTokens: 300
        )
        #expect(recalled.contains(where: { $0.text.contains("青铜香炉") }))
    }

    @Test("grepManuscriptDetailed 固定保留最早与最新命中并遵守 causalLimit")
    func grepTimeBucketPinsEndpoints() {
        var lines = ["第1页开端：林昭初入茶馆。"]
        for idx in 2...12 {
            lines.append("第\(idx)段：林昭翻看泛黄卷宗第\(idx)页。")
        }
        lines.append("尾声：林昭终于找到半截青铜令牌。")
        let pageOne = lines.joined(separator: "\n")
        let futurePage = "未来章节：林昭飞升仙界。"

        let result = ManuscriptIndex.grepManuscriptDetailed(
            pages: [pageOne, futurePage],
            pattern: "林昭",
            contextLines: 1,
            regex: false,
            causalLimit: (pageOne as NSString).length,
            maxMatches: 8
        )
        #expect(result.totalMatchCount == 13)
        #expect(result.matches.count == 8)
        #expect(result.matches.first?.contextSnippet.contains("第1页开端") == true)
        #expect(result.matches.last?.contextSnippet.contains("青铜令牌") == true)
        #expect(result.matches.allSatisfy { !$0.contextSnippet.contains("仙界") })
    }

    @Test("grepManuscriptDetailed 准确报告无效正则表达式错误")
    func grepReportsInvalidRegex() {
        let invalid = ManuscriptIndex.grepManuscriptDetailed(
            pages: ["林昭初入茶馆。"],
            pattern: "[unclosed",
            regex: true
        )
        #expect(invalid.regexError != nil)
        #expect(invalid.matches.isEmpty)
    }

    @Test("IncrementalBM25Index 按页增量更新并严格遵守 causalLimit")
    func incrementalBM25RespectsCausalLimit() {
        var index = ManuscriptIndex.IncrementalBM25Index()
        let p0 = "第一章：栈桥下栓着一艘黑漆铁锚，锚爪刻着三道云纹。"
        let p1 = "第十章剧透：那只黑漆铁锚其实是皇室沉银信物。"
        index.updatePage(index: 0, text: p0, utf16Start: 0)
        index.updatePage(index: 1, text: p1, utf16Start: (p0 as NSString).length)
        #expect(index.cachedPageCount == 2)

        let recalled = index.recall(
            queryTerms: ["黑漆铁锚"],
            instructionText: "黑漆铁锚云纹",
            causalLimit: (p0 as NSString).length,
            maxResults: 2,
            maxTokens: 300
        )
        #expect(recalled.contains { $0.text.contains("三道云纹") })
        #expect(recalled.allSatisfy { !$0.text.contains("沉银信物") })
    }

    @Test("BM25 早期历史召回排除当前末尾窗口覆盖内容")
    func historicalExcerptRecallExcludesActiveWindow() {
        let early = "第一章：林昭在雾港城老码头买下一艘黑木船，船舱暗格里藏着一张泛黄海图。\n"
        let filler = String(repeating: "夜风吹过长街，众人各自沉默赶路。\n", count: 30)
        let recent = "第十章：林昭站在客栈二楼，望着远处海面。"
        let recalled = ManuscriptIndex.recallHistoricalExcerpts(
            fullManuscript: early + filler + recent,
            activeWindowText: recent,
            queryTerms: ["林昭", "海图"],
            instructionText: "林昭取出早年买船时藏起来的东西"
        )
        let combined = recalled.map(\.text).joined(separator: "\n")
        #expect(!recalled.isEmpty)
        #expect(combined.contains("泛黄海图"))
        #expect(!combined.contains("站在客栈二楼"))
    }

    @Test("别名展开时间分桶取样覆盖中段页面")
    func aliasTimeBucketsSampleMiddlePages() {
        let pages = (0..<12).map { idx -> String in
            idx == 5
                ? "第\(idx + 1)页：青衫客在破庙里取出了青铜匣。\n"
                : "第\(idx + 1)页：小昭沿着长街缓步前行，雨水打湿石阶。\n"
        }
        let bucket = ManuscriptIndex.grepManuscriptDetailed(
            pages: pages,
            pattern: "林昭",
            maxMatches: 5,
            aliasGroups: [["林昭", "小昭", "青衫客"]]
        )
        #expect(bucket.totalMatchCount == 12)
        #expect(bucket.matches.count == 5)
        #expect(bucket.matches.contains { $0.pageIndex >= 3 && $0.pageIndex <= 8 })
        #expect(!bucket.pageDistributionSummary.isEmpty)
    }

    @Test("领域专名分词保留专名并过滤停用词")
    func domainLexiconTokenization() {
        let tokens = ManuscriptIndex.tokenize(
            "他的青云剑藏在北境幽篁谷里",
            domainTerms: ["青云剑", "幽篁谷"]
        )
        #expect(tokens.contains("青云剑"))
        #expect(tokens.contains("幽篁谷"))
        #expect(!tokens.contains("的"))
        #expect(!tokens.contains("在"))
    }
}
