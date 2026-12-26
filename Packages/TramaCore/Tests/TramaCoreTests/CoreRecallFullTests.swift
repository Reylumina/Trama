import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreRecallKit
import Foundation
import Testing

@Suite("CoreRecallFull")
struct CoreRecallFullTests {
    private static let manuscript = """
    第一章 雨夜
    暴雨敲打着旧车站的玻璃窗，林澈握紧那枚生锈的铜钥匙。

    站台尽头亮着一盏昏黄的灯，影子在水洼里摇晃。

    他握紧铜钥匙，想起父亲留下的那句话。

    铜钥匙的齿痕硌着掌心，北岸钟楼的门仿佛就在眼前。

    他把铜钥匙放回口袋，沿着湿漉漉的站台慢慢向前走。

    夜风穿过空荡的候车室，带走了最后一点暖意。

    第二章 归途
    清晨的雾散开，林澈沿着铁轨向北岸走去。

    钟楼在雾中露出一角，砖墙上刻着模糊的记号。

    他再次摸了摸口袋里的铜钥匙，知道答案就在前面。
    """

    // MARK: - 切分、锚点与预算

    @Test("章节段落切分、目录与续写锚点截断")
    func splittingAndAnchor() throws {
        let index = ManuscriptRecallIndex(manuscript: Self.manuscript)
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

        let chapterTwoLocation = (Self.manuscript as NSString).range(of: "第二章").location
        #expect(chapterTwoLocation != NSNotFound)
        let anchored = ManuscriptRecallIndex(manuscript: Self.manuscript, continuationAnchor: chapterTwoLocation)
        #expect(anchored.chapters.count == 1)
        #expect(anchored.paragraphs.count == 6)
        #expect(!anchored.tableOfContents().contains("归途"))
        #expect(anchored.search(query: "铁轨").isEmpty)
        #expect(anchored.recallCompletePassages(query: "铁轨 清晨", tokenBudget: 2_000).isEmpty)
    }

    @Test("完整召回、共现排序、置信度门槛与预算边界")
    func recallAndBudget() throws {
        let index = ManuscriptRecallIndex(manuscript: Self.manuscript)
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

        let weakIndex = ManuscriptRecallIndex(manuscript: Self.makeBridgeManuscript())
        #expect(weakIndex.recallCompletePassages(query: "风 山谷", tokenBudget: 4_000, highConfidenceOnly: true).isEmpty)
        #expect(!weakIndex.recallCompletePassages(query: "风 山谷", tokenBudget: 4_000, highConfidenceOnly: false).isEmpty)
    }

    @Test("尾段去重、UTF-16 偏移排除与同章桥接")
    func tailExclusionAndBridging() throws {
        let anchor = (Self.manuscript as NSString).range(of: "第二章").location
        let anchored = ManuscriptRecallIndex(manuscript: Self.manuscript, continuationAnchor: anchor)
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

        let bridgeIndex = ManuscriptRecallIndex(manuscript: Self.makeBridgeManuscript())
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
        let index = ManuscriptRecallIndex(manuscript: Self.makeSceneSegmentedManuscript())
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

        let longIndex = ManuscriptRecallIndex(manuscript: Self.makeLongDialogueSceneManuscript())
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

    @Test("预算受限时优先选择多命中聚类场景")
    func clusterRanking() throws {
        let index = ManuscriptRecallIndex(manuscript: Self.makeClusterRankingManuscript())
        let multiCost = index.paragraphs(in: 1...3).reduce(0) { $0 + $1.estimatedTokens }
        let singleCost = index.paragraphs(in: 5...7).reduce(0) { $0 + $1.estimatedTokens }
        #expect(multiCost == singleCost)

        let passages = index.recallCompletePassages(query: "铜钥匙", tokenBudget: multiCost)
        #expect(passages.count == 1)
        let first = try #require(passages.first)
        #expect(first.startParagraph == 1)
        #expect(first.endParagraph == 3)
        #expect(!first.text.contains("孤立场景"))
    }

    // MARK: - 工具契约与执行

    @Test("MuseRecallTools 工具定义、预算常量与渠道能力开关")
    func toolDefinitions() throws {
        #expect(MuseRecallTools.maxStepsPerTurn == 6)
        #expect(MuseRecallTools.maxOutputCharacters == 8_000)
        #expect(MuseRecallTools.defaultSearchHits == 8)
        #expect(MuseRecallTools.expandedSearchHits == 16)
        #expect(MuseRecallTools.definitions.count == 3)
        #expect(Set(MuseRecallTools.definitions.map(\.name)) == [
            MuseRecallTools.searchManuscriptName,
            MuseRecallTools.readManuscriptName,
            MuseRecallTools.restoreTurnName,
        ])

        let searchSchema = try #require(MuseRecallTools.definitions.first { $0.name == MuseRecallTools.searchManuscriptName }?.parametersJSON)
        #expect(!searchSchema.contains("max_hits"))
        #expect(searchSchema.contains("\"expand\""))
        #expect(searchSchema.contains("\"chapter\""))
        #expect(searchSchema.contains("\"case_sensitive\""))
        #expect(searchSchema.contains("\"regex\""))

        let restoreSchema = try #require(MuseRecallTools.definitions.first { $0.name == MuseRecallTools.restoreTurnName }?.parametersJSON)
        #expect(restoreSchema.contains("\"step_range\""))
        #expect(MuseRecallTools.supportsNativeTools(provider: ProviderSetting(kind: .deepseek)))
        #expect(!MuseRecallTools.supportsNativeTools(provider: ProviderSetting(kind: .openAICompatible, preset: .openCodeGo)))
        #expect(MuseRecallTools.finalRoundConstraint.contains("不要再调用任何工具"))
    }

    @Test("search_manuscript 精确、正则、扩域降级、抽样限流与锚点截断")
    func searchTool() {
        let fullContext = MuseRecallToolContext(manuscript: Self.manuscript)

        let literal = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铜钥匙"}"#, context: fullContext)
        #expect(literal.contains("总命中：5 段"))
        #expect(literal.contains("第1章(4)｜第2章(1)"))
        #expect(literal.contains("第 1 章 · 雨夜 | [P1]"))

        let readMarked = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铜钥匙"}"#, context: fullContext, delivered: [1, 9])
        #expect(readMarked.contains("[P1] [已读]"))
        #expect(readMarked.contains("[P9] [已读]"))
        #expect(!readMarked.contains("[P3] [已读]"))

        let multiTerm = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铜钥匙 齿痕"}"#, context: fullContext)
        #expect(multiTerm.contains("总命中：1 段"))
        #expect(multiTerm.contains("[P4]"))
        #expect(!multiTerm.contains("[P3]"))

        let regex = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"钟楼|铁轨","regex":true}"#, context: fullContext)
        #expect(regex.contains("总命中：3 段"))
        #expect(regex.contains("第1章(1)｜第2章(2)"))

        let invalidRegex = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"(未闭合","regex":true}"#, context: fullContext)
        #expect(invalidRegex.contains("正则表达式语法错误"))
        #expect(invalidRegex.contains("regex=false"))

        let chapterHit = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铜钥匙","chapter":2}"#, context: fullContext)
        #expect(chapterHit.contains("范围：第 2 章 · 归途"))
        #expect(chapterHit.contains("总命中：1 段"))
        #expect(chapterHit.contains("[P9]"))
        #expect(!chapterHit.contains("[P1]"))

        let chapterFallback = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铁轨","chapter":1}"#, context: fullContext)
        #expect(chapterFallback.contains("第 1 章精确未命中，已自动扩大至全书检索"))
        #expect(chapterFallback.contains("范围：全书"))
        #expect(chapterFallback.contains("[P7]"))
        #expect(!chapterFallback.contains("降级为词法检索"))

        let lexicalFallback = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铜钥匙 候车室"}"#, context: fullContext)
        #expect(lexicalFallback.contains("精确字面未命中，已自动降级为词法检索"))
        #expect(lexicalFallback.contains("BM25F（标题权重 3.0 + 正文权重 1.0）"))
        #expect(lexicalFallback.contains("[P6]"))
        #expect(lexicalFallback.contains("候车室"))
        #expect(lexicalFallback.contains("按章分布"))

        let fullLadder = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"铜钥匙 候车室","chapter":2}"#, context: fullContext)
        #expect(fullLadder.contains("第 2 章精确未命中，已自动扩大至全书检索"))
        #expect(fullLadder.contains("精确字面未命中，已自动降级为词法检索"))

        let manyContext = MuseRecallToolContext(manuscript: Self.makeManyHitsManuscript())
        let defaultBounded = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"信号词"}"#, context: manyContext)
        #expect(defaultBounded.contains("总命中：20 段"))
        #expect(defaultBounded.contains("第1章(20)"))
        #expect(defaultBounded.contains("抽样显示 8 段"))
        #expect(Self.occurrenceCount(of: "| [P", in: defaultBounded) == 8)

        let expandedBounded = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"信号词","expand":true}"#, context: manyContext)
        #expect(expandedBounded.contains("抽样显示 16 段"))
        #expect(Self.occurrenceCount(of: "| [P", in: expandedBounded) == 16)

        let anchoredContext = MuseRecallToolContext(
            manuscript: Self.manuscript,
            continuationAnchor: (Self.manuscript as NSString).range(of: "第二章").location
        )
        let anchoredSearch = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"钟楼"}"#, context: anchoredContext)
        #expect(anchoredSearch.contains("[P4]"))
        #expect(!anchoredSearch.contains("[P8]"))
        #expect(!anchoredSearch.contains("归途"))

        let caseContext = MuseRecallToolContext(manuscript: "第一章 Case\nAlice met alice near Station.\n\nALICE returned.")
        #expect(Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"alice"}"#, context: caseContext).contains("总命中：2 段"))
        let sensitive = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"alice","case_sensitive":true}"#, context: caseContext)
        #expect(sensitive.contains("总命中：1 段"))
        #expect(!sensitive.contains("[P2]"))
    }

    @Test("read_manuscript 跨轮折叠、按章分页、整段限流与锚点保护")
    func readTool() {
        let fullContext = MuseRecallToolContext(manuscript: Self.manuscript)

        let shown = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"paragraph":6,"before":2,"after":3}"#, context: fullContext)
        #expect(shown.output.contains("范围 [P4]–[P9]"))
        #expect(shown.output.contains("[P4] 铜钥匙的齿痕"))
        #expect(shown.output.contains("[P6] 夜风穿过"))
        #expect(shown.output.contains("[P9] 他再次"))
        #expect(shown.output.contains("【第 2 章 · 归途】"))
        #expect(!shown.output.contains("[P3] 他握紧铜钥匙"))
        #expect(shown.output.contains("前侧剩余"))
        #expect(shown.output.contains("后侧剩余"))
        #expect(shown.output.contains("继续"))
        #expect(shown.newlyDeliveredParagraphs == Set([4, 5, 6, 7, 8, 9]))

        let usage = Self.executeTool(MuseRecallTools.readManuscriptName, #"{}"#, context: fullContext)
        #expect(usage.contains("paragraph"))
        #expect(usage.contains("chapter"))
        #expect(usage.contains("read_manuscript"))

        let deduped = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"paragraph":4,"before":3,"after":2}"#, context: fullContext, delivered: [1, 2, 3])
        #expect(deduped.output.contains("[P1–P3 已在本轮前文提供，略]"))
        #expect(!deduped.output.contains("暴雨敲打着旧车站"))
        #expect(deduped.output.contains("[P4] 铜钥匙的齿痕"))
        #expect(deduped.newlyDeliveredParagraphs == Set([4, 5, 6]))

        let singleDelivered = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"paragraph":4,"before":0,"after":0}"#, context: fullContext, delivered: [4])
        #expect(singleDelivered.output.contains("[P4 已在本轮前文提供，略]"))
        #expect(singleDelivered.output.contains("before/after"))
        #expect(singleDelivered.output.contains("依据前文作答"))
        #expect(!singleDelivered.output.contains("铜钥匙的齿痕硌着掌心"))
        #expect(singleDelivered.newlyDeliveredParagraphs.isEmpty)

        let allDelivered = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"paragraph":4,"before":1,"after":1}"#, context: fullContext, delivered: [3, 4, 5])
        #expect(allDelivered.output.contains("[P3–P5 已在本轮前文提供，略]"))
        #expect(allDelivered.output.contains("依据前文作答"))
        #expect(allDelivered.newlyDeliveredParagraphs.isEmpty)

        let firstTurn = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"paragraph":4,"before":1,"after":1}"#, context: fullContext)
        #expect(firstTurn.newlyDeliveredParagraphs == Set([3, 4, 5]))
        let secondTurn = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"paragraph":5,"before":2,"after":2}"#, context: fullContext, delivered: firstTurn.newlyDeliveredParagraphs)
        #expect(secondTurn.output.contains("[P3–P5 已在本轮前文提供，略]"))
        #expect(secondTurn.output.contains("[P6] 夜风穿过"))
        #expect(secondTurn.output.contains("[P7] 清晨的雾散开"))
        #expect(secondTurn.newlyDeliveredParagraphs == Set([6, 7]))

        let anchoredContext = MuseRecallToolContext(
            manuscript: Self.manuscript,
            continuationAnchor: (Self.manuscript as NSString).range(of: "第二章").location
        )
        let anchoredAround = Self.executeTool(MuseRecallTools.readManuscriptName, #"{"paragraph":6,"after":6}"#, context: anchoredContext)
        #expect(!anchoredAround.contains("清晨的雾散开"))
        #expect(!anchoredAround.contains("[P7]"))
        #expect(!anchoredAround.contains("归途"))

        let chapterPaged = Self.executeTool(MuseRecallTools.readManuscriptName, #"{"chapter":1,"start_paragraph":2,"max_paragraphs":2}"#, context: fullContext)
        #expect(chapterPaged.contains("读取 [P2]–[P3]"))
        #expect(chapterPaged.contains("[P2] 站台尽头"))
        #expect(chapterPaged.contains("[P3] 他握紧铜钥匙"))
        #expect(!chapterPaged.contains("[P4] 铜钥匙"))
        #expect(chapterPaged.contains("start_paragraph: 4"))

        let chapterDeduped = Self.executeExecution(MuseRecallTools.readManuscriptName, #"{"chapter":1,"max_paragraphs":3}"#, context: fullContext, delivered: [1, 2])
        #expect(chapterDeduped.output.contains("[P1–P2 已在本轮前文提供，略]"))
        #expect(chapterDeduped.output.contains("[P3] 他握紧铜钥匙"))
        #expect(chapterDeduped.newlyDeliveredParagraphs == Set([3]))

        let chapterAfterAnchor = Self.executeTool(MuseRecallTools.readManuscriptName, #"{"chapter":2}"#, context: anchoredContext)
        #expect(chapterAfterAnchor.contains("未找到第 2 章"))

        let longContext = MuseRecallToolContext(manuscript: Self.makeLongParagraphManuscript())
        let longAround = Self.executeTool(MuseRecallTools.readManuscriptName, #"{"paragraph":12,"before":11,"after":12}"#, context: longContext)
        #expect(longAround.count <= MuseRecallTools.maxOutputCharacters)
        #expect(longAround.contains("[P12] 第12段开头"))
        #expect(longAround.contains("第12段结尾"))
        #expect(longAround.contains("请求范围内前侧剩余"))
        #expect(longAround.contains("继续"))
        #expect(Self.lastAnnotatedParagraphIsComplete(longAround))

        let longChapter = Self.executeTool(MuseRecallTools.readManuscriptName, #"{"chapter":1}"#, context: longContext)
        #expect(longChapter.count <= MuseRecallTools.maxOutputCharacters)
        #expect(longChapter.contains("[P1] 第1段开头"))
        #expect(longChapter.contains("第1段结尾"))
        #expect(longChapter.contains("start_paragraph:"))
        #expect(Self.lastAnnotatedParagraphIsComplete(longChapter))
    }

    @Test("ReFold 64K 封顶、65% 低水位、restore_turn 复原与边界失效清理")
    func reFoldAndRestore() {
        let horizon = ReFoldManager.adaptiveHorizonTokens(effectiveInputBudget: 100_000)
        let lowWater = ReFoldManager.lowWaterTokens(for: horizon)
        #expect(ReFoldManager.maxHistoryHorizonTokens == 64_000)
        #expect(horizon == 64_000)
        #expect(lowWater == 41_600)
        #expect(ReFoldManager.adaptiveHorizonTokens(effectiveInputBudget: 24_000) == 24_000)

        let body = String(repeating: "旧事", count: 500)
        var history: [LLMMessage] = []
        for turn in 0..<30 {
            history.append(.user("第\(turn)轮：" + body))
            history.append(.assistant("回复\(turn)：" + body))
        }
        let stride = ReFoldBoundary().stride
        let firstFold = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        let activeAfterFold = TokenEstimator.estimate(messages: Array(history[firstFold.updatedBoundary.boundaryTurnIndex...]))
        let foldedPrompt = firstFold.messages.first?.content ?? ""
        #expect(stride == 4)
        #expect(firstFold.foldedTurnCount > 0)
        #expect(firstFold.updatedBoundary.boundaryTurnIndex == firstFold.foldedTurnCount)
        #expect(firstFold.updatedBoundary.boundaryTurnIndex % stride == 0)
        #expect(activeAfterFold <= lowWater)
        #expect(foldedPrompt.contains("已滑出窗口步骤 #0-"))
        #expect(foldedPrompt.contains("可调用 restore_turn 复原"))
        #expect(firstFold.updatedBoundary.foldedStepNotes[0] == foldedPrompt)

        var appended = history
        appended.append(.user("补问一句"))
        appended.append(.assistant("补答一句"))
        let secondFold = ReFoldManager.apply(
            history: appended,
            boundary: firstFold.updatedBoundary,
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        #expect(secondFold.updatedBoundary.boundaryTurnIndex == firstFold.updatedBoundary.boundaryTurnIndex)
        #expect(secondFold.foldedTurnCount == firstFold.updatedBoundary.boundaryTurnIndex)

        let noRestore = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            effectiveInputBudget: 100_000,
            allowRestoreTool: false
        )
        #expect(noRestore.foldedTurnCount > 0)
        #expect(!noRestore.messages.map(\.content).joined(separator: "\n").contains("restore_turn"))

        let restored = MuseRecallTools.execute(
            call: LLMToolCall(id: "restore-1", functionName: MuseRecallTools.restoreTurnName, arguments: #"{"step_range":"0-1"}"#),
            context: MuseRecallToolContext(manuscript: "", losslessHistory: history)
        ).output
        #expect(restored.contains("[步骤 #0 · user]"))
        #expect(restored.contains(history[0].content))
        #expect(restored.contains("[步骤 #1 · assistant]"))
        #expect(restored.contains(history[1].content))

        let invalidRestore = MuseRecallTools.execute(
            call: LLMToolCall(id: "restore-invalid", functionName: MuseRecallTools.restoreTurnName, arguments: #"{"step_range":"not-a-range"}"#),
            context: MuseRecallToolContext(manuscript: "", losslessHistory: history)
        ).output
        #expect(invalidRestore.contains("无法解析步骤范围"))

        var boundary = ReFoldBoundary(
            boundaryTurnIndex: 12,
            stride: 4,
            foldedStepNotes: [0: "早期", 4: "中段", 8: "近段"],
            deduplicatedStubs: [1: "step:0", 9: "step:4", 11: "step:6"]
        )
        boundary.invalidate(fromTurnIndex: 6)
        #expect(boundary.boundaryTurnIndex == 4)
        #expect(Set(boundary.foldedStepNotes.keys) == Set([0]))
        #expect(Set(boundary.deduplicatedStubs.keys) == Set([1]))

        boundary.invalidate(fromTurnIndex: 0)
        #expect(boundary.boundaryTurnIndex == 0)
        #expect(boundary.foldedStepNotes.isEmpty)
        #expect(boundary.deduplicatedStubs.isEmpty)
    }

    // MARK: - 辅助夹具

    private static func executeExecution(
        _ name: String,
        _ arguments: String,
        context: MuseRecallToolContext,
        delivered: Set<Int> = []
    ) -> MuseRecallToolExecution {
        MuseRecallTools.execute(
            call: LLMToolCall(id: UUID().uuidString, functionName: name, arguments: arguments),
            context: context,
            deliveredParagraphs: delivered
        )
    }

    private static func executeTool(
        _ name: String,
        _ arguments: String,
        context: MuseRecallToolContext,
        delivered: Set<Int> = []
    ) -> String {
        executeExecution(name, arguments, context: context, delivered: delivered).output
    }

    private static func occurrenceCount(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private static func lastAnnotatedParagraphIsComplete(_ output: String) -> Bool {
        guard let marker = output.range(of: "[P", options: .backwards) else { return false }
        return output[marker.lowerBound...].contains("段结尾")
    }

    private static func makeManyHitsManuscript() -> String {
        "第一章 信号\n" + (1...20).map { "第\($0)段：信号词出现在这里。" }.joined(separator: "\n\n")
    }

    private static func makeBridgeManuscript() -> String {
        let filler = String(repeating: "山谷里的风吹过长街。", count: 28)
        let paragraphs = (1...12).map { number in
            number == 5 || number == 10
                ? "第\(number)段：铜钥匙藏在旧木匣里。" + filler
                : "第\(number)段：" + filler
        }
        return "第一章 桥接\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeSceneSegmentedManuscript() -> String {
        """
        第一章 分隔
        场景一第一段：铜钥匙落在石阶上。

        场景一第二段：风把灯吹灭。

        …………

        场景二第一段：铜钥匙挂在门后。

        场景二第二段：脚步声停在廊下。

        ***

        场景三第一段：铜钥匙压着旧信。

        场景三第二段：纸页微微发潮。

        ---

        场景四第一段：铜钥匙沉进水底。

        场景四第二段：水面恢复平静。
        """
    }

    private static func makeLongDialogueSceneManuscript() -> String {
        var paragraphs: [String] = ["序场：雨落在窗外。"]
        for number in 1...25 {
            let key = number == 1 || number == 25 ? "铜钥匙" : "雨声"
            paragraphs.append("对话第\(number)段：\(key)在长桌旁。" + String(repeating: "风从门缝穿过。", count: 2))
        }
        paragraphs.append("…………")
        paragraphs.append("下一场第1段：灯影落在墙壁。")
        paragraphs.append("下一场第2段：脚步声渐渐远去。")
        return "第一章 长对话\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeClusterRankingManuscript() -> String {
        """
        第一章 聚类
        场景一甲：铜钥匙风穿过长廊。

        场景一乙：旧木匣风穿过长廊。

        场景一丙：铜钥匙风穿过长廊。

        …………

        场景二甲：旧铜灯风穿过长廊。

        场景二乙：铜钥匙风穿过长廊。

        场景二丙：旧木窗风穿过长廊。
        """
    }

    private static func makeLongParagraphManuscript() -> String {
        let paragraphs = (1...24).map { number in
            "第\(number)段开头" + String(repeating: "山川湖海风起云涌", count: 50) + "第\(number)段结尾"
        }
        return "第一章 长章\n" + paragraphs.joined(separator: "\n\n")
    }
}
