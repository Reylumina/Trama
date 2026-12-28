#if DEBUG
import Foundation

/// Trama iOS 宿主集成自检入口（`-runSelfCheck`）；纯核心逻辑单测在 `Packages/TramaCore/Tests`。
enum SelfCheck {
    enum StoreStateError: Error {
        case notLoaded
    }

    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    @MainActor
    static func run() -> Int32 {
        SelfCheckRunner.runSuite {
            runSessionAndPayloadChecks()
            runArchiveAndStoreChecks()
            runWorldAndWriterChecks()
            runNarrativeChecks()
            runNarrativeCacheAndToolsChecks()
            runNarrativeLedgersAndMemoryChecks()
            runNarrativePersistenceAndEventsChecks()
            runNarrativeSyncAndPruningChecks()
            runNarrativeOrchestratorAndHygieneChecks()
        }
    }
}
#endif
