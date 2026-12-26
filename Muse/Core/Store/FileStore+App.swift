import Foundation

extension FileStore {
    func loadPayloadResult(_ projectID: String) -> PayloadLoadResult<ProjectPayload> {
        loadPayloadResult(projectID, as: ProjectPayload.self)
    }

    func loadVerifiedFullPayload(_ projectID: String) throws -> ProjectPayload {
        try loadVerifiedFullPayload(projectID, as: ProjectPayload.self)
    }

    func loadSettings() -> AppSettings {
        var settings = loadSettings(as: AppSettings.self)
        if !settings.providers.isEmpty,
           !settings.providers.contains(where: { $0.id == settings.activeProviderID }) {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        return settings
    }
}
