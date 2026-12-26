import CoreContextKit
import CoreLLMKit
#if DEBUG
import CoreModelKit
import CoreTextKit
import Foundation

enum ArchiveChecks {
    static func run() -> [String] {
        var failures: [String] = []
        checkRoundTrip(&failures)
        checkLegacyRejected(&failures)
        checkRestore(&failures)
        checkMergeSettings(&failures)
        checkLoadSettingsRecoversProviders(&failures)
        return failures
    }

    private static func checkRoundTrip(_ failures: inout [String]) {
        let project = Project(title: "Muse 自检书稿", synopsis: "用于存档往返")
        let payload = ProjectPayload(
            manuscript: "第一章 起点\n\n这是正文。",
            chapters: [Chapter(title: "第一章 起点", location: 0)],
            messages: [ChatMessage(role: .user, content: "继续写")],
            continuationAnchor: 5,
            bodyPromptSendWhole: true,
            bodyPromptTailCodePoints: 4_000,
            reFoldBoundary: ReFoldBoundary(
                boundaryTurnIndex: 8,
                stride: 4,
                foldedStepNotes: [0: "已折叠"],
                deduplicatedStubs: [9: "step:2"]
            )
        )
        let backup = Archive.ProjectBackup(project: project, payload: payload)
        let projectFilename = Archive.filename(kind: .project)
        let fullFilename = Archive.filename(kind: .full)
        expect(projectFilename.hasPrefix("muse-project-backup-"), "项目备份文件名前缀应为 muse-project-backup-", &failures)
        expect(fullFilename.hasPrefix("muse-full-backup-"), "全量备份文件名前缀应为 muse-full-backup-", &failures)

        do {
            let data = try Archive.makeProjectArchive([backup])
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            expect(json?["format"] as? String == "muse-project-backup", "项目备份 format 应为 muse-project-backup", &failures)
            let decoded = try Archive.readProjectArchive(data)
            let restored = decoded.projects.first
            expect(restored?.project.id == project.id, "项目 ID 往返不一致", &failures)
            expect(restored?.payload.reFoldBoundary == payload.reFoldBoundary, "ReFold 边界往返不一致", &failures)
            expect(ProjectPayload().bodyPromptTailCodePoints == 4_000, "默认尾段字数应为 4000", &failures)
            expect(restored?.payload.manuscript == payload.manuscript, "正文往返不一致", &failures)
            expect(restored?.payload.continuationAnchor == payload.continuationAnchor, "续写锚点往返不一致", &failures)
            expect(restored?.payload.bodyPromptSendWhole == true, "发送范围往返不一致", &failures)
            expect(restored?.payload.messages.first?.content == "继续写", "对话往返不一致", &failures)

            var settings = AppSettings()
            settings.globalPreset = "自检预设"
            settings.enableRecallTools = false
            let fullData = try Archive.makeFullArchive(
                settings: settings,
                projects: [backup],
                activeProjectID: project.id
            )
            let fullJSON = try JSONSerialization.jsonObject(with: fullData) as? [String: Any]
            expect(fullJSON?["format"] as? String == "muse-full-backup", "全量备份 format 应为 muse-full-backup", &failures)
            let full = try Archive.readFullBackup(fullData)
            expect(full.settings.globalPreset == "自检预设", "设置往返不一致", &failures)
            expect(full.settings.enableRecallTools == false, "工具召回开关往返不一致", &failures)
            expect(full.projects.count == 1 && full.activeProjectID == project.id, "全量备份项目列表往返不一致", &failures)
        } catch {
            failures.append("Muse 存档往返失败：\(error.localizedDescription)")
        }
    }

    private static func checkLegacyRejected(_ failures: inout [String]) {
        let legacy = """
        {"format":"trama-project-backup","version":2,"compression":"none","createdAt":0,"payload":{"formatVersion":2,"createdAt":0,"projects":[]}}
        """
        do {
            _ = try Archive.openAny(Data(legacy.utf8))
            failures.append("Trama 旧格式备份应被拒绝，不应兼容导入")
        } catch let error as ArchiveError {
            if case .unsupportedFormat = error {
                // Expected: Muse only accepts its own formats.
            } else {
                failures.append("旧格式拒绝原因应为 unsupportedFormat，实际 \(error)")
            }
        } catch {
            failures.append("旧格式拒绝抛出非预期错误：\(error.localizedDescription)")
        }
    }

    private static func checkRestore(_ failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("muse-selfcheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileStore(root: root)
        let project = Project(title: "恢复测试")
        let payload = ProjectPayload(manuscript: "第一章 恢复\n\n恢复后的正文。")
        let backup = Archive.ProjectBackup(project: project, payload: payload)
        do {
            let restored = try Archive.restore([backup], into: files)
            expect(restored.first?.title == "恢复测试", "存档恢复应返回项目", &failures)
            let loaded = try files.loadVerifiedFullPayload(project.id)
            expect(loaded.manuscript == payload.manuscript, "存档恢复后正文应保持一致", &failures)
            expect(files.loadProjects().contains(where: { $0.id == project.id }), "存档恢复后应出现在书架列表", &failures)
            let payloadURL = files.projectDirectory(project.id)
                .appendingPathComponent("payload.json")
            if let plain = files.readEncrypted(payloadURL),
               let stored = try? Archive.jsonDecoder.decode(ProjectPayload.self, from: plain) {
                expect(stored.manuscript.isEmpty, "恢复后的 payload.json 不应重复保存正文密文", &failures)
            } else {
                failures.append("恢复后的 payload.json 无法解密")
            }
        } catch {
            failures.append("存档恢复失败：\(error.localizedDescription)")
        }
    }

    private static func checkMergeSettings(_ failures: inout [String]) {
        let localProvider = ProviderSetting(kind: .deepseek)
        var local = AppSettings(providers: [localProvider])
        local.theme = .dark
        local.lightPaperTheme = .ochreGazette
        local.bodyFontSize = 22
        local.streamByDefault = false
        local.globalPreset = "LOCAL_PRESET"

        var imported = AppSettings(providers: [])
        imported.theme = .system
        imported.lightPaperTheme = .oatPaper
        imported.bodyFontSize = 18
        imported.streamByDefault = true
        imported.globalPreset = "ARCHIVE_PRESET"

        let merged = Archive.mergeSettings(imported, into: local, archivedKeys: ["globalPreset"])
        expect(merged.providers.map(\.id) == [localProvider.id], "合并后本机 providers 丢失", &failures)
        expect(merged.theme == .dark, "合并后本机 theme 被覆盖", &failures)
        expect(merged.lightPaperTheme == .ochreGazette, "合并后本机 lightPaperTheme 被覆盖", &failures)
        expect(merged.bodyFontSize == 22, "合并后本机 bodyFontSize 被覆盖", &failures)
        expect(!merged.streamByDefault, "存档未包含的 streamByDefault 应保留本机值", &failures)
        expect(merged.globalPreset == "ARCHIVE_PRESET", "存档显式包含的 globalPreset 应生效", &failures)

        let backup = Archive.ProjectBackup(
            project: Project(title: "Muse 合并"),
            payload: ProjectPayload()
        )
        if let data = try? Archive.makeFullArchive(settings: imported, projects: [backup]),
           let decoded = try? Archive.readFullBackup(data) {
            expect(
                decoded.settingsKeyNames.contains("globalPreset"),
                "settingsKeyNames 应包含存档实际键",
                &failures
            )
        } else {
            failures.append("全量备份 settingsKeyNames 往返失败")
        }
    }

    private static func checkLoadSettingsRecoversProviders(_ failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("muse-settings-selfcheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileStore(root: root)

        let goodID = "provider-good"
        let badID = "provider-bad"
        let goodProvider = ProviderSetting(id: goodID, kind: .deepseek)
        let badProvider = ProviderSetting(id: badID, kind: .openAICompatible)

        var baseline = AppSettings(providers: [badProvider, goodProvider])
        baseline.activeProviderID = badID
        baseline.globalPreset = "自检预设"
        guard var baselineJSON = encodedSettingsJSON(baseline, failures: &failures),
              var rawProviders = (baselineJSON["providers"] as? [Any])?
                  .compactMap({ $0 as? [String: Any] }),
              rawProviders.count == 2
        else {
            failures.append("自检准备 settings.json 失败")
            return
        }

        // 单条坏供应方（temperature 类型错误）：只丢弃坏条目，其余设置完整保留。
        rawProviders[0]["temperature"] = "hot"
        baselineJSON["providers"] = rawProviders
        baselineJSON["globalPreset"] = "自检预订单条损坏"
        writeSettingsJSON(baselineJSON, root: root, failures: &failures)
        let partial = files.loadSettings()
        expect(partial.providers.count == 1, "单条坏供应方应只丢弃坏条目", &failures)
        expect(partial.providers.first?.id == goodID, "单条坏供应方应保留好条目", &failures)
        expect(partial.globalPreset == "自检预订单条损坏", "单条坏供应方应保留 globalPreset", &failures)
        expect(partial.activeProviderID == goodID, "activeProviderID 应回落到好条目", &failures)

        // 全部供应方损坏：补回非空默认供应方，且其它设置不丢失。
        var brokenProviders = rawProviders
        brokenProviders[1]["temperature"] = "hot"
        baselineJSON["providers"] = brokenProviders
        baselineJSON["globalPreset"] = "自检预设全部损坏"
        writeSettingsJSON(baselineJSON, root: root, failures: &failures)
        let allBroken = files.loadSettings()
        expect(!allBroken.providers.isEmpty, "全部供应方损坏应补回非空默认供应方", &failures)
        expect(
            allBroken.providers.count == AppSettings().providers.count,
            "全部供应方损坏应补回完整默认供应方列表",
            &failures
        )
        expect(allBroken.globalPreset == "自检预设全部损坏", "全部供应方损坏应保留 globalPreset", &failures)
        expect(
            allBroken.activeProviderID == allBroken.providers.first?.id,
            "全部供应方损坏时 activeProviderID 应回落到首个默认供应方",
            &failures
        )

        // providers 非空但 activeProviderID 为空：规范化为首个供应方 ID。
        var activeBaseline = AppSettings(providers: [
            goodProvider,
            ProviderSetting(id: "provider-second", kind: .gemini),
        ])
        activeBaseline.activeProviderID = ""
        guard var activeJSON = encodedSettingsJSON(activeBaseline, failures: &failures) else {
            return
        }
        activeJSON["activeProviderID"] = ""
        writeSettingsJSON(activeJSON, root: root, failures: &failures)
        let normalized = files.loadSettings()
        expect(normalized.providers.count == 2, "正常供应方列表应完整保留", &failures)
        expect(
            normalized.activeProviderID == goodID,
            "providers 非空时 activeProviderID 应规范化为首个供应方",
            &failures
        )
    }

    private static func encodedSettingsJSON(
        _ settings: AppSettings,
        failures: inout [String]
    ) -> [String: Any]? {
        do {
            let data = try JSONEncoder().encode(settings)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                failures.append("自检编码 settings.json 未得到 JSON 字典")
                return nil
            }
            return object
        } catch {
            failures.append("自检编码 settings.json 失败：\(error.localizedDescription)")
            return nil
        }
    }

    private static func writeSettingsJSON(
        _ object: [String: Any],
        root: URL,
        failures: inout [String]
    ) {
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            try FileStore(root: root).write(data, to: root.appendingPathComponent("settings.json"))
        } catch {
            failures.append("自检写入 settings.json 失败：\(error.localizedDescription)")
        }
    }

    private static func expect(_ condition: Bool, _ message: String, _ failures: inout [String]) {
        if !condition { failures.append(message) }
    }
}
#endif
