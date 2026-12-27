#if DEBUG
import Foundation

/// Muse iOS 宿主集成自检入口（`-runSelfCheck`）。
enum SelfCheck {
    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    @MainActor
    static func run() -> Int32 {
        SelfCheckRunner.runSuite {
            PromptBuilderChecks.registerAll()
            ArchiveChecks.registerAll()
        }
    }
}
#endif
