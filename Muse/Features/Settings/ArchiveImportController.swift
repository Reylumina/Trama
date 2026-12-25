import Foundation
import Observation

enum ArchiveImportKind: Hashable {
    case project
    case full
}

struct ArchiveImportRequest: Identifiable, Hashable {
    let id = UUID()
    let kind: ArchiveImportKind
    let url: URL
}

enum ArchiveImportStage: Equatable {
    case reading
    case decoding
    case restoring(index: Int, total: Int, title: String)
    case applyingSettings

    var title: String {
        switch self {
        case .reading: return "正在读取备份"
        case .decoding: return "正在校验存档"
        case .restoring: return "正在写入书项目"
        case .applyingSettings: return "正在恢复设置"
        }
    }

    var detail: String {
        switch self {
        case .reading, .decoding:
            return "Muse 备份文件"
        case .restoring(let index, let total, let title):
            let safeTitle = title.isEmpty ? Project.untitledTitle : title
            return "第 \(index + 1)/\(total) 本：\(safeTitle)"
        case .applyingSettings:
            return "预设、技能、外观与预算"
        }
    }
}

struct PendingProjectImport {
    let projects: [Archive.ProjectBackup]
    let overridingTitles: [String]
}

struct ArchiveImportOutcome {
    let isFull: Bool
    let books: [ArchiveBookSummary]
    let settingsHighlights: [String]

    var totalCharacters: Int { books.reduce(0) { $0 + $1.bodyCharacters } }
    var activeCount: Int { books.filter { !$0.isTrashed }.count }
}

@MainActor
@Observable
final class ArchiveImportController {
    private let store: AppStore

    private(set) var stage: ArchiveImportStage?
    private(set) var outcome: ArchiveImportOutcome?
    private(set) var errorText: String?
    private(set) var pendingProjectImport: PendingProjectImport?
    private(set) var pendingFullRestore: Archive.FullBackupPayload?

    @ObservationIgnored private var existingIDs: Set<String> = []
    @ObservationIgnored private var runTask: Task<Void, Never>?

    init(store: AppStore) {
        self.store = store
    }

    var isFlowPresented: Bool {
        stage != nil
            || outcome != nil
            || errorText != nil
            || pendingProjectImport != nil
            || pendingFullRestore != nil
    }

    func begin(_ request: ArchiveImportRequest) {
        start { controller in
            controller.stage = .reading
            let accessed = request.url.startAccessingSecurityScopedResource()
            defer {
                if accessed { request.url.stopAccessingSecurityScopedResource() }
            }
            let data = try await Task.detached(priority: .userInitiated) {
                try SecurityScopedFileReader.read(
                    request.url,
                    maxBytes: Archive.maxBytes
                ) { _ in
                    ArchiveError.importUnreadable("存档文件超过 \(Archive.maxBytesText)")
                }
            }.value
            try Task.checkCancellation()
            controller.stage = .decoding
            let archive = try await Task.detached(priority: .userInitiated) {
                try Archive.openAny(data)
            }.value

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

    func confirmProjectOverride(_ pending: PendingProjectImport? = nil) {
        guard let target = pending ?? pendingProjectImport else { return }
        pendingProjectImport = nil
        runConfirmTask { controller in
            try await controller.restore(target.projects)
        }
    }

    func confirmFullRestore(_ backupOverride: Archive.FullBackupPayload? = nil) {
        guard let backup = backupOverride ?? pendingFullRestore else { return }
        pendingFullRestore = nil
        runConfirmTask { controller in
            try await controller.restore(backup.projects)
            controller.stage = .applyingSettings
            controller.store.settings = backup.settings
            if !controller.store.settings.providers.contains(where: {
                $0.id == controller.store.settings.activeProviderID
            }) {
                controller.store.settings.activeProviderID =
                    controller.store.settings.providers.first?.id ?? ""
            }
            controller.store.saveSettings()
            controller.outcome = ArchiveImportOutcome(
                isFull: true,
                books: backup.projects.map(\.importSummary),
                settingsHighlights: backup.settingsHighlights
            )
            controller.stage = nil
        }
    }

    func cancel() {
        runTask?.cancel()
        runTask = nil
        reset()
    }

    func clearPendingProjectImport() {
        pendingProjectImport = nil
    }

    func clearPendingFullRestore() {
        pendingFullRestore = nil
    }

    func dismiss() {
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

    private func restore(_ backups: [Archive.ProjectBackup]) async throws {
        guard !backups.isEmpty else { throw ArchiveError.emptyProjectArchive }
        let files = store.fileStore
        defer { store.reload() }
        for (index, backup) in backups.enumerated() {
            try Task.checkCancellation()
            stage = .restoring(index: index, total: backups.count, title: backup.title)
            let existingSession = store.cachedSession(for: backup.projectId)
            await existingSession?.quiesceSaves()
            do {
                let restored = try await Task.detached(priority: .userInitiated) {
                    try Archive.restore([backup], into: files).first
                }.value
                if let project = restored {
                    existingSession?.replaceLoadedState(project: project, fileStore: files)
                } else {
                    existingSession?.resumeSaving()
                }
            } catch {
                existingSession?.resumeSaving()
                throw error
            }
        }
        outcome = ArchiveImportOutcome(
            isFull: false,
            books: backups.map(\.importSummary),
            settingsHighlights: []
        )
        stage = nil
    }

    private func fail(_ error: Error) {
        stage = nil
        errorText = error.localizedDescription
        store.errorMessage = error.localizedDescription
    }

    private func reset() {
        stage = nil
        outcome = nil
        errorText = nil
        pendingProjectImport = nil
        pendingFullRestore = nil
    }
}
