import CoreModelKit
import Foundation
import CoreNarrativeKit

/// JSON 存档编解码与信封定义。
///
/// 历史 Android Frthink 备份需通过 `script/frthink_to_trama.py` 离线转换后再导入。
enum Archive {

    // MARK: - 常量

    static let maxBytes = ArchiveCodec.maxBytes
    static let envelopeVersion = 2
    static let payloadVersion = 2
    static let plainCompressionName = ArchiveCodec.plainCompressionName
    static let projectFormat = "trama-project-backup"
    static let fullFormat = "trama-full-backup"
    static let fileExtension = ArchiveCodec.fileExtension

    enum Kind {
        case project
        case full

        var isFull: Bool { self == .full }
    }

    static var nowMillis: Int64 { ArchiveCodec.nowMillis }
    static var jsonEncoder: JSONEncoder { ArchiveCodec.jsonEncoder }
    static var jsonDecoder: JSONDecoder { ArchiveCodec.jsonDecoder }

    static func filename(kind: Kind, date: Date = Date()) -> String {
        let prefix = kind.isFull ? "trama-full-backup" : "trama-project-backup"
        return ArchiveCodec.filename(prefix: prefix, date: date)
    }

    // MARK: - 信封与载荷

    struct PlainEnvelope<Payload: Codable>: Codable {
        var format: String
        var version: Int
        var compression: String
        var createdAt: Int64
        var payload: Payload

        init(format: String, createdAt: Int64 = Archive.nowMillis, payload: Payload) {
            self.format = format
            self.version = Archive.envelopeVersion
            self.compression = Archive.plainCompressionName
            self.createdAt = createdAt
            self.payload = payload
        }
    }

    struct ProjectBackup: Codable, Sendable {
        var project: Project
        var payload: ProjectPayload
        var universeEntries: [UniverseEntry]
        var narrative: NarrativeState?

        var projectId: String { project.id }
        var title: String { project.title }
        var trashedAt: Date? { project.trashedAt }

        init(
            project: Project,
            payload: ProjectPayload,
            universeEntries: [UniverseEntry] = [],
            narrative: NarrativeState? = nil
        ) {
            self.project = project
            self.payload = payload
            self.universeEntries = universeEntries
            self.narrative = narrative
        }

        private enum CodingKeys: String, CodingKey {
            case project, payload, universeEntries, narrative
        }
    }

    struct ProjectArchivePayload: Codable, Sendable {
        var formatVersion: Int
        var createdAt: Int64
        var projects: [ProjectBackup]

        init(projects: [ProjectBackup], createdAt: Int64 = Archive.nowMillis) {
            self.formatVersion = Archive.payloadVersion
            self.createdAt = createdAt
            self.projects = projects
        }
    }

    struct FullBackupPayload: Codable, Sendable {
        var formatVersion: Int
        var createdAt: Int64
        var settings: AppSettings
        var projects: [ProjectBackup]
        var activeProjectID: String

        private enum CodingKeys: String, CodingKey {
            case formatVersion, createdAt, settings, projects
            case activeProjectID = "activeProjectId"
        }

        init(
            settings: AppSettings,
            projects: [ProjectBackup],
            activeProjectID: String = "",
            createdAt: Int64 = Archive.nowMillis
        ) {
            self.formatVersion = Archive.payloadVersion
            self.createdAt = createdAt
            self.settings = settings
            self.projects = projects
            self.activeProjectID = activeProjectID
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            formatVersion = try c.decode(Int.self, forKey: .formatVersion)
            createdAt = try c.decode(Int64.self, forKey: .createdAt)
            guard c.contains(.settings), (try? c.decodeNil(forKey: .settings)) != true else {
                throw DecodingError.keyNotFound(
                    CodingKeys.settings,
                    DecodingError.Context(
                        codingPath: c.codingPath,
                        debugDescription: "全量备份缺少 settings"
                    )
                )
            }
            settings = try c.decode(AppSettings.self, forKey: .settings)
            projects = try c.decode([ProjectBackup].self, forKey: .projects)
            activeProjectID = try c.decode(String.self, forKey: .activeProjectID)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(formatVersion, forKey: .formatVersion)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(settings, forKey: .settings)
            try c.encode(projects, forKey: .projects)
            try c.encode(activeProjectID, forKey: .activeProjectID)
        }
    }

    enum AnyArchive: Sendable {
        case projects(ProjectArchivePayload)
        case full(FullBackupPayload)

        var projects: [ProjectBackup] {
            switch self {
            case .projects(let payload): return payload.projects
            case .full(let payload): return payload.projects
            }
        }
    }

    // MARK: - 打包与读取

    static func makeProjectArchive(_ projects: [ProjectBackup]) throws(ArchiveError) -> Data {
        guard !projects.isEmpty else { throw ArchiveError.emptyProjectArchive }
        let payload = ProjectArchivePayload(projects: projects)
        let envelope = PlainEnvelope(format: projectFormat, payload: payload)
        do {
            return try jsonEncoder.encode(envelope)
        } catch {
            throw ArchiveError.createFailed
        }
    }

    static func makeFullArchive(
        settings: AppSettings,
        projects: [ProjectBackup],
        activeProjectID: String = ""
    ) throws(ArchiveError) -> Data {
        let payload = FullBackupPayload(
            settings: settings,
            projects: projects,
            activeProjectID: activeProjectID
        )
        let envelope = PlainEnvelope(format: fullFormat, payload: payload)
        do {
            return try jsonEncoder.encode(envelope)
        } catch {
            throw ArchiveError.createFailed
        }
    }

    static func readProjectArchive(_ data: Data) throws(ArchiveError) -> ProjectArchivePayload {
        guard case .projects(let payload) = try openAny(data) else {
            throw ArchiveError.unsupportedFormat
        }
        return payload
    }

    static func readFullBackup(_ data: Data) throws(ArchiveError) -> FullBackupPayload {
        guard case .full(let payload) = try openAny(data) else {
            throw ArchiveError.unsupportedFormat
        }
        return payload
    }

    /// 单次解码信封与载荷，避免按格式探针重复完整解析大体积备份。
    static func openAny(_ data: Data) throws(ArchiveError) -> AnyArchive {
        guard !data.isEmpty else { throw ArchiveError.emptyOrDamaged }
        guard data.count <= maxBytes else { throw ArchiveError.fileTooLarge(isFull: true) }
        let decoded: AnyArchive
        do {
            decoded = try jsonDecoder.decode(AnyArchiveEnvelope.self, from: data).archive
        } catch let error as ArchiveError {
            throw error
        } catch {
            let inferredIsFull = peekIsFullArchive(from: data) ?? true
            throw ArchiveError.corruptedDetail(isFull: inferredIsFull, detail: decodingDescription(error))
        }
        switch decoded {
        case .projects(let payload):
            try validate(payload)
        case .full(let payload):
            try validate(payload)
        }
        return decoded
    }

    private static func peekIsFullArchive(from data: Data) -> Bool? {
        ArchiveCodec.peekArchiveFormatIsFull(
            from: data,
            fullFormat: fullFormat,
            projectFormat: projectFormat
        )
    }

    private struct AnyArchiveEnvelope: Decodable {
        let archive: AnyArchive

        private enum CodingKeys: String, CodingKey {
            case format, version, compression, payload
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let format: String
            let version: Int
            let compression: String
            do {
                format = try c.decode(String.self, forKey: .format)
                version = try c.decode(Int.self, forKey: .version)
                compression = try c.decode(String.self, forKey: .compression)
            } catch {
                throw ArchiveError.notAnArchive(isFull: true)
            }
            guard compression == plainCompressionName else {
                throw ArchiveError.unsupportedCompression
            }
            let isFull = format == Archive.fullFormat
            guard isFull || format == Archive.projectFormat else {
                throw ArchiveError.unsupportedFormat
            }
            guard version == Archive.envelopeVersion else {
                throw isFull ? ArchiveError.payloadVersionUnsupported : ArchiveError.projectVersionUnsupported
            }
            if isFull {
                archive = .full(try c.decode(FullBackupPayload.self, forKey: .payload))
            } else {
                archive = .projects(try c.decode(ProjectArchivePayload.self, forKey: .payload))
            }
        }
    }

    private static func decodingDescription(_ error: Error) -> String {
        ArchiveCodec.decodingDescription(error)
    }
}

extension ArchiveBookSummary {
    /// 导入结果卡片逐项展示的统计维度。
    var previewStats: [(label: String, value: String)] {
        var stats: [(label: String, value: String)] = []
        if messageCount > 0 {
            stats.append((label: "对话", value: "\(messageCount) 条"))
        }
        if entityPageCount > 0 {
            stats.append((label: "档案", value: "\(entityPageCount) 页"))
        }
        if eventCount > 0 {
            stats.append((label: "剧情事件", value: "\(eventCount) 条"))
        }
        return stats
    }
}
