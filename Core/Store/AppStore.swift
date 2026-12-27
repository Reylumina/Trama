import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation
import Observation
import CoreLLMKit
import CoreNarrativeKit

/// 全局状态：书架、设置、当前打开的会话。
///
/// 只负责「有哪些项目」和「设置」，单个项目的正文与叙事状态由
/// `ProjectSession` 持有，避免每次输入都触发整个书架刷新。
@MainActor
@Observable
final class AppStore {
    private(set) var projects: [Project] = []
    var settings: AppSettings

    /// 全局轻提示与错误条子存储。
    let feedback: FeedbackCenter
    /// Token 用量账本子存储。
    let tokenUsage: TokenUsageStore
    /// 会话缓存、后台写盘与世界任务生命周期子存储。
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

    /// 新建书稿；落盘失败返回 nil。
    @discardableResult
    func createProject(title: String) -> Project? {
        var p = Project(title: title.isEmpty ? Project.untitledTitle : title)
        p.branchRootId = p.id
        do {
            try fileStore.saveProject(p)
            let payload = ProjectPayload()
            try fileStore.savePayload(payload, projectID: p.id)
            reload()
            let session = attachSaveErrorHandler(ProjectSession(
                project: p,
                payload: payload,
                store: fileStore
            ))
            sessionRegistry.store(session, for: p.id)
            return p
        } catch {
            // 写入未完全成功时清理新建目录，防止启动时出现空书稿条目。
            try? fileStore.deleteProject(p.id)
            ProjectPersistenceRuntime.remove(projectID: p.id)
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

    /// 若目标项目当前已打开会话且正文已在内存中，返回其内存最新正文（不触发主线程全本分页解密）。
    func loadedSessionManuscriptIfAvailable(for projectID: String) -> String? {
        guard let session = sessionRegistry.session(for: projectID), session.bodyLoaded else { return nil }
        return session.manuscriptDoc.loadedManuscript
    }

    /// 后台解码整份 payload 再建会话。
    ///
    /// 大体量 JSON 解码置于后台异步执行以避免阻塞主线程渲染；
    /// 界面先行展示骨架屏与加载状态。
    func openSessionAsync(for project: Project) async -> ProjectSession {
        if let existing = sessionRegistry.session(for: project.id) {
            return existing
        }
        let store = fileStore
        let id = project.id
        let preloaded = await Task.detached(priority: .userInitiated) {
            let (payloadResult, bodyMetaResult) = store.loadPayloadAndMeta(id, as: ProjectPayload.self)
            let snapshots = store.loadRequestSnapshots(id)
            let narrativeState = store.narrative.loadWorkspaceState(projectID: id)
            let styleLint: StyleLintReport?
            switch narrativeState {
            case .corrupted, .keyUnavailable:
                styleLint = nil
            case .loaded, .missing:
                styleLint = store.narrative.loadStyleLint(projectID: id)
            }
            return (
                payloadResult,
                bodyMetaResult,
                snapshots,
                NarrativeCoordinator.PreloadedState(loadState: narrativeState, styleLint: styleLint)
            )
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
            preloadedSnapshots: preloaded.2,
            preloadedNarrative: preloaded.3
        ))
        sessionRegistry.store(session, for: project.id)
        return session
    }

    /// 会话落盘失败统一冒泡到全局错误条。
    private func attachSaveErrorHandler(_ session: ProjectSession) -> ProjectSession {
        session.onSaveError = { [weak self] message in
            self?.feedback.reportError(message)
        }
        return session
    }

    /// 缺失按新书处理；损坏则以只读方式打开并提示原因，避免空 payload 覆盖原文件。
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
        guard let idx = projects.firstIndex(where: { $0.id == project.id }) else { return }
        var p = projects[idx]
        mutate(&p)
        projects[idx] = p
        persistProject(p)
        if let session = sessionRegistry.session(for: p.id) {
            session.project = p
            session.manuscriptDoc.projectTitle = p.title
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

    /// 移入回收站（写入 `trashedAt` 时间戳，非立即物理删除）。
    func trash(_ project: Project) {
        guard let idx = projects.firstIndex(where: { $0.id == project.id }) else { return }
        sessionRegistry.cancelWorldTask(for: project.id)
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        sessionRegistry.session(for: project.id)?.invalidatePendingSaves()
        var p = projects[idx]
        p.trashedAt = Date()
        projects[idx] = p
        persistProject(p)
        sessionRegistry.remove(for: project.id)
        ProjectPersistenceRuntime.remove(projectID: project.id)
    }

    func restore(_ project: Project) {
        updateProject(project) { $0.trashedAt = nil }
    }

    func deleteForever(_ project: Project) {
        sessionRegistry.cancelWorldTask(for: project.id)
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        sessionRegistry.session(for: project.id)?.invalidatePendingSaves()
        ProjectPersistenceRuntime.remove(projectID: project.id)
        do {
            try fileStore.deleteProject(project.id)
        } catch {
            feedback.reportError("删除失败：\(error.localizedDescription)")
            return
        }
        PreferencesStore.shared.clearReaderState(projectID: project.id)
        PreferencesStore.shared.clearDismissedAuditFindings(projectID: project.id)
        sessionRegistry.remove(for: project.id)
        reload()
    }

    /// 重置指定书目的设定、剧情、规则与对话状态，正文与章节保持不变。
    func resetBookState(_ project: Project) {
        sessionRegistry.cancelWorldTask(for: project.id)
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        let session = openSession(for: project)
        session.resetBookState()
        touch(project)
        feedback.showToast("已重置「\(project.shelfTitle)」")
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

    /// 创建项目级平行分支（独立副本）：
    /// - 默认完整复制正文、章节、叙事锚点与对话，仅重置瞬态生成态；
    /// - `includeManuscript == false` 时清空正文与叙事锚点，只继承设定与对话。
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
            try persistBranch(
                copy,
                payload: payload,
                includeManuscript: includeManuscript,
                from: session,
                sourceID: project.id
            )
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
            payload.sceneBoundaryOffset = nil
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
        includeManuscript: Bool,
        from session: ProjectSession,
        sourceID: String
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
        try cloneNarrativeWorkspace(
            from: session,
            sourceID: sourceID,
            to: copy.id,
            includeManuscript: includeManuscript
        )
    }

    private func cloneNarrativeWorkspace(
        from session: ProjectSession,
        sourceID: String,
        to copyID: String,
        includeManuscript: Bool
    ) throws {
        let sourceWorkspace: NarrativeState?
        if let live = session.narrative.state {
            sourceWorkspace = live
        } else if case .loaded(let stored) = fileStore.narrative.loadWorkspaceState(projectID: sourceID) {
            sourceWorkspace = stored
        } else {
            sourceWorkspace = nil
        }
        guard var clonedWorkspace = sourceWorkspace else { return }
        if includeManuscript {
            clonedWorkspace.pendingSyncNodeIDs = []
        } else {
            clonedWorkspace.syncedManuscriptUTF16Offset = 0
            clonedWorkspace.reFoldBoundary = ReFoldBoundary()
            clonedWorkspace.anchorIndex = AnchorIndex()
            clonedWorkspace.pendingSyncNodeIDs = []
            for nodeID in clonedWorkspace.storyGraph.nodes.keys {
                clonedWorkspace.storyGraph.nodes[nodeID]?.manuscriptAnchor = nil
            }
        }
        try fileStore.narrative.saveWorkspace(clonedWorkspace, previous: nil, projectID: copyID)
    }

    /// 同一 `branchRootId` 下的兄弟分支。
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

    /// 锁定每种内置基础类型在列表中的首个实例，防止误删默认槽位。
    func isLockedProvider(_ provider: ProviderSetting) -> Bool {
        guard ProviderKind.allCases.contains(provider.kind) else { return false }
        return settings.providers.first(where: { $0.kind == provider.kind })?.id == provider.id
    }

    /// 新增独立服务商实例（支持同预设多实例并存）。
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

    /// 删除非锁定服务商，同步清理 Keychain 并安全回退引用槽位。
    func deleteProvider(_ provider: ProviderSetting) {
        guard !isLockedProvider(provider) else { return }
        settings.providers.removeAll { $0.id == provider.id }
        credentials.removeAllAPIKeys(for: provider)
        if settings.activeProviderID == provider.id {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        if settings.narrativeSyncProviderID == provider.id {
            settings.narrativeSyncProviderID = ""
        }
        saveSettings()
    }

    // MARK: - 当前供应方

    #if DEBUG
    /// 模拟器流式测试用的假供应方：只改内存设置，不写 Keychain、不落盘。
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
        try client(for: settings.activeProvider)
    }

    /// 自动世界更新与档案提取使用的供应方；未单独指定时复用当前供应方。
    var narrativeSyncProvider: ProviderSetting? {
        if !settings.narrativeSyncProviderID.isEmpty,
           let picked = settings.providers.first(where: { $0.id == settings.narrativeSyncProviderID }) {
            return picked
        }
        return settings.activeProvider
    }

    func clientForNarrativeSync() throws -> any LLMClient {
        try client(for: narrativeSyncProvider)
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

    private func client(for provider: ProviderSetting?) throws -> any LLMClient {
        try makeClient(for: provider)
    }
}

