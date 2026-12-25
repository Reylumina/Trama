import Foundation

/// 应用级运行时标识常量，供共享基础设施区分命名空间与持久化标识。
enum AppRuntimeIdentity {
    static let keychainAPIKeyService = "com.muse.app.apikey"
    static let keychainPayloadService = "com.muse.app.payload"
    static let payloadCipherMagic = "MUSEENC1"
    static let thinkingCacheFileName = "muse_model_thinking_specs.json"
    static let thinkingCacheQueueLabel = "muse.model-thinking-cache.io"
    static let writerDisplayName = "Muse"
    static let tokenTrendEmptyHint = "暂无按日明细；发起写作后显示每日趋势。"
    static let unsupportedArchiveMessage = "不支持的备份文件格式，仅支持 Muse 自身备份"
    static let storageDirectoryName = "Muse"
    static let exportBackupDataLabel = "对话与正文数据"
    static let promptSettingsRowTitle = "提示词与召回"
}
