import Foundation

/// 应用版本与署名信息，版本号优先读取 Info.plist。
enum Attribution {
    /// 应用展示名，读取不到时回落为 Trama。
    static var displayName: String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? ""
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Trama" : trimmed
    }

    static var shortVersion: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "0.5.4" : trimmed
    }

    static var buildNumber: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "1" : trimmed
    }

    /// 设置页与关于页共用的版本行（如 `Trama v0.5.4 (1)`）。
    static var versionLine: String {
        "\(displayName) v\(shortVersion) (\(buildNumber))"
    }

    static let productSummary =
        "面向中文长篇创作的原生 iOS 写作工作台，支持本地加密存储、人物与剧情档案及多模型直连。"

    /// 原型参考与原作者致谢。
    static let originalVersion = "v0.8.236"
    static let originalAuthor = "Fr33"
    static let creditLine = "原型架构参考 Frthink \(originalVersion)（原作者 \(originalAuthor)）"

    static let portNotice = """
    本应用为独立迭代的原生 iOS 长篇创作工具，采用 JSON 存档。
    原型参考的 Frthink 及其内置提示词模板版权归原作者所有。
    """
}
