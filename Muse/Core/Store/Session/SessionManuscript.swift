import CoreModelKit
import CoreRecallKit
import CoreTextKit
import Foundation

extension ProjectSession {

    // MARK: - 正文编辑与锚点维护

    func updateManuscript(
        _ text: String,
        editedRange: NSRange? = nil,
        replacementUTF16Length: Int = 0
    ) {
        manuscriptDoc.updateManuscript(
            text,
            editedRange: editedRange,
            replacementUTF16Length: replacementUTF16Length
        )
    }

    func adjustOffsetsForManuscriptEdit(
        oldText: String,
        newText: String,
        baseOffset: Int = 0,
        editedRange: NSRange? = nil,
        replacementUTF16Length: Int = 0
    ) {
        let editRange: NSRange
        let newEditLength: Int
        if let editedRange {
            editRange = editedRange
            newEditLength = replacementUTF16Length
        } else {
            guard oldText != newText, !textHasPureTailAppend(oldText: oldText, newText: newText) else {
                return
            }
            guard let diff = ManuscriptDocument.utf16EditDiff(oldText: oldText, newText: newText) else { return }
            editRange = diff.range
            newEditLength = diff.replacementLength
        }

        let oldEditLength = editRange.length
        guard oldEditLength > 0 || newEditLength > 0 else { return }
        let delta = newEditLength - oldEditLength
        let globalPrefix = baseOffset + editRange.location
        let globalOldEnd = globalPrefix + oldEditLength

        func shift(_ offset: Int) -> Int {
            if offset >= globalOldEnd {
                return max(0, offset + delta)
            }
            if offset > globalPrefix {
                return globalPrefix
            }
            return offset
        }

        if let anchor = continuationAnchor, anchor > globalPrefix {
            continuationAnchor = shift(anchor)
        }
        if !bodyAppendReceipts.isEmpty {
            bodyAppendReceipts = bodyAppendReceipts.compactMap { receipt in
                let receiptEnd = receipt.location + (receipt.text as NSString).length
                if receipt.location >= globalOldEnd {
                    var shifted = receipt
                    shifted.location = max(0, receipt.location + delta)
                    return shifted
                }
                if receiptEnd <= globalPrefix {
                    return receipt
                }
                return nil
            }
        }
    }

    private func textHasPureTailAppend(oldText: String, newText: String) -> Bool {
        !oldText.isEmpty && newText.count >= oldText.count && newText.hasPrefix(oldText)
    }

    @discardableResult
    func insertIntoManuscript(_ text: String, at offset: Int) -> BodyAppendReceipt {
        loadManuscriptIfNeeded()
        guard !isReadOnly, !manuscriptDoc.isWindowEditing else {
            return BodyAppendReceipt(location: max(0, offset), text: "")
        }
        let previousText = manuscriptDoc.storedManuscript
        let ns = previousText as NSString
        let safe = max(0, min(offset, ns.length))
        let updated = ns.replacingCharacters(
            in: NSRange(location: safe, length: 0),
            with: text
        )
        manuscriptDoc.replaceStoredManuscript(updated)
        recallIndexCache.invalidate()
        let insertedUTF16 = (text as NSString).length
        adjustOffsetsForManuscriptEdit(
            oldText: previousText,
            newText: updated,
            baseOffset: 0,
            editedRange: NSRange(location: safe, length: 0),
            replacementUTF16Length: insertedUTF16
        )
        manuscriptDoc.markFullLoadedAndDirty(rescan: true)

        let receipt = BodyAppendReceipt(location: safe, text: text)
        recordBodyAppendReceipt(receipt)
        scheduleSave()
        return receipt
    }

    @discardableResult
    func undoLastBodyAppend() -> BodyAppendReceipt? {
        guard !isReadOnly else { return nil }
        guard let receipt = bodyAppendReceipts.popLast() else { return nil }
        if let handledInWindow = manuscriptDoc.undoReceiptPreservingWindow(receipt) {
            if handledInWindow {
                scheduleSave()
                return receipt
            }
        }
        loadManuscriptIfNeeded()
        guard !isReadOnly, !manuscriptDoc.isWindowEditing else {
            bodyAppendReceipts.append(receipt)
            return nil
        }
        let ns = manuscriptDoc.storedManuscript as NSString
        let start = max(0, min(receipt.location, ns.length))
        let length = (receipt.text as NSString).length
        let safeLength = max(0, min(length, ns.length - start))
        let current = ns.substring(with: NSRange(location: start, length: safeLength))
        guard current == receipt.text else {
            bodyAppendReceipts.append(receipt)
            return nil
        }
        let previousText = manuscriptDoc.storedManuscript
        let updated = ns.replacingCharacters(
            in: NSRange(location: start, length: safeLength),
            with: ""
        )
        manuscriptDoc.replaceStoredManuscript(updated)
        recallIndexCache.invalidate()
        adjustOffsetsForManuscriptEdit(
            oldText: previousText,
            newText: updated,
            baseOffset: 0,
            editedRange: NSRange(location: start, length: safeLength),
            replacementUTF16Length: 0
        )
        manuscriptDoc.markFullLoadedAndDirty(rescan: true)
        scheduleSave()
        return receipt
    }

    @discardableResult
    func appendToManuscript(_ text: String) -> BodyAppendReceipt {
        if let receipt = manuscriptDoc.appendTextPreservingWindow(text) {
            recordBodyAppendReceipt(receipt)
            scheduleSave()
            return receipt
        }
        loadManuscriptIfNeeded()
        let paragraph = text.trimmingCharacters(in: .newlines)
        let body = manuscriptDoc.storedManuscript
        let separator = ManuscriptDocument.paragraphSeparator(for: body, paragraph: paragraph)
        let end = (body as NSString).length
        return insertIntoManuscript(separator + paragraph, at: end)
    }

    private func recordBodyAppendReceipt(_ receipt: BodyAppendReceipt) {
        bodyAppendReceipts.append(receipt)
        if bodyAppendReceipts.count > 100 {
            bodyAppendReceipts.removeFirst(bodyAppendReceipts.count - 100)
        }
    }

    func replaceManuscript(_ text: String) {
        guard !isReadOnly else { return }
        continuationAnchor = nil
        bodyAppendReceipts = []
        PreferencesStore.shared.clearReaderState(projectID: project.id)
        manuscriptDoc.prepareForFullReplacement(with: text)
        scheduleSave()
    }

    func replaceLoadedState(project: Project, fileStore: FileStore) {
        payloadSaveChannel.invalidateAndReset()
        savesQuiesced = false
        nextSaveKind = .all
        isReadOnly = false
        isDirty = false

        self.project = project
        manuscriptDoc.projectTitle = project.title
        let loadedPayload: ProjectPayload
        let loadedMetaResult = fileStore.loadBodyMetaResult(project.id)
        switch fileStore.loadPayloadResult(project.id) {
        case .loaded(let loaded):
            loadedPayload = loaded
        case .missing:
            loadedPayload = ProjectPayload()
        case .corrupted, .keyUnavailable:
            loadedPayload = ProjectPayload()
            isReadOnly = true
        }
        let loadedMeta: FileStore.BodyMeta?
        switch loadedMetaResult {
        case .loaded(let meta):
            loadedMeta = meta
        case .missing:
            loadedMeta = nil
        case .corrupted, .keyUnavailable:
            loadedMeta = nil
            isReadOnly = true
        }
        continuationAnchor = loadedPayload.continuationAnchor
        bodyAppendReceipts = loadedPayload.bodyAppendReceipts
        bodyPromptSendWhole = loadedPayload.bodyPromptSendWhole
        bodyPromptTailCodePoints = loadedPayload.bodyPromptTailCodePoints
        reFoldBoundary = loadedPayload.reFoldBoundary
        recallIndexCache.invalidate()
        conversation.reload(
            from: loadedPayload,
            requestSnapshots: fileStore.loadRequestSnapshots(project.id)
        )
        manuscriptDoc.resetAfterImport(
            manuscript: loadedPayload.manuscript,
            chapters: loadedPayload.chapters,
            meta: loadedMeta,
            isReadOnly: isReadOnly
        )
    }

    func setContinuationAnchor(_ offset: Int?) {
        let length = manuscriptLength
        if let offset, offset >= 0, offset <= length {
            continuationAnchor = offset
        } else {
            continuationAnchor = nil
        }
        recallIndexCache.invalidate()
        scheduleSave()
    }

    // MARK: - 选区改写钩子

    func buildRewritePromptMessages(
        range: NSRange,
        selectedText: String,
        instruction: String,
        settings: AppSettings
    ) -> [LLMMessage] {
        MusePromptBuilder.buildRewritePrompt(
            manuscript: manuscript,
            range: range,
            selection: selectedText,
            instruction: instruction,
            config: settings.musePromptConfig
        )
    }

    func applyManuscriptRewrite(range: NSRange, replacement: String) -> Int? {
        let ns = manuscript as NSString
        guard range.location >= 0,
              range.length >= 0,
              range.location + range.length <= ns.length
        else { return nil }

        let updated = ns.replacingCharacters(in: range, with: replacement)
        let replacementLength = (replacement as NSString).length
        updateManuscript(updated, editedRange: range, replacementUTF16Length: replacementLength)
        recallIndexCache.invalidate()
        noteManuscriptEdited()
        saveNow()
        return range.location + replacementLength
    }
}
