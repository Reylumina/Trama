import SwiftUI
import UIKit

/// 已读入内存、等待确认覆盖的正文文件。
struct PendingBodyImport: Identifiable, Hashable {
    let id = UUID()
    let filename: String
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum BodyImportReader {
    static func read(from url: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            try TextFileCodec.validateExtension(url)
            let data = try SecurityScopedFileReader.read(
                url,
                maxBytes: TextFileCodec.maxImportBytes
            ) { _ in
                NSError(
                    domain: "BodyImport",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "正文文件过大（超过 12 MB），无法导入。"]
                )
            }
            return try TextFileCodec.decode(data)
        }.value
    }
}

/// 正文导入的确认页：先给文件名和字数，再让用户决定是否覆盖。
struct BodyImportConfirmPage: View {
    let pending: PendingBodyImport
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

