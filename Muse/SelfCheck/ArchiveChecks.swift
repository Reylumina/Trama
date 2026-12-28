#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreTextKit
import Foundation

enum ArchiveChecks {
    static func cases() -> [SelfCheckRunner.CheckCase] {
        [
            .concurrent("archive.roundTrip") {
                try checkRoundTrip()
                return "项目与全量存档往返通过"
            },
            .concurrent("archive.unsupportedFormatRejected") {
                try checkUnsupportedFormatRejected()
                return "不支持格式存档拒绝通过"
            },
            .concurrent("archive.restore") {
                try checkRestore()
                return "存档恢复与去重落盘通过"
            },
            .concurrent("archive.mergeSettings") {
                try SelfCheckArchiveHelpers.verifyMergeSettingsPreservesLocal(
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
                )
                return "设置合并保留本机字段通过"
            },
            .concurrent("archive.loadSettingsFallsBackOnCorrupt") {
                try SelfCheckArchiveHelpers.verifyLoadSettingsFallsBackOnCorrupt(
                    prefix: "muse-settings-selfcheck",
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
                return "损坏设置回退与 activeProvider 规范化通过"
            },
        ]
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
        try SelfCheckRunner.expectEqual(full.projects.count, 1, "全量备份项目数量往返不一致")
        try SelfCheckRunner.expectEqual(full.activeProjectID, project.id, "全量备份 activeProjectID 往返不一致")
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
            guard case .loaded(let plain) = files.readEncryptedResult(payloadURL) else {
                throw SelfCheckRunner.Failure(message: "恢复后的 payload.json 无法解密")
            }
            let stored = try Archive.jsonDecoder.decode(ProjectPayload.self, from: plain)
            try SelfCheckRunner.expect(stored.manuscript.isEmpty, "恢复后的 payload.json 不应重复保存正文密文")
        }
    }
}
#endif
