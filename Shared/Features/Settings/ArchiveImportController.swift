// 存档导入状态机：后台执行读文件、解码与写盘，主线程只更新进度与结果。

import CoreModelKit
import Foundation
import Observation

enum ArchiveImportKind: Hashable {
    case project
    case full
}

/// 用户从文件面板选中的存档。作为导航值，选中文件后直接进入导入页。
struct ArchiveImportRequest: Identifiable, Hashable {
    let id = UUID()
    let kind: ArchiveImportKind
    let url: URL
}

/// 导入进度：提供可直接展示的进度文本。
enum ArchiveImportStage: Equatable {
    /// `size` 为 0 表示尚未获取到文件大小。
    case reading(size: Int)
    /// 文件在 iCloud 中尚未下载至本地；直接读取可能导致主线程长时间阻塞。
    case downloading
    case decoding
    case restoring(index: Int, total: Int, title: String)
    case mergingSettings

    var title: String {
        switch self {
        case .reading, .downloading, .decoding: return "正在读取备份"
        case .restoring: return "正在写入书项目"
        case .mergingSettings: return "正在合并设置"
        }
    }

    var detail: String {
        switch self {
        case .reading(let size):
            return size > 0 ? "文件 \(settingsByteText(Int64(size)))" : "从文件读取…"
        case .downloading:
            return "文件在 iCloud 中，正在下载…"
        case .decoding:
            return "校验并解析存档结构…"
        case .restoring(let index, let total, let title):
            let safeTitle = title.isEmpty ? Project.untitledTitle : title
            return "第 \(index + 1)/\(total) 本：\(safeTitle)"
        case .mergingSettings:
            return "预设、技能与预算…"
        }
    }
}

/// 需要用户确认的「覆盖同名书项目」。
struct PendingProjectImport {
    let projects: [Archive.ProjectBackup]
    /// 本机已存在、会被覆盖的书名。
    let overridingTitles: [String]
}

struct ArchiveImportOutcome {
    let isFull: Bool
    let books: [ArchiveBookSummary]
    let settingsHighlights: [String]

    var totalCharacters: Int { books.reduce(0) { $0 + $1.bodyCharacters } }
    var activeCount: Int { books.filter { !$0.isTrashed }.count }
}

/// 导入流程的状态机。一个入口一个实例，各自独立。
@MainActor
@Observable
final class ArchiveImportController {
    private let store: AppStore

    private(set) var stage: ArchiveImportStage?
    private(set) var outcome: ArchiveImportOutcome?
    private(set) var errorText: String?
    private(set) var pendingProjectImport: PendingProjectImport?
    private(set) var pendingFullRestore: Archive.FullBackupPayload?

    /// 导入前书架中已有项目 ID 集合，用于判断本次操作属于新增还是覆盖。
    @ObservationIgnored private var existingIDs: Set<String> = []
    /// 当前磁盘读写任务；用户点击取消时终止，防止后台继续写入。
    @ObservationIgnored private var runTask: Task<Void, Never>?

    init(store: AppStore) {
        self.store = store
    }

    /// 是否已有进行中或等待确认、展示结果的流程，用于阻止重复启动。
    var isFlowPresented: Bool {
        stage != nil
            || outcome != nil
            || errorText != nil
            || pendingProjectImport != nil
            || pendingFullRestore != nil
    }

    // MARK: - 入口

    /// 导航进入导入页后调用一次，按入口类型开始导入。
    func begin(_ request: ArchiveImportRequest) {
        start { controller in
            let archive = try await controller.load(url: request.url)
            switch (request.kind, archive) {
            case (.full, .full(let backup)):
                controller.stage = nil
                controller.pendingFullRestore = backup
            case (_, .projects(let payload)):
                try await controller.routeProjectBackups(payload.projects)
            case (.project, .full(let backup)):
                try await controller.routeProjectBackups(backup.projects)
            }
        }
    }

    private func routeProjectBackups(_ backups: [Archive.ProjectBackup]) async throws {
        let overrides = backups
            .filter { existingIDs.contains($0.projectId) }
            .map { $0.title.isEmpty ? Project.untitledTitle : $0.title }
        if overrides.isEmpty {
            try await restore(backups)
        } else {
            stage = nil
            pendingProjectImport = PendingProjectImport(
                projects: backups,
                overridingTitles: overrides
            )
        }
    }

    /// 用户退出导入页：终止当前读写任务，已完整落盘的项目予以保留，确保原子性。
    func cancel() {
        runTask?.cancel()
        runTask = nil
        reset()
    }

    private func start(
        _ work: @escaping @MainActor (ArchiveImportController) async throws -> Void
    ) {
        guard !isFlowPresented else { return }
        reset()
        existingIDs = Set(store.projects.map(\.id))
        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await work(self)
            } catch is CancellationError {
                reset()
            } catch {
                fail(error)
            }
            runTask = nil
        }
    }

    // MARK: - 确认

    func confirmProjectOverride(_ overridePending: PendingProjectImport? = nil) {
        guard let pending = overridePending ?? pendingProjectImport else { return }
        pendingProjectImport = nil
        runConfirmTask { controller in
            try await controller.restore(pending.projects)
        }
    }

    func confirmFullRestore(_ overrideBackup: Archive.FullBackupPayload? = nil) {
        guard let backup = overrideBackup ?? pendingFullRestore else { return }
        pendingFullRestore = nil
        runConfirmTask { controller in
            try await controller.restore(backup.projects, setsOutcome: false)
            controller.stage = .mergingSettings
            // 服务商、本机 Key 与外观偏好由 mergeSettings 保留。
            controller.store.settings = Archive.mergeSettings(
                backup.settings,
                into: controller.store.settings
            )
            controller.store.credentials.refresh(providers: controller.store.settings.providers)
            controller.store.saveSettings()
            controller.outcome = ArchiveImportOutcome(
                isFull: true,
                books: backup.projects.map(\.importSummary),
                settingsHighlights: backup.settingsHighlights
            )
            controller.stage = nil
        }
    }

    private func runConfirmTask(
        _ work: @escaping @MainActor (ArchiveImportController) async throws -> Void
    ) {
        runTask?.cancel()
        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await work(self)
            } catch is CancellationError {
                reset()
            } catch {
                fail(error)
            }
            runTask = nil
        }
    }

    /// 弹窗被系统关掉时只清 pending，不关闭整个导入页。
    func clearPendingProjectImport() {
        pendingProjectImport = nil
    }

    func clearPendingFullRestore() {
        pendingFullRestore = nil
    }

    func dismiss() {
        reset()
    }

    // MARK: - 后台读写

    /// 读文件与解码，两段之间更新一次进度文案。
    ///
    /// 对尚未下载到本地的 iCloud 文件，先等待下载完成再经 `NSFileCoordinator` 读取，
    /// 避免阻塞界面或与同步进程冲突。
    private func load(url: URL) async throws -> Archive.AnyArchive {
        stage = .reading(size: 0)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        try await ensureDownloaded(url)
        let data = try await Self.readArchiveData(url)
        try Task.checkCancellation()
        stage = .reading(size: data.count)
        stage = .decoding
        return try await Self.decodeArchive(data)
    }

    nonisolated private static func readArchiveData(_ url: URL) async throws -> Data {
        try ArchiveFileReader.read(url)
    }

    nonisolated private static func decodeArchive(_ data: Data) async throws -> Archive.AnyArchive {
        try Archive.openAny(data)
    }

    nonisolated private static func restoreProject(
        _ backup: Archive.ProjectBackup,
        into files: FileStore
    ) async throws -> Project? {
        try Archive.restore([backup], into: files).first
    }

    private enum DownloadWait {
        static let timeout: TimeInterval = 120
        static let pollInterval: Duration = .milliseconds(250)
    }

    /// iCloud 文件先请求下载并等它落地；本机文件直接返回。
    private func ensureDownloaded(_ url: URL) async throws {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isUbiquitousItem == true,
              values.ubiquitousItemDownloadingStatus != .current,
              values.ubiquitousItemDownloadingStatus != .downloaded
        else { return }

        stage = .downloading
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(DownloadWait.timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let status = try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]
            ).ubiquitousItemDownloadingStatus
            if status == .current || status == .downloaded { return }
            try await Task.sleep(for: DownloadWait.pollInterval)
        }
        throw ArchiveError.importUnreadable(
            "文件仍在从 iCloud 下载。请稍后重试，或先把文件下载到本机。"
        )
    }

    /// 逐本写入磁盘，每本完成后在主线程刷新进度。
    ///
    /// 写入暂存目录后原子替换：
    /// - 写入失败或取消时不会损坏原有项目；
    /// - 覆盖同名项目前暂停旧会话保存逻辑，写入成功后同步刷新内存会话；
    /// - 取消操作时已完整落盘的项目予以保留并刷新书架。
    private func restore(_ backups: [Archive.ProjectBackup], setsOutcome: Bool = true) async throws {
        guard !backups.isEmpty else {
            throw ArchiveError.emptyProjectArchive
        }
        let files = store.fileStore
        // 流程结束（成功/失败/取消）均触发书架刷新，确保已写入数据即时可见。
        defer { store.reload() }
        for (index, backup) in backups.enumerated() {
            try Task.checkCancellation()
            stage = .restoring(index: index, total: backups.count, title: backup.title)
            let existingSession = store.sessionRegistry.session(for: backup.projectId)
            store.sessionRegistry.cancelWorldTask(for: backup.projectId)
            existingSession?.cancelBackgroundWork()
            await existingSession?.quiesceSaves()

            let restoredProject: Project?
            do {
                restoredProject = try await Self.restoreProject(backup, into: files)
            } catch {
                existingSession?.resumeSaving()
                throw error
            }

            if let project = restoredProject {
                PreferencesStore.shared.clearReaderState(projectID: project.id)
                PreferencesStore.shared.clearDismissedAuditFindings(projectID: project.id)
                // 磁盘已写入新数据：需同步更新内存会话，防止后续编辑将旧数据回写。
                existingSession?.replaceLoadedState(project: project, fileStore: files)
            } else {
                existingSession?.resumeSaving()
            }
            // 写入中途取消时，确保当前项目状态处于已完全替换或未改动状态，避免产生不完整数据。
            try Task.checkCancellation()
        }
        if setsOutcome {
            if Archive.mergeProjectUniverseEntries(backups, into: &store.settings) {
                store.saveSettings()
            }
            outcome = ArchiveImportOutcome(
                isFull: false,
                books: backups.map(\.importSummary),
                settingsHighlights: []
            )
            stage = nil
        }
    }

    private func fail(_ error: Error) {
        if error is CancellationError {
            reset()
            return
        }
        stage = nil
        errorText = error.localizedDescription
        store.feedback.errorMessage = error.localizedDescription
    }

    private func reset() {
        stage = nil
        outcome = nil
        errorText = nil
        pendingProjectImport = nil
        pendingFullRestore = nil
    }
}

/// 读取存档文件，并统一转换为导入错误。
///
/// 使用 `NSFileCoordinator` 协调文件读取，避免直接读取云盘或外部提供方文件时发生死锁或无响应；
/// 不支持协调的提供方降级为直接读取。
private enum ArchiveFileReader {
    private static let maxArchiveBytes = Archive.maxBytes

    static func read(_ url: URL) throws -> Data {
        do {
            return try SecurityScopedFileReader.read(url, maxBytes: maxArchiveBytes) { _ in
                ArchiveError.importUnreadable(
                    "存档文件过大（超过 \(ArchiveLimits.maxBytesText)），无法导入"
                )
            }
        } catch let error as ArchiveError {
            throw error
        } catch {
            throw ArchiveError.importUnreadable("无法读取文件：\(error.localizedDescription)")
        }
    }
}
