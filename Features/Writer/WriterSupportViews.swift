import SwiftUI
import UIKit

/// 正文导入的确认页：先给文件名和字数，再让用户决定是否覆盖。
struct BodyImportConfirmPage: View {
    let pending: WriterPane.PendingBodyImport
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                AppValueRow(title: "文件", value: pending.filename)
                AppValueRow(title: "字数", value: "\(pending.text.count.formatted()) 字")
            } header: {
                AppSectionHeader(title: "导入正文")
            }

            Section {
                Text("导入会覆盖当前正文，且不能撤销。")
                    .font(Font.footnote)
                    .foregroundStyle(.secondary)
                Button("覆盖并导入", role: .destructive) {
                    onConfirm()
                    dismiss()
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .groupedPageBackground()
        .navigationTitle("确认导入")
        .navigationBarTitleDisplayMode(.inline)
    }
}

