import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// 与领域无关的中文分句、句级去重与长度裁剪工具。
///
/// 独立沉淀在 `CoreTextKit`，供账本归约、同步解析与审计工具共同复用，避免底层反依赖同步层。
public enum NarrativeTextUtilities {
    private static let comparisonPunctuation = Set("，,。；;：:！？!?、·•・\"'“”‘’「」『』（）()【】[]—-… \t\r\n")
    private static let sentenceTerminators: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
    private static let trailingClosers: Set<Character> = ["”", "’", "」", "』", "）", ")", "】", "]", "\"", "'"]

    /// 名称归一化：去首尾与内部全部空白、统一小写并折叠常见全半角符号。
    public static func normalizeName(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text.lowercased() {
            if ch.isWhitespace || ch == "\u{3000}" { continue }
            switch ch {
            case "（": out.append("(")
            case "）": out.append(")")
            case "－", "—", "–": out.append("-")
            default: out.append(ch)
            }
        }
        return out
    }

    public static func comparisonKey(_ text: String) -> String {
        text.lowercased().filter {
            !$0.isWhitespace && !comparisonPunctuation.contains($0)
        }
    }

    public static func deduplicatedNonEmptyStrings(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// 跨平台分句：Apple 平台优先 `NLTokenizer(.sentence)`，其他平台使用标点边界扫描回退。
    public static func splitSentences(_ text: String) -> [String] {
        let paragraphs = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return [] }

        var sentences: [String] = []
        for para in paragraphs {
            #if canImport(NaturalLanguage)
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = para
            var paraSentences: [String] = []
            tokenizer.enumerateTokens(in: para.startIndex..<para.endIndex) { range, _ in
                let piece = String(para[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty else { return true }
                if !paraSentences.isEmpty, piece.allSatisfy({ trailingClosers.contains($0) }) {
                    paraSentences[paraSentences.count - 1] += piece
                } else {
                    paraSentences.append(piece)
                }
                return true
            }
            if paraSentences.isEmpty {
                sentences.append(para)
            } else {
                sentences.append(contentsOf: paraSentences)
            }
            #else
            sentences.append(contentsOf: splitSentencesByPunctuation(para))
            #endif
        }
        return sentences
    }

    private static func splitSentencesByPunctuation(_ paragraph: String) -> [String] {
        var result: [String] = []
        var start = paragraph.startIndex
        var idx = start
        while idx < paragraph.endIndex {
            let ch = paragraph[idx]
            if sentenceTerminators.contains(ch) {
                var end = paragraph.index(after: idx)
                while end < paragraph.endIndex, trailingClosers.contains(paragraph[end]) {
                    end = paragraph.index(after: end)
                }
                let piece = String(paragraph[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { result.append(piece) }
                start = end
                idx = end
                continue
            }
            idx = paragraph.index(after: idx)
        }
        if start < paragraph.endIndex {
            let tail = String(paragraph[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { result.append(tail) }
        }
        return result.isEmpty ? [paragraph] : result
    }

    private static func joinParagraph(_ sentences: [String], separator: String = "") -> String {
        var out = ""
        for sentence in sentences {
            if !out.isEmpty {
                if !separator.isEmpty {
                    out.append(separator)
                } else if let last = out.last,
                          !sentenceTerminators.contains(last),
                          !trailingClosers.contains(last) {
                    out.append("。")
                }
            }
            out.append(sentence)
        }
        return out
    }

    /// 旧内容只读：新内容按换行与句末标点切句，剔除旧文本已包含的句子后追加，防止覆盖历史设定与因果。
    public static func appendUniqueSentences(
        _ existing: String,
        _ incoming: String,
        separator: String = "\n"
    ) -> String {
        let oldText = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let newText = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newText.isEmpty else { return existing }
        guard !oldText.isEmpty else { return newText }

        let oldKey = comparisonKey(oldText)
        var seen = Set<String>()
        var additions: [String] = []
        for piece in splitSentences(newText) {
            let key = comparisonKey(piece)
            guard !key.isEmpty, !oldKey.contains(key), seen.insert(key).inserted else { continue }
            additions.append(piece)
        }
        guard !additions.isEmpty else { return existing }
        let block = separator.isEmpty ? joinParagraph(additions) : additions.joined(separator: separator)
        return oldText + "\n" + block
    }

    /// 按完整句子顺序裁剪长度，避免抽取或展示时跳掉中间句造成断章取义。
    public static func trimToSentenceBoundary(_ text: String, maxLength: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength, maxLength > 0 else { return trimmed }
        let sentences = splitSentences(trimmed)
        guard !sentences.isEmpty else { return String(trimmed.prefix(maxLength)) }

        var kept: [String] = []
        var used = 0
        for sentence in sentences {
            let cost = kept.isEmpty ? sentence.count : (sentence.count + 1)
            if used + cost > maxLength {
                break
            }
            kept.append(sentence)
            used += cost
        }
        if !kept.isEmpty {
            return joinParagraph(kept)
        }
        let first = sentences[0]
        let slice = String(first.prefix(maxLength))
        let softBreaks: Set<Character> = ["，", ",", "；", ";", "、", "：", ":"]
        if let breakIdx = slice.lastIndex(where: { softBreaks.contains($0) }),
           slice.distance(from: slice.startIndex, to: breakIdx) >= maxLength / 2 {
            return String(slice[..<breakIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return slice
    }

    /// 清除字段自身重复句，并剔除已在对照字段中完整出现的句子。
    public static func deduplicateCrossFieldText(
        primary: String,
        referenceTexts: [String]
    ) -> String {
        let cleanPrimary = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrimary.isEmpty else { return "" }
        let refKeys = referenceTexts
            .map { comparisonKey($0) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var kept: [String] = []
        for sentence in splitSentences(cleanPrimary) {
            let key = comparisonKey(sentence)
            guard !key.isEmpty else { continue }
            let coveredByRef = refKeys.contains { $0.contains(key) }
            guard !coveredByRef, seen.insert(key).inserted else { continue }
            kept.append(sentence)
        }
        guard !kept.isEmpty else { return "" }
        return joinParagraph(kept)
    }
}
