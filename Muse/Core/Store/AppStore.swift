import CoreContextKit
import CoreModelKit
import CoreTextKit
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
    /// 轻提示（文案与动作按钮），界面弹出横幅后清空。
    var toast: AppToast?
    var errorMessage: String?

    let fileStore: FileStore
    /// 服务商凭据缓存、Keychain 读写与 LLM 客户端构造。
    let credentials: ProviderCredentialCenter
    @ObservationIgnored var activeProjectID: String?
    @ObservationIgnored private var sessions: [String: ProjectSession] = [:]
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?

    init(fileStore: FileStore = FileStore(), installMockProvider: Bool = false) {
        self.fileStore = fileStore
        self.credentials = ProviderCredentialCenter()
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
        let lease = BackgroundExecution.begin("flush-sessions")
        Task { @MainActor [weak self] in
            defer { lease.end() }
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
        toast = AppToast(message: text, actionTitle: actionTitle, action: action)
    }

    /// 清空当前轻提示（文案与动作按钮一并清除）。
    func clearToast() {
        toast = nil
    }

    /// 仅当当前展示的仍是同一条提示时清空，避免旧计时器清掉新提示。
    func clearToast(id: UUID) {
        guard toast?.id == id else { return }
        toast = nil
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

    private static let branchTitleSuffixRegex = #/(?:\s*·\s*分支\s*\d+)+$/#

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
        if let match = title.firstMatch(of: Self.branchTitleSuffixRegex) {
            title.removeSubrange(match.range)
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
        let order = nextBranchOrder(for: project)
        var copy = Self.branchCopy(
            of: project,
            title: branchTitle(for: project, customTitle: customTitle, order: order),
            order: order
        )
        guard let payload = branchPayload(
            from: session,
            includeManuscript: includeManuscript,
            copy: &copy
        ) else { return project }
        do {
            try persistBranch(copy, payload: payload, includeManuscript: includeManuscript)
            reload()
            return copy
        } catch {
            try? fileStore.deleteProject(copy.id)
            errorMessage = "创建分支失败：\(error.localizedDescription)"
            return project
        }
    }

    private func nextBranchOrder(for project: Project) -> Int {
        let maxOrder = projects
            .filter { $0.branchRootId == project.branchRootId }
            .map(\.branchOrder)
            .max() ?? 0
        return maxOrder + 1
    }

    private func branchTitle(for project: Project, customTitle: String?, order: Int) -> String {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        return Self.normalizedBranchBaseTitle(for: project, in: projects) + " · 分支 \(order)"
    }

    private static func branchCopy(of project: Project, title: String, order: Int) -> Project {
        var copy = project
        copy.id = UUID().uuidString
        copy.title = title
        copy.updatedAt = Date()
        copy.revision = 0
        copy.branchRootId = project.branchRootId
        copy.branchOrder = order
        copy.trashedAt = nil
        return copy
    }

    private func branchPayload(
        from session: ProjectSession,
        includeManuscript: Bool,
        copy: inout Project
    ) -> ProjectPayload? {
        var payload = session.payload
        payload.bodyAppendReceipts = []
        payload.lastBodyAppendUndo = nil
        payload.generatingMessageID = nil
        payload.interruptedMessageIDs = nil
        guard includeManuscript else {
            payload.manuscript = ""
            payload.chapters = []
            payload.continuationAnchor = nil
            payload.reFoldBoundary = ReFoldBoundary()
            copy.bodyCharacterCount = 0
            copy.bodyUTF16Length = 0
            return payload
        }
        session.loadManuscriptIfNeeded()
        guard !(session.isReadOnly && !session.bodyLoaded) else {
            errorMessage = "当前书稿正文未加载完成，暂无法带正文创建分支。"
            return nil
        }
        let manuscript = session.payload.manuscript
        let chapters = session.payload.chapters.isEmpty && !manuscript.isEmpty
            ? ChapterScanner.scan(manuscript)
            : session.payload.chapters
        payload.manuscript = manuscript
        payload.chapters = chapters
        copy.bodyCharacterCount = manuscript.count
        copy.bodyUTF16Length = (manuscript as NSString).length
        return payload
    }

    private func persistBranch(
        _ copy: Project,
        payload: ProjectPayload,
        includeManuscript: Bool
    ) throws {
        try fileStore.saveProject(copy)
        var storedPayload = payload
        if includeManuscript {
            storedPayload.manuscript = ""
        }
        try fileStore.savePayload(storedPayload, projectID: copy.id)
        if includeManuscript {
            try fileStore.saveBody(
                payload.manuscript,
                chapters: payload.chapters,
                projectID: copy.id
            )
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
        credentials.keyAccount(for: provider)
    }

    func apiKey(for provider: ProviderSetting) -> String {
        credentials.apiKey(for: provider)
    }

    func setAPIKey(_ key: String, for provider: ProviderSetting) {
        guard credentials.setAPIKey(key, for: provider) else {
            errorMessage = "保存 API Key 失败，请检查系统钥匙串权限"
            return
        }
    }

    func apiKey(for providerID: String) -> String {
        credentials.apiKey(for: providerID)
    }

    func setAPIKey(_ key: String, for providerID: String) {
        guard credentials.setAPIKey(key, for: providerID) else {
            errorMessage = "保存 API Key 失败，请检查系统钥匙串权限"
            return
        }
    }

    var hasAnyAPIKey: Bool {
        credentials.hasAnyAPIKey(providers: settings.providers)
    }

    func isProviderConfigured(_ provider: ProviderSetting) -> Bool {
        credentials.isProviderConfigured(provider)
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
        credentials.refresh(providers: settings.providers)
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
        credentials.setEphemeralAPIKey("mock-key", for: provider.id)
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
        let providerTitle = provider.displayTitle
        let resolvedModel = provider.resolvedModel
        return try credentials.makeClient(
            for: provider,
            apiKeyOverride: apiKeyOverride
        ) { [weak self] usage in
            guard usage.totalTokens > 0 else { return }
            Task { @MainActor [weak self] in
                self?.recordTokenUsage(usage, provider: providerTitle, model: resolvedModel)
            }
        }
    }
}
