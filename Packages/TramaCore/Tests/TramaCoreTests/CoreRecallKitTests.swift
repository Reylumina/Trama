import CoreModelKit
import CoreRecallKit
import CoreTextKit
import Foundation
import Testing

@Suite("CoreRecallKitTests", .tags(.recall))
struct CoreRecallKitTests {

    @Test("中文分词与停用词过滤")
    func chineseTokenization() {
        let tokens = CJKTokenizerCore.tokenize(
            "请帮我回顾前文里沈青拿着青铜灯的细节",
            stopTokens: ManuscriptTokenizer.stopTokens
        )
        #expect(tokens.contains("沈青") || tokens.contains("青铜灯") || tokens.contains("青铜"))
        #expect(!tokens.contains("请"))
        #expect(!tokens.contains("前文"))
    }

    @Test("BM25F 召回定位目标章节")
    func bm25Recall() {
        let manuscript = """
        第一章 夜雨
        沈青撑着旧油纸伞走进长巷，巷尾挂着一盏青铜灯。
        雨点砸在石板上，他低头看着袖口的暗红印记。
        第二章 旧宅
        老管家推开木门，说那盏灯三年前就已经熄灭了。
        """
        let index = ManuscriptRecallIndex(manuscript: manuscript)
        #expect(index.chapters.count == 2)
        let hits = index.search(query: "青铜灯", maxHits: 5)
        #expect(!hits.isEmpty)
        #expect(hits.first?.chapterNumber == 1)
    }

    @Test("已读段落折叠标签格式", arguments: [
        (1, 1, "[P1 已在本轮前文提供，略]"),
        (1, 3, "[P1–P3 已在本轮前文提供，略]"),
    ])
    func collapseLabelFormat(start: Int, end: Int, expected: String) {
        #expect(readCollapseLabel(start: start, end: end) == expected)
    }

    @Test("MuseRecallTools read_manuscript 折叠已投递段落")
    func recallToolReadCollapse() {
        let manuscript = """
        第一章 起点
        第一段记录了雨夜的脚步声。
        第二段记录了门扉轻响。
        第三段记录了灯火摇曳。
        """
        let context = MuseRecallToolContext(manuscript: manuscript)
        let call = LLMToolCall(
            id: "c1",
            functionName: MuseRecallTools.readManuscriptName,
            arguments: "{\"paragraph\":2,\"before\":1,\"after\":1}"
        )
        let execution = MuseRecallTools.execute(
            call: call,
            context: context,
            deliveredParagraphs: [1, 2, 3]
        )
        #expect(execution.output.contains("[P1–P3 已在本轮前文提供，略]"))
        #expect(execution.newlyDeliveredParagraphs.isEmpty)
    }

    @Test("JSONValue 参数解析中布尔值不会误转为整数")
    func jsonValueBoolNotCoercedToInt() {
        let manuscript = """
        第一章 试炼
        第一段内容。
        第二段内容。
        """
        let context = MuseRecallToolContext(manuscript: manuscript)
        let call = LLMToolCall(
            id: "c2",
            functionName: MuseRecallTools.readManuscriptName,
            arguments: "{\"paragraph\":true,\"chapter\":false}"
        )
        let execution = MuseRecallTools.execute(call: call, context: context)
        #expect(execution.output.contains("请提供 paragraph"))
        #expect(!execution.output.contains("第一段内容"))
    }

    @Test("ManuscriptRecallIndex 将省略号节拍保留在同一场景内")
    func recallIndexPreservesEllipsisBeat() {
        let text = "第一章 雨夜\n他推开门。\n……\n灯亮了。\n***\n天亮以后。"
        let index = ManuscriptRecallIndex(causalPrefix: text)
        #expect(index.scenes.count == 2)
        #expect(index.scenes[0].startParagraph == 1)
        #expect(index.scenes[0].endParagraph == 3)
    }
}
