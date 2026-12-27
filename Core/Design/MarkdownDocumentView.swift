import Foundation
import SwiftUI

/// 多行 Markdown 文档只读排版视图。
///
/// 直接消费系统 `AttributedString(markdown:)` 与 `\.presentationIntent` 单次解析结果，
/// 渲染一至三级标题、无序/有序列表、引用块、代码块、分隔线与行内样式。
struct MarkdownDocumentView: View {
    let markdown: String
    @State private var blocks: [Block]

    init(markdown: String) {
        self.markdown = markdown
        _blocks = State(initialValue: Self.parseBlocks(from: markdown))
    }

    enum Block: Identifiable, Equatable, Sendable {
        case heading(id: Int, level: Int, content: AttributedString)
        case bullet(id: Int, content: AttributedString)
        case numbered(id: Int, marker: String, content: AttributedString)
        case quote(id: Int, paragraphs: [AttributedString])
        case codeBlock(id: Int, code: String)
        case divider(id: Int)
        case paragraph(id: Int, content: AttributedString)

        var id: Int {
            switch self {
            case .heading(let id, _, _), .bullet(let id, _), .numbered(let id, _, _),
                 .quote(let id, _), .codeBlock(let id, _), .divider(let id), .paragraph(let id, _):
                return id
            }
        }
    }

    private enum Segment {
        case markdown(String)
        case divider
    }

    var body: some View {
        let firstID = blocks.first?.id
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            ForEach(blocks) { block in
                blockView(block, isFirst: block.id == firstID)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .onChange(of: markdown) { _, newValue in
            blocks = Self.parseBlocks(from: newValue)
        }
    }

    @ViewBuilder
    private func blockView(_ block: Block, isFirst: Bool) -> some View {
        switch block {
        case .heading(_, let level, let content):
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(content).font(headingFont(for: level)).foregroundStyle(.primary).lineSpacing(3)
                if level == 1 { Divider() }
            }
            .padding(.top, isFirst ? 0 : (level <= 2 ? Theme.Spacing.m : Theme.Spacing.s))
        case .bullet(_, let content):
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                Text("•").font(Theme.reply).foregroundStyle(.secondary).accessibilityHidden(true)
                bodyText(content)
            }
        case .numbered(_, let marker, let content):
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                Text(marker).font(Theme.numeric).foregroundStyle(.secondary).frame(minWidth: 20, alignment: .leading)
                bodyText(content)
            }
        case .quote(_, let paragraphs):
            HStack(alignment: .top, spacing: Theme.Spacing.m) {
                Capsule().fill(Theme.separator).frame(width: 2)
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    ForEach(paragraphs.indices, id: \.self) { index in
                        bodyText(paragraphs[index], style: .secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Theme.Spacing.xs)
        case .codeBlock(_, let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.m)
            }
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous).fill(Theme.field))
        case .divider:
            Divider().padding(.vertical, Theme.Spacing.xs)
        case .paragraph(_, let content):
            bodyText(content)
        }
    }

    private func bodyText(_ content: AttributedString, style: HierarchicalShapeStyle = .primary) -> some View {
        Text(content).font(Theme.reply).foregroundStyle(style).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return Theme.heading
        case 2: return Theme.labelEmphasis
        default: return Theme.label.weight(.semibold)
        }
    }

    static func parseBlocks(from markdown: String) -> [Block] {
        let trimmedInput = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return [] }

        var blocks: [Block] = []
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        for segment in splitDividers(markdown) {
            switch segment {
            case .divider:
                blocks.append(.divider(id: blocks.count))
            case .markdown(let text):
                let chunk = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !chunk.isEmpty else { continue }
                guard let attributed = try? AttributedString(markdown: chunk, options: options) else {
                    blocks.append(.paragraph(id: blocks.count, content: AttributedString(chunk)))
                    continue
                }
                appendBlocks(from: attributed, into: &blocks)
            }
        }
        return blocks.isEmpty ? [.paragraph(id: 0, content: AttributedString(trimmedInput))] : blocks
    }

    private static func splitDividers(_ markdown: String) -> [Segment] {
        var segments: [Segment] = []
        var buffer: [String] = []
        var fence: String?
        for line in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let text = String(line)
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if let active = fence {
                if trimmed.hasPrefix(active) { fence = nil }
                buffer.append(text)
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3)); buffer.append(text)
            } else if MarkdownInline.isDivider(trimmed) {
                if !buffer.isEmpty { segments.append(.markdown(buffer.joined(separator: "\n"))); buffer.removeAll() }
                segments.append(.divider)
            } else {
                buffer.append(text)
            }
        }
        if !buffer.isEmpty { segments.append(.markdown(buffer.joined(separator: "\n"))) }
        return segments
    }

    private static func appendBlocks(from attributed: AttributedString, into blocks: inout [Block]) {
        var drafts: [(blockID: Int?, intent: PresentationIntent?, quoteID: Int?, content: AttributedString)] = []
        for (intent, range) in attributed.runs[\.presentationIntent] {
            let slice = AttributedString(attributed[range])
            let components = intent?.components ?? []
            let blockID = components.first?.identity
            let quoteID = components.first { if case .blockQuote = $0.kind { return true }; return false }?.identity
            if let last = drafts.indices.last, drafts[last].blockID == blockID {
                drafts[last].content.append(slice)
            } else {
                drafts.append((blockID, intent, quoteID, slice))
            }
        }

        var activeQuoteID: Int?
        var quoteParagraphs: [AttributedString] = []
        func flushQuote() {
            guard !quoteParagraphs.isEmpty else { activeQuoteID = nil; return }
            blocks.append(.quote(id: blocks.count, paragraphs: quoteParagraphs))
            quoteParagraphs.removeAll()
            activeQuoteID = nil
        }

        for draft in drafts {
            let components = draft.intent?.components ?? []
            if components.contains(where: { if case .thematicBreak = $0.kind { return true }; return false }) {
                flushQuote(); blocks.append(.divider(id: blocks.count)); continue
            }
            if let quoteID = draft.quoteID {
                if activeQuoteID != quoteID { flushQuote(); activeQuoteID = quoteID }
                let trimmed = trimmedAttributed(draft.content)
                if !trimmed.characters.isEmpty { quoteParagraphs.append(trimmed) }
                continue
            }
            flushQuote()
            if components.contains(where: { if case .codeBlock = $0.kind { return true }; return false }) {
                let code = String(draft.content.characters).trimmingCharacters(in: .newlines)
                if !code.isEmpty { blocks.append(.codeBlock(id: blocks.count, code: code)) }
                continue
            }
            let trimmed = trimmedAttributed(draft.content)
            guard !trimmed.characters.isEmpty else { continue }
            if let level = components.compactMap({ if case .header(let v) = $0.kind { return v }; return nil }).first {
                blocks.append(.heading(id: blocks.count, level: min(max(level, 1), 3), content: trimmed))
            } else if let ordinal = components.compactMap({ if case .listItem(let v) = $0.kind { return v }; return nil }).first {
                let isOrdered = components.contains { if case .orderedList = $0.kind { return true }; return false }
                blocks.append(isOrdered ? .numbered(id: blocks.count, marker: "\(ordinal).", content: trimmed) : .bullet(id: blocks.count, content: trimmed))
            } else {
                blocks.append(.paragraph(id: blocks.count, content: trimmed))
            }
        }
        flushQuote()
    }

    private static func trimmedAttributed(_ value: AttributedString) -> AttributedString {
        let chars = value.characters
        guard let start = chars.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }),
              let end = chars.lastIndex(where: { !$0.isWhitespace && !$0.isNewline }) else { return AttributedString() }
        return AttributedString(value[start...end])
    }
}
