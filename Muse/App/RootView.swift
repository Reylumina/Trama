import CoreModelKit
import SwiftUI

/// 根容器：灵感、阅读与设置三个一级 Tab，共享当前书稿选择。
struct RootView: View {
    static let activeProjectKey = AppStorageKey.activeProjectID

    static var launchDestination: AppDestination {
        let raw = LaunchArguments.initialTab ?? ""
        if let exact = AppDestination(rawValue: raw) { return exact }
        if raw == "创作" { return .inspire }
        return .inspire
    }

    static var launchProjectID: String? {
        let id = PreferencesStore.shared.activeProjectID(forKey: activeProjectKey)
        return id.isEmpty ? nil : id
    }

    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

    @State private var destination: AppDestination = RootView.launchDestination
    @State private var activeProjectID: String? = RootView.launchProjectID
    @State private var session: ProjectSession?
    @State private var libraryVisible = false

    private var openingBook: Bool {
        activeProject != nil && session == nil
    }

    private var activeProject: Project? {
        guard let id = activeProjectID else { return nil }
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
        .onChange(of: activeProjectID) { _, newValue in
            store.sessionRegistry.activeProjectID = activeProject?.id ?? newValue
        }
        .onChange(of: activeProject?.id) { _, newValue in
            guard newValue == nil, activeProjectID != nil else { return }
            store.sessionRegistry.activeProjectID = nil
            session = nil
            activeProjectID = store.activeProjects.first?.id
        }
        .preferredColorScheme(store.settings.theme.colorScheme)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                store.sessionRegistry.beginBackgroundFlush()
            }
        }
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
        .themeAnimation(Theme.motionLayout, value: store.feedback.toast)
    }

    // MARK: - 主视图拆分

    @TabContentBuilder<AppDestination>
    private var tabContent: some TabContent<AppDestination> {
        Tab(AppDestination.inspire.rawValue, systemImage: AppDestination.inspire.symbol, value: .inspire) {
            tabStack(activeProject?.title ?? "灵感") { inspireScreen } toolbar: { projectToolbar }
        }

        Tab(AppDestination.reader.rawValue, systemImage: AppDestination.reader.symbol, value: .reader) {
            tabStack(activeProject?.title ?? "阅读") { readerScreen } toolbar: { projectToolbar }
        }

        Tab(AppDestination.settings.rawValue, systemImage: AppDestination.settings.symbol, value: .settings) {
            SettingsView(store: store)
        }
    }

    private func handleAppear() {
        if activeProjectID == nil {
            activeProjectID = store.activeProjects.first?.id
        }
        #if DEBUG
        if LaunchArguments.opensLibrary {
            libraryVisible = true
        }
        #endif
    }

    private func handleActiveProjectChange() async {
        guard let project = activeProject else {
            store.sessionRegistry.activeProjectID = nil
            session = nil
            PreferencesStore.shared.setActiveProjectID(nil, forKey: Self.activeProjectKey)
            await store.sessionRegistry.trimCache(keeping: [])
            if let fallback = store.activeProjects.first, activeProjectID != fallback.id {
                activeProjectID = fallback.id
            }
            return
        }
        store.sessionRegistry.activeProjectID = project.id
        PreferencesStore.shared.setActiveProjectID(project.id, forKey: Self.activeProjectKey)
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

    private func openProjectFromLibrary(_ project: Project) {
        activeProjectID = project.id
        libraryVisible = false
        // 从书架打开书稿时，设置页回到灵感页；已在阅读或灵感页则保持当前 Tab。
        if destination == .settings {
            destination = .inspire
        }
    }

    private var librarySheet: some View {
        NavigationStack {
            LibraryView(
                store: store,
                activeProjectID: activeProjectID,
                onOpen: openProjectFromLibrary,
                onOpenSettings: {
                    libraryVisible = false
                    destination = .settings
                }
            )
        }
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

    private func tabStack<Content: View, Toolbar: ToolbarContent>(
        _ title: String,
        @ViewBuilder content: () -> Content,
        @ToolbarContentBuilder toolbar: () -> Toolbar
    ) -> some View {
        NavigationStack {
            content()
                .pageBackground()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar() }
        }
    }

    @ViewBuilder
    private var inspireScreen: some View {
        if let session, activeProject != nil {
            WriterPane(session: session)
                .id(session.project.id)
        } else if openingBook {
            openingPlaceholder
        } else {
            EmptyStateView(
                symbol: "sparkles",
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
                .id(session.project.id)
        } else if openingBook {
            openingPlaceholder
        } else {
            EmptyStateView(
                symbol: "book.pages",
                title: "请选择或新建书稿",
                actionTitle: "打开书架",
                isPrimaryAction: true,
                action: { libraryVisible = true }
            )
        }
    }

    private var openingPlaceholder: some View {
        VStack(spacing: Theme.Spacing.s) {
            ProgressView()
            Text("正在打开书稿…")
                .font(Theme.metadata)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder
    private var projectToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                libraryVisible = true
            } label: {
                Label("书架", systemImage: "books.vertical")
                    .font(Font.subheadline)
            }
        }
    }
}
