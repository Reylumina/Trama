import CoreModelKit
import Foundation

/// 一本书导入后的规模摘要。
struct ArchiveBookSummary: Identifiable, Hashable {
    let id: String
    let title: String
    let bodyCharacters: Int
    let messageCount: Int
    let trashedAt: Date?

    var isTrashed: Bool { trashedAt != nil }
}

extension Archive.ProjectBackup {
    var importSummary: ArchiveBookSummary {
        ArchiveBookSummary(
            id: project.id,
            title: project.title.isEmpty ? Project.untitledTitle : project.title,
            bodyCharacters: payload.manuscript.count,
            messageCount: payload.messages.count,
            trashedAt: project.trashedAt
        )
    }
}

extension Archive.FullBackupPayload {
    var settingsHighlights: [String] {
        var lines: [String] = []
        if !settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("全局预设")
        }
        if !settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("去 AI 味规则")
        }
        if !settings.skills.isEmpty {
            lines.append("技能 \(settings.skills.count) 个")
        }
        if settings.inputBudgetTokens != AppSettings.defaultInputBudgetTokens {
            lines.append("输入预算 \(settings.inputBudgetTokens)")
        }
        if settings.reservedOutputTokens != AppSettings.defaultReservedOutputTokens {
            lines.append("输出上限 \(settings.reservedOutputTokens)")
        }
        return lines
    }
}

/// 开发者自检入口使用的轻量存档往返检查。
enum ArchiveSelfTest {
    static func run() -> String {
        #if DEBUG
        let project = Project(title: "自检书稿")
        let payload = ProjectPayload(manuscript: "第一章 起点\n\n这是正文。", messages: [])
        let backup = Archive.ProjectBackup(project: project, payload: payload)
        do {
            let data = try Archive.makeProjectArchive([backup])
            let decoded = try Archive.readProjectArchive(data)
            guard decoded.projects.first?.payload.manuscript == payload.manuscript else {
                return "存档往返失败：正文不一致"
            }
            let full = try Archive.makeFullArchive(
                settings: AppSettings(),
                projects: [backup],
                activeProjectID: project.id
            )
            _ = try Archive.readFullBackup(full)
            return "存档自检通过：项目与全量备份往返一致"
        } catch {
            return "存档自检失败：\(error.localizedDescription)"
        }
        #else
        return "Release 模式不运行自检"
        #endif
    }
}
