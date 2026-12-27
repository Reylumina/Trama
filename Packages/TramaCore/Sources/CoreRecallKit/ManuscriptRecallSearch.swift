import CoreTextKit
import Foundation

extension ManuscriptRecallIndex {
    // MARK: - 检索

    private struct SearchEntry {
        let paragraph: ParagraphChunk
        var score: Double
        var matchedTokens: [String]
        var bodyPhrases: [String]
        var titlePhrases: [String]
    }

    private func scopedParagraphs(chapterIndex: Int?) -> [ParagraphChunk] {
        guard let chapterIndex else { return paragraphs }
        return paragraphs.filter { $0.chapterNumber == chapterIndex }
    }

    private func matchingPhrases(inLowercased haystack: String, phrases: [(raw: String, lower: String)]) -> [String] {
        phrases.compactMap { phrase in
            guard !phrase.lower.isEmpty, haystack.contains(phrase.lower) else { return nil }
            return phrase.raw
        }
    }

    private func rankedSearchEntries(
        query: String,
        minimumScore: Double,
        chapterIndex: Int?
    ) -> [SearchEntry] {
        let scoped = scopedParagraphs(chapterIndex: chapterIndex)
        guard !scoped.isEmpty else { return [] }
        let weightedTerms = ManuscriptTokenizer.weightedQueryTerms(for: query)
        let phrases = ManuscriptTokenizer.literalPhrases(in: query)
        guard !weightedTerms.isEmpty || !phrases.isEmpty else { return [] }

        var entries: [Int: SearchEntry] = [:]
        if !weightedTerms.isEmpty,
           let first = scoped.first,
           let last = scoped.last {
            let scopeRange: Range<Int>? = chapterIndex == nil
                ? nil
                : (first.paragraphNumber - 1)..<last.paragraphNumber
            let hits = bm25Index.search(
                queryTerms: weightedTerms,
                k1: 1.5,
                minScore: minimumScore,
                limit: scoped.count,
                documentIndexRange: scopeRange
            )
            for hit in hits {
                guard let paragraph = paragraphByNumber[hit.id] else { continue }
                let tokens = Set(
                    ((titleTokensByChapter[paragraph.chapterNumber] ?? [])
                        + (bodyTokensByParagraph[paragraph.paragraphNumber] ?? []))
                        .map { $0.lowercased() }
                )
                let matched = weightedTerms
                    .map(\.token)
                    .filter { tokens.contains($0.lowercased()) }
                entries[hit.id] = SearchEntry(
                    paragraph: paragraph,
                    score: hit.score,
                    matchedTokens: matched,
                    bodyPhrases: [],
                    titlePhrases: []
                )
            }
        }

        if !phrases.isEmpty {
            let loweredPhrases = phrases.map { (raw: $0, lower: $0.lowercased()) }
            for paragraph in scoped {
                let bodyLower = lowercasedBodyByParagraph[paragraph.paragraphNumber] ?? paragraph.text.lowercased()
                let titleLower = lowercasedTitleByChapter[paragraph.chapterNumber] ?? ""
                var bonus = 0.0
                for phrase in loweredPhrases {
                    guard !phrase.lower.isEmpty,
                          bodyLower.contains(phrase.lower) || titleLower.contains(phrase.lower) else {
                        continue
                    }
                    bonus += 3.0 + min(2.0, Double(phrase.lower.count) * 0.12)
                }
                guard bonus > 0 else { continue }
                let bodyHits = matchingPhrases(inLowercased: bodyLower, phrases: loweredPhrases)
                let titleHits = matchingPhrases(inLowercased: titleLower, phrases: loweredPhrases)
                if var entry = entries[paragraph.paragraphNumber] {
                    entry.score += bonus
                    entry.bodyPhrases = bodyHits
                    entry.titlePhrases = titleHits
                    entries[paragraph.paragraphNumber] = entry
                } else {
                    entries[paragraph.paragraphNumber] = SearchEntry(
                        paragraph: paragraph,
                        score: bonus,
                        matchedTokens: [],
                        bodyPhrases: bodyHits,
                        titlePhrases: titleHits
                    )
                }
            }
        }

        return entries.values
            .filter { $0.score >= minimumScore }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.paragraph.paragraphNumber < rhs.paragraph.paragraphNumber
            }
    }

    private func searchReason(for entry: SearchEntry) -> String {
        var parts: [String] = []
        if !entry.bodyPhrases.isEmpty {
            let shown = entry.bodyPhrases.prefix(2).joined(separator: "、")
            parts.append("正文短语命中「\(shown)」")
        }
        if !entry.titlePhrases.isEmpty {
            let shown = entry.titlePhrases.prefix(2).joined(separator: "、")
            parts.append("标题命中「\(shown)」")
        }
        if !entry.matchedTokens.isEmpty {
            let shown = entry.matchedTokens.prefix(3).joined(separator: "、")
            parts.append("BM25F词元命中「\(shown)」")
        }
        if parts.isEmpty { parts.append("BM25F相关") }
        return parts.joined(separator: "＋")
    }

    public func search(
        query: String,
        maxHits: Int = 12,
        chapterIndex: Int? = nil
    ) -> [ManuscriptSearchHit] {
        let cap = max(1, min(maxHits, 32))
        return Array(lexicalSearchHits(query: query, chapterIndex: chapterIndex).prefix(cap))
    }

    public func lexicalSearchHits(
        query: String,
        minimumScore: Double = 0.05,
        chapterIndex: Int? = nil
    ) -> [ManuscriptSearchHit] {
        return rankedSearchEntries(
            query: query,
            minimumScore: minimumScore,
            chapterIndex: chapterIndex
        )
        .map { entry in
            let paragraph = entry.paragraph
            let chapter = chapterByNumber[paragraph.chapterNumber]
            return ManuscriptSearchHit(
                id: paragraph.paragraphNumber,
                chapterNumber: paragraph.chapterNumber,
                chapterTitle: chapter?.displayTitle ?? "正文",
                paragraphNumber: paragraph.paragraphNumber,
                preview: Self.preview(of: paragraph.text, limit: 180),
                score: entry.score,
                reason: searchReason(for: entry)
            )
        }
    }

    private struct RecallSignals {
        let scoringPhrases: [String]
        let strongPhrases: [String]
        let cooccurrenceTerms: [String]
    }

    private static let quotePhraseRegexes: [NSRegularExpression] = [
        "“([^”]{1,60})”",
        "‘([^’]{1,60})’",
        "「([^」]{1,60})」",
        "『([^』]{1,60})』",
        "《([^》]{1,60})》",
        "〈([^〉]{1,60})〉",
        "【([^】]{1,60})】",
        "\\[([^\\[\\]]{1,60})\\]",
        "［([^［］]{1,60})］",
        "\"([^\"]{1,60})\"",
        "'([^']{1,60})'",
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func recallSignals(in query: String) -> RecallSignals {
        var phrases: [String] = []
        var seen = Set<String>()
        var strongPhrases: [String] = []
        var seenStrong = Set<String>()
        let trimSet = CharacterSet.punctuationCharacters
            .union(.whitespacesAndNewlines)
            .union(CharacterSet(charactersIn: "“”‘’\"'《》〈〉【】[]［］「」『』"))

        func appendPhrase(_ raw: String) {
            let clean = raw.trimmingCharacters(in: trimSet)
            guard clean.count >= 2 else { return }
            let key = clean.lowercased()
            guard seen.insert(key).inserted else { return }
            phrases.append(clean)
        }

        func appendStrongPhrase(_ raw: String) {
            let clean = raw.trimmingCharacters(in: trimSet)
            guard clean.count >= 2 else { return }
            let key = clean.lowercased()
            guard seenStrong.insert(key).inserted else { return }
            strongPhrases.append(clean)
        }

        let ns = query as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        for regex in Self.quotePhraseRegexes {
            for match in regex.matches(in: query, range: fullRange) where match.numberOfRanges > 1 {
                let captured = ns.substring(with: match.range(at: 1))
                appendPhrase(captured)
                appendStrongPhrase(captured)
            }
        }
        let literalPhrases = ManuscriptTokenizer.literalPhrases(in: query)
        for phrase in literalPhrases {
            appendPhrase(phrase)
        }

        let chunks = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if chunks.count == 1, literalPhrases.count == 1, let only = literalPhrases.first {
            appendStrongPhrase(only)
        }
        var terms: [String] = []
        var seenTerms = Set<String>()
        let cooccurrenceSource = chunks.count >= 2 ? chunks : literalPhrases
        if cooccurrenceSource.count >= 2 {
            for chunk in cooccurrenceSource {
                let clean = chunk.trimmingCharacters(in: trimSet)
                guard clean.count >= 2 else { continue }
                let key = clean.lowercased()
                guard !ManuscriptTokenizer.stopTokens.contains(key),
                      seenTerms.insert(key).inserted else { continue }
                terms.append(clean)
            }
        }
        return RecallSignals(
            scoringPhrases: phrases,
            strongPhrases: strongPhrases,
            cooccurrenceTerms: terms.count >= 2 ? terms : []
        )
    }

    struct RecallScore {
        let paragraph: ParagraphChunk
        let score: Double
        let bm25Score: Double
        let hasStrongSignal: Bool
    }

    struct RecallInterval {
        let scene: SceneChunk
        let startParagraph: Int
        let endParagraph: Int
        let hits: [RecallScore]
        let relevance: Double
        let estimatedTokens: Int
    }

    func recallScored(
        query: String,
        minimumScore: Double,
        causalLimit: Int? = nil
    ) -> [RecallScore] {
        guard !paragraphs.isEmpty else { return [] }
        let eligibleParagraphs: [ParagraphChunk]
        let docRange: Range<Int>?
        if let causalLimit {
            let clamped = max(0, min(causalLimit, effectiveUTF16Length))
            guard let lastEligible = paragraphs.lastIndex(where: { NSMaxRange($0.utf16Range) <= clamped }) else {
                return []
            }
            eligibleParagraphs = Array(paragraphs[...lastEligible])
            docRange = 0..<(lastEligible + 1)
        } else {
            eligibleParagraphs = paragraphs
            docRange = nil
        }

        let signals = Self.recallSignals(in: query)
        let scoringPhrases = signals.scoringPhrases.map { $0.lowercased() }.filter { !$0.isEmpty }
        let strongPhrases = signals.strongPhrases.map { $0.lowercased() }.filter { !$0.isEmpty }
        let cooccurrenceTerms = signals.cooccurrenceTerms.map { $0.lowercased() }
        let weightedTerms = ManuscriptTokenizer.weightedQueryTerms(for: query).map { term in
            BM25FEngine.QueryTerm(
                token: term.token,
                weight: term.token.count <= 1 ? term.weight * 0.2 : term.weight
            )
        }
        guard !weightedTerms.isEmpty || !scoringPhrases.isEmpty else { return [] }

        var combined: [Int: Double] = [:]
        var bm25Scores: [Int: Double] = [:]
        var strongSignals = Set<Int>()
        if !weightedTerms.isEmpty {
            let hits = bm25Index.search(
                queryTerms: weightedTerms,
                k1: 1.5,
                minScore: minimumScore,
                limit: eligibleParagraphs.count,
                documentIndexRange: docRange
            )
            for hit in hits {
                bm25Scores[hit.id, default: 0] += hit.score
            }
        }

        for paragraph in eligibleParagraphs {
            let bodyHaystack = lowercasedBodyByParagraph[paragraph.paragraphNumber] ?? paragraph.text.lowercased()
            let titleHaystack = lowercasedTitleByChapter[paragraph.chapterNumber] ?? ""

            let bodyPhraseMatched = scoringPhrases.contains { bodyHaystack.contains($0) }
            let titlePhraseMatched = scoringPhrases.contains { titleHaystack.contains($0) }
            var hasStrongSignal = false
            for needle in strongPhrases {
                if bodyHaystack.contains(needle) || titleHaystack.contains(needle) {
                    hasStrongSignal = true
                    break
                }
            }
            var bodyCooccurrence = false
            var titleCooccurrence = false
            if cooccurrenceTerms.count >= 2 {
                bodyCooccurrence = cooccurrenceTerms.allSatisfy { bodyHaystack.contains($0) }
                titleCooccurrence = cooccurrenceTerms.allSatisfy { titleHaystack.contains($0) }
                if bodyCooccurrence || titleCooccurrence {
                    hasStrongSignal = true
                }
            }
            if hasStrongSignal {
                strongSignals.insert(paragraph.paragraphNumber)
            }

            let bm25Score = bm25Scores[paragraph.paragraphNumber] ?? 0
            let hasLiteralSignal = bodyPhraseMatched
                || titlePhraseMatched
                || bodyCooccurrence
                || titleCooccurrence
            guard bm25Score > 0 || hasLiteralSignal else { continue }

            let baseScore = bm25Score > 0 ? bm25Score : Self.literalFallbackScore
            let boost: Double
            if bodyPhraseMatched || bodyCooccurrence {
                boost = Self.bodySignalBoost
            } else if titlePhraseMatched || titleCooccurrence {
                boost = Self.titleSignalBoost
            } else {
                boost = 0
            }
            combined[paragraph.paragraphNumber] = baseScore * (1.0 + boost)
        }

        return combined.compactMap { number, score -> RecallScore? in
            guard score > 0, let paragraph = paragraphByNumber[number] else { return nil }
            return RecallScore(
                paragraph: paragraph,
                score: score,
                bm25Score: bm25Scores[number] ?? 0,
                hasStrongSignal: strongSignals.contains(number)
            )
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.paragraph.paragraphNumber < rhs.paragraph.paragraphNumber
        }
    }
}
