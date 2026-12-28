// 文风页：管理仿写模板（含文风数据、预览与编辑）与跨书写作基准。

import CoreNarrativeKit
import Foundation
import SwiftUI
import UIKit

/// 仿写模板草稿与外部提炼写入的同步判定：仅在草稿未改动时采用外部更新。
enum StyleTemplateDraftSync: Equatable {
    case adoptExternal
    case keepDraft

    static func decision(draft: String, baseline: String) -> Self {
        draft == baseline ? .adoptExternal : .keepDraft
    }
}

private enum StyleFingerprintLoader {
    @MainActor
    static func load(
        for session: ProjectSession,
        fileStore: FileStore
    ) async -> StyleDistiller.LinguisticFingerprint? {
        guard session.manuscriptCharacterCount > 0 || session.bodyPageCount > 0 else {
            return nil
        }
        let projectID = session.project.id
        let canReadByPage = session.canReadByPage
        let pageCount = session.bodyPageCount
        let fallbackManuscript = (canReadByPage && pageCount > 0) ? nil : session.manuscript

        return await Self.loadFingerprint(
            projectID: projectID,
            canReadByPage: canReadByPage,
            pageCount: pageCount,
            fileStore: fileStore,
            fallbackManuscript: fallbackManuscript
        )
    }

    private nonisolated static func loadFingerprint(
        projectID: String,
        canReadByPage: Bool,
        pageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?
    ) async -> StyleDistiller.LinguisticFingerprint? {
        let pages = ProjectSession.loadManuscriptPages(
            projectID: projectID,
            canReadByPage: canReadByPage,
            bodyPageCount: pageCount,
            fileStore: fileStore,
            fallbackManuscript: fallbackManuscript
        )
        let combined = pages.suffix(6).joined(separator: "\n")
        guard !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return StyleDistiller.analyzeFingerprint(combined)
    }
}

private struct StyleFingerprintBar: View {
    let fingerprint: StyleDistiller.LinguisticFingerprint

    @ScaledMetric(relativeTo: .body) private var dividerHeight: CGFloat = 28

    private struct Column: Identifiable {
        let id: String
        let label: String
        let value: String
    }

    private var columns: [Column] {
        let avgSent = String(format: "%.1f 字", fingerprint.averageSentenceLength)
        let shortPct = "\(Int((fingerprint.shortSentenceRatio * 100).rounded()))%"
        let dlgPct = "\(Int((fingerprint.dialogueRatio * 100).rounded()))%"
        let avgPara = "\(Int(fingerprint.averageParagraphLength.rounded())) 字"
        return [
            Column(id: "avgSent", label: "句均", value: avgSent),
            Column(id: "shortPct", label: "短句", value: shortPct),
            Column(id: "dlgPct", label: "对白", value: dlgPct),
            Column(id: "avgPara", label: "段均", value: avgPara),
        ]
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
                if index > 0 {
                    Divider()
                        .frame(height: dividerHeight)
                }
                VStack(spacing: Theme.Spacing.xs) {
                    Text(column.value)
                        .font(Theme.labelEmphasis.monospacedDigit())
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(column.label)
                        .font(Theme.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, Theme.Spacing.s)
    }
}

struct WorldStyleView: View {
    @Environment(AppStore.self) private var store
    @Bindable var session: ProjectSession
    var isDistillingStyle: Bool = false
    var isActionDisabled: Bool = false
    var onDistillStyle: (_ refreshTemplate: Bool) -> Void

    @State private var fingerprint: StyleDistiller.LinguisticFingerprint?

    private var trimmedTemplate: String {
        session.narrative.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasManuscriptContent: Bool {
        session.manuscriptCharacterCount > 0 || session.bodyPageCount > 0
    }

    var body: some View {
        List {
            styleTemplateSection
            crossBookBaselineSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .groupedPageBackground()
        .task(id: "\(session.project.id)-\(session.manuscriptCharacterCount)-\(session.bodyPageCount)") {
            fingerprint = await StyleFingerprintLoader.load(for: session, fileStore: store.fileStore)
        }
    }

    private var crossBookBaselineSection: some View {
        let enabledSkillCount = store.settings.skills.filter(\.enabled).count
        let hasPreset = !store.settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasFlavor = !store.settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let detail = "已启 \(enabledSkillCount) 项技能"
            + (hasPreset ? " · 已设预设" : "")
            + (hasFlavor ? " · 已设去 AI 味" : "")
        return Section {
            NavigationLink {
                PromptManagerPane(store: store) {
                    PromptComposer.tierZeroBlocks(
                        globalPreset: store.settings.globalPreset,
                        skills: store.settings.skills,
                        aiFlavorRules: store.settings.aiFlavorRules
                    )
                }
            } label: {
                SettingsLabelRow(
                    title: "全局写作基准与技能",
                    detail: detail
                )
            }
        } header: {
            AppSectionHeader(title: "跨书写作基准")
        } footer: {
            Text("统一管理跨书预设、可开关技能、去 AI 味规范与全局提示词预览。")
                .font(Theme.metadata)
        }
    }

    private var styleTemplateSection: some View {
        let template = trimmedTemplate
        return Section {
            if !template.isEmpty {
                styleTemplateLink(for: template)
            } else {
                emptyTemplateRows
            }
        } header: {
            AppSectionHeader(title: "仿写模板")
        }
    }

    private func styleTemplateLink(for template: String) -> some View {
        let metrics = fingerprint.map(compactMetricsLine(for:))
        return NavigationLink {
            StyleTemplateDetailView(
                session: session,
                isDistillingStyle: isDistillingStyle,
                isActionDisabled: isActionDisabled,
                canDistill: hasManuscriptContent,
                onDistillStyle: { onDistillStyle(true) }
            )
        } label: {
            StyleTemplateSummaryRow(
                template: template,
                metricsLine: metrics,
                preview: previewText(for: template)
            )
        }
    }

    @ViewBuilder
    private var emptyTemplateRows: some View {
        if isDistillingStyle {
            AppStatusLine(kind: .progress, text: "正在提炼文风…")
        }

        if let fingerprint {
            Text(compactMetricsLine(for: fingerprint))
                .font(Theme.numericSmall)
                .foregroundStyle(.secondary)
                .padding(.vertical, Theme.Spacing.xs)
        }

        Button {
            onDistillStyle(false)
        } label: {
            SettingsLabelRow(
                title: "从正文提炼文风",
                detail: hasManuscriptContent ? "自动归纳" : "需先有正文"
            )
        }
        .disabled(isActionDisabled || !hasManuscriptContent)

        NavigationLink {
            StyleTemplateEditorPage(session: session)
        } label: {
            SettingsLabelRow(title: "手动填写")
        }
    }

    private func compactMetricsLine(for fp: StyleDistiller.LinguisticFingerprint) -> String {
        let avgSent = String(format: "%.1f", fp.averageSentenceLength)
        let shortPct = Int((fp.shortSentenceRatio * 100).rounded())
        let dlgPct = Int((fp.dialogueRatio * 100).rounded())
        let avgPara = Int(fp.averageParagraphLength.rounded())
        return "句均 \(avgSent) 字，短句 \(shortPct)%，对白 \(dlgPct)%，段均 \(avgPara) 字"
    }

    private func previewText(for markdown: String) -> String {
        let lines = markdown
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !MarkdownInline.isDivider($0) }
            .map { MarkdownInline.headingLevel($0) == nil ? $0 : MarkdownInline.strippingHeadingMarker($0) }
        return lines.prefix(3).joined(separator: "\n")
    }
}

/// 仿写模板详情页：富文本排版预览，右上角支持重新提炼与编辑。
struct StyleTemplateDetailView: View {
    @Environment(AppStore.self) private var store
    @Bindable var session: ProjectSession
    var isDistillingStyle: Bool
    var isActionDisabled: Bool
    var canDistill: Bool
    var onDistillStyle: () -> Void

    @State private var isEditing = false
    @State private var fingerprint: StyleDistiller.LinguisticFingerprint?

    private var template: String {
        session.narrative.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            if isDistillingStyle {
                Section {
                    AppStatusLine(kind: .progress, text: "正在提炼文风…")
                }
            }

            if let fingerprint {
                Section {
                    StyleFingerprintBar(fingerprint: fingerprint)
                } header: {
                    AppSectionHeader(title: "文风数据")
                } footer: {
                    Text("短句按 10 字及以下统计，样本取自正文末尾。")
                        .font(Theme.metadata)
                }
            }

            templateContentSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .groupedPageBackground()
        .navigationTitle("仿写模板")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("重新提炼", action: onDistillStyle)
                    .disabled(isActionDisabled || !canDistill)

                Button("编辑") {
                    isEditing = true
                }
            }
        }
        .navigationDestination(isPresented: $isEditing) {
            StyleTemplateEditorPage(session: session)
        }
        .task(id: "\(session.project.id)-\(session.manuscriptCharacterCount)-\(session.bodyPageCount)") {
            fingerprint = await StyleFingerprintLoader.load(for: session, fileStore: store.fileStore)
        }
    }

    private var templateContentSection: some View {
        Section {
            if template.isEmpty {
                InlineEmptyState(
                    symbol: "wand.and.stars",
                    message: "暂无仿写模板。",
                    actionTitle: canDistill ? "从正文提炼文风" : "手动填写",
                    action: handleEmptyAction
                )
            } else {
                MarkdownDocumentView(markdown: template)
                    .padding(.vertical, Theme.Spacing.xs)

                CopyFeedbackButton(title: "复制模板文本", text: template) {
                    store.feedback.toast = "已复制仿写模板"
                }
            }
        } header: {
            AppSectionHeader(title: template.isEmpty ? "内容" : "\(template.count.formatted()) 字")
        }
    }

    private func handleEmptyAction() {
        if canDistill {
            onDistillStyle()
        } else {
            isEditing = true
        }
    }
}

private struct StyleTemplateSummaryRow: View {
    let template: String
    let metricsLine: String?
    let preview: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.s) {
                Text("仿写模板")
                    .font(Theme.labelEmphasis)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text("\(template.count.formatted()) 字")
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
            }
            if let metricsLine {
                Text(metricsLine)
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text(preview)
                .font(Theme.labelSmall)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .padding(.vertical, Theme.Spacing.xs)
    }
}

/// 仿写模板正文编辑页：离开或点完成时同步写回并更新叙事状态。
private struct StyleTemplateEditorPage: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Bindable var session: ProjectSession

    @State private var draft: String
    @State private var baseline: String

    init(session: ProjectSession) {
        self.session = session
        let initial = session.narrative.styleTemplate
        _draft = State(initialValue: initial)
        _baseline = State(initialValue: initial)
    }

    var body: some View {
        AppTextEditor(
            text: $draft,
            placeholder: "叙事视角与结构、因果推进与节奏、句式用词、对白、转场与收束……",
            minHeight: 200,
            expands: true
        )
        .padding(Theme.Spacing.l)
        .groupedPageBackground()
        .navigationTitle("编辑仿写模板")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    commitDraft()
                    dismiss()
                }
            }
        }
        .onChange(of: session.narrative.styleTemplate) { _, newValue in
            guard StyleTemplateDraftSync.decision(draft: draft, baseline: baseline) == .adoptExternal else {
                return
            }
            draft = newValue
            baseline = newValue
        }
        .onDisappear {
            commitDraft()
        }
    }

    private func commitDraft() {
        guard draft != baseline else { return }
        session.narrative.updateStyleTemplate(draft)
        baseline = draft
    }
}
