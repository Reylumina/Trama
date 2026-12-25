import Foundation

/// 为 `@Default` 与 `@LenientDefault` 提供编译期默认值。
protocol DefaultValueProvider {
    associatedtype Value: Codable
    static var defaultValue: Value { get }
}

enum FalseDefault: DefaultValueProvider {
    static let defaultValue = false
}

enum TrueDefault: DefaultValueProvider {
    static let defaultValue = true
}

enum ZeroIntDefault: DefaultValueProvider {
    static let defaultValue = 0
}

enum OneIntDefault: DefaultValueProvider {
    static let defaultValue = 1
}

enum NegOneIntDefault: DefaultValueProvider {
    static let defaultValue = -1
}

enum EmptyStringDefault: DefaultValueProvider {
    static let defaultValue = ""
}

enum EmptyArrayDefault<Element: Codable>: DefaultValueProvider {
    static var defaultValue: [Element] { [] }
}

enum EmptyIntStringMapDefault: DefaultValueProvider {
    static let defaultValue: [Int: String] = [:]
}

typealias DefaultFalse = Default<FalseDefault>
typealias DefaultTrue = Default<TrueDefault>
typealias DefaultZero = Default<ZeroIntDefault>
typealias DefaultOneInt = Default<OneIntDefault>
typealias DefaultNegOne = Default<NegOneIntDefault>
typealias DefaultEmptyString = Default<EmptyStringDefault>
typealias DefaultEmptyArray<Element: Codable> = Default<EmptyArrayDefault<Element>>
typealias DefaultEmptyIntStringMap = Default<EmptyIntStringMapDefault>

/// 严格缺键回填包装器：字段缺失或为 `null` 时返回默认值，类型不匹配仍抛错。
@propertyWrapper
struct Default<Provider: DefaultValueProvider>: Codable {
    var wrappedValue: Provider.Value

    init(wrappedValue: Provider.Value = Provider.defaultValue) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            wrappedValue = Provider.defaultValue
        } else {
            wrappedValue = try container.decode(Provider.Value.self)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension Default: Equatable where Provider.Value: Equatable {}
extension Default: Hashable where Provider.Value: Hashable {}
extension Default: Sendable where Provider.Value: Sendable {}

/// 容错缺键回填包装器：用于模型结构化输出，缺失、`null` 或类型异常均回落默认值。
@propertyWrapper
struct LenientDefault<Provider: DefaultValueProvider>: Codable {
    var wrappedValue: Provider.Value

    init(wrappedValue: Provider.Value = Provider.defaultValue) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = (try? container.decode(Provider.Value.self)) ?? Provider.defaultValue
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension LenientDefault: Equatable where Provider.Value: Equatable {}
extension LenientDefault: Hashable where Provider.Value: Hashable {}
extension LenientDefault: Sendable where Provider.Value: Sendable {}

/// 去除首尾空白与换行的字符串包装器；缺失、`null` 或类型异常时回落空串。
@propertyWrapper
struct Trimmed: Codable, Equatable, Hashable, Sendable {
    var wrappedValue: String

    init(wrappedValue: String = "") {
        self.wrappedValue = wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        wrappedValue = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

/// 去除首尾空白与换行并转小写的字符串包装器；缺失、`null` 或类型异常时回落空串。
@propertyWrapper
struct TrimmedLowercased: Codable, Equatable, Hashable, Sendable {
    var wrappedValue: String

    init(wrappedValue: String = "") {
        self.wrappedValue = wrappedValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        wrappedValue = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

/// 单元素容错解码容器，用于数组解码时跳过单条异常记录。
struct LenientElement<Wrapped: Decodable>: Decodable {
    let value: Wrapped?

    init(from decoder: Decoder) throws {
        value = try? Wrapped(from: decoder)
    }
}

/// 容错数组包装器：解码时跳过畸形元素，键缺失或整体类型异常时回落空数组。
@propertyWrapper
struct LossyArray<Element: Decodable>: Decodable {
    var wrappedValue: [Element]

    init(wrappedValue: [Element] = []) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let items = (try? container.decode([LenientElement<Element>].self)) ?? []
        wrappedValue = items.compactMap(\.value)
    }
}

extension LossyArray: Encodable where Element: Encodable {
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension LossyArray: Equatable where Element: Equatable {}
extension LossyArray: Hashable where Element: Hashable {}
extension LossyArray: Sendable where Element: Sendable {}

/// 兼容字符串数组或分隔符拼接字符串（`、,，;；\n`）的列表包装器；自动去空并按首次出现顺序去重。
@propertyWrapper
struct DelimitedStringList: Codable, Equatable, Hashable, Sendable {
    static let delimiters = CharacterSet(charactersIn: "、,，;；\n")

    var wrappedValue: [String]

    init(wrappedValue: [String] = []) {
        self.wrappedValue = Self.normalize(wrappedValue)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let list = try? container.decode([String].self) {
            wrappedValue = Self.normalize(list)
        } else if let single = try? container.decode(String.self) {
            wrappedValue = Self.normalize(single.components(separatedBy: Self.delimiters))
        } else {
            wrappedValue = []
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }

    static func normalize(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

extension KeyedDecodingContainer {
    func decode<Provider: DefaultValueProvider>(
        _ type: Default<Provider>.Type,
        forKey key: Key
    ) throws -> Default<Provider> {
        if let value = try decodeIfPresent(type, forKey: key) {
            return value
        }
        return Default(wrappedValue: Provider.defaultValue)
    }

    func decode<Provider: DefaultValueProvider>(
        _ type: LenientDefault<Provider>.Type,
        forKey key: Key
    ) throws -> LenientDefault<Provider> {
        (try? decodeIfPresent(type, forKey: key)) ?? LenientDefault(wrappedValue: Provider.defaultValue)
    }

    func decode(_ type: Trimmed.Type, forKey key: Key) throws -> Trimmed {
        (try? decodeIfPresent(type, forKey: key)) ?? Trimmed(wrappedValue: "")
    }

    func decode(_ type: TrimmedLowercased.Type, forKey key: Key) throws -> TrimmedLowercased {
        (try? decodeIfPresent(type, forKey: key)) ?? TrimmedLowercased(wrappedValue: "")
    }

    func decode<Element: Decodable>(
        _ type: LossyArray<Element>.Type,
        forKey key: Key
    ) throws -> LossyArray<Element> {
        (try? decodeIfPresent(type, forKey: key)) ?? LossyArray(wrappedValue: [])
    }

    func decode(_ type: DelimitedStringList.Type, forKey key: Key) throws -> DelimitedStringList {
        (try? decodeIfPresent(type, forKey: key)) ?? DelimitedStringList(wrappedValue: [])
    }
}
