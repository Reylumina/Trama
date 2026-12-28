import CoreModelKit
import Foundation
import FoundationNetworking

extension URLSession {
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        fatalError("typecheck stub")
    }
}

public typealias CFStringEncoding = UInt32

public enum CFStringEncodings: Int {
    case GB_18030_2000 = 0x0632
}

public func CFStringConvertEncodingToNSStringEncoding(_ encoding: CFStringEncoding) -> UInt { 0 }

public final class NSFileCoordinator {
    public struct ReadingOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let withoutChanges = ReadingOptions(rawValue: 1 << 0)
    }
    public init() {}
    public func coordinate(
        readingItemAt url: URL,
        options: ReadingOptions = [],
        error outError: UnsafeMutablePointer<NSError?>?,
        byAccessor reader: (URL) -> Void
    ) {
        reader(url)
    }
}

extension ProcessInfo {
    public enum ThermalState: Int, Sendable {
        case nominal, fair, serious, critical
    }
    public var isLowPowerModeEnabled: Bool { false }
    public var thermalState: ThermalState { .nominal }
}

struct EditorialPalette: Hashable, Sendable {
    let pageLight: UInt32
    static func palette(for theme: LightPaperTheme) -> EditorialPalette {
        EditorialPalette(pageLight: 0)
    }
}
