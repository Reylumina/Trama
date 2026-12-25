import Foundation
import os

/// 叙事状态分文件加密存储（AES-256-GCM），按时间线、记录与单实体拆分落盘。
///
/// 磁盘布局：
/// ```
/// projects/<projectID>/narrative/
///   manifest.json                  : 提交点、折叠边界、文风档案与实体索引
///   story_graph.json               : 线性剧情时间线
///   ledgers.json                   : 客观事实、角色认知、伏笔与冲突提示
///   pyramid.json                   : 分层摘要与锚点索引
///   entities/<slug>_<sha>.json     : 单实体独立密文文件
/// ```
enum NarrativeProjectLock {
    private static let locks = OSAllocatedUnfairLock<[String: NSRecursiveLock]>(initialState: [:])
    private static let writeTokens = OSAllocatedUnfairLock<[String: UInt64]>(initialState: [:])

    private static func lock(for projectID: String) -> NSRecursiveLock {
        locks.withLock { registry in
            if let existing = registry[projectID] { return existing }
            let created = NSRecursiveLock()
            registry[projectID] = created
            return created
        }
    }

    static func withLock<T>(for projectID: String, _ body: () throws -> T) rethrows -> T {
        let projectLock = lock(for: projectID)
        projectLock.lock()
        defer { projectLock.unlock() }
        return try body()
    }

    static func currentWriteToken(for projectID: String) -> UInt64 {
        writeTokens.withLock { tokens in
            tokens[projectID, default: 0]
        }
    }

    @discardableResult
    static func advanceWriteToken(for projectID: String) -> UInt64 {
        writeTokens.withLock { tokens in
            let next = tokens[projectID, default: 0] &+ 1
            tokens[projectID] = next
            return next
        }
    }
}

struct NarrativeStore {
    let fileStore: FileStore

    static func currentWriteToken(for projectID: String) -> UInt64 {
        NarrativeProjectLock.currentWriteToken(for: projectID)
    }

    @discardableResult
    static func advanceWriteToken(for projectID: String) -> UInt64 {
        NarrativeProjectLock.advanceWriteToken(for: projectID)
    }

    enum LoadState {
        case missing
        case keyUnavailable
        case corrupted
        case loaded(NarrativeState)
    }

    private enum EncryptedFileState {
        case missing
        case loaded(Data)
        case keyUnavailable
        case corrupted
    }

    private enum DecodedFileState<T> {
        case loaded(T)
        case keyUnavailable
        case corrupted
    }

    private enum LedgerHydrationResult {
        case ok
        case keyUnavailable
        case corrupted
    }

    struct Manifest: Codable {
        var schemaVersion: Int
        var reFoldBoundary: ReFoldBoundary
        var preservedStyle: StyleDistillation
        var latestStyleLint: StyleLintReport?
        var entityIDs: [String]
        var pendingSyncNodeIDs: [String]
        var syncedManuscriptUTF16Offset: Int
        var activePOVCharacterID: String?

        init(
            schemaVersion: Int,
            reFoldBoundary: ReFoldBoundary,
            preservedStyle: StyleDistillation,
            latestStyleLint: StyleLintReport?,
            entityIDs: [String],
            pendingSyncNodeIDs: [String] = [],
            syncedManuscriptUTF16Offset: Int = 0,
            activePOVCharacterID: String? = nil
        ) {
            self.schemaVersion = schemaVersion
            self.reFoldBoundary = reFoldBoundary
            self.preservedStyle = preservedStyle
            self.latestStyleLint = latestStyleLint
            self.entityIDs = entityIDs
            self.pendingSyncNodeIDs = pendingSyncNodeIDs
            self.syncedManuscriptUTF16Offset = syncedManuscriptUTF16Offset
            self.activePOVCharacterID = activePOVCharacterID
        }
    }

    struct PyramidBundle: Codable {
        var pyramid: NarrativePyramid
        var anchorIndex: AnchorIndex
    }

    struct LedgerBundle: Codable {
        var headNodeID: String?
        var activeFacts: [String: WorldFactEvent]
        var epistemicBeliefs: [String: EpistemicBelief]
        var threads: [String: ProspectiveThread]
        var episodicEvents: [String: EpisodicEvent]
        var conflictWarnings: [StateConflictWarning]

        init(
            headNodeID: String? = nil,
            activeFacts: [String: WorldFactEvent] = [:],
            epistemicBeliefs: [String: EpistemicBelief] = [:],
            threads: [String: ProspectiveThread] = [:],
            episodicEvents: [String: EpisodicEvent] = [:],
            conflictWarnings: [StateConflictWarning] = []
        ) {
            self.headNodeID = headNodeID
            self.activeFacts = activeFacts
            self.epistemicBeliefs = epistemicBeliefs
            self.threads = threads
            self.episodicEvents = episodicEvents
            self.conflictWarnings = conflictWarnings
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return e
    }

    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    init(fileStore: FileStore) {
        self.fileStore = fileStore
    }

    func narrativeDirectory(_ projectID: String) -> URL {
        fileStore
            .projectDirectory(projectID)
            .appendingPathComponent("narrative", isDirectory: true)
    }

    func manifestURL(_ projectID: String) -> URL {
        narrativeDirectory(projectID).appendingPathComponent("manifest.json")
    }

    func storyGraphURL(_ projectID: String) -> URL {
        narrativeDirectory(projectID).appendingPathComponent("story_graph.json")
    }

    func ledgersURL(_ projectID: String) -> URL {
        narrativeDirectory(projectID).appendingPathComponent("ledgers.json")
    }

    func pyramidURL(_ projectID: String) -> URL {
        narrativeDirectory(projectID).appendingPathComponent("pyramid.json")
    }

    func entitiesDirectory(_ projectID: String) -> URL {
        narrativeDirectory(projectID).appendingPathComponent("entities", isDirectory: true)
    }

    func entityFileURL(entityID: String, projectID: String) -> URL {
        entitiesDirectory(projectID)
            .appendingPathComponent(Self.safeEntityFileName(for: entityID))
    }

    /// 构造大小写不敏感文件系统及路径安全的实体独立文件名。
    static func safeEntityFileName(for entityID: String) -> String {
        safeIDFileName(for: entityID, fallbackPrefix: "entity")
    }

    private static func safeIDFileName(for rawID: String, fallbackPrefix: String) -> String {
        let asciiChars = rawID.unicodeScalars.prefix(24).map { scalar -> Character in
            let v = scalar.value
            let isAlnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            if isAlnum || v == 95 || v == 45 {
                return Character(scalar)
            }
            return "_"
        }
        let slug = String(asciiChars).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let digest = String(ContentHash.of(rawID).prefix(16))
        return slug.isEmpty ? "\(fallbackPrefix)_\(digest).json" : "\(slug)_\(digest).json"
    }

    func hasWorkspace(projectID: String) -> Bool {
        FileManager.default.fileExists(atPath: manifestURL(projectID).path)
    }

    /// 清除指定书目的叙事状态磁盘目录并递增写令牌，防止旧后台写入回流。
    func resetWorkspace(projectID: String) throws {
        try NarrativeProjectLock.withLock(for: projectID) {
            NarrativeProjectLock.advanceWriteToken(for: projectID)
            let dir = narrativeDirectory(projectID)
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        }
    }

    /// 加载叙事状态：读取剧情时间线与分片持久化文件；核心结构损坏返回 `.corrupted`。
    func loadWorkspaceState(projectID: String) -> LoadState {
        NarrativeProjectLock.withLock(for: projectID) {
            loadWorkspaceStateUnlocked(projectID: projectID)
        }
    }

    private func loadWorkspaceStateUnlocked(projectID: String) -> LoadState {
        let decoder = Self.makeDecoder()
        let manifestData: Data
        switch readEncryptedFile(manifestURL(projectID)) {
        case .missing:
            return .missing
        case .keyUnavailable:
            return .keyUnavailable
        case .corrupted:
            return .corrupted
        case .loaded(let data):
            manifestData = data
        }

        guard let manifest = try? decoder.decode(Manifest.self, from: manifestData) else {
            return .corrupted
        }

        let storyGraph: StoryGraph
        switch readDecodedState(storyGraphURL(projectID), as: StoryGraph.self, decoder: decoder) {
        case .loaded(let g): storyGraph = g
        case .keyUnavailable: return .keyUnavailable
        case .corrupted: return .corrupted
        }

        let bundle: PyramidBundle
        switch readDecodedState(pyramidURL(projectID), as: PyramidBundle.self, decoder: decoder) {
        case .loaded(let b): bundle = b
        case .keyUnavailable: return .keyUnavailable
        case .corrupted: return .corrupted
        }

        let pages: [String: EntityPage]
        switch loadEntityPages(manifest.entityIDs, projectID: projectID, decoder: decoder) {
        case .loaded(let p): pages = p
        case .keyUnavailable: return .keyUnavailable
        case .corrupted: return .corrupted
        }

        var workspace = NarrativeState(
            schemaVersion: manifest.schemaVersion,
            storyGraph: storyGraph,
            entityPages: pages,
            pyramid: bundle.pyramid,
            anchorIndex: bundle.anchorIndex,
            reFoldBoundary: manifest.reFoldBoundary,
            preservedStyle: manifest.preservedStyle,
            latestStyleLint: manifest.latestStyleLint,
            pendingSyncNodeIDs: manifest.pendingSyncNodeIDs,
            syncedManuscriptUTF16Offset: manifest.syncedManuscriptUTF16Offset,
            activePOVCharacterID: manifest.activePOVCharacterID
        )

        switch hydrateLedgers(into: &workspace, projectID: projectID, decoder: decoder) {
        case .ok:
            return .loaded(workspace)
        case .keyUnavailable:
            return .keyUnavailable
        case .corrupted:
            return .corrupted
        }
    }

    private func loadEntityPages(
        _ entityIDs: [String],
        projectID: String,
        decoder: JSONDecoder
    ) -> DecodedFileState<[String: EntityPage]> {
        var pages: [String: EntityPage] = [:]
        for entityID in entityIDs {
            switch readDecodedState(
                entityFileURL(entityID: entityID, projectID: projectID),
                as: EntityPage.self,
                decoder: decoder
            ) {
            case .loaded(let page):
                guard page.id == entityID else { return .corrupted }
                pages[entityID] = page
            case .keyUnavailable:
                return .keyUnavailable
            case .corrupted:
                return .corrupted
            }
        }
        return .loaded(pages)
    }

    private func hydrateLedgers(
        into workspace: inout NarrativeState,
        projectID: String,
        decoder: JSONDecoder
    ) -> LedgerHydrationResult {
        switch readEncryptedFile(ledgersURL(projectID)) {
        case .missing:
            workspace.hasLiveLedgers = true
            workspace.realignLedgersToHead()
            return .ok
        case .keyUnavailable:
            return .keyUnavailable
        case .corrupted:
            return .corrupted
        case .loaded(let ledgerData):
            guard let ledgers = try? decoder.decode(LedgerBundle.self, from: ledgerData) else {
                return .corrupted
            }
            workspace.activeFacts = ledgers.activeFacts
            workspace.epistemicBeliefs = ledgers.epistemicBeliefs
            workspace.threads = ledgers.threads
            workspace.episodicEvents = ledgers.episodicEvents
            workspace.conflictWarnings = ledgers.conflictWarnings
            workspace.hasLiveLedgers = true
            // 崩溃恢复自愈：若 headNodeID 已推进而 ledgers.json 未同步落盘，自动从剧情图重放对齐。
            if ledgers.headNodeID != workspace.storyGraph.headNodeID {
                workspace.realignLedgersToHead()
            }
            return .ok
        }
    }

    func loadEntityPage(id: String, projectID: String) -> EntityPage? {
        NarrativeProjectLock.withLock(for: projectID) {
            readDecoded(
                entityFileURL(entityID: id, projectID: projectID),
                decoder: Self.makeDecoder()
            )
        }
    }

    func deleteEntityPage(id: String, projectID: String) throws {
        try NarrativeProjectLock.withLock(for: projectID) {
            let decoder = Self.makeDecoder()
            let encoder = Self.makeEncoder()
            if case .loaded(let data) = fileStore.readEncryptedResult(manifestURL(projectID)),
               var manifest = try? decoder.decode(Manifest.self, from: data),
               manifest.entityIDs.contains(id) {
                manifest.entityIDs.removeAll { $0 == id }
                try fileStore.writeEncrypted(
                    try encoder.encode(manifest),
                    to: manifestURL(projectID)
                )
            }
            let url = entityFileURL(entityID: id, projectID: projectID)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    private func readEncryptedFile(_ url: URL) -> EncryptedFileState {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        guard let fileData = try? Data(contentsOf: url) else {
            return .corrupted
        }
        if PayloadCipher.isEncrypted(fileData) {
            do {
                return .loaded(try PayloadCipher.open(fileData))
            } catch PayloadCipherError.keyUnavailable {
                return .keyUnavailable
            } catch {
                return .corrupted
            }
        }
        if let sealed = try? PayloadCipher.seal(fileData) {
            try? fileStore.write(sealed, to: url)
        }
        return .loaded(fileData)
    }

    private func readDecodedState<T: Decodable>(
        _ url: URL,
        as type: T.Type,
        decoder: JSONDecoder
    ) -> DecodedFileState<T> {
        switch readEncryptedFile(url) {
        case .loaded(let data):
            guard let decoded = try? decoder.decode(T.self, from: data) else {
                return .corrupted
            }
            return .loaded(decoded)
        case .keyUnavailable:
            return .keyUnavailable
        case .missing, .corrupted:
            return .corrupted
        }
    }

    private func readDecoded<T: Decodable>(_ url: URL, decoder: JSONDecoder) -> T? {
        guard case .loaded(let data) = readEncryptedFile(url) else {
            return nil
        }
        return try? decoder.decode(T.self, from: data)
    }
}

extension FileStore {
    var narrative: NarrativeStore {
        NarrativeStore(fileStore: self)
    }
}
