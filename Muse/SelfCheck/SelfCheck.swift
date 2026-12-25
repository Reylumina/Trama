#if DEBUG
import Foundation

/// Debug 启动参数 `-runSelfCheck` 的自检入口。
enum SelfCheck {
    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    static func run() -> Int32 {
        PayloadCipher.useSelfCheckKey()
        var failures: [String] = []
        failures.append(contentsOf: RecallChecks.run())
        failures.append(contentsOf: PromptBuilderChecks.run())
        failures.append(contentsOf: ArchiveChecks.run())

        if failures.isEmpty {
            print("[SELF CHECK] ALL PASS")
            fflush(stdout)
            return 0
        }
        for failure in failures {
            print("[SELF CHECK] FAIL: \(failure)")
        }
        print("[SELF CHECK] \(failures.count) FAILED")
        fflush(stdout)
        return 1
    }
}
#endif
