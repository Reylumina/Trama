import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import Testing

@Suite("CoreNarrativeKit 只读回查工具", .tags(.narrative))
struct CoreNarrativeReadToolsTests {

    @Test("ReFold 去重与分块折叠配合 restore_turn 无损复原")
    func reFoldDedupAndRestoreTurn() {
        let lossless: [LLMMessage] = [
            .user("请帮我设定第零轮背景铺垫：" + String(repeating: "旧日恩怨。", count: 55)),
            .assistant("好的，先铺陈雾港早年的码头争端。" + String(repeating: "细节推演。", count: 55)),
            .toolResult(callID: "tc_0", content: "第 0 页：雾港旧闻。"),
            .user("查第一遍契约。" + String(repeating: "复核确认。", count: 55)),
            .assistant("收到，查看原文脚注。" + String(repeating: "推敲润色。", count: 55)),
            .toolResult(callID: "tc_1", content: "第 1 页：旧船契写明归属沈家。"),
            .user("再查一遍那份契约有没有重复条目。"),
            .assistant("“你何时拿到的船契？”"),
            .toolResult(callID: "tc_2", content: "第 1 页：旧船契写明归属沈家。"),
            .user("保持最近第二轮动作。"),
            .assistant("沈默将纸折起收回袖中。"),
            .user("保持最近第三轮追问。"),
            .assistant("烛火随窗缝风声晃了一下。"),
        ]

        let plan = ReFoldManager.apply(
            history: lossless,
            boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 3),
            effectiveInputBudget: 1_350
        )
        #expect(plan.deduplicatedToolCount == 1)
        #expect(plan.updatedBoundary.boundaryTurnIndex == 3)
        #expect(plan.foldedTurnCount == 3)
        #expect(plan.messages.contains { $0.content.contains("重复工具结果") })
        #expect(plan.messages.first?.content.contains("已滑出窗口步骤 #0-2") == true)

        let execResult = NarrativeReadTools.execute(
            call: LLMToolCall(
                id: "call_restore",
                functionName: NarrativeReadTools.restoreTurnName,
                arguments: #"{"step_range":"0-1"}"#
            ),
            context: NarrativeToolContext(
                pages: [],
                causalLimit: nil,
                materializedState: NarrativeSnapshot(atNodeID: "root"),
                losslessHistory: lossless
            )
        )
        #expect(execResult.output.contains("步骤 #0"))
        #expect(execResult.output.contains("旧日恩怨"))
    }

    @Test("DeepSeek 工具回合完整序列化 reasoning_content、tool_calls 与 3 工具 Schema")
    func deepSeekToolReasoningPassthrough() throws {
        let toolCall = LLMToolCall(
            id: "call_ds_1",
            functionName: NarrativeReadTools.grepManuscriptName,
            arguments: #"{"pattern":"铁锚"}"#
        )
        let request = LLMRequest(
            model: "deepseek-flash",
            messages: [
                .system("系统提示"),
                .user("核查第一章铁锚刻纹"),
                .assistantToolCalls([toolCall], content: "", reasoningContent: "先回查第一章铁锚细节再续写。"),
                .toolResult(callID: "call_ds_1", content: "第 1 页：锚爪刻着三道云纹。"),
            ],
            tools: NarrativeReadTools.definitions
        )
        let body = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAICompatibleClient.requestBody(
                for: request,
                provider: ProviderSetting(kind: .deepseek, model: "deepseek-flash", thinkingLevel: .high)
            )
        )
        let msgs = body["messages"]?.arrayValue ?? []
        #expect(msgs.count == 4)
        #expect(msgs[2]["reasoning_content"]?.stringValue == "先回查第一章铁锚细节再续写。")
        #expect(msgs[2]["tool_calls"]?.arrayValue?.count == 1)
        #expect(msgs[3]["tool_call_id"]?.stringValue == "call_ds_1")
        #expect(body["tools"]?.arrayValue?.count == 3)
    }

    @Test("grep_manuscript 自动展开实体别名并支持空格多词共现")
    func aliasGrepCooccurrence() {
        let t0 = Date(timeIntervalSince1970: 1_798_000_000)
        let lin = EntityPage(
            id: "char_lin",
            kind: .character,
            name: "林昭",
            aliases: ["小昭", "青衫客"],
            summary: "沉稳寡言",
            enabled: true,
            isLocked: true,
            updatedAt: t0
        )
        let state = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"], entityPages: [lin.id: lin])
        let pages = (0..<12).map { idx -> String in
            idx == 5
                ? "第\(idx + 1)页：青衫客在破庙里取出了青铜匣。\n"
                : "第\(idx + 1)页：小昭沿着长街缓步前行，雨水打湿石阶。\n"
        }
        let out = NarrativeReadTools.execute(
            call: LLMToolCall(
                id: "call_cooccur",
                functionName: NarrativeReadTools.grepManuscriptName,
                arguments: #"{"pattern":"林昭 青铜匣","regex":false}"#
            ),
            context: NarrativeToolContext(pages: pages, causalLimit: nil, materializedState: state)
        ).output
        #expect(out.contains("青衫客在破庙里取出了青铜匣"))
        #expect(out.contains("仅作回忆与措辞参照"))
    }
}
