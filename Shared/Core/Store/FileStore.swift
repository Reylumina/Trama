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
///   projects/<projectID>/payload.json      : ProjectPayload，AES-256-GCM 密文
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
                AppRuntimeIdentity.storageDirectoryName,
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

    /// 采用先写入临时文件后执行 `replaceItemAt` 的原子写入策略，防止异常中断导致数据损坏。
    ///
    /// 临时文件名附带 UUID：避免会话自动保存与导入写盘并发写入同一目标路径时
    /// （如覆盖导入期间旧会话的延迟保存），因固定文件名引发临时文件竞争覆盖与数据错乱。
    func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let tmp = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp"
        )
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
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

    /// 导入结束（成功、失败或取消）都要清掉暂存目录。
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

    /// 读取加密文件；返回 nil 表示文件不存在、密文损坏或密钥暂时不可用，调用方按空值处理。
    func readEncrypted(_ url: URL) -> Data? {
        if case .loaded(let data) = readEncryptedResult(url) {
            return data
        }
        return nil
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
        // 跳过点开头的条目，避免遗留或隐藏备份目录里的 project.json 被当成书稿。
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
    enum PayloadLoadState {
        case missing
        case corrupted
        case keyUnavailable
        case loaded(ProjectPayload)
    }

    func loadPayloadState(_ projectID: String) -> PayloadLoadState {
        let url = file(StorageFileName.payload, in: projectID)
        let plain: Data
        switch readEncryptedResult(url) {
        case .missing:
            return .missing
        case .keyUnavailable:
            return .keyUnavailable
        case .unreadable:
            return .corrupted
        case .loaded(let data):
            plain = data
        }
        guard let payload = try? makeDecoder().decode(ProjectPayload.self, from: plain) else {
            return .corrupted
        }

        // 正文由 `body.meta.json` 与分页文件承载，打开书不需要解密整份正文。
        if let meta = loadBodyMeta(projectID) {
            var merged = payload
            merged.manuscript = ""
            merged.chapters = meta.chapters
            return .loaded(merged)
        }
        return .loaded(payload)
    }

    func loadPayload(_ projectID: String) -> ProjectPayload {
        if case .loaded(let payload) = loadPayloadState(projectID) {
            return payload
        }
        return ProjectPayload()
    }

    func savePayload(_ payload: ProjectPayload, projectID: String) throws {
        try writeEncrypted(
            try makeEncoder().encode(payload),
            to: file(StorageFileName.payload, in: projectID)
        )
    }

    /// 导出用：把正文密文也读进来。日常打开书不要用它。
    func loadFullPayload(_ projectID: String) -> ProjectPayload {
        var payload = loadPayload(projectID)
        if let body = loadBody(projectID) {
            payload.manuscript = body.text
            payload.chapters = body.chapters
        }
        return payload
    }

    /// 导出用：拼回全文并校验页数与 UTF-16 长度。
    ///
    /// `loadFullPayload` 在缺页或解密失败时会静默返回不完整正文；导出备份时若忽略该错误，
    /// 会产生正文丢失的无效备份包。此处显式抛出缺页与长度校验不匹配异常。
    func loadVerifiedFullPayload(_ projectID: String) throws -> ProjectPayload {
        let state = loadPayloadState(projectID)
        var payload: ProjectPayload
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
        guard let meta = loadBodyMeta(projectID), meta.pageCount > 0 else {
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
                return "\(AppRuntimeIdentity.exportBackupDataLabel)不可用（\(detail)），无法导出完整备份。"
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

    /// 页边界不能切在代理对中间。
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
        guard let data = readEncrypted(bodyPageURL(projectID, index: index)) else {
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
        return .loaded(BodyDocument(text: text, chapters: meta.chapters))
    }

    /// 导出或存储统计等需要全文时使用：把所有页拼回完整正文。打开书不要调用。
    func loadBody(_ projectID: String) -> BodyDocument? {
        if case .loaded(let doc) = loadBodyResult(projectID) {
            return doc
        }
        return nil
    }

    func saveBody(
        _ text: String,
        chapters: [Chapter],
        projectID: String,
        changedFromPage: Int = 0
    ) throws {
        let ns = text as NSString
        let ranges = Self.pageRanges(text)
        let firstWriteOffset = max(0, min(changedFromPage, ranges.count))
        try writeBodyPagesAndMeta(
            ns: ns,
            ranges: ranges,
            startPage: 0,
            firstWriteOffset: firstWriteOffset,
            totalCharacterCount: text.count,
            totalUTF16Length: ns.length,
            chapters: chapters,
            blocks: BodyBlockIndex.blocks(from: text),
            pageStartOffsets: ranges.map(\.location),
            projectID: projectID
        )
    }

    /// 只重写正文尾部窗口：窗口从整页边界开始，窗口之前的页原样保留。
    ///
    /// 编辑器只持有这一段，保存时不必把整本书拼进内存。
    func saveBodyWindow(
        _ text: String,
        startPage: Int,
        windowStart: Int,
        prefixCharacterCount: Int,
        chapters: [Chapter],
        projectID: String
    ) throws {
        let ns = text as NSString
        let ranges = Self.pageRanges(text)
        let oldMeta = loadBodyMeta(projectID)
        var prefixBlocks = (oldMeta?.blocks ?? []).filter { $0.start < windowStart }
        for index in prefixBlocks.indices {
            let limit = windowStart - prefixBlocks[index].start
            prefixBlocks[index].length = min(prefixBlocks[index].length, max(0, limit))
        }
        prefixBlocks.removeAll { $0.length <= 0 }
        let windowBlocks = BodyBlockIndex.blocks(from: text).map {
            BodyBlock(start: $0.start + windowStart, length: $0.length)
        }
        let prefixOffsets: [Int]
        if let oldOffsets = oldMeta?.pageStartOffsets, oldOffsets.count >= startPage {
            prefixOffsets = Array(oldOffsets.prefix(startPage))
        } else {
            prefixOffsets = (0..<startPage).map { $0 * Self.bodyPageSize }
        }
        let pageStartOffsets = prefixOffsets + ranges.map { windowStart + $0.location }
        try writeBodyPagesAndMeta(
            ns: ns,
            ranges: ranges,
            startPage: startPage,
            firstWriteOffset: 0,
            totalCharacterCount: prefixCharacterCount + text.count,
            totalUTF16Length: windowStart + ns.length,
            chapters: chapters,
            blocks: prefixBlocks + windowBlocks,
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
    ) throws {
        let directory = bodyPagesDirectory(projectID)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        for offset in firstWriteOffset..<ranges.count {
            try writeEncrypted(
                Data(ns.substring(with: ranges[offset]).utf8),
                to: bodyPageURL(projectID, index: startPage + offset)
            )
        }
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
        let existing = (try? FileManager.default.contentsOfDirectory(
            atPath: directory.path
        )) ?? []
        for name in existing {
            guard let page = Int(name.prefix(4)), page >= totalPageCount else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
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

    func loadBodyMeta(_ projectID: String) -> BodyMeta? {
        guard let plain = readEncrypted(file(StorageFileName.bodyMeta, in: projectID)) else {
            return nil
        }
        return try? makeDecoder().decode(BodyMeta.self, from: plain)
    }

    // MARK: - 设置

    func loadSettings() -> AppSettings {
        let url = root.appendingPathComponent(StorageFileName.settings)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AppSettings()
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            Self.logger.error("读取设置文件失败：\(error.localizedDescription, privacy: .public)")
            return AppSettings()
        }
        let decoder = makeDecoder()

        do {
            var decoded = try decoder.decode(AppSettings.self, from: data)
            if !decoded.providers.isEmpty
                && !decoded.providers.contains(where: { $0.id == decoded.activeProviderID }) {
                decoded.activeProviderID = decoded.providers.first?.id ?? ""
            }
            return decoded
        } catch {
            Self.logger.error("整份设置解码失败，尝试逐项恢复：\(error.localizedDescription, privacy: .public)")
        }

        // 整份解码失败时，保留其余可解码配置并逐条补解有效供应方。
        guard let rootValue = try? decoder.decode(JSONValue.self, from: data),
              var rootObject = rootValue.objectValue
        else {
            Self.logger.error("设置文件不是有效的 JSON 对象，已回落默认设置")
            return AppSettings()
        }
        let rawProviders: [JSONValue]
        if let providerValue = rootObject["providers"] {
            if let values = providerValue.arrayValue {
                rawProviders = values
            } else {
                if case .null = providerValue {
                    rawProviders = []
                } else {
                    Self.logger.error("设置文件中的 providers 不是数组，已按空列表处理")
                    rawProviders = []
                }
            }
        } else {
            rawProviders = []
        }
        let recovered = Self.decodeProviders(rawProviders)
        if recovered.count < rawProviders.count {
            Self.logger.error(
                "设置文件中有 \(rawProviders.count - recovered.count) 条供应方无法解码，已跳过"
            )
        }
        rootObject["providers"] = .array([])
        var settings: AppSettings
        if let sanitizedData = try? makeEncoder().encode(JSONValue.object(rootObject)),
           let decoded = try? decoder.decode(AppSettings.self, from: sanitizedData) {
            settings = decoded
        } else {
            Self.logger.error("设置文件除 providers 外的字段无法解码，已回落默认设置")
            settings = AppSettings()
        }
        settings.providers = recovered.isEmpty ? AppSettings().providers : recovered
        if !settings.providers.contains(where: { $0.id == settings.activeProviderID }) {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        return settings
    }

    /// 容错解码 `settings.json` 里的供应方条目，跳过单条畸形记录。
    private static func decodeProviders(_ values: [JSONValue]) -> [ProviderSetting] {
        guard !values.isEmpty,
              let data = try? JSONEncoder().encode(JSONValue.array(values)),
              let providers = try? JSONDecoder().decode(
                  LossyArray<ProviderSetting>.self,
                  from: data
              )
        else { return [] }
        return providers.wrappedValue
    }

    func saveSettings(_ settings: AppSettings) throws {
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
