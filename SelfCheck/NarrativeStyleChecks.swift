import CoreLLMKit
import CoreNarrativeKit
#if DEBUG
import CoreModelKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeStyleAndRetrievalChecks() {
        check("narrative.epistemicLifecycleAndDialoguePacingClosure") {
            let lin = EntityPage(
                id: "c_lin",
                kind: .character,
                name: "林昭",
                identity: "镖师"
            )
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
            try expect(
                promptText.contains("B1[铁牌来历]") && payload.mapping.beliefs.realID(for: "B1") == "b_iron_token",
                "增量抽取应向模型注入活跃认知与 B1 短编号"
            )

            // 1) 通过 B1 原位覆写且更换 topic 措辞：应移除旧槽位，不留双份残影。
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
            try expect(
                afterUpdate.count == 1
                    && afterUpdate[0].topic == "调兵符真相"
                    && afterUpdate[0].knowsSecret
                    && state.beliefHistory.count == 2,
                "按 B1 更新认知即使 topic 改写也应原位覆写，不留旧盲区残影"
            )

            // 2) 通过 negated_belief_ids 撤回已公开常识：活跃表清空。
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
            try expect(
                state.beliefs(for: "c_lin").isEmpty,
                "negated_belief_ids 撤回后应从活跃认知表移出"
            )

            // 3) analyzeFingerprint 逐段重置引号，防止未闭合引号污染后续段落。
            let unclosedQuoteText = "“前段漏了右引号\n" + String(repeating: "雨声敲打青瓦，庭院里一片安静。", count: 10)
            let fpUnclosed = StyleDistiller.analyzeFingerprint(unclosedQuoteText)
            try expect(
                fpUnclosed.dialogueRatio < 0.25,
                "单段未闭合引号不应污染后续纯叙述段落的对白占比"
            )

            // 4) 高对白尾段：条件触发尾部节律纠偏且不动 Tier 0；显式对话指令与正常叙述均不注入纠偏。
            let dialogueHeavyTail = """
            “你确定要今晚动手？”他问，“风声已经传到南城了。”
            “不错，再拖就来不及了。”她回道，“天一亮他们就会转移暗账。”
            “可城门已经落锁，你怎么出去？”他追问，“守军今晚加了双岗。”
            “东角水闸的铁栅早锈断了，我前夜探过。”她低声说，“潮退就能钻过去。”
            “那里面的人呢？他们肯配合吗？”他皱眉，“赵二一向怕事。”
            “我已经递过话了，三更一到就会熄灯。”她盯着他，“你只管按时接应。”
            """
            let highDialogueSample = PromptAssembly.Corpus(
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
            try expect(
                filteredRef.block == nil,
                "尾段对白飙升时，范例筛选应锚定全书基线过滤高对白样本，不形成正反馈"
            )

            let ws = NarrativeState(
                preservedStyle: StyleDistillation(
                    styleTemplate: "叙述克制。",
                    baselineDialogueRatio: 0.22
                )
            )
            let settings = AppSettings()
            let overloadedPrompt = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: dialogueHeavyTail,
                history: [],
                userInstruction: "写他们离开院子去东角水闸",
                settings: settings,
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
                settings: settings,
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
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailTier: .standard,
                inputBudget: 24_000,
                enableTools: false
            )
            let overloadedTail = overloadedPrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
            let explicitTail = explicitDialoguePrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
            let normalTail = normalPrompt.messages.dropFirst().map(\.content).joined(separator: "\n")

            try expect(
                overloadedPrompt.frozenSystemPrefix == normalPrompt.frozenSystemPrefix
                    && overloadedTail.contains("【本轮节奏调整】")
                    && !explicitTail.contains("【本轮节奏调整】")
                    && !normalTail.contains("【本轮节奏调整】"),
                "尾部节奏调整应仅在对白过载且非显式对话指令时触发，且不破坏 Tier 0 缓存前缀"
            )
            return "认知 B1 覆写撤回 + 引号重置 + 基线防正反馈 + 尾部条件纠偏 ok"
        }

        // 验证样章抽取：第 0 位为全书指纹质心（避开异常首块），其余槽位覆盖多语域且互不重复。
        check("narrative.exemplarCentroidAndRegisterDiversity") {
            let outlierOpening = "【异常引子】" + String(
                repeating: "“你确定？”“确定。”“什么时候走？”“现在。”“钥匙带了吗？”“带了。”",
                count: 14
            )
            let descriptiveBlock = String(
                repeating: "深秋的雨丝斜斜掠过青石板街面，檐角铜铃在湿冷的风里微微晃动，远处茶楼的灯笼映出昏黄光晕。",
                count: 12
            )
            let fastActionBlock = String(
                repeating: "刀光一闪。他侧身避开。靴底打滑。肩头撞上石柱。冷汗渗出。门栓断了。",
                count: 16
            )
            let balancedBlock = String(
                repeating: "林昭收起折扇，抬眼望向窗外渐暗的天色。“今夜水闸会提前落锁。”他低声补了一句，指节轻叩桌面。",
                count: 12
            )
            let reflectiveLongBlock = String(
                repeating: "沿着运河堤岸缓慢前行的这段路程总能让他记起多年前那个同样起雾的清晨，彼时码头上尚未竖起新的石碑，渡船在灰白水面上来回摆渡，岸边柳枝垂落水中带起细碎涟漪，仿佛整座城池的时间都在潮气里停滞了一瞬。",
                count: 6
            )
            let manuscript = [
                outlierOpening,
                balancedBlock,
                descriptiveBlock,
                balancedBlock,
                fastActionBlock,
                balancedBlock,
                reflectiveLongBlock,
                balancedBlock,
                descriptiveBlock,
                balancedBlock,
            ].joined(separator: "\n\n")

            let exemplars = StyleDistiller.selectExemplarPassages(from: manuscript, maxCount: 5)
            let fingerprints = exemplars.map { StyleDistiller.analyzeFingerprint($0) }
            let uniqueCount = Set(exemplars).count
            let hasLowDialogue = fingerprints.contains { $0.dialogueRatio <= 0.15 }
            let hasFastShort = fingerprints.contains { $0.shortSentenceRatio >= 0.60 }
            let hasBalancedDialogue = fingerprints.contains { $0.dialogueRatio >= 0.15 && $0.dialogueRatio <= 0.55 }

            try expect(
                exemplars.count == 5
                    && uniqueCount == 5
                    && !exemplars[0].contains("【异常引子】")
                    && hasLowDialogue
                    && hasFastShort
                    && hasBalancedDialogue,
                "样章抽取应以真质心置首、避开异常高对白首块，并覆盖低对白描写、快节奏短句与平衡穿插语域"
            )
            return "样章质心置首与多语域槽位覆盖 ok"
        }

        // 验证别名展开与多词共现 Grep、时间分桶与页段分布、专名分词与停用词过滤，以及锁定档案防覆写。
        check("narrative.aliasGrepTimeBucketsLexiconAndLockedEntity") {
            let t0 = Date(timeIntervalSince1970: 1_798_000_000)
            var state = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"])
            let lockedLin = EntityPage(
                id: "char_lin",
                kind: .character,
                name: "林昭",
                aliases: ["小昭", "青衫客"],
                summary: "作者手改定稿：沉稳寡言，绝不轻信外人。",
                enabled: true,
                isLocked: true,
                updatedAt: t0
            )
            state.entityPages[lockedLin.id] = lockedLin

            // 1. 别名展开与空格多词共现
            let pages = (0..<12).map { idx -> String in
                if idx == 5 {
                    return "第\(idx + 1)页：青衫客在破庙里取出了青铜匣。\n"
                }
                return "第\(idx + 1)页：小昭沿着长街缓步前行，雨水打湿石阶。\n"
            }
            let toolCtx = NarrativeToolContext(
                pages: pages,
                causalLimit: nil,
                materializedState: state
            )
            let cooccurCall = LLMToolCall(
                id: "call_cooccur",
                functionName: NarrativeReadTools.grepManuscriptName,
                arguments: #"{"pattern":"林昭 青铜匣","regex":false}"#
            )
            let cooccurOut = NarrativeReadTools.execute(call: cooccurCall, context: toolCtx).output
            try expect(
                cooccurOut.contains("青衫客在破庙里取出了青铜匣")
                    && cooccurOut.contains("仅作回忆与措辞参照"),
                "grep_manuscript 应自动展开实体别名、支持空格多词共现并附带时序裁决提示"
            )

            // 2. 时间分桶均衡取样（中段页面不被头尾截断吞掉）与页段分布回显
            let bucketResult = ManuscriptIndex.grepManuscriptDetailed(
                pages: pages,
                pattern: "林昭",
                maxMatches: 5,
                aliasGroups: [["林昭", "小昭", "青衫客"]]
            )
            let hasMiddlePage = bucketResult.matches.contains { $0.pageIndex >= 3 && $0.pageIndex <= 8 }
            try expect(
                bucketResult.totalMatchCount == 12
                    && bucketResult.matches.count == 5
                    && hasMiddlePage
                    && !bucketResult.pageDistributionSummary.isEmpty,
                "超限时应按时间分桶保留中段命中并输出页段分布统计"
            )

            // 3. 领域专名保护与中文单字停用词过滤
            let tokens = ManuscriptIndex.tokenize(
                "他的青云剑藏在北境幽篁谷里",
                domainTerms: ["青云剑", "幽篁谷"]
            )
            try expect(
                tokens.contains("青云剑")
                    && tokens.contains("幽篁谷")
                    && !tokens.contains("的")
                    && !tokens.contains("在"),
                "分词应保留领域专名并过滤单字中文停用词"
            )

            // 4. 锁定档案跳过自动增量覆写与离线膨胀审计
            let overwriteDelta = PlotNodeDelta(
                entityPageUpserts: [
                    EntityPage(
                        id: "char_lin",
                        kind: .character,
                        name: "林昭",
                        summary: "自动抽取的粗糙改写",
                        updatedAt: t0.addingTimeInterval(60)
                    ),
                ]
            )
            var reduced = state
            StateReducer.apply(delta: overwriteDelta, nodeID: "n_locked_test", to: &reduced)
            var ws = NarrativeState(
                storyGraph: StoryGraph.makeInitial(rootID: "root", now: t0)
            )
            var bloatedLocked = lockedLin
            bloatedLocked.summary = String(repeating: "手写长设定。", count: 90)
            ws.entityPages[bloatedLocked.id] = bloatedLocked
            ws.hasLiveLedgers = true
            let auditReport = try MemoryAuditor.audit(workspace: ws, now: t0)
            try expect(
                reduced.entityPages["char_lin"]?.summary == lockedLin.summary
                    && !auditReport.findings.contains { $0.kind == .entityPageBloat && $0.targetID == "char_lin" },
                "已锁定档案应拒绝自动增量覆写并跳过离线膨胀裁切"
            )
            return "别名共现分桶 Grep + 专名分词 + 锁定档案保护 ok"
        }

        // 验证中文分词修补（真实 TF、中数混排、双字停用词）、BM25F 多字段排序与码字机默认单轮直出。
        check("narrative.bm25fChineseTokenizerAndSingleTurnPrefetch") {
            // 1. 中文分词：专名真实 TF、中数混排保留数字字母、双字停用词过滤
            let domain: Set<String> = ["玄铁印", "幽篁谷"]
            let domainMatches = ManuscriptIndex.extractDomainTermMatches(
                in: "玄铁印在掌心发烫，他又摸了一遍玄铁印背面的缺口。",
                domainTerms: domain
            )
            let mixedTokens = ManuscriptIndex.tokenize(
                "第3章他们在A区突然发现没有线索，玄铁印藏在石缝里。",
                domainTerms: domain
            )
            try expect(
                domainMatches.filter { $0 == "玄铁印" }.count == 2
                    && mixedTokens.contains("玄铁印")
                    && (mixedTokens.contains("第3章") || mixedTokens.contains("3"))
                    && (mixedTokens.contains("a区") || mixedTokens.contains("a"))
                    && !mixedTokens.contains("突然")
                    && !mixedTokens.contains("没有"),
                "中文分词应记录专名真实频次、保留中数/中英混排编号并过滤双字中文停用词"
            )

            // 2. BM25F 多字段排序：高权 title 命中应压过长 body 顺带提及
            let fieldSpecs = [
                BM25FEngine.FieldSpec(name: "title", weight: 5.0, b: 0.3),
                BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75),
            ]
            let titleDoc = BM25FEngine.Document(
                id: "doc_title",
                fields: [
                    "title": ManuscriptIndex.tokenize("玄铁印 调兵符", domainTerms: domain),
                    "body": ManuscriptIndex.tokenize("南疆古物。", domainTerms: domain),
                ]
            )
            let longNoise = String(repeating: "雨夜长街灯火摇曳行人匆匆。", count: 8)
            let bodyDoc = BM25FEngine.Document(
                id: "doc_body",
                fields: [
                    "title": ManuscriptIndex.tokenize("旧茶馆账本", domainTerms: domain),
                    "body": ManuscriptIndex.tokenize(longNoise + "席间有人随口提过玄铁印。", domainTerms: domain),
                ]
            )
            let ranked = BM25FEngine.rank(
                documents: [bodyDoc, titleDoc],
                fieldSpecs: fieldSpecs,
                queryTerms: [BM25FEngine.QueryTerm(token: "玄铁印", weight: 1.5)],
                limit: 2
            )
            try expect(
                ranked.first?.id == "doc_title",
                "BM25F 高权 title 字段命中应排在长 body 顺带提及之前"
            )

            // 3. 正文增量 BM25F：贯通 domainTerms，指令线索词不被高频主角名淹没
            var idx = ManuscriptIndex.IncrementalBM25Index()
            let p0 = "林昭在茶楼喝茶听雨。林昭起身整理袖口。林昭走出长街。\n"
            let p1 = "林昭在幽篁谷石碑下埋藏了玄铁印，约定秋分启封。\n"
            let p2 = "林昭回到客栈点了一盏灯。林昭翻开账册。林昭关上木窗。\n"
            idx.updatePage(index: 0, text: p0, utf16Start: 0, domainTerms: domain)
            let len0 = (p0 as NSString).length
            idx.updatePage(index: 1, text: p1, utf16Start: len0, domainTerms: domain)
            let len1 = (p1 as NSString).length
            idx.updatePage(index: 2, text: p2, utf16Start: len0 + len1, domainTerms: domain)
            let recalled = idx.recall(
                queryTerms: ["林昭"],
                instructionText: "写他回忆当年藏在幽篁谷的玄铁印",
                domainTerms: domain,
                maxResults: 1,
                maxTokens: 300
            )
            try expect(
                recalled.first?.text.contains("幽篁谷") == true
                    && recalled.first?.text.contains("玄铁印") == true,
                "BM25F 正文召回应优先命中指令中的专名线索而非高频主角日常段"
            )

            // 4. 码字机默认单轮直出（tools 为空）+ 离场档案/事件 BM25F 预检；显式开启开关才挂工具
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
            let initDelta = PlotNodeDelta(
                entityPageUpserts: [lin, offStageSmith],
                episodicEvents: [oldEvent]
            )
            var ws = NarrativeState(
                storyGraph: StoryGraph.makeInitial(rootID: "root", initialDelta: initDelta)
            )
            try ws.synchronizeMaterializedHead()

            var defaultSettings = AppSettings()
            defaultSettings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
            defaultSettings.activeProviderID = defaultSettings.providers[0].id

            let singleTurn = try WriterPromptBuilder.prepare(
                WriterPromptSnapshot(
                    action: .send(instruction: "林昭暗中打听当年锻造玄铁印的铁匠沈青锋与封印之约"),
                    manuscript: p0 + p1 + p2,
                    messages: [],
                    settings: defaultSettings,
                    projectID: "p-bm25f",
                    enabledUniverseEntryIDs: [],
                    bodyPromptSendWhole: false,
                    bodyPromptTailCodePoints: 30,
                    explicitBodyRange: .full,
                    inputBudget: 16_000,
                    narrativeState: ws,
                    bm25Index: idx
                )
            )
            let mergedSingle = singleTurn.messages.map(\.content).joined(separator: "\n")
            try expect(
                singleTurn.tools.isEmpty
                    && mergedSingle.contains("沈青锋")
                    && mergedSingle.contains("幽篁谷封印之约"),
                "默认设置下码字机应单轮直出（不挂 tools）并通过 BM25F 预检注入关联离场档案与历史事件"
            )

            var experimentalSettings = defaultSettings
            experimentalSettings.enableWriterReadOnlyTools = true
            let withTools = try WriterPromptBuilder.prepare(
                WriterPromptSnapshot(
                    action: .send(instruction: "林昭继续前行"),
                    manuscript: p0 + p1 + p2,
                    messages: [],
                    settings: experimentalSettings,
                    projectID: "p-bm25f-tools",
                    enabledUniverseEntryIDs: [],
                    bodyPromptSendWhole: false,
                    bodyPromptTailCodePoints: 30,
                    explicitBodyRange: .full,
                    inputBudget: 16_000,
                    narrativeState: ws,
                    bm25Index: idx
                )
            )
            try expect(
                !withTools.tools.isEmpty,
                "显式开启实验开关后，支持原生工具的服务商应恢复挂载只读回查工具"
            )
            return "中文分词修补 + BM25F 多字段预检 + 默认单轮直出 ok"
        }
    }

    enum StoreStateError: Error {
        case notLoaded
    }
}
#endif
