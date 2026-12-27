#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runSessionAndPayloadChecks() {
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

            return try SelfCheckRunner.withTempDirectory("selfcheck") { root in
                let files = FileStore(root: root)
                let restored = try Archive.restore(
                    backup.projects,
                    into: files
                )
                try expect(restored.count == 2, "应落盘 2 本书")
                try expect(files.loadProjects().count == 2, "书架读不回 2 本书")
                try expect(files.loadProjects().contains { $0.title == "旧稿" && $0.isTrashed },
                           "回收站状态没写进去")

                let reloaded = try files.loadVerifiedFullPayload(ArchiveFixture.firstProjectID)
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
        }

        // 覆盖导入同名项目：第二次 restore 必须重写正文页，不能被旧 body.meta 盖住
        check("archive.restoreOverwrite") {
            try SelfCheckRunner.withTempDirectory("restore") { root in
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
                    try files.loadVerifiedFullPayload(project.id).manuscript == "第一版正文",
                    "首次导入正文不对"
                )
                _ = try Archive.restore([backup("第二版正文")], into: files)
                let overwritten = try files.loadVerifiedFullPayload(project.id)
                try expect(
                    overwritten.manuscript == "第二版正文",
                    "覆盖导入后仍是旧正文：\(overwritten.manuscript)"
                )
                let payloadURL = files.projectDirectory(project.id)
                    .appendingPathComponent("payload.json")
                guard case .loaded(let plainPayload) = files.readEncryptedResult(payloadURL),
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

        // 导入失败须回滚：保留旧稿，清理暂存目录。
        check("archive.importFailureRollsBack") {
            struct InjectedFailure: Error {}
            return try SelfCheckRunner.withTempDirectory("rollback") { root in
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
                    let badProject = Project(id: "../invalid", title: "坏项目")
                    let badBackup = Archive.ProjectBackup(
                        project: badProject,
                        payload: ProjectPayload(manuscript: "新稿正文"),
                        universeEntries: []
                    )
                    _ = try Archive.restore([badBackup], into: files)
                } catch let error as ArchiveError {
                    guard case .invalidProjectID = error else { throw error }
                    didFail = true
                }
                try expect(didFail, "非法项目 ID 应触发失败并保持旧稿完整")
                let kept = try files.loadVerifiedFullPayload(project.id).manuscript
                try expect(kept == "旧稿正文", "导入失败后旧正文被改坏：\(kept)")
                let staging = root.appendingPathComponent("staging", isDirectory: true)
                let leftovers = (try? FileManager.default.contentsOfDirectory(
                    atPath: staging.path
                )) ?? []
                try expect(leftovers.isEmpty, "暂存目录没有清理：\(leftovers)")
                return "失败回滚并清理暂存 ok"
            }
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

        // 存档含或不含 providers 时，导入后必须保留本机供应方 ID（保护 Keychain 索引）与外观偏好
        check("archive.fullRestoreKeepsLocalSettings") {
            let localProvider = ProviderSetting(id: "local-ds", kind: .deepseek)
            var local = AppSettings(providers: [localProvider])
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
            var importedWithForeign = imported
            importedWithForeign.providers = [ProviderSetting(id: "backup-other", kind: .openRouter)]
            importedWithForeign.activeProviderID = "backup-other"
            let mergedForeign = Archive.mergeSettings(importedWithForeign, into: local)
            try expect(
                mergedForeign.providers.map(\.id) == ["local-ds"],
                "存档含非空 providers 时覆盖了本机供应方 id"
            )
            try expect(
                mergedForeign.activeProviderID == "local-ds",
                "合并后 activeProviderID 未保持在本机供应方集合内"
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

        // 外部备份缺 activeProviderID 时保留本机选中服务商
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

            // 存档含供应方但选中项不存在时，回落至本机当前项（若仍在列表中）。
            var foreign = AppSettings(providers: [deepseek, openRouter])
            foreign.activeProviderID = "not-in-any-list"
            let kept = Archive.mergeSettings(foreign, into: local)
            try expect(
                kept.activeProviderID == openRouter.id,
                "存档选中项失效时没有回落到本机当前供应方"
            )
            return "active provider 保留本机选择 ok"
        }

        // 本机 settings.json 解码失败时直接回落默认设置。
        check("archive.loadSettingsFallsBackOnCorrupt") {
            try SelfCheckRunner.withTempDirectory("settings") { root in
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

                // 单条类型错误即整份设置解码失败，回落默认设置。
                providers[0]["temperature"] = "hot"
                object["providers"] = providers
                try JSONSerialization.data(withJSONObject: object)
                    .write(to: settingsURL, options: .atomic)
                let corrupted = files.loadSettings()
                try expect(
                    corrupted.providers.map(\.kind) == ProviderKind.allCases,
                    "畸形供应方应使整份设置回退出厂默认值"
                )
                try expect(
                    corrupted.activeProviderID == corrupted.providers.first?.id,
                    "回退后当前供应方应指向首个默认供应方"
                )

                // 全部损坏时同样回退出厂默认值。
                providers[1]["temperature"] = "hot"
                object["providers"] = providers
                try JSONSerialization.data(withJSONObject: object)
                    .write(to: settingsURL, options: .atomic)
                let fallback = files.loadSettings()
                try expect(
                    fallback.providers.map(\.kind) == ProviderKind.allCases,
                    "全坏时应回退出厂默认供应方"
                )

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
                return "畸形设置回落默认值 / 空 activeProviderID 规范化 ok"
            }
        }

        // 导出前校验 payload 完整性，损坏或缺页禁止导出
        check("archive.exportRejectsCorruptPayload") {
            try SelfCheckRunner.withTempDirectory("export") { root in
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
        }

        // 覆盖导入后刷新已缓存会话并重置只读态
        check("archive.overwriteRefreshesSession") {
            try SelfCheckRunner.withTempDirectory("overwrite") { root in
                let files = FileStore(root: root)
                let project = Project(id: "overwrite-session", title: "覆盖会话")
                try files.saveProject(project)
                try files.savePayload(ProjectPayload(manuscript: "旧稿"), projectID: project.id)
                try files.saveBody("旧稿", chapters: [], projectID: project.id)

                // 模拟「损坏 payload 只读打开」：内存态为空，且所有保存入口均被拦截。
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
        }

        check("manuscriptDoc.windowTailAppendAndUndoPreserveWindow") {
            try SelfCheckRunner.withTempDirectory("trama-window-tail") { root in
                let files = FileStore(root: root)
                let project = Project(title: "窗口尾追加")
                try files.saveProject(project)
                let body = (0..<40).map { "第\($0 + 1)段正文内容，用于生成足够多的分页。" }.joined(separator: "\n\n")
                _ = try files.saveBody(body, chapters: [], projectID: project.id)
                var diskPayload = ProjectPayload()
                diskPayload.manuscript = ""
                try files.savePayload(diskPayload, projectID: project.id)

                let session = ProjectSession(project: project, payload: diskPayload, store: files)
                session.beginWindowedEditing()
                try expect(session.manuscriptDoc.isWindowEditing, "应进入尾部窗口编辑模式")
                let windowStartBefore = session.manuscriptDoc.editorWindowStart
                let lenBefore = session.manuscriptLength

                let receipt = session.appendToManuscript("新追加的尾段。")
                try expect(session.manuscriptDoc.isWindowEditing, "尾页追加不应坍缩编辑器窗口")
                try expect(session.manuscriptDoc.editorWindowStart == windowStartBefore, "窗口起点不应变化")
                try expect(session.manuscriptLength > lenBefore, "全文长度应增长")
                try expect(session.editorText.hasSuffix("新追加的尾段。"), "窗口文本末尾应包含新段")
                try expect(receipt.location == lenBefore, "撤销凭据应指向追加前末尾")

                let undone = session.undoLastBodyAppend()
                try expect(undone != nil, "窗口内撤销末尾追加应成功")
                try expect(session.manuscriptDoc.isWindowEditing, "窗口内撤销不应坍缩编辑器窗口")
                try expect(session.manuscriptLength == lenBefore, "撤销后全文长度应还原")
                return "尾部窗口追加与撤销保持窗口态 ok"
            }
        }

        check("session.composedConversationAndStreamingOwnership") {
            try SelfCheckRunner.withTempDirectory("trama-composed-session") { root in
                let files = FileStore(root: root)
                let project = Project(title: "组合会话")
                let session = ProjectSession(project: project, payload: ProjectPayload(), store: files)
                _ = session.conversation.addUserMessage("你好")
                try expect(session.conversation.messages.count == 1, "ConversationStore 应持有消息")
                try expect(!session.isStreaming, "初始状态不应处于流式中")
                try expect(!session.streaming.isGenerating, "StreamingRunEngine 初始应为空闲")
                return "ConversationStore/StreamingRunEngine 所有权 ok"
            }
        }

        check("body.surrogatePairBoundaryRewritePreservesText") {
            try SelfCheckRunner.withTempDirectory("trama-surrogate-boundary") { root in
                let files = FileStore(root: root)
                let project = Project(title: "代理对跨页边界")
                try files.saveProject(project)
                let prefix = String(repeating: "a", count: FileStore.bodyPageSize - 1)
                let initial = prefix + "𐐷" + String(repeating: "b", count: 500)
                let updated = prefix + "X" + String(repeating: "b", count: 500)

                var payload = ProjectPayload()
                payload.manuscript = ""
                try files.savePayload(payload, projectID: project.id)
                _ = try files.saveBody(initial, chapters: [], projectID: project.id, changedFromPage: 0)
                // 模拟 changedPageIndex 仅从第 1 页开始写入时，saveBody 必须回退重写第 0 页。
                _ = try files.saveBody(updated, chapters: [], projectID: project.id, changedFromPage: 1)

                let verified = try files.loadVerifiedFullPayload(project.id, as: ProjectPayload.self)
                try expect(verified.manuscript == updated, "替换页边界代理对后全文不一致")
                return "代理对页边界改写完整 ok"
            }
        }

        runArchiveAndStoreChecks()
    }
}
#endif
