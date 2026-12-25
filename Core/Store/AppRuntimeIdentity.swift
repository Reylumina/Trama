import Foundation

/// 应用级运行时标识常量，供共享基础设施区分命名空间与持久化标识。
enum AppRuntimeIdentity {
    static let keychainAPIKeyService = "com.reylumina.trama.apikey"
    static let keychainPayloadService = "com.reylumina.trama.payload"
    static let payloadCipherMagic = "FRTHENC1"
    static let thinkingCacheFileName = "trama_model_thinking_specs.json"
    static let thinkingCacheQueueLabel = "trama.model-thinking-cache.io"
    static let writerDisplayName = "码字机"
    static let tokenTrendEmptyHint = "暂无按日明细；发起写作或世界同步后显示每日趋势。"
    static let unsupportedArchiveMessage = "不支持的备份文件格式"
    static let storageDirectoryName = "Trama"
    static let exportBackupDataLabel = "对话与世界数据"
    static let promptSettingsRowTitle = "提示词与资料"
}
