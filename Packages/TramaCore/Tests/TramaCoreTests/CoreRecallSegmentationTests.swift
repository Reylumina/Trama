import CoreRecallKit
import Foundation
import Testing

@Suite("CoreRecallKit 切分、桥接与场景聚类", .tags(.recall))
struct CoreRecallSegmentationTests {

    @Test("章节段落切分、目录与续写锚点截断")
    func splittingAndAnchor() throws {
        let index = ManuscriptRecallIndex(manuscript: RecallTestFixtures.manuscript)
        #expect(index.chapters.count == 2)
        #expect(index.paragraphs.count == 9)
        #expect(index.chapters.first?.displayTitle == "雨夜")
        #expect(index.chapters.last?.displayTitle == "归途")

        let first = try #require(index.chapters.first)
        let second = try #require(index.chapters.last)
        #expect(first.startParagraph == 1)
        #expect(first.endParagraph == 6)
        #expect(second.startParagraph == 7)
        #expect(second.endParagraph == 9)
        #expect(first.characterCount > 0)
        #expect(first.utf16Range.location == 0)

        let nsSource = index.sourceText as NSString
        for paragraph in index.paragraphs {
            #expect(nsSource.substring(with: paragraph.utf16Range) == paragraph.text)
            #expect(paragraph.estimatedTokens > 0)
            #expect(paragraph.chapterNumber >= 1)
        }

        let toc = index.tableOfContents()
        #expect(toc.contains("雨夜"))
        #expect(toc.contains("归途"))
        #expect(toc.contains("第 1–6 段"))
        #expect(toc.contains("第 7–9 段"))

        let chapterTwoLocation = (RecallTestFixtures.manuscript as NSString).range(of: "第二章").location
        #expect(chapterTwoLocation != NSNotFound)
        let anchored = ManuscriptRecallIndex(manuscript: RecallTestFixtures.manuscript, continuationAnchor: chapterTwoLocation)
        #expect(anchored.chapters.count == 1)
        #expect(anchored.paragraphs.count == 6)
        #expect(!anchored.tableOfContents().contains("归途"))
        #expect(anchored.search(query: "铁轨").isEmpty)
        #expect(anchored.recallCompletePassages(query: "铁轨 清晨", tokenBudget: 2_000).isEmpty)
    }

    @Test("完整召回、共现排序、置信度门槛与预算边界")
    func recallAndBudget() throws {
        let index = ManuscriptRecallIndex(manuscript: RecallTestFixtures.manuscript)
        let passages = index.recallCompletePassages(query: "“铜钥匙”", tokenBudget: 4_000)
        let first = try #require(passages.first)
        #expect(first.chapterNumber == 1)
        #expect(first.startParagraph == 1)
        #expect(first.endParagraph == 6)
        #expect(first.locationLabel.contains("第 1 章 · 雨夜（第 1–6 段）"))
        #expect(first.text.contains("暴雨敲打着旧车站"))
        #expect(first.text.contains("夜风穿过空荡的候车室"))
        #expect(!first.text.contains("清晨的雾散开"))
        if passages.count > 1 {
            #expect(passages[1].chapterNumber > first.chapterNumber)
            #expect(passages[1].startParagraph > first.endParagraph)
        }

        #expect(index.recallCompletePassages(query: "铜钥匙 齿痕", tokenBudget: 10).isEmpty)
        let cooccurrence = index.recallCompletePassages(query: "铜钥匙 齿痕", tokenBudget: 4_000)
        #expect(cooccurrence.contains { $0.startParagraph <= 4 && $0.endParagraph >= 4 })

        #expect(!index.recallCompletePassages(query: "“铜钥匙”", tokenBudget: 4_000, highConfidenceOnly: true).isEmpty)
        #expect(!index.recallCompletePassages(query: "铜钥匙 齿痕", tokenBudget: 4_000, highConfidenceOnly: true).isEmpty)

        let weakIndex = ManuscriptRecallIndex(manuscript: RecallTestFixtures.makeBridgeManuscript())
        #expect(weakIndex.recallCompletePassages(query: "风 山谷", tokenBudget: 4_000, highConfidenceOnly: true).isEmpty)
        #expect(!weakIndex.recallCompletePassages(query: "风 山谷", tokenBudget: 4_000, highConfidenceOnly: false).isEmpty)
    }

    @Test("尾段去重、UTF-16 偏移排除与同章桥接")
    func tailExclusionAndBridging() throws {
        let anchor = (RecallTestFixtures.manuscript as NSString).range(of: "第二章").location
        let anchored = ManuscriptRecallIndex(manuscript: RecallTestFixtures.manuscript, continuationAnchor: anchor)
        let p5 = try #require(anchored.paragraph(5))
        let p6 = try #require(anchored.paragraph(6))

        let tailText = p5.text + "\n\n" + p6.text
        let byTailText = anchored.recallCompletePassages(query: "铜钥匙", tailText: tailText, tokenBudget: 4_000)
        #expect(!byTailText.isEmpty)
        #expect(byTailText.allSatisfy { $0.endParagraph < 5 })
        #expect(anchored.paragraphNumbersCovered(by: tailText) == Set([5, 6]))
        #expect(anchored.paragraphNumbersCovered(by: String(p6.text.suffix(12))).isEmpty)

        let tailUTF16Count = anchored.effectiveUTF16Length - p5.utf16Range.location
        let byOffset = anchored.recallCompletePassages(query: "铜钥匙", excludeTrailingUTF16: tailUTF16Count, tokenBudget: 4_000)
        #expect(!byOffset.isEmpty)
        #expect(byOffset.allSatisfy { $0.endParagraph < 5 })

        let bridgeIndex = ManuscriptRecallIndex(manuscript: RecallTestFixtures.makeBridgeManuscript())
        let mergedBudget = bridgeIndex.paragraphs(in: 4...11).reduce(0) { $0 + $1.estimatedTokens }
        let bridged = bridgeIndex.recallCompletePassages(query: "铜钥匙", tokenBudget: mergedBudget + 100)
        #expect(bridged.count == 1)
        let block = try #require(bridged.first)
        #expect(block.startParagraph == 4)
        #expect(block.endParagraph == 11)
        #expect(block.text.contains("第7段"))
        #expect(block.text.contains("第8段"))

        let constrained = bridgeIndex.recallCompletePassages(query: "铜钥匙", tokenBudget: max(1, mergedBudget - 1))
        #expect(constrained.allSatisfy { !($0.startParagraph <= 4 && $0.endParagraph >= 11) })
    }

    @Test("场景分隔符切分、不跨场桥接与长对话场内连续桥接")
    func sceneSegmentationAndBridging() throws {
        let index = ManuscriptRecallIndex(manuscript: RecallTestFixtures.makeSceneSegmentedManuscript())
        #expect(index.scenes.count == 4)
        #expect(index.scenes.map(\.sceneIndex) == [1, 2, 3, 4])
        #expect(index.scenes.map(\.startParagraph) == [1, 4, 7, 10])
        #expect(index.scenes.map(\.endParagraph) == [2, 5, 8, 11])
        #expect(index.scene(containing: 3) == nil)
        #expect(index.scene(containing: 6) == nil)
        #expect(index.scene(containing: 9) == nil)

        let separated = index.recallCompletePassages(query: "石阶 门后", tokenBudget: 10_000)
        #expect(separated.count == 2)
        #expect(separated.map { "\($0.startParagraph)–\($0.endParagraph)" } == ["1–2", "4–5"])
        #expect(separated.allSatisfy { !$0.text.contains("…………") && !$0.text.contains("***") && !$0.text.contains("---") })

        let longIndex = ManuscriptRecallIndex(manuscript: RecallTestFixtures.makeLongDialogueSceneManuscript())
        #expect(longIndex.scenes.count == 2)
        let longSceneCost = longIndex.scenes.first?.estimatedTokens ?? 0
        let dialogueRecall = longIndex.recallCompletePassages(query: "铜钥匙", tokenBudget: longSceneCost + 200)
        #expect(dialogueRecall.count == 1)
        let block = try #require(dialogueRecall.first)
        #expect(block.startParagraph == 1)
        #expect(block.endParagraph == 26)
        #expect(block.text.contains("对话第12段"))
        #expect(!block.text.contains("…………"))
        #expect(!block.text.contains("下一场"))
    }

    @Test("预算受限时优先选择多命中聚类场景并排除孤立场景")
    func clusterRanking() throws {
        let index = ManuscriptRecallIndex(manuscript: RecallTestFixtures.makeClusterRankingManuscript())
        let multiCost = index.paragraphs(in: 1...3).reduce(0) { $0 + $1.estimatedTokens }
        let singleCost = index.paragraphs(in: 5...7).reduce(0) { $0 + $1.estimatedTokens }
        #expect(multiCost == singleCost)

        let passages = index.recallCompletePassages(query: "铜钥匙", tokenBudget: multiCost)
        #expect(passages.count == 1)
        let first = try #require(passages.first)
        #expect(first.startParagraph == 1)
        #expect(first.endParagraph == 3)
        #expect(first.text.contains("聚类场景甲"))
        #expect(!first.text.contains("孤立场景"))
    }
}
