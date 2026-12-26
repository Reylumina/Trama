// 回收站列表项：书脊、书名、移入时间与恢复操作。

import CoreModelKit
import SwiftUI

struct LibraryTrashRow: View {
    let project: Project
    let onRestore: () -> Void
    let onDelete: () -> Void

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            LibraryCoverImage(
                payload: project.coverImagePayload,
                title: project.title,
                seed: project.coverSeed
            )

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(project.shelfTitle)
                    .font(Theme.label.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(LibraryFormat.trashedText(project.trashedAt ?? project.updatedAt))
                    .font(Theme.metadata.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: Theme.Spacing.s)

            Button(action: onRestore) {
                Text("恢复")
                    .font(Theme.label)
                    .frame(minWidth: Theme.Layout.hitTarget, minHeight: Theme.Layout.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("恢复「\(project.shelfTitle)」")
        }
        .frame(minHeight: Theme.Layout.hitTarget)
        .padding(.vertical, Theme.Spacing.xs)
        .swipeActions(edge: .leading) {
            Button(action: onRestore) {
                Label("恢复", systemImage: "arrow.uturn.backward")
            }
            .tint(palette.accent)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive, action: onDelete) {
                Label("彻底删除", systemImage: "trash.slash")
            }
        }
    }
}
