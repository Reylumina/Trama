import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import Testing

@Suite("CoreNarrativeKit 提示词与三段式编排", .tags(.narrative, .context))
struct CoreNarrativeOrchestratorTests {

    @Test("Tier 0 静态前缀顺序固定且正确排除禁用项")
    func tierZeroBlockOrder() {
        let blocks = PromptComposer.tierZeroBlocks(
            globalPreset: "GLOBAL_PRESET_MARKER",
            skills: [
                Skill(id: "s1", name: "SKILL_MARKER", content: "skill body", enabled: true),
                Skill(id: "s_off", name: "OFF_SKILL", content: "disabled body", enabled: false),
            ],
            aiFlavorRules: "AI_FLAVOR_MARKER",
            universes: [
                UniverseEntry(id: "u1", title: "UNIVERSE_MARKER", body: "world body", enabled: true),
                UniverseEntry(id: "u_off", title: "OFF_UNIVERSE", body: "disabled world", enabled: false),
            ],
            imitationTemplate: "IMITATION_MARKER",
            alwaysOnLorePages: [
                EntityPage(id: "l1", kind: .lore, name: "LORE_MARKER", activationMode: .always, summary: "lore body")
            ]
        )
        let system = PromptComposer.systemPrompt(from: blocks)
        let markers = [
            "GLOBAL_PRESET_MARKER",
            "SKILL_MARKER",
            "AI_FLAVOR_MARKER",
            "UNIVERSE_MARKER",
            "IMITATION_MARKER",
            "LORE_MARKER",
        ]
        var cursor = system.startIndex
        for marker in markers {
            guard let range = system.range(of: marker, range: cursor..<system.endIndex) else {
                Issue.record("块顺序错：找不到 \(marker)")
                return
            }
            cursor = range.upperBound
        }
        #expect(!system.contains("OFF_SKILL"))
        #expect(!system.contains("OFF_UNIVERSE"))
    }

    @Test("统一叙事编排、Anchor 分块保留、语域门控与因果截断")
    func orchestratorAndBudget() throws {
        var ws = NarrativeState()
        ws.applyLedgerDelta(
            PlotNodeDelta(
                entityPageUpserts: [
                    EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "旧书店店主"),
                    EntityPage(id: "c_off", kind: .character, name: "远方配角", identity: "闲人"),
                ],
                factEvents: [
                    WorldFactEvent(
                        id: "f_loc",
                        entityID: "c_lin",
                        attribute: "location",
                        value: "客栈二楼",
                        nodeID: ws.storyGraph.headNodeID,
                        authority: .canonProseQuote
                    ),
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        threadID: "th_seal",
                        kind: .plant,
                        goal: "半枚印章",
                        activationCue: "揭开印章所属势力",
                        nodeID: ws.storyGraph.headNodeID
                    ),
                ]
            ),
            sourceNodeID: ws.storyGraph.headNodeID
        )
        let prepared = try WriterPromptBuilder.prepare(
            WriterPromptSnapshot(
                action: .send(instruction: "林昭推开窗观察街面"),
                manuscript: "夜色已深，林昭坐在客栈里。",
                messages: [],
                config: NarrativePromptConfig(),
                projectID: "book-state",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: false,
                bodyPromptTailCodePoints: 1_000,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 16_000,
                narrativeState: ws
            )
        )
        let systemText = prepared.messages.first(where: { $0.role == .system })?.content ?? ""
        let lastUser = prepared.messages.last?.content ?? ""
        #expect(!systemText.contains("半枚印章") && !systemText.contains("客栈二楼"))
        #expect(lastUser.contains("林昭推开窗观察街面") && lastUser.contains("客栈二楼"))

        var anchorIdx = AnchorIndex()
        let entities = [EntityPage(id: "c_lin", kind: .character, name: "林昭")]
        AnchorExtractor.appendPage("林昭推开了第一扇木门。", pageIndex: 0, baseUTF16Offset: 0, knownEntities: entities, to: &anchorIdx)
        AnchorExtractor.appendPage("林昭走上第二层石阶。", pageIndex: 0, baseUTF16Offset: 3_500, knownEntities: entities, to: &anchorIdx)
        #expect(anchorIdx.anchors.contains { $0.span.utf16Start < 100 })
        #expect(anchorIdx.anchors.contains { $0.span.utf16Start >= 3_500 })

        let combatSample = StyleCorpusSample(
            libraryID: "lib",
            libraryName: "节选",
            entryID: "s_combat",
            entryName: "[场景:动作｜节奏:快｜对白:低] 短句动作交锋与节奏压迫",
            category: "仿写样本",
            text: "刀光一闪。他侧身避开，反手扣住对方手腕。"
        )
        let dialogueSample = StyleCorpusSample(
            libraryID: "lib",
            libraryName: "节选",
            entryID: "s_dlg",
            entryName: "[场景:对白｜节奏:中｜对白:高] 人物对白试探与言外之意留白",
            category: "仿写样本",
            text: "“茶凉了。”他没有抬头。“凉了正好醒神。”"
        )
        let routed = StyleDistiller.styleReferenceBlock(
            from: [combatSample, dialogueSample],
            maxSamples: 1,
            instructionText: "写一段两人喝茶试探的克制对白",
            queryText: "茶盏轻响。"
        )
        #expect(routed.injectedEntryIDs == ["s_dlg"] && routed.block != nil)

        let mismatchFiltered = StyleDistiller.styleReferenceBlock(
            from: [dialogueSample],
            maxSamples: 1,
            instructionText: "写一段大雨荒原环境描写",
            queryText: "暴雨倾盆而下，他独自穿过荒原石阶，风声灌满长廊，远山灯火熄灭。"
        )
        #expect(mismatchFiltered.injectedEntryIDs.isEmpty && mismatchFiltered.block == nil)

        let pastChapter = "第一章：林昭在雾港城捡到一枚玄铁令牌。\n"
            + String(repeating: "街巷行人匆匆而过。\n", count: 25)
        let midCurrent = "第五章：林昭正准备前往客栈。"
        let futureSpoiler = "\n第十章未来剧透：其实玄铁令牌是南疆王族信物。"
        let fullBook = pastChapter + midCurrent + futureSpoiler
        let causalEnd = (pastChapter + midCurrent as NSString).length
        let recalledPast = ManuscriptIndex.recallHistoricalExcerpts(
            fullManuscript: fullBook,
            activeWindowText: midCurrent,
            queryTerms: ["林昭", "玄铁令牌", "南疆王族"],
            instructionText: "玄铁令牌是什么",
            causalLimit: causalEnd
        ).map(\.text).joined(separator: "\n")
        #expect(recalledPast.contains("雾港城") && !recalledPast.contains("南疆王族信物"))
    }

    @Test("预设冲突消解、尾部锚定、out-of-band 分流与改写预设注入")
    func presetPipeline() {
        let config = NarrativePromptConfig(
            globalPreset: "全局预设：保持冷峻现实主义。",
            skills: PromptLibrary.defaultSkills,
            corpusEnabled: false
        )
        let frozen = ContextOrchestrator.buildFrozenSystemPrefix(
            globalPreset: config.globalPreset,
            aiFlavorRules: "",
            skills: config.skills,
            universes: [],
            preservedStyle: StyleDistillation()
        )
        let customSkill = Skill(
            id: "custom_skill",
            name: "自定义技能",
            content: PromptLibrary.freeWritingAgentBase
        )
        let customFrozen = ContextOrchestrator.buildFrozenSystemPrefix(
            globalPreset: config.globalPreset,
            aiFlavorRules: "",
            skills: [customSkill],
            universes: [],
            preservedStyle: StyleDistillation()
        )
        #expect(!frozen.contains(PromptLibrary.freeWritingAgentBase))
        #expect(frozen.contains(PromptLibrary.freeWritingAgentBaseWithGlobalPreset))
        #expect(customFrozen.contains(PromptLibrary.freeWritingAgentBase))

        let workspace = NarrativeState()
        var tailConfig = NarrativePromptConfig(
            globalPreset: "保持冷峻。",
            reinforceStyleAtTail: true
        )
        let expectedAnchor = ContextOrchestrator.buildTailPresetReinforcement(
            globalPreset: tailConfig.globalPreset
        )
        #expect(!expectedAnchor.isEmpty && expectedAnchor.contains(tailConfig.globalPreset))

        let anchored = ContextOrchestrator.compose(
            workspace: workspace,
            manuscript: "夜雨敲窗，林昭坐在灯下。",
            history: [],
            userInstruction: "继续写他起身。",
            config: tailConfig,
            enabledUniverseEntryIDs: [],
            inputBudget: 16_000,
            enableTools: false
        )
        let anchoredTail = anchored.messages.filter { $0.role != .system }.map(\.content).joined(separator: "\n")
        #expect(anchoredTail.contains(expectedAnchor))
        #expect(anchored.ephemeralTailInstruction == nil)
        #expect(anchored.didInjectTailPresetAnchor)

        tailConfig.reinforceStyleAtTail = false
        let unanchored = ContextOrchestrator.compose(
            workspace: workspace,
            manuscript: "夜雨敲窗，林昭坐在灯下。",
            history: [],
            userInstruction: "继续写他起身。",
            config: tailConfig,
            enabledUniverseEntryIDs: [],
            inputBudget: 16_000,
            enableTools: false
        )
        let unanchoredTail = unanchored.messages.filter { $0.role != .system }.map(\.content).joined(separator: "\n")
        let tooLong = String(repeating: "长", count: ContextOrchestrator.maxTailPresetReinforcementChars + 1)
        #expect(!unanchoredTail.contains(expectedAnchor))
        #expect(unanchored.ephemeralTailInstruction == nil)
        #expect(!unanchored.didInjectTailPresetAnchor)
        #expect(ContextOrchestrator.buildTailPresetReinforcement(globalPreset: tooLong).isEmpty)

        tailConfig.reinforceStyleAtTail = true
        let outOfBand = ContextOrchestrator.compose(
            workspace: workspace,
            manuscript: "夜雨敲窗，林昭坐在灯下。",
            history: [],
            userInstruction: "继续写他起身。",
            config: tailConfig,
            enabledUniverseEntryIDs: [],
            inputBudget: 16_000,
            enableTools: false,
            useOutOfBandTailInstruction: true
        )
        let outOfBandTail = outOfBand.messages.filter { $0.role != .system }.map(\.content).joined(separator: "\n")
        #expect(!outOfBandTail.contains(expectedAnchor))
        #expect(outOfBand.ephemeralTailInstruction == expectedAnchor)
        #expect(outOfBand.didInjectTailPresetAnchor)

        let rewriteConfig = NarrativePromptConfig(
            globalPreset: "REWRITE_GLOBAL_PRESET",
            skills: PromptLibrary.defaultSkills + [
                Skill(id: "disabled_skill", name: "禁用技能", content: "DISABLED_SKILL", enabled: false)
            ]
        )
        let source = "前文林昭推门。林昭停步回头。后文夜雨未歇。"
        let target = "林昭停步回头。"
        let rewriteMessages = ContextOrchestrator.buildRewritePrompt(
            workspace: nil,
            manuscript: source,
            range: (source as NSString).range(of: target),
            selection: target,
            instruction: "改得更克制",
            config: rewriteConfig
        )
        let rewriteSystem = rewriteMessages.first(where: { $0.role == .system })?.content ?? ""
        #expect(rewriteSystem.contains("REWRITE_GLOBAL_PRESET"))
        #expect(rewriteSystem.contains(PromptLibrary.freeWritingAgentBaseWithGlobalPreset))
        #expect(!rewriteSystem.contains("DISABLED_SKILL"))
    }

    @Test("质心样本经过与其他范例相同的语域与抑对话门控")
    func centroidDialogueGate() {
        let dialogueCentroid = CorpusEntry(
            id: "centroid_dialogue",
            source: "样本",
            title: "高对白质心",
            text: "“你来了？”他问。“嗯。”她答。“坐吧。”",
            category: "仿写样本"
        )
        let workspace = NarrativeState(
            preservedStyle: StyleDistillation(
                centroidExemplar: dialogueCentroid,
                exemplars: []
            )
        )
        let config = NarrativePromptConfig(globalPreset: "", corpusEnabled: true)
        let suppressed = ContextOrchestrator.compose(
            workspace: workspace,
            manuscript: "雨夜长街无人，林昭独行。",
            history: [],
            userInstruction: "以叙述为主，减少对话，描写雨夜荒原。",
            config: config,
            enabledUniverseEntryIDs: [],
            inputBudget: 16_000,
            enableTools: false
        )
        let suppressedTail = suppressed.messages.filter { $0.role != .system }.map(\.content).joined(separator: "\n")
        #expect(!suppressedTail.contains("“你来了？”"))
    }

    @Test("认知 B1 覆写撤回、引号重置、基线防正反馈与尾部条件纠偏")
    func epistemicLifecycleAndDialoguePacingClosure() throws {
        let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "镖师")
        let oldBelief = EpistemicBelief(
            id: "b_iron_token",
            characterID: "c_lin",
            topic: "铁牌来历",
            believedTruth: "误以为只是寻常当物",
            knowsSecret: false,
            authority: .canonProseQuote,
            updatedAtNodeID: "n1"
        )
        let payload = DeltaExtractor.buildExtractionPayload(
            excerpt: "林昭翻看令牌背面暗纹，终于确认它竟是南疆王族失落的调兵符。",
            knownEntities: [lin],
            existingBeliefsByCharacter: ["c_lin": [oldBelief]],
            activeThreads: []
        )
        let promptText = payload.messages.map(\.content).joined(separator: "\n")
        #expect(promptText.contains("B1[铁牌来历]"))
        #expect(payload.mapping.beliefs.realID(for: "B1") == "b_iron_token")

        let updateJSON = #"{"beliefs":[{"belief_id":"B1","character_id":"E1","topic":"调兵符真相","believed_truth":"确认它竟是南疆王族失落的调兵符","knows_secret":true,"quote":"确认它竟是南疆王族失落的调兵符"}]}"#
        let parsedUpdate = try DeltaExtractor.parseDelta(
            from: updateJSON,
            excerpt: "林昭翻看令牌背面暗纹，终于确认它竟是南疆王族失落的调兵符。",
            nodeID: "n2",
            knownEntities: [lin],
            existingBeliefsByCharacter: ["c_lin": [oldBelief]],
            idMapping: payload.mapping
        )
        var state = StateReducer.emptyState(rootNodeID: "root")
        StateReducer.apply(
            delta: PlotNodeDelta(entityPageUpserts: [lin], epistemicBeliefs: [oldBelief]),
            nodeID: "n1",
            to: &state
        )
        StateReducer.apply(delta: parsedUpdate.delta, nodeID: "n2", to: &state)
        let afterUpdate = state.beliefs(for: "c_lin")
        #expect(afterUpdate.count == 1)
        #expect(afterUpdate[0].topic == "调兵符真相" && afterUpdate[0].knowsSecret)

        let activeBelief = afterUpdate[0]
        let retractPayload = DeltaExtractor.buildExtractionPayload(
            excerpt: "众人都已得知调兵符的来历，再无隐瞒。",
            knownEntities: [lin],
            existingBeliefsByCharacter: ["c_lin": [activeBelief]],
            activeThreads: []
        )
        let parsedRetract = try DeltaExtractor.parseDelta(
            from: #"{"negated_belief_ids":["B1"]}"#,
            excerpt: "众人都已得知调兵符的来历，再无隐瞒。",
            nodeID: "n3",
            knownEntities: [lin],
            existingBeliefsByCharacter: ["c_lin": [activeBelief]],
            idMapping: retractPayload.mapping
        )
        StateReducer.apply(delta: parsedRetract.delta, nodeID: "n3", to: &state)
        #expect(state.beliefs(for: "c_lin").isEmpty)

        let unclosedQuoteText = "“前段漏了右引号\n" + String(repeating: "雨声敲打青瓦，庭院里一片安静。", count: 10)
        #expect(StyleDistiller.analyzeFingerprint(unclosedQuoteText).dialogueRatio < 0.25)

        let dialogueHeavyTail = """
        “你确定要今晚动手？”他问，“风声已经传到南城了。”
        “不错，再拖就来不及了。”她回道，“天一亮他们就会转移暗账。”
        “可城门已经落锁，你怎么出去？”他追问，“守军今晚加了双岗。”
        “东角水闸的铁栅早锈断了，我前夜探过。”她低声说，“潮退就能钻过去。”
        “那里面的人呢？他们肯配合吗？”他皱眉，“赵二一向怕事。”
        “我已经递过话了，三更一到就会熄灯。”她盯着他，“你只管按时接应。”
        """
        let highDialogueSample = StyleCorpusSample(
            libraryID: "l",
            libraryName: "样",
            entryID: "e_high",
            entryName: "[场景:描写｜节奏:中｜对白:中] 密集对话样本",
            category: "仿写样本",
            text: dialogueHeavyTail
        )
        let filteredRef = StyleDistiller.styleReferenceBlock(
            from: [highDialogueSample],
            maxSamples: 1,
            instructionText: "继续推进剧情",
            queryText: dialogueHeavyTail,
            baselineDialogueRatio: 0.20
        )
        #expect(filteredRef.block == nil)

        let ws = NarrativeState(
            preservedStyle: StyleDistillation(styleTemplate: "叙述克制。", baselineDialogueRatio: 0.22)
        )
        let config = NarrativePromptConfig()
        let overloadedPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: dialogueHeavyTail,
            history: [],
            userInstruction: "写他们离开院子去东角水闸",
            config: config,
            enabledUniverseEntryIDs: [],
            tailTier: .standard,
            inputBudget: 24_000,
            enableTools: false
        )
        let explicitDialoguePrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: dialogueHeavyTail,
            history: [],
            userInstruction: "继续写两人的对话交锋",
            config: config,
            enabledUniverseEntryIDs: [],
            tailTier: .standard,
            inputBudget: 24_000,
            enableTools: false
        )
        let normalProse = String(repeating: "夜风掠过瓦檐，林昭提着灯笼沿石阶缓步下行，靴底沾满湿泥。", count: 8)
        let normalPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: normalProse,
            history: [],
            userInstruction: "写他走到水闸前",
            config: config,
            enabledUniverseEntryIDs: [],
            tailTier: .standard,
            inputBudget: 24_000,
            enableTools: false
        )
        let overloadedTail = overloadedPrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
        let explicitTail = explicitDialoguePrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
        let normalTail = normalPrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
        #expect(overloadedPrompt.frozenSystemPrefix == normalPrompt.frozenSystemPrefix)
        #expect(overloadedTail.contains("【本轮节奏调整】"))
        #expect(!explicitTail.contains("【本轮节奏调整】"))
        #expect(!normalTail.contains("【本轮节奏调整】"))
    }

    @Test("默认单轮直出 BM25F 预检与显式开启只读工具开关")
    func singleTurnPrefetchAndToolsToggle() throws {
        let domain: Set<String> = ["玄铁印", "幽篁谷"]
        var idx = ManuscriptIndex.IncrementalBM25Index()
        let p0 = "林昭在茶楼喝茶听雨。林昭起身整理袖口。林昭走出长街。\n"
        let p1 = "林昭在幽篁谷石碑下埋藏了玄铁印，约定秋分启封。\n"
        let p2 = "林昭回到客栈点了一盏灯。林昭翻开账册。林昭关上木窗。\n"
        idx.updatePage(index: 0, text: p0, utf16Start: 0, domainTerms: domain)
        let len0 = (p0 as NSString).length
        idx.updatePage(index: 1, text: p1, utf16Start: len0, domainTerms: domain)
        let len1 = (p1 as NSString).length
        idx.updatePage(index: 2, text: p2, utf16Start: len0 + len1, domainTerms: domain)

        let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "镖师")
        let offStageSmith = EntityPage(
            id: "c_smith",
            kind: .character,
            name: "沈青锋",
            aliases: ["铸剑老沈"],
            summary: "三十年前亲手锻造玄铁印，左掌留有火伤。",
            identity: "退隐铁匠"
        )
        let oldEvent = EpisodicEvent(
            id: "evt_forge",
            title: "幽篁谷封印之约",
            arcTitle: "北境旧案",
            scene: "幽篁谷",
            participantEntityIDs: ["c_smith", "c_lin"],
            cause: "沈青锋铸成玄铁印后遭追杀",
            development: "连夜托付给林昭师父",
            outcome: "藏于石碑暗格",
            nodeID: "root"
        )
        let initDelta = PlotNodeDelta(entityPageUpserts: [lin, offStageSmith], episodicEvents: [oldEvent])
        var ws = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: "root", initialDelta: initDelta))
        try ws.synchronizeMaterializedHead()

        let defaultConfig = NarrativePromptConfig(
            enableWriterReadOnlyTools: false,
            providerSupportsTools: true
        )
        let singleTurn = try WriterPromptBuilder.prepare(
            WriterPromptSnapshot(
                action: .send(instruction: "林昭暗中打听当年锻造玄铁印的铁匠沈青锋与封印之约"),
                manuscript: p0 + p1 + p2,
                messages: [],
                config: defaultConfig,
                projectID: "p-bm25f",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: false,
                bodyPromptTailCodePoints: 30,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 16_000,
                narrativeState: ws,
                bm25Index: idx
            )
        )
        let mergedSingle = singleTurn.messages.map(\.content).joined(separator: "\n")
        #expect(singleTurn.tools.isEmpty)
        #expect(mergedSingle.contains("沈青锋"))
        #expect(mergedSingle.contains("幽篁谷封印之约"))

        let toolsConfig = NarrativePromptConfig(
            enableWriterReadOnlyTools: true,
            providerSupportsTools: true
        )
        let withTools = try WriterPromptBuilder.prepare(
            WriterPromptSnapshot(
                action: .send(instruction: "林昭继续前行"),
                manuscript: p0 + p1 + p2,
                messages: [],
                config: toolsConfig,
                projectID: "p-bm25f-tools",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: false,
                bodyPromptTailCodePoints: 30,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 16_000,
                narrativeState: ws,
                bm25Index: idx
            )
        )
        #expect(!withTools.tools.isEmpty)
    }

    @Test("多轮冻结系统前缀字节恒定、蒸馏分流与在场实体裁剪")
    func cacheFirstPrefixInvariance() {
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
        let config = NarrativePromptConfig(
            globalPreset: "保持悬疑氛围。",
            skills: PromptLibrary.defaultSkills,
            corpusEnabled: true
        )
        let turn1 = ContextOrchestrator.compose(
            workspace: workspace,
            manuscript: "第一章\n林昭擦亮油灯，听见石阶外传来脚步声。",
            history: [],
            userInstruction: "写林昭在门口迎接来人",
            config: config,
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
            config: config,
            enabledUniverseEntryIDs: [],
            tailTier: .short,
            inputBudget: 16_000,
            enableTools: true
        )
        #expect(turn1.frozenSystemPrefix == turn2.frozenSystemPrefix)
        #expect(turn1.frozenSystemPrefix.contains("短句推进，零多余修辞"))
        #expect(!turn1.frozenSystemPrefix.contains("雨点砸在瓦面上"))
        let turn1Tail = turn1.messages.dropFirst().map(\.content).joined(separator: "\n")
        let turn2Tail = turn2.messages.dropFirst().map(\.content).joined(separator: "\n")
        #expect(turn1Tail.contains("雨点砸在瓦面上"))
        #expect(turn2Tail.contains("林昭") && turn2Tail.contains("沈默") && turn2Tail.contains("那就添炭"))
        #expect(!turn2Tail.contains("参考") && !turn2Tail.contains("极北雪原"))
        #expect(turn2.onStageEntityIDs == Set(["c_lin", "c_shen"]))
    }

    @Test("只读回查工具因果截断与无工具网关自动降级本地 BM25")
    func readOnlyToolsAndFallback() throws {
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
        #expect(grepOut.output.contains("三道云纹") && !grepOut.output.contains("沉银信物"))

        let entityOut = NarrativeReadTools.execute(
            call: LLMToolCall(
                id: "r1",
                functionName: NarrativeReadTools.readEntityPageName,
                arguments: #"{"entity_id":"顾山长","section":"行为底线"}"#
            ),
            context: toolCtx
        )
        #expect(entityOut.output.contains("永不踏入皇城") && entityOut.output.contains("顾山长"))

        var delta = PlotNodeDelta(entityPageUpserts: [offStageEntity])
        delta.factEvents = Array(state.activeFacts.values)
        var workspace = NarrativeState(
            storyGraph: StoryGraph.makeInitial(rootID: "root", initialDelta: delta),
            anchorIndex: AnchorExtractor.rebuildIndex(fromPages: [page0], knownEntities: [offStageEntity])
        )
        try workspace.synchronizeMaterializedHead()

        let openCodeProvider = ProviderSetting(kind: .openAICompatible, model: "go-test", preset: .openCodeGo)
        let fallbackConfig = NarrativePromptConfig(
            providerSupportsTools: NarrativeReadTools.supportsNativeTools(provider: openCodeProvider)
        )
        let preparedFallback = try WriterPromptBuilder.prepare(
            WriterPromptSnapshot(
                action: .send(instruction: "林昭回忆栈桥下黑漆铁锚的云纹"),
                manuscript: fullBody,
                messages: [],
                config: fallbackConfig,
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
        #expect(preparedFallback.tools.isEmpty)
        #expect(preparedFallback.sourceIds.contains("narrative:fallback-bm25"))
        #expect(mergedFallbackText.contains("三道云纹"))
        #expect(!mergedFallbackText.contains("沉银信物"))
    }

    @Test("分支剧情推演提示词、严格 JSON 解析与空数组拒绝")
    func storyChoicePlanning() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_600_000)
        let state = NarrativeSnapshot(
            atNodeID: "n1",
            entityPages: ["c_lin": EntityPage(id: "c_lin", kind: .character, name: "林昭")],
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
        #expect(StoryChoicePlanner.recommendedTemperature == 0.75)
        #expect(promptText.contains("交出半封密信"))

        let rawResponse = """
        ```json
        {"choices":[
          {"title":"截停城门守卒","direction":"林昭抢先踏前两步逼问来使身份","tension_hook":"可能提前惊动暗哨","involved_entity_ids":["c_lin"]},
          {"title":"交信换取筹码","direction":"亮出半封密信试探对方反应","tension_hook":"兑现伏笔但暴露行踪","involved_entity_ids":["c_lin"]}
        ]}
        ```
        """
        let choices = try StoryChoicePlanner.parseChoices(from: rawResponse, limit: 3)
        #expect(choices.count == 2)
        #expect(choices[0].title == "截停城门守卒")
        #expect(choices[1].involvedEntityIDs == ["c_lin"])

        var invalidRejected = false
        do {
            _ = try StoryChoicePlanner.parseChoices(from: #"{"choices":[]}"#)
        } catch StructuredOutputParseError.invalidStructure {
            invalidRejected = true
        }
        #expect(invalidRejected)
    }

    @Test("写作台提示词装配、续写片段去重、超预算裁剪与蒸馏参考块")
    func writerPromptAssembly() throws {
        let config = NarrativePromptConfig(globalPreset: "全局预设")
        let manuscript = "开头标记" + String(repeating: "甲", count: 6_000) + "末尾片段"
        var snapshot = WriterPromptSnapshot(
            action: .send(instruction: "写到雨停"),
            manuscript: manuscript,
            messages: [
                ChatMessage(role: .user, content: "上一轮"),
                ChatMessage(role: .assistant, content: "上一段回复"),
            ],
            config: config,
            projectID: "writer-check",
            enabledUniverseEntryIDs: [],
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            explicitBodyRange: .full,
            inputBudget: 100_000
        )
        let prepared = try WriterPromptBuilder.prepare(snapshot)
        #expect(!prepared.messages.isEmpty)
        #expect(prepared.messages.first?.role == .system)
        #expect(prepared.messages.last?.role == .user)
        #expect(prepared.messages.last?.content.contains("写到雨停") == true)
        #expect(prepared.sourceIds.contains("narrative:frozen-prefix"))
        let joinedMessages = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(joinedMessages.contains("末尾片段"))
        #expect(!joinedMessages.contains("开头标记"))

        snapshot.action = .continueWriting
        let continuation = try WriterPromptBuilder.prepare(snapshot)
        let assistantMatches = continuation.messages.filter {
            $0.role == .assistant && $0.content.hasSuffix("上一段回复")
        }
        #expect(assistantMatches.count == 1)

        var tightSnapshot = snapshot
        tightSnapshot.action = .send(instruction: "继续写")
        tightSnapshot.manuscript = "第一章 正文锚点"
        tightSnapshot.messages = (0..<12).flatMap { idx in
            [
                ChatMessage(role: .user, content: String(repeating: "旧指令\(idx) ", count: 40)),
                ChatMessage(role: .assistant, content: String(repeating: "旧回复\(idx) ", count: 40)),
            ]
        }
        tightSnapshot.inputBudget = 600
        let tightPrepared = try WriterPromptBuilder.prepare(tightSnapshot)
        #expect(tightPrepared.messages.contains { $0.role == .user && $0.content.contains("第一章 正文锚点") })
        #expect(tightPrepared.omittedHistoryMessages > 0)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://api.kimi.com/coding/v1") == .custom)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://api.moonshot.cn/v1") == .kimi)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://open.bigmodel.cn/api/paas/v4") == .zai)

        let sampleProse = String(repeating: "风过长街。他按住刀柄，没有回头。“进来。”门后有人低声道。\n", count: 15)
        let fp = StyleDistiller.analyzeFingerprint(sampleProse)
        let exemplars = StyleDistiller.selectExemplarPassages(from: sampleProse)
        let shortSingleSentence = StyleDistiller.selectExemplarPassages(from: "他推开门，看见走廊尽头站着一个人。")
        let parsedReg = StyleDistiller.parseRegister(from: "[场景:动作｜节奏:快｜对白:低] 短句交锋推进节奏")
        let styleRef = StyleDistiller.styleReferenceBlock(
            from: [
                StyleCorpusSample(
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
        #expect(fp.averageSentenceLength > 0 && fp.dialogueRatio > 0)
        #expect(!exemplars.isEmpty && shortSingleSentence.isEmpty)
        #expect(parsedReg.sceneType == "动作" && parsedReg.tempo == "快" && parsedReg.dialogueDensity == "低")
        #expect(parsedReg.technique == "短句交锋推进节奏")
        #expect(styleRef.block?.body.contains("<style_reference_only") == true)
        #expect(styleRef.block?.body.contains("雨夜长街对峙短句控制") == true)
        #expect(styleRef.injectedEntryIDs == ["e1"])
    }
}
