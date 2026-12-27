import CoreModelKit
import Foundation
import CoreNarrativeKit

/// JSON 存档编解码与信封定义。
///
/// 历史 Android Frthink 备份需通过 `script/frthink_to_trama.py` 离线转换后再导入。
enum Archive {

    // MARK: - 常量

    static let maxBytes = 314_572_800
    static let envelopeVersion = 2
    static let payloadVersion = 2
    static let plainCompressionName = "none"
    static let projectFormat = "trama-project-backup"
    static let fullFormat = "trama-full-backup"
    static let fileExtension = "json"

    enum Kind {
        case project
        case full

        var isFull: Bool { self == .full }
    }

    static var nowMillis: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static var jsonEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static var jsonDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static let filenameDateStyle = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
        locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )

    static func filename(kind: Kind, date: Date = Date()) -> String {
        let stamp = date.formatted(filenameDateStyle)
        let prefix = kind.isFull ? "trama-full-backup" : "trama-project-backup"
        return "\(prefix)-\(stamp).\(fileExtension)"
    }

    // MARK: - 信封与载荷

    struct EnvelopeHeader: Decodable {
        var format: String
        var version: Int
        var compression: String
        var createdAt: Int64
    }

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
            throw ArchiveError.corruptedDetail(isFull: true, detail: decodingDescription(error))
        }
        switch decoded {
        case .projects(let payload):
            try validate(payload)
        case .full(let payload):
            try validate(payload)
        }
        return decoded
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
        if let decoding = error as? DecodingError {
            switch decoding {
            case .keyNotFound(let key, let ctx):
                let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
                return "缺少字段 \(path.isEmpty ? key.stringValue : "\(path).\(key.stringValue)")"
            case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx), .dataCorrupted(let ctx):
                let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
                return path.isEmpty ? ctx.debugDescription : "\(path)：\(ctx.debugDescription)"
            @unknown default:
                return decoding.localizedDescription
            }
        }
        return error.localizedDescription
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
