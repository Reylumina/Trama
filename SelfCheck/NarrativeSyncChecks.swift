import CoreLLMKit
import CoreNarrativeKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeSyncAndPruningChecks() {
        // 验证 corpusEnabled 开关控制语料范文、replaceManuscript 重置锚点与阅读器定位。
        check("narrative.phase2ReaderCorpusAndReset") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("phase2-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)

            let projectID = "phase2-reset-\(UUID().uuidString)"
            let posKey = ReaderStorageKey.position(projectID)
            let bkmKey = ReaderStorageKey.bookmark(projectID)
            UserDefaults.standard.set(128, forKey: posKey)
            UserDefaults.standard.set(64, forKey: bkmKey)
            defer {
                UserDefaults.standard.removeObject(forKey: posKey)
                UserDefaults.standard.removeObject(forKey: bkmKey)
            }

            let session = ProjectSession(
                project: Project(id: projectID, title: "二阶段校验"),
                payload: ProjectPayload(manuscript: "旧正文第一段。"),
                store: files,
                readOnly: true
            )
            var ws = session.ensureNarrativeState()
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
            session.noteNarrativeStateUpdated(ws)

            var disabledSettings = AppSettings()
            disabledSettings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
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
                CorpusLibrary(
                    name: "单书绑定语料",
                    entries: [
                        CorpusEntry(
                            id: "c_project",
                            source: "样本",
                            title: "单书库",
                            text: "单书库示例不得全局合并。"
                        )
                    ],
                    enabled: true,
                    projectID: projectID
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
                    && !mergedTail.contains("停用库示例不得注入。")
                    && !mergedTail.contains("单书库示例不得全局合并。"),
                "开启 corpusEnabled 时应合并启用且非单书绑定的全局语料并按标题正文去重"
            )

            var wsBeforeReplace = session.ensureNarrativeState()
            wsBeforeReplace.syncedManuscriptUTF16Offset = 128
            session.noteNarrativeStateUpdated(wsBeforeReplace)

            session.replaceManuscript("全新导入的正文。")
            let resetWS = session.ensureNarrativeState()
            try expect(
                resetWS.anchorIndex.anchors.isEmpty
                    && resetWS.syncedManuscriptUTF16Offset == 0
                    && UserDefaults.standard.object(forKey: posKey) == nil
                    && UserDefaults.standard.object(forKey: bkmKey) == nil,
                "replaceManuscript 应清零叙事锚点索引、同步进度并清除旧书阅读定位/书签"
            )

            return "语料开关隔离 + 导入正文重置锚点与阅读键 ok"
        }

        // 验证非 BMP 代理对真实页起点切片无偏移漂移，以及五维文风检查器对白豁免与跨语域阈值。
        check("narrative.phase3OffsetsAndStyleLint") {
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
            try expect(
                crossSlice == "己庚第一页子",
                "不等长分页应按 pageStartOffsets 精确定位跨页切片（实得：\(crossSlice)）"
            )

            let prose = "“他推门而出，他冷笑一声。”\n他站在廊下，他回头看了一眼。她按下灯扣，她没有出声。"
            let denseReport = ProseStyleLinter.lint(
                prose,
                thresholds: StyleLintThresholds(
                    hollowPronounsPer1K: 100,
                    demonstrativeClutterPer1K: 100,
                    contrastiveNegationPer1K: 100,
                    narrationEmDashPer1K: 100,
                    barePronounChainPer1K: 1.0,
                    minimumNarrationChars: 10
                )
            )
            try expect(
                (denseReport.metricsPer1KChars["bare_pronoun_chain"] ?? 0) > 1.0
                    && !denseReport.flaggedSpans.contains { $0.quote.contains("冷笑") }
                    && StyleLintProfile.webFiction.thresholds.demonstrativeClutterPer1K > StyleLintProfile.literary.thresholds.demonstrativeClutterPer1K,
                "文风检查应检出旁白连续裸代词、豁免对白并支持分语域阈值"
            )

            return "不等长页起点定位 + 五维文风检查器 ok"
        }

        // 验证分段同步切片（断点续切、按段落切分不丢字、到达末尾返回空）与同步位置持久化往返。
        check("narrative.watermarkChunkSync") {
            let paragraph1 = String(repeating: "雾港夜雨敲打着旧码头。", count: 8)
            let paragraph2 = String(repeating: "林昭翻检灯塔铜锁。", count: 8)
            let paragraph3 = String(repeating: "沈清秋推门走进茶室。", count: 8)
            let fullText = [paragraph1, paragraph2, paragraph3].joined(separator: "\n\n")
            let nsFull = fullText as NSString

            let allChunks = ManuscriptSyncEngine.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: 0,
                targetChunkUTF16: 120
            )
            let rejoined = allChunks.map(\.text).joined()
            try expect(
                allChunks.count >= 2 && rejoined == fullText,
                "分段切片应保留连续边界并完整拼回全文（chunks=\(allChunks.count)）"
            )

            let resumeStart = allChunks[0].utf16End
            let resumedChunks = ManuscriptSyncEngine.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: resumeStart,
                targetChunkUTF16: 120
            )
            try expect(
                resumedChunks.first?.utf16Start == resumeStart
                    && resumedChunks.map(\.text).joined() == nsFull.substring(from: resumeStart),
                "断点续切应精确衔接未同步尾部"
            )

            let emptyAtTail = ManuscriptSyncEngine.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: nsFull.length,
                targetChunkUTF16: 120
            )
            try expect(emptyAtTail.isEmpty, "同步位置到达末尾时不应再生成切片")

            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            var ws = NarrativeState()
            ws.syncedManuscriptUTF16Offset = resumeStart
            let encoded = try encoder.encode(ws)
            let decoded = try decoder.decode(NarrativeState.self, from: encoded)
            try expect(
                decoded.syncedManuscriptUTF16Offset == resumeStart,
                "NarrativeState 同步位置应正确往返序列化"
            )

            return "分段全书同步切片 + 同步位置序列化 ok"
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
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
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

        // 验证自动换场信号解析（主观插曲不落入客观事实）、消息自动收起与 ReFoldBoundary 同步清理、以及 Few-Shot 对白防滚雪球。
        check("narrative.autoScenePruningAndDialogueBalance") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("auto-prune-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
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
            var ws = session.ensureNarrativeState()
            ws.reFoldBoundary = ReFoldBoundary(
                boundaryTurnIndex: 3,
                stride: 3,
                foldedStepNotes: [1: "[已折叠步骤 #1]"]
            )
            session.noteNarrativeStateUpdated(ws)

            let prunedCount = session.autoPruneMessagesBefore(
                messageID: "m_new",
                bridgeSummary: "[次日清晨] 旧场冲突已收尾。"
            )
            try expect(
                prunedCount == 2
                    && session.payload.messages[0].prunedSummary == "保留作者手写摘要"
                    && session.payload.messages[1].contextMode == .excluded
                    && session.payload.messages[2].contextMode == .summaryOnly
                    && session.payload.messages[2].prunedSummary == "[次日清晨] 旧场冲突已收尾。"
                    && session.payload.messages[3].contextMode == .normal
                    && (session.narrativeState?.reFoldBoundary.boundaryTurnIndex ?? -1) <= 1,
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

        // 验证实体短编号映射、反向别名回填、泛称/歧义保护、跨类不覆盖、孤儿防线、因果追加与候选去重解析。
        check("narrative.entityResolutionAndEventIntegrity") {
            let t0 = Date(timeIntervalSince1970: 1_796_200_000)
            let lin = EntityPage(
                id: "char_lin_real",
                kind: .character,
                name: "林昭",
                aliases: ["阿昭"],
                identity: "雾港旧书店掌柜",
                updatedAt: t0
            )
            let chenOld = EntityPage(
                id: "char_chen_real",
                kind: .character,
                name: "老陈",
                identity: "码头船夫",
                updatedAt: t0.addingTimeInterval(-10)
            )
            let loreSect = EntityPage(
                id: "lore_qingyun",
                kind: .lore,
                name: "青云宗",
                summary: "以剑入道",
                identity: "修真宗门",
                updatedAt: t0
            )
            let ongoingEvent = EpisodicEvent(
                id: "evt_dock_meeting",
                title: "雾港夜谈",
                arcTitle: "南疆线",
                scene: "老码头",
                participantEntityIDs: [lin.id],
                cause: "接到密信赶赴码头。",
                development: "两人在雨棚下碰头。",
                status: .ongoing,
                nodeID: "root",
                updatedAt: t0
            )

            // 1. Short-ID + NEW: 同响应不分裂与反向别名回填与泛称过滤与标点容错锚点
            let excerpt1 = "雨棚下，林昭把铜牌递给沈清秋，陈远山（老陈）在旁望风；旁边一个黑衣人冷眼看着。"
            let payload = DeltaExtractor.buildExtractionPayload(
                excerpt: excerpt1,
                leadingContext: "夜色沉沉，码头钟声刚歇。",
                knownEntities: [lin, chenOld, loreSect],
                activeThreads: [],
                activeEvents: [ongoingEvent]
            )
            let linShort = payload.mapping.entities.shortID(for: lin.id) ?? ""
            let evtShort = payload.mapping.events.shortID(for: ongoingEvent.id) ?? ""
            try expect(!linShort.isEmpty && !evtShort.isEmpty, "抽取载荷应为已知实体与事件生成短编号")

            let rawDelta1 = """
            {
              "new_entities": [
                {"name": "沈清秋", "kind": "character", "identity": "南疆暗探", "aliases": ["沈姑娘", "黑衣人"], "quote": "沈清秋"},
                {"name": "陈远山", "kind": "character", "identity": "老舵手", "aliases": ["老陈"], "quote": "陈远山"},
                {"name": "黑衣人", "kind": "character", "identity": "不明刺客", "quote": "黑衣人"}
              ],
              "facts": [
                {"entity_id": "\(linShort)", "attribute": "possession", "value": "已转交铜牌", "quote": "「林昭把铜牌递给沈清秋」"},
                {"entity_id": "NEW:沈清秋", "attribute": "possession", "value": "取得铜牌", "quote": "林昭把铜牌递给沈清秋"},
                {"entity_id": "ghost_unknown_id", "attribute": "location", "value": "虚空"}
              ],
              "beliefs": [
                {"character_id": "NEW:沈清秋", "topic": "铜牌交接", "believed_truth": "确认林昭可信", "knows_secret": true, "quote": "林昭把铜牌递给沈清秋"}
              ],
              "events": [
                {"id": "\(evtShort)", "title": "雾港夜谈", "participants": ["\(linShort)", "NEW:沈清秋"], "development": "林昭当面交出铜牌。", "outcome": "双方达成临时同盟。", "status": "resolved", "quote": "林昭把铜牌递给沈清秋"}
              ],
              "threads": []
            }
            """
            let parsed1 = try DeltaExtractor.parseDelta(
                from: rawDelta1,
                excerpt: excerpt1,
                nodeID: "n_sync_1",
                knownEntities: [lin, chenOld, loreSect],
                activeEvents: [ongoingEvent],
                idMapping: payload.mapping,
                now: t0.addingTimeInterval(30)
            )
            let shenCreated = parsed1.delta.entityPageUpserts.first { $0.name == "沈清秋" }
            let chenMerged = parsed1.delta.entityPageUpserts.first { $0.id == chenOld.id }
            try expect(shenCreated != nil, "应新建沈清秋实体")
            try expect(!(shenCreated?.aliases.contains("黑衣人") ?? true), "泛称黑衣人不得写入别名")
            try expect(chenMerged != nil, "反向别名老陈应命中已有实体 chenOld")
            try expect(chenMerged?.aliases.contains("陈远山") ?? false, "反向别名应回填陈远山")
            try expectEqual(parsed1.delta.entityPageUpserts.count, 2, "应只产生沈清秋与老陈两条 upsert")
            try expect(!parsed1.delta.entityPageUpserts.contains(where: { $0.name == "黑衣人" }), "泛称黑衣人不得建卡")
            try expectEqual(parsed1.delta.factEvents.count, 2, "幽灵实体事实应被过滤")
            try expect(parsed1.delta.factEvents.contains(where: { $0.entityID == lin.id && $0.value == "已转交铜牌" }), "带引号引用事实应放行")
            try expect(parsed1.delta.factEvents.contains(where: { $0.entityID == shenCreated?.id && $0.value == "取得铜牌" }), "NEW: 映射事实应落到沈清秋")
            try expectEqual(parsed1.delta.epistemicBeliefs.first?.characterID, shenCreated?.id, "认知应映射到沈清秋")
            try expectEqual(parsed1.delta.episodicEvents.first?.id, ongoingEvent.id, "事件应匹配已有 ID")
            try expectEqual(parsed1.delta.episodicEvents.first?.participantEntityIDs, [lin.id, shenCreated?.id ?? ""], "事件参与者应完成短编号与 NEW: 映射")

            // 2. 归约器孤儿防线与事件因果追加不覆盖
            var state = NarrativeSnapshot(
                atNodeID: "root",
                pathNodeIDs: ["root"],
                entityPages: [lin.id: lin, chenOld.id: chenOld, loreSect.id: loreSect],
                episodicEvents: [ongoingEvent.id: ongoingEvent]
            )
            StateReducer.apply(delta: parsed1.delta, nodeID: "n_sync_1", to: &state)
            StateReducer.apply(
                delta: PlotNodeDelta(
                    factEvents: [
                        WorldFactEvent(
                            entityID: "missing_entity_should_drop",
                            attribute: "location",
                            value: "幽灵客栈",
                            nodeID: "n_sync_1"
                        )
                    ],
                    epistemicBeliefs: [
                        EpistemicBelief(
                            characterID: "missing_char_should_drop",
                            topic: "秘密",
                            believedTruth: "不应入库",
                            knowsSecret: true,
                            updatedAtNodeID: "n_sync_1"
                        )
                    ]
                ),
                nodeID: "n_sync_2",
                to: &state
            )
            let updatedEvent = state.episodicEvents[ongoingEvent.id]
            try expect(
                state.entityPages["missing_entity_should_drop"] == nil
                    && state.entityPages["missing_char_should_drop"] == nil
                    && (updatedEvent?.cause.contains("接到密信赶赴码头") ?? false)
                    && (updatedEvent?.development.contains("两人在雨棚下碰头") ?? false)
                    && (updatedEvent?.development.contains("林昭当面交出铜牌") ?? false)
                    && updatedEvent?.outcome == "双方达成临时同盟。",
                "归约器必须拦截孤儿事实/认知防止新建幽灵卡，且事件进展应句级追加不覆盖旧因果"
            )

            // 3. 跨分类同名不覆盖与同分类共享别名歧义不盲选
            let entityPayload = EntityExtractor.buildExtractionPayload(
                manuscriptTail: "一行人走进青云宗山门。",
                existingPages: [loreSect]
            )
            let entityExtractRaw = """
            {"entities":[
              {"id":"","kind":"location","name":"青云宗","identity":"东域高山道观群","summary":"石阶九百级"}
            ]}
            """
            let parsedEntities = try EntityExtractor.parseEntities(
                from: entityExtractRaw,
                existingPages: [loreSect],
                idMapping: entityPayload.mapping
            )
            try expect(
                parsedEntities.added == 1
                    && parsedEntities.updated == 0
                    && parsedEntities.upserts.first?.kind == .location
                    && parsedEntities.upserts.first?.id != loreSect.id,
                "跨分类同名实体不得互相覆盖，应各自独立建档"
            )

            let ambA = EntityPage(id: "c_a", kind: .character, name: "张三", aliases: ["铁剑"])
            let ambB = EntityPage(id: "c_b", kind: .character, name: "李四", aliases: ["铁剑"])
            let lookup = EntityResolver.EntityLookupIndex(pages: [ambA, ambB])
            if case .ambiguous(let hits) = lookup.resolve(name: "铁剑", expectedKind: .character) {
                try expect(hits.count == 2, "多候选共享别名应返回 ambiguous 而不是盲选第一个")
            } else {
                try expect(false, "多候选共享别名必须触发歧义保护")
            }

            // 4. 同步切片前情重叠区与候选去重响应解析校验
            let seg1 = String(repeating: "第一段雨夜码头对峙。", count: 10)
            let seg2 = String(repeating: "第二段茶室密谈细节。", count: 10)
            let joinedBook = seg1 + "\n\n" + seg2
            let overlapChunks = ManuscriptSyncEngine.splitIntoSyncChunks(
                fullText: joinedBook,
                startUTF16: 0,
                targetChunkUTF16: 120,
                contextOverlapUTF16: 30
            )
            try expect(
                overlapChunks.count >= 2
                    && overlapChunks.map(\.text).joined() == joinedBook
                    && overlapChunks[0].leadingContext.isEmpty
                    && !overlapChunks[1].leadingContext.isEmpty
                    && seg1.contains(overlapChunks[1].leadingContext),
                "同步切片应保持 text 连续拼接且续段携带来自上段末尾的只读前情"
            )

            let dedupeRaw = """
            {"resolutions":[
              {"id":0,"duplicate_candidate_id":0,"merge_with_new_id":-1,"canonical_name":"","aliases":["小张"]},
              {"id":1,"duplicate_candidate_id":-1,"merge_with_new_id":-1,"canonical_name":"","aliases":[]}
            ]}
            """
            let dedupeSuggestions = EntityResolver.parseDedupeResponse(
                from: dedupeRaw,
                candidateIDs: ["new_0", "new_1"],
                existingIDs: ["exist_0"]
            )
            let invalidDedupe = EntityResolver.parseDedupeResponse(
                from: #"{"resolutions":[{"id":0,"duplicate_candidate_id":99,"merge_with_new_id":-1}]}"#,
                candidateIDs: ["new_0"],
                existingIDs: ["exist_0"]
            )
            try expect(
                dedupeSuggestions?.count == 1
                    && dedupeSuggestions?.first?.sourceID == "new_0"
                    && dedupeSuggestions?.first?.targetID == "exist_0"
                    && invalidDedupe == nil,
                "候选去重解析应校验索引边界并正确映射合法合并建议"
            )

            return "短号防分裂 + 反向别名 + 泛称/歧义/跨类隔离 + 因果追加 + 切片前情 ok"
        }

        // 验证两阶段全书同步抽取（阶段 1 档案+精确事实，阶段 2 剧情+认知+伏笔）及写作上下文人物摘要与顺时序事件视野。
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

        // 验证抽取防混淆核心不变量：错标 E1 拒合并与零别名污染、EV1 不覆写原标题、subjective_insert 阻断事件、
        // EntityMergeDirective 随 StoryGraph 重放一致、replaceEntityPages 严格保护 isLocked。
        check("narrative.extractionAntiConfusionAndMergeReplay") {
            let t0 = Date(timeIntervalSince1970: 1_750_000_000)
            let linYu = EntityPage(
                id: "char_lin_yu",
                kind: .character,
                name: "林清羽",
                aliases: ["清羽"],
                identity: "青云门大弟子",
                isLocked: true,
                updatedAt: t0
            )
            let linHan = EntityPage(
                id: "char_lin_han",
                kind: .character,
                name: "林清寒",
                aliases: [],
                identity: "青云门二弟子",
                updatedAt: t0
            )
            let mapping = EntityResolver.ExtractionIDMapping.build(entities: [linYu, linHan])
            let linYuShort = mapping.entities.shortID(for: linYu.id) ?? "E1"

            // 1. 模型把 E1（林清羽）误标成林清寒时，必须拒绝合并进林清羽且不得污染林清羽别名。
            let mislabeledRaw = """
            {"entities":[{"id":"\(linYuShort)","changed":true,"kind":"character","name":"林清寒","aliases":["师兄"],"identity":"独自守在山门外"}]}
            """
            let parsedEntities = try EntityExtractor.parseEntities(
                from: mislabeledRaw,
                existingPages: [linYu, linHan],
                idMapping: mapping,
                groundingText: "林清寒独自守在山门外。",
                now: t0.addingTimeInterval(10)
            )
            try expect(
                !parsedEntities.upserts.contains(where: { $0.id == linYu.id })
                    && parsedEntities.upserts.first?.id == linHan.id
                    && !(parsedEntities.upserts.first?.aliases.contains("师兄") ?? true),
                "错标短编号不得污染原角色，应按姓名回退至林清寒并过滤泛称别名"
            )

            // 2. 延续 EV1 时禁止覆写旧事件标题，且 subjective_insert 同时阻断 facts 与 events。
            let oldEvent = EpisodicEvent(
                id: "evt_inn_ambush",
                title: "客栈遇刺",
                participantEntityIDs: [linYu.id],
                status: .ongoing,
                firstSeenUTF16Offset: 100,
                nodeID: "root",
                updatedAt: t0
            )
            let evMapping = EntityResolver.ExtractionIDMapping.build(
                entities: [linYu, linHan],
                events: [oldEvent]
            )
            let evShort = evMapping.events.shortID(for: oldEvent.id) ?? "EV1"
            let eventRaw = """
            {"events":[{"id":"\(evShort)","title":"夜探藏书阁","participants":["\(linYuShort)"],"development":"林清羽追查刺客线索","status":"ongoing","quote":"林清羽追查刺客线索"}]}
            """
            let eventParsed = try DeltaExtractor.parsePlotDelta(
                from: eventRaw,
                excerpt: "林清羽追查刺客线索。",
                nodeID: "n_evt",
                knownEntities: [linYu, linHan],
                activeEvents: [oldEvent],
                idMapping: evMapping,
                now: t0.addingTimeInterval(20)
            )
            try expect(
                eventParsed.delta.episodicEvents.first?.id == oldEvent.id
                    && eventParsed.delta.episodicEvents.first?.title == "客栈遇刺",
                "延续已有事件不得覆写原事件标题"
            )

            let dreamRaw = """
            {"facts":[{"entity_id":"\(linYuShort)","attribute":"location","value":"梦中荒原","quote":"他梦见自己站在荒原上"}],"events":[{"title":"梦境遇袭","participants":["\(linYuShort)"],"development":"梦中被黑影追杀","status":"ongoing","quote":"他梦见自己站在荒原上"}],"scene_transition":{"shifted":true,"previous_layer":"subjective_insert","time_anchor":"子时","neutral_bridge":"回忆旧事"}}
            """
            let dreamParsed = try DeltaExtractor.parseDelta(
                from: dreamRaw,
                excerpt: "他梦见自己站在荒原上。",
                nodeID: "n_dream",
                knownEntities: [linYu, linHan],
                idMapping: evMapping,
                now: t0.addingTimeInterval(30)
            )
            try expect(
                dreamParsed.delta.factEvents.isEmpty && dreamParsed.delta.episodicEvents.isEmpty,
                "subjective_insert 必须同时阻断客观事实与当前主线事件写入"
            )

            // 3. EntityMergeDirective 随 StoryGraph 重放一致，且 replaceEntityPages 保护 isLocked。
            var ws = NarrativeState()
            let dup = EntityPage(id: "char_dup", kind: .character, name: "清寒师兄", identity: "守门弟子", updatedAt: t0)
            let setupDelta = PlotNodeDelta(
                entityPageUpserts: [linYu, linHan, dup],
                factEvents: [
                    WorldFactEvent(
                        id: "f_dup_loc",
                        entityID: dup.id,
                        attribute: "location",
                        value: "山门",
                        nodeID: "n_setup",
                        createdAt: t0
                    )
                ]
            )
            try ws.storyGraph.appendNode(PlotNode(id: "n_setup", parentID: ws.storyGraph.headNodeID, summary: "建档", delta: setupDelta))
            ws.applyLedgerDelta(setupDelta, sourceNodeID: "n_setup")

            let lockedAttempt = PlotNodeDelta(
                entityPageReplacements: [EntityPage(id: linYu.id, kind: .character, name: "林清羽", identity: "被篡改", isLocked: true, updatedAt: t0.addingTimeInterval(40))]
            )
            ws.applyLedgerDelta(lockedAttempt, sourceNodeID: "n_lock_test")
            try expect(
                ws.entityPages[linYu.id]?.identity == "青云门大弟子",
                "未授权的 replaceEntityPages 不得覆写 isLocked 档案"
            )

            let mergeDelta = PlotNodeDelta(
                entityMerges: [EntityMergeDirective(sourceID: dup.id, targetID: linHan.id, extraAliases: ["清寒"])]
            )
            try ws.storyGraph.appendNode(PlotNode(id: "n_merge", parentID: "n_setup", summary: "合并重复实体", delta: mergeDelta))
            ws.applyLedgerDelta(mergeDelta, sourceNodeID: "n_merge")
            let replayed = try ws.storyGraph.replay(to: "n_merge")
            try expect(
                replayed.entityPages[dup.id] == nil
                    && replayed.entityPages[linHan.id]?.aliases.contains("清寒") == true
                    && replayed.facts(for: linHan.id).contains(where: { $0.attribute == "location" && $0.value == "山门" }),
                "EntityMergeDirective 重放后应删除重复实体并迁移事实至目标实体"
            )

            return "实体防混淆 + 事件防覆写 + 主观插曲隔离 + 合并事件溯源 ok"
        }

    }
}
#endif
