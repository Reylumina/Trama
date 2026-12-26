import CoreModelKit
import Foundation

struct StorageRuntimeConfig: Sendable, Equatable {
    var keychainAPIKeyService: String
    var keychainPayloadService: String
    var payloadCipherMagic: String
    var storageDirectoryName: String
    var unsupportedArchiveMessage: String
    var exportBackupDataLabel: String

    static let `default` = StorageRuntimeConfig(
        keychainAPIKeyService: "com.reylumina.trama.apikey",
        keychainPayloadService: "com.reylumina.trama.payload",
        payloadCipherMagic: "FRTHENC1",
        storageDirectoryName: "Trama",
        unsupportedArchiveMessage: "不支持的备份文件格式",
        exportBackupDataLabel: "对话与世界数据"
    )
}

enum StorageRuntime {
    private static let state = LockedState(initialState: StorageRuntimeConfig.default)

    static var config: StorageRuntimeConfig {
        state.withLock { $0 }
    }

    static func configure(_ config: StorageRuntimeConfig) {
        state.withLock { $0 = config }
    }
}
