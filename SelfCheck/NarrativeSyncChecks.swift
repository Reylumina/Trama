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
        SelfCheckRunner.check("narrative.readerCorpusAndReset") {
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
                    config: disabledSettings.narrativePromptConfig,
                    enabledUniverseEntryIDs: [],
                    inputBudget: 16_000,
                    enableTools: false
                )
                let joinedNoCorpus = withoutCorpus.messages.map(\.content).joined(separator: "\n")
                try SelfCheckRunner.expect(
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
                    config: enabledSettings.narrativePromptConfig,
                    enabledUniverseEntryIDs: [],
                    inputBudget: 16_000,
                    enableTools: false
                )
                let mergedTail = mergedPrompt.messages
                    .filter { $0.role != .system }
                    .map(\.content)
                    .joined(separator: "\n")
                let sharedOccurrences = mergedTail.components(separatedBy: sharedEntry.text).count - 1
                try SelfCheckRunner.expect(
                    sharedOccurrences == 1
                        && !mergedTail.contains("停用库示例不得注入。"),
                    "开启 corpusEnabled 时应合并启用的全局语料并按标题正文去重"
                )

                var wsBeforeReplace = session.narrative.ensureState()
                wsBeforeReplace.syncedManuscriptUTF16Offset = 128
                session.narrative.noteUpdated(wsBeforeReplace)

                session.replaceManuscript("全新导入的正文。")
                let resetWS = session.narrative.ensureState()
                try SelfCheckRunner.expect(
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
                try SelfCheckRunner.expect(
                    readOnlySession.manuscript == "受损前的旧正文。"
                        && UserDefaults.standard.integer(forKey: readOnlyPosKey) == 96,
                    "只读保护会话应拒绝 replaceManuscript，不得覆盖正文或清除阅读定位"
                )

                return "语料开关隔离 + 导入正文重置锚点与阅读键 ok"
            }
        }

        // 验证非 BMP 代理对真实页起点切片无偏移漂移。
        SelfCheckRunner.check("narrative.readerOffsetAlignment") {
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
            try SelfCheckRunner.expectEqual(crossSlice, "己庚第一页子", "不等长分页应按 pageStartOffsets 精确定位跨页切片")
            return "不等长页起点定位 ok"
        }

        // 验证分段同步切片（断点续切、前情重叠、按段落切分不丢字、到达末尾返回空）。
        SelfCheckRunner.check("narrative.watermarkChunkSync") {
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
            try SelfCheckRunner.expect(
                allChunks.count >= 2 && rejoined == fullText,
                "分段切片应保留连续边界并完整拼回全文（chunks=\(allChunks.count)）"
            )
            try SelfCheckRunner.expect(allChunks[0].leadingContext.isEmpty, "首段不应携带前情")
            try SelfCheckRunner.expect(!allChunks[1].leadingContext.isEmpty, "续段应携带上段末尾的只读前情")
            try SelfCheckRunner.expect(allChunks[0].text.contains(allChunks[1].leadingContext), "续段前情应来自上段正文")

            let resumeStart = allChunks[0].utf16End
            let resumedChunks = NarrativeSyncPipeline.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: resumeStart,
                targetChunkUTF16: 120
            )
            try SelfCheckRunner.expect(
                resumedChunks.first?.utf16Start == resumeStart
                    && resumedChunks.map(\.text).joined() == nsFull.substring(from: resumeStart),
                "断点续切应精确衔接未同步尾部"
            )

            let emptyAtTail = NarrativeSyncPipeline.splitIntoSyncChunks(
                fullText: fullText,
                startUTF16: nsFull.length,
                targetChunkUTF16: 120
            )
            try SelfCheckRunner.expect(emptyAtTail.isEmpty, "同步位置到达末尾时不应再生成切片")

            return "分段全书同步切片 + 前情重叠 ok"
        }

        // 验证自动换场信号、消息收起与折叠边界清理、Few-Shot 对白上限。
        SelfCheckRunner.check("narrative.autoScenePruningAndDialogueBalance") {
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
                try SelfCheckRunner.expect(
                    parsed.sceneTransition?.shouldAutoPrune == true
                        && parsed.sceneTransition?.previousLayer == .subjectiveInsert
                        && parsed.delta.factEvents.isEmpty
                        && (parsed.sceneTransition?.formattedBridge.contains("抵达港口未满半日") == true),
                    "主观插曲不应写入客观 factEvents，且应保留时间锚点与桥接摘要"
                )

                try SelfCheckRunner.expect(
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
                try SelfCheckRunner.expect(
                    prunedCount == 2
                        && session.conversation.messages[0].prunedSummary == "保留作者手写摘要"
                        && session.conversation.messages[1].contextMode == .excluded
                        && session.conversation.messages[2].contextMode == .summaryOnly
                        && session.conversation.messages[2].prunedSummary == "[次日清晨] 旧场冲突已收尾。"
                        && session.conversation.messages[3].contextMode == .normal
                        && (session.narrative.state?.reFoldBoundary.boundaryTurnIndex ?? -1) <= 1,
                    "自动收起前场气泡应保留手工摘要与新场消息，并同步收敛 ReFoldBoundary"
                )

                let heavyDialogue = StyleCorpusSample(
                    libraryID: "lib",
                    libraryName: "样章",
                    entryID: "e_dlg",
                    entryName: "雨夜茶室交谈",
                    category: "仿写样本",
                    text: "“你来了。”“我一直都在。”“茶凉了。”“再续一壶就是。”“外头还在下雨吗？”“下了整夜。”"
                )
                let proseSample = StyleCorpusSample(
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
                try SelfCheckRunner.expect(
                    suppressedRef.injectedEntryIDs == ["e_prose"],
                    "Few-Shot 样本筛选应抑制高对白正反馈并响应减少对话要求"
                )

                return "自动换场剪枝 + 主观隔离 + Few-Shot 对白均衡 ok"
            }
        }

    }
}
#endif
