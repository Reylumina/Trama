import Foundation
import Security

/// API Key 与主密钥统一存系统 Keychain，不写入沙盒 JSON 文件。
enum Keychain {
    private static var service: String {
        StorageRuntime.config.keychainAPIKeyService
    }

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        guard !value.isEmpty else {
            let status = delete(service: service, account: account)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        return upsert(service: service, account: account, data: Data(value.utf8)) == errSecSuccess
    }

    enum ReadStatus: Sendable {
        case found(String)
        case notFound
        case failed(OSStatus)
    }

    static func read(_ account: String) -> ReadStatus {
        switch readData(service: service, account: account) {
        case .found(let data):
            guard let text = String(data: data, encoding: .utf8) else {
                #if os(Linux)
                return .failed(-26275)
                #else
                return .failed(errSecDecode)
                #endif
            }
            return .found(text)
        case .notFound:
            return .notFound
        case .failed(let status):
            return .failed(status)
        }
    }

    static func get(_ account: String) -> String? {
        if case .found(let text) = read(account) {
            return text
        }
        return nil
    }

    static func delete(_ account: String) {
        _ = delete(service: service, account: account)
    }

    /// 各供应商独立分配 account，防止模型切换时凭据混淆。
    static func account(for providerID: String) -> String {
        "provider.\(providerID)"
    }

    // MARK: - 书稿加密主密钥

    /// 与 API Key 使用独立的 service 隔离命名空间，避免凭据维护操作影响书稿密钥。
    private static var payloadService: String {
        StorageRuntime.config.keychainPayloadService
    }
    private static let payloadAccount = "master"

    enum PayloadKeyStatus {
        case found(Data)
        case notFound
        case failed(OSStatus)
    }

    /// 仅在不存在主密钥时写入新密钥；若并发线程已先写入则返回 `errSecDuplicateItem`，绝不覆盖既有主密钥。
    @discardableResult
    static func addPayloadKey(_ value: Data) -> OSStatus {
        guard !value.isEmpty else {
            return delete(service: payloadService, account: payloadAccount)
        }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: payloadService,
            kSecAttrAccount as String: payloadAccount,
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(add as CFDictionary, nil)
    }

    private static func upsert(service: String, account: String, data: Data) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // 后台保存可能在锁屏后发生；AfterFirstUnlock 是能后台写盘的最低档。
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(add as CFDictionary, nil)
        }
        return updateStatus
    }

    private static func delete(service: String, account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemDelete(query as CFDictionary)
    }

    static func readPayloadKey() -> PayloadKeyStatus {
        readData(service: payloadService, account: payloadAccount)
    }

    private static func readData(service: String, account: String) -> PayloadKeyStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return .found(data)
        }
        if status == errSecItemNotFound {
            return .notFound
        }
        return .failed(status)
    }

    static func payloadKey() -> Data? {
        if case .found(let data) = readPayloadKey() {
            return data
        }
        return nil
    }
}
