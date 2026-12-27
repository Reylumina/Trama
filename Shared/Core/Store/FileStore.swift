import CoreModelKit
import CoreTextKit
import CryptoKit
import Foundation
import os
import CoreLLMKit

/// 磁盘布局：
///
/// ```
/// Application Support/<storageDirectoryName>/
///   settings.json
///   projects/<projectID>/project.json      : Project 元数据
///   projects/<projectID>/payload.json      : 项目负载，AES-256-GCM 密文
///   projects/<projectID>/snapshots.json    : 请求快照（与 payload 分离，避免流式检查点重复编码），AES-256-GCM 密文
///   projects/<projectID>/body.pages/*.bin  : 正文分页，逐页 AES-256-GCM 密文
///   projects/<projectID>/body.meta.json    : 字数/UTF-16 长度/章节/页数/块索引，AES-256-GCM 密文
/// ```
///
/// 按项目分文件存储，避免数据库 Schema 迁移并便于目录级隔离读写。
struct FileStore {
    private enum StorageFileName {
        static let projectsDirectory = "projects"
        static let stagingDirectory = "staging"
        static let settings = "settings.json"
        static let project = "project.json"
        static let payload = "payload.json"
        static let snapshots = "snapshots.json"
        static let bodyMeta = "body.meta.json"
        static let bodyPagesDirectory = "body.pages"
        static let tokenUsage = "token_usage.json"
    }

    let root: URL

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.reylumina.trama",
        category: "FileStore"
    )

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.root = base.appendingPathComponent(
                StorageRuntime.config.storageDirectoryName,
                isDirectory: true
            )
        }
        try? FileManager.default.createDirectory(
            at: self.root.appendingPathComponent(StorageFileName.projectsDirectory, isDirectory: true),
            withIntermediateDirectories: true
        )
    }

    // MARK: - 编码器

    private func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }

    private func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: - 路径

    func projectDirectory(_ id: String) -> URL {
        root
            .appendingPathComponent(StorageFileName.projectsDirectory, isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    private func file(_ name: String, in projectID: String) -> URL {
        projectDirectory(projectID).appendingPathComponent(name)
    }

    // MARK: - 原子写

    /// 使用系统原子写入（写同目录临时文件后重命名替换），避免 check-then-act 竞争。
    func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    // MARK: - 导入暂存

    /// 导入前先写入暂存目录，校验通过后再替换至 `projects/`。
    ///
    /// 若直接写入正式目录，中途失败将导致原有数据丢失且残留未完成文件；
    /// 在覆盖导入场景下尤需避免此问题，以防旧数据清除后新数据写入不全。
    func makeImportStagingRoot() throws -> URL {
        let stagingRoot = root
            .appendingPathComponent(StorageFileName.stagingDirectory, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        return stagingRoot
    }

    /// 以暂存目录原子替换或新建书目目录。
    ///
    /// `replaceItemAt` 在同一卷上做目录级替换，失败时旧目录仍在；文件系统不支持
    /// 目录替换时退回「旧目录改名备份 → 新目录改名到位 → 删备份」，后两步失败会把
    /// 旧目录改回来。
    func commitStagedProject(projectID: String, stagingRoot: URL) throws {
        let staged = FileStore(root: stagingRoot).projectDirectory(projectID)
        let destination = projectDirectory(projectID)
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        guard FileManager.default.fileExists(atPath: destination.path) else {
            try FileManager.default.moveItem(at: staged, to: destination)
            return
        }
        do {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } catch {
            // 备份放 staging/ 而不是 projects/：projects/ 下任何带 project.json 的
            // 目录都会被 `loadProjects()` 当成一本书，`.bak` 删除失败时书架会出现
            // 同 id 的重复项。staging/ 不参与书架扫描。
            let backup = root
                .appendingPathComponent(StorageFileName.stagingDirectory, isDirectory: true)
                .appendingPathComponent(
                    ".\(projectID).\(UUID().uuidString).bak",
                    isDirectory: true
                )
            try FileManager.default.createDirectory(
                at: backup.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: destination, to: backup)
            do {
                try FileManager.default.moveItem(at: staged, to: destination)
            } catch {
                try? FileManager.default.moveItem(at: backup, to: destination)
                throw error
            }
            try? FileManager.default.removeItem(at: backup)
        }
    }

    /// 导入结束（无论成功、失败或取消）均清理暂存目录。
    func discardImportStagingRoot(_ stagingRoot: URL) {
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    // MARK: - 加密读写

    enum EncryptedReadResult {
        case missing
        case loaded(Data)
        case unreadable
        case keyUnavailable
    }

    func readEncryptedResult(_ url: URL) -> EncryptedReadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        guard let fileData = try? Data(contentsOf: url) else {
            return .unreadable
        }
        guard PayloadCipher.isEncrypted(fileData) else {
            return .unreadable
        }
        do {
            return .loaded(try PayloadCipher.open(fileData))
        } catch PayloadCipherError.keyUnavailable {
            return .keyUnavailable
        } catch {
            return .unreadable
        }
    }

    func writeEncrypted(_ data: Data, to url: URL) throws {
        try write(try PayloadCipher.seal(data), to: url)
    }

    // MARK: - 项目

    func loadProjects() -> [Project] {
        let dir = root.appendingPathComponent(StorageFileName.projectsDirectory, isDirectory: true)
        guard let ids = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return []
        }
        var out: [Project] = []
        let decoder = makeDecoder()
        // 跳过点开头的隐藏目录条目。
        for id in ids where !id.hasPrefix(".") {
            let url = file(StorageFileName.project, in: id)
            guard let data = try? Data(contentsOf: url),
                  let p = try? decoder.decode(Project.self, from: data)
            else { continue }
            out.append(p)
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    func saveProject(_ project: Project) throws {
        let data = try makeEncoder().encode(project)
        try write(data, to: file(StorageFileName.project, in: project.id))
    }

    func deleteProject(_ id: String) throws {
        try FileManager.default.removeItem(at: projectDirectory(id))
    }

    // MARK: - 负载

    /// payload 的读取结果。缺失、损坏与钥匙串不可用必须分开：损坏或锁屏不可用时不能当空书再覆盖写回。
    enum PayloadLoadResult<Payload: StorableProjectPayload> {
        case missing
        case corrupted
        case keyUnavailable
        case loaded(Payload)
    }

    func loadPayloadAndMeta<Payload: StorableProjectPayload>(
        _ projectID: String,
        as type: Payload.Type = Payload.self
    ) -> (payload: PayloadLoadResult<Payload>, bodyMeta: BodyMetaLoadResult) {
        let url = file(StorageFileName.payload, in: projectID)
        let plain: Data
        switch readEncryptedResult(url) {
        case .missing:
            return (.missing, loadBodyMetaResult(projectID))
        case .keyUnavailable:
            return (.keyUnavailable, .missing)
        case .unreadable:
            return (.corrupted, .missing)
        case .loaded(let data):
            plain = data
        }
        guard let payload = try? makeDecoder().decode(type, from: plain) else {
            return (.corrupted, .missing)
        }

        // 正文由 `body.meta.json` 与分页文件承载，打开书不需要解密整份正文，只读一次元数据。
        let metaResult = loadBodyMetaResult(projectID)
        switch metaResult {
        case .loaded(let meta):
            var merged = payload
            merged.manuscript = ""
            merged.chapters = meta.chapters
            return (.loaded(merged), metaResult)
        case .missing:
            return (.loaded(payload), .missing)
        case .corrupted:
            return (.corrupted, .corrupted)
        case .keyUnavailable:
            return (.keyUnavailable, .keyUnavailable)
        }
    }

    func loadPayloadResult<Payload: StorableProjectPayload>(
        _ projectID: String,
        as type: Payload.Type = Payload.self
    ) -> PayloadLoadResult<Payload> {
        loadPayloadAndMeta(projectID, as: type).payload
    }

    func loadRequestSnapshots(_ projectID: String) -> [RequestSnapshot] {
        guard case .loaded(let data) = readEncryptedResult(file(StorageFileName.snapshots, in: projectID)) else {
            return []
        }
        return (try? makeDecoder().decode([RequestSnapshot].self, from: data)) ?? []
    }

    func saveRequestSnapshots(_ snapshots: [RequestSnapshot], projectID: String) throws {
        try writeEncrypted(
            try makeEncoder().encode(snapshots),
            to: file(StorageFileName.snapshots, in: projectID)
        )
    }

    func savePayload<Payload: StorableProjectPayload>(
        _ payload: Payload,
        projectID: String,
        as type: Payload.Type = Payload.self
    ) throws {
        try writeEncrypted(
            try makeEncoder().encode(payload),
            to: file(StorageFileName.payload, in: projectID)
        )
    }

    /// 导出用：合并全文并校验页数与 UTF-16 长度。
    ///
    /// 缺页或解密失败时抛出错误，避免导出正文缺失的备份包。
    func loadVerifiedFullPayload<Payload: StorableProjectPayload>(
        _ projectID: String,
        as type: Payload.Type = Payload.self
    ) throws -> Payload {
        let state = loadPayloadResult(projectID, as: type)
        var payload: Payload
        switch state {
        case .loaded(let loaded):
            payload = loaded
        case .missing:
            throw BodyLoadError.payloadUnavailable("\(StorageFileName.payload) 不存在")
        case .corrupted:
            throw BodyLoadError.payloadUnavailable("\(StorageFileName.payload) 无法解密或解析")
        case .keyUnavailable:
            throw BodyLoadError.payloadUnavailable("系统钥匙串加密密钥暂时不可用")
        }
        let meta: BodyMeta?
        switch loadBodyMetaResult(projectID) {
        case .loaded(let loadedMeta):
            meta = loadedMeta
        case .missing:
            meta = nil
        case .keyUnavailable:
            throw BodyLoadError.payloadUnavailable("系统钥匙串加密密钥暂时不可用")
        case .corrupted:
            throw BodyLoadError.payloadUnavailable("\(StorageFileName.bodyMeta) 无法解密或解析")
        }
        guard let meta, meta.pageCount > 0 else {
            return payload
        }
        let count = meta.pageCount
        var text = ""
        text.reserveCapacity(meta.utf16Length)
        for index in 0..<count {
            guard let page = loadBodyPage(projectID, index: index) else {
                throw BodyLoadError.missingPage(index)
            }
            text += page
        }
        let actualLength = (text as NSString).length
        guard actualLength == meta.utf16Length else {
            throw BodyLoadError.lengthMismatch(
                expected: meta.utf16Length,
                actual: actualLength
            )
        }
        payload.manuscript = text
        payload.chapters = meta.chapters
        return payload
    }

    enum BodyLoadError: LocalizedError {
        case payloadUnavailable(String)
        case missingPage(Int)
        case lengthMismatch(expected: Int, actual: Int)

        var errorDescription: String? {
            switch self {
            case .payloadUnavailable(let detail):
                return "\(StorageRuntime.config.exportBackupDataLabel)不可用（\(detail)），无法导出完整备份。"
            case .missingPage(let index):
                return "正文第 \(index + 1) 页文件缺失，无法导出完整备份。"
            case .lengthMismatch(let expected, let actual):
                return "正文拼回长度不一致（应为 \(expected)，实际 \(actual)），无法导出完整备份。"
            }
        }
    }

    // MARK: - 正文

    /// 单页 UTF-16 长度。56 万字约 18 页，编辑器/阅读器只需解密用到的页。
    static let bodyPageSize = ManuscriptPaging.bodyPageSize

    private func bodyPagesDirectory(_ projectID: String) -> URL {
        projectDirectory(projectID).appendingPathComponent(
            StorageFileName.bodyPagesDirectory,
            isDirectory: true
        )
    }

    private func bodyPageURL(_ projectID: String, index: Int) -> URL {
        bodyPagesDirectory(projectID)
            .appendingPathComponent(String(format: "%04d.bin", index))
    }

    /// 分页边界不可切分 UTF-16 代理对。
    static func pageRanges(_ text: String) -> [NSRange] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        var location = 0
        while location < ns.length {
            let rawEnd = min(ns.length, location + bodyPageSize)
            let end = rawEnd - location > 1
                ? UTF16Boundary.alignBackward(rawEnd, in: ns)
                : rawEnd
            let length = end - location
            guard length > 0 else { break }
            ranges.append(NSRange(location: location, length: length))
            location += length
        }
        return ranges
    }

    func loadBodyPage(_ projectID: String, index: Int) -> String? {
        guard case .loaded(let data) = readEncryptedResult(bodyPageURL(projectID, index: index)) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    enum BodyLoadResult {
        case loaded(BodyDocument)
        case missing
        case corrupted
        case keyUnavailable
    }

    /// 区分「正文尚未创建」、「密钥不可用」与「页文件或元信息损坏」，避免用空串覆写原稿。
    func loadBodyResult(_ projectID: String) -> BodyLoadResult {
        let decoder = makeDecoder()
        switch readEncryptedResult(file(StorageFileName.bodyMeta, in: projectID)) {
        case .keyUnavailable:
            return .keyUnavailable
        case .unreadable:
            return .corrupted
        case .loaded(let metaPlain):
            guard let meta = try? decoder.decode(BodyMeta.self, from: metaPlain) else {
                return .corrupted
            }
            guard meta.pageCount > 0 else { return .missing }
            return loadPagedBody(meta: meta, pageCount: meta.pageCount, projectID: projectID)
        case .missing:
            return .missing
        }
    }

    private func loadPagedBody(meta: BodyMeta, pageCount: Int, projectID: String) -> BodyLoadResult {
        var text = ""
        text.reserveCapacity(meta.utf16Length)
        for index in 0..<pageCount {
            switch readEncryptedResult(bodyPageURL(projectID, index: index)) {
            case .loaded(let data):
                guard let page = String(data: data, encoding: .utf8) else {
                    return .corrupted
                }
                text += page
            case .keyUnavailable:
                return .keyUnavailable
            case .missing, .unreadable:
                return .corrupted
            }
        }
        guard (text as NSString).length == meta.utf16Length else {
            return .corrupted
        }
        return .loaded(BodyDocument(text: text, chapters: meta.chapters))
    }

    @discardableResult
    func saveBody(
        _ text: String,
        chapters: [Chapter],
        projectID: String,
        changedFromPage: Int = 0
    ) throws -> BodyMeta {
        let ns = text as NSString
        let ranges = Self.pageRanges(text)
        let newOffsets = ranges.map(\.location)
        var firstWriteOffset = max(0, min(changedFromPage, ranges.count))
        if firstWriteOffset > 0 {
            if let oldMeta = loadBodyMeta(projectID) {
                let oldOffsets = oldMeta.pageStartOffsets
                let limit = min(firstWriteOffset, min(oldOffsets.count, newOffsets.count))
                for index in 0..<limit {
                    let oldStart = oldOffsets[index]
                    let newStart = newOffsets[index]
                    let oldEnd = (index + 1 < oldOffsets.count) ? oldOffsets[index + 1] : oldMeta.utf16Length
                    let newEnd = (index + 1 < newOffsets.count) ? newOffsets[index + 1] : ns.length
                    if oldStart != newStart || oldEnd != newEnd {
                        firstWriteOffset = index
                        break
                    }
                }
                if oldOffsets.count != newOffsets.count && firstWriteOffset > oldOffsets.count {
                    firstWriteOffset = min(firstWriteOffset, oldOffsets.count)
                }
            } else {
                firstWriteOffset = 0
            }
        }
        return try writeBodyPagesAndMeta(
            ns: ns,
            ranges: ranges,
            startPage: 0,
            firstWriteOffset: firstWriteOffset,
            totalCharacterCount: text.count,
            totalUTF16Length: ns.length,
            chapters: chapters,
            blocks: BodyBlockIndex.blocks(from: text),
            pageStartOffsets: newOffsets,
            projectID: projectID
        )
    }

    /// 只重写正文尾部窗口：窗口从整页边界开始，窗口之前的页原样保留。
    ///
    /// 编辑器只持有这一段，保存时不必把整本书拼进内存。
    @discardableResult
    func saveBodyWindow(
        _ text: String,
        startPage: Int,
        windowStart: Int,
        prefixCharacterCount: Int,
        chapters: [Chapter],
        projectID: String
    ) throws -> BodyMeta {
        let ns = text as NSString
        let ranges = Self.pageRanges(text)
        let oldMeta: BodyMeta?
        switch loadBodyMetaResult(projectID) {
        case .loaded(let loadedMeta):
            oldMeta = loadedMeta
        case .missing:
            oldMeta = nil
        case .keyUnavailable:
            throw BodyLoadError.payloadUnavailable("系统钥匙串加密密钥暂时不可用")
        case .corrupted:
            throw BodyLoadError.payloadUnavailable("\(StorageFileName.bodyMeta) 无法解密或解析")
        }
        var prefixBlocks = (oldMeta?.blocks ?? []).filter { $0.start < windowStart }
        let windowBlocksRaw = BodyBlockIndex.blocks(from: text).map {
            BodyBlock(start: $0.start + windowStart, length: $0.length)
        }
        var mergedWindowBlocks = windowBlocksRaw
        if var lastPrefix = prefixBlocks.last,
           lastPrefix.start + lastPrefix.length > windowStart,
           let firstWindow = mergedWindowBlocks.first,
           firstWindow.start == windowStart {
            // 窗口边界落在段落内部时与首段合并，避免在任意页边界人为拆断段落索引。
            lastPrefix.length = max(lastPrefix.length, (firstWindow.start + firstWindow.length) - lastPrefix.start)
            prefixBlocks[prefixBlocks.count - 1] = lastPrefix
            mergedWindowBlocks.removeFirst()
        } else {
            for index in prefixBlocks.indices {
                let limit = windowStart - prefixBlocks[index].start
                prefixBlocks[index].length = min(prefixBlocks[index].length, max(0, limit))
            }
            prefixBlocks.removeAll { $0.length <= 0 }
        }
        let prefixOffsets: [Int]
        if let oldOffsets = oldMeta?.pageStartOffsets, oldOffsets.count >= startPage {
            prefixOffsets = Array(oldOffsets.prefix(startPage))
        } else {
            prefixOffsets = (0..<startPage).map { $0 * Self.bodyPageSize }
        }
        let pageStartOffsets = prefixOffsets + ranges.map { windowStart + $0.location }
        return try writeBodyPagesAndMeta(
            ns: ns,
            ranges: ranges,
            startPage: startPage,
            firstWriteOffset: 0,
            totalCharacterCount: prefixCharacterCount + text.count,
            totalUTF16Length: windowStart + ns.length,
            chapters: chapters,
            blocks: prefixBlocks + mergedWindowBlocks,
            pageStartOffsets: pageStartOffsets,
            projectID: projectID
        )
    }

    private func writeBodyPagesAndMeta(
        ns: NSString,
        ranges: [NSRange],
        startPage: Int,
        firstWriteOffset: Int,
        totalCharacterCount: Int,
        totalUTF16Length: Int,
        chapters: [Chapter],
        blocks: [BodyBlock],
        pageStartOffsets: [Int],
        projectID: String
    ) throws -> BodyMeta {
        let directory = bodyPagesDirectory(projectID)
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let batchID = UUID().uuidString
        var stagedPages: [(tempURL: URL, targetURL: URL)] = []
        stagedPages.reserveCapacity(max(0, ranges.count - firstWriteOffset))
        defer {
            for staged in stagedPages where fm.fileExists(atPath: staged.tempURL.path) {
                try? fm.removeItem(at: staged.tempURL)
            }
        }
        for offset in firstWriteOffset..<ranges.count {
            let pageIndex = startPage + offset
            let targetURL = bodyPageURL(projectID, index: pageIndex)
            let tempURL = directory.appendingPathComponent(
                String(format: ".%04d.%@.tmp", pageIndex, batchID)
            )
            let ciphertext = try PayloadCipher.seal(Data(ns.substring(with: ranges[offset]).utf8))
            try ciphertext.write(to: tempURL, options: .atomic)
            stagedPages.append((tempURL: tempURL, targetURL: targetURL))
        }
        for staged in stagedPages {
            if fm.fileExists(atPath: staged.targetURL.path) {
                _ = try fm.replaceItemAt(staged.targetURL, withItemAt: staged.tempURL)
            } else {
                try fm.moveItem(at: staged.tempURL, to: staged.targetURL)
            }
        }
        stagedPages.removeAll()
        let totalPageCount = startPage + ranges.count
        let meta = BodyMeta(
            characterCount: totalCharacterCount,
            utf16Length: totalUTF16Length,
            chapters: chapters,
            blocks: blocks,
            pageSize: Self.bodyPageSize,
            pageCount: totalPageCount,
            pageStartOffsets: pageStartOffsets
        )
        // 先写新元数据再删多余尾页，避免删页后崩溃导致旧元数据指向缺失页。
        try writeEncrypted(
            try makeEncoder().encode(meta),
            to: file(StorageFileName.bodyMeta, in: projectID)
        )
        let existing = (try? fm.contentsOfDirectory(
            atPath: directory.path
        )) ?? []
        for name in existing where !name.hasPrefix(".") {
            guard let page = Int(name.prefix(4)), page >= totalPageCount else { continue }
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        return meta
    }

    struct BodyDocument: Codable {
        var text: String
        var chapters: [Chapter]
    }

    /// 正文的轻量元数据：打开书时只读它，不碰正文密文。
    struct BodyMeta: Codable {
        var characterCount: Int
        var utf16Length: Int
        var chapters: [Chapter]
        /// 块索引，阅读页按块取页用。
        var blocks: [BodyBlock]
        var pageSize: Int
        var pageCount: Int
        /// 各分页在全文中的真实 UTF-16 起点；代理对跨页缩页时避免按固定页长换算偏移漂移。
        var pageStartOffsets: [Int]

        /// 按页起点定位 UTF-16 偏移所在页；页起点缺失时回退固定页宽。
        func pageIndex(forUTF16Offset offset: Int) -> Int {
            Self.pageIndex(
                forUTF16Offset: offset,
                pageStartOffsets: pageStartOffsets,
                pageCount: pageCount,
                pageSize: pageSize
            )
        }

        static func pageIndex(
            forUTF16Offset offset: Int,
            pageStartOffsets: [Int],
            pageCount: Int,
            pageSize: Int
        ) -> Int {
            guard pageCount > 0 else { return 0 }
            let safeOffset = max(0, offset)
            guard pageStartOffsets.count == pageCount else {
                return min(safeOffset / max(1, pageSize), pageCount - 1)
            }
            var low = 0
            var high = pageCount - 1
            while low < high {
                let mid = low + (high - low + 1) / 2
                if pageStartOffsets[mid] <= safeOffset {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            return low
        }

        /// 指定页在全文中的 UTF-16 起点；页起点缺失时回退固定页宽。
        func pageStart(forPageIndex index: Int) -> Int {
            if pageStartOffsets.indices.contains(index) {
                return pageStartOffsets[index]
            }
            return max(0, index) * max(1, pageSize)
        }
    }

    enum BodyMetaLoadResult: Sendable {
        case missing
        case loaded(BodyMeta)
        case keyUnavailable
        case corrupted
    }

    func loadBodyMetaResult(_ projectID: String) -> BodyMetaLoadResult {
        switch readEncryptedResult(file(StorageFileName.bodyMeta, in: projectID)) {
        case .missing:
            return .missing
        case .keyUnavailable:
            return .keyUnavailable
        case .unreadable:
            return .corrupted
        case .loaded(let plain):
            guard let meta = try? makeDecoder().decode(BodyMeta.self, from: plain) else {
                return .corrupted
            }
            return .loaded(meta)
        }
    }

    func loadBodyMeta(_ projectID: String) -> BodyMeta? {
        if case .loaded(let meta) = loadBodyMetaResult(projectID) {
            return meta
        }
        return nil
    }

    // MARK: - 设置

    func loadSettings<Settings: StorableAppSettings>(
        as type: Settings.Type = Settings.self
    ) -> Settings {
        let url = root.appendingPathComponent(StorageFileName.settings)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Settings()
        }
        do {
            let data = try Data(contentsOf: url)
            return try makeDecoder().decode(type, from: data)
        } catch {
            Self.logger.error("读取或解码设置失败，已回落默认设置：\(error.localizedDescription, privacy: .public)")
            return Settings()
        }
    }

    func saveSettings<Settings: StorableAppSettings>(
        _ settings: Settings,
        as type: Settings.Type = Settings.self
    ) throws {
        let data = try makeEncoder().encode(settings)
        try write(data, to: root.appendingPathComponent(StorageFileName.settings))
    }

    func loadTokenUsageLedger() -> TokenUsageLedger {
        let url = root.appendingPathComponent(StorageFileName.tokenUsage)
        guard let data = try? Data(contentsOf: url),
              let ledger = try? makeDecoder().decode(TokenUsageLedger.self, from: data)
        else { return TokenUsageLedger() }
        return ledger
    }

    func saveTokenUsageLedger(_ ledger: TokenUsageLedger) throws {
        let data = try makeEncoder().encode(ledger)
        try write(data, to: root.appendingPathComponent(StorageFileName.tokenUsage))
    }
}
