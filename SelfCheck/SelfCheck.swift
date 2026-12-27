import CoreLLMKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// iOS 宿主集成自检入口（`-runSelfCheck`）；纯核心逻辑单测统一在 `Packages/TramaCore/Tests`。
enum SelfCheck {

    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    struct Failure: Error {
        let message: String
    }

    private static let filterPrefixes: [String] = {
        guard let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-only=") }) else {
            return []
        }
        return arg.dropFirst(6)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }()

    private static let listOnly: Bool = ProcessInfo.processInfo.arguments.contains("-list")

    private static func matchesFilter(_ name: String) -> Bool {
        guard !filterPrefixes.isEmpty else { return true }
        return filterPrefixes.contains { name.hasPrefix($0) }
    }

    private struct RunReport {
        var lines: [String] = []
        var failures: [String] = []
        var passedCount = 0
        var failureCount = 0
        var executedCount: Int { passedCount + failureCount }

        mutating func recordPass(_ name: String, detail: String, elapsedMs: Int) {
            passedCount += 1
            lines.append("PASS  \(name)  [\(elapsedMs)ms]  \(detail)")
        }

        mutating func recordFailure(_ name: String, message: String, elapsedMs: Int) {
            failureCount += 1
            let entry = "FAIL  \(name)  [\(elapsedMs)ms]  \(message)"
            lines.append(entry)
            failures.append(entry)
        }
    }

    private final class AsyncOutcomeBox {
        var result: Result<String, Error>?
    }

    @MainActor
    private static var activeReport = RunReport()

    @MainActor
    static func check(_ name: String, _ body: () throws -> String) {
        guard matchesFilter(name) else { return }
        if listOnly {
            activeReport.passedCount += 1
            activeReport.lines.append("CASE  \(name)")
            return
        }
        let started = Date()
        do {
            let detail = try body()
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            activeReport.recordPass(name, detail: detail, elapsedMs: elapsedMs)
        } catch let failure as Failure {
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            activeReport.recordFailure(name, message: failure.message, elapsedMs: elapsedMs)
        } catch {
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            activeReport.recordFailure(name, message: error.localizedDescription, elapsedMs: elapsedMs)
        }
    }

    static func expect(
        _ condition: Bool,
        _ message: @autoclosure () -> String,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        if !condition { throw Failure(message: "[\(file):\(line)] \(message())") }
    }

    static func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        guard actual != expected else { return }
        let label = message()
        let prefix = label.isEmpty ? "" : "\(label) — "
        throw Failure(message: "[\(file):\(line)] \(prefix)actual=\(String(describing: actual)) expected=\(String(describing: expected))")
    }

    /// 在 MainActor 任务中运行异步自检并泵主线程 RunLoop 等待完成（最多 15 秒）。
    @MainActor
    static func checkAsync(
        _ name: String,
        _ body: @escaping @MainActor () async throws -> String
    ) {
        guard matchesFilter(name) else { return }
        if listOnly {
            activeReport.passedCount += 1
            activeReport.lines.append("CASE  \(name)")
            return
        }
        let started = Date()
        let box = AsyncOutcomeBox()
        Task { @MainActor in
            do {
                box.result = .success(try await body())
            } catch {
                box.result = .failure(error)
            }
        }
        let deadline = started.addingTimeInterval(15)
        while box.result == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        guard let result = box.result else {
            activeReport.recordFailure(name, message: "等待主线程回调超时", elapsedMs: elapsedMs)
            return
        }
        switch result {
        case .success(let detail):
            activeReport.recordPass(name, detail: detail, elapsedMs: elapsedMs)
        case .failure(let error):
            let message = (error as? Failure)?.message ?? error.localizedDescription
            activeReport.recordFailure(name, message: message, elapsedMs: elapsedMs)
        }
    }

    @MainActor
    static func run() -> Int32 {
        #if DEBUG
        PayloadCipher.useSelfCheckKey()
        #endif
        activeReport = RunReport(lines: ["=== SelfCheck ==="])
        defer { activeReport = RunReport() }

        let started = Date()
        runSessionAndPayloadChecks()
        runArchiveAndStoreChecks()
        runWorldAndWriterChecks()

        let totalElapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        if activeReport.executedCount == 0 {
            let filterLabel = filterPrefixes.isEmpty ? "<none>" : filterPrefixes.joined(separator: ",")
            activeReport.recordFailure(
                "runner.selection",
                message: "未匹配到任何自检用例（-only=\(filterLabel)）",
                elapsedMs: totalElapsedMs
            )
        }

        let failureCount = activeReport.failureCount
        if !activeReport.failures.isEmpty {
            activeReport.lines.append("--- FAILURES (\(failureCount)) ---")
            activeReport.lines.append(contentsOf: activeReport.failures)
        }
        activeReport.lines.append(
            "SUMMARY  passed=\(activeReport.passedCount)  failed=\(failureCount)  elapsed=\(totalElapsedMs)ms"
        )
        activeReport.lines.append("=== \(failureCount == 0 ? "ALL PASS" : "\(failureCount) FAILED") ===")
        for line in activeReport.lines { print(line) }
        fflush(nil)
        return failureCount == 0 ? 0 : 1
    }
}
#endif
