import Foundation

/// 阅读页的 `@AppStorage` 键。字号与行距全局共用一份；书签和阅读位置按书各存一份。
enum ReaderStorageKey {
    static let fontSize = "reader.fontSize"
    static let lineHeight = "reader.lineHeight"

    static func bookmark(_ projectID: String) -> String {
        "reader.bookmark.\(projectID)"
    }

    static func position(_ projectID: String) -> String {
        "reader.position.\(projectID)"
    }
}

/// 跨页面共用的 `UserDefaults` 键，集中管理以避免各处硬编码字面量。
enum AppStorageKey {
    static let activeProjectID = "root.activeProjectID"

    static func providerSessionID(_ providerID: String) -> String {
        "opencode.session.\(providerID)"
    }

    static func dismissedAuditFindings(_ projectID: String) -> String {
        "narrative.auditDismissed.\(projectID)"
    }
}
