#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeSyncAndPruningChecks() {
        // 验证 corpusEnabled 开关控制语料范文、replaceManuscript 重置锚点与阅读器定位。
        check("narrative.readerCorpusAndReset") {
            try SelfCheckRunner.withTempDirectory("narrative-sync") { root in
                let files = FileStore(root: root)

                let projectID = "narrative-reset-\(UUID().uuidString)"
                let posKey = ReaderStorageKey.position(projectID)
                let bkmKey = ReaderStorageKey.bookmark(projectID)
                UserDefaults.standard.set(128, forKey: posKey)
                UserDefaults.standard.set(64, forKey: bkmKey)
                defer {
                    UserDefaults.standard.removeObject(forKey: posKey)
                    UserDefaults.standard.removeObject(forKey: bkmKey)
                }

                let session = ProjectSession(
                    project: Project(id: projectID, title: "叙事同步校验"),
                    payload: ProjectPayload(manuscript: "旧正文第一段。"),
                    store: files
                )
                defer { session.invalidatePendingSaves() }
                var ws = session.narrative.ensureState()
                ws.anchorIndex = AnchorIndex(
                    version: 3,
                    anchors: [
                        MechanicalAnchor(
                            id: "anc_old",
                            kind: .location,
                            surfaceText: "旧码头",
                            span: TextSpanAnchor.make(utf16Start: 0, utf16Length: 3, quote: "旧码头")
                        )
                    ],
                    indexedUTF16Length: 10
                )
                let centroid = CorpusEntry(id: "c_cent", source: "样本", title: "冷峻质心", text: "风声掠过砖缝。")
                let sceneEx = CorpusEntry(id: "c_scene", source: "样本", title: "夜巷对峙", text: "雨打青石阶。")
                ws.preservedStyle = StyleDistillation(
                    styleTemplate: "短句白描规则",
                    centroidExemplar: centroid,
                    exemplars: [centroid, sceneEx]
                )
                session.narrative.noteUpdated(ws)

                var disabledSettings = AppSettings()
                disabledSettings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
                disabledSettings.activeProviderID = disabledSettings.providers[0].id
                disabledSettings.corpusEnabled = false

                let withoutCorpus = ContextOrchestrator.compose(
                    workspace: ws,
                    manuscript: "林昭走进雨巷。",
                    history: [],
                    userInstruction: "夜巷对峙，继续写",
                    settings: disabledSettings,
                    enabledUniverseEntryIDs: [],
                    inputBudget: 16_000,
                    enableTools: false
                )
                let joinedNoCorpus = withoutCorpus.messages.map(\.content).joined(separator: "\n")
                try expect(
                    joinedNoCorpus.contains("短句白描规则")
                        && !joinedNoCorpus.contains("风声掠过砖缝")
                        && !joinedNoCorpus.contains("雨打青石阶"),
                    "关闭 corpusEnabled 时不得注入质心或场景示范语料，仅保留仿写模板"
                )

                let sharedEntry = CorpusEntry(
                    id: "c_shared",
                    source: "样本",
                    title: "共享场景",
                    text: "潮水退去，石阶露出青苔。"
                )
                var enabledSettings = disabledSettings
                enabledSettings.corpusEnabled = true
                enabledSettings.corpusLibraries = [
                    CorpusLibrary(name: "共享语料甲", entries: [sharedEntry], enabled: true),
                    CorpusLibrary(name: "共享语料乙", entries: [sharedEntry], enabled: true),
                    CorpusLibrary(
                        name: "停用共享语料",
                        entries: [
                            CorpusEntry(
                                id: "c_disabled",
                                source: "样本",
                                title: "停用库",
                                text: "停用库示例不得注入。"
                            )
                        ],
                        enabled: false
                    ),
                ]
                let mergedPrompt = ContextOrchestrator.compose(
                    workspace: NarrativeState(),
                    manuscript: "林昭走进雨巷。",
                    history: [],
                    userInstruction: "继续写",
                    settings: enabledSettings,
                    enabledUniverseEntryIDs: [],
                    inputBudget: 16_000,
                    enableTools: false
                )
                let mergedTail = mergedPrompt.messages
                    .filter { $0.role != .system }
                    .map(\.content)
                    .joined(separator: "\n")
                let sharedOccurrences = mergedTail.components(separatedBy: sharedEntry.text).count - 1
                try expect(
                    sharedOccurrences == 1
                        && !mergedTail.contains("停用库示例不得注入。"),
                    "开启 corpusEnabled 时应合并启用的全局语料并按标题正文去重"
                )

                var wsBeforeReplace = session.narrative.ensureState()
                wsBeforeReplace.syncedManuscriptUTF16Offset = 128
                session.narrative.noteUpdated(wsBeforeReplace)

                session.replaceManuscript("全新导入的正文。")
                let resetWS = session.narrative.ensureState()
                try expect(
                    resetWS.anchorIndex.anchors.isEmpty
                        && resetWS.syncedManuscriptUTF16Offset == 0
                        && UserDefaults.standard.object(forKey: posKey) == nil
                        && UserDefaults.standard.object(forKey: bkmKey) == nil,
                    "replaceManuscript 应清零叙事锚点索引、同步进度并清除旧书阅读定位/书签"
                )

                // 只读保护会话不得允许整段替换正文或清空旧书阅读状态。
                let readOnlyID = "narrative-readonly-\(UUID().uuidString)"
                let readOnlyPosKey = ReaderStorageKey.position(readOnlyID)
                UserDefaults.standard.set(96, forKey: readOnlyPosKey)
                defer { UserDefaults.standard.removeObject(forKey: readOnlyPosKey) }
                let readOnlySession = ProjectSession(
                    project: Project(id: readOnlyID, title: "只读保护"),
                    payload: ProjectPayload(manuscript: "受损前的旧正文。"),
                    store: files,
                    readOnly: true
                )
                readOnlySession.replaceManuscript("不应覆盖")
                try expect(
                    readOnlySession.manuscript == "受损前的旧正文。"
                        && UserDefaults.standard.integer(forKey: readOnlyPosKey) == 96,
                    "只读保护会话应拒绝 replaceManuscript，不得覆盖正文或清除阅读定位"
                )

                return "语料开关隔离 + 导入正文重置锚点与阅读键 ok"
            }
        }

        // 验证非 BMP 代理对真实页起点切片无偏移漂移。
        check("narrative.readerOffsetAlignment") {
            let pages = [
                "第零页甲乙丙丁戊己庚", // len 10
                "第一页子丑寅卯辰巳午未", // len 11 (不等长，模拟代理对缩页)
                "第二页终章落幕",
            ]
            let source = ReaderPageSource(
                pageCount: pages.count,
                pageSize: 12,
                pageStartOffsets: [0, 10, 21],
                loader: { idx in pages[idx] }
            )
            let crossSlice = source.text(in: NSRange(location: 8, length: 6))
            try expectEqual(crossSlice, "己庚第一页子", "不等长分页应按 pageStartOffsets 精确定位跨页切片")
            return "不等长页起点定位 ok"
        }

        // 验证分段同步切片（断点续切、前情重叠、按段落切分不丢字、到达末尾返回空）。
        check("narrative.watermarkChunkSync") {
            let paragraph1 = String(repeating: "雾港夜雨敲打着旧码头。", count: 8)
            let paragraph2 = String(repeating: "林昭翻检灯塔铜锁。", count: 8)
            let paragraph3 = String(repeating: "沈清秋推门走进茶室。", count: 8)
            let fullText = [paragraph1, paragraph2, paragraph3].joined(separator: "\n\n")
            let nsFull = fullText as NSString

            let allChunks = NarrativeSyncPipeline.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: 0,
                targetChunkUTF16: 120,
                contextOverlapUTF16: 30
            )
            let rejoined = allChunks.map(\.text).joined()
            try expect(
                allChunks.count >= 2 && rejoined == fullText,
                "分段切片应保留连续边界并完整拼回全文（chunks=\(allChunks.count)）"
            )
            try expect(allChunks[0].leadingContext.isEmpty, "首段不应携带前情")
            try expect(!allChunks[1].leadingContext.isEmpty, "续段应携带上段末尾的只读前情")
            try expect(allChunks[0].text.contains(allChunks[1].leadingContext), "续段前情应来自上段正文")

            let resumeStart = allChunks[0].utf16End
            let resumedChunks = NarrativeSyncPipeline.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: resumeStart,
                targetChunkUTF16: 120
            )
            try expect(
                resumedChunks.first?.utf16Start == resumeStart
                    && resumedChunks.map(\.text).joined() == nsFull.substring(from: resumeStart),
                "断点续切应精确衔接未同步尾部"
            )

            let emptyAtTail = NarrativeSyncPipeline.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: nsFull.length,
                targetChunkUTF16: 120
            )
            try expect(emptyAtTail.isEmpty, "同步位置到达末尾时不应再生成切片")

            return "分段全书同步切片 + 前情重叠 ok"
        }

        // 验证上下文剪枝（消息排除/摘要替身与换场起点隔离前文与检索防回流）及消息往返解码。
        check("narrative.contextPruningAndSceneBoundary") {
            let decoder = JSONDecoder()
            let roundTripMessage = ChatMessage(
                id: "m_roundtrip",
                role: .assistant,
                content: "正文",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            let decodedMessage = try decoder.decode(
                ChatMessage.self,
                from: try JSONEncoder().encode(roundTripMessage)
            )
            try expect(
                decodedMessage == roundTripMessage
                    && decodedMessage.contextMode == .normal
                    && decodedMessage.prunedSummary.isEmpty,
                "ChatMessage 应支持 Codable 往返"
            )

            let excludedMsg = ChatMessage(
                id: "m_ex",
                role: .assistant,
                content: "废弃支线里的铁锚与湿冷石阶",
                contextMode: .excluded
            )
            var prunedMsg = ChatMessage(
                id: "m_sum",
                role: .assistant,
                content: "大段繁复的前场感官与心理独白",
                contextMode: .summaryOnly,
                prunedSummary: "林昭深夜在旧码头修好油灯后离开。"
            )
            prunedMsg.setReasoning("长串前场推理过程", forVariant: 0)
            let normalMsg = ChatMessage(id: "m_ok", role: .user, content: "次日上午两人来到茶室会面")

            let converted = PromptComposer.llmMessages(
                from: [excludedMsg, prunedMsg, normalMsg],
                reasoningPolicy: .recentTwo
            )
            let convertedJoined = converted.map(\.content).joined(separator: "\n")
            try expect(
                converted.count == 2
                    && !convertedJoined.contains("湿冷石阶")
                    && !convertedJoined.contains("心理独白")
                    && convertedJoined.contains("[前情摘要：林昭深夜在旧码头修好油灯后离开。]")
                    && (converted.first?.reasoningContent == nil),
                "上下文剪枝应跳过 excluded、用摘要替代 summaryOnly 并剥离其原文与思维链"
            )

            let part1 = "前夜沈清秋在旧码头仓库里的漫长独白与感官细节描写。"
            let part2 = "清晨阳光照进茶室，沈清秋把账本推了过来。"
            let fullBody = part1 + "\n\n" + part2
            let boundaryOffset = (part1 + "\n\n" as NSString).length

            var scopedWorkspace = NarrativeState()
            scopedWorkspace.entityPages["c_shen"] = EntityPage(
                id: "c_shen",
                kind: .character,
                name: "沈清秋",
                enabled: true
            )
            scopedWorkspace.anchorIndex = AnchorIndex(
                anchors: [
                    MechanicalAnchor(
                        kind: .location,
                        surfaceText: "旧码头",
                        canonicalEntityID: "c_shen",
                        span: TextSpanAnchor(
                            pageIndex: 0,
                            utf16Start: 6,
                            utf16Length: 9,
                            quote: "旧码头仓库里的漫长独白",
                            paragraphHash: "p0"
                        )
                    )
                ],
                indexedUTF16Length: (fullBody as NSString).length
            )
            var boundaryBM25 = ManuscriptIndex.IncrementalBM25Index()
            _ = boundaryBM25.updatePage(index: 0, text: fullBody, utf16Start: 0)

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            settings.activeProviderID = settings.providers[0].id

            let scoped = ContextOrchestrator.compose(
                workspace: scopedWorkspace,
                manuscript: fullBody,
                history: converted,
                userInstruction: "写两人在茶室里的对话交锋，不要提及旧码头",
                settings: settings,
                enabledUniverseEntryIDs: [],
                sceneBoundaryOffset: boundaryOffset,
                inputBudget: 16_000,
                enableTools: false,
                bm25Index: boundaryBM25
            )
            let scopedJoined = scoped.messages.map(\.content).joined(separator: "\n")
            try expect(
                !scopedJoined.contains("漫长独白与感官细节描写")
                    && !scopedJoined.contains("旧码头仓库里的漫长独白")
                    && scopedJoined.contains("沈清秋把账本推了过来"),
                "换场起点应隔离前场正文原文与前场锚点/检索，同时保留新场正文"
            )

            let atEndBoundary = (fullBody as NSString).length
            let atEndComposed = ContextOrchestrator.compose(
                workspace: scopedWorkspace,
                manuscript: fullBody,
                history: [],
                userInstruction: "旧码头与沈清秋接下来的安排",
                settings: settings,
                enabledUniverseEntryIDs: [],
                sceneBoundaryOffset: atEndBoundary,
                inputBudget: 16_000,
                enableTools: false,
                bm25Index: boundaryBM25
            )
            let atEndJoined = atEndComposed.messages.map(\.content).joined(separator: "\n")
            try expect(
                !atEndJoined.contains("漫长独白与感官细节描写")
                    && !atEndJoined.contains("旧码头仓库里的漫长独白"),
                "新场正文尚为空时，BM25 与机械锚点检索不得把边界前的前场原文回流进提示词"
            )

            let fallbackComposed = ContextOrchestrator.compose(
                workspace: scopedWorkspace,
                manuscript: fullBody,
                history: [],
                userInstruction: "旧码头",
                settings: settings,
                enabledUniverseEntryIDs: [],
                sceneBoundaryOffset: boundaryOffset,
                tailCodePointLimitOverride: 8,
                inputBudget: 16_000,
                enableTools: false,
                bm25Index: nil
            )
            let fallbackJoined = fallbackComposed.messages.map(\.content).joined(separator: "\n")
            try expect(
                !fallbackJoined.contains("漫长独白与感官细节描写"),
                "无增量 BM25 缓存时，兜底历史摘录也必须受换场起点限制"
            )

            let emptySceneTail = ContextOrchestrator.effectiveTailText(
                manuscript: fullBody,
                continuationAnchor: nil,
                sceneBoundaryOffset: atEndBoundary,
                tailTier: .standard
            )
            try expect(
                emptySceneTail.tailText.isEmpty,
                "刚将正文末尾设为新场起点时，活跃正文窗口应为空而不回流旧场景原文"
            )

            return "上下文剪枝 + 换场起点隔离 + 检索防回流 ok"
        }

        // 验证自动换场信号、消息收起与折叠边界清理、Few-Shot 对白上限。
        check("narrative.autoScenePruningAndDialogueBalance") {
            try SelfCheckRunner.withTempDirectory("auto-prune") { root in
                let files = FileStore(root: root)

                let subjectiveJSON = """
                {"new_entities":[],"facts":[{"entity_id":"c_lin","attribute":"location","value":"异界高塔","quote":"仿佛置身异界高塔"}],"beliefs":[],"threads":[],"events":[],"scene_card":"心理插曲","scene_transition":{"shifted":true,"previous_layer":"subjective_insert","time_anchor":"抵达港口未满半日","neutral_bridge":"林昭因疲惫产生短暂恍惚，很快回到旅馆休息。"}}
                """
                let parsed = try DeltaExtractor.parseDelta(
                    from: subjectiveJSON,
                    excerpt: "他恍惚间仿佛置身异界高塔。",
                    nodeID: "n_sub",
                    knownEntities: [EntityPage(id: "c_lin", kind: .character, name: "林昭")]
                )
                try expect(
                    parsed.sceneTransition?.shouldAutoPrune == true
                        && parsed.sceneTransition?.previousLayer == .subjectiveInsert
                        && parsed.delta.factEvents.isEmpty
                        && (parsed.sceneTransition?.formattedBridge.contains("抵达港口未满半日") == true),
                    "主观插曲不应写入客观 factEvents，且应保留时间锚点与桥接摘要"
                )

                try expect(
                    CommitCoordinator.hasExplicitSceneBreakPrefix("第十二章 雾散之后\n正文内容")
                        && CommitCoordinator.hasExplicitSceneBreakPrefix("***\n新的一天")
                        && !CommitCoordinator.hasExplicitSceneBreakPrefix("他推开窗看了一眼外面的雨。"),
                    "显式分章/分隔符识别应准确区分换场与普通句段"
                )

                let manualMsg = ChatMessage(
                    id: "m_manual",
                    role: .assistant,
                    content: "手工气泡",
                    contextMode: .summaryOnly,
                    prunedSummary: "保留作者手写摘要"
                )
                let oldMsg1 = ChatMessage(id: "m_old1", role: .user, content: "旧场指令一")
                let oldMsg2 = ChatMessage(id: "m_old2", role: .assistant, content: "旧场回复二")
                let newMsg = ChatMessage(id: "m_new", role: .assistant, content: "新场回复三")
                let payload = ProjectPayload(
                    manuscript: "前情。新场正文。",
                    messages: [manualMsg, oldMsg1, oldMsg2, newMsg]
                )
                let session = ProjectSession(
                    project: Project(id: "auto-prune-book", title: "自动剪枝验证"),
                    payload: payload,
                    store: files,
                    readOnly: true
                )
                var ws = session.narrative.ensureState()
                ws.reFoldBoundary = ReFoldBoundary(
                    boundaryTurnIndex: 3,
                    stride: 3,
                    foldedStepNotes: [1: "[已折叠步骤 #1]"]
                )
                session.narrative.noteUpdated(ws)

                let prunedCount = session.conversation.autoPruneMessagesBefore(
                    messageID: "m_new",
                    bridgeSummary: "[次日清晨] 旧场冲突已收尾。"
                )
                try expect(
                    prunedCount == 2
                        && session.conversation.messages[0].prunedSummary == "保留作者手写摘要"
                        && session.conversation.messages[1].contextMode == .excluded
                        && session.conversation.messages[2].contextMode == .summaryOnly
                        && session.conversation.messages[2].prunedSummary == "[次日清晨] 旧场冲突已收尾。"
                        && session.conversation.messages[3].contextMode == .normal
                        && (session.narrative.state?.reFoldBoundary.boundaryTurnIndex ?? -1) <= 1,
                    "自动收起前场气泡应保留手工摘要与新场消息，并同步收敛 ReFoldBoundary"
                )

                let heavyDialogue = PromptAssembly.Corpus(
                    libraryID: "lib",
                    libraryName: "样章",
                    entryID: "e_dlg",
                    entryName: "雨夜茶室交谈",
                    category: "仿写样本",
                    text: "“你来了。”“我一直都在。”“茶凉了。”“再续一壶就是。”“外头还在下雨吗？”“下了整夜。”"
                )
                let proseSample = PromptAssembly.Corpus(
                    libraryID: "lib",
                    libraryName: "样章",
                    entryID: "e_prose",
                    entryName: "旧巷石阶白描",
                    category: "仿写样本",
                    text: "石阶被夜露浸得发暗，檐角的铁风铃动了一下，远处传来收摊车轮碾过青石板的声音。他收紧袖口，沿着墙根往前走。"
                )
                let suppressedRef = StyleDistiller.styleReferenceBlock(
                    from: [heavyDialogue, proseSample],
                    maxSamples: 1,
                    instructionText: "减少对话，重点写他穿过长巷赶路。",
                    queryText: "“走吧。”他关上门，沿着潮湿长巷往北走去。"
                )
                try expect(
                    suppressedRef.injectedEntryIDs == ["e_prose"],
                    "Few-Shot 样本筛选应抑制高对白正反馈并响应减少对话要求"
                )

                return "自动换场剪枝 + 主观隔离 + Few-Shot 对白均衡 ok"
            }
        }

        // 验证两阶段全书抽取，以及上下文中的人物摘要与顺时序事件。
        check("narrative.twoStageSyncAndCharacterSummaryInjection") {
            let t0 = Date(timeIntervalSince1970: 1_796_300_000)
            let lin = EntityPage(
                id: "char_lin",
                kind: .character,
                name: "林昭",
                summary: "外冷内热，行事慎密",
                identity: "雾港旧书店掌柜",
                voiceProfile: "言简意赅，少用虚词",
                hardBoundaries: ["绝不在外人面前暴露左手旧伤"],
                updatedAt: t0
            )
            let excerpt = "茶室内，林昭把青铜钥匙拍在桌上，沉声道：“沈清秋，账本就在码头地窖。”沈清秋脸色微变，这才知道地窖早在半月前就已易主。"

            // 1. 阶段 1：档案与精确动态事实专精提取
            let stage1Payload = EntityExtractor.buildExtractionPayload(
                manuscriptTail: excerpt,
                leadingContext: "夜雨未歇，两人刚从巷口闪进茶室。",
                existingPages: [lin],
                includeFacts: true
            )
            let linShort1 = stage1Payload.mapping.entities.shortID(for: lin.id) ?? ""
            let stage1PromptText = stage1Payload.messages.map(\.content).joined(separator: "\n")
            try expect(
                !linShort1.isEmpty
                    && stage1PromptText.contains("【前情参考")
                    && stage1PromptText.contains("\"facts\""),
                "阶段 1 应携带前情隔离区与档案+精确事实双层契约"
            )

            let stage1Raw = """
            {
              "entities": [
                {"id": "\(linShort1)", "kind": "character", "name": "林昭", "summary": "外冷内热，行事慎密，当面摊牌试探沈清秋", "voice_profile": "语调沉冷"},
                {"id": "", "kind": "character", "name": "沈清秋", "aliases": ["沈姑娘"], "identity": "南疆暗探", "summary": "城府深沉，此时略显动容", "voice_profile": "字句试探", "hard_boundaries": ["不轻信口头承诺"]}
              ],
              "facts": [
                {"entity_id": "\(linShort1)", "attribute": "location", "value": "茶室", "quote": "茶室内，林昭把青铜钥匙拍在桌上"},
                {"entity_id": "NEW:沈清秋", "attribute": "relation:林昭", "value": "心生忌惮", "quote": "沈清秋脸色微变"},
                {"entity_id": "unknown_orphan_id", "attribute": "location", "value": "幽灵巷", "quote": "茶室内"}
              ]
            }
            """
            let stage1Parsed = try EntityExtractor.parseEntitiesAndFacts(
                from: stage1Raw,
                excerpt: excerpt,
                nodeID: "sync_stage1",
                existingPages: [lin],
                idMapping: stage1Payload.mapping,
                now: t0.addingTimeInterval(10)
            )
            let shenPage = stage1Parsed.upserts.first { $0.name == "沈清秋" }
            let linUpdated = stage1Parsed.upserts.first { $0.id == lin.id }
            try expect(
                stage1Parsed.added == 1
                    && stage1Parsed.updated == 1
                    && shenPage != nil
                    && shenPage?.voiceProfile == "字句试探"
                    && shenPage?.hardBoundaries == ["不轻信口头承诺"]
                    && (linUpdated?.summary.contains("当面摊牌试探沈清秋") ?? false)
                    && stage1Parsed.factEvents.count == 2
                    && stage1Parsed.ungroundedFactCount == 1
                    && stage1Parsed.factEvents.contains(where: { $0.entityID == lin.id && $0.value == "茶室" })
                    && stage1Parsed.factEvents.contains(where: { $0.entityID == shenPage?.id && $0.attribute == "relation:林昭" }),
                "阶段 1 应完整抽齐人物档案与精确事实，并拦截孤儿实体事实"
            )

            // 2. 阶段 2：基于已定型实体专精提取事件、伏笔与认知盲区
            let allEntities = [linUpdated ?? lin, shenPage].compactMap { $0 }
            let priorEvent = EpisodicEvent(
                id: "evt_teahouse",
                title: "茶室摊牌",
                arcTitle: "南疆追查线",
                scene: "茶室",
                participantEntityIDs: [lin.id],
                cause: "林昭携青铜钥匙赴约。",
                development: "双方刚落座试探。",
                status: .ongoing,
                nodeID: "root",
                updatedAt: t0
            )
            let thread = ProspectiveThread(
                id: "th_cellar",
                goal: "查明码头地窖真主",
                activationCue: "码头地窖",
                state: .pending,
                plantedAtNodeID: "root",
                updatedAtNodeID: "root"
            )
            let stage2Payload = DeltaExtractor.buildPlotExtractionPayload(
                excerpt: excerpt,
                knownEntities: allEntities,
                activeThreads: [thread],
                activeEvents: [priorEvent]
            )
            let stage2Prompt = stage2Payload.messages.map(\.content).joined(separator: "\n")
            let linShort2 = stage2Payload.mapping.entities.shortID(for: lin.id) ?? ""
            let shenShort2 = stage2Payload.mapping.entities.shortID(for: shenPage?.id ?? "") ?? ""
            let evShort2 = stage2Payload.mapping.events.shortID(for: priorEvent.id) ?? ""
            let thShort2 = stage2Payload.mapping.threads.shortID(for: thread.id) ?? ""
            try expect(
                stage2Prompt.contains("双方刚落座试探")
                    && !linShort2.isEmpty
                    && !shenShort2.isEmpty
                    && !evShort2.isEmpty
                    && !thShort2.isEmpty,
                "阶段 2 应向模型提供进行中事件既有进展与全量短编号"
            )

            let stage2Raw = """
            {
              "events": [
                {"id": "\(evShort2)", "title": "茶室摊牌", "participants": ["\(linShort2)", "\(shenShort2)"], "development": "林昭亮出青铜钥匙并点破地窖地址。", "outcome": "沈清秋惊觉地窖早已易主。", "status": "resolved", "quote": "账本就在码头地窖"}
              ],
              "beliefs": [
                {"character_id": "\(shenShort2)", "topic": "码头地窖归属", "believed_truth": "地窖早在半月前就已易主", "knows_secret": true, "quote": "地窖早在半月前就已易主"}
              ],
              "threads": [
                {"thread_id": "\(thShort2)", "action": "ready", "related_entity_ids": ["\(shenShort2)"], "quote": "账本就在码头地窖"}
              ],
              "scene_card": "茶室亮出铜匙并揭晓地窖易主"
            }
            """
            let stage2Parsed = try DeltaExtractor.parsePlotDelta(
                from: stage2Raw,
                excerpt: excerpt,
                nodeID: "sync_stage2",
                knownEntities: allEntities,
                activeEvents: [priorEvent],
                idMapping: stage2Payload.mapping,
                now: t0.addingTimeInterval(20)
            )
            try expect(
                stage2Parsed.delta.entityPageUpserts.isEmpty
                    && stage2Parsed.delta.factEvents.isEmpty
                    && stage2Parsed.delta.episodicEvents.first?.id == priorEvent.id
                    && stage2Parsed.delta.episodicEvents.first?.participantEntityIDs == [lin.id, shenPage?.id ?? ""]
                    && stage2Parsed.delta.epistemicBeliefs.first?.characterID == shenPage?.id
                    && stage2Parsed.delta.threadEvents.first?.threadID == thread.id
                    && stage2Parsed.delta.pyramidPatch?.addedRecentSceneCards == ["茶室亮出铜匙并揭晓地窖易主"],
                "阶段 2 应只产出事件/认知/伏笔/场拍卡并精确绑定实体，不得再创建实体或零散事实"
            )

            // 3. 写作上下文应注入人物性格与背景，且关键事件按顺时序展示最多 6 条
            var eventsMap: [String: EpisodicEvent] = [:]
            for idx in 1...6 {
                let evtID = "evt_seq_\(idx)"
                eventsMap[evtID] = EpisodicEvent(
                    id: evtID,
                    title: "事件\(idx)",
                    participantEntityIDs: [lin.id],
                    status: .ongoing,
                    nodeID: "root",
                    updatedAt: t0.addingTimeInterval(TimeInterval(idx * 10))
                )
            }
            let checkState = NarrativeSnapshot(
                atNodeID: "root",
                pathNodeIDs: ["root"],
                entityPages: Dictionary(uniqueKeysWithValues: allEntities.map { ($0.id, $0) }),
                episodicEvents: eventsMap
            )
            let cone = ContextOrchestrator.buildQueryConeBlock(
                state: checkState,
                scanText: "林昭走进茶室。"
            )
            let idx1 = cone.block.range(of: "事件1")?.lowerBound
            let idx6 = cone.block.range(of: "事件6")?.lowerBound
            try expect(
                cone.block.contains("性格与背景：")
                    && cone.block.contains("外冷内热，行事慎密")
                    && cone.block.contains("事件6")
                    && idx1 != nil
                    && idx6 != nil
                    && idx1! < idx6!,
                "写作上下文必须注入人物性格与背景摘要，并按时间升序保留最多 6 条相关关键事件"
            )

            return "两阶段全书同步 + 人物摘要注入 + 顺时序事件视野 ok"
        }

    }
}
#endif
