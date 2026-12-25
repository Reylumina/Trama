import Foundation
import Observation
import UIKit

/// 全局状态：书架、设置、用量与当前打开的书稿会话。
@MainActor
@Observable
final class AppStore {
    private(set) var projects: [Project] = []
    var settings: AppSettings
    private(set) var tokenUsageLedger: TokenUsageLedger
    var toast: String?
    var toastActionTitle: String?
    var toastAction: (() -> Void)?
    var errorMessage: String?

    let fileStore: FileStore
    @ObservationIgnored var activeProjectID: String?
    @ObservationIgnored private var sessions: [String: ProjectSession] = [:]
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var apiKeyCache: [String: String] = [:]
    private(set) var apiKeyRevision = 0

    init(fileStore: FileStore = FileStore(), installMockProvider: Bool = false) {
        self.fileStore = fileStore
        var loadedSettings = fileStore.loadSettings()
        var settingsChanged = false
        for (kind, preferredIndex) in [(ProviderKind.anthropic, 2), (ProviderKind.gemini, 3)]
        where !loadedSettings.providers.contains(where: { $0.kind == kind }) {
            let insertAt = min(preferredIndex, loadedSettings.providers.count)
            loadedSettings.providers.insert(ProviderSetting(kind: kind), at: insertAt)
            settingsChanged = true
        }
        if settingsChanged {
            try? fileStore.saveSettings(loadedSettings)
        }
        self.settings = loadedSettings
        self.tokenUsageLedger = fileStore.loadTokenUsageLedger()
        reload()
        refreshAPIKeyCache()
        #if DEBUG
        if installMockProvider {
            installMockProviderSetting()
        }
        #endif
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let keep: Set<String> = self.activeProjectID.map { [$0] } ?? []
                await self.trimSessionCache(keeping: keep)
            }
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
    }

    /// 进入后台或失去活跃状态前，将防抖窗口内未保存的编辑立即写盘。
    func flushDirtySessions() async {
        for session in sessions.values where session.isDirty {
            await session.saveNowAndWait()
        }
    }

    func beginBackgroundFlush() {
        final class TaskTokenBox: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let box = TaskTokenBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "flush-sessions") {
            MainActor.assumeIsolated {
                let expired = box.id
                box.id = .invalid
                if expired != .invalid {
                    UIApplication.shared.endBackgroundTask(expired)
                }
            }
        }
        Task { @MainActor [weak self] in
            defer {
                let remaining = box.id
                box.id = .invalid
                if remaining != .invalid {
                    UIApplication.shared.endBackgroundTask(remaining)
                }
            }
            await self?.flushDirtySessions()
        }
    }

    func trimSessionCache(keeping keepIDs: Set<String>) async {
        let evicted = sessions.keys.filter { !keepIDs.contains($0) }
        for id in evicted {
            guard let session = sessions[id] else { continue }
            if session.isDirty {
                await session.saveNowAndWait()
            }
            sessions.removeValue(forKey: id)
        }
    }

    // MARK: - 书架

    func reload() {
        projects = fileStore.loadProjects()
    }

    var activeProjects: [Project] {
        projects.filter { !$0.isTrashed }
    }

    var trashedProjects: [Project] {
        projects.filter { $0.isTrashed }
    }

    @discardableResult
    func createProject(title: String) -> Project? {
        var project = Project(title: title.isEmpty ? Project.untitledTitle : title)
        project.branchRootId = project.id
        do {
            try fileStore.saveProject(project)
            let payload = ProjectPayload()
            try fileStore.savePayload(payload, projectID: project.id)
            reload()
            let session = attachSaveErrorHandler(ProjectSession(
                project: project,
                payload: payload,
                store: fileStore
            ))
            sessions[project.id] = session
            return project
        } catch {
            try? fileStore.deleteProject(project.id)
            errorMessage = "创建失败：\(error.localizedDescription)"
            return nil
        }
    }

    func openSession(for project: Project) -> ProjectSession {
        if let existing = sessions[project.id] {
            return existing
        }
        let decoded = decodedPayload(fileStore.loadPayloadState(project.id), project: project)
        let session = attachSaveErrorHandler(ProjectSession(
            project: project,
            payload: decoded.payload,
            store: fileStore,
            readOnly: decoded.readOnly
        ))
        sessions[project.id] = session
        return session
    }

    func cachedSession(for projectID: String) -> ProjectSession? {
        sessions[projectID]
    }

    func loadedSessionManuscriptIfAvailable(for projectID: String) -> String? {
        guard let session = sessions[projectID], !session.canReadByPage else { return nil }
        return session.payload.manuscript
    }

    func openSessionAsync(for project: Project) async -> ProjectSession {
        if let existing = sessions[project.id] {
            return existing
        }
        let store = fileStore
        let id = project.id
        let state = await Task.detached(priority: .userInitiated) {
            store.loadPayloadState(id)
        }.value
        if let existing = sessions[project.id] {
            return existing
        }
        let decoded = decodedPayload(state, project: project)
        let session = attachSaveErrorHandler(ProjectSession(
            project: project,
            payload: decoded.payload,
            store: fileStore,
            readOnly: decoded.readOnly
        ))
        sessions[project.id] = session
        return session
    }

    private func attachSaveErrorHandler(_ session: ProjectSession) -> ProjectSession {
        session.onSaveError = { [weak self] message in
            self?.errorMessage = message
        }
        return session
    }

    private func decodedPayload(
        _ state: FileStore.PayloadLoadState,
        project: Project
    ) -> (payload: ProjectPayload, readOnly: Bool) {
        switch state {
        case .loaded(let payload):
            return (payload, false)
        case .missing:
            return (ProjectPayload(), false)
        case .corrupted:
            errorMessage = "「\(project.title)」的数据无法解密或解析，已按只读打开。请从备份恢复；当前编辑不会写回磁盘。"
            return (ProjectPayload(), true)
        case .keyUnavailable:
            errorMessage = "系统钥匙串暂时不可用（设备可能处于锁定状态），「\(project.title)」已按只读打开。请解锁后重新打开。"
            return (ProjectPayload(), true)
        }
    }

    private func updateProject(_ project: Project, mutate: (inout Project) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        var updated = projects[index]
        mutate(&updated)
        projects[index] = updated
        persistProject(updated)
        sessions[updated.id]?.project = updated
    }

    func touch(_ project: Project) {
        updateProject(project) {
            $0.updatedAt = Date()
            $0.revision += 1
        }
    }

    func rename(_ project: Project, to title: String) {
        updateProject(project) {
            $0.title = title
            $0.updatedAt = Date()
            $0.revision += 1
        }
    }

    func setSynopsis(_ project: Project, to text: String) {
        updateProject(project) {
            $0.synopsis = text
            $0.updatedAt = Date()
        }
    }

    func showToast(_ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        toastActionTitle = actionTitle
        toastAction = action
        toast = text
    }

    func trash(_ project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        var updated = projects[index]
        updated.trashedAt = Date()
        projects[index] = updated
        persistProject(updated)
        sessions[project.id] = nil
    }

    func restore(_ project: Project) {
        updateProject(project) { $0.trashedAt = nil }
    }

    func deleteForever(_ project: Project) {
        do {
            try fileStore.deleteProject(project.id)
        } catch {
            errorMessage = "删除失败：\(error.localizedDescription)"
            return
        }
        sessions[project.id] = nil
        reload()
    }

    private func persistProject(_ project: Project) {
        do {
            try fileStore.saveProject(project)
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    private static let branchTitleSuffixRegex = try! NSRegularExpression(
        pattern: #"(?:\s*·\s*分支\s*\d+)+$"#
    )

    /// 去除标题尾部叠加的「 · 分支 N」，得到稳定的根书名。
    static func normalizedBranchBaseTitle(for project: Project, in projects: [Project]) -> String {
        let root = projects.first { $0.id == project.branchRootId }
            ?? projects
                .filter { $0.branchRootId == project.branchRootId }
                .min { $0.branchOrder < $1.branchOrder }
            ?? project
        var title = root.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            title = project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if title.isEmpty {
            title = Project.untitledTitle
        }
        let fullRange = NSRange(title.startIndex..<title.endIndex, in: title)
        if let match = branchTitleSuffixRegex.firstMatch(in: title, range: fullRange),
           let suffix = Range(match.range, in: title) {
            title.removeSubrange(suffix)
        }
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? Project.untitledTitle : cleaned
    }

    /// 创建独立平行分支：默认完整复制正文与对话，仅重置瞬态生成态；
    /// `includeManuscript == false` 时只继承书级配置与对话。
    @discardableResult
    func duplicate(
        _ project: Project,
        title customTitle: String? = nil,
        includeManuscript: Bool = true
    ) -> Project {
        let session = openSession(for: project)
        let maxOrder = projects
            .filter { $0.branchRootId == project.branchRootId }
            .map(\.branchOrder)
            .max() ?? 0
        let newOrder = maxOrder + 1

        var copy = project
        copy.id = UUID().uuidString
        let trimmedTitle = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedTitle.isEmpty {
            copy.title = trimmedTitle
        } else {
            copy.title = Self.normalizedBranchBaseTitle(for: project, in: projects)
                + " · 分支 \(newOrder)"
        }
        copy.updatedAt = Date()
        copy.revision = 0
        copy.branchRootId = project.branchRootId
        copy.branchOrder = newOrder
        copy.trashedAt = nil

        var payload = session.payload
        payload.bodyAppendReceipts = []
        payload.lastBodyAppendUndo = nil
        payload.generatingMessageID = nil
        payload.interruptedMessageIDs = nil

        let manuscript: String
        var chapters: [Chapter]
        if includeManuscript {
            session.loadManuscriptIfNeeded()
            if session.isReadOnly, !session.bodyLoaded {
                errorMessage = "当前书稿正文未加载完成，暂无法带正文创建分支。"
                return project
            }
            manuscript = session.payload.manuscript
            chapters = session.payload.chapters
            if chapters.isEmpty, !manuscript.isEmpty {
                chapters = ChapterScanner.scan(manuscript)
            }
            copy.bodyCharacterCount = manuscript.count
            copy.bodyUTF16Length = (manuscript as NSString).length
        } else {
            manuscript = ""
            chapters = []
            payload.continuationAnchor = nil
            payload.reFoldBoundary = ReFoldBoundary()
            copy.bodyCharacterCount = 0
            copy.bodyUTF16Length = 0
        }
        payload.manuscript = manuscript
        payload.chapters = chapters

        do {
            try fileStore.saveProject(copy)
            var storedPayload = payload
            if includeManuscript {
                storedPayload.manuscript = ""
            }
            try fileStore.savePayload(storedPayload, projectID: copy.id)
            if includeManuscript {
                try fileStore.saveBody(
                    manuscript,
                    chapters: chapters,
                    projectID: copy.id
                )
            }
            reload()
            return copy
        } catch {
            try? fileStore.deleteProject(copy.id)
            errorMessage = "创建分支失败：\(error.localizedDescription)"
            return project
        }
    }

    func branches(of project: Project) -> [Project] {
        projects
            .filter { $0.branchRootId == project.branchRootId && !$0.isTrashed }
            .sorted { $0.branchOrder < $1.branchOrder }
    }

    // MARK: - 设置

    func saveSettings() {
        do {
            try fileStore.saveSettings(settings)
        } catch {
            errorMessage = "设置保存失败：\(error.localizedDescription)"
        }
        refreshAPIKeyCache()
    }

    /// 修改全局设置并立即落盘。
    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        mutate(&settings)
        saveSettings()
    }

    /// 切换当前活跃服务商并落盘。
    func selectActiveProvider(id: String) {
        updateSettings { $0.activeProviderID = id }
    }

    /// 新增或覆盖指定服务商配置并落盘。
    func upsertProvider(_ provider: ProviderSetting) {
        updateSettings { settings in
            if let index = settings.providers.firstIndex(where: { $0.id == provider.id }) {
                settings.providers[index] = provider
            } else {
                settings.providers.append(provider)
            }
        }
    }

    /// 原地修改指定 ID 的服务商字段并落盘。
    func updateProvider(id: String, _ mutate: (inout ProviderSetting) -> Void) {
        guard let index = settings.providers.firstIndex(where: { $0.id == id }) else { return }
        updateSettings { mutate(&$0.providers[index]) }
    }

    func keyAccount(for provider: ProviderSetting) -> String {
        if provider.kind == .openAICompatible,
           let preset = provider.resolvedPreset,
           preset != .custom {
            return "\(provider.id).\(preset.rawValue)"
        }
        return provider.id
    }

    func apiKey(for provider: ProviderSetting) -> String {
        apiKey(for: keyAccount(for: provider))
    }

    func setAPIKey(_ key: String, for provider: ProviderSetting) {
        setAPIKey(key, for: keyAccount(for: provider))
    }

    func apiKey(for providerID: String) -> String {
        if let cached = apiKeyCache[providerID] { return cached }
        return Keychain.get(Keychain.account(for: providerID)) ?? ""
    }

    func setAPIKey(_ key: String, for providerID: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Keychain.set(trimmed, for: Keychain.account(for: providerID)) else {
            errorMessage = "保存 API Key 失败，请检查系统钥匙串权限"
            return
        }
        apiKeyCache[providerID] = trimmed
        apiKeyRevision += 1
    }

    var hasAnyAPIKey: Bool {
        _ = apiKeyRevision
        return settings.providers.contains { !$0.requiresAPIKey || !apiKey(for: $0).isEmpty }
    }

    func isProviderConfigured(_ provider: ProviderSetting) -> Bool {
        _ = apiKeyRevision
        guard provider.enabled else { return false }
        let base = provider.wireBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = provider.resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        return !base.isEmpty && !model.isEmpty && (!provider.requiresAPIKey || !key.isEmpty)
    }

    func isLockedProvider(_ provider: ProviderSetting) -> Bool {
        guard ProviderKind.allCases.contains(provider.kind) else { return false }
        return settings.providers.first(where: { $0.kind == provider.kind })?.id == provider.id
    }

    @discardableResult
    func addProvider(
        kind: ProviderKind,
        preset: OpenAICompatiblePreset? = nil
    ) -> ProviderSetting {
        let resolvedPreset = kind == .openAICompatible ? preset : nil
        let created = ProviderSetting(kind: kind, preset: resolvedPreset)
        settings.providers.append(created)
        saveSettings()
        return created
    }

    func deleteProvider(_ provider: ProviderSetting) {
        guard !isLockedProvider(provider) else { return }
        settings.providers.removeAll { $0.id == provider.id }
        setAPIKey("", for: provider)
        if settings.activeProviderID == provider.id {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        saveSettings()
    }

    func refreshAPIKeyCache() {
        for provider in settings.providers {
            let account = keyAccount(for: provider)
            if apiKeyCache[account] == nil {
                apiKeyCache[account] = Keychain.get(Keychain.account(for: account)) ?? ""
            }
            if provider.kind == .openAICompatible {
                if apiKeyCache[provider.id] == nil {
                    apiKeyCache[provider.id] = Keychain.get(Keychain.account(for: provider.id)) ?? ""
                }
                for preset in OpenAICompatiblePreset.allCases where preset != .custom {
                    let presetAccount = "\(provider.id).\(preset.rawValue)"
                    if apiKeyCache[presetAccount] == nil {
                        apiKeyCache[presetAccount] = Keychain.get(Keychain.account(for: presetAccount)) ?? ""
                    }
                }
            }
        }
    }

    // MARK: - 当前供应方与用量

    #if DEBUG
    private func installMockProviderSetting() {
        let provider = ProviderSetting(
            id: "mock-stream-provider",
            kind: .deepseek,
            baseURL: "http://127.0.0.1:8765/v1",
            model: "mock-stream",
            temperature: 0.2,
            maxTokens: 8192,
            stream: true
        )
        settings.providers = [provider]
        settings.activeProviderID = provider.id
        apiKeyCache[provider.id] = "mock-key"
    }
    #endif

    func clientForActiveProvider() throws -> any LLMClient {
        try makeClient(for: settings.activeProvider)
    }

    func recordTokenUsage(
        _ usage: LLMUsageRecord,
        provider: String = "",
        model: String = ""
    ) {
        guard usage.totalTokens > 0 else { return }
        settings.tokenUsageTotal += usage.totalTokens
        try? fileStore.saveSettings(settings)

        let promptPart = max(0, usage.promptTokens)
        let completionPart = max(0, usage.completionTokens)
        let cachedPart = min(promptPart, max(0, usage.cachedTokens))
        tokenUsageLedger.record(
            provider: provider,
            model: model,
            promptTokens: promptPart,
            completionTokens: completionPart,
            cachedTokens: cachedPart
        )
        try? fileStore.saveTokenUsageLedger(tokenUsageLedger)
    }

    func resetTokenUsage() {
        settings.tokenUsageTotal = 0
        tokenUsageLedger = TokenUsageLedger()
        saveSettings()
        try? fileStore.saveTokenUsageLedger(tokenUsageLedger)
    }

    func makeClient(
        for provider: ProviderSetting?,
        apiKeyOverride: String? = nil
    ) throws -> any LLMClient {
        guard let provider else {
            throw LLMError.notConfigured
        }
        let key = apiKeyOverride ?? apiKey(for: provider)
        let providerTitle = provider.displayTitle
        let resolvedModel = provider.resolvedModel
        let usageHandler: @Sendable (LLMUsageRecord) -> Void = { [weak self] usage in
            guard usage.totalTokens > 0 else { return }
            Task { @MainActor [weak self] in
                self?.recordTokenUsage(usage, provider: providerTitle, model: resolvedModel)
            }
        }
        return try LLMClientFactory.makeClient(
            for: provider,
            apiKey: key,
            onUsage: usageHandler
        )
    }
}
