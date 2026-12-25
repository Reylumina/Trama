import Foundation
import Observation
import UIKit

/// 全局状态：书架、设置、当前打开的会话。
///
/// 只负责「有哪些项目」和「设置」，单个项目的正文与叙事状态由
/// `ProjectSession` 持有，避免每次输入都触发整个书架刷新。
@MainActor
@Observable
final class AppStore {
    private(set) var projects: [Project] = []
    var settings: AppSettings
    /// 持久化多维 Token 用量账本（按日、按模型、按输入/输出/缓存）。
    private(set) var tokenUsageLedger: TokenUsageLedger
    /// 轻提示文案，界面弹出横幅后清空。
    var toast: String?
    /// 轻提示上的动作按钮（撤销一类）。
    var toastActionTitle: String?
    var toastAction: (() -> Void)?
    var errorMessage: String?

    let fileStore: FileStore
    /// 当前活跃书稿 ID（由 `RootView` 维护）；内存警告时保护当前会话不被驱逐。
    @ObservationIgnored var activeProjectID: String?
    /// 会话缓存（`@ObservationIgnored`）：在 `RootView` 求值 body 时填充，
    /// 若参与观察会触发周期性重绘。
    /// 如果算作被观察属性，写入就会变成「在视图更新期间改状态」。
    @ObservationIgnored private var sessions: [String: ProjectSession] = [:]
    /// 内存警告时释放非当前会话；观察者 token 在 deinit 移除。
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    /// 钥匙串读取是跨进程同步调用，设置页每次重绘都会问一遍，很慢。
    /// 内存缓存；仅在启动、写入 Key 或保存设置时刷新。
    @ObservationIgnored private var apiKeyCache: [String: String] = [:]
    /// 钥匙串内容变化的可观察计数。缓存本身不参与观察，界面上只读这个数来刷新。
    private(set) var apiKeyRevision = 0

    /// 世界同步、档案提取与文风提炼任务，按书项目登记。
    ///
    /// 任务句柄集中登记在 `AppStore`：切换书稿后视图销毁但任务仍在执行，
    /// 已驱逐的旧会话可能继续写入 `payload.json`，因此切换书稿时统一取消。
    /// 令牌用于标识任务归属：旧任务收尾时仅清理匹配的登记项。
    @ObservationIgnored private var worldTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]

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

    /// 进入后台或失去活跃状态前，将防抖窗口内未保存的编辑内容立即写盘。
    ///
    /// iOS 切入后台可能立即终止进程，2 秒防抖延迟可能导致未落盘内容丢失。
    /// 此处等待写盘完成后再行返回，确保数据完整持久化。
    func flushDirtySessions() async {
        for session in sessions.values
        where session.isDirty || session.hasPendingNarrativeSave {
            await session.saveNowAndWait()
        }
    }

    /// 同步向系统申请后台执行时间，再异步把所有脏会话写盘。
    ///
    /// `beginBackgroundTask` 必须在 `scenePhase == .background` 回调中同步注册，
    /// 不能推迟到异步 `Task` 内，否则系统可能在任务启动前即挂起进程导致数据丢失。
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

    /// 仅保留指定书稿的会话缓存。切换书稿时调用；非目标书稿先持久化落盘再释放内存，
    /// 避免多个大篇幅书稿同时常驻内存，防止旧会话的延迟保存覆盖新数据。
    func trimSessionCache(keeping keepIDs: Set<String>) async {
        let evicted = sessions.keys.filter { !keepIDs.contains($0) }
        for id in evicted {
            guard let session = sessions[id] else { continue }
            if session.isDirty || session.hasPendingNarrativeSave {
                await session.saveNowAndWait()
            }
            sessions.removeValue(forKey: id)
        }
    }

    // MARK: - 世界任务

    /// 登记运行中的世界任务；同书目同一时刻仅允许单项任务。
    ///
    /// 返回的令牌交给收尾方：任务结束时用同一个令牌调用 `finishWorldTask`，
    /// 只会清掉自己那一条登记，不会误清同一本书后来新起任务。
    @discardableResult
    func registerWorldTask(_ task: Task<Void, Never>, for projectID: String) -> UUID {
        worldTasks[projectID]?.task.cancel()
        let token = UUID()
        worldTasks[projectID] = (token, task)
        return token
    }

    /// 任务收尾：只有令牌与登记一致时才移除。
    func finishWorldTask(for projectID: String, token: UUID) {
        guard worldTasks[projectID]?.token == token else { return }
        worldTasks[projectID] = nil
    }

    /// 切书/删书时取消该项目在跑的世界任务。
    func cancelWorldTask(for projectID: String) {
        worldTasks[projectID]?.task.cancel()
        worldTasks[projectID] = nil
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
            sessions[p.id] = session
            return p
        } catch {
            // 写入未完全成功时清理新建目录，防止启动时出现空书稿条目。
            try? fileStore.deleteProject(p.id)
            errorMessage = "创建失败：\(error.localizedDescription)"
            return nil
        }
    }

    func openSession(for project: Project) -> ProjectSession {
        if let existing = sessions[project.id] {
            return existing
        }
        let decoded = decodedPayload(
            fileStore.loadPayloadState(project.id),
            project: project
        )
        let session = attachSaveErrorHandler(ProjectSession(
            project: project,
            payload: decoded.payload,
            store: fileStore,
            readOnly: decoded.readOnly
        ))
        sessions[project.id] = session
        return session
    }

    /// 已经解码过的会话。RootView 用它决定要不要显示加载态。
    func cachedSession(for projectID: String) -> ProjectSession? {
        sessions[projectID]
    }

    /// 若目标项目当前已打开会话且正文已在内存中，返回其内存最新正文（不触发主线程全本分页解密）。
    func loadedSessionManuscriptIfAvailable(for projectID: String) -> String? {
        guard let session = sessions[projectID], !session.canReadByPage else { return nil }
        return session.payload.manuscript
    }

    /// 后台解码整份 payload 再建会话。
    ///
    /// 大体量 JSON 解码置于后台异步执行以避免阻塞主线程渲染；
    /// 界面先行展示骨架屏与加载状态。
    func openSessionAsync(for project: Project) async -> ProjectSession {
        if let existing = sessions[project.id] {
            return existing
        }
        let store = fileStore
        let id = project.id
        let loaded = await Task.detached(priority: .userInitiated) {
            store.loadPayloadState(id)
        }.value

        if let existing = sessions[project.id] {
            return existing
        }
        let decoded = decodedPayload(loaded, project: project)
        let session = attachSaveErrorHandler(ProjectSession(
            project: project,
            payload: decoded.payload,
            store: fileStore,
            readOnly: decoded.readOnly
        ))
        sessions[project.id] = session
        return session
    }

    /// 会话落盘失败统一冒泡到全局错误条。
    private func attachSaveErrorHandler(_ session: ProjectSession) -> ProjectSession {
        session.onSaveError = { [weak self] message in
            self?.errorMessage = message
        }
        return session
    }

    /// 缺失按新书处理；损坏按只读处理并上屏原因，避免用空 payload 覆盖原文件。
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
        guard let idx = projects.firstIndex(where: { $0.id == project.id }) else { return }
        var p = projects[idx]
        mutate(&p)
        projects[idx] = p
        persistProject(p)
        sessions[p.id]?.project = p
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

    /// 轻提示，附可选操作（如「撤销」）。
    func showToast(_ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        toastActionTitle = actionTitle
        toastAction = action
        toast = text
    }

    /// 移入回收站（写入 `trashedAt` 时间戳，非立即物理删除）。
    func trash(_ project: Project) {
        guard let idx = projects.firstIndex(where: { $0.id == project.id }) else { return }
        cancelWorldTask(for: project.id)
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        var p = projects[idx]
        p.trashedAt = Date()
        projects[idx] = p
        persistProject(p)
        sessions[project.id] = nil
    }

    func restore(_ project: Project) {
        updateProject(project) { $0.trashedAt = nil }
    }

    func deleteForever(_ project: Project) {
        cancelWorldTask(for: project.id)
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        do {
            try fileStore.deleteProject(project.id)
        } catch {
            errorMessage = "删除失败：\(error.localizedDescription)"
            return
        }
        sessions[project.id] = nil
        reload()
    }

    /// 重置指定书目的设定、剧情、规则与对话状态，正文与章节保持不变。
    func resetBookState(_ project: Project) {
        cancelWorldTask(for: project.id)
        CommitCoordinator.cancelPendingSync(projectID: project.id)
        let session = openSession(for: project)
        session.resetBookState()
        touch(project)
        toast = "已重置「\(project.shelfTitle)」"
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
            payload.sceneBoundaryOffset = nil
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
            let sourceWorkspace: NarrativeState?
            if let live = session.narrativeState {
                sourceWorkspace = live
            } else if case .loaded(let stored) = fileStore.narrative.loadWorkspaceState(projectID: project.id) {
                sourceWorkspace = stored
            } else {
                sourceWorkspace = nil
            }
            if var clonedWorkspace = sourceWorkspace {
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
                try fileStore.narrative.saveWorkspace(clonedWorkspace, previous: nil, projectID: copy.id)
            }
            reload()
            return copy
        } catch {
            try? fileStore.deleteProject(copy.id)
            errorMessage = "创建分支失败：\(error.localizedDescription)"
            return project
        }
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

    /// 返回服务商绑定的钥匙串账号：具名服务端点各自独立存储 Key。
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

    /// 是否已配置任一有效 Key 或本地免 Key 服务。
    var hasAnyAPIKey: Bool {
        _ = apiKeyRevision
        return settings.providers.contains { !$0.requiresAPIKey || !apiKey(for: $0).isEmpty }
    }

    /// 判断服务商是否已启用且已填齐地址、模型与凭据（本地回环端点免 Key）。
    func isProviderConfigured(_ provider: ProviderSetting) -> Bool {
        _ = apiKeyRevision
        guard provider.enabled else { return false }
        let base = provider.wireBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = provider.resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        return !base.isEmpty && !model.isEmpty && (!provider.requiresAPIKey || !key.isEmpty)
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
        setAPIKey("", for: provider)
        if settings.activeProviderID == provider.id {
            settings.activeProviderID = settings.providers.first?.id ?? ""
        }
        if settings.narrativeSyncProviderID == provider.id {
            settings.narrativeSyncProviderID = ""
        }
        saveSettings()
    }

    /// 供应方列表变化（新增/覆盖）后把缓存补齐。已有缓存不重复读钥匙串。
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
        apiKeyCache[provider.id] = "mock-key"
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

    private func client(for provider: ProviderSetting?) throws -> any LLMClient {
        try makeClient(for: provider)
    }
}

