import Foundation

/// 应用级运行时标识常量，供共享基础设施区分命名空间与持久化标识。
enum AppRuntimeIdentity {
    static let keychainAPIKeyService = "com.muse.app.apikey"
    static let keychainPayloadService = "com.muse.app.payload"
    static let payloadCipherMagic = "MUSEENC1"
    static let thinkingCacheFileName = "muse_model_thinking_specs.json"
    static let thinkingCacheQueueLabel = "muse.model-thinking-cache.io"
}
