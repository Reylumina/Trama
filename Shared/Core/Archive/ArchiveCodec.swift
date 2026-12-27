import CoreModelKit
import Foundation

/// 双端共用的 JSON 存档校验、信封辅助与基础设置合并原语。
enum ArchiveCodec {
    static let maxBytes = 314_572_800
    static let plainCompressionName = "none"
    static let fileExtension = "json"
    private static let maxProjectIDLength = 128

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

    static func filename(prefix: String, date: Date = Date()) -> String {
        let stamp = date.formatted(filenameDateStyle)
        return "\(prefix)-\(stamp).\(fileExtension)"
    }

    private struct FormatPeek: Decodable {
        let format: String?
    }

    static func peekArchiveFormatIsFull(
        from data: Data,
        fullFormat: String,
        projectFormat: String
    ) -> Bool? {
        guard let format = (try? jsonDecoder.decode(FormatPeek.self, from: data))?.format else {
            return nil
        }
        if format == fullFormat { return true }
        if format == projectFormat { return false }
        return nil
    }

    static func decodingDescription(_ error: Error) -> String {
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

    static func isSafeProjectID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxProjectIDLength else { return false }
        guard !id.hasPrefix(".") else { return false }
        guard !id.contains("/"), !id.contains("\\"), !id.contains("\0") else {
            return false
        }
        return !id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func validateProjectIDs(_ ids: [String], isFull: Bool) throws(ArchiveError) {
        var seen = Set<String>()
        for id in ids {
            guard !id.isEmpty else {
                throw ArchiveError.corrupted(isFull: isFull)
            }
            guard isSafeProjectID(id) else {
                throw ArchiveError.invalidProjectID(id)
            }
            guard seen.insert(id).inserted else {
                throw ArchiveError.duplicateProjects(isFull: isFull)
            }
        }
    }

    static func commitStagedProjects(
        _ projects: [Project],
        stagingRoot: URL,
        into files: FileStore
    ) throws(ArchiveError) -> [Project] {
        var restored: [Project] = []
        restored.reserveCapacity(projects.count)
        for project in projects {
            do {
                try files.commitStagedProject(projectID: project.id, stagingRoot: stagingRoot)
                restored.append(project)
            } catch {
                throw ArchiveError.writeFailed(error.localizedDescription)
            }
        }
        return restored
    }

    /// 合并全量备份与本机共享设置字段，保留本机服务商配置、外观与触感偏好。
    static func mergeBaseSettings<S, Provider: Identifiable, Theme, Paper>(
        imported: S,
        local: S,
        providers: WritableKeyPath<S, [Provider]>,
        activeProviderID: WritableKeyPath<S, Provider.ID>,
        theme: WritableKeyPath<S, Theme>,
        lightPaperTheme: WritableKeyPath<S, Paper>,
        bodyFontSize: WritableKeyPath<S, Double>,
        limitAnimationFrameRate: WritableKeyPath<S, Bool>,
        hapticsEnabled: WritableKeyPath<S, Bool>,
        contextWindowTokens: WritableKeyPath<S, Int>
    ) -> S where Provider.ID == String {
        var result = imported
        if !local[keyPath: providers].isEmpty {
            result[keyPath: providers] = local[keyPath: providers]
        }
        let resultActive = result[keyPath: activeProviderID]
        if !result[keyPath: providers].contains(where: { $0.id == resultActive }) {
            let localActive = local[keyPath: activeProviderID]
            result[keyPath: activeProviderID] = result[keyPath: providers].contains(where: { $0.id == localActive })
                ? localActive
                : (result[keyPath: providers].first?.id ?? "")
        }
        result[keyPath: theme] = local[keyPath: theme]
        result[keyPath: lightPaperTheme] = local[keyPath: lightPaperTheme]
        result[keyPath: bodyFontSize] = local[keyPath: bodyFontSize]
        result[keyPath: limitAnimationFrameRate] = local[keyPath: limitAnimationFrameRate]
        result[keyPath: hapticsEnabled] = local[keyPath: hapticsEnabled]
        result[keyPath: contextWindowTokens] = 0
        return result
    }
}
