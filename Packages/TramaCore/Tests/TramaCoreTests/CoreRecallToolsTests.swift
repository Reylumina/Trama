import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreRecallKit
import Foundation
import Testing

@Suite("CoreRecallKit 工具执行与 ReFold 复原", .tags(.recall))
struct CoreRecallToolsTests {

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
        #expect(!ProviderSetting(kind: .deepseek).disablesNativeTools)
        #expect(ProviderSetting(kind: .openAICompatible, preset: .openCodeGo).disablesNativeTools)
        #expect(MuseRecallTools.finalRoundConstraint.contains("不要再调用任何工具"))
    }

    @Test("search_manuscript 字面、已读标记、多词共现与正则错误处理")
    func searchToolLiteralAndRegex() {
        let fullContext = MuseRecallToolContext(manuscript: RecallTestFixtures.manuscript)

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
    }

    @Test("search_manuscript 分章限域、自动扩域与 BM25F 词法降级阶梯")
    func searchToolFallbackLadder() {
        let fullContext = MuseRecallToolContext(manuscript: RecallTestFixtures.manuscript)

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
    }

    @Test("search_manuscript 抽样限流、续写锚点截断与大小写敏感")
    func searchToolSamplingAnchorAndCase() {
        let manyContext = MuseRecallToolContext(manuscript: RecallTestFixtures.makeManyHitsManuscript())
        let defaultBounded = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"信号词"}"#, context: manyContext)
        #expect(defaultBounded.contains("总命中：20 段"))
        #expect(defaultBounded.contains("第1章(20)"))
        #expect(defaultBounded.contains("抽样显示 8 段"))
        #expect(Self.occurrenceCount(of: "| [P", in: defaultBounded) == 8)

        let expandedBounded = Self.executeTool(MuseRecallTools.searchManuscriptName, #"{"query":"信号词","expand":true}"#, context: manyContext)
        #expect(expandedBounded.contains("抽样显示 16 段"))
        #expect(Self.occurrenceCount(of: "| [P", in: expandedBounded) == 16)

        let anchoredContext = MuseRecallToolContext(
            manuscript: RecallTestFixtures.manuscript,
            continuationAnchor: (RecallTestFixtures.manuscript as NSString).range(of: "第二章").location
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

    @Test("read_manuscript 邻域读取、参数提示与跨轮折叠去重")
    func readToolAroundAndDeduplication() {
        let fullContext = MuseRecallToolContext(manuscript: RecallTestFixtures.manuscript)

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
    }

    @Test("read_manuscript 按章分页、续写锚点保护与整段限流")
    func readToolChapterPagingAnchorAndTruncation() {
        let fullContext = MuseRecallToolContext(manuscript: RecallTestFixtures.manuscript)
        let anchoredContext = MuseRecallToolContext(
            manuscript: RecallTestFixtures.manuscript,
            continuationAnchor: (RecallTestFixtures.manuscript as NSString).range(of: "第二章").location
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

        let longContext = MuseRecallToolContext(manuscript: RecallTestFixtures.makeLongParagraphManuscript())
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

    @Test("restore_turn 复原滑出窗口的原始步骤并校验非法范围")
    func restoreTurnToolIntegration() {
        let body = String(repeating: "旧事", count: 500)
        var history: [LLMMessage] = []
        for turn in 0..<30 {
            history.append(.user("第\(turn)轮：" + body))
            history.append(.assistant("回复\(turn)：" + body))
        }
        let withRestore = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        let foldedPrompt = withRestore.messages.first?.content ?? ""
        #expect(foldedPrompt.contains("已滑出窗口步骤 #0-"))
        #expect(foldedPrompt.contains("可调用 restore_turn 复原"))

        let noRestore = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            effectiveInputBudget: 100_000,
            allowRestoreTool: false
        )
        #expect(!noRestore.messages.map(\.content).joined(separator: "\n").contains("restore_turn"))

        let restored = Self.executeTool(
            MuseRecallTools.restoreTurnName,
            #"{"step_range":"0-1"}"#,
            context: MuseRecallToolContext(manuscript: "", losslessHistory: history)
        )
        #expect(restored.contains("[步骤 #0 · user]"))
        #expect(restored.contains(history[0].content))
        #expect(restored.contains("[步骤 #1 · assistant]"))
        #expect(restored.contains(history[1].content))

        let invalidRestore = Self.executeTool(
            MuseRecallTools.restoreTurnName,
            #"{"step_range":"not-a-range"}"#,
            context: MuseRecallToolContext(manuscript: "", losslessHistory: history)
        )
        #expect(invalidRestore.contains("无法解析步骤范围"))
    }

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
}
