import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation
import Observation
import CoreLLMKit

/// 全局状态：书架、设置、用量与当前打开的书稿会话。
@MainActor
@Observable
final class AppStore {
    private(set) var projects: [Project] = []
    var settings: AppSettings

    /// 全局轻提示与错误条子存储。
    let feedback: FeedbackCenter
    /// Token 用量账本子存储。
    let tokenUsage: TokenUsageStore
    /// 会话缓存与后台写盘生命周期子存储。
    let sessionRegistry: SessionLifecycleRegistry<ProjectSession>
    let fileStore: FileStore
    /// 服务商凭据缓存、Keychain 读写与 LLM 客户端构造。
    let credentials: ProviderCredentialCenter

    init(
        fileStore: FileStore = FileStore(),
        environment: LLMTransportEnvironment = .inMemory(),
        installMockProvider: Bool = false
    ) {
        self.fileStore = fileStore
        self.feedback = FeedbackCenter()
        self.tokenUsage = TokenUsageStore(fileStore: fileStore)
        self.sessionRegistry = SessionLifecycleRegistry<ProjectSession>()
        self.credentials = ProviderCredentialCenter(environment: environment)
        self.settings = fileStore.loadSettings()
        reload()
        credentials.refresh(providers: settings.providers)
        #if DEBUG
        if installMockProvider {
            installMockProviderSetting()
        }
        #endif
    }

    /// 系统内存警告：保留当前书稿，释放其余会话缓存。
    func handleMemoryWarning() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let keep: Set<String> = self.sessionRegistry.activeProjectID.map { [$0] } ?? []
            await self.sessionRegistry.trimCache(keeping: keep)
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
            sessionRegistry.store(session, for: project.id)
            return project
        } catch {
            try? fileStore.deleteProject(project.id)
            ProjectPersistenceRuntime.remove(projectID: project.id)
            feedback.reportError("创建失败：\(error.localizedDescription)")
            return nil
        }
    }

    func openSession(for project: Project) -> ProjectSession {
        if let existing = sessionRegistry.session(for: project.id) {
            return existing
        }
        let (payloadResult, metaResult) = fileStore.loadPayloadAndMeta(project.id, as: ProjectPayload.self)
        let decoded = decodedPayload(payloadResult, bodyMeta: metaResult, project: project)
        let session = attachSaveErrorHandler(ProjectSession(
            project: project,
            payload: decoded.payload,
            store: fileStore,
            readOnly: decoded.readOnly,
            hasPreloadedBodyMeta: true,
            preloadedBodyMeta: decoded.bodyMeta
        ))
        sessionRegistry.store(session, for: project.id)
        return session
    }

    func loadedSessionManuscriptIfAvailable(for projectID: String) -> String? {
        guard let session = sessionRegistry.session(for: projectID), session.bodyLoaded else { return nil }
        return session.manuscriptDoc.loadedManuscript
    }

    func openSessionAsync(for project: Project) async -> ProjectSession {
        if let existing = sessionRegistry.session(for: project.id) {
            return existing
        }
        let store = fileStore
        let id = project.id
        let preloaded = await Task.detached(priority: .userInitiated) {
            let (payloadResult, bodyMetaResult) = store.loadPayloadAndMeta(id, as: ProjectPayload.self)
            let snapshots = store.loadRequestSnapshots(id)
            return (payloadResult, bodyMetaResult, snapshots)
        }.value
        if let existing = sessionRegistry.session(for: project.id) {
            return existing
        }
        let decoded = decodedPayload(preloaded.0, bodyMeta: preloaded.1, project: project)
        let session = attachSaveErrorHandler(ProjectSession(
            project: project,
            payload: decoded.payload,
            store: fileStore,
            readOnly: decoded.readOnly,
            hasPreloadedBodyMeta: true,
            preloadedBodyMeta: decoded.bodyMeta,
            preloadedSnapshots: preloaded.2
        ))
        sessionRegistry.store(session, for: project.id)
        return session
    }

    private func attachSaveErrorHandler(_ session: ProjectSession) -> ProjectSession {
        session.onSaveError = { [weak self] message in
            self?.feedback.reportError(message)
        }
        return session
    }

    private func decodedPayload(
        _ state: FileStore.PayloadLoadResult<ProjectPayload>,
        bodyMeta: FileStore.BodyMetaLoadResult,
        project: Project
    ) -> (payload: ProjectPayload, bodyMeta: FileStore.BodyMeta?, readOnly: Bool) {
        let resolvedMeta: FileStore.BodyMeta?
        switch bodyMeta {
        case .loaded(let meta):
            resolvedMeta = meta
        case .missing:
            resolvedMeta = nil
        case .corrupted:
            feedback.reportError("「\(project.title)」的正文元数据无法解密或解析，已按只读打开。请从备份恢复；当前编辑不会写回磁盘。")
            return (ProjectPayload(), nil, true)
        case .keyUnavailable:
            feedback.reportError("系统钥匙串暂时不可用（设备可能处于锁定状态），「\(project.title)」已按只读打开。请解锁后重新打开。")
            return (ProjectPayload(), nil, true)
        }
        switch state {
        case .loaded(let payload):
            return (payload, resolvedMeta, false)
        case .missing:
            return (ProjectPayload(), resolvedMeta, false)
        case .corrupted:
            feedback.reportError("「\(project.title)」的数据无法解密或解析，已按只读打开。请从备份恢复；当前编辑不会写回磁盘。")
            return (ProjectPayload(), nil, true)
        case .keyUnavailable:
            feedback.reportError("系统钥匙串暂时不可用（设备可能处于锁定状态），「\(project.title)」已按只读打开。请解锁后重新打开。")
            return (ProjectPayload(), nil, true)
        }
    }

    private func updateProject(_ project: Project, mutate: (inout Project) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        var updated = projects[index]
        mutate(&updated)
        projects[index] = updated
        persistProject(updated)
        if let session = sessionRegistry.session(for: updated.id) {
            session.project = updated
            session.manuscriptDoc.projectTitle = updated.title
        }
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

    func trash(_ project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        sessionRegistry.session(for: project.id)?.invalidatePendingSaves()
        var updated = projects[index]
        updated.trashedAt = Date()
        projects[index] = updated
        persistProject(updated)
        sessionRegistry.remove(for: project.id)
        ProjectPersistenceRuntime.remove(projectID: project.id)
    }

    func restore(_ project: Project) {
        updateProject(project) { $0.trashedAt = nil }
    }

    func deleteForever(_ project: Project) {
        sessionRegistry.session(for: project.id)?.invalidatePendingSaves()
        ProjectPersistenceRuntime.remove(projectID: project.id)
        do {
            try fileStore.deleteProject(project.id)
        } catch {
            feedback.reportError("删除失败：\(error.localizedDescription)")
            return
        }
        PreferencesStore.shared.clearReaderState(projectID: project.id)
        sessionRegistry.remove(for: project.id)
        reload()
    }

    private func persistProject(_ project: Project) {
        do {
            try fileStore.saveProject(project)
        } catch {
            feedback.reportError("保存失败：\(error.localizedDescription)")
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
            ProjectPersistenceRuntime.remove(projectID: copy.id)
            feedback.reportError("创建分支失败：\(error.localizedDescription)")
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
        var payload = session.makePayloadSnapshot()
        payload.bodyAppendReceipts = []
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
            feedback.reportError("当前书稿正文未加载完成，暂无法带正文创建分支。")
            return nil
        }
        let manuscript = session.manuscript
        let chapters = session.chapters.isEmpty && !manuscript.isEmpty
            ? ChapterScanner.scan(manuscript)
            : session.chapters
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
            feedback.reportError("设置保存失败：\(error.localizedDescription)")
        }
        credentials.refresh(providers: settings.providers)
    }

    /// 修改全局设置并立即落盘。
    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        mutate(&settings)
        saveSettings()
    }

    /// 切换当前活跃服务商并落盘；若目标服务商处于停用态则一并重新启用。
    func selectActiveProvider(id: String) {
        updateSettings { settings in
            settings.activeProviderID = id
            if let index = settings.providers.firstIndex(where: { $0.id == id }),
               !settings.providers[index].enabled {
                settings.providers[index].enabled = true
            }
        }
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

    func setAPIKey(_ key: String, for provider: ProviderSetting) {
        guard credentials.setAPIKey(key, for: provider) else {
            feedback.reportError("保存 API Key 失败，请检查系统钥匙串权限")
            return
        }
    }

    func setAPIKey(_ key: String, for providerID: String) {
        guard credentials.setAPIKey(key, for: providerID) else {
            feedback.reportError("保存 API Key 失败，请检查系统钥匙串权限")
            return
        }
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
        credentials.removeAllAPIKeys(for: provider)
        if settings.activeProviderID == provider.id {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        saveSettings()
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
        tokenUsage.record(
            provider: provider,
            model: model,
            promptTokens: usage.promptTokens,
            completionTokens: usage.completionTokens,
            cachedTokens: usage.cachedTokens
        )
    }

    func resetTokenUsage() {
        tokenUsage.reset()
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
