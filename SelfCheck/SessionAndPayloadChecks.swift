#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreTextKit
import Foundation

extension SelfCheck {
    static func sessionAndPayloadCases() -> [SelfCheckRunner.CheckCase] {
        [
            // JSON 全量备份：解码 → 写盘 → 读回 → 再导出往返
            .concurrent("archive.tramaFullImport") {
                let data = try ArchiveFixture.tramaFullBackup()
                let archive = try Archive.openAny(data)
                guard case .full(let backup) = archive else {
                    throw SelfCheckRunner.Failure(message: "trama-full-backup 应被识别成全量备份")
                }
                try SelfCheckRunner.expectEqual(backup.projects.count, 2, "应导入 2 本书")

                let first = backup.projects[0]
                let payload = first.payload
                try SelfCheckRunner.expect(
                    payload.manuscript.contains("第一章"),
                    "正文没解出来：\(payload.manuscript.prefix(20))"
                )
                let branches = payload.messages.first { $0.id == "m-assistant-1" }
                try SelfCheckRunner.expectEqual(branches?.variants.count, 2, "有两个版本的回复应保留 2 个变体")
                try SelfCheckRunner.expectEqual(branches?.selectedVariant, 1, "有两个版本的回复应选中第 2 版")
                try SelfCheckRunner.expectEqual(payload.enabledUniverseEntryIDs, ["wb-global"], "本书启用的宇宙条目丢失")
                try SelfCheckRunner.expectEqual(backup.settings.globalPreset, "FIXTURE_PRESET", "全局预设没导入")
                try SelfCheckRunner.expectEqual(backup.settings.skills.count, 1, "技能应 1 个")
                try SelfCheckRunner.expect(
                    backup.settings.universeEntries.contains { $0.id == "wb-global" },
                    "共享世界书没进宇宙条目"
                )
                try SelfCheckRunner.expect(
                    backup.settings.corpusLibraries.contains {
                        $0.name == "FIXTURE_CORPUS" && $0.entries.count == 1
                    },
                    "语料库没导入"
                )
                try SelfCheckRunner.expectEqual(backup.settings.inputBudgetTokens, 100_000, "输入预算没导入")

                return try SelfCheckRunner.withTempDirectory("selfcheck") { root in
                    let files = FileStore(root: root)
                    let restored = try Archive.restore(backup.projects, into: files)
                    try SelfCheckRunner.expectEqual(restored.count, 2, "应落盘 2 本书")
                    try SelfCheckRunner.expectEqual(files.loadProjects().count, 2, "书架读不回 2 本书")
                    try SelfCheckRunner.expect(
                        files.loadProjects().contains { $0.title == "旧稿" && $0.isTrashed },
                        "回收站状态没写进去"
                    )

                    let reloaded = try files.loadVerifiedFullPayload(ArchiveFixture.firstProjectID)
                    try SelfCheckRunner.expectEqual(reloaded.manuscript, payload.manuscript, "正文写盘后不一致")
                    try SelfCheckRunner.expectEqual(reloaded.chapters.count, 2, "导入后应扫出 2 章")

                    let exported = try Archive.makeFullArchive(
                        settings: backup.settings,
                        projects: backup.projects,
                        activeProjectID: backup.activeProjectID
                    )
                    let reopened = try Archive.readFullBackup(exported)
                    try SelfCheckRunner.expectEqual(
                        reopened.projects[0].narrative?.entityPages.count,
                        3,
                        "导出往返后叙事档案丢失"
                    )
                    return "2 本 / 正文 \(reloaded.manuscript.count) 字 / 章节 \(reloaded.chapters.count) / 档案 3 页"
                }
            },

            // 覆盖导入同名项目：第二次 restore 必须重写正文页，不能被旧 body.meta 盖住
            .concurrent("archive.restoreOverwrite") {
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
                    try SelfCheckRunner.expectEqual(
                        try files.loadVerifiedFullPayload(project.id).manuscript,
                        "第一版正文",
                        "首次导入正文不对"
                    )
                    _ = try Archive.restore([backup("第二版正文")], into: files)
                    let overwritten = try files.loadVerifiedFullPayload(project.id)
                    try SelfCheckRunner.expectEqual(overwritten.manuscript, "第二版正文", "覆盖导入后仍是旧正文")
                    let payloadURL = files.projectDirectory(project.id)
                        .appendingPathComponent("payload.json")
                    guard case .loaded(let plainPayload) = files.readEncryptedResult(payloadURL) else {
                        throw SelfCheckRunner.Failure(message: "恢复后的 payload.json 无法解密")
                    }
                    let storedPayload = try Archive.jsonDecoder.decode(ProjectPayload.self, from: plainPayload)
                    try SelfCheckRunner.expect(storedPayload.manuscript.isEmpty, "payload.json 不应重复保存正文密文")
                    return "覆盖导入重写正文页 ok"
                }
            },

            // 页起点二分定位：非等长分页（代理对缩页）必须按 pageStartOffsets 定位。
            .concurrent("store.bodyMetaPageIndex") {
                let meta = FileStore.BodyMeta(
                    characterCount: 0,
                    utf16Length: 30,
                    chapters: [],
                    blocks: [],
                    pageSize: 12,
                    pageCount: 3,
                    pageStartOffsets: [0, 10, 21]
                )
                try SelfCheckRunner.expectEqual(meta.pageIndex(forUTF16Offset: 0), 0, "偏移 0 应落在第 0 页")
                try SelfCheckRunner.expectEqual(meta.pageIndex(forUTF16Offset: 9), 0, "偏移 9 应落在第 0 页")
                try SelfCheckRunner.expectEqual(meta.pageIndex(forUTF16Offset: 10), 1, "偏移 10 应落在第 1 页")
                try SelfCheckRunner.expectEqual(meta.pageIndex(forUTF16Offset: 20), 1, "偏移 20 应落在第 1 页")
                try SelfCheckRunner.expectEqual(meta.pageIndex(forUTF16Offset: 21), 2, "偏移 21 应落在第 2 页")
                try SelfCheckRunner.expectEqual(meta.pageIndex(forUTF16Offset: 999), 2, "越界偏移应夹到末页")
                let fallback = FileStore.BodyMeta(
                    characterCount: 0,
                    utf16Length: 30,
                    chapters: [],
                    blocks: [],
                    pageSize: 10,
                    pageCount: 3,
                    pageStartOffsets: []
                )
                try SelfCheckRunner.expectEqual(fallback.pageIndex(forUTF16Offset: 25), 2, "缺页起点时应回退固定页宽")
                return "页起点二分定位 ok"
            },

            // 导入失败须回滚：保留旧稿，清理暂存目录。
            .concurrent("archive.importFailureRollsBack") {
                try SelfCheckRunner.withTempDirectory("rollback") { root in
                    let files = FileStore(root: root)
                    let project = Project(id: "rollback-book", title: "回滚测试")
                    let initialBackup = Archive.ProjectBackup(
                        project: project,
                        payload: ProjectPayload(manuscript: "旧稿正文"),
                        universeEntries: []
                    )
                    _ = try Archive.restore([initialBackup], into: files)

                    let badProject = Project(id: "../invalid", title: "坏项目")
                    let badBackup = Archive.ProjectBackup(
                        project: badProject,
                        payload: ProjectPayload(manuscript: "新稿正文"),
                        universeEntries: []
                    )
                    try SelfCheckRunner.expectThrows(ArchiveError.self, "非法项目 ID 应触发失败并保持旧稿完整") {
                        try Archive.restore([badBackup], into: files)
                    } validate: { error in
                        guard case .invalidProjectID = error else {
                            throw SelfCheckRunner.Failure(message: "错误类型不对：\(error)")
                        }
                    }

                    let kept = try files.loadVerifiedFullPayload(project.id).manuscript
                    try SelfCheckRunner.expectEqual(kept, "旧稿正文", "导入失败后旧正文被改坏")
                    let staging = root.appendingPathComponent("staging", isDirectory: true)
                    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
                    try SelfCheckRunner.expect(leftovers.isEmpty, "暂存目录没有清理：\(leftovers)")
                    return "失败回滚并清理暂存 ok"
                }
            },

            // 项目 id 会被当成目录名，存档里的路径穿越必须直接拒绝
            .concurrent("archive.rejectUnsafeProjectID") {
                let unsafe = Archive.ProjectBackup(
                    project: Project(id: "../escape", title: "坏ID"),
                    payload: ProjectPayload(manuscript: "正文")
                )
                let data = try Archive.makeProjectArchive([unsafe])
                try SelfCheckRunner.expectThrows(ArchiveError.self, "带路径穿越的项目 id 没有被拒绝") {
                    try Archive.openAny(data)
                } validate: { error in
                    guard case .invalidProjectID = error else {
                        throw SelfCheckRunner.Failure(message: "错误类型不对：\(error)")
                    }
                }
                return "拒绝 ../escape"
            },

            // payload 解码失败必须中断整本书导入，禁止以空载荷静默覆盖同名书稿
            .concurrent("archive.rejectBrokenPayload") {
                let broken = #"{"format":"trama-project-backup","version":2,"compression":"none","createdAt":1,"payload":{"formatVersion":2,"createdAt":1,"projects":[{"project":{"id":"p1","title":"书","synopsis":"","updatedAt":"2026-01-01T00:00:00Z","revision":0,"branchRootId":"p1","branchOrder":0},"payload":null}]}}"#
                try SelfCheckRunner.expectThrows(ArchiveError.self, "payload 为 null 时仍然导入成功") {
                    try Archive.openAny(Data(broken.utf8))
                } validate: { error in
                    let text = error.errorDescription ?? ""
                    try SelfCheckRunner.expect(
                        text.contains("payload") || text.contains("无法解析"),
                        "错误文案没有指出 payload：\(text)"
                    )
                }
                return "坏 payload 被拒绝"
            },

            // 存档含或不含 providers 时，导入后必须保留本机供应方 ID（保护 Keychain 索引）与外观偏好
            .concurrent("archive.fullRestoreKeepsLocalSettings") {
                try SelfCheckArchiveHelpers.verifyMergeSettingsPreservesLocal(
                    localProviderID: "local-ds",
                    foreignProviderID: "backup-other",
                    makeSettings: { providers, activeID, theme, paper, fontSize, stream, preset in
                        var s = AppSettings(providers: providers)
                        if let activeID { s.activeProviderID = activeID }
                        s.theme = theme
                        s.lightPaperTheme = paper
                        s.bodyFontSize = fontSize
                        s.streamByDefault = stream
                        s.globalPreset = preset
                        return s
                    },
                    merge: { Archive.mergeSettings($0, into: $1) },
                    extract: {
                        SelfCheckArchiveHelpers.SettingsMergeExpectation(
                            providerIDs: $0.providers.map(\.id),
                            activeProviderID: $0.activeProviderID,
                            theme: $0.theme,
                            lightPaperTheme: $0.lightPaperTheme,
                            bodyFontSize: $0.bodyFontSize,
                            streamByDefault: $0.streamByDefault,
                            globalPreset: $0.globalPreset
                        )
                    }
                ) { _ throws(SelfCheckRunner.Failure) in
                    let palettes = LightPaperTheme.allCases.map { EditorialPalette.palette(for: $0) }
                    try SelfCheckRunner.expectEqual(
                        Set(palettes.map(\.pageLight)).count,
                        3,
                        "三套浅色纸感主题底色应互异"
                    )
                }
                return "供应方与外观偏好保留 ok"
            },

            // 书项目存档没有 settings，全量入口必须拒绝，不能补默认设置后接受。
            .concurrent("archive.projectArchiveNotFull") {
                let sample = Archive.ProjectBackup(
                    project: Project(id: "p-only", title: "单书"),
                    payload: ProjectPayload(manuscript: "正文")
                )
                let data = try Archive.makeProjectArchive([sample])
                try SelfCheckRunner.expectThrows(ArchiveError.self, "书项目存档被当成了全量备份") {
                    try Archive.readFullBackup(data)
                } validate: { error in
                    guard case .unsupportedFormat = error else {
                        throw SelfCheckRunner.Failure(message: "错误类型不对：\(error)")
                    }
                }
                return "书项目存档不会被全量入口接受"
            },

            // 外部备份缺 activeProviderID 时保留本机选中服务商
            .concurrent("archive.fullRestoreKeepsActiveProvider") {
                let deepseek = ProviderSetting(kind: .deepseek)
                let openRouter = ProviderSetting(kind: .openRouter)
                var local = AppSettings(providers: [deepseek, openRouter])
                local.activeProviderID = openRouter.id
                let imported = AppSettings(providers: [])
                let merged = Archive.mergeSettings(imported, into: local)
                try SelfCheckRunner.expectEqual(
                    merged.providers.map(\.id),
                    [deepseek.id, openRouter.id],
                    "导入后供应方列表变了"
                )
                try SelfCheckRunner.expectEqual(
                    merged.activeProviderID,
                    openRouter.id,
                    "当前供应方被换成列表第一个"
                )

                var foreign = AppSettings(providers: [deepseek, openRouter])
                foreign.activeProviderID = "not-in-any-list"
                let kept = Archive.mergeSettings(foreign, into: local)
                try SelfCheckRunner.expectEqual(
                    kept.activeProviderID,
                    openRouter.id,
                    "存档选中项失效时没有回落到本机当前供应方"
                )
                return "active provider 保留本机选择 ok"
            },

            // 本机 settings.json 解码失败时直接回落默认设置。
            .concurrent("archive.loadSettingsFallsBackOnCorrupt") {
                try SelfCheckArchiveHelpers.verifyLoadSettingsFallsBackOnCorrupt(
                    prefix: "settings",
                    defaultPreset: AppSettings().globalPreset,
                    makeActiveEmptyBaseline: { providers in
                        var s = AppSettings(providers: providers)
                        s.activeProviderID = ""
                        return s
                    },
                    loadSettings: { $0.loadSettings() },
                    extract: {
                        SelfCheckArchiveHelpers.LoadedSettingsExpectation(
                            providerIDs: $0.providers.map(\.id),
                            providerKinds: $0.providers.map(\.kind),
                            activeProviderID: $0.activeProviderID,
                            globalPreset: $0.globalPreset
                        )
                    }
                )
                return "畸形设置回落默认值 / 空 activeProviderID 规范化 ok"
            },

            // 导出前校验 payload 完整性，损坏或缺页禁止导出
            .concurrent("archive.exportRejectsCorruptPayload") {
                try SelfCheckRunner.withTempDirectory("export") { root in
                    let files = FileStore(root: root)

                    let corrupt = Project(id: "corrupt-export", title: "坏 payload")
                    try files.saveProject(corrupt)
                    try files.saveBody("正文还在", chapters: [], projectID: corrupt.id)
                    let payloadURL = files.projectDirectory(corrupt.id)
                        .appendingPathComponent("payload.json")
                    try Data("不是 JSON".utf8).write(to: payloadURL, options: .atomic)
                    try SelfCheckRunner.expectThrows(FileStore.BodyLoadError.self, "payload 损坏时导出仍然成功") {
                        try files.loadVerifiedFullPayload(corrupt.id)
                    } validate: { error in
                        guard case .payloadUnavailable = error else {
                            throw SelfCheckRunner.Failure(message: "错误类型不对：\(error)")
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
                    try SelfCheckRunner.expectThrows(FileStore.BodyLoadError.self, "缺页时导出仍然成功") {
                        try files.loadVerifiedFullPayload(missing.id)
                    } validate: { error in
                        guard case .missingPage(let index) = error, index == 1 else {
                            throw SelfCheckRunner.Failure(message: "错误类型不对：\(error)")
                        }
                    }
                    return "损坏 payload / 缺页导出被拒绝 ok"
                }
            },

            // 覆盖导入后刷新已缓存会话并重置只读态
            .mainActor("archive.overwriteRefreshesSession") {
                try SelfCheckRunner.withTempDirectory("overwrite") { root in
                    let files = FileStore(root: root)
                    let project = Project(id: "overwrite-session", title: "覆盖会话")
                    try files.saveProject(project)
                    try files.savePayload(ProjectPayload(manuscript: "旧稿"), projectID: project.id)
                    try files.saveBody("旧稿", chapters: [], projectID: project.id)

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
                    try SelfCheckRunner.expect(!session.isReadOnly, "覆盖导入后会话仍是只读")
                    try SelfCheckRunner.expect(
                        session.manuscriptRevision > revisionBefore,
                        "覆盖后没有递增 manuscriptRevision，阅读页不会重建分页"
                    )
                    try SelfCheckRunner.expect(
                        session.bodyPageCount > 0 && !(session.bodyBlocks ?? []).isEmpty,
                        "分页缓存没有换成新稿的块索引"
                    )
                    session.scheduleSave()
                    try SelfCheckRunner.expect(session.isDirty, "覆盖后保存入口仍被拦住")
                    return "覆盖导入复位会话与分页缓存 ok"
                }
            },

            .mainActor("manuscriptDoc.windowTailAppendAndUndoPreserveWindow") {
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
                    try SelfCheckRunner.expect(session.manuscriptDoc.isWindowEditing, "应进入尾部窗口编辑模式")
                    let windowStartBefore = session.manuscriptDoc.editorWindowStart
                    let lenBefore = session.manuscriptLength

                    let receipt = session.appendToManuscript("新追加的尾段。")
                    try SelfCheckRunner.expect(session.manuscriptDoc.isWindowEditing, "尾页追加不应坍缩编辑器窗口")
                    try SelfCheckRunner.expectEqual(session.manuscriptDoc.editorWindowStart, windowStartBefore, "窗口起点不应变化")
                    try SelfCheckRunner.expect(session.manuscriptLength > lenBefore, "全文长度应增长")
                    try SelfCheckRunner.expect(session.editorText.hasSuffix("新追加的尾段。"), "窗口文本末尾应包含新段")
                    try SelfCheckRunner.expectEqual(receipt.location, lenBefore, "撤销凭据应指向追加前末尾")

                    let undone = session.undoLastBodyAppend()
                    try SelfCheckRunner.expect(undone != nil, "窗口内撤销末尾追加应成功")
                    try SelfCheckRunner.expect(session.manuscriptDoc.isWindowEditing, "窗口内撤销不应坍缩编辑器窗口")
                    try SelfCheckRunner.expectEqual(session.manuscriptLength, lenBefore, "撤销后全文长度应还原")
                    return "尾部窗口追加与撤销保持窗口态 ok"
                }
            },

            .mainActor("session.composedConversationAndStreamingOwnership") {
                try SelfCheckRunner.withTempDirectory("trama-composed-session") { root in
                    let files = FileStore(root: root)
                    let project = Project(title: "组合会话")
                    let session = ProjectSession(project: project, payload: ProjectPayload(), store: files)
                    _ = session.conversation.addUserMessage("你好")
                    try SelfCheckRunner.expectEqual(session.conversation.messages.count, 1, "ConversationStore 应持有消息")
                    try SelfCheckRunner.expect(!session.isStreaming, "初始状态不应处于流式中")
                    try SelfCheckRunner.expect(!session.streaming.isGenerating, "StreamingRunEngine 初始应为空闲")
                    return "ConversationStore/StreamingRunEngine 所有权 ok"
                }
            },

            .concurrent("body.surrogatePairBoundaryRewritePreservesText") {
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
                    try SelfCheckRunner.expectEqual(verified.manuscript, updated, "替换页边界代理对后全文不一致")
                    return "代理对页边界改写完整 ok"
                }
            },
        ]
    }
}
#endif
