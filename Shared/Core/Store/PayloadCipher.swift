import CryptoKit
import Foundation
import os

/// 书稿落盘加密（Keychain 主密钥 + CryptoKit AES-256-GCM）。
///
/// 落盘格式为「魔数 + nonce + 密文 + 标签」，魔数用于区分密文与未加密文件。
/// 加密范围覆盖正文、元数据与分页密文；书目清单文件保持未加密，便于书架直接读取。
enum PayloadCipher {
    /// 文件头标识缓存。固定 8 字节；变更该标识将视为格式变更，既有密文将无法解密。
    private static let magicCache = OSAllocatedUnfairLock<(raw: String, data: Data)?>(initialState: nil)

    private static var magic: Data {
        let raw = StorageRuntime.config.payloadCipherMagic
        return magicCache.withLock { cached in
            if let cached, cached.raw == raw {
                return cached.data
            }
            let data = Data(raw.utf8)
            cached = (raw, data)
            return data
        }
    }

    /// 主密钥在进程内单例缓存；Keychain 读写涉及跨进程系统调用，
    /// 缓存可避免高频自动保存任务产生不必要的系统调用开销。
    private static let cachedKey = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    static func isEncrypted(_ data: Data) -> Bool {
        data.starts(with: magic)
    }

    /// AES-256-GCM 加密，返回可直接落盘的字节。
    static func seal(_ plaintext: Data) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: try masterKey())
        guard let combined = sealed.combined else {
            throw PayloadCipherError.sealFailed
        }
        return magic + combined
    }

    /// 解密带魔数的密文；缺少魔数视为损坏密文。
    static func open(_ data: Data) throws -> Data {
        guard isEncrypted(data) else { throw PayloadCipherError.invalidCiphertext }
        let combined = data.dropFirst(magic.count)
        guard let box = try? AES.GCM.SealedBox(combined: combined) else {
            throw PayloadCipherError.invalidCiphertext
        }
        return try AES.GCM.open(box, using: try masterKey())
    }

    #if DEBUG
    /// 自检/模拟器没有 Keychain 权限时使用进程内密钥。
    /// 只影响带 `-runSelfCheck` 的调试进程，生产保存仍要求 Keychain 写入成功。
    static func useSelfCheckKey() {
        cachedKey.withLock { key in
            if key == nil {
                key = SymmetricKey(size: .bits256)
            }
        }
    }
    #endif

    /// 获取主密钥；若不存在则生成并持久化至 Keychain。
    ///
    /// Keychain IPC 在锁外执行，避免跨进程调用阻塞其余加密读取；
    /// 写入后执行回读校验，防止写入失败而仅使用内存临时密钥加密。
    private static func masterKey() throws -> SymmetricKey {
        if let existing = cachedKey.withLock({ $0 }) {
            return existing
        }

        let resolved: SymmetricKey
        switch Keychain.readPayloadKey() {
        case .found(let stored):
            guard stored.count == SymmetricKeySize.bits256.bitCount / 8 else {
                throw PayloadCipherError.keyUnavailable
            }
            resolved = SymmetricKey(data: stored)
        case .notFound:
            let candidate = SymmetricKey(size: .bits256)
            let raw = candidate.withUnsafeBytes { Data($0) }
            let status = Keychain.addPayloadKey(raw)
            if status == errSecDuplicateItem {
                guard case .found(let stored) = Keychain.readPayloadKey(),
                      stored.count == SymmetricKeySize.bits256.bitCount / 8
                else {
                    throw PayloadCipherError.keyUnavailable
                }
                resolved = SymmetricKey(data: stored)
            } else if status == errSecSuccess, Keychain.payloadKey() == raw {
                resolved = candidate
            } else {
                throw PayloadCipherError.keyUnavailable
            }
        case .failed:
            // 锁屏或受限状态下读不到 Keychain 时返回错误，保留现有主密钥。
            throw PayloadCipherError.keyUnavailable
        }

        return cachedKey.withLock { cached in
            if let cached { return cached }
            cached = resolved
            return resolved
        }
    }
}

enum PayloadCipherError: LocalizedError {
    case keyUnavailable
    case sealFailed
    case invalidCiphertext

    var errorDescription: String? {
        switch self {
        case .keyUnavailable:
            return "无法在 Keychain 中创建书稿加密密钥"
        case .sealFailed:
            return "书稿加密失败"
        case .invalidCiphertext:
            return "书稿密文格式损坏"
        }
    }
}
