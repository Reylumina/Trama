import Combine
import CoreLLMKit
import CoreModelKit
import SwiftUI
import UIKit

@main
struct TramaApp: App {
    @State private var store: AppStore = {
        #if DEBUG
        let mockStream = LaunchArguments.mockStream
        #else
        let mockStream = false
        #endif
        return AppStore(installMockProvider: mockStream)
    }()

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
        LLMHTTPTransport.register(URLSessionLLMHTTPExecutor.shared)
        ProviderSession.register(UserDefaultsProviderSessionStore.shared)
        ProviderSession.configure(keyBuilder: AppStorageKey.providerSessionID)
        ModelThinkingCache.configure(
            fileName: AppRuntimeIdentity.thinkingCacheFileName,
            queueLabel: AppRuntimeIdentity.thinkingCacheQueueLabel
        )
        BackgroundExecution.register(UIKitBackgroundExecutionProvider())
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if SelfCheck.isRequested {
                // CI 通过 `-runSelfCheck` 参数启动执行纯逻辑自检，将结果输出至日志后退出。
                Color.clear
                    .onAppear {
                        let code = SelfCheck.run()
                        exit(code)
                    }
            } else {
                mainContent
            }
#else
            mainContent
#endif
        }
    }

    @ViewBuilder
    private var mainContent: some View {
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

