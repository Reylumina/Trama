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

    static func makeProjectArchive(_ projects: [ProjectBackup]) throws -> Data {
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
    ) throws -> Data {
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

    static func readProjectArchive(_ data: Data) throws -> ProjectArchivePayload {
        let header = try decodeHeader(data, kind: .project)
        guard header.format == projectFormat else {
            throw ArchiveError.unsupportedFormat
        }
        let envelope: PlainEnvelope<ProjectArchivePayload>
        do {
            envelope = try jsonDecoder.decode(PlainEnvelope<ProjectArchivePayload>.self, from: data)
        } catch {
            throw ArchiveError.corruptedDetail(isFull: false, detail: decodingDescription(error))
        }
        try validate(envelope.payload)
        return envelope.payload
    }

    static func readFullBackup(_ data: Data) throws -> FullBackupPayload {
        let header = try decodeHeader(data, kind: .full)
        guard header.format == fullFormat else {
            throw ArchiveError.unsupportedFormat
        }
        let envelope: PlainEnvelope<FullBackupPayload>
        do {
            envelope = try jsonDecoder.decode(PlainEnvelope<FullBackupPayload>.self, from: data)
        } catch {
            throw ArchiveError.corruptedDetail(isFull: true, detail: decodingDescription(error))
        }
        try validate(envelope.payload)
        return envelope.payload
    }

    static func openAny(_ data: Data) throws -> AnyArchive {
        let header = try decodeHeader(data, kind: .full)
        if header.format == fullFormat {
            return .full(try readFullBackup(data))
        }
        if header.format == projectFormat {
            return .projects(try readProjectArchive(data))
        }
        throw ArchiveError.unsupportedFormat
    }

    private static func decodeHeader(_ data: Data, kind: Kind) throws -> EnvelopeHeader {
        guard !data.isEmpty else { throw ArchiveError.emptyOrDamaged }
        guard data.count <= maxBytes else { throw ArchiveError.fileTooLarge(isFull: kind.isFull) }
        let header: EnvelopeHeader
        do {
            header = try jsonDecoder.decode(EnvelopeHeader.self, from: data)
        } catch {
            throw ArchiveError.notAnArchive(isFull: kind.isFull)
        }
        guard header.compression == plainCompressionName else {
            throw ArchiveError.unsupportedCompression
        }
        guard header.version == envelopeVersion else {
            throw kind.isFull ? ArchiveError.payloadVersionUnsupported : ArchiveError.projectVersionUnsupported
        }
        return header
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
