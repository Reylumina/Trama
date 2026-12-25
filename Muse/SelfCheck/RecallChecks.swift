#if DEBUG
import Foundation

enum RecallChecks {
    private static let manuscript = """
    第一章 雨夜
    暴雨敲打着旧车站的玻璃窗，林澈握紧那枚生锈的铜钥匙。

    站台尽头亮着一盏昏黄的灯，影子在水洼里摇晃。

    他握紧铜钥匙，想起父亲留下的那句话。

    铜钥匙的齿痕硌着掌心，北岸钟楼的门仿佛就在眼前。

    他把铜钥匙放回口袋，沿着湿漉漉的站台慢慢向前走。

    夜风穿过空荡的候车室，带走了最后一点暖意。

    第二章 归途
    清晨的雾散开，林澈沿着铁轨向北岸走去。

    钟楼在雾中露出一角，砖墙上刻着模糊的记号。

    他再次摸了摸口袋里的铜钥匙，知道答案就在前面。
    """

    static func run() -> [String] {
        var failures: [String] = []
        checkSplittingAndAnchor(&failures)
        checkRecallAndBudget(&failures)
        checkTailExclusionAndBridging(&failures)
        checkSceneSegmentationAndBridging(&failures)
        checkClusterRanking(&failures)
        checkToolDefinitions(&failures)
        checkSearchTool(&failures)
        checkReadTool(&failures)
        checkReFoldAndRestore(&failures)
        return failures
    }

    private static func checkSplittingAndAnchor(_ failures: inout [String]) {
        let index = ManuscriptRecallIndex(manuscript: manuscript)
        expect(index.chapters.count == 2, "章节切分应为 2 章，实际 \(index.chapters.count)", &failures)
        expect(index.paragraphs.count == 9, "段落切分应为 9 段，实际 \(index.paragraphs.count)", &failures)
        expect(index.chapters.first?.displayTitle == "雨夜", "第一章标题应归一化为「雨夜」", &failures)
        expect(index.chapters.last?.displayTitle == "归途", "第二章标题应归一化为「归途」", &failures)
        if let first = index.chapters.first, let second = index.chapters.last {
            expect(first.startParagraph == 1 && first.endParagraph == 6, "第一章段号应为 1–6", &failures)
            expect(second.startParagraph == 7 && second.endParagraph == 9, "第二章段号应为 7–9", &failures)
            expect(first.characterCount > 0, "章节字数应为正", &failures)
            expect(first.utf16Range.location == 0, "第一章应从正文起点开始", &failures)
        }
        for paragraph in index.paragraphs {
            let ns = index.sourceText as NSString
            let slice = ns.substring(with: paragraph.utf16Range)
            expect(slice == paragraph.text, "第 \(paragraph.paragraphNumber) 段 UTF-16 范围与文本不一致", &failures)
            expect(paragraph.estimatedTokens > 0, "第 \(paragraph.paragraphNumber) 段 token 估算应为正", &failures)
            expect(paragraph.chapterNumber >= 1, "段落应归属有效章号", &failures)
        }
        let toc = index.tableOfContents()
        expect(toc.contains("雨夜") && toc.contains("归途"), "目录应含两章标题", &failures)
        expect(toc.contains("第 1–6 段") && toc.contains("第 7–9 段"), "目录应含段落范围", &failures)

        let ns = manuscript as NSString
        let chapterTwoLocation = ns.range(of: "第二章").location
        expect(chapterTwoLocation != NSNotFound, "测试文本应包含第二章", &failures)
        let anchored = ManuscriptRecallIndex(
            manuscript: manuscript,
            continuationAnchor: chapterTwoLocation
        )
        expect(anchored.chapters.count == 1, "锚点后章节不应进入索引", &failures)
        expect(anchored.paragraphs.count == 6, "锚点后段落不应进入索引", &failures)
        expect(!anchored.tableOfContents().contains("归途"), "目录不应泄露锚点后章节", &failures)
        expect(anchored.search(query: "铁轨").isEmpty, "检索不应命中锚点后正文", &failures)
        let futureRecall = anchored.recallCompletePassages(
            query: "铁轨 清晨",
            tokenBudget: 2_000
        )
        expect(futureRecall.isEmpty, "完整召回不应包含锚点后内容", &failures)
    }

    private static func checkRecallAndBudget(_ failures: inout [String]) {
        let index = ManuscriptRecallIndex(manuscript: manuscript)

        let passages = index.recallCompletePassages(
            query: "“铜钥匙”",
            tokenBudget: 4_000
        )
        expect(!passages.isEmpty, "完整召回应命中精确短语的铜钥匙", &failures)
        guard let first = passages.first else { return }
        expect(first.chapterNumber == 1, "首个召回块应在第一章", &failures)
        expect(
            first.startParagraph == 1 && first.endParagraph == 6,
            "相邻命中应扩展并合并为 1–6 段，实际 \(first.startParagraph)–\(first.endParagraph)",
            &failures
        )
        expect(first.locationLabel.contains("第 1 章 · 雨夜（第 1–6 段）"), "位置标注格式不符合约定：\(first.locationLabel)", &failures)
        expect(first.text.contains("暴雨敲打着旧车站"), "合并块应包含前邻段完整原文", &failures)
        expect(first.text.contains("夜风穿过空荡的候车室"), "合并块应包含后邻段完整原文", &failures)
        expect(!first.text.contains("清晨的雾散开"), "第一章召回块不应跨章混入第二章", &failures)
        if passages.count > 1 {
            let second = passages[1]
            expect(second.chapterNumber > first.chapterNumber, "多个召回块应按正文顺序输出", &failures)
            expect(second.startParagraph > first.endParagraph, "召回块区间不应重叠", &failures)
        }
        let overflow = index.recallCompletePassages(query: "铜钥匙 齿痕", tokenBudget: 10)
        expect(overflow.isEmpty, "预算不足时不应截断段落或超预算输出", &failures)

        let cooccurrence = index.recallCompletePassages(
            query: "铜钥匙 齿痕",
            tokenBudget: 4_000
        )
        expect(
            cooccurrence.contains { $0.startParagraph <= 4 && $0.endParagraph >= 4 },
            "多词共现召回应覆盖同时命中「铜钥匙」与「齿痕」的段落",
            &failures
        )

        let confident = index.recallCompletePassages(
            query: "“铜钥匙”",
            tokenBudget: 4_000,
            highConfidenceOnly: true
        )
        expect(!confident.isEmpty, "高置信度预检应保留精确短语命中", &failures)
        let confidentCooccurrence = index.recallCompletePassages(
            query: "铜钥匙 齿痕",
            tokenBudget: 4_000,
            highConfidenceOnly: true
        )
        expect(!confidentCooccurrence.isEmpty, "高置信度预检应保留同段共现命中", &failures)
        let weakIndex = ManuscriptRecallIndex(manuscript: makeBridgeManuscript())
        let weakPreflight = weakIndex.recallCompletePassages(
            query: "风 山谷",
            tokenBudget: 4_000,
            highConfidenceOnly: true
        )
        expect(weakPreflight.isEmpty, "工具模式高置信度预检应丢弃弱词法命中", &failures)
        let weakFallback = weakIndex.recallCompletePassages(
            query: "风 山谷",
            tokenBudget: 4_000,
            highConfidenceOnly: false
        )
        expect(!weakFallback.isEmpty, "无工具模式应保留弱词法完整召回", &failures)
    }

    private static func checkTailExclusionAndBridging(_ failures: inout [String]) {
        let ns = manuscript as NSString
        let anchor = ns.range(of: "第二章").location
        let anchored = ManuscriptRecallIndex(
            manuscript: manuscript,
            continuationAnchor: anchor
        )
        guard let p5 = anchored.paragraph(5), let p6 = anchored.paragraph(6) else {
            failures.append("尾段去重测试缺少第 5 或第 6 段")
            return
        }
        let tailText = p5.text + "\n\n" + p6.text
        let byTailText = anchored.recallCompletePassages(
            query: "铜钥匙",
            tailText: tailText,
            tokenBudget: 4_000
        )
        expect(!byTailText.isEmpty, "尾段去重后仍应召回更早段落", &failures)
        expect(
            byTailText.allSatisfy { $0.endParagraph < 5 },
            "tailText 覆盖的末尾段落不应再次进入完整召回",
            &failures
        )
        expect(
            anchored.paragraphNumbersCovered(by: tailText) == Set([5, 6]),
            "尾段覆盖段号应包含完整落入尾段的 P5–P6",
            &failures
        )
        let partialTail = String(p6.text.suffix(12))
        expect(
            anchored.paragraphNumbersCovered(by: partialTail).isEmpty,
            "仅显示后半段的段落不应误标为已完整提供",
            &failures
        )
        let tailUTF16Count = anchored.effectiveUTF16Length - p5.utf16Range.location
        let byOffset = anchored.recallCompletePassages(
            query: "铜钥匙",
            excludeTrailingUTF16: tailUTF16Count,
            tokenBudget: 4_000
        )
        expect(!byOffset.isEmpty, "按 UTF-16 长度排除尾段后仍应召回更早段落", &failures)
        expect(
            byOffset.allSatisfy { $0.endParagraph < 5 },
            "excludeTrailingUTF16 应排除已被正文尾段覆盖的末尾段落",
            &failures
        )

        let bridgeManuscript = makeBridgeManuscript()
        let bridgeIndex = ManuscriptRecallIndex(manuscript: bridgeManuscript)
        let mergedBudget = bridgeIndex.paragraphs(in: 4...11).reduce(0) {
            $0 + $1.estimatedTokens
        }
        let bridged = bridgeIndex.recallCompletePassages(
            query: "铜钥匙",
            tokenBudget: mergedBudget + 100
        )
        expect(bridged.count == 1, "同章相隔两段的高分块应桥接为 1 个连续块，实际 \(bridged.count)", &failures)
        if let block = bridged.first {
            expect(
                block.startParagraph == 4 && block.endParagraph == 11,
                "桥接块应覆盖第 4–11 段，实际 \(block.startParagraph)–\(block.endParagraph)",
                &failures
            )
            expect(
                block.text.contains("第7段") && block.text.contains("第8段"),
                "桥接块应包含两块之间的连续原文",
                &failures
            )
        }

        let constrained = bridgeIndex.recallCompletePassages(
            query: "铜钥匙",
            tokenBudget: max(1, mergedBudget - 1)
        )
        expect(
            constrained.allSatisfy { !($0.startParagraph <= 4 && $0.endParagraph >= 11) },
            "合并后超出预算时不应桥接中间段落",
            &failures
        )
    }

    private static func checkSceneSegmentationAndBridging(_ failures: inout [String]) {
        let segmented = makeSceneSegmentedManuscript()
        let index = ManuscriptRecallIndex(manuscript: segmented)
        expect(
            index.scenes.count == 4,
            "四种显式分隔段应切出 4 个场景，实际 \(index.scenes.count)",
            &failures
        )
        expect(
            index.scenes.map(\.sceneIndex) == [1, 2, 3, 4],
            "场景序号应按章内顺序递增，实际 \(index.scenes.map(\.sceneIndex))",
            &failures
        )
        expect(
            index.scenes.map(\.startParagraph) == [1, 4, 7, 10]
                && index.scenes.map(\.endParagraph) == [2, 5, 8, 11],
            "场景边界不应包含分隔段 P3/P6/P9，实际 \(index.scenes.map { "\($0.startParagraph)–\($0.endParagraph)" })",
            &failures
        )
        expect(
            index.scene(containing: 3) == nil
                && index.scene(containing: 6) == nil
                && index.scene(containing: 9) == nil,
            "分隔段本身不应归属任何场景",
            &failures
        )

        let separated = index.recallCompletePassages(
            query: "石阶 门后",
            tokenBudget: 10_000
        )
        expect(
            separated.count == 2,
            "跨显式分隔段的命中应拆成 2 个场景块，实际 \(separated.count)",
            &failures
        )
        expect(
            separated.map { "\($0.startParagraph)–\($0.endParagraph)" } == ["1–2", "4–5"],
            "场景块不得跨过 ………… 桥接或扩张，实际 \(separated.map { "\($0.startParagraph)–\($0.endParagraph)" })",
            &failures
        )
        expect(
            separated.allSatisfy {
                !$0.text.contains("…………")
                    && !$0.text.contains("***")
                    && !$0.text.contains("---")
            },
            "场景块不得把分隔段原文带入召回",
            &failures
        )

        let longDialogue = makeLongDialogueSceneManuscript()
        let longIndex = ManuscriptRecallIndex(manuscript: longDialogue)
        expect(
            longIndex.scenes.count == 2,
            "长对话与下一场应切为 2 个场景，实际 \(longIndex.scenes.count)",
            &failures
        )
        let longSceneCost = longIndex.scenes.first?.estimatedTokens ?? 0
        let dialogueRecall = longIndex.recallCompletePassages(
            query: "铜钥匙",
            tokenBudget: longSceneCost + 200
        )
        expect(
            dialogueRecall.count == 1,
            "同场景首尾命中应桥接为 1 个连续块，实际 \(dialogueRecall.count)",
            &failures
        )
        if let block = dialogueRecall.first {
            expect(
                block.startParagraph == 1 && block.endParagraph == 26,
                "长对话桥接应覆盖首尾命中并含 1 段场景边界，实际 \(block.startParagraph)–\(block.endParagraph)",
                &failures
            )
            expect(
                block.text.contains("对话第12段"),
                "同一场景首尾命中之间的长段对白必须连续桥接",
                &failures
            )
            expect(
                !block.text.contains("…………") && !block.text.contains("下一场"),
                "长对话桥接必须停在 ………… 与下一场之前",
                &failures
            )
        }
    }

    private static func checkClusterRanking(_ failures: inout [String]) {
        let index = ManuscriptRecallIndex(manuscript: makeClusterRankingManuscript())
        let multiCost = index.paragraphs(in: 1...3).reduce(0) {
            $0 + $1.estimatedTokens
        }
        let singleCost = index.paragraphs(in: 5...7).reduce(0) {
            $0 + $1.estimatedTokens
        }
        expect(
            multiCost == singleCost,
            "聚类排序夹具的两个场景成本应一致，实际 \(multiCost) 与 \(singleCost)",
            &failures
        )
        let passages = index.recallCompletePassages(
            query: "铜钥匙",
            tokenBudget: multiCost
        )
        expect(
            passages.count == 1,
            "预算仅够一个场景时应只选聚类相关性更高者，实际 \(passages.count)",
            &failures
        )
        if let first = passages.first {
            expect(
                first.startParagraph == 1 && first.endParagraph == 3,
                "多命中场景应优先于孤立单段命中，实际 \(first.startParagraph)–\(first.endParagraph)",
                &failures
            )
            expect(
                !first.text.contains("孤立场景"),
                "预算受限时不应选择孤立单命中场景",
                &failures
            )
        }
    }

    private static func checkToolDefinitions(_ failures: inout [String]) {
        expect(
            MuseRecallTools.maxStepsPerTurn == 6,
            "工具轮次上限应为 6，实际 \(MuseRecallTools.maxStepsPerTurn)",
            &failures
        )
        expect(
            MuseRecallTools.maxOutputCharacters == 8_000,
            "单次工具输出上限应为 8000，实际 \(MuseRecallTools.maxOutputCharacters)",
            &failures
        )
        expect(
            MuseRecallTools.defaultSearchHits == 8 && MuseRecallTools.expandedSearchHits == 16,
            "检索默认/展开上限应分别为 8 与 16",
            &failures
        )
        let names = Set(MuseRecallTools.definitions.map(\.name))
        expect(
            names == [
                MuseRecallTools.searchManuscriptName,
                MuseRecallTools.readManuscriptName,
                MuseRecallTools.restoreTurnName,
            ],
            "应仅声明 search_manuscript、read_manuscript 与 restore_turn 三个工具，实际 \(names)",
            &failures
        )
        expect(MuseRecallTools.definitions.count == 3, "工具定义数量应为 3", &failures)
        let searchDefinition = MuseRecallTools.definitions.first {
            $0.name == MuseRecallTools.searchManuscriptName
        }
        let searchSchema = searchDefinition?.parametersJSON ?? ""
        expect(!searchSchema.contains("max_hits"), "search_manuscript 参数不应包含 max_hits", &failures)
        expect(
            searchSchema.contains("\"expand\"")
                && searchSchema.contains("\"chapter\"")
                && searchSchema.contains("\"case_sensitive\"")
                && searchSchema.contains("\"regex\""),
            "search_manuscript 应声明 regex、case_sensitive、chapter 与 expand 参数",
            &failures
        )
        let restoreDefinition = MuseRecallTools.definitions.first {
            $0.name == MuseRecallTools.restoreTurnName
        }
        expect(
            restoreDefinition?.parametersJSON.contains("\"step_range\"") == true,
            "restore_turn 应声明 step_range 参数",
            &failures
        )
        expect(
            MuseRecallTools.supportsNativeTools(provider: ProviderSetting(kind: .deepseek)),
            "原生渠道应启用只读工具",
            &failures
        )
        expect(
            !MuseRecallTools.supportsNativeTools(
                provider: ProviderSetting(kind: .openAICompatible, preset: .openCodeGo)
            ),
            "不支持原生工具的网关应回退到保底模式",
            &failures
        )
        expect(
            MuseRecallTools.finalRoundConstraint.contains("不要再调用任何工具"),
            "收尾轮约束应明确禁止继续调用工具",
            &failures
        )
    }

    private static func checkSearchTool(_ failures: inout [String]) {
        let fullContext = MuseRecallToolContext(manuscript: manuscript)

        let literal = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铜钥匙"}"#,
            context: fullContext
        )
        expect(literal.contains("总命中：5 段"), "search 精确字面应统计全书 5 段命中", &failures)
        expect(literal.contains("第1章(4)｜第2章(1)"), "search 应返回按章命中分布", &failures)
        expect(literal.contains("第 1 章 · 雨夜 | [P1]"), "search 应返回章号、标题与 [P段号]", &failures)

        let readMarked = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铜钥匙"}"#,
            context: fullContext,
            delivered: [1, 9]
        )
        expect(readMarked.contains("[P1] [已读]"), "已展示段应在标题行追加 [已读]", &failures)
        expect(readMarked.contains("[P9] [已读]"), "第二章已展示段也应追加 [已读]", &failures)
        expect(!readMarked.contains("[P3] [已读]"), "未展示段不应追加 [已读]", &failures)

        let multiTerm = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铜钥匙 齿痕"}"#,
            context: fullContext
        )
        expect(multiTerm.contains("总命中：1 段"), "多词精确检索应只命中同段全部词出现的段落", &failures)
        expect(multiTerm.contains("[P4]") && !multiTerm.contains("[P3]"), "多词共现坐标应指向第 4 段", &failures)

        let regex = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"钟楼|铁轨","regex":true}"#,
            context: fullContext
        )
        expect(regex.contains("总命中：3 段"), "search 正则应返回 3 段命中", &failures)
        expect(regex.contains("第1章(1)｜第2章(2)"), "search 正则应正确统计按章分布", &failures)

        let invalidRegex = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"(未闭合","regex":true}"#,
            context: fullContext
        )
        expect(invalidRegex.contains("正则表达式语法错误"), "search 正则语法错误应返回明确提示", &failures)
        expect(invalidRegex.contains("regex=false"), "正则错误应提示改用精确字面检索", &failures)

        let chapterHit = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铜钥匙","chapter":2}"#,
            context: fullContext
        )
        expect(chapterHit.contains("范围：第 2 章 · 归途"), "search 应支持单章限定", &failures)
        expect(chapterHit.contains("总命中：1 段") && chapterHit.contains("[P9]"), "单章精确命中应指向第 9 段", &failures)
        expect(!chapterHit.contains("[P1]"), "单章精确命中不应返回其他章节", &failures)

        let chapterFallback = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铁轨","chapter":1}"#,
            context: fullContext
        )
        expect(
            chapterFallback.contains("第 1 章精确未命中，已自动扩大至全书检索"),
            "单章精确零命中应标注自动扩大至全书",
            &failures
        )
        expect(chapterFallback.contains("范围：全书") && chapterFallback.contains("[P7]"), "扩大检索应命中第二章 P7", &failures)
        expect(!chapterFallback.contains("降级为词法检索"), "全书精确命中后不应继续降级", &failures)

        let lexicalFallback = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铜钥匙 候车室"}"#,
            context: fullContext
        )
        expect(
            lexicalFallback.contains("精确字面未命中，已自动降级为词法检索"),
            "全书精确零命中应明确标注词法降级",
            &failures
        )
        expect(
            lexicalFallback.contains("BM25F（标题权重 3.0 + 正文权重 1.0）"),
            "词法降级应使用标题 3.0 与正文 1.0 的 BM25F",
            &failures
        )
        expect(
            lexicalFallback.contains("[P6]") && lexicalFallback.contains("候车室"),
            "词法降级应召回分散命中的段落",
            &failures
        )
        expect(lexicalFallback.contains("按章分布"), "词法降级应输出总命中数与按章分布", &failures)

        let fullLadder = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"铜钥匙 候车室","chapter":2}"#,
            context: fullContext
        )
        expect(
            fullLadder.contains("第 2 章精确未命中，已自动扩大至全书检索")
                && fullLadder.contains("精确字面未命中，已自动降级为词法检索"),
            "单章零命中后全书仍零命中时应依次标注两步降级",
            &failures
        )

        let manyContext = MuseRecallToolContext(manuscript: makeManyHitsManuscript())
        let defaultBounded = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"信号词"}"#,
            context: manyContext
        )
        expect(defaultBounded.contains("总命中：20 段"), "20 段命中应输出总命中数", &failures)
        expect(defaultBounded.contains("第1章(20)"), "20 段命中应输出按章分布", &failures)
        expect(defaultBounded.contains("抽样显示 8 段"), "默认应限制为最多 8 条", &failures)
        expect(
            occurrenceCount(of: "| [P", in: defaultBounded) == 8,
            "默认检索输出应严格为 8 条，实际 \(occurrenceCount(of: "| [P", in: defaultBounded))",
            &failures
        )

        let expandedBounded = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"信号词","expand":true}"#,
            context: manyContext
        )
        expect(expandedBounded.contains("抽样显示 16 段"), "expand=true 应展开至最多 16 条", &failures)
        expect(
            occurrenceCount(of: "| [P", in: expandedBounded) == 16,
            "展开检索输出应严格为 16 条，实际 \(occurrenceCount(of: "| [P", in: expandedBounded))",
            &failures
        )

        let anchoredNs = manuscript as NSString
        let anchoredContext = MuseRecallToolContext(
            manuscript: manuscript,
            continuationAnchor: anchoredNs.range(of: "第二章").location
        )
        let anchoredSearch = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"钟楼"}"#,
            context: anchoredContext
        )
        expect(anchoredSearch.contains("[P4]"), "search 应命中锚点前段落", &failures)
        expect(!anchoredSearch.contains("[P8]") && !anchoredSearch.contains("归途"), "search 不应泄露锚点后段落", &failures)

        let caseContext = MuseRecallToolContext(
            manuscript: "第一章 Case\nAlice met alice near Station.\n\nALICE returned."
        )
        let insensitive = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"alice"}"#,
            context: caseContext
        )
        expect(insensitive.contains("总命中：2 段"), "search 默认应忽略大小写", &failures)
        let sensitive = executeTool(
            MuseRecallTools.searchManuscriptName,
            #"{"query":"alice","case_sensitive":true}"#,
            context: caseContext
        )
        expect(sensitive.contains("总命中：1 段") && !sensitive.contains("[P2]"), "search 应支持区分大小写", &failures)
    }

    private static func checkReadTool(_ failures: inout [String]) {
        let fullContext = MuseRecallToolContext(manuscript: manuscript)

        let shownExecution = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":6,"before":2,"after":3}"#,
            context: fullContext
        )
        let shown = shownExecution.output
        expect(shown.contains("范围 [P4]–[P9]"), "read 围绕段号应返回目标连续范围", &failures)
        expect(shown.contains("[P4] 铜钥匙的齿痕") && shown.contains("[P6] 夜风穿过") && shown.contains("[P9] 他再次"), "read 应包含完整连续原文", &failures)
        expect(shown.contains("【第 2 章 · 归途】"), "read 跨章时应标注章节切换边界", &failures)
        expect(!shown.contains("[P3] 他握紧铜钥匙"), "read 应遵守 before 段数", &failures)
        expect(shown.contains("前侧剩余") && shown.contains("后侧剩余") && shown.contains("继续"), "read 应返回前后剩余段数与续读提示", &failures)
        expect(shownExecution.newlyDeliveredParagraphs == Set([4, 5, 6, 7, 8, 9]), "首次围绕阅读应返回全部新增段号", &failures)

        let usage = executeTool(
            MuseRecallTools.readManuscriptName,
            #"{}"#,
            context: fullContext
        )
        expect(
            usage.contains("paragraph") && usage.contains("chapter") && usage.contains("read_manuscript"),
            "read 缺少两种寻址参数时应返回清晰用法提示",
            &failures
        )

        let deduped = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":4,"before":3,"after":2}"#,
            context: fullContext,
            delivered: [1, 2, 3]
        )
        expect(deduped.output.contains("[P1–P3 已在本轮前文提供，略]"), "跨轮去重应折叠连续已读区间", &failures)
        expect(!deduped.output.contains("暴雨敲打着旧车站"), "已折叠段落不应重复输出原文", &failures)
        expect(deduped.output.contains("[P4] 铜钥匙的齿痕"), "去重后仍应完整输出新增原文", &failures)
        expect(deduped.newlyDeliveredParagraphs == Set([4, 5, 6]), "跨轮去重应仅返回新增段号", &failures)

        let singleDelivered = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":4,"before":0,"after":0}"#,
            context: fullContext,
            delivered: [4]
        )
        expect(singleDelivered.output.contains("[P4 已在本轮前文提供，略]"), "显式单段已读应返回单行折叠提示", &failures)
        expect(singleDelivered.output.contains("before/after") && singleDelivered.output.contains("依据前文作答"), "单段已读应建议调整范围或依据前文作答", &failures)
        expect(!singleDelivered.output.contains("铜钥匙的齿痕硌着掌心"), "单段已读不应重复原文", &failures)
        expect(singleDelivered.newlyDeliveredParagraphs.isEmpty, "单段已读不应新增展示段号", &failures)

        let allDelivered = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":4,"before":1,"after":1}"#,
            context: fullContext,
            delivered: [3, 4, 5]
        )
        expect(allDelivered.output.contains("[P3–P5 已在本轮前文提供，略]"), "整个请求区间全已读应折叠为单行提示", &failures)
        expect(allDelivered.output.contains("依据前文作答"), "全已读应建议依据前文作答", &failures)
        expect(allDelivered.newlyDeliveredParagraphs.isEmpty, "全已读请求不应新增展示段号", &failures)

        let firstTurn = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":4,"before":1,"after":1}"#,
            context: fullContext
        )
        expect(firstTurn.newlyDeliveredParagraphs == Set([3, 4, 5]), "首轮阅读应记录 P3–P5 为已读", &failures)
        let secondTurn = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":5,"before":2,"after":2}"#,
            context: fullContext,
            delivered: firstTurn.newlyDeliveredParagraphs
        )
        expect(secondTurn.output.contains("[P3–P5 已在本轮前文提供，略]"), "第二轮请求应折叠首轮已提供的连续区段", &failures)
        expect(secondTurn.output.contains("[P6] 夜风穿过") && secondTurn.output.contains("[P7] 清晨的雾散开"), "第二轮应只输出真正新增的连续原文", &failures)
        expect(secondTurn.newlyDeliveredParagraphs == Set([6, 7]), "第二轮应仅返回 P6–P7 为新增段号", &failures)

        let anchoredNs = manuscript as NSString
        let anchoredContext = MuseRecallToolContext(
            manuscript: manuscript,
            continuationAnchor: anchoredNs.range(of: "第二章").location
        )
        let anchoredAround = executeTool(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":6,"after":6}"#,
            context: anchoredContext
        )
        expect(!anchoredAround.contains("清晨的雾散开") && !anchoredAround.contains("[P7]") && !anchoredAround.contains("归途"), "read 不应越过续写锚点", &failures)

        let chapterPaged = executeTool(
            MuseRecallTools.readManuscriptName,
            #"{"chapter":1,"start_paragraph":2,"max_paragraphs":2}"#,
            context: fullContext
        )
        expect(chapterPaged.contains("读取 [P2]–[P3]"), "按章读取应返回明确段号范围", &failures)
        expect(chapterPaged.contains("[P2] 站台尽头") && chapterPaged.contains("[P3] 他握紧铜钥匙"), "按章读取应为每段标注 [P段号]", &failures)
        expect(!chapterPaged.contains("[P4] 铜钥匙"), "按章读取应遵守 max_paragraphs", &failures)
        expect(chapterPaged.contains("start_paragraph: 4"), "按章读取应提示下一轮续读段号", &failures)

        let chapterDeduped = executeExecution(
            MuseRecallTools.readManuscriptName,
            #"{"chapter":1,"max_paragraphs":3}"#,
            context: fullContext,
            delivered: [1, 2]
        )
        expect(chapterDeduped.output.contains("[P1–P2 已在本轮前文提供，略]"), "按章读取也应折叠已读子区间", &failures)
        expect(chapterDeduped.output.contains("[P3] 他握紧铜钥匙"), "按章读取应继续输出新增段落", &failures)
        expect(chapterDeduped.newlyDeliveredParagraphs == Set([3]), "按章读取应只返回 P3 为新增段号", &failures)

        let chapterAfterAnchor = executeTool(
            MuseRecallTools.readManuscriptName,
            #"{"chapter":2}"#,
            context: anchoredContext
        )
        expect(chapterAfterAnchor.contains("未找到第 2 章"), "read 按章读取不应越过续写锚点", &failures)

        let longManuscript = makeLongParagraphManuscript()
        let longContext = MuseRecallToolContext(manuscript: longManuscript)
        let longAround = executeTool(
            MuseRecallTools.readManuscriptName,
            #"{"paragraph":12,"before":11,"after":12}"#,
            context: longContext
        )
        expect(longAround.count <= MuseRecallTools.maxOutputCharacters, "read 围绕阅读单次输出应不超过 8000 字，实际 \(longAround.count)", &failures)
        expect(longAround.contains("[P12] 第12段开头") && longAround.contains("第12段结尾"), "read 应完整保留中心段原文", &failures)
        expect(longAround.contains("请求范围内前侧剩余") && longAround.contains("继续"), "read 超限时应提示按整段截断与继续阅读", &failures)
        expect(lastAnnotatedParagraphIsComplete(longAround), "read 围绕阅读不得在半句处硬切段落", &failures)

        let longChapter = executeTool(
            MuseRecallTools.readManuscriptName,
            #"{"chapter":1}"#,
            context: longContext
        )
        expect(longChapter.count <= MuseRecallTools.maxOutputCharacters, "read 按章读取单次输出应不超过 8000 字，实际 \(longChapter.count)", &failures)
        expect(longChapter.contains("[P1] 第1段开头") && longChapter.contains("第1段结尾"), "read 按章读取应包含完整段落", &failures)
        expect(longChapter.contains("start_paragraph:"), "read 超长章节应支持翻页续读", &failures)
        expect(lastAnnotatedParagraphIsComplete(longChapter), "read 按章读取不得在半句处硬切段落", &failures)
    }

    private static func checkReFoldAndRestore(_ failures: inout [String]) {
        let horizon = ReFoldManager.adaptiveHorizonTokens(
            modelContextWindow: 1_000_000,
            effectiveInputBudget: 100_000
        )
        let lowWater = ReFoldManager.lowWaterTokens(for: horizon)
        expect(
            ReFoldManager.maxHistoryHorizonTokens == 64_000
                && horizon == 64_000
                && lowWater == 41_600
                && ReFoldManager.adaptiveHorizonTokens(
                    modelContextWindow: 128_000,
                    effectiveInputBudget: 24_000
                ) == 24_000,
            "ReFold 应封顶 64K、按有效输入预算截顶并以 65% 作为低水位",
            &failures
        )

        let body = String(repeating: "旧事", count: 500)
        var history: [LLMMessage] = []
        for turn in 0..<30 {
            history.append(.user("第\(turn)轮：" + body))
            history.append(.assistant("回复\(turn)：" + body))
        }
        let stride = ReFoldBoundary().stride
        let firstFold = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            modelContextWindow: 128_000,
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        let activeAfterFold = TokenEstimator.estimate(
            messages: Array(history[firstFold.updatedBoundary.boundaryTurnIndex...])
        )
        let foldedPrompt = firstFold.messages.first?.content ?? ""
        expect(
            stride == 4
                && firstFold.foldedTurnCount > 0
                && firstFold.updatedBoundary.boundaryTurnIndex == firstFold.foldedTurnCount
                && firstFold.updatedBoundary.boundaryTurnIndex % stride == 0
                && activeAfterFold <= lowWater,
            "ReFold 应按 4 条步长折叠到 65% 低水位",
            &failures
        )
        expect(
            foldedPrompt.contains("已滑出窗口步骤 #0-")
                && foldedPrompt.contains("可调用 restore_turn 复原")
                && firstFold.updatedBoundary.foldedStepNotes[0] == foldedPrompt,
            "折叠后应生成区间提示并记录 foldedStepNotes",
            &failures
        )

        var appended = history
        appended.append(.user("补问一句"))
        appended.append(.assistant("补答一句"))
        let secondFold = ReFoldManager.apply(
            history: appended,
            boundary: firstFold.updatedBoundary,
            modelContextWindow: 128_000,
            effectiveInputBudget: 100_000,
            allowRestoreTool: true
        )
        expect(
            secondFold.updatedBoundary.boundaryTurnIndex
                == firstFold.updatedBoundary.boundaryTurnIndex
                && secondFold.foldedTurnCount == firstFold.updatedBoundary.boundaryTurnIndex,
            "持久化边界在追加少量对话后不应继续前移",
            &failures
        )

        let noRestore = ReFoldManager.apply(
            history: history,
            boundary: ReFoldBoundary(),
            modelContextWindow: 128_000,
            effectiveInputBudget: 100_000,
            allowRestoreTool: false
        )
        let noRestoreJoined = noRestore.messages.map(\.content).joined(separator: "\n")
        expect(
            noRestore.foldedTurnCount > 0 && !noRestoreJoined.contains("restore_turn"),
            "禁用恢复工具时折叠提示不应泄露 restore_turn",
            &failures
        )

        let restoreCall = LLMToolCall(
            id: "restore-1",
            functionName: MuseRecallTools.restoreTurnName,
            arguments: #"{"step_range":"0-1"}"#
        )
        let restored = MuseRecallTools.execute(
            call: restoreCall,
            context: MuseRecallToolContext(manuscript: "", losslessHistory: history)
        ).output
        expect(
            restored.contains("[步骤 #0 · user]")
                && restored.contains(history[0].content)
                && restored.contains("[步骤 #1 · assistant]")
                && restored.contains(history[1].content),
            "restore_turn 应从无损历史完整复原指定步骤",
            &failures
        )
        let invalidRestore = MuseRecallTools.execute(
            call: LLMToolCall(
                id: "restore-invalid",
                functionName: MuseRecallTools.restoreTurnName,
                arguments: #"{"step_range":"not-a-range"}"#
            ),
            context: MuseRecallToolContext(manuscript: "", losslessHistory: history)
        ).output
        expect(invalidRestore.contains("无法解析步骤范围"), "restore_turn 应提示非法步骤范围", &failures)

        var boundary = ReFoldBoundary(
            boundaryTurnIndex: 12,
            stride: 4,
            foldedStepNotes: [0: "早期", 4: "中段", 8: "近段"],
            deduplicatedStubs: [1: "step:0", 9: "step:4", 11: "step:6"]
        )
        boundary.invalidate(fromTurnIndex: 6)
        expect(
            boundary.boundaryTurnIndex == 4
                && Set(boundary.foldedStepNotes.keys) == Set([0])
                && Set(boundary.deduplicatedStubs.keys) == Set([1]),
            "invalidate(fromTurnIndex:) 应收拢边界并清理受影响存根",
            &failures
        )
        boundary.invalidate(fromTurnIndex: 0)
        expect(
            boundary.boundaryTurnIndex == 0
                && boundary.foldedStepNotes.isEmpty
                && boundary.deduplicatedStubs.isEmpty,
            "从头失效时应清空全部 ReFold 边界与存根",
            &failures
        )

        let persisted = ReFoldBoundary(
            boundaryTurnIndex: 8,
            stride: 4,
            foldedStepNotes: [0: "已折叠"],
            deduplicatedStubs: [9: "step:2"]
        )
        let payload = ProjectPayload(reFoldBoundary: persisted)
        do {
            let data = try JSONEncoder().encode(payload)
            let decoded = try JSONDecoder().decode(ProjectPayload.self, from: data)
            expect(decoded.reFoldBoundary == persisted, "ProjectPayload 应持久化 ReFold 边界", &failures)
            expect(
                ProjectPayload().bodyPromptTailCodePoints == 4_000,
                "默认尾段字数应为 4000",
                &failures
            )
        } catch {
            failures.append("ReFold 边界持久化检查失败：\(error.localizedDescription)")
        }
    }

    private static func executeExecution(
        _ name: String,
        _ arguments: String,
        context: MuseRecallToolContext,
        delivered: Set<Int> = []
    ) -> MuseRecallToolExecution {
        MuseRecallTools.execute(
            call: LLMToolCall(id: UUID().uuidString, functionName: name, arguments: arguments),
            context: context,
            deliveredParagraphs: delivered
        )
    }

    private static func executeTool(
        _ name: String,
        _ arguments: String,
        context: MuseRecallToolContext,
        delivered: Set<Int> = []
    ) -> String {
        executeExecution(name, arguments, context: context, delivered: delivered).output
    }

    private static func occurrenceCount(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private static func lastAnnotatedParagraphIsComplete(_ output: String) -> Bool {
        guard let marker = output.range(of: "[P", options: .backwards) else { return false }
        let tail = output[marker.lowerBound...]
        return tail.contains("段结尾")
    }

    private static func makeManyHitsManuscript() -> String {
        let paragraphs = (1...20).map { number in
            "第\(number)段：信号词出现在这里。"
        }
        return "第一章 信号\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeBridgeManuscript() -> String {
        let filler = String(repeating: "山谷里的风吹过长街。", count: 28)
        let paragraphs = (1...12).map { number -> String in
            if number == 5 || number == 10 {
                return "第\(number)段：铜钥匙藏在旧木匣里。" + filler
            }
            return "第\(number)段：" + filler
        }
        return "第一章 桥接\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeSceneSegmentedManuscript() -> String {
        """
        第一章 分隔
        场景一第一段：铜钥匙落在石阶上。

        场景一第二段：风把灯吹灭。

        …………

        场景二第一段：铜钥匙挂在门后。

        场景二第二段：脚步声停在廊下。

        ***

        场景三第一段：铜钥匙压着旧信。

        场景三第二段：纸页微微发潮。

        ---

        场景四第一段：铜钥匙沉进水底。

        场景四第二段：水面恢复平静。
        """
    }

    private static func makeLongDialogueSceneManuscript() -> String {
        var paragraphs: [String] = ["序场：雨落在窗外。"]
        for number in 1...25 {
            let key = number == 1 || number == 25 ? "铜钥匙" : "雨声"
            paragraphs.append(
                "对话第\(number)段：\(key)在长桌旁。"
                    + String(repeating: "风从门缝穿过。", count: 2)
            )
        }
        paragraphs.append("…………")
        paragraphs.append("下一场第1段：灯影落在墙壁。")
        paragraphs.append("下一场第2段：脚步声渐渐远去。")
        return "第一章 长对话\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeClusterRankingManuscript() -> String {
        """
        第一章 聚类
        场景一甲：铜钥匙风穿过长廊。

        场景一乙：旧木匣风穿过长廊。

        场景一丙：铜钥匙风穿过长廊。

        …………

        场景二甲：旧铜灯风穿过长廊。

        场景二乙：铜钥匙风穿过长廊。

        场景二丙：旧木窗风穿过长廊。
        """
    }

    private static func makeLongParagraphManuscript() -> String {
        let paragraphs = (1...24).map { number -> String in
            "第\(number)段开头"
                + String(repeating: "山川湖海风起云涌", count: 50)
                + "第\(number)段结尾"
        }
        return "第一章 长章\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func expect(_ condition: Bool, _ message: String, _ failures: inout [String]) {
        if !condition { failures.append(message) }
    }
}
#endif
