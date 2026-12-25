import CoreLLMKit
import CoreNarrativeKit
#if DEBUG
import CoreModelKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runWorldAndWriterChecks() {
        // 说明文字包含括号时不可误作为 JSON 截断边界；代码块围栏需支持正确提取。
        check("world.jsonExtraction") {
            let withNote = "先说明一下（[别名] 也要写全）：\n{\"characters\":[{\"name\":\"林昭\"}]}"
            let extracted = JSONExtract.extractJSON(from: withNote) ?? ""
            try expect(
                extracted.contains("\"林昭\""),
                "前置说明里的方括号截走了 JSON"
            )
            let fenced = "```json\n{\"characters\":[{\"name\":\"沈默\"}]}\n```"
            try expect(
                (JSONExtract.extractJSON(from: fenced) ?? "").contains("\"沈默\""),
                "围栏 JSON 未提取"
            )
            return "JSON 提取 / 围栏 ok"
        }

        // 规则编辑页：页面处于打开状态且 AI 更新相同字段时，若草稿未被修改则采用新值，
        // 若已被修改则保留用户编辑内容（防止「完成」操作以旧草稿覆盖 AI 生成结果）。
        check("world.ruleDraftSync") {
            try expect(
                StyleTemplateDraftSync.decision(draft: "旧", baseline: "旧") == .adoptExternal,
                "没动过草稿时应收下外部新值"
            )
            try expect(
                StyleTemplateDraftSync.decision(draft: "旧", baseline: "改过") == .keepDraft,
                "用户改过草稿时不应被外部新值覆盖"
            )
            return "规则草稿同步判定 ok"
        }

        // 取消状态归一化：世界任务统一使用该谓词判断
        // 用户是否终止操作，误判将导致错误提示或将取消判定为成功。
        check("world.cancellationShape") {
            try expect(CancellationError().isLLMCancellation, "结构化取消未识别")
            try expect(LLMError.cancelled.isLLMCancellation, "LLMError.cancelled 未识别")
            try expect(
                URLError(.cancelled).isLLMCancellation,
                "URLSession 取消未识别"
            )
            try expect(
                !URLError(.timedOut).isLLMCancellation,
                "超时被当成了取消"
            )
            return "取消三形状归一 ok"
        }

        // 正文尾部窗口保存：窗口之前的页不动，窗口页替换后能拼回全文
        check("store.windowSave") {
            let files = FileStore()
            let projectID = "selfcheck-window-\(UUID().uuidString)"
            let prefix = String(repeating: "甲", count: 32_000)
            let oldTail = String(repeating: "旧", count: 8_000)
            let newTail = String(repeating: "乙", count: 100)
            try files.saveBody(prefix + oldTail, chapters: [], projectID: projectID)
            try files.saveBodyWindow(
                newTail,
                startPage: 1,
                windowStart: 32_000,
                prefixCharacterCount: 32_000,
                chapters: [],
                projectID: projectID
            )
            let loaded = files.loadFullPayload(projectID)
            try expect(
                loaded.manuscript == prefix + newTail,
                "窗口保存后拼回的正文不对"
            )
            try expect(
                files.loadBodyMeta(projectID)?.pageCount == 2,
                "窗口保存后的页数不对"
            )
            try? FileManager.default.removeItem(
                at: files.projectDirectory(projectID)
            )
            return "窗口页替换 / 全文拼回 ok"
        }

        // 阅读分页取文：块索引稳定，块跨页时拼接正确
        check("stream.window") {
            var window = StreamingTextWindow(maxCharacters: 8, trimStep: 4)
            let first = window.rendered(String(repeating: "a", count: 10))
            try expect(first.reset, "首次超窗应重置")
            try expect(first.text.hasPrefix("…\n"), "超窗应带省略标记")
            let second = window.rendered(String(repeating: "a", count: 11))
            try expect(!second.reset, "窗口未满前应纯追加")
            try expect(second.text.hasPrefix(first.text), "追加结果应保留旧前缀")
            let trimmed = window.rendered(String(repeating: "b", count: 40))
            try expect(trimmed.reset, "超过 max+trimStep 应重置")
            try expect(
                trimmed.text == "…\n" + String(repeating: "b", count: 8),
                "重置后只保留窗口大小"
            )
            let shrunk = window.rendered(String(repeating: "c", count: 10))
            try expect(shrunk.reset, "文本缩短后应重置窗口")
            try expect(
                shrunk.text == "…\n" + String(repeating: "c", count: 8),
                "缩短后仍保留末尾窗口"
            )
            return "\(second.text.count) 字追加 / \(trimmed.text.count) 字重置 ok"
        }

        check("reader.pageSource") {
            let pages = ["0123456789", "abcdefghij", "KLMNOPQRST"]
            let source = ReaderPageSource(
                pageCount: pages.count,
                pageSize: 10,
                loader: { pages[$0] }
            )
            try expect(
                source.text(in: NSRange(location: 8, length: 6)) == "89abcd",
                "跨页切片不对"
            )
            try expect(source.fullText == pages.joined(), "整本读取不对")

            let blocks = BodyBlockIndex.blocks(from: "第一段\n\n第二段")
            try expect(blocks.count == 2, "块数不对：应 2，实际 \(blocks.count)")
            return "跨页切片 / 块索引 ok"
        }

        // 提示词组装迁移至后台后，输出结构需严格保持：system与历史上下文与当前轮指令；
        // 续写场景将正文片段注入为 assistant 消息。
        check("writer.promptAssembly") {
            var settings = AppSettings()
            settings.globalPreset = "全局预设"
            let manuscript = "开头标记" + String(repeating: "甲", count: 6_000) + "末尾片段"
            var snapshot = WriterPromptSnapshot(
                action: .send(instruction: "写到雨停"),
                manuscript: manuscript,
                messages: [
                    ChatMessage(role: .user, content: "上一轮"),
                    ChatMessage(role: .assistant, content: "上一段回复"),
                ],
                settings: settings,
                projectID: "writer-check",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: false,
                bodyPromptTailCodePoints: 5_000,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 100_000
            )
            let prepared = try WriterPromptBuilder.prepare(snapshot)
            try expect(!prepared.messages.isEmpty, "组装结果为空")
            try expect(prepared.messages.first?.role == .system, "首条应为 system")
            try expect(prepared.messages.last?.role == .user, "末条应为本轮指令")
            try expect(
                prepared.messages.last?.content.contains("写到雨停") == true,
                "本轮指令没有进请求"
            )
            try expect(
                prepared.sourceIds.contains("narrative:frozen-prefix"),
                "叙事编排前缀没有进来源列表"
            )
            let joinedMessages = prepared.messages.map(\.content).joined(separator: "\n")
            try expect(joinedMessages.contains("末尾片段"), "正文末尾片段没有进请求")
            try expect(!joinedMessages.contains("开头标记"), "只发末尾时仍带了正文开头")

            snapshot.action = .continueWriting
            let continuation = try WriterPromptBuilder.prepare(snapshot)
            let assistantMatches = continuation.messages.filter {
                $0.role == .assistant && $0.content.hasSuffix("上一段回复")
            }
            try expect(
                assistantMatches.count == 1,
                "续写应只回灌一次最近助手片段，实际 \(assistantMatches.count) 次"
            )

            // 历史超预算裁剪时，必须保留权威正文块，只丢弃更早的聊天轮次。
            var tightSnapshot = snapshot
            tightSnapshot.action = .send(instruction: "继续写")
            tightSnapshot.manuscript = "第一章 正文锚点"
            tightSnapshot.messages = (0..<12).flatMap { idx in
                [
                    ChatMessage(role: .user, content: String(repeating: "旧指令\(idx) ", count: 40)),
                    ChatMessage(role: .assistant, content: String(repeating: "旧回复\(idx) ", count: 40))
                ]
            }
            tightSnapshot.inputBudget = 600
            let tightPrepared = try WriterPromptBuilder.prepare(tightSnapshot)
            try expect(
                tightPrepared.messages.contains { $0.role == .user && $0.content.contains("第一章 正文锚点") },
                "超预算裁剪时不应丢弃权威正文块"
            )
            try expect(
                tightPrepared.omittedHistoryMessages > 0,
                "超预算时应裁剪旧聊天历史"
            )
            try expect(
                OpenAICompatiblePreset.match(baseURL: "https://api.kimi.com/coding/v1") == .custom
                    && OpenAICompatiblePreset.match(baseURL: "https://api.moonshot.cn/v1") == .kimi
                    && OpenAICompatiblePreset.match(baseURL: "https://open.bigmodel.cn/api/paas/v4") == .zai,
                "OpenAI 兼容预设反推不准确"
            )

            // 深度蒸馏器：语言统计、成段节选抽取、语域标签解析与显式隔离参考块构造。
            let sampleProse = String(repeating: "风过长街。他按住刀柄，没有回头。“进来。”门后有人低声道。\n", count: 15)
            let fp = StyleDistiller.analyzeFingerprint(sampleProse)
            let exemplars = StyleDistiller.selectExemplarPassages(from: sampleProse)
            let shortSingleSentence = StyleDistiller.selectExemplarPassages(from: "他推开门，看见走廊尽头站着一个人。")
            let parsedReg = StyleDistiller.parseRegister(from: "[场景:动作｜节奏:快｜对白:低] 短句交锋推进节奏")
            let styleRef = StyleDistiller.styleReferenceBlock(
                from: [
                    PromptAssembly.Corpus(
                        libraryID: "lib1",
                        libraryName: "本书节选",
                        entryID: "e1",
                        entryName: "[场景:动作｜节奏:快｜对白:低] 雨夜长街对峙短句控制",
                        category: "仿写样本",
                        text: "风过长街。他按住刀柄，没有回头。"
                    ),
                ],
                maxSamples: 1,
                instructionText: "写一段雨夜动作交锋",
                queryText: "雨夜长街。"
            )
            try expect(
                fp.averageSentenceLength > 0
                    && fp.dialogueRatio > 0
                    && !exemplars.isEmpty
                    && shortSingleSentence.isEmpty
                    && parsedReg.sceneType == "动作"
                    && parsedReg.tempo == "快"
                    && parsedReg.dialogueDensity == "低"
                    && parsedReg.technique == "短句交锋推进节奏",
                "深度蒸馏器应正确统计语言特征、等距抽取成段节选，并解析结构化语域标签"
            )
            try expect(
                styleRef.block?.body.contains("<style_reference_only") == true
                    && styleRef.block?.body.contains("雨夜长街对峙短句控制") == true
                    && styleRef.injectedEntryIDs == ["e1"],
                "文风参考块应使用显式隔离标签并注入解析后的纯技法指令"
            )
            return "\(prepared.messages.count) 条消息 / \(prepared.estimatedInputTokens) tokens"
        }

        runContextEngineChecks()
        runLLMProtocolChecks()
        runNarrativeChecks()

        // 提示词回看：大型快照按 token 总量控制，小型快照仍保留 30 条上限
        check("writer.snapshotBudget") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("snapshot-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "snapshot-book", title: "快照测试")
            let session = ProjectSession(
                project: project,
                payload: ProjectPayload(),
                store: files
            )
            let big = String(repeating: "字", count: 120_000)
            for _ in 0..<4 {
                session.recordRequestSnapshot(
                    model: "deepseek-chat",
                    messages: [.user(big)],
                    sourceIds: [],
                    omittedHistoryMessages: 0,
                    maxTokens: 4_096,
                    inputBudgetTokens: 32_768,
                    contextWindow: 64_000
                )
            }
            try expect(
                session.payload.requestSnapshots.count <= 2,
                "大快照没有按 token 上限裁剪：\(session.payload.requestSnapshots.count)"
            )
            for index in 0..<40 {
                session.recordRequestSnapshot(
                    model: "deepseek-chat",
                    messages: [.user("短消息 \(index)")],
                    sourceIds: [],
                    omittedHistoryMessages: 0,
                    maxTokens: 4_096,
                    inputBudgetTokens: 32_768,
                    contextWindow: 64_000
                )
            }
            try expect(
                session.payload.requestSnapshots.count <= 30,
                "小快照没有按条数封顶：\(session.payload.requestSnapshots.count)"
            )
            return "\(session.payload.requestSnapshots.count) 条快照 ok"
        }

        // 切至后台、切换书稿及导出操作均依赖持久化完全结束：saveNowAndWait 返回后磁盘
        // 必须已写入最新数据。此项需实际 await 异步写盘任务，置于最后独立执行。
        checkAsync("archive.saveNowAndWait") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("wait-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "wait-book", title: "等待写盘")
            try files.saveProject(project)
            try files.savePayload(ProjectPayload(), projectID: project.id)
            let session = ProjectSession(
                project: project,
                payload: ProjectPayload(),
                store: files
            )
            session.updateManuscript("落盘标记：等写盘结束")
            await session.saveNowAndWait()
            let reloaded = try FileStore(root: root).loadVerifiedFullPayload(project.id)
            try expect(
                reloaded.manuscript == "落盘标记：等写盘结束",
                "saveNowAndWait 返回后磁盘还是旧内容：\(reloaded.manuscript)"
            )
            return "saveNowAndWait 后读盘一致"
        }

        // 工具请求序列化：omitThinking 与 400 无条件关 thinking 重试
        check("llm.toolRequestThinkingRetry") {
            let sampleTool = LLMToolDefinition(
                name: NarrativeReadTools.grepManuscriptName,
                description: "测试工具",
                parametersJSON: #"{"type":"object","properties":{}}"#
            )
            var req = LLMRequest(
                model: "deepseek-chat",
                messages: [.user("林昭收剑入鞘")],
                stream: false,
                temperature: 0.2,
                maxTokens: 8_192,
                tools: [sampleTool],
                toolChoiceName: NarrativeReadTools.grepManuscriptName,
                parallelToolCalls: false,
                omitThinking: true
            )
            let firstData = req.jsonBody(
                provider: ProviderSetting(kind: .deepseek, model: "deepseek-chat", thinkingLevel: .high)
            )
            let firstObj = (try? JSONSerialization.jsonObject(with: firstData)) as? [String: Any] ?? [:]
            try expect(firstObj["thinking"] == nil, "首次工具调用不应发送 thinking")
            try expect(firstObj["parallel_tool_calls"] as? Bool == false, "parallel_tool_calls 应为 false")
            try expect(firstObj["max_tokens"] as? Int == 8_192, "max_tokens 应为 8192")
            try expect((firstObj["tools"] as? [[String: Any]])?.count == 1, "tools 应含 1 个函数定义")

            req.omitThinking = false
            req.forceThinkingDisabledLiteral = true
            let retryData = req.jsonBody(
                provider: ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .high)
            )
            let retryObj = (try? JSONSerialization.jsonObject(with: retryData)) as? [String: Any] ?? [:]
            let thinking = retryObj["thinking"] as? [String: String]
            try expect(thinking == ["type": "disabled"], "400 重试未无条件附带 thinking disabled")
            return "首次 omitThinking + 重试 thinking disabled ok"
        }

    }
}
#endif
