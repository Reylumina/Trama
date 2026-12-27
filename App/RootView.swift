import CoreModelKit
import SwiftUI

/// 根容器：五个一级 Tab，共享「当前书稿」选择。
///
/// 书架作为弹层（`LibraryView` sheet）呈现，Tab 栏仅展示当前书稿标题与切换入口。
struct RootView: View {
    /// 上次打开的书。冷启动直接回到上次书稿。
    static let activeProjectKey = AppStorageKey.activeProjectID

    static var launchDestination: AppDestination {
        AppDestination(rawValue: LaunchArguments.initialTab ?? "") ?? .compose
    }

    static var launchProjectID: String? {
        let id = PreferencesStore.shared.activeProjectID(forKey: activeProjectKey)
        return id.isEmpty ? nil : id
    }

    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

    /// 当前一级 Tab；可用启动参数 `-initialTab` 覆盖（供截图流水线使用）。
    @State private var destination: AppDestination = RootView.launchDestination
    @State private var session: ProjectSession?
    @State private var libraryVisible = false
    @State private var resetNarrativeAlertVisible = false

    /// 当前书稿 ID 以 `store.sessionRegistry.activeProjectID` 为准。
    private var activeProjectID: String? {
        store.sessionRegistry.activeProjectID
    }

    private func selectActiveProject(_ id: String?) {
        let oldValue = store.sessionRegistry.activeProjectID
        store.sessionRegistry.activeProjectID = id
        PreferencesStore.shared.setActiveProjectID(id, forKey: Self.activeProjectKey)
        if let oldValue, oldValue != id {
            store.sessionRegistry.cancelWorldTask(for: oldValue)
        }
    }

    /// 书稿已选中但会话尚未解码完成。此时不显示空状态，避免切换书稿时闪烁。
    private var openingBook: Bool {
        activeProject != nil && session == nil
    }

    private var activeProject: Project? {
        guard let id = activeProjectID else { return nil }
        // 回收站里的项目不再算「当前书稿」。
        return store.projects.first { $0.id == id && !$0.isTrashed }
    }

    var body: some View {
        TabView(selection: $destination) {
            tabContent
        }
        .minimizeTabBarOnScroll()
        .onAppear(perform: handleAppear)
        .task(id: activeProjectID) {
            await handleActiveProjectChange()
        }
        .onChange(of: activeProject?.id) { _, newValue in
            // 当前书移入回收站或被永久删除时，task(id:) 不会因同一 id 重跑。
            guard newValue == nil, activeProjectID != nil else { return }
            session = nil
            selectActiveProject(store.activeProjects.first?.id)
        }
        .onChange(of: scenePhase) { _, phase in
            // 应用进入后台时立即向系统申请后台时间，再将未保存的编辑落盘。
            if phase == .background {
                store.sessionRegistry.beginBackgroundFlush()
            }
        }
        // 「界面动画帧率」开启时禁用该事务内的界面动画。
        .transaction { transaction in
            if store.settings.limitAnimationFrameRate {
                transaction.disablesAnimations = true
            }
        }
        .sheet(isPresented: $libraryVisible) {
            librarySheet
        }
        .overlay(alignment: .bottom) {
            toastAndErrorOverlays(isError: false)
        }
        .overlay {
            toastAndErrorOverlays(isError: true)
        }
        .alert("重建叙事状态？", isPresented: $resetNarrativeAlertVisible) {
            Button("取消", role: .cancel) {}
            Button("重建", role: .destructive) {
                session?.narrative.resetCorruptedState()
            }
        } message: {
            Text("将丢弃损坏的叙事文件并重新建立空白叙事状态。正文与对话记录不受影响。")
        }
        // 「正在打开书稿…」仅在各 Tab 内显示占位，不另加全屏浮层。
        .themeAnimation(Theme.motionLayout, value: store.feedback.toast)
    }

    // MARK: - 主视图拆分

    @TabContentBuilder<AppDestination>
    private var tabContent: some TabContent<AppDestination> {
        Tab(AppDestination.compose.rawValue, systemImage: AppDestination.compose.symbol, value: .compose) {
            tabStack(activeProject?.title ?? "创作") { composeScreen } toolbar: { projectToolbar }
        }

        Tab(AppDestination.reader.rawValue, systemImage: AppDestination.reader.symbol, value: .reader) {
            tabStack(activeProject?.title ?? "阅读") { readerScreen } toolbar: { projectToolbar }
        }

        Tab(AppDestination.world.rawValue, systemImage: AppDestination.world.symbol, value: .world) {
            tabStack("世界") { worldScreen } toolbar: { projectToolbar }
        }

        Tab(AppDestination.universe.rawValue, systemImage: AppDestination.universe.symbol, value: .universe) {
            tabStack("宇宙") {
                UniversePane(store: store, session: session)
                    .id(session?.project.id ?? "universe-no-book")
            }
        }

        // SettingsView 自带 NavigationStack，外层直接挂载以避免双重导航栏。
        Tab(AppDestination.settings.rawValue, systemImage: AppDestination.settings.symbol, value: .settings) {
            SettingsView(store: store)
        }
    }

    private func handleAppear() {
        if activeProjectID == nil {
            selectActiveProject(RootView.launchProjectID ?? store.activeProjects.first?.id)
        }
        #if DEBUG
        if LaunchArguments.opensLibrary {
            libraryVisible = true
        }
        #endif
    }

    private func handleActiveProjectChange() async {
        guard let project = activeProject else {
            session = nil
            if activeProjectID != nil {
                selectActiveProject(nil)
            }
            await store.sessionRegistry.trimCache(keeping: [])
            // 上次打开的书已删除或移入回收站时，自动切换到最近一本。
            if let fallback = store.activeProjects.first {
                selectActiveProject(fallback.id)
            }
            return
        }
        if let cached = store.sessionRegistry.session(for: project.id) {
            session = cached
            await store.sessionRegistry.trimCache(keeping: [project.id])
            return
        }
        session = nil
        let loaded = await store.openSessionAsync(for: project)
        guard !Task.isCancelled else { return }
        session = loaded
        await store.sessionRegistry.trimCache(keeping: [project.id])
    }

    private var librarySheet: some View {
        NavigationStack {
            LibraryView(
                store: store,
                activeProjectID: activeProjectID,
                onOpen: { project in
                    selectActiveProject(project.id)
                    libraryVisible = false
                    // 从书架打开书稿时，默认进入「创作」页。
                    destination = .compose
                },
                onOpenSettings: {
                    libraryVisible = false
                    destination = .settings
                },
                onResetProject: { store.resetBookState($0) }
            )
        }
        // sheet 会遮挡根视图的 toast，书架及子页（如回收站）的操作提示
        // 需在此层显示。
        .sheetToast()
    }

    @ViewBuilder
    private func toastAndErrorOverlays(isError: Bool) -> some View {
        if isError, let error = store.feedback.errorMessage {
            ErrorBanner(message: error) { store.feedback.errorMessage = nil }
                .glassStack()
        } else if !isError, let toast = store.feedback.toast {
            ToastPresenter(toast: toast, bottomPadding: Theme.Spacing.xxl * 2)
                .glassStack()
        }
    }

    // MARK: - Tab 外壳

    /// 一级 Tab 共用的导航外壳：导航栈、页面底色、内联标题、统一工具栏。
    private func tabStack<Content: View, Toolbar: ToolbarContent>(
        _ title: String,
        @ViewBuilder content: () -> Content,
        @ToolbarContentBuilder toolbar: () -> Toolbar
    ) -> some View {
        NavigationStack {
            content()
                .safeAreaInset(edge: .top, spacing: 0) {
                    narrativeCorruptionBanner
                }
                .pageBackground()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar() }
        }
    }

    /// 无工具栏的 Tab（宇宙页）使用的重载。
    private func tabStack<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack {
            content()
                .safeAreaInset(edge: .top, spacing: 0) {
                    narrativeCorruptionBanner
                }
                .pageBackground()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var narrativeCorruptionBanner: some View {
        if let session, session.narrative.isCorrupted {
            corruptionBannerRow
                .padding(.horizontal, Theme.Spacing.m)
                .padding(.vertical, Theme.Spacing.s)
                .background(.regularMaterial)
                .overlay(alignment: .bottom) { Divider() }
        }
    }

    private var corruptionBannerRow: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(Theme.labelSmall)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("叙事数据损坏，当前修改不会自动保存")
                    .font(Theme.labelSmall.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("请从备份恢复，或重建叙事状态以恢复保存。")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("重建") { resetNarrativeAlertVisible = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    // MARK: - 各 Tab 的内容

    @ViewBuilder
    private var composeScreen: some View {
        if let session, activeProject != nil {
            WriterPane(session: session)
                // 切换书稿时重置创作页状态，避免沿用上一书稿的可见窗口与输入状态。
                .id(session.project.id)
        } else if openingBook {
            openingPlaceholder
        } else {
            EmptyStateView(
                symbol: "square.and.pencil",
                title: "请选择或新建书稿",
                actionTitle: "打开书架",
                isPrimaryAction: true,
                action: { libraryVisible = true }
            )
        }
    }

    @ViewBuilder
    private var readerScreen: some View {
        if let session, activeProject != nil {
            ReaderPane(session: session)
                // 切换书稿时重置阅读页状态，避免沿用上一书稿的滚动位置与面板。
                .id(session.project.id)
        } else if openingBook {
            openingPlaceholder
        } else {
            EmptyStateView(
                symbol: "book.pages",
                title: "还没有选中书稿",
                actionTitle: "打开书架",
                isPrimaryAction: true,
                action: { libraryVisible = true }
            )
        }
    }

    @ViewBuilder
    private var worldScreen: some View {
        if let session, activeProject != nil {
            WorldPane(session: session)
                // 切换书稿时重置世界页状态：刷新任务、状态行及打开的编辑器均属于上一书稿。
                .id(session.project.id)
        } else if openingBook {
            openingPlaceholder
        } else {
            EmptyStateView(
                symbol: "point.3.connected.trianglepath.dotted",
                title: "还没有选中书稿",
                actionTitle: "打开书架",
                isPrimaryAction: true,
                action: { libraryVisible = true }
            )
        }
    }

    /// 书稿已选中但会话尚未解码完成时的加载占位，避免空状态闪烁。
    private var openingPlaceholder: some View {
        VStack(spacing: Theme.Spacing.s) {
            ProgressView()
            Text("正在打开书稿…")
                .font(Theme.metadata)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var projectToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                libraryVisible = true
            } label: {
                // 工具栏仅放置「返回书架」按钮，书名已在 navigationTitle 中显示。
                Label("书架", systemImage: "books.vertical")
                    .font(Font.subheadline)
            }
        }
        // 自动保存不显示右上角转圈，避免与页面内状态行重复。
    }

}
