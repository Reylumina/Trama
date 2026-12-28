import Combine
import CoreLLMKit
import CoreModelKit
import SwiftUI
import UIKit

@main
struct TramaApp: App {
    @State private var store: AppStore?

    init() {
        StorageRuntime.configure(
            StorageRuntimeConfig(
                keychainAPIKeyService: AppRuntimeIdentity.keychainAPIKeyService,
                keychainPayloadService: AppRuntimeIdentity.keychainPayloadService,
                payloadCipherMagic: AppRuntimeIdentity.payloadCipherMagic,
                storageDirectoryName: AppRuntimeIdentity.storageDirectoryName,
                unsupportedArchiveMessage: AppRuntimeIdentity.unsupportedArchiveMessage,
                exportBackupDataLabel: AppRuntimeIdentity.exportBackupDataLabel
            )
        )
        BackgroundExecution.register(UIKitBackgroundExecutionProvider())

        #if DEBUG
        if SelfCheck.isRequested {
            _store = State(initialValue: nil)
            return
        }
        let mockStream = LaunchArguments.mockStream
        #else
        let mockStream = false
        #endif

        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let thinkingCache = ModelThinkingCache(
            fileURL: cacheDirectory.appendingPathComponent(AppRuntimeIdentity.thinkingCacheFileName)
        )
        let prefix = AppRuntimeIdentity.sessionKeyPrefix
        let environment = LLMTransportEnvironment(
            executor: URLSessionLLMHTTPExecutor.shared,
            sessionStore: PreferencesStore.shared,
            sessionKeyBuilder: { "\(prefix)\($0)" },
            thinkingCache: thinkingCache
        )
        _store = State(
            initialValue: AppStore(
                environment: environment,
                installMockProvider: mockStream
            )
        )
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if SelfCheck.isRequested {
                // CI 通过 `-runSelfCheck` 启动纯逻辑自检，结果写入日志后退出。
                Color.clear
                    .task {
                        let code = await SelfCheck.run()
                        exit(code)
                    }
            } else if let store {
                mainContent(store: store)
            }
#else
            if let store {
                mainContent(store: store)
            }
#endif
        }
    }

    @ViewBuilder
    private func mainContent(store: AppStore) -> some View {
        RootAppearanceHost(store: store)
    }
}

/// 隔离主题与外观属性读取，避免修改温度等无关设置时触发整个 `WindowGroup` 重算。
private struct RootAppearanceHost: View {
    let store: AppStore

    var body: some View {
        let palette = EditorialPalette.palette(for: store.settings.lightPaperTheme)
        RootView()
            .environment(store)
            .environment(\.editorialPalette, palette)
            .tint(palette.accent)
            .preferredColorScheme(store.settings.theme.colorScheme)
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.didReceiveMemoryWarningNotification
                )
            ) { _ in
                store.handleMemoryWarning()
            }
    }
}
