#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeCacheAndToolsChecks() {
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

        // 验证未采纳草稿与候选变体隔离、采纳提交保留同页锚点与文风体检、撤销与重做同步回滚头节点。
        check("narrative.commitOnSelectAndBranchRollback") {
            try SelfCheckRunner.withTempDirectory("commit") { root in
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
                _ = try session.narrative.commitDelta(
                    PlotNodeDelta(entityPageUpserts: [linEntity]),
                    summary: "初始化人物"
                )
                var seeded = session.narrative.ensureState()
                AnchorExtractor.appendPage(
                    initialPage0,
                    pageIndex: 0,
                    baseUTF16Offset: 0,
                    knownEntities: [linEntity],
                    to: &seeded.anchorIndex
                )
                session.narrative.noteUpdated(seeded, persistSynchronously: true)
                let baseline = session.narrative.ensureState()
                let baselineNodeCount = baseline.storyGraph.nodes.count
                let baselineHead = baseline.storyGraph.headNodeID

                try expect(
                    session.narrative.state?.storyGraph.nodes.count == baselineNodeCount
                        && session.narrative.state?.storyGraph.headNodeID == baselineHead,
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

                let committedWS = session.narrative.state
                let anchorEntities = committedWS?.anchorIndex.anchors.compactMap(\.canonicalEntityID) ?? []
                try expectEqual(committedWS?.storyGraph.nodes.count, baselineNodeCount + 1, "采纳提交后应追加剧情节点")
                try expectEqual(committedWS?.storyGraph.headNodeID, commitReceipt.committedNodeID, "headNodeID 应指向新提交节点")
                try expect(anchorEntities.count >= 2, "应保留同页既有机械锚点并追加新锚点 (actual=\(anchorEntities.count))")
                try expect(session.narrative.latestStyleLint?.flaggedSpans.isEmpty == false, "应记录旁白文风体检结果")

                if case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: project.id) {
                    try expect(
                        reloaded.storyGraph.headNodeID == commitReceipt.committedNodeID,
                        "采纳提交后应同步持久化叙事状态"
                    )
                } else {
                    try expect(false, "采纳后磁盘应可读取最新叙事状态")
                }

                _ = session.undoLastBodyAppend()
                CommitCoordinator.undoCommit(commitReceipt, session: session)
                try expect(
                    session.narrative.state?.storyGraph.headNodeID == baselineHead
                        && session.narrative.state?.storyGraph.nodes.count == baselineNodeCount
                        && session.narrative.state?.storyGraph.nodes[commitReceipt.committedNodeID] == nil
                        && session.manuscript == initialPage0,
                    "撤销采纳提交后必须从剧情线修剪对应节拍并无损回退进度与正文"
                )

                let redoReceipt = session.insertIntoManuscript(appendReceipt.text, at: appendReceipt.location)
                CommitCoordinator.redoCommit(commitReceipt, session: session)
                try expect(
                    redoReceipt.location == appendReceipt.location
                        && session.narrative.state?.storyGraph.headNodeID == commitReceipt.committedNodeID
                        && session.narrative.state?.storyGraph.nodes.count == baselineNodeCount + 1,
                    "重做提交后应恢复对应剧情节拍与分支进度"
                )
                return "采纳保护 + 同页锚点保留 + 撤销重做 ok"
            }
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
            } catch StructuredOutputParseError.invalidStructure {
                invalidRejected = true
            }
            try expect(invalidRejected, "空分支数组必须抛出 invalidStructure 错误")
            return "分支推演提示词 + 解析/拒绝 ok"
        }

    }
}
#endif
