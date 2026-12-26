import CoreLLMKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 运行时自检入口：通过 `-runSelfCheck` 启动参数执行纯业务逻辑断言并输出 PASS/FAIL。
enum SelfCheck {

    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    struct Failure: Error {
        let message: String
    }

    private static let filterPrefix: String? = {
        ProcessInfo.processInfo.arguments
            .first(where: { $0.hasPrefix("-only=") })
            .map { String($0.dropFirst(6)) }
    }()

    private static var lines: [String] = []
    private static var failures = 0

    static func check(_ name: String, _ body: () throws -> String) {
        if let prefix = filterPrefix, !name.hasPrefix(prefix) { return }
        do {
            let detail = try body()
            lines.append("PASS  \(name)  \(detail)")
        } catch let failure as Failure {
            failures += 1
            lines.append("FAIL  \(name)  \(failure.message)")
        } catch {
            failures += 1
            lines.append("FAIL  \(name)  \(error.localizedDescription)")
        }
    }

    static func expect(
        _ condition: Bool,
        _ message: @autoclosure () -> String,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        if !condition { throw Failure(message: "[\(file):\(line)] \(message())") }
    }

    static func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        guard actual != expected else { return }
        let label = message()
        let prefix = label.isEmpty ? "" : "\(label) — "
        throw Failure(message: "[\(file):\(line)] \(prefix)actual=\(String(describing: actual)) expected=\(String(describing: expected))")
    }

    /// 异步自检的结果。只在主线程读写，`checkAsync` 泵 RunLoop 等它落值。
    private static var asyncResult: Result<String, Error>?

    /// 在 MainActor 任务中运行异步自检并泵主线程 RunLoop 等待完成（最多 15 秒）。
    static func checkAsync(
        _ name: String,
        _ body: @escaping @MainActor () async throws -> String
    ) {
        if let prefix = filterPrefix, !name.hasPrefix(prefix) { return }
        asyncResult = nil
        Task { @MainActor in
            do {
                asyncResult = .success(try await body())
            } catch {
                asyncResult = .failure(error)
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while asyncResult == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        guard let result = asyncResult else {
            failures += 1
            lines.append("FAIL  \(name)  等待主线程回调超时")
            return
        }
        switch result {
        case .success(let detail):
            lines.append("PASS  \(name)  \(detail)")
        case .failure(let error):
            failures += 1
            let message = (error as? Failure)?.message ?? error.localizedDescription
            lines.append("FAIL  \(name)  \(message)")
        }
    }

    @MainActor
    static func run() -> Int32 {
        #if DEBUG
        PayloadCipher.useSelfCheckKey()
        #endif
        lines.append("=== SelfCheck ===")

        // token 估算（校验码点加权规则与固定消息开销）
        check("token.estimate") {
            // "你好" = 2 个汉字 → 2.0 * 1.2 = 2.4 → ceil 3 → +6 = 9
            let cjk = TokenEstimator.estimate("你好")
            try expect(cjk == 9, "「你好」应为 9，实际 \(cjk)")
            // "abc" = 3 个 ASCII 字母 → 0.84 * 1.2 = 1.008 → ceil 2 → +6 = 8
            let ascii = TokenEstimator.estimate("abc")
            try expect(ascii == 8, "「abc」应为 8，实际 \(ascii)")
            // 空串至少是固定开销
            let empty = TokenEstimator.estimate("")
            try expect(empty == 6, "空串应为 6，实际 \(empty)")
            return "cjk=\(cjk) ascii=\(ascii) empty=\(empty)"
        }

        // LLMTokenUsage 统计（优先采用服务端 usage，缺失时自动回退至本地 TokenEstimator）
        check("token.usageResolution") {
            let req = LLMRequest(
                model: "deepseek-chat",
                messages: [
                    .system("你是小说续写助手"),
                    .user("请继续写下一段"),
                ],
                stream: true,
                temperature: 0.7,
                maxTokens: 1024,
                thinkingIntent: .atLeast(.high)
            )
            let reported = LLMTokenUsage.resolveTotal(
                reportedPrompt: 320,
                reportedCompletion: 180,
                reportedTotal: 500,
                request: req,
                outputText: "少年推开木门。",
                reasoningText: "先描写推门动作",
                toolCalls: [],
                emittedAnything: true
            )
            try expect(reported == 500, "服务端已返回 total_tokens=500 时应优先采用，实际 \(reported)")

            let partialReported = LLMTokenUsage.resolveTotal(
                reportedPrompt: 320,
                reportedCompletion: 0,
                reportedTotal: nil,
                request: req,
                outputText: "少年推开木门。",
                reasoningText: "先描写推门动作",
                toolCalls: [],
                emittedAnything: true
            )
            let expectedCompletion = TokenEstimator.estimate("少年推开木门。\n先描写推门动作")
            try expect(
                partialReported == 320 + expectedCompletion,
                "仅返回 input_tokens 时应补齐输出估算 \(320 + expectedCompletion)，实际 \(partialReported)"
            )

            let fallback = LLMTokenUsage.resolveTotal(
                reportedPrompt: nil,
                reportedCompletion: nil,
                reportedTotal: nil,
                request: req,
                outputText: "少年推开木门。",
                reasoningText: "",
                toolCalls: [],
                emittedAnything: true
            )
            try expect(fallback > 15, "未返回 usage 时应按请求与响应文本回退估算，实际 \(fallback)")

            let notEmitted = LLMTokenUsage.resolveTotal(
                reportedPrompt: nil,
                reportedCompletion: nil,
                reportedTotal: nil,
                request: req,
                outputText: "",
                reasoningText: "",
                toolCalls: [],
                emittedAnything: false
            )
            try expect(notEmitted == 0, "未产出任何内容的失败请求不应计费，实际 \(notEmitted)")
            return "reported=\(reported) partial=\(partialReported) fallback=\(fallback)"
        }

        // 预算推导
        check("budget.formula") {
            var settings = AppSettings()
            settings.inputBudgetTokens = 32_768
            settings.reservedOutputTokens = 30_000
            settings.contextWindowTokens = 64_000
            let plan = try PromptBudget.make(
                settings: settings,
                model: "deepseek-chat",
                contextWindowOverride: 64_000
            )
            // avail = 64000 - (30000 + 1024) = 32976；min(32768, 32976) = 32768
            try expect(plan.effectiveInputBudget == 32_768,
                       "有效输入预算应为 32768，实际 \(plan.effectiveInputBudget)")
            return "input=\(plan.inputBudget) out=\(plan.outputBudget) eff=\(plan.effectiveInputBudget)"
        }

        check("budget.followModel") {
            var settings = AppSettings()
            settings.inputBudgetTokens = 0
            settings.reservedOutputTokens = 30_000
            settings.contextWindowTokens = 1_000_000
            let plan = try PromptBudget.make(
                settings: settings,
                model: "deepseek-flash",
                contextWindowOverride: 1_000_000
            )
            let expected = 1_000_000 - 30_000 - 1_024
            try expect(plan.effectiveInputBudget == expected,
                       "跟随模型应为 \(expected)，实际 \(plan.effectiveInputBudget)")
            return "eff=\(plan.effectiveInputBudget)"
        }

        // 提示词块顺序
        check("prompt.blockOrder") {
            var assembly = PromptAssembly()
            assembly.globalPreset = "GLOBAL_PRESET_MARKER"
            assembly.skills = [
                PromptAssembly.Skill(id: "s1", name: "SKILL_MARKER", content: "skill body")
            ]
            assembly.aiFlavorRules = "AI_FLAVOR_MARKER"
            assembly.imitationTemplate = "IMITATION_MARKER"
            assembly.worldbooks = [
                PromptAssembly.Worldbook(id: "w1", name: "WORLDBOOK_MARKER", content: "wb body")
            ]
            assembly.body = "BODY_MARKER"
            let system = PromptComposer.systemPrompt(
                from: PromptComposer.writingBlocks(assembly)
            )

            let order = [
                "GLOBAL_PRESET_MARKER",
                "SKILL_MARKER",
                "AI_FLAVOR_MARKER",
                "IMITATION_MARKER",
                "WORLDBOOK_MARKER",
                "BODY_MARKER",
            ]
            var cursor = system.startIndex
            for marker in order {
                guard let range = system.range(of: marker, range: cursor..<system.endIndex)
                else {
                    throw Failure(message: "块顺序错：找不到 \(marker) 或其位置在 \(cursor) 之前")
                }
                cursor = range.upperBound
            }
            return "6 个块的先后顺序正确，system \(system.count) 字"
        }

        // 续写只发末尾 N 码点
        check("prompt.tailBody") {
            let body = String(repeating: "字", count: 20_000)
            let tail = PromptComposer.codePointTail(body, limit: 5000)
            try expect(tail.count == 5000, "末尾切片应为 5000，实际 \(tail.count)")
            return "20000 → \(tail.count) 码点"
        }

        // 章节识别分层文法（含中/英/IF/Markdown 标题与误判排除）
        check("chapter.regex") {
            let text = """
            # 序章 归来
            正文段落。
            第一卷 第一章 · 码头
            正文。
            **第二章：谁的错？（上）**
            「第三章不能这样写。」
            第四章还没看完，他便合上了书。
            If he knew the truth
            卷二 暗潮
            番外一 旧梦
            终章 落幕
            IF章 另一种结局
            IF线：分歧点
            IF 2 平行分支
            CHAPTER 5: Dawn
            Chapter Twenty-One: The Return
            Part Three
            Prologue
            ## 自定义分节标题
            一、紧贴正文的列表项不误判

            一、独立成段的中文序号章
            随便一行
            """
            let chapters = ChapterScanner.scan(text)
            let titles = chapters.map(\.title)
            try expect(
                titles == [
                    "序章 归来",
                    "第一卷 第一章 · 码头",
                    "第二章：谁的错？（上）",
                    "卷二 暗潮",
                    "番外一 旧梦",
                    "终章 落幕",
                    "IF章 另一种结局",
                    "IF线：分歧点",
                    "IF 2 平行分支",
                    "CHAPTER 5: Dawn",
                    "Chapter Twenty-One: The Return",
                    "Part Three",
                    "Prologue",
                    "自定义分节标题",
                    "一、独立成段的中文序号章",
                ],
                "章节识别不符预期：\(titles)"
            )
            return titles.joined(separator: " / ")
        }

        // 空结果标记
        check("prompt.markers") {
            try expect(PromptMarkers.noAdditions.rawValue == "[NO_ADDITIONS]",
                       "noAdditions 标记被改动了")
            return PromptMarkers.noAdditions.rawValue
        }

        // JSON 全量备份：解码 → 写盘 → 读回 → 再导出往返
        check("archive.tramaFullImport") {
            let data = try ArchiveFixture.tramaFullBackup()
            let archive = try Archive.openAny(data)
            guard case .full(let backup) = archive else {
                throw Failure(message: "trama-full-backup 应被识别成全量备份")
            }
            try expect(backup.projects.count == 2,
                       "应导入 2 本书，实际 \(backup.projects.count)")

            let first = backup.projects[0]
            let payload = first.payload
            try expect(payload.manuscript.contains("第一章"),
                       "正文没解出来：\(payload.manuscript.prefix(20))")
            let branches = payload.messages.first { $0.id == "m-assistant-1" }
            try expect(branches?.variants.count == 2 && branches?.selectedVariant == 1,
                       "有两个版本的回复应选中第 2 版")
            try expect(payload.requestSnapshots.count == 1
                        && payload.requestSnapshots[0].omittedHistoryMessages == 3,
                       "请求快照没解出来")
            try expect(payload.readerOffset == 12 && payload.readerBookmarkOffset == 34,
                       "阅读位置丢失")
            try expect(payload.enabledUniverseEntryIDs == ["wb-global"],
                       "本书启用的宇宙条目丢失")
            try expect(backup.settings.globalPreset == "FIXTURE_PRESET",
                       "全局预设没导入")
            try expect(backup.settings.skills.count == 1,
                       "技能应 1 个，实际 \(backup.settings.skills.count)")
            try expect(backup.settings.universeEntries.contains { $0.id == "wb-global" },
                       "共享世界书没进宇宙条目")
            try expect(backup.settings.corpusLibraries.contains {
                $0.name == "FIXTURE_CORPUS" && $0.entries.count == 1
            }, "语料库没导入")
            try expect(backup.settings.inputBudgetTokens == 100_000,
                       "输入预算没导入：\(backup.settings.inputBudgetTokens)")

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("selfcheck-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let restored = try Archive.restore(
                backup.projects,
                into: files
            )
            try expect(restored.count == 2, "应落盘 2 本书")
            try expect(files.loadProjects().count == 2, "书架读不回 2 本书")
            try expect(files.loadProjects().contains { $0.title == "旧稿" && $0.isTrashed },
                       "回收站状态没写进去")

            let reloaded = files.loadFullPayload(ArchiveFixture.firstProjectID)
            try expect(reloaded.manuscript == payload.manuscript, "正文写盘后不一致")
            try expect(reloaded.chapters.count == 2,
                       "导入后应扫出 2 章，实际 \(reloaded.chapters.count)")

            let exported = try Archive.makeFullArchive(
                settings: backup.settings,
                projects: backup.projects,
                activeProjectID: backup.activeProjectID
            )
            let reopened = try Archive.readFullBackup(exported)
            try expect(
                reopened.projects[0].narrative?.entityPages.count == 3,
                "导出往返后叙事档案丢失"
            )
            return "2 本 / 正文 \(reloaded.manuscript.count) 字 / 章节 \(reloaded.chapters.count) / 档案 3 页"
        }

        // 覆盖导入同名项目：第二次 restore 必须重写正文页，不能被旧 body.meta 盖住
        check("archive.restoreOverwrite") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("restore-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "restore-book", title: "恢复测试")
            func backup(_ text: String) -> Archive.ProjectBackup {
                Archive.ProjectBackup(
                    project: project,
                    payload: ProjectPayload(manuscript: text),
                    universeEntries: []
                )
            }

            _ = try Archive.restore([backup("第一版正文")], into: files)
            try expect(
                files.loadFullPayload(project.id).manuscript == "第一版正文",
                "首次导入正文不对"
            )
            _ = try Archive.restore([backup("第二版正文")], into: files)
            let overwritten = files.loadFullPayload(project.id)
            try expect(
                overwritten.manuscript == "第二版正文",
                "覆盖导入后仍是旧正文：\(overwritten.manuscript)"
            )
            let payloadURL = files.projectDirectory(project.id)
                .appendingPathComponent("payload.json")
            guard let plainPayload = files.readEncrypted(payloadURL),
                  let storedPayload = try? Archive.jsonDecoder.decode(
                      ProjectPayload.self,
                      from: plainPayload
                  )
            else {
                throw Failure(message: "恢复后的 payload.json 无法解密")
            }
            try expect(
                storedPayload.manuscript.isEmpty,
                "payload.json 不应重复保存正文密文"
            )
            return "覆盖导入重写正文页 ok"
        }

        // 页起点二分定位：非等长分页（代理对缩页）必须按 pageStartOffsets 定位。
        check("store.bodyMetaPageIndex") {
            let meta = FileStore.BodyMeta(
                characterCount: 0,
                utf16Length: 30,
                chapters: [],
                blocks: [],
                pageSize: 12,
                pageCount: 3,
                pageStartOffsets: [0, 10, 21]
            )
            try expect(meta.pageIndex(forUTF16Offset: 0) == 0, "偏移 0 应落在第 0 页")
            try expect(meta.pageIndex(forUTF16Offset: 9) == 0, "偏移 9 应落在第 0 页")
            try expect(meta.pageIndex(forUTF16Offset: 10) == 1, "偏移 10 应落在第 1 页")
            try expect(meta.pageIndex(forUTF16Offset: 20) == 1, "偏移 20 应落在第 1 页")
            try expect(meta.pageIndex(forUTF16Offset: 21) == 2, "偏移 21 应落在第 2 页")
            try expect(meta.pageIndex(forUTF16Offset: 999) == 2, "越界偏移应夹到末页")
            let fallback = FileStore.BodyMeta(
                characterCount: 0,
                utf16Length: 30,
                chapters: [],
                blocks: [],
                pageSize: 10,
                pageCount: 3,
                pageStartOffsets: []
            )
            try expect(
                fallback.pageIndex(forUTF16Offset: 25) == 2,
                "缺页起点时应回退固定页宽"
            )
            return "页起点二分定位 ok"
        }

        // 导入失败必须回滚：旧稿还在，暂存目录不留垃圾
        check("archive.importFailureRollsBack") {
            struct InjectedFailure: Error {}
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rollback-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "rollback-book", title: "回滚测试")
            func backup(_ text: String) -> Archive.ProjectBackup {
                Archive.ProjectBackup(
                    project: project,
                    payload: ProjectPayload(manuscript: text),
                    universeEntries: []
                )
            }
            _ = try Archive.restore([backup("旧稿正文")], into: files)

            var didFail = false
            do {
                _ = try Archive.restore(
                    [backup("新稿正文")],
                    into: files
                ) {
                    throw InjectedFailure()
                }
            } catch let error as ArchiveError {
                guard case .writeFailed = error else { throw error }
                didFail = true
            }
            try expect(didFail, "注入写盘失败后 restore 没有报错")
            let kept = files.loadFullPayload(project.id).manuscript
            try expect(kept == "旧稿正文", "导入失败后旧正文被改坏：\(kept)")
            let staging = root.appendingPathComponent("staging", isDirectory: true)
            let leftovers = (try? FileManager.default.contentsOfDirectory(
                atPath: staging.path
            )) ?? []
            try expect(leftovers.isEmpty, "暂存目录没有清理：\(leftovers)")
            return "失败回滚并清理暂存 ok"
        }

        // 项目 id 会被当成目录名，存档里的路径穿越必须直接拒绝
        check("archive.rejectUnsafeProjectID") {
            let unsafe = Archive.ProjectBackup(
                project: Project(id: "../escape", title: "坏ID"),
                payload: ProjectPayload(manuscript: "正文")
            )
            let data = try Archive.makeProjectArchive([unsafe])
            do {
                _ = try Archive.openAny(data)
            } catch let error as ArchiveError {
                guard case .invalidProjectID = error else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
                return "拒绝 ../escape"
            }
            throw Failure(message: "带路径穿越的项目 id 没有被拒绝")
        }

        // payload 解码失败必须中断整本书导入，禁止以空载荷静默覆盖同名书稿
        check("archive.rejectBrokenPayload") {
            let broken = #"{"format":"trama-project-backup","version":2,"compression":"none","createdAt":1,"payload":{"formatVersion":2,"createdAt":1,"projects":[{"project":{"id":"p1","title":"书","synopsis":"","updatedAt":"2026-01-01T00:00:00Z","revision":0,"branchRootId":"p1","branchOrder":0},"payload":null}]}}"#
            do {
                _ = try Archive.openAny(Data(broken.utf8))
            } catch let error as ArchiveError {
                let text = error.errorDescription ?? ""
                try expect(
                    text.contains("payload") || text.contains("无法解析"),
                    "错误文案没有指出 payload：\(text)"
                )
                return "坏 payload 被拒绝"
            }
            throw Failure(message: "payload 为 null 时仍然导入成功")
        }

        // 存档不含 providers 时，导入后必须保留本机供应方与外观偏好
        check("archive.fullRestoreKeepsLocalSettings") {
            var local = AppSettings(
                providers: [ProviderSetting(kind: .deepseek)]
            )
            local.theme = .dark
            local.lightPaperTheme = .ochreGazette
            local.bodyFontSize = 22
            var imported = AppSettings(providers: [])
            imported.theme = .system
            imported.lightPaperTheme = .oatPaper
            imported.bodyFontSize = 18
            let merged = Archive.mergeSettings(imported, into: local)
            try expect(
                merged.providers.map(\.id) == local.providers.map(\.id),
                "导入后供应方 id 变了，Keychain 里的 Key 会失联"
            )
            try expect(merged.theme == .dark, "主题被存档默认值覆盖")
            try expect(merged.lightPaperTheme == .ochreGazette, "纸感主题被存档默认值覆盖")
            try expect(merged.bodyFontSize == 22, "正文字号被存档默认值覆盖")
            let palettes = LightPaperTheme.allCases.map { EditorialPalette.palette(for: $0) }
            try expect(Set(palettes.map(\.pageLight)).count == 3, "三套浅色纸感主题底色应互异")
            return "供应方与外观偏好保留 ok"
        }

        // 书项目存档没有 settings，全量入口必须拒绝，不能补默认设置后接受。
        check("archive.projectArchiveNotFull") {
            let sample = Archive.ProjectBackup(
                project: Project(id: "p-only", title: "单书"),
                payload: ProjectPayload(manuscript: "正文")
            )
            let data = try Archive.makeProjectArchive([sample])
            do {
                _ = try Archive.readFullBackup(data)
                throw Failure(message: "书项目存档被当成了全量备份")
            } catch let error as ArchiveError {
                guard case .unsupportedFormat = error else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
            }
            return "书项目存档不会被全量入口接受"
        }

        // 全量恢复：外部备份缺少 activeProviderID 时必须保留本机选中的供应方，
        // 避免回退至列表第一项导致切换至未配置 API Key 的服务商。
        check("archive.fullRestoreKeepsActiveProvider") {
            let deepseek = ProviderSetting(kind: .deepseek)
            let openRouter = ProviderSetting(kind: .openRouter)
            var local = AppSettings(providers: [deepseek, openRouter])
            local.activeProviderID = openRouter.id
            // 外部备份形状：不含 providers 与 activeProviderID。
            let imported = AppSettings(providers: [])
            let merged = Archive.mergeSettings(imported, into: local)
            try expect(
                merged.providers.map(\.id) == [deepseek.id, openRouter.id],
                "导入后供应方列表变了"
            )
            try expect(
                merged.activeProviderID == openRouter.id,
                "当前供应方被换成列表第一个：\(merged.activeProviderID)"
            )

            // 存档带了供应方、但选中的那条不存在：回落到本机当前项（它还在列表里）。
            var foreign = AppSettings(providers: [deepseek, openRouter])
            foreign.activeProviderID = "not-in-any-list"
            let kept = Archive.mergeSettings(foreign, into: local)
            try expect(
                kept.activeProviderID == openRouter.id,
                "存档选中项失效时没有回落到本机当前供应方"
            )
            return "active provider 保留本机选择 ok"
        }

        // 外部备份缺少本地独有设置键时解出出厂默认值，合并时不得覆盖本机流式开关、上下文窗口与累计用量。
        check("archive.mergeSettingsKeepsUnmapped") {
            var local = AppSettings(providers: [ProviderSetting(kind: .deepseek)])
            local.streamByDefault = false
            local.contextWindowTokens = 128_000
            local.tokenUsageTotal = 123_456
            local.globalPreset = "LOCAL_PRESET"
            local.enabledUniverseEntryIDs = ["entry-1"]

            var imported = AppSettings(providers: [])
            imported.streamByDefault = true
            imported.contextWindowTokens = 0
            imported.tokenUsageTotal = 0
            imported.globalPreset = "ARCHIVE_PRESET"

            // 备份仅显式包含 globalPreset 键。
            let merged = Archive.mergeSettings(
                imported,
                into: local,
                archivedKeys: ["globalPreset"]
            )
            try expect(merged.globalPreset == "ARCHIVE_PRESET", "存档里有的字段没有导入")
            try expect(!merged.streamByDefault, "流式开关被出厂默认值覆盖")
            try expect(merged.contextWindowTokens == 128_000, "上下文窗口被清零")
            try expect(merged.tokenUsageTotal == 123_456, "累计用量被清零")
            try expect(
                merged.enabledUniverseEntryIDs == ["entry-1"],
                "宇宙启用集合被清空"
            )
            return "缺键设置保留本机值 ok"
        }

        // 本机 settings.json 中单个供应方损坏时，禁止将整组供应方反序列化为空数组：
        // 否则启动后供应方丢失，后续持久化会将空列表写盘。
        check("archive.loadSettingsRecoversProviders") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("settings-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let good = ProviderSetting(kind: .deepseek)
            let broken = ProviderSetting(kind: .openRouter)
            let settingsURL = root.appendingPathComponent("settings.json")
            let encoded = try Archive.jsonEncoder.encode(
                AppSettings(providers: [broken, good])
            )
            let json = try JSONSerialization.jsonObject(with: encoded)
            guard var object = json as? [String: Any],
                  var providers = object["providers"] as? [[String: Any]]
            else { throw Failure(message: "设置 JSON 结构不对") }

            // 一条坏（类型不对）+ 一条好的：整组解码会失败，逐条补解应保住好的。
            providers[0]["temperature"] = "hot"
            object["providers"] = providers
            try JSONSerialization.data(withJSONObject: object)
                .write(to: settingsURL, options: .atomic)
            let recovered = files.loadSettings()
            try expect(
                recovered.providers.map(\.id) == [good.id],
                "坏条目应只丢自己，实际：\(recovered.providers.map(\.id))"
            )
            try expect(recovered.activeProviderID == good.id, "当前供应方没有回落到能解的那条")

            // 全坏：补回出厂供应方。
            providers[1]["temperature"] = "hot"
            object["providers"] = providers
            try JSONSerialization.data(withJSONObject: object)
                .write(to: settingsURL, options: .atomic)
            let fallback = files.loadSettings()
            try expect(!fallback.providers.isEmpty, "全坏时应补回出厂供应方")

            // providers 有效但 activeProviderID 为空串：应规范化为首项。
            providers[0]["temperature"] = 0.2
            providers[1]["temperature"] = 0.2
            object["providers"] = providers
            object["activeProviderID"] = ""
            try JSONSerialization.data(withJSONObject: object)
                .write(to: settingsURL, options: .atomic)
            let normalized = files.loadSettings()
            try expect(
                normalized.providers.map(\.id) == [broken.id, good.id],
                "有效供应方列表应完整保留，实际：\(normalized.providers.map(\.id))"
            )
            try expect(
                normalized.activeProviderID == broken.id,
                "空 activeProviderID 应规范化为首项，实际：\(normalized.activeProviderID)"
            )
            return "单条坏供应方不影响其余条目 / 空 activeProviderID 规范化 ok"
        }

        // 导出前必须检查 payload 状态：损坏或缺页的书稿禁止导出为缺失对话、
        // 世界或正文的不完整备份，避免后续恢复造成数据丢失。
        check("archive.exportRejectsCorruptPayload") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("export-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)

            let corrupt = Project(id: "corrupt-export", title: "坏 payload")
            try files.saveProject(corrupt)
            try files.saveBody("正文还在", chapters: [], projectID: corrupt.id)
            let payloadURL = files.projectDirectory(corrupt.id)
                .appendingPathComponent("payload.json")
            try Data("不是 JSON".utf8).write(to: payloadURL, options: .atomic)
            do {
                _ = try files.loadVerifiedFullPayload(corrupt.id)
                throw Failure(message: "payload 损坏时导出仍然成功")
            } catch let error as FileStore.BodyLoadError {
                guard case .payloadUnavailable = error else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
            }

            let missing = Project(id: "missing-page", title: "缺页")
            try files.saveProject(missing)
            try files.savePayload(ProjectPayload(), projectID: missing.id)
            try files.saveBody(
                String(repeating: "字", count: FileStore.bodyPageSize + 100),
                chapters: [],
                projectID: missing.id
            )
            try FileManager.default.removeItem(
                at: files.projectDirectory(missing.id)
                    .appendingPathComponent("body.pages", isDirectory: true)
                    .appendingPathComponent("0001.bin")
            )
            do {
                _ = try files.loadVerifiedFullPayload(missing.id)
                throw Failure(message: "缺页时导出仍然成功")
            } catch let error as FileStore.BodyLoadError {
                guard case .missingPage(let index) = error, index == 1 else {
                    throw Failure(message: "错误类型不对：\(error)")
                }
            }
            return "损坏 payload / 缺页导出被拒绝 ok"
        }

        // 覆盖导入后，已缓存会话必须替换为磁盘中的最新内容并重置只读状态，防止旧会话
        // 将旧数据写回磁盘，以及阅读页继续持有陈旧的分页缓存。
        check("archive.overwriteRefreshesSession") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("overwrite-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "overwrite-session", title: "覆盖会话")
            try files.saveProject(project)
            try files.savePayload(ProjectPayload(manuscript: "旧稿"), projectID: project.id)
            try files.saveBody("旧稿", chapters: [], projectID: project.id)

            // 模拟「损坏 payload 只读打开」：内存态为空且所有保存入口被拦住。
            let session = ProjectSession(
                project: project,
                payload: ProjectPayload(),
                store: files,
                readOnly: true
            )
            let newText = String(repeating: "新稿段落\n\n", count: 40)
            let replacement = Project(id: project.id, title: project.title)
            _ = try Archive.restore(
                [Archive.ProjectBackup(
                    project: replacement,
                    payload: ProjectPayload(manuscript: newText),
                    universeEntries: []
                )],
                into: files
            )
            let revisionBefore = session.manuscriptRevision
            session.replaceLoadedState(project: replacement, fileStore: files)
            try expect(!session.isReadOnly, "覆盖导入后会话仍是只读")
            try expect(
                session.manuscriptRevision > revisionBefore,
                "覆盖后没有递增 manuscriptRevision，阅读页不会重建分页"
            )
            try expect(
                session.bodyPageCount > 0 && !(session.bodyBlocks ?? []).isEmpty,
                "分页缓存没有换成新稿的块索引"
            )
            session.scheduleSave()
            try expect(session.isDirty, "覆盖后保存入口仍被拦住")
            return "覆盖导入复位会话与分页缓存 ok"
        }

        runArchiveAndStoreChecks()
        runWorldAndWriterChecks()

        lines.append("=== \(failures == 0 ? "ALL PASS" : "\(failures) FAILED") ===")
        for line in lines { print(line) }
        fflush(stdout)
        return failures == 0 ? 0 : 1
    }
}
#endif
