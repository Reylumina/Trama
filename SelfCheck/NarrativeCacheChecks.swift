import CoreLLMKit
import CoreNarrativeKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeCacheAndToolsChecks() {
        // 验证单步增量解析：原文凭据升级权威、无引用降级保护高权威、并丢弃臆断计划条目。
        check("narrative.typedDeltaExtraction") {
            let excerpt = "雨夜里，林昭踏进南疆祭坛，握紧了袖中的半枚玄铁印。"
            let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭")
            let thread = ProspectiveThread(
                id: "th_seal",
                goal: "辨认玄铁印来源",
                state: .pending,
                plantedAtNodeID: "root",
                updatedAtNodeID: "root"
            )
            let messages = DeltaExtractor.buildExtractionPayload(
                excerpt: excerpt,
                knownEntities: [lin],
                activeThreads: [thread]
            ).messages
            try expect(messages.count == 2 && messages[0].role == .system, "增量抽取消息应包含系统与用户两段")

            let rawResponse = """
            ```json
            {
              "facts": [
                {
                  "entity_id": "c_lin",
                  "attribute": "location",
                  "value": "南疆祭坛",
                  "quote": "林昭踏进南疆祭坛"
                },
                {
                  "entity_id": "c_lin",
                  "attribute": "goal",
                  "value": "投靠反派",
                  "quote": "这段原文里根本没有的话"
                }
              ],
              "beliefs": [
                {
                  "character_id": "c_lin",
                  "topic": "印章归属",
                  "believed_truth": "确认印章与南疆相关",
                  "knows_secret": true,
                  "quote": "半枚玄铁印"
                }
              ],
              "threads": [
                {
                  "thread_id": "th_seal",
                  "action": "ready",
                  "quote": "半枚玄铁印"
                },
                {
                  "thread_id": "th_fake",
                  "action": "todo",
                  "goal": "下一章再买壶茶"
                }
              ],
              "todos": ["后续计划偷袭祭坛"],
              "scene_card": "林昭雨夜进入南疆祭坛并确认半枚玄铁印线索"
            }
            ```
            """
            let extracted = try DeltaExtractor.parseDelta(
                from: rawResponse,
                excerpt: excerpt,
                nodeID: "n1"
            )
            try expect(extracted.droppedSpeculativeCount == 2, "必须丢弃全部臆断 todo/计划项")
            try expect(extracted.ungroundedFactCount == 1, "无原文引用的条目应计为 ungrounded")
            try expect(
                extracted.delta.factEvents.count == 1
                    && extracted.delta.factEvents.first?.authority == .canonProseQuote,
                "quote 命中正文应保留为 canonProseQuote，未命中非撤回事实应被门控拦截"
            )

            var state = NarrativeSnapshot(
                atNodeID: "root",
                pathNodeIDs: ["root"],
                entityPages: ["c_lin": lin],
                activeFacts: [
                    "c_lin\u{1F}goal": WorldFactEvent(
                        id: "f_goal_auth",
                        entityID: "c_lin",
                        attribute: FactAttribute.Key.goal,
                        value: "守护师门秘密",
                        nodeID: "root",
                        authority: .authorDirective
                    )
                ],
                threads: ["th_seal": thread]
            )
            StateReducer.apply(delta: extracted.delta, nodeID: "n1", to: &state)
            try expect(
                state.facts(for: "c_lin").first(where: { $0.attribute == "location" })?.value == "南疆祭坛"
                    && state.facts(for: "c_lin").first(where: { $0.attribute == "goal" })?.value == "守护师门秘密"
                    && state.threads["th_seal"]?.state == .ready
                    && state.pyramid.recentSceneCards.count == 1,
                "归约器应放行带引用事实、拦截无引用覆写并推进伏笔与场景卡"
            )
            return "单步增量抽取 + quote 鉴权 + 丢弃臆断 ok"
        }

        // 验证零模型调用的机械锚点抽取、增量翻页追加与因果截断。
        check("narrative.mechanicalAnchorExtraction") {
            let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", aliases: ["阿昭"])
            let shop = EntityPage(id: "loc_shop", kind: .location, name: "雾港旧书店")
            let p0 = "第三章 夜风\n林昭带着两枚玄铁令走进雾港旧书店。"
            let p1 = "阿昭在三更时分听见街外钟声。"
            var index = AnchorExtractor.rebuildIndex(
                fromPages: [p0],
                knownEntities: [lin, shop]
            )
            try expect(
                index.anchors.contains { $0.canonicalEntityID == "c_lin" && $0.surfaceText == "林昭" }
                    && index.anchors.contains { $0.canonicalEntityID == "loc_shop" }
                    && index.anchors.contains { $0.kind == .timeMarker && $0.surfaceText.contains("第三章") }
                    && !index.anchors.contains { $0.surfaceText.contains("两枚玄铁") },
                "首页应精准抽取人物、地点与章回标记，并过滤泛量词噪声"
            )

            let p0Len = (p0 as NSString).length
            AnchorExtractor.appendPage(
                p1,
                pageIndex: 1,
                baseUTF16Offset: p0Len,
                knownEntities: [lin, shop],
                to: &index
            )
            let beforeP1 = index.anchors(beforeUTF16: p0Len)
            let afterP1 = index.anchors(matching: "阿昭")
            try expect(
                !beforeP1.contains { $0.surfaceText == "阿昭" }
                    && afterP1.first?.canonicalEntityID == "c_lin"
                    && !index.anchors.contains { $0.surfaceText == "三更" },
                "追加页应识别别名并受因果偏移截断，同时避免非章回时间噪声"
            )
            return "机械锚点抽取 + 增量追加 + 因果截断 ok"
        }

        // 验证旁白去 AI 味静态检查与对话引号严格豁免。
        check("narrative.proseStyleLinter") {
            let cleanBody = String(repeating: "雨水顺着青石台阶缓缓流下，屋檐铜铃一声接一声轻响，旧木门在夜风里微微晃动。", count: 2)
            let dirtyNarration = cleanBody
                + "他不由得停下脚步，心里莫名地浮现出一丝凉意，某种程度上觉得某种东西仿佛某种预示。这个念头、那个声音、这些痕迹、那些旧账都在这一刻涌来，其实不是畏惧，而是警觉——可他还是伸手推开木门——"
            let dirtyReport = ProseStyleLinter.lint(dirtyNarration)
            try expect(
                (dirtyReport.metricsPer1KChars["hollow_pronouns"] ?? 0) > StyleLintThresholds.literaryP90.hollowPronounsPer1K
                    && (dirtyReport.metricsPer1KChars["demonstrative_clutter"] ?? 0) > StyleLintThresholds.literaryP90.demonstrativeClutterPer1K
                    && (dirtyReport.metricsPer1KChars["contrastive_negation"] ?? 0) > StyleLintThresholds.literaryP90.contrastiveNegationPer1K
                    && (dirtyReport.metricsPer1KChars["narration_em_dash"] ?? 0) > StyleLintThresholds.literaryP90.narrationEmDashPer1K
                    && !dirtyReport.flaggedSpans.isEmpty,
                "高密度模板化句式与旁白破折号应全部标红定位"
            )

            let dialogueHeavy = cleanBody
                + "\n“某种程度上我也不禁有些疑惑——其实不是针对你，而是那个、这个、这些、那些旧事让人不由得在意。”"
                + "\n「仿佛某种说不清的预感——并非故意隐瞒，而是还没到时候。」"
            let dialogueReport = ProseStyleLinter.lint(dialogueHeavy)
            try expect(
                dialogueReport.flaggedSpans.isEmpty
                    && (dialogueReport.metricsPer1KChars["hollow_pronouns"] ?? -1) == 0
                    && (dialogueReport.metricsPer1KChars["contrastive_negation"] ?? -1) == 0
                    && (dialogueReport.metricsPer1KChars["narration_em_dash"] ?? -1) == 0,
                "双引号与直角引号内的人物对白必须完全豁免"
            )
            return "旁白四维标红 + 对白严格豁免 ok"
        }

        // 验证无索引因果截断 grep 与按页缓存增量 BM25 检出精度。
        check("narrative.manuscriptGrepAndIncrementalBM25") {
            let page0 = "第一章 雨夜\n雾港北岸苇荡深处泊着一艘旧乌篷船。\n船舱暗格里藏着半册账簿。船夫姓沈，左眉有一道刀疤。"
            let currentLine = "第五章 对峙\n林昭站在石阶上。"
            let spoilerLine = "\n第十章剧透\n原来旧乌篷船里藏着皇室密库钥匙。"
            let page1 = currentLine + spoilerLine
            let cutoff = (page0 as NSString).length + (currentLine as NSString).length

            let plainHits = ManuscriptIndex.grepManuscript(
                pages: [page0, page1],
                pattern: "乌篷船",
                contextLines: 1,
                regex: false,
                causalLimit: cutoff
            )
            try expect(
                plainHits.count == 1
                    && plainHits[0].pageIndex == 0
                    && !plainHits[0].contextSnippet.contains("皇室密库"),
                "因果截断 grep 不得命中或上下文泄露锚点之后的正文"
            )

            let regexHits = ManuscriptIndex.grepManuscript(
                pages: [page0, page1],
                pattern: "第[一五十]+章",
                contextLines: 0,
                regex: true,
                causalLimit: cutoff
            )
            try expect(
                regexHits.count == 2 && !regexHits.contains { $0.matchedText.contains("十") },
                "正则 grep 应精确匹配锚点前章节，过滤未来剧透章回"
            )

            var bm25 = ManuscriptIndex.IncrementalBM25Index()
            let updated0 = bm25.updatePage(index: 0, text: page0, utf16Start: 0)
            let hitCache0 = bm25.updatePage(index: 0, text: page0, utf16Start: 0)
            let updated1 = bm25.updatePage(index: 1, text: page1, utf16Start: (page0 as NSString).length)
            try expect(
                updated0 && !hitCache0 && updated1,
                "相同分页再次更新应命中内容哈希缓存跳过重算"
            )

            let recalled = bm25.recall(
                queryTerms: ["乌篷船", "暗格"],
                instructionText: "暗格里藏了什么",
                causalLimit: cutoff
            )
            try expect(
                recalled.count == 1
                    && recalled[0].text.contains("账簿")
                    && !recalled.map(\.text).joined(separator: "\n").contains("皇室密库"),
                "增量 BM25 应召回对应句窗且遵守因果截断"
            )
            return "因果 grep + 按页缓存增量 BM25 ok"
        }

        // 验证多轮写作间冻结系统前缀字节恒定、深度蒸馏静动态分流与在场最小状态裁剪。
        check("narrative.cacheFirstPrefixInvariance") {
            let t0 = Date(timeIntervalSince1970: 1_795_400_000)
            let onStageA = EntityPage(id: "c_lin", kind: .character, name: "林昭", summary: "店主")
            let onStageB = EntityPage(id: "c_shen", kind: .character, name: "沈默", summary: "访客")
            let offStage = EntityPage(id: "c_far", kind: .character, name: "北境将领", summary: "未出场角色")
            let offStage2 = EntityPage(id: "c_far2", kind: .character, name: "南疆巫祝", summary: "未出场角色")

            let rootDelta = PlotNodeDelta(
                entityPageUpserts: [onStageA, onStageB, offStage, offStage2],
                factEvents: [
                    WorldFactEvent(
                        id: "f_far",
                        entityID: "c_far",
                        attribute: FactAttribute.Key.location,
                        value: "极北雪原",
                        nodeID: "root",
                        createdAt: t0
                    )
                ]
            )
            let graph = StoryGraph.makeInitial(rootID: "root", initialDelta: rootDelta, now: t0)

            let centroid = CorpusEntry(
                id: "ex_centroid",
                source: "原著",
                title: "全书质心·冷峻白描",
                text: "雨点砸在瓦面上。林昭垂眼看着炉火。",
                category: "仿写样本"
            )
            let dialogueSample = CorpusEntry(
                id: "ex_dlg",
                source: "原著",
                title: "对白试探与言外之意留白",
                text: "“茶凉了。”\n“那就添炭，不急着谈旧账。”",
                category: "仿写样本"
            )
            let workspace = NarrativeState(
                storyGraph: graph,
                preservedStyle: StyleDistillation(
                    styleTemplate: "短句推进，零多余修辞",
                    centroidExemplar: centroid,
                    exemplars: [centroid, dialogueSample]
                )
            )
            var settings = AppSettings()
            settings.globalPreset = "保持悬疑氛围。"
            settings.skills = Skill.defaults
            settings.corpusEnabled = true

            let turn1 = ContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "第一章\n林昭擦亮油灯，听见石阶外传来脚步声。",
                history: [],
                userInstruction: "写林昭在门口迎接来人",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailTier: .short,
                inputBudget: 16_000,
                enableTools: true
            )
            let turn2 = ContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "第一章\n林昭擦亮油灯，听见石阶外传来脚步声。门开了，沈默抖落蓑衣上的雨水。",
                history: [.user("写林昭在门口迎接来人"), .assistant("门轴轻响，沈默走了进来。")],
                userInstruction: "写一段林昭与沈默喝茶试探的对白",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailTier: .short,
                inputBudget: 16_000,
                enableTools: true
            )

            try expect(
                turn1.frozenSystemPrefix == turn2.frozenSystemPrefix
                    && turn1.frozenSystemPrefix.contains("短句推进，零多余修辞")
                    && !turn1.frozenSystemPrefix.contains("雨点砸在瓦面上"),
                "连续两轮请求的冻结系统前缀必须字节完全一致，仅放静态仿写规范，不把质心样本放入 Tier 0"
            )
            let turn1TailAndUser = turn1.messages.dropFirst().map(\.content).joined(separator: "\n")
            let turn2TailAndUser = turn2.messages.dropFirst().map(\.content).joined(separator: "\n")
            try expect(
                turn1TailAndUser.contains("雨点砸在瓦面上")
                    && turn2TailAndUser.contains("林昭")
                    && turn2TailAndUser.contains("沈默")
                    && turn2TailAndUser.contains("那就添炭")
                    && !turn2TailAndUser.contains("参考")
                    && !turn2TailAndUser.contains("极北雪原"),
                "尾部工作区应放置在场实体与动态对白样本，且隔离无关离场实体"
            )
            try expect(
                turn2.onStageEntityIDs == Set(["c_lin", "c_shen"]),
                "在场实体集合应精准命中林昭与沈默"
            )
            return "前缀字节恒定 + 蒸馏分流 + 在场裁剪 ok"
        }

        // 验证 ReFold 重复工具去重、k=3 边界折叠与 restore_turn 尾部恢复不改动前部前缀。
        check("narrative.reFoldAndRestoreTurnCacheSafety") {
            let lossless: [LLMMessage] = [
                .user("请帮我设定第零轮背景铺垫：" + String(repeating: "旧日恩怨。", count: 55)),
                .assistant("好的，先铺陈雾港早年的码头争端。" + String(repeating: "细节推演。", count: 55)),
                .toolResult(callID: "tc_1", content: "第 1 页：旧船契写明归属沈家。"),
                .user("再查一遍那份契约有没有重复条目。" + String(repeating: "复核确认。", count: 55)),
                .assistant("收到，我重新核对原文脚注。" + String(repeating: "推敲润色。", count: 55)),
                .toolResult(callID: "tc_2", content: "第 1 页：旧船契写明归属沈家。"),
                .user("保持最近第一轮对白。"),
                .assistant("“你何时拿到的船契？”"),
                .user("保持最近第二轮动作。"),
                .assistant("沈默将纸折起收回袖中。"),
                .user("保持最近第三轮追问。"),
                .assistant("烛火随窗缝风声晃了一下。"),
            ]

            let plan = ReFoldManager.apply(
                history: lossless,
                boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 3),
                // 滞回低水位 65% ≈ 878，保留第二组 3..5 以便继续验证去重与边界 3。
                effectiveInputBudget: 1_350
            )
            try expect(
                plan.deduplicatedToolCount == 1
                    && plan.updatedBoundary.boundaryTurnIndex == 3
                    && plan.foldedTurnCount == 3,
                "ReFold 应去重重复工具返回，并按步长 3 非破坏性滑窗折叠"
            )
            try expect(
                plan.messages.contains { $0.content.contains("重复工具结果") },
                "保留区内的重复工具返回应替换为指向首次的存根"
            )

            let state = NarrativeSnapshot(atNodeID: "root")
            let execResult = NarrativeReadTools.execute(
                call: LLMToolCall(
                    id: "call_restore",
                    functionName: NarrativeReadTools.restoreTurnName,
                    arguments: #"{"step_range":"0-1"}"#
                ),
                context: NarrativeToolContext(
                    pages: [],
                    causalLimit: nil,
                    materializedState: state,
                    losslessHistory: lossless
                )
            )
            try expect(
                execResult.output.contains("步骤 #0")
                    && execResult.output.contains("旧日恩怨")
                    && (plan.messages.first?.content.contains("已滑出窗口步骤 #0-2") ?? false),
                "restore_turn 应从无损历史恢复原文，同时前部滑窗只生成紧凑边界提示"
            )
            return "ReFold 去重/分块折叠 + restore_turn 无损复原 ok"
        }

        // 验证三项只读工具执行器与无工具渠道 BM25 降级预补检，以及 WriterPromptBuilder 入口路由。
        check("narrative.readOnlyToolsAndFallback") {
            let page0 = "第一章 雨港\n栈桥下栓着一艘黑漆铁锚，锚爪刻着三道云纹。\n沈默记下了暗纹位置。"
            let currentSeg = "\n第五章 夜谈\n林昭问起港口旧事。" + String(repeating: "夜色压在港湾水面上，潮声一下一下拍打着旧石堤。", count: 14)
            let spoilerSeg = "\n第十章剧透\n那只黑漆铁锚其实是皇室沉银信物。"
            let fullBody = page0 + currentSeg + spoilerSeg
            let cutoff = (page0 + currentSeg as NSString).length

            let offStageEntity = EntityPage(
                id: "c_mentor",
                kind: .character,
                name: "顾山长",
                voiceProfile: "多用半文言反问",
                hardBoundaries: ["永不踏入皇城"]
            )
            let state = NarrativeSnapshot(
                atNodeID: "root",
                pathNodeIDs: ["root"],
                entityPages: ["c_mentor": offStageEntity],
                activeFacts: [
                    "c_mentor\u{1F}location": WorldFactEvent(
                        id: "f_m",
                        entityID: "c_mentor",
                        attribute: FactAttribute.Key.location,
                        value: "南山书院",
                        nodeID: "root"
                    )
                ]
            )
            let toolCtx = NarrativeToolContext(
                pages: [page0, currentSeg + spoilerSeg],
                causalLimit: cutoff,
                materializedState: state,
                losslessHistory: []
            )

            let grepOut = NarrativeReadTools.execute(
                call: LLMToolCall(
                    id: "g1",
                    functionName: NarrativeReadTools.grepManuscriptName,
                    arguments: #"{"pattern":"黑漆铁锚","context_lines":1}"#
                ),
                context: toolCtx
            )
            try expect(
                grepOut.output.contains("三道云纹") && !grepOut.output.contains("沉银信物"),
                "grep_manuscript 工具必须精准命中历史并严守因果截断"
            )

            let entityOut = NarrativeReadTools.execute(
                call: LLMToolCall(
                    id: "r1",
                    functionName: NarrativeReadTools.readEntityPageName,
                    arguments: #"{"entity_id":"顾山长","section":"行为底线"}"#
                ),
                context: toolCtx
            )
            try expect(
                entityOut.output.contains("永不踏入皇城") && entityOut.output.contains("顾山长"),
                "read_entity_page 工具应按别名或名称读取离场实体对应章节"
            )

            // 验证 WriterPromptBuilder 接入无工具渠道时的自动降级预检索。
            var delta = PlotNodeDelta(entityPageUpserts: [offStageEntity])
            delta.factEvents = Array(state.activeFacts.values)
            var workspace = NarrativeState(
                storyGraph: StoryGraph.makeInitial(rootID: "root", initialDelta: delta),
                anchorIndex: AnchorExtractor.rebuildIndex(
                    fromPages: [page0],
                    knownEntities: [offStageEntity]
                )
            )
            try workspace.synchronizeMaterializedHead()

            var fallbackSettings = AppSettings()
            fallbackSettings.providers = [
                ProviderSetting(kind: .openAICompatible, model: "go-test", preset: .openCodeGo)
            ]
            fallbackSettings.activeProviderID = fallbackSettings.providers[0].id
            let preparedFallback = try WriterPromptBuilder.prepare(
                WriterPromptSnapshot(
                    action: .send(instruction: "林昭回忆栈桥下黑漆铁锚的云纹"),
                    manuscript: fullBody,
                    messages: [],
                    settings: fallbackSettings,
                    projectID: "p-fallback",
                    enabledUniverseEntryIDs: [],
                    bodyPromptSendWhole: false,
                    bodyPromptTailCodePoints: 40,
                    continuationAnchor: cutoff,
                    explicitBodyRange: .full,
                    inputBudget: 16_000,
                    narrativeState: workspace
                )
            )
            let mergedFallbackText = preparedFallback.messages.map(\.content).joined(separator: "\n")
            try expect(preparedFallback.tools.isEmpty, "OpenCode 网关应自动关闭工具声明")
            try expect(preparedFallback.sourceIds.contains("narrative:fallback-bm25"), "应启用本地 BM25 回填来源")
            try expect(mergedFallbackText.contains("三道云纹"), "本地 BM25 回填应命中早期正文细节")
            try expect(!mergedFallbackText.contains("沉银信物"), "本地 BM25 回填不得泄露未来剧透")
            return "三项只读工具 + 无工具网关自动退化本地 BM25 ok"
        }

        // 验证带工具轮次的 reasoning_content 与 tool_calls/tool_call_id 在 DeepSeek 协议下完整序列化。
        check("narrative.deepSeekToolReasoningPassthrough") {
            let toolCall = LLMToolCall(
                id: "call_ds_1",
                functionName: NarrativeReadTools.grepManuscriptName,
                arguments: #"{"pattern":"铁锚"}"#
            )
            let request = LLMRequest(
                model: "deepseek-reasoner",
                messages: [
                    .system("系统提示"),
                    .user("核查第一章铁锚刻纹"),
                    .assistantToolCalls([toolCall], content: "", reasoningContent: "先回查第一章铁锚细节再续写。"),
                    .toolResult(callID: "call_ds_1", content: "第 1 页：锚爪刻着三道云纹。"),
                ],
                tools: NarrativeReadTools.definitions
            )
            let bodyData = request.jsonBody(
                provider: ProviderSetting(kind: .deepseek, model: "deepseek-reasoner", thinkingLevel: .high)
            )
            let json = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let msgs = (json?["messages"] as? [[String: Any]]) ?? []
            let assistantMsg = msgs.count > 2 ? msgs[2] : [:]
            let toolResultMsg = msgs.count > 3 ? msgs[3] : [:]
            let serializedTools = (json?["tools"] as? [[String: Any]]) ?? []
            try expect(
                (assistantMsg["reasoning_content"] as? String) == "先回查第一章铁锚细节再续写。"
                    && !((assistantMsg["tool_calls"] as? [[String: Any]]) ?? []).isEmpty
                    && (toolResultMsg["tool_call_id"] as? String) == "call_ds_1"
                    && serializedTools.count == 3,
                "DeepSeek 工具回合必须完整回传 reasoning_content、tool_calls、tool_call_id 与固定 3 工具 Schema"
            )
            return "DeepSeek 工具回合推理透传 ok"
        }

        // 验证未采纳草稿与候选变体隔离、采纳提交保留同页锚点与文风体检、撤销与重做同步回滚头节点。
        check("narrative.commitOnSelectAndBranchRollback") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("commit-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)

            let project = Project(id: "commit-book", title: "雾港铁锚")
            try files.saveProject(project)
            var settings = AppSettings()
            settings.sleepTimeStateSync = false
            try files.saveSettings(settings)

            let store = AppStore(fileStore: files)
            let initialPage0 = "第一章 雨夜\n林昭提着灯走过石阶。\n\n"
            let assistantDraft =
                "林昭走上栈桥时，檐角冷雨顺着帽檐滴落。他仿佛某种宿命般不由得停住，"
                + "面前这个旧木箱不是铁锁，而是青铜暗扣——这一切令他迟疑。"
            var draftMsg = ChatMessage(id: "m_draft", role: .assistant, content: assistantDraft)
            draftMsg.variants.append("林昭跨过积水，一言未发。")
            let payload = ProjectPayload(
                manuscript: initialPage0,
                messages: [
                    ChatMessage(id: "m_user", role: .user, content: "续写走上栈桥"),
                    draftMsg,
                ]
            )
            try files.savePayload(payload, projectID: project.id)
            try files.saveBody(initialPage0, chapters: [], projectID: project.id)

            let session = store.openSession(for: project)
            let linEntity = EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "守码头人")
            _ = try session.commitNarrativeDelta(
                PlotNodeDelta(entityPageUpserts: [linEntity]),
                summary: "初始化人物"
            )
            var seeded = session.ensureNarrativeState()
            AnchorExtractor.appendPage(
                initialPage0,
                pageIndex: 0,
                baseUTF16Offset: 0,
                knownEntities: [linEntity],
                to: &seeded.anchorIndex
            )
            session.noteNarrativeStateUpdated(seeded, persistSynchronously: true)
            let baseline = session.ensureNarrativeState()
            let baselineNodeCount = baseline.storyGraph.nodes.count
            let baselineHead = baseline.storyGraph.headNodeID

            try expect(
                session.narrativeState?.storyGraph.nodes.count == baselineNodeCount
                    && session.narrativeState?.storyGraph.headNodeID == baselineHead,
                "未采纳气泡与多变体绝不能提前修改剧情图"
            )

            let appendReceipt = session.appendToManuscript(assistantDraft)
            guard let commitReceipt = CommitCoordinator.commitAcceptedProse(
                appendReceipt.text,
                sourceMessageID: "m_draft",
                insertionUTF16Offset: appendReceipt.location,
                session: session,
                store: store,
                persistSynchronously: true
            ) else {
                try expect(false, "采纳正文提交应返回有效回执")
                return ""
            }

            let committedWS = session.narrativeState
            let anchorEntities = committedWS?.anchorIndex.anchors.compactMap(\.canonicalEntityID) ?? []
            try expectEqual(committedWS?.storyGraph.nodes.count, baselineNodeCount + 1, "采纳提交后应追加剧情节点")
            try expectEqual(committedWS?.storyGraph.headNodeID, commitReceipt.committedNodeID, "headNodeID 应指向新提交节点")
            try expect(anchorEntities.count >= 2, "应保留同页既有机械锚点并追加新锚点 (actual=\(anchorEntities.count))")
            try expect(committedWS?.latestStyleLint?.flaggedSpans.isEmpty == false, "应记录旁白文风体检结果")

            if case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: project.id) {
                try expect(
                    reloaded.storyGraph.headNodeID == commitReceipt.committedNodeID
                        && reloaded.latestStyleLint != nil,
                    "采纳提交后应同步持久化叙事状态"
                )
            } else {
                try expect(false, "采纳后磁盘应可读取最新叙事状态")
            }

            _ = session.undoLastBodyAppend()
            CommitCoordinator.undoCommit(commitReceipt, session: session)
            try expect(
                session.narrativeState?.storyGraph.headNodeID == baselineHead
                    && session.narrativeState?.storyGraph.nodes.count == baselineNodeCount
                    && session.narrativeState?.storyGraph.nodes[commitReceipt.committedNodeID] == nil
                    && session.manuscript == initialPage0,
                "撤销采纳提交后必须从剧情线修剪对应节拍并无损回退进度与正文"
            )

            let redoReceipt = session.insertIntoManuscript(appendReceipt.text, at: appendReceipt.location)
            CommitCoordinator.redoCommit(commitReceipt, session: session)
            try expect(
                redoReceipt.location == appendReceipt.location
                    && session.narrativeState?.storyGraph.headNodeID == commitReceipt.committedNodeID
                    && session.narrativeState?.storyGraph.nodes.count == baselineNodeCount + 1,
                "重做提交后应恢复对应剧情节拍与分支进度"
            )
            return "采纳保护 + 同页锚点保留 + 撤销重做 ok"
        }

        // 验证离线记忆审计可检出矛盾认知、实体页膨胀、无凭据推断与超时伏笔，并在清理后不再复现。
        check("narrative.offlineMemoryAudit") {
            let t0 = Date(timeIntervalSince1970: 1_795_500_000)
            let longSummary = String(repeating: "旧档案条目；", count: 90)
            let bloatedEntity = EntityPage(
                id: "c_lin",
                kind: .character,
                name: "林昭",
                summary: longSummary,
                hardBoundaries: ["不伤无辜", "不伤无辜", "不留名号"],
                conflictWarnings: ["冲突告警一", "冲突告警二", "冲突告警三"]
            )
            let oldBelief = EpistemicBelief(
                id: "b_loc",
                characterID: "c_lin",
                topic: "location",
                believedTruth: "码头",
                knowsSecret: true,
                authority: .canonProseQuote,
                updatedAtNodeID: "root",
                quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "林昭仍在码头"),
                updatedAt: t0
            )
            let inferredBelief = EpistemicBelief(
                id: "b_ungrounded",
                characterID: "c_lin",
                topic: "suspicion",
                believedTruth: "怀疑账房失窃",
                knowsSecret: false,
                authority: .inferredByAI,
                updatedAtNodeID: "root",
                quoteAnchor: nil,
                updatedAt: t0
            )
            let overdueThread = ProspectiveThread(
                id: "th_key",
                goal: "归还铜匙",
                activationCue: "入夜会面",
                intendedHorizonNodeOffset: 1,
                state: .pending,
                authority: .canonProseQuote,
                plantedAtNodeID: "root",
                updatedAtNodeID: "root",
                updatedAt: t0
            )
            let rootDelta = PlotNodeDelta(
                entityPageUpserts: [bloatedEntity],
                epistemicBeliefs: [oldBelief, inferredBelief],
                threadEvents: [
                    ProspectiveThreadEvent(
                        threadID: overdueThread.id,
                        kind: .plant,
                        goal: overdueThread.goal,
                        activationCue: overdueThread.activationCue,
                        intendedHorizonNodeOffset: 1,
                        nodeID: "root",
                        createdAt: t0
                    )
                ]
            )
            var graph = StoryGraph.makeInitial(
                rootID: "root",
                initialDelta: rootDelta,
                now: t0
            )

            let newerFact = WorldFactEvent(
                id: "f_loc_gate",
                entityID: "c_lin",
                attribute: "location",
                value: "北门",
                nodeID: "n1",
                authority: .canonProseQuote,
                quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "林昭抵达北门"),
                createdAt: t0.addingTimeInterval(10)
            )
            try graph.appendNode(
                PlotNode(
                    id: "n1",
                    parentID: "root",
                    summary: "转场北门",
                    delta: PlotNodeDelta(factEvents: [newerFact]),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "n2",
                    parentID: "n1",
                    summary: "城楼夜巡",
                    createdAt: t0.addingTimeInterval(20)
                )
            )

            var workspace = NarrativeState(storyGraph: graph)
            try workspace.synchronizeMaterializedHead()

            let report = try MemoryAuditor.audit(
                workspace: workspace,
                manuscriptPages: ["第一页只写北门城楼雨夜，林昭抵达北门。"]
            )
            let kinds = Set(report.findings.map(\.kind))
            try expect(
                kinds.contains(.staleBelief)
                    && kinds.contains(.entityPageBloat)
                    && kinds.contains(.overdueThread)
                    && kinds.contains(.ungroundedFact),
                "离线记忆审计应同时检出认知冲突、实体页膨胀、超时伏笔与无凭据推断，实际：\(kinds)"
            )

            let cleanedCount = try MemoryAuditor.applyCleanup(
                findings: report.findings,
                workspace: &workspace
            )
            try expect(cleanedCount >= 3, "清理执行应至少修复 3 项，实际：\(cleanedCount)")

            let cleanedState = try workspace.materializedState()
            let cleanEntity = cleanedState.entityPages["c_lin"]
            try expect(
                (cleanEntity?.summary.count ?? 999) <= 360
                    && (cleanEntity?.conflictWarnings.count ?? 9) <= 2
                    && (cleanEntity?.hardBoundaries.count ?? 9) == 2
                    && cleanedState.beliefs(for: "c_lin").first(where: { $0.topic == "location" })?.believedTruth == "北门"
                    && cleanedState.threads["th_key"]?.state == .ready,
                "清理节点重放后应精简膨胀实体、对齐过时认知并推进超期伏笔至就绪"
            )

            let secondReport = try MemoryAuditor.audit(
                workspace: workspace,
                manuscriptPages: ["林昭抵达北门。"]
            )
            let remainingKinds = Set(secondReport.findings.map(\.kind))
            try expect(
                !remainingKinds.contains(.staleBelief) && !remainingKinds.contains(.entityPageBloat),
                "清理完成后再次审计不应再报过时认知与实体页膨胀"
            )
            return "离线审计 4 类检出 + 清理节点重放收敛 ok"
        }

        // 验证分支剧情推演提示词注入写作规则与就绪伏笔，并严格解析或拒绝推演 JSON 响应。
        check("narrative.storyChoicePlanning") {
            let t0 = Date(timeIntervalSince1970: 1_795_600_000)
            let state = NarrativeSnapshot(
                atNodeID: "n1",
                entityPages: [
                    "c_lin": EntityPage(id: "c_lin", kind: .character, name: "林昭"),
                ],
                threads: [
                    "th_letter": ProspectiveThread(
                        id: "th_letter",
                        goal: "交出半封密信",
                        activationCue: "火把熄灭后",
                        state: .ready,
                        updatedAt: t0
                    )
                ],
                pyramid: NarrativePyramid(recentSceneCards: ["夜风吹熄城楼东角灯笼"])
            )

            let messages = StoryChoicePlanner.buildPlanningMessages(
                state: state,
                manuscriptTail: "城门绞盘吱呀作响，林昭按住剑柄。",
                desiredCount: 3
            )
            let promptText = messages.map(\.content).joined(separator: "\n")
            try expect(
                StoryChoicePlanner.recommendedTemperature == 0.75
                    && promptText.contains("交出半封密信"),
                "分支推演提示词必须完整携带当前未回收伏笔"
            )

            let rawResponse = """
            ```json
            {"choices":[
              {"title":"截停城门守卒","direction":"林昭抢先踏前两步逼问来使身份","tension_hook":"可能提前惊动暗哨","involved_entity_ids":["c_lin"]},
              {"title":"交信换取筹码","direction":"亮出半封密信试探对方反应","tension_hook":"兑现伏笔但暴露行踪","involved_entity_ids":["c_lin"]}
            ]}
            ```
            """
            let choices = try StoryChoicePlanner.parseChoices(from: rawResponse, limit: 3)
            try expect(
                choices.count == 2
                    && choices[0].title == "截停城门守卒"
                    && choices[1].involvedEntityIDs == ["c_lin"],
                "合法分支 JSON 应准确解码所有核心字段"
            )

            var invalidRejected = false
            do {
                _ = try StoryChoicePlanner.parseChoices(from: #"{"choices":[]}"#)
            } catch StoryChoiceParseError.invalidStructure {
                invalidRejected = true
            }
            try expect(invalidRejected, "空分支数组必须抛出 invalidStructure 错误")
            return "分支推演提示词 + 解析/拒绝 ok"
        }

    }
}
#endif
