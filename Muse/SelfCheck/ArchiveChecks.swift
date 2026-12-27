#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreTextKit
import Foundation

enum ArchiveChecks {
    @MainActor
    static func registerAll() {
        SelfCheckRunner.check("archive.roundTrip") {
            try checkRoundTrip()
            return "项目与全量存档往返通过"
        }
        SelfCheckRunner.check("archive.unsupportedFormatRejected") {
            try checkUnsupportedFormatRejected()
            return "不支持格式存档拒绝通过"
        }
        SelfCheckRunner.check("archive.restore") {
            try checkRestore()
            return "存档恢复与去重落盘通过"
        }
        SelfCheckRunner.check("archive.mergeSettings") {
            try checkMergeSettings()
            return "设置合并保留本机字段通过"
        }
        SelfCheckRunner.check("archive.loadSettingsFallsBackOnCorrupt") {
            try checkLoadSettingsFallsBackOnCorrupt()
            return "损坏设置回退与 activeProvider 规范化通过"
        }
    }

    private static func checkRoundTrip() throws {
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
        try SelfCheckRunner.expect(projectFilename.hasPrefix("muse-project-backup-"), "项目备份文件名前缀应为 muse-project-backup-")
        try SelfCheckRunner.expect(fullFilename.hasPrefix("muse-full-backup-"), "全量备份文件名前缀应为 muse-full-backup-")

        let data = try Archive.makeProjectArchive([backup])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        try SelfCheckRunner.expectEqual(json?["format"] as? String, "muse-project-backup", "项目备份 format 应为 muse-project-backup")
        let decoded = try Archive.readProjectArchive(data)
        let restored = decoded.projects.first
        try SelfCheckRunner.expectEqual(restored?.project.id, project.id, "项目 ID 往返不一致")
        try SelfCheckRunner.expectEqual(restored?.payload.reFoldBoundary, payload.reFoldBoundary, "ReFold 边界往返不一致")
        try SelfCheckRunner.expectEqual(ProjectPayload().bodyPromptTailCodePoints, 4_000, "默认尾段字数应为 4000")
        try SelfCheckRunner.expectEqual(restored?.payload.manuscript, payload.manuscript, "正文往返不一致")
        try SelfCheckRunner.expectEqual(restored?.payload.continuationAnchor, payload.continuationAnchor, "续写锚点往返不一致")
        try SelfCheckRunner.expectEqual(restored?.payload.bodyPromptSendWhole, true, "发送范围往返不一致")
        try SelfCheckRunner.expectEqual(restored?.payload.messages.first?.content, "继续写", "对话往返不一致")

        var settings = AppSettings()
        settings.globalPreset = "自检预设"
        settings.enableRecallTools = false
        let fullData = try Archive.makeFullArchive(
            settings: settings,
            projects: [backup],
            activeProjectID: project.id
        )
        let fullJSON = try JSONSerialization.jsonObject(with: fullData) as? [String: Any]
        try SelfCheckRunner.expectEqual(fullJSON?["format"] as? String, "muse-full-backup", "全量备份 format 应为 muse-full-backup")
        let full = try Archive.readFullBackup(fullData)
        try SelfCheckRunner.expectEqual(full.settings.globalPreset, "自检预设", "设置往返不一致")
        try SelfCheckRunner.expectEqual(full.settings.enableRecallTools, false, "工具召回开关往返不一致")
        try SelfCheckRunner.expect(full.projects.count == 1 && full.activeProjectID == project.id, "全量备份项目列表往返不一致")
    }

    private static func checkUnsupportedFormatRejected() throws {
        let unsupported = """
        {"format":"trama-project-backup","version":2,"compression":"none","createdAt":0,"payload":{"formatVersion":2,"createdAt":0,"projects":[]}}
        """
        try SelfCheckRunner.expectThrows(ArchiveError.self, "Trama 格式备份应被拒绝") {
            try Archive.openAny(Data(unsupported.utf8))
        } validate: { error in
            guard case .unsupportedFormat = error else {
                throw SelfCheckRunner.Failure(message: "拒绝原因应为 unsupportedFormat，实际 \(error)")
            }
        }
    }

    private static func checkRestore() throws {
        try SelfCheckRunner.withTempDirectory("muse-selfcheck") { root in
            let files = FileStore(root: root)
            let project = Project(title: "恢复测试")
            let payload = ProjectPayload(manuscript: "第一章 恢复\n\n恢复后的正文。")
            let backup = Archive.ProjectBackup(project: project, payload: payload)
            let restored = try Archive.restore([backup], into: files)
            try SelfCheckRunner.expectEqual(restored.first?.title, "恢复测试", "存档恢复应返回项目")
            let loaded = try files.loadVerifiedFullPayload(project.id)
            try SelfCheckRunner.expectEqual(loaded.manuscript, payload.manuscript, "存档恢复后正文应保持一致")
            try SelfCheckRunner.expect(files.loadProjects().contains(where: { $0.id == project.id }), "存档恢复后应出现在书架列表")
            let payloadURL = files.projectDirectory(project.id)
                .appendingPathComponent("payload.json")
            guard case .loaded(let plain) = files.readEncryptedResult(payloadURL),
                  let stored = try? Archive.jsonDecoder.decode(ProjectPayload.self, from: plain) else {
                throw SelfCheckRunner.Failure(message: "恢复后的 payload.json 无法解密")
            }
            try SelfCheckRunner.expect(stored.manuscript.isEmpty, "恢复后的 payload.json 不应重复保存正文密文")
        }
    }

    private static func checkMergeSettings() throws {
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

        let merged = Archive.mergeSettings(imported, into: local)
        try SelfCheckRunner.expectEqual(merged.providers.map(\.id), [localProvider.id], "合并后本机 providers 丢失")
        var importedWithForeign = imported
        importedWithForeign.providers = [ProviderSetting(id: "foreign-provider", kind: .openRouter)]
        importedWithForeign.activeProviderID = "foreign-provider"
        let mergedForeign = Archive.mergeSettings(importedWithForeign, into: local)
        try SelfCheckRunner.expectEqual(mergedForeign.providers.map(\.id), [localProvider.id], "存档非空 providers 不得覆盖本机供应方")
        try SelfCheckRunner.expectEqual(mergedForeign.activeProviderID, localProvider.id, "合并后 activeProviderID 应保持有效")
        try SelfCheckRunner.expectEqual(merged.theme, .dark, "合并后本机 theme 被覆盖")
        try SelfCheckRunner.expectEqual(merged.lightPaperTheme, .ochreGazette, "合并后本机 lightPaperTheme 被覆盖")
        try SelfCheckRunner.expectEqual(merged.bodyFontSize, 22, "合并后本机 bodyFontSize 被覆盖")
        try SelfCheckRunner.expect(merged.streamByDefault, "存档 streamByDefault 应生效")
        try SelfCheckRunner.expectEqual(merged.globalPreset, "ARCHIVE_PRESET", "存档显式包含的 globalPreset 应生效")
    }

    private static func checkLoadSettingsFallsBackOnCorrupt() throws {
        try SelfCheckRunner.withTempDirectory("muse-settings-selfcheck") { root in
            let files = FileStore(root: root)

            let goodID = "provider-good"
            let badID = "provider-bad"
            let goodProvider = ProviderSetting(id: goodID, kind: .deepseek)
            let badProvider = ProviderSetting(id: badID, kind: .openAICompatible)

            var baseline = AppSettings(providers: [badProvider, goodProvider])
            baseline.activeProviderID = badID
            baseline.globalPreset = "自检预设"
            var baselineJSON = try encodedSettingsJSON(baseline)
            guard var rawProviders = (baselineJSON["providers"] as? [Any])?
                .compactMap({ $0 as? [String: Any] }),
                rawProviders.count == 2
            else {
                throw SelfCheckRunner.Failure(message: "自检准备 settings.json 失败")
            }

            // 单条坏供应方（temperature 类型错误）：整份设置解码失败，回落默认设置。
            rawProviders[0]["temperature"] = "hot"
            baselineJSON["providers"] = rawProviders
            baselineJSON["globalPreset"] = "自检预订单条损坏"
            try writeSettingsJSON(baselineJSON, root: root)
            let partial = files.loadSettings()
            try SelfCheckRunner.expectEqual(
                partial.providers.map(\.kind),
                ProviderKind.allCases,
                "单条坏供应方应回退出厂默认供应方"
            )
            try SelfCheckRunner.expectEqual(
                partial.globalPreset,
                AppSettings().globalPreset,
                "畸形设置不应保留存档中的 globalPreset"
            )
            try SelfCheckRunner.expectEqual(
                partial.activeProviderID,
                partial.providers.first?.id,
                "回退后 activeProviderID 应指向首个默认供应方"
            )

            // 全部供应方损坏：同样回退出厂默认设置。
            var brokenProviders = rawProviders
            brokenProviders[1]["temperature"] = "hot"
            baselineJSON["providers"] = brokenProviders
            baselineJSON["globalPreset"] = "自检预设全部损坏"
            try writeSettingsJSON(baselineJSON, root: root)
            let allBroken = files.loadSettings()
            try SelfCheckRunner.expectEqual(
                allBroken.providers.map(\.kind),
                ProviderKind.allCases,
                "全部供应方损坏应回退出厂默认供应方"
            )
            try SelfCheckRunner.expectEqual(
                allBroken.globalPreset,
                AppSettings().globalPreset,
                "畸形设置不应保留存档中的 globalPreset"
            )
            try SelfCheckRunner.expectEqual(
                allBroken.activeProviderID,
                allBroken.providers.first?.id,
                "回退后 activeProviderID 应指向首个默认供应方"
            )

            // providers 非空但 activeProviderID 为空：规范化为首个供应方 ID。
            var activeBaseline = AppSettings(providers: [
                goodProvider,
                ProviderSetting(id: "provider-second", kind: .gemini),
            ])
            activeBaseline.activeProviderID = ""
            var activeJSON = try encodedSettingsJSON(activeBaseline)
            activeJSON["activeProviderID"] = ""
            try writeSettingsJSON(activeJSON, root: root)
            let normalized = files.loadSettings()
            try SelfCheckRunner.expectEqual(normalized.providers.count, 2, "正常供应方列表应完整保留")
            try SelfCheckRunner.expectEqual(
                normalized.activeProviderID,
                goodID,
                "providers 非空时 activeProviderID 应规范化为首个供应方"
            )
        }
    }

    private static func encodedSettingsJSON(_ settings: AppSettings) throws -> [String: Any] {
        let data = try JSONEncoder().encode(settings)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SelfCheckRunner.Failure(message: "自检编码 settings.json 未得到 JSON 字典")
        }
        return object
    }

    private static func writeSettingsJSON(_ object: [String: Any], root: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try FileStore(root: root).write(data, to: root.appendingPathComponent("settings.json"))
    }
}
#endif
