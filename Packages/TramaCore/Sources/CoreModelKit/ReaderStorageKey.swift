import Foundation

/// 阅读页的 `@AppStorage` 键。字号与行距全局共用一份；书签和阅读位置按书各存一份。
public enum ReaderStorageKey {
    public static let fontSize = "reader.fontSize"
    public static let lineHeight = "reader.lineHeight"

    public static func bookmark(_ projectID: String) -> String {
        "reader.bookmark.\(projectID)"
    }

    public static func position(_ projectID: String) -> String {
        "reader.position.\(projectID)"
    }
}

/// 跨页面共用的 `UserDefaults` 键，集中管理以避免各处硬编码字面量。
public enum AppStorageKey {
    public static let activeProjectID = "root.activeProjectID"

    public static func providerSessionID(_ providerID: String) -> String {
        "opencode.session.\(providerID)"
    }

    public static func dismissedAuditFindings(_ projectID: String) -> String {
        "narrative.auditDismissed.\(projectID)"
    }
}
