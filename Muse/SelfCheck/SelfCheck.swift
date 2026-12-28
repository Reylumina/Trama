#if DEBUG
import Foundation

/// Muse iOS 宿主集成自检入口（`-runSelfCheck`）。
enum SelfCheck {
    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    @MainActor
    static func run() async -> Int32 {
        await SelfCheckRunner.runSuite(ArchiveChecks.cases())
    }
}
#endif
