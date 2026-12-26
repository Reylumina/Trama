import CoreContextKit
import Foundation
import CoreNarrativeKit

/// 文风提炼工作流：从全书正文抽样代表性节选写入本书文风档案，并更新仿写模板与对白基线。
@MainActor
enum StyleDistillWorkflow {

    /// 提炼文风：抽取全书代表性原著节选写入本书文风档案，并提炼或更新仿写模板。
    static func distillStyleProfile(
        session: ProjectSession,
        store: AppStore,
        refreshTemplate: Bool = false
    ) async throws -> String {
        let manuscript = session.manuscript
        let trimmed = manuscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorldRunError(message: "当前正文为空，无法提炼文风。")
        }
        let context = try WorldRequestContext.make(store: store)

        let fingerprint = StyleDistiller.analyzeFingerprint(trimmed)
        let exemplars = StyleDistiller.selectExemplarPassages(from: trimmed)
        let existingTemplate = session.narrative.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        var updatedTemplate = false

        if existingTemplate.isEmpty || refreshTemplate {
            let budget = (try? PromptBudget.make(
                settings: store.settings,
                model: context.provider.resolvedModel
            ))?.effectiveInputBudget ?? store.settings.inputBudgetTokens
            let messages = StyleDistiller.distillMessages(
                sampleText: trimmed,
                fingerprint: fingerprint,
                existingTemplate: refreshTemplate ? existingTemplate : "",
                inputBudget: budget
            )
            let distilled = try await context.completeOrThrow(
                messages,
                errorPrefix: "提炼文风失败"
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            if !distilled.isEmpty {
                session.narrative.updateStyleTemplate(distilled)
                updatedTemplate = true
            }
        }

        let summaryMessage: String
        var distilledEntries: [CorpusEntry]?
        if !exemplars.isEmpty {
            let promptMsgs = StyleDistiller.exemplarPromptsMessages(
                for: exemplars,
                fingerprint: fingerprint
            )
            let promptRaw = (try? await context.completeOrThrow(
                promptMsgs,
                errorPrefix: "生成节选示范指令失败"
            )) ?? ""
            let inferredPrompts = StyleDistiller.parseExemplarPrompts(promptRaw, count: exemplars.count)

            let entries = exemplars.enumerated().map { idx, text in
                let inferred = idx < inferredPrompts.count ? inferredPrompts[idx] : ""
                let title = inferred.isEmpty ? "原著节选 \(idx + 1)" : inferred
                return CorpusEntry(
                    source: "distill-\(idx + 1)",
                    title: title,
                    text: text,
                    category: "仿写样本"
                )
            }
            distilledEntries = entries
            store.settings.corpusEnabled = true
            store.saveSettings()
            if updatedTemplate {
                summaryMessage = existingTemplate.isEmpty
                    ? "已提炼仿写模板，并写入 \(exemplars.count) 段示例片段"
                    : "已更新仿写模板与 \(exemplars.count) 段示例片段"
            } else {
                summaryMessage = "已更新 \(exemplars.count) 段示例片段（已有仿写模板保持不变）"
            }
        } else {
            summaryMessage = updatedTemplate
                ? "已提炼仿写模板（当前正文不足以抽取示例片段）"
                : "已有仿写模板保持不变（当前正文不足以抽取示例片段）"
        }

        if let distilledEntries {
            var workspace = session.narrative.ensureState()
            workspace.preservedStyle.exemplars = distilledEntries
            workspace.preservedStyle.centroidExemplar = distilledEntries.first
            if trimmed.count >= 400 {
                workspace.preservedStyle.baselineDialogueRatio = fingerprint.dialogueRatio
            }
            session.narrative.noteUpdated(workspace)
        } else if trimmed.count >= 400, var workspace = session.narrative.state {
            workspace.preservedStyle.baselineDialogueRatio = fingerprint.dialogueRatio
            session.narrative.noteUpdated(workspace)
        }
        return summaryMessage
    }
}
