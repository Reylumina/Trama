#if DEBUG
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    /// 创建临时 `FileStore`，作用域结束自动清理目录。
    static func withTempFileStore<T>(
        prefix: String = "trama-selfcheck",
        _ body: (FileStore, URL) throws -> T
    ) throws -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try body(FileStore(root: root), root)
    }

    /// 构造默认单渠道测试设置，可按需通过闭包微调。
    static func makeSettings(
        kind: ProviderKind = .deepseek,
        model: String = "deepseek-flash",
        preset: OpenAICompatiblePreset = .custom,
        configure: ((inout AppSettings) -> Void)? = nil
    ) -> AppSettings {
        var settings = AppSettings()
        let provider = ProviderSetting(kind: kind, model: model, preset: preset)
        settings.providers = [provider]
        settings.activeProviderID = provider.id
        configure?(&settings)
        return settings
    }
}
#endif
