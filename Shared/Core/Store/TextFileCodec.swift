import CoreModelKit
import Foundation
import UniformTypeIdentifiers


/// 协调读取文件选择器提供的安全作用域 URL，读取前校验体积上限。
enum SecurityScopedFileReader {
    static let bytesPerMiB = 1_048_576

    static func read(
        _ url: URL,
        maxBytes: Int,
        tooLargeError: (Int) -> Error
    ) throws -> Data {
        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: url,
            options: .withoutChanges,
            error: &coordinationError
        ) { readableURL in
            readResult = Result {
                try readBounded(readableURL, maxBytes: maxBytes, tooLargeError: tooLargeError)
            }
        }
        if let readResult {
            return try readResult.get()
        }
        if let direct = try? readBounded(url, maxBytes: maxBytes, tooLargeError: tooLargeError) {
            return direct
        }
        if let coordinationError {
            throw coordinationError
        }
        return try readBounded(url, maxBytes: maxBytes, tooLargeError: tooLargeError)
    }

    private static func readBounded(
        _ url: URL,
        maxBytes: Int,
        tooLargeError: (Int) -> Error
    ) throws -> Data {
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > maxBytes {
            throw tooLargeError(size)
        }
        let data = try Data(contentsOf: url)
        if data.count > maxBytes {
            throw tooLargeError(data.count)
        }
        return data
    }
}

/// 正文导出格式：Markdown 保留原始标题与行内标记，纯文本剥离 Markdown 语法。
enum BodyExportFormat: String, CaseIterable, Identifiable {
    case markdown
    case plainText

    var id: String { rawValue }

    var title: String {
        switch self {
        case .markdown: "Markdown (.md)"
        case .plainText: "纯文本 (.txt)"
        }
    }

    var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .plainText: "txt"
        }
    }

    var contentType: UTType {
        switch self {
        case .markdown: UTType(filenameExtension: "md") ?? .plainText
        case .plainText: .plainText
        }
    }
}

/// 文本导入解码与正文导出格式化工具，处理常见编码回退与换行规范。
enum TextFileCodec {
    static let maxImportBytes = 12 * SecurityScopedFileReader.bytesPerMiB
    static let allowedExtensions: Set<String> = ["txt", "text", "md", "markdown"]

    static var importContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .text]
        for ext in ["md", "markdown"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }

    private struct RegexRule {
        let regex: NSRegularExpression
        let template: String

        init?(_ pattern: String, _ template: String) {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            self.regex = regex
            self.template = template
        }
    }

    private static let bomEncodings: [(bom: [UInt8], encoding: String.Encoding)] = [
        ([0xEF, 0xBB, 0xBF], .utf8),
        ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian),
        ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian),
        ([0xFF, 0xFE], .utf16LittleEndian),
        ([0xFE, 0xFF], .utf16BigEndian),
    ]

    private static let gb18030Encoding: String.Encoding = {
        let cfEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }()

    private static let blockPrefixRules: [RegexRule] = [
        RegexRule(#"^\s{0,3}#{1,6}\s+"#, ""),
        RegexRule(#"^\s{0,3}(?:>\s?)+"#, ""),
        RegexRule(#"^\s*[-*+]\s+"#, ""),
        RegexRule(#"^\s*\d+\.\s+"#, ""),
    ].compactMap { $0 }

    private static let inlineMarkdownRules: [RegexRule] = [
        RegexRule(#"!\[([^\]]*)\]\([^)]+\)"#, "$1"),
        RegexRule(#"\[([^\]]+)\]\([^)]+\)"#, "$1"),
        RegexRule(#"`([^`]+)`"#, "$1"),
        RegexRule(#"(\*\*|__|~~)(.*?)\1"#, "$2"),
        RegexRule(#"(\*|_)(.*?)\1"#, "$2"),
    ].compactMap { $0 }

    enum CodecError: LocalizedError {
        case unsupportedExtension(String)
        case unsupportedEncoding
        case containsNullByte

        var errorDescription: String? {
            switch self {
            case .unsupportedExtension(let ext):
                "不支持导入 .\(ext) 文件，仅支持 txt、text、md、markdown。"
            case .unsupportedEncoding:
                "无法识别文件编码，请使用 UTF-8、UTF-16 或 GBK/GB18030 纯文本。"
            case .containsNullByte:
                "文件内容包含无效空字符，无法作为纯文本导入。"
            }
        }
    }

    static func validateExtension(_ url: URL) throws {
        let ext = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ext.isEmpty || allowedExtensions.contains(ext) else {
            throw CodecError.unsupportedExtension(ext)
        }
    }

    static func decode(_ data: Data) throws -> String {
        let raw: String?
        if let entry = bomEncodings.first(where: { data.starts(with: $0.bom) }) {
            raw = String(data: data.dropFirst(entry.bom.count), encoding: entry.encoding)
        } else {
            raw = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: gb18030Encoding)
        }
        guard let decoded = raw else {
            throw CodecError.unsupportedEncoding
        }
        guard !decoded.contains("\0") else {
            throw CodecError.containsNullByte
        }
        return normalizeNewlines(decoded)
    }

    static func normalizeNewlines(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static let markdownTriggerChars: Set<Character> = [
        "#", ">", "-", "*", "+", "[", "`", "_", "~",
    ]

    /// 导出纯文本前剥离 Markdown 语法标记并统一换行符；普通正文行跳过正则直接透传。
    static func plainTextForExport(from source: String) -> String {
        let lines = normalizeNewlines(source).components(separatedBy: "\n")
        var result: [String] = []
        result.reserveCapacity(lines.count)
        var fenceChar: Character?
        var fenceLength = 0

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if fenceChar == nil {
                if let prefix = fencePrefix(in: trimmed) {
                    fenceChar = prefix.char
                    fenceLength = prefix.length
                    continue
                }
                if isHorizontalRule(trimmed) {
                    continue
                }
                let hasBlockPrefix = trimmed.first.map { markdownTriggerChars.contains($0) || $0.isNumber } ?? false
                let hasInlineMarker = line.contains(where: { markdownTriggerChars.contains($0) })
                let afterBlock = hasBlockPrefix ? applying(blockPrefixRules, to: line) : line
                let cleaned = hasInlineMarker ? applying(inlineMarkdownRules, to: afterBlock) : afterBlock
                result.append(cleaned)
            } else if let active = fenceChar,
                      trimmed.count >= fenceLength,
                      trimmed.allSatisfy({ $0 == active }) {
                fenceChar = nil
                fenceLength = 0
            } else {
                result.append(line)
            }
        }
        return result.joined(separator: "\n")
    }

    static func exportFilename(title: String, format: BodyExportFormat = .plainText) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\*?\"<>|\r\n")
        let parts = title.components(separatedBy: invalid)
        let sanitized = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = sanitized.isEmpty ? "正文" : sanitized
        return "\(base).\(format.fileExtension)"
    }

    @MainActor
    static func loadExport(
        manuscriptDoc: ManuscriptDocument,
        files: FileStore,
        format: BodyExportFormat
    ) async throws -> String {
        let projectID = manuscriptDoc.projectID
        let snapshot = manuscriptDoc.exportSourceSnapshot()
        return try await Task.detached(priority: .userInitiated) {
            let raw: String
            switch snapshot {
            case .loaded(let text):
                raw = text
            case .window(let startPage, let tailText):
                var assembled = ""
                for pageIdx in 0..<startPage {
                    guard let page = files.loadBodyPage(projectID, index: pageIdx) else {
                        throw FileStore.BodyLoadError.missingPage(pageIdx)
                    }
                    assembled += page
                }
                raw = assembled + tailText
            case .pagedOnDisk:
                switch files.loadBodyResult(projectID) {
                case .loaded(let body):
                    raw = body.text
                case .missing:
                    raw = ""
                case .keyUnavailable:
                    throw FileStore.BodyLoadError.payloadUnavailable("系统钥匙串加密密钥暂时不可用")
                case .corrupted:
                    throw FileStore.BodyLoadError.payloadUnavailable("正文分页数据损坏或无法解密")
                }
            }
            return switch format {
            case .markdown: normalizeNewlines(raw)
            case .plainText: plainTextForExport(from: raw)
            }
        }.value
    }

    private static func applying(_ rules: [RegexRule], to line: String) -> String {
        var text = line
        for rule in rules {
            let range = NSRange(location: 0, length: (text as NSString).length)
            text = rule.regex.stringByReplacingMatches(
                in: text,
                options: [],
                range: range,
                withTemplate: rule.template
            )
        }
        return text
    }

    private static func fencePrefix(in trimmed: String) -> (char: Character, length: Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix { $0 == first }.count
        guard count >= 3 else { return nil }
        return (first, count)
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first,
              first == "-" || first == "*" || first == "_"
        else { return false }
        return compact.allSatisfy { $0 == first }
    }
}
