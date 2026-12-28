// 剧情推演页：基于当前剧情、伏笔与关键实体生成 2-3 条候选走向供选用。

import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import SwiftUI

struct StoryChoicesSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let session: ProjectSession
    let onFillInstruction: (String) -> Void
    let onSendInstruction: (String) -> Void

    @State private var choices: [StoryChoice] = []
    @State private var seenTitles: [String] = []
    @State private var usedAxes: Set<StoryDirectionAxis> = []
    @State private var isLoading = false
    @State private var loadTrigger = 0
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                contentSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .groupedPageBackground()
            .navigationTitle("剧情走向")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton(title: "关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("换一批") {
                        loadTrigger &+= 1
                    }
                    .disabled(isLoading)
                }
            }
            .task(id: loadTrigger) {
                await loadChoices()
            }
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        if isLoading {
            Section {
                AppStatusLine(kind: .progress, text: "正在构思剧情走向…")
            }
        } else if let errorMessage {
            Section {
                AppStatusLine(kind: .failure, text: errorMessage)
                Button("重试") {
                    loadTrigger &+= 1
                }
            } header: {
                AppSectionHeader(title: "生成失败")
            }
        } else if choices.isEmpty {
            Section {
                InlineEmptyState(
                    symbol: "sparkles",
                    message: "暂无结果，点击右上角「换一批」重试。"
                )
            }
        } else {
            ForEach(choices) { choice in
                Section {
                    choiceCard(choice)
                }
            }
        }
    }

    private func choiceCard(_ choice: StoryChoice) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text(choice.title)
                .font(Theme.labelEmphasis)
                .foregroundStyle(.primary)

            Text(choice.direction)
                .font(Theme.label)
                .foregroundStyle(.primary)

            if !choice.tensionHook.isEmpty {
                Text(choice.tensionHook)
                    .font(Theme.labelSmall)
                    .foregroundStyle(.secondary)
            }

            if !choice.involvedEntityIDs.isEmpty {
                involvedEntitiesStrip(choice.involvedEntityIDs)
            }

            choiceActionBar(choice)
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private func involvedEntitiesStrip(_ entityIDs: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.xs) {
                ForEach(entityIDs, id: \.self) { entityID in
                    StatusPill(text: resolvedEntityName(entityID), tone: .neutral)
                }
            }
        }
    }

    private func choiceActionBar(_ choice: StoryChoice) -> some View {
        HStack(spacing: Theme.Spacing.m) {
            Button("填入输入框") {
                onFillInstruction(formattedInstruction(choice))
                dismiss()
            }
            .font(Theme.labelSmall)

            Spacer(minLength: 0)

            Button("直接续写") {
                onSendInstruction(formattedInstruction(choice))
                dismiss()
            }
            .font(Theme.labelSmall.weight(.semibold))
        }
        .buttonStyle(.borderless)
        .padding(.top, Theme.Spacing.xs)
    }

    private func resolvedEntityName(_ entityID: String) -> String {
        session.narrative.state?.entityPages[entityID]?.name ?? entityID
    }

    private func formattedInstruction(_ choice: StoryChoice) -> String {
        let direction = choice.direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let tone = choice.tensionHook.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tone.isEmpty else { return direction }
        return "\(direction)\n节奏重心：\(tone)"
    }

    private func loadChoices() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let axes = StoryChoicePlanner.sampleAxes(count: 3, excluding: usedAxes)
        do {
            let result = try await StoryChoicePlanner.suggestNextChoices(
                session: session,
                store: store,
                desiredCount: 3,
                excludedTitles: seenTitles,
                preferredAxes: axes
            )
            choices = result
            let nextUsed = usedAxes.union(axes)
            usedAxes = nextUsed.count >= StoryDirectionAxis.allCases.count ? Set(axes) : nextUsed
            for item in result where !seenTitles.contains(item.title) {
                seenTitles.append(item.title)
            }
            if seenTitles.count > 9 {
                seenTitles = Array(seenTitles.suffix(9))
            }
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            errorMessage = error.localizedDescription
        }
    }
}
