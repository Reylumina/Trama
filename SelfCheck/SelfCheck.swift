#if DEBUG
import Foundation

/// Trama iOS 宿主集成自检入口（`-runSelfCheck`）；纯核心逻辑单测在 `Packages/TramaCore/Tests`。
enum SelfCheck {
    typealias Failure = SelfCheckRunner.Failure

    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    @MainActor
    static func check(_ name: String, _ body: () throws -> String) {
        SelfCheckRunner.check(name, body)
    }

    @MainActor
    static func checkAsync(
        _ name: String,
        _ body: @escaping @MainActor () async throws -> String
    ) {
        SelfCheckRunner.checkAsync(name, body)
    }

    static func expect(
        _ condition: Bool,
        _ message: @autoclosure () -> String,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        try SelfCheckRunner.expect(condition, message(), file: file, line: line)
    }

    static func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        try SelfCheckRunner.expectEqual(actual, expected, message(), file: file, line: line)
    }

    @MainActor
    static func run() -> Int32 {
        SelfCheckRunner.runSuite {
            runSessionAndPayloadChecks()
            runArchiveAndStoreChecks()
            runWorldAndWriterChecks()
            runContextEngineChecks()
            runNarrativeChecks()
            runNarrativeCacheAndToolsChecks()
            runNarrativeLedgersAndMemoryChecks()
            runNarrativePersistenceAndEventsChecks()
            runNarrativeSyncAndPruningChecks()
            runNarrativeOrchestratorAndHygieneChecks()
            runNarrativeStyleAndRetrievalChecks()
        }
    }
}
#endif
