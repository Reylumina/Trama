// 思考档位共用控件：按能力档案展示只读、单档或滑块与可点刻度。
// 服务商编辑页与写作台模型快捷浮层共用，视觉取自 Theme 语义 token。

import SwiftUI
import CoreLLMKit

struct ThinkingLevelControl: View {
    let capability: ThinkingCapability
    @Binding var level: ThinkingLevel
    var hapticsEnabled: Bool = true

    @Environment(\.editorialPalette) private var palette
    @ScaledMetric(relativeTo: .body) private var hitTarget: CGFloat = Theme.Layout.hitTarget

    private var selectableLevels: [ThinkingLevel] {
        capability.selectableLevels.sorted { $0.rank < $1.rank }
    }

    private var normalizedLevel: ThinkingLevel {
        capability.normalize(level)
    }

    var body: some View {
        if !capability.isSupported {
            AppValueRow(title: "思考档位", value: "不支持")
            footnote
        } else if selectableLevels.count == 1 {
            AppValueRow(
                title: "思考档位",
                value: capability.label(for: normalizedLevel)
            )
            footnote
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.s) {
                    Text("思考档位")
                        .font(Theme.label)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    Text(capability.label(for: normalizedLevel))
                        .font(Theme.metadata)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }

                TactileSlider(
                    value: selectionBinding,
                    in: 0...Double(max(selectableLevels.count - 1, 1)),
                    step: 1,
                    showTicks: true,
                    hapticsEnabled: hapticsEnabled
                )
                .accessibilityLabel("思考档位")
                .accessibilityValue(capability.label(for: normalizedLevel))

                HStack(spacing: Theme.Spacing.xs) {
                    ForEach(selectableLevels) { option in
                        tickButton(option)
                    }
                }
            }
            .padding(.vertical, Theme.Spacing.xs)

            footnote
        }
    }

    @ViewBuilder
    private var footnote: some View {
        if let footnote = capability.footnote {
            Text(footnote)
                .font(Theme.metadata)
                .foregroundStyle(.secondary)
        }
    }

    private var selectionBinding: Binding<Double> {
        Binding(
            get: {
                let index = selectableLevels.firstIndex(of: normalizedLevel)
                    ?? selectableLevels.enumerated().min { lhs, rhs in
                        abs(lhs.element.rank - normalizedLevel.rank)
                            < abs(rhs.element.rank - normalizedLevel.rank)
                    }?.offset
                    ?? 0
                return Double(min(max(index, 0), max(selectableLevels.count - 1, 0)))
            },
            set: { raw in
                guard !selectableLevels.isEmpty else { return }
                let index = min(max(Int(raw.rounded()), 0), selectableLevels.count - 1)
                level = capability.normalize(selectableLevels[index])
            }
        )
    }

    private func tickLabel(for option: ThinkingLevel) -> String {
        selectableLevels.count <= 2 ? capability.label(for: option) : option.shortTitle
    }

    private func tickButton(_ option: ThinkingLevel) -> some View {
        let isSelected = option == normalizedLevel
        return Button {
            level = capability.normalize(option)
        } label: {
            Text(tickLabel(for: option))
                .font(isSelected ? Theme.badge : Theme.badge.weight(.regular))
                .foregroundStyle(isSelected ? palette.accent : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(minHeight: hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(capability.label(for: option))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
