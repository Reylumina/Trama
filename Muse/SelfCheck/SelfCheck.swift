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
            SelfCheckRunner.check("promptBuilder.all") {
                let failures = PromptBuilderChecks.run()
                try SelfCheckRunner.expect(failures.isEmpty, failures.joined(separator: "\n"))
                return "提示词装配自检通过"
            }
            SelfCheckRunner.check("archive.all") {
                let failures = ArchiveChecks.run()
                try SelfCheckRunner.expect(failures.isEmpty, failures.joined(separator: "\n"))
                return "存档往返与恢复自检通过"
            }
        }
    }
}
#endif
