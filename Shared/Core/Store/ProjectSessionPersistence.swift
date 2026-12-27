import CoreModelKit
import CoreTextKit
import Foundation

/// 双端共用的书稿保存范围与磁盘写入辅助，统一分页差异定位、计数更新与错误处理。
enum ProjectSessionPersistence {
    enum SaveKind: Equatable, Sendable {
        /// 只写正文页和 body.meta，payload.json 不动。
        case bodyOnly
        /// 只写 payload.json（生成期检查点）：跳过正文页写入与正文序列化。
        case payloadOnly
        /// 正文页、body.meta 与 payload.json 都写。
        case all
    }

    struct FlushWriteResult: Sendable {
        var computedBodyChars: Int?
        var computedBodyUTF16: Int?
        var savedBody: Bool
        var savedMeta: FileStore.BodyMeta?
        var skipped = false
        var firstError: Error?

        mutating func record(_ error: Error) {
            if firstError == nil { firstError = error }
        }
    }

    private struct BodyWriteOutcome {
        var saved = false
        var meta: FileStore.BodyMeta?
        var error: Error?
    }

    static func merge(_ a: SaveKind, _ b: SaveKind) -> SaveKind {
        if a == b { return a }
        if a == .all || b == .all { return .all }
        return .all
    }

    static func changedPageIndex(
        previous: String?,
        current: String,
        pageStartOffsets: [Int],
        pageCount: Int
    ) -> Int {
        guard let previous else { return 0 }
        let old = previous as NSString
        let new = current as NSString
        let shared = min(old.length, new.length)
        var index = 0
        while index < shared, old.character(at: index) == new.character(at: index) {
            index += 1
        }
        if index < shared {
            index = UTF16Boundary.alignBackward(index, in: new)
        }
        var page = pageIndex(
            forUTF16Offset: index,
            pageStartOffsets: pageStartOffsets,
            pageCount: pageCount
        )
        if page > 0,
           pageStartOffsets.count == pageCount,
           index == pageStartOffsets[page],
           pageStartOffsets[page] - pageStartOffsets[page - 1] < FileStore.bodyPageSize {
            page -= 1
        }
        return page
    }

    static func pageIndex(
        forUTF16Offset offset: Int,
        pageStartOffsets: [Int],
        pageCount: Int
    ) -> Int {
        guard pageCount > 0, pageStartOffsets.count == pageCount else {
            return max(0, offset / max(1, FileStore.bodyPageSize))
        }
        return FileStore.BodyMeta.pageIndex(
            forUTF16Offset: offset,
            pageStartOffsets: pageStartOffsets,
            pageCount: pageCount,
            pageSize: FileStore.bodyPageSize
        )
    }

    static func performDiskWrite<Payload: StorableProjectPayload>(
        store: FileStore,
        kind: SaveKind,
        baseProject: Project,
        chapters: [Chapter],
        payloadSnapshot: Payload,
        stripManuscript: (inout Payload) -> Void,
        snapshotsToSave: [RequestSnapshot]?,
        windowSnapshot: WindowedEditorState?,
        bodySnapshot: String?,
        previousManuscript: String?,
        previousPageStartOffsets: [Int],
        previousPageCount: Int,
        hasPersistedBodyPages: Bool
    ) -> FlushWriteResult {
        var projectSnapshot = baseProject
        var result = FlushWriteResult(savedBody: false)
        if kind != .payloadOnly {
            applyBodyCounts(
                windowSnapshot: windowSnapshot,
                bodySnapshot: bodySnapshot,
                project: &projectSnapshot,
                result: &result
            )
        }
        do {
            try store.saveProject(projectSnapshot)
        } catch {
            result.record(error)
        }
        if let snapshotsToSave {
            do {
                try store.saveRequestSnapshots(snapshotsToSave, projectID: projectSnapshot.id)
            } catch {
                result.record(error)
            }
        }
        let bodyWrite = writeBody(
            store: store,
            projectID: projectSnapshot.id,
            chapters: chapters,
            windowSnapshot: windowSnapshot,
            bodySnapshot: bodySnapshot,
            previousManuscript: previousManuscript,
            previousPageStartOffsets: previousPageStartOffsets,
            previousPageCount: previousPageCount
        )
        result.savedBody = bodyWrite.saved
        result.savedMeta = bodyWrite.meta
        if let error = bodyWrite.error {
            result.record(error)
        }
        if kind == .all || kind == .payloadOnly {
            writePayload(
                store: store,
                payloadSnapshot: payloadSnapshot,
                projectID: projectSnapshot.id,
                hasPersistedBodyPages: hasPersistedBodyPages,
                savedBody: result.savedBody,
                stripManuscript: stripManuscript,
                result: &result
            )
        }
        return result
    }

    private static func applyBodyCounts(
        windowSnapshot: WindowedEditorState?,
        bodySnapshot: String?,
        project: inout Project,
        result: inout FlushWriteResult
    ) {
        let counts: (chars: Int, utf16: Int)
        if let windowSnapshot {
            counts = (
                windowSnapshot.prefixCharacterCount + windowSnapshot.text.count,
                windowSnapshot.totalLength
            )
        } else if let bodySnapshot {
            counts = (bodySnapshot.count, (bodySnapshot as NSString).length)
        } else {
            return
        }
        result.computedBodyChars = counts.chars
        result.computedBodyUTF16 = counts.utf16
        project.bodyCharacterCount = counts.chars
        project.bodyUTF16Length = counts.utf16
    }

    private static func writeBody(
        store: FileStore,
        projectID: String,
        chapters: [Chapter],
        windowSnapshot: WindowedEditorState?,
        bodySnapshot: String?,
        previousManuscript: String?,
        previousPageStartOffsets: [Int],
        previousPageCount: Int
    ) -> BodyWriteOutcome {
        var outcome = BodyWriteOutcome()
        do {
            if let windowSnapshot {
                outcome.meta = try store.saveBodyWindow(
                    windowSnapshot.text,
                    startPage: windowSnapshot.startPage,
                    windowStart: windowSnapshot.start,
                    prefixCharacterCount: windowSnapshot.prefixCharacterCount,
                    chapters: chapters,
                    projectID: projectID
                )
            } else if let bodySnapshot {
                outcome.meta = try store.saveBody(
                    bodySnapshot,
                    chapters: chapters,
                    projectID: projectID,
                    changedFromPage: changedPageIndex(
                        previous: previousManuscript,
                        current: bodySnapshot,
                        pageStartOffsets: previousPageStartOffsets,
                        pageCount: previousPageCount
                    )
                )
            } else {
                return outcome
            }
            outcome.saved = true
        } catch {
            outcome.error = error
        }
        return outcome
    }

    private static func writePayload<Payload: StorableProjectPayload>(
        store: FileStore,
        payloadSnapshot: Payload,
        projectID: String,
        hasPersistedBodyPages: Bool,
        savedBody: Bool,
        stripManuscript: (inout Payload) -> Void,
        result: inout FlushWriteResult
    ) {
        var payloadForDisk = payloadSnapshot
        if savedBody || hasPersistedBodyPages {
            stripManuscript(&payloadForDisk)
        }
        do {
            try store.savePayload(payloadForDisk, projectID: projectID)
        } catch {
            result.record(error)
        }
    }
}
