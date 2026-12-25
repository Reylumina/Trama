import Foundation

/// 应用级运行时标识常量，供共享基础设施区分命名空间与持久化标识。
enum AppRuntimeIdentity {
    static let keychainAPIKeyService = "com.reylumina.trama.apikey"
    static let keychainPayloadService = "com.reylumina.trama.payload"
    static let payloadCipherMagic = "FRTHENC1"
    static let thinkingCacheFileName = "trama_model_thinking_specs.json"
    static let thinkingCacheQueueLabel = "trama.model-thinking-cache.io"
}
