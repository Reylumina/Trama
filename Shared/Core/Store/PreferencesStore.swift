import CoreLLMKit
import CoreModelKit
import Foundation

/// 集中封装 `UserDefaults` 读写，提供类型安全的偏好访问入口。
final class PreferencesStore: ProviderSessionStore, @unchecked Sendable {
    static let shared = PreferencesStore()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func clearReaderState(projectID: String) {
        defaults.removeObject(forKey: ReaderStorageKey.position(projectID))
        defaults.removeObject(forKey: ReaderStorageKey.bookmark(projectID))
    }

    func activeProjectID(forKey key: String) -> String {
        defaults.string(forKey: key) ?? ""
    }

    func setActiveProjectID(_ id: String?, forKey key: String) {
        guard let id, !id.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(id, forKey: key)
    }

    func dismissedAuditFindings(projectID: String) -> [String] {
        let key = AppStorageKey.dismissedAuditFindings(projectID)
        return defaults.stringArray(forKey: key) ?? []
    }

    func setDismissedAuditFindings(_ ids: [String], projectID: String) {
        let key = AppStorageKey.dismissedAuditFindings(projectID)
        defaults.set(ids, forKey: key)
    }

    func clearDismissedAuditFindings(projectID: String) {
        let key = AppStorageKey.dismissedAuditFindings(projectID)
        defaults.removeObject(forKey: key)
    }

    func setReaderFontSize(_ fontSize: Double) {
        defaults.set(fontSize, forKey: ReaderStorageKey.fontSize)
    }

    func sessionIdentifier(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    func setSessionIdentifier(_ value: String, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}
