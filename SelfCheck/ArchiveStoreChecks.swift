#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension SelfCheck {
    static func archiveAndStoreCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 导出往返：消息多版本与叙事文风笔记不能丢失
            .concurrent("archive.roundTripVariants") {
                var payload = ProjectPayload()
                var message = ChatMessage(id: "m-roundtrip", role: .assistant, content: "v0")
                message.variants = ["v0", "v1", "v2"]
                message.selectedVariant = 1
                payload.messages = [message]
                var narrative = NarrativeState(storyGraph: StoryGraph.makeInitial())
                narrative.preservedStyle.styleNotes = "STYLE_NOTE"
                let project = Project(id: "roundtrip", title: "往返")
                let backup = Archive.ProjectBackup(
                    project: project,
                    payload: payload,
                    universeEntries: [],
                    narrative: narrative
                )
                let data = try Archive.makeFullArchive(
                    settings: AppSettings(),
                    projects: [backup],
                    activeProjectID: project.id
                )
                let reopened = try Archive.readFullBackup(data)
                let restored = reopened.projects[0].payload
                try SelfCheckRunner.expectEqual(restored.messages.first?.variants, ["v0", "v1", "v2"], "导出后消息版本丢失")
                try SelfCheckRunner.expectEqual(restored.messages.first?.selectedVariant, 1, "导出后选中版本错位")
                try SelfCheckRunner.expectEqual(
                    reopened.projects[0].narrative?.preservedStyle.styleNotes,
                    "STYLE_NOTE",
                    "导出后文风笔记丢失"
                )
                return "消息多版本 / 文风笔记往返 ok"
            },

            // 解码失败需明确指出缺失的具体键名
            .concurrent("archive.decodeDetail") {
                let brokenJSON = #"{"format":"trama-full-backup","version":2,"compression":"none","createdAt":1,"payload":{"formatVersion":2,"createdAt":1,"settings":{},"activeProjectId":""}}"#
                var detail = ""
                try SelfCheckRunner.expectThrows(ArchiveError.self, "缺 projects 的存档不应导入成功") {
                    try Archive.openAny(Data(brokenJSON.utf8))
                } validate: { error in
                    let message = error.errorDescription ?? ""
                    try SelfCheckRunner.expect(
                        message.contains("projects"),
                        "错误信息应带缺失键名 projects，实际：\(message)"
                    )
                    detail = message
                }
                return detail
            },

            // 局部设置备份（仅含可移植键）应可解码，并在合并时保留本机字段
            .concurrent("archive.partialSettingsImport") {
                let partialJSON = """
                {
                  "format": "trama-full-backup",
                  "version": 2,
                  "compression": "none",
                  "createdAt": 1,
                  "payload": {
                    "formatVersion": 2,
                    "createdAt": 1,
                    "settings": {
                      "globalPreset": "PARTIAL_PRESET",
                      "inputBudgetTokens": 65536,
                      "skills": [
                        {
                          "id": "partial-skill",
                          "name": "局部技能",
                          "content": "局部技能内容",
                          "enabled": true
                        }
                      ]
                    },
                    "projects": [],
                    "activeProjectId": ""
                  }
                }
                """
                let backup = try Archive.readFullBackup(Data(partialJSON.utf8))
                try SelfCheckRunner.expect(backup.settings.providers.isEmpty, "缺省 providers 不应生成默认供应方")
                try SelfCheckRunner.expectEqual(backup.settings.globalPreset, "PARTIAL_PRESET", "globalPreset 未解码")
                try SelfCheckRunner.expectEqual(backup.settings.inputBudgetTokens, 65_536, "inputBudgetTokens 未解码")
                try SelfCheckRunner.expectEqual(backup.settings.skills.map(\.id), ["partial-skill"], "skills 未解码")

                let localProvider = ProviderSetting(kind: .deepseek)
                var local = AppSettings(providers: [localProvider])
                local.theme = .dark
                local.streamByDefault = false
                local.globalPreset = "LOCAL_PRESET"
                local.inputBudgetTokens = 12_345

                let merged = Archive.mergeSettings(backup.settings, into: local)
                try SelfCheckRunner.expectEqual(merged.providers.map(\.id), [localProvider.id], "合并后本机 providers 丢失")
                try SelfCheckRunner.expectEqual(merged.theme, .dark, "合并后本机 theme 被覆盖")
                try SelfCheckRunner.expect(merged.streamByDefault, "存档缺省 streamByDefault 应回退出厂默认值")
                try SelfCheckRunner.expectEqual(merged.globalPreset, "PARTIAL_PRESET", "存档 globalPreset 未生效")
                try SelfCheckRunner.expectEqual(merged.inputBudgetTokens, 65_536, "存档 inputBudgetTokens 未生效")
                try SelfCheckRunner.expectEqual(merged.skills.map(\.id), ["partial-skill"], "存档 skills 未生效")
                return "局部设置解码 / 合并保留本机字段 ok"
            },

            // 书稿落盘加密：密文、读回、拒绝旧明文、篡改拒绝
            .concurrent("store.encryption") {
                try SelfCheckRunner.withTempDirectory("enc") { root in
                    let files = FileStore(root: root)
                    let projectID = "enc-fixture"
                    var payload = ProjectPayload()
                    payload.manuscript = "ENCRYPTION_MARKER 正文"
                    try files.savePayload(payload, projectID: projectID)

                    let url = files.projectDirectory(projectID)
                        .appendingPathComponent("payload.json")
                    let sealed = try Data(contentsOf: url)
                    try SelfCheckRunner.expect(PayloadCipher.isEncrypted(sealed), "payload.json 应带加密魔数")
                    try SelfCheckRunner.expect(
                        sealed.range(of: Data("ENCRYPTION_MARKER".utf8)) == nil,
                        "密文里不应出现正文标记"
                    )
                    guard case .loaded(let loaded) = files.loadPayloadResult(projectID) else {
                        throw SelfCheckRunner.Failure(message: "解密读回应成功")
                    }
                    try SelfCheckRunner.expectEqual(loaded.manuscript, payload.manuscript, "解密读回不一致")

                    // 未加密明文按损坏处理且不改写原文件。
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    let plainPayload = try encoder.encode(payload)
                    try plainPayload.write(to: url, options: .atomic)
                    guard case .corrupted = files.loadPayloadResult(projectID) else {
                        throw SelfCheckRunner.Failure(message: "旧明文 payload 应被判定为损坏")
                    }
                    try SelfCheckRunner.expectEqual(try Data(contentsOf: url), plainPayload, "读取失败不应改写明文文件")
                    try sealed.write(to: url, options: .atomic)

                    // 认证标签被篡改后必须解密失败，禁止静默返回错误数据。
                    var tampered = sealed
                    tampered[tampered.count - 1] ^= 0xFF
                    try SelfCheckRunner.expectThrows(Error.self, "被篡改的密文不应解密成功") {
                        try PayloadCipher.open(tampered)
                    }

                    // 正文独立文件：优先于 payload.json 里的旧 manuscript。
                    try files.saveBody(
                        "BODY_MARKER 正文",
                        chapters: [Chapter(title: "第一章", location: 0)],
                        projectID: projectID
                    )
                    let pagesURL = files.projectDirectory(projectID)
                        .appendingPathComponent("body.pages", isDirectory: true)
                    let pageURL = pagesURL.appendingPathComponent("0000.bin")
                    let metaURL = files.projectDirectory(projectID)
                        .appendingPathComponent("body.meta.json")
                    let sealedPage = try Data(contentsOf: pageURL)
                    try SelfCheckRunner.expect(PayloadCipher.isEncrypted(sealedPage), "正文页应带加密魔数")
                    try SelfCheckRunner.expect(
                        sealedPage.range(of: Data("BODY_MARKER".utf8)) == nil,
                        "正文页密文里不应出现正文标记"
                    )
                    let sealedMeta = try Data(contentsOf: metaURL)
                    try SelfCheckRunner.expect(PayloadCipher.isEncrypted(sealedMeta), "body.meta.json 应加密")
                    try SelfCheckRunner.expectEqual(files.loadBodyMeta(projectID)?.pageCount, 1, "页数元数据不对")
                    try SelfCheckRunner.expectEqual(files.loadBodyPage(projectID, index: 0), "BODY_MARKER 正文", "单页解密不一致")
                    let bodyLoaded = try files.loadVerifiedFullPayload(projectID)
                    try SelfCheckRunner.expectEqual(bodyLoaded.manuscript, "BODY_MARKER 正文", "正文文件读回不一致")
                    try SelfCheckRunner.expectEqual(bodyLoaded.chapters.first?.title, "第一章", "章节索引读回不一致")

                    // 缺正文文件时直接按正文缺失处理。
                    try FileManager.default.removeItem(at: pagesURL)
                    try FileManager.default.removeItem(at: metaURL)
                    guard case .missing = files.loadBodyResult(projectID) else {
                        throw SelfCheckRunner.Failure(message: "缺正文页时应报告 missing")
                    }

                    return "落盘密文 / 读回 / 拒绝旧明文 / 篡改拒绝 / 正文独立文件 均通过"
                }
            },

            // 损坏的 payload 禁止作为空书稿处理：以只读模式打开，且阻止任何写盘操作
            .mainActor("store.corruptPayload") {
                try SelfCheckRunner.withTempDirectory("corrupt") { root in
                    let files = FileStore(root: root)
                    let project = Project(id: "corrupt-book", title: "损坏测试")
                    try files.saveProject(project)
                    let payloadURL = files.projectDirectory(project.id)
                        .appendingPathComponent("payload.json")
                    try Data("这不是 JSON".utf8).write(to: payloadURL, options: .atomic)

                    let store = AppStore(fileStore: files)
                    let session = store.openSession(for: project)
                    try SelfCheckRunner.expect(session.isReadOnly, "损坏 payload 应按只读打开")
                    try SelfCheckRunner.expect(
                        store.feedback.errorMessage?.contains("只读") == true,
                        "应上屏只读原因：\(store.feedback.errorMessage ?? "nil")"
                    )

                    let before = try Data(contentsOf: payloadURL)
                    session.conversation.composerDraft = "不应落盘"
                    session.saveNow()
                    let after = try Data(contentsOf: payloadURL)
                    try SelfCheckRunner.expectEqual(before, after, "只读会话不应覆盖 payload.json")
                    return "损坏 payload 只读保护 ok"
                }
            },

            // 生成中断恢复：进程在生成过程中被终止后，下次启动需将消息标记为中断状态。
            .concurrent("generation.recovery") {
                var payload = ProjectPayload()
                payload.generatingMessageID = "msg-1"
                try SelfCheckRunner.expectEqual(payload.recoverInterruptedGeneration(), "msg-1", "未恢复生成中的消息")
                try SelfCheckRunner.expectEqual(payload.generatingMessageID, nil, "generatingMessageID 未清空")
                try SelfCheckRunner.expectEqual(payload.interruptedMessageIDs, ["msg-1"], "中断标记未写入")
                try SelfCheckRunner.expectEqual(payload.recoverInterruptedGeneration(), nil, "没有生成任务时不应重复标记")
                return "生成中断恢复通过"
            },

            // 文本解码、密钥读取边界、分页长度校验与只读窗口折叠
            .mainActor("store.codecCipherAndPagedBodyIntegrity", lane: .serialKeychain) {
                let utf32LEBytes: [UInt8] = [
                    0xFF, 0xFE, 0x00, 0x00,
                    0x41, 0x00, 0x00, 0x00,
                    0x42, 0x00, 0x00, 0x00,
                ]
                try SelfCheckRunner.expectEqual(try TextFileCodec.decode(Data(utf32LEBytes)), "AB", "UTF-32 LE BOM 解码异常")

                let utf32BEBytes: [UInt8] = [
                    0x00, 0x00, 0xFE, 0xFF,
                    0x00, 0x00, 0x00, 0x41,
                    0x00, 0x00, 0x00, 0x42,
                ]
                try SelfCheckRunner.expectEqual(try TextFileCodec.decode(Data(utf32BEBytes)), "AB", "UTF-32 BE BOM 解码异常")

                // PayloadCipher.open 在缺失主密钥时不得创建或写入新密钥。
                let sealed = try PayloadCipher.seal(Data("hello".utf8))
                let previousConfig = StorageRuntime.config
                var isolatedConfig = previousConfig
                isolatedConfig.keychainPayloadService = "com.reylumina.trama.selfcheck.missing.\(UUID().uuidString)"
                StorageRuntime.configure(isolatedConfig)
                defer { StorageRuntime.configure(previousConfig) }

                try SelfCheckRunner.expectThrows(PayloadCipherError.self, "PayloadCipher.open 缺失密钥时应抛 keyUnavailable") {
                    try PayloadCipher.open(sealed)
                } validate: { error in
                    guard case .keyUnavailable = error else {
                        throw SelfCheckRunner.Failure(message: "错误类型不对：\(error)")
                    }
                }
                try SelfCheckRunner.expect(Keychain.payloadKey() == nil, "PayloadCipher.open 不应创建新主密钥")

                return try SelfCheckRunner.withTempDirectory("store-integrity") { root in
                    let files = FileStore(root: root)
                    let projectID = "length-mismatch"
                    let meta = try files.saveBody("第一章 正文", chapters: [], projectID: projectID)
                    var tamperedMeta = meta
                    tamperedMeta.utf16Length += 1
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    let metaURL = files.projectDirectory(projectID).appendingPathComponent("body.meta.json")
                    try files.writeEncrypted(try encoder.encode(tamperedMeta), to: metaURL)
                    guard case .corrupted = files.loadBodyResult(projectID) else {
                        throw SelfCheckRunner.Failure(message: "正文拼回长度不一致时应返回 .corrupted")
                    }

                    // 验证只读折叠窗口不会将文档标脏。
                    let windowProjectID = "window-collapse"
                    let savedMeta = try files.saveBody("第一段\n\n第二段", chapters: [], projectID: windowProjectID)
                    let doc = ManuscriptDocument(
                        projectID: windowProjectID,
                        projectTitle: "窗口测试",
                        store: files,
                        initialManuscript: "",
                        initialChapters: savedMeta.chapters,
                        projectBodyCharacterCount: savedMeta.characterCount,
                        projectBodyUTF16Length: savedMeta.utf16Length,
                        meta: savedMeta
                    )
                    doc.beginWindowedEditing()
                    doc.collapseEditorWindow()
                    try SelfCheckRunner.expect(!doc.bodyDirty, "collapseEditorWindow 不应将未修改正文标脏")
                    try SelfCheckRunner.expect(doc.bodyLoaded, "collapseEditorWindow 后 bodyLoaded 应为 true")
                    return "UTF-32 BOM / open 不建密钥 / 页长度校验 / 窗口只读折叠 均通过"
                }
            },

            // 宇宙条目：全局启用与本书勾选，缺一不可
            .concurrent("universe.enabledGate") {
                var settings = AppSettings()
                settings.universeEntries = [
                    UniverseEntry(id: "on", title: "启用"),
                    UniverseEntry(id: "off", title: "停用", enabled: false),
                ]
                let injected = settings.enabledUniverseEntries(for: ["on", "off", "missing"])
                try SelfCheckRunner.expectEqual(injected.map(\.id), ["on"], "只应注入全局启用且本书勾选的条目")
                try SelfCheckRunner.expect(settings.enabledUniverseEntries(for: []).isEmpty, "本书未勾选时不应注入")
                let entry = UniverseEntry(
                    id: "x",
                    title: "宇宙条目",
                    body: "正文",
                    kind: .worldbook,
                    enabled: false,
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
                let decoded = try Archive.jsonDecoder.decode(
                    UniverseEntry.self,
                    from: try Archive.jsonEncoder.encode(entry)
                )
                try SelfCheckRunner.expectEqual(decoded, entry, "UniverseEntry 应支持 Codable 往返")
                return "宇宙全局启用 / 本书勾选 ok"
            },
        ]
    }
}
#endif
