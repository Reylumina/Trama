import Foundation

/// 应用版本与署名信息，版本号优先读取 Info.plist。
enum Attribution {
    /// 应用展示名，读取不到时回落为 Muse。
    static var displayName: String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? ""
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Muse" : trimmed
    }

    static var shortVersion: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "1.0.0" : trimmed
    }

    static var buildNumber: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "1" : trimmed
    }

    /// 设置页与关于页共用的版本行（如 `Muse v1.0.0 (1)`）。
    static var versionLine: String {
        "\(displayName) v\(shortVersion) (\(buildNumber))"
    }

    static let productSummary =
        "面向中文短篇创作的独立 iOS 写作应用，支持纸感排版、正文召回、本地加密存储与多模型直连。"

    static let creditLine = "灵感工作流与纸感排版，为短篇写作而作"

    static let portNotice = """
    Muse 是独立的中文短篇写作工具，正文与设置保存在本机，API Key 由系统钥匙串保护。
    """
}
