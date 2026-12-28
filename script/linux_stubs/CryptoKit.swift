import Foundation
@_exported import Security

public struct SymmetricKeySize: Sendable {
    public let bitCount: Int
    public static let bits128 = SymmetricKeySize(bitCount: 128)
    public static let bits192 = SymmetricKeySize(bitCount: 192)
    public static let bits256 = SymmetricKeySize(bitCount: 256)
}

public struct SymmetricKey: Sendable {
    public init(size: SymmetricKeySize) {}
    public init<D: ContiguousBytes>(data: D) {}
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try Data().withUnsafeBytes(body)
    }
}

public struct SHA256Digest: Sequence, Hashable, Sendable {
    public func makeIterator() -> IndexingIterator<[UInt8]> { [].makeIterator() }
}

public enum SHA256 {
    public static func hash<D: DataProtocol>(data: D) -> SHA256Digest { SHA256Digest() }
}

public enum AES {
    public enum GCM {
        public struct SealedBox: Sendable {
            public var combined: Data? { Data() }
            public init<D: DataProtocol>(combined: D) throws {}
        }
        public static func seal<Plaintext: DataProtocol>(
            _ message: Plaintext,
            using key: SymmetricKey
        ) throws -> SealedBox {
            try SealedBox(combined: Data())
        }
        public static func open(
            _ sealedBox: SealedBox,
            using key: SymmetricKey
        ) throws -> Data {
            Data()
        }
    }
}
