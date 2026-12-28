#if DEBUG
import Foundation

/// Trama iOS 宿主集成自检入口（`-runSelfCheck`）；纯核心逻辑单测在 `Packages/TramaCore/Tests`。
enum SelfCheck {
    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    @MainActor
    static func run() async -> Int32 {
        var cases: [SelfCheckRunner.CheckCase] = []
        cases.append(contentsOf: sessionAndPayloadCases())
        cases.append(contentsOf: archiveAndStoreCases())
        cases.append(contentsOf: worldAndWriterCases())
        cases.append(contentsOf: narrativeStoreCases())
        cases.append(contentsOf: narrativeCacheAndToolCases())
        cases.append(contentsOf: narrativeLedgerAndMemoryCases())
        cases.append(contentsOf: narrativePersistenceAndEventCases())
        cases.append(contentsOf: narrativeSyncAndPruningCases())
        cases.append(contentsOf: narrativeOrchestratorAndHygieneCases())
        return await SelfCheckRunner.runSuite(cases)
    }
}
#endif
