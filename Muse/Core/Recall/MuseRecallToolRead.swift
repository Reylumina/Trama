import Foundation

extension MuseRecallTools {
    // MARK: - read_manuscript

    static func executeRead(
        paragraph: Int?,
        before: Int?,
        after: Int?,
        chapter: Int?,
        startParagraph: Int?,
        maxParagraphs: Int?,
        delivered: Set<Int>,
        index: ManuscriptRecallIndex
    ) -> ToolResult {
        guard !index.paragraphs.isEmpty else {
            return ToolResult(output: "续写锚点之前还没有正文段落。")
        }
        if let paragraph {
            return executeReadAround(
                target: paragraph,
                before: before,
                after: after,
                delivered: delivered,
                index: index
            )
        }
        if let chapter {
            return executeReadChapter(
                chapterNumber: chapter,
                startParagraph: startParagraph,
                maxParagraphs: maxParagraphs,
                delivered: delivered,
                index: index
            )
        }
        return ToolResult(
            output: "请提供 paragraph（1-based 全局段号，围绕该段读取）或 chapter（1-based 章号，按章连续读取）。例如：\(readManuscriptName)(paragraph: 42) 或 \(readManuscriptName)(chapter: 3, start_paragraph: 120, max_paragraphs: 6)。"
        )
    }

    private static func executeReadAround(
        target: Int,
        before: Int?,
        after: Int?,
        delivered: Set<Int>,
        index: ManuscriptRecallIndex
    ) -> ToolResult {
        let total = index.paragraphs.count
        guard target >= 1, target <= total else {
            return ToolResult(
                output: "未找到 [P\(target)]。续写锚点之前可读取的段号范围是 [P1]–[P\(total)]。"
            )
        }

        let beforeInput = max(0, before ?? defaultReadBefore)
        let afterInput = max(0, after ?? defaultReadAfter)
        let requestedLower = max(1, target - min(beforeInput, total))
        let requestedUpper = min(total, target + min(afterInput, total))
        let requestedChunks = index.paragraphs(in: requestedLower...requestedUpper)
        guard !requestedChunks.isEmpty else {
            return ToolResult(output: "未找到可读取的连续段落。")
        }

        let requestedSpan = requestedLower == requestedUpper
            ? "[P\(requestedLower)]"
            : "[P\(requestedLower)]–[P\(requestedUpper)]"
        if requestedChunks.allSatisfy({ delivered.contains($0.paragraphNumber) }) {
            let label = readCollapseLabel(start: requestedLower, end: requestedUpper)
            let hint: String
            if requestedLower == requestedUpper {
                hint = "\(label)\n该段已在本轮前文提供，略。可调整 before/after 范围改读相邻段落，或直接依据前文作答。"
            } else {
                hint = "\(label)\n所请求区间 \(requestedSpan) 已在本轮前文完整提供，略。可调整 before/after 范围、改读相邻段号，或直接依据前文作答。"
            }
            return ToolResult(
                output: "【连续精读｜中心 [P\(target)]｜范围 \(requestedSpan)】\n\n\(hint)"
            )
        }

        let contentBudget = maxOutputCharacters - 400
        func renderCandidate(lower: Int, upper: Int) -> ReadBodyResult {
            renderReadBody(
                paragraphs: index.paragraphs(in: lower...upper),
                index: index,
                delivered: delivered,
                includeChapterHeaders: true,
                characterBudget: contentBudget
            )
        }

        let targetProbe = renderCandidate(lower: target, upper: target)
        if !delivered.contains(target), targetProbe.included.isEmpty {
            return ToolResult(
                output: "第 \(target) 段批注与原文合计超过单次 \(maxOutputCharacters) 字上限，无法在不截断句子的前提下返回整段原文。"
            )
        }

        var includedLower = target
        var includedUpper = target
        var offset = 1
        while includedLower > requestedLower || includedUpper < requestedUpper {
            var expanded = false
            if target - offset >= requestedLower {
                let candidateLower = target - offset
                let probe = renderCandidate(lower: candidateLower, upper: includedUpper)
                if probe.included.count == includedUpper - candidateLower + 1 {
                    includedLower = candidateLower
                    expanded = true
                }
            }
            if target + offset <= requestedUpper {
                let candidateUpper = target + offset
                let probe = renderCandidate(lower: includedLower, upper: candidateUpper)
                if probe.included.count == candidateUpper - includedLower + 1 {
                    includedUpper = candidateUpper
                    expanded = true
                }
            }
            guard expanded else { break }
            offset += 1
        }

        func compose(lower: Int, upper: Int, body: ReadBodyResult) -> String {
            guard let first = body.included.first, let last = body.included.last else {
                return ""
            }
            let range = first.paragraphNumber == last.paragraphNumber
                ? "[P\(first.paragraphNumber)]"
                : "[P\(first.paragraphNumber)]–[P\(last.paragraphNumber)]"
            let header = "【连续精读｜中心 [P\(target)]｜范围 \(range)】"
            let requestedBeforeRemaining = first.paragraphNumber - requestedLower
            let requestedAfterRemaining = requestedUpper - last.paragraphNumber
            let bookBeforeRemaining = first.paragraphNumber - 1
            let bookAfterRemaining = total - last.paragraphNumber
            var footerLines: [String] = []
            if requestedBeforeRemaining > 0 || requestedAfterRemaining > 0 {
                footerLines.append(
                    "单次 \(maxOutputCharacters) 字上限，已按整段边界截断；请求范围内前侧剩余 \(requestedBeforeRemaining) 段、后侧剩余 \(requestedAfterRemaining) 段。"
                )
            } else {
                footerLines.append("已完整覆盖请求范围，前后均按整段边界输出。")
            }
            footerLines.append(
                "前后剩余：前侧剩余 \(bookBeforeRemaining) 段，后侧剩余 \(bookAfterRemaining) 段。"
            )
            var hints: [String] = []
            if first.paragraphNumber > 1 {
                hints.append(
                    "继续前读：\(readManuscriptName)(paragraph: \(first.paragraphNumber - 1), before: \(beforeInput), after: 0)"
                )
            }
            if last.paragraphNumber < total {
                hints.append(
                    "继续后读：\(readManuscriptName)(paragraph: \(last.paragraphNumber + 1), before: 0, after: \(afterInput))"
                )
            }
            if hints.isEmpty {
                footerLines.append("已到续写锚点之前的正文边界。")
            } else {
                footerLines.append(hints.joined(separator: "；"))
            }
            return header + "\n\n" + body.text + "\n\n" + footerLines.joined(separator: "\n")
        }

        var body = renderCandidate(lower: includedLower, upper: includedUpper)
        var output = compose(lower: includedLower, upper: includedUpper, body: body)
        while output.count > maxOutputCharacters,
              includedLower < target || includedUpper > target {
            if includedUpper > target {
                includedUpper -= 1
            } else {
                includedLower += 1
            }
            body = renderCandidate(lower: includedLower, upper: includedUpper)
            output = compose(lower: includedLower, upper: includedUpper, body: body)
        }
        guard output.count <= maxOutputCharacters, !body.included.isEmpty else {
            return ToolResult(
                output: "第 \(target) 段批注与原文合计超过单次 \(maxOutputCharacters) 字上限，无法在不截断句子的前提下返回整段原文。"
            )
        }
        return ToolResult(output: output, newlyDeliveredParagraphs: body.newlyDelivered)
    }

    private static func executeReadChapter(
        chapterNumber: Int,
        startParagraph: Int?,
        maxParagraphs: Int?,
        delivered: Set<Int>,
        index: ManuscriptRecallIndex
    ) -> ToolResult {
        guard let chapter = index.chapter(chapterNumber) else {
            return ToolResult(
                output: index.chapters.isEmpty
                    ? "续写锚点之前还没有正文。"
                    : "未找到第 \(chapterNumber) 章。当前仅可读取续写锚点之前的第 1–\(index.chapters.count) 章。"
            )
        }
        guard !chapter.paragraphs.isEmpty, chapter.startParagraph > 0 else {
            return ToolResult(
                output: "第 \(chapterNumber) 章 · \(chapter.displayTitle) 暂无正文段落。"
            )
        }

        let chapterLower = chapter.startParagraph
        let chapterUpper = chapter.endParagraph
        let requestedStart: Int
        if let startParagraph {
            guard startParagraph >= chapterLower, startParagraph <= chapterUpper else {
                return ToolResult(
                    output: "第 \(chapterNumber) 章的段号范围是 [P\(chapterLower)]–[P\(chapterUpper)]，start_paragraph=\(startParagraph) 超出该范围。"
                )
            }
            requestedStart = startParagraph
        } else {
            requestedStart = chapterLower
        }

        let following = chapter.paragraphs.filter { $0.paragraphNumber >= requestedStart }
        guard !following.isEmpty else {
            return ToolResult(
                output: "第 \(chapterNumber) 章在指定起点之后没有可读段落。"
            )
        }
        let candidates: [ParagraphChunk]
        if let maxParagraphs {
            candidates = Array(following.prefix(max(1, maxParagraphs)))
        } else {
            candidates = following
        }
        guard let firstCandidate = candidates.first, let lastCandidate = candidates.last else {
            return ToolResult(output: "第 \(chapterNumber) 章指定范围内没有可读取的完整段落。")
        }

        let requestedLower = firstCandidate.paragraphNumber
        let requestedUpper = lastCandidate.paragraphNumber
        let requestedSpan = requestedLower == requestedUpper
            ? "[P\(requestedLower)]"
            : "[P\(requestedLower)]–[P\(requestedUpper)]"
        if candidates.allSatisfy({ delivered.contains($0.paragraphNumber) }) {
            let label = readCollapseLabel(start: requestedLower, end: requestedUpper)
            return ToolResult(
                output: "【章节精读｜第 \(chapter.chapterNumber) 章 · \(chapter.displayTitle)｜请求 \(requestedSpan)】\n\n\(label)\n所请求区间 \(requestedSpan) 已在本轮前文完整提供，略。可调整 start_paragraph 或 max_paragraphs 改读其他段落，或直接依据前文作答。"
            )
        }

        let contentBudget = maxOutputCharacters - 400
        func render(_ paragraphs: [ParagraphChunk]) -> ReadBodyResult {
            renderReadBody(
                paragraphs: paragraphs,
                index: index,
                delivered: delivered,
                includeChapterHeaders: false,
                characterBudget: contentBudget
            )
        }

        var body = render(candidates)
        guard let firstIncluded = body.included.first else {
            return ToolResult(
                output: "第 \(firstCandidate.paragraphNumber) 段批注与原文合计超过单次 \(maxOutputCharacters) 字上限，无法在不截断句子的前提下返回整段原文。"
            )
        }

        func compose(_ included: [ParagraphChunk], bodyText: String) -> String {
            guard let first = included.first, let last = included.last else { return "" }
            let range = first.paragraphNumber == last.paragraphNumber
                ? "[P\(first.paragraphNumber)]"
                : "[P\(first.paragraphNumber)]–[P\(last.paragraphNumber)]"
            let header = "【章节精读｜第 \(chapter.chapterNumber) 章 · \(chapter.displayTitle)｜读取 \(range)】"
            let next = last.paragraphNumber + 1
            let beforeRemaining = first.paragraphNumber - chapterLower
            let afterRemaining = chapterUpper - last.paragraphNumber
            let remainingRequested = requestedUpper - last.paragraphNumber
            var footer: String
            if remainingRequested > 0 {
                footer = "…（达到单次 \(maxOutputCharacters) 字上限或 max_paragraphs 上限；前侧剩余 \(beforeRemaining) 段，后侧剩余 \(afterRemaining) 段；下一轮请调用 \(readManuscriptName)(chapter: \(chapter.chapterNumber), start_paragraph: \(next)) 继续读取。）"
            } else if next <= chapterUpper {
                footer = "…（请求范围已读完，本章尚有后续段落；前侧剩余 \(beforeRemaining) 段，后侧剩余 \(afterRemaining) 段；下一轮请调用 \(readManuscriptName)(chapter: \(chapter.chapterNumber), start_paragraph: \(next)) 继续读取。）"
            } else if chapterUpper < (index.paragraphs.last?.paragraphNumber ?? chapterUpper) {
                footer = "（已读至本章第 \(chapterUpper) 段；前侧剩余 \(beforeRemaining) 段，后侧剩余 0 段。下一轮可调用 \(readManuscriptName)(paragraph: \(next)) 读取后续章节。）"
            } else {
                footer = "（已读至本章第 \(chapterUpper) 段，并已到续写锚点之前的正文边界；前侧剩余 \(beforeRemaining) 段。）"
            }
            return header + "\n\n" + bodyText + "\n\n" + footer
        }

        var included = body.included
        var output = compose(included, bodyText: body.text)
        while output.count > maxOutputCharacters, included.count > 1 {
            let reducedUpper = included[included.count - 2].paragraphNumber
            let reduced = index.paragraphs(in: included[0].paragraphNumber...reducedUpper)
            body = render(reduced)
            included = body.included
            output = compose(included, bodyText: body.text)
        }
        guard output.count <= maxOutputCharacters, !included.isEmpty else {
            return ToolResult(
                output: "第 \(firstIncluded.paragraphNumber) 段批注与原文合计超过单次 \(maxOutputCharacters) 字上限，无法在不截断句子的前提下返回整段原文。"
            )
        }
        return ToolResult(
            output: output,
            newlyDeliveredParagraphs: body.newlyDelivered
        )
    }

    private static func renderReadBody(
        paragraphs: [ParagraphChunk],
        index: ManuscriptRecallIndex,
        delivered: Set<Int>,
        includeChapterHeaders: Bool,
        characterBudget: Int
    ) -> ReadBodyResult {
        var accumulator = ReadBodyAccumulator()
        for paragraph in paragraphs {
            let title = index.chapter(paragraph.chapterNumber)?.displayTitle ?? "正文"
            if !accumulator.append(
                paragraph,
                chapterTitle: title,
                delivered: delivered,
                includeChapterHeaders: includeChapterHeaders,
                characterBudget: characterBudget
            ) {
                break
            }
        }
        return ReadBodyResult(
            text: accumulator.text,
            included: accumulator.included,
            newlyDelivered: accumulator.newlyDelivered
        )
    }
}
