import CoreModelKit
import Foundation

/// 一本书导入后的规模摘要。
struct ArchiveBookSummary: Identifiable, Hashable {
    let id: String
    let title: String
    let bodyCharacters: Int
    let messageCount: Int
    let entityPageCount: Int
    let eventCount: Int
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
            entityPageCount: narrative?.entityPages.count ?? 0,
            eventCount: narrative?.episodicEvents.count ?? 0,
            trashedAt: project.trashedAt
        )
    }
}

extension Archive.FullBackupPayload {
    /// 备份中实际包含的全局设置项；空项不展示。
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
        if !settings.universeEntries.isEmpty {
            lines.append("共享世界书 \(settings.universeEntries.count) 条")
        }
        if !settings.corpusLibraries.isEmpty {
            let entries = settings.corpusLibraries.reduce(0) { $0 + $1.entries.count }
            lines.append("语料库 \(settings.corpusLibraries.count) 个 / \(entries) 条")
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
