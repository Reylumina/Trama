#if DEBUG
import Foundation

/// Trama 与 Muse 共用的 Debug 集成自检运行器（`-runSelfCheck`）。
///
/// 支持 `-only=prefix1,prefix2` 多前缀过滤、`-list` 枚举用例、单用例耗时统计与末尾集中失败摘要。
enum SelfCheckRunner {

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
        throw Failure(
            message: "[\(file):\(line)] \(prefix)actual=\(String(describing: actual)) expected=\(String(describing: expected))"
        )
    }

    static func expectThrows<E: Error>(
        _ errorType: E.Type = E.self,
        _ message: @autoclosure () -> String,
        _ body: () throws -> some Any,
        validate: ((E) throws -> Void)? = nil,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        do {
            _ = try body()
        } catch let error as E {
            try validate?(error)
            return
        } catch {
            throw Failure(
                message: "[\(file):\(line)] \(message()) — expected error \(E.self), actual=\(error)"
            )
        }
        throw Failure(message: "[\(file):\(line)] \(message()) — did not throw \(E.self)")
    }

    static func withTempDirectory<T>(
        _ prefix: String = "selfcheck",
        _ body: (URL) throws -> T
    ) throws -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try body(root)
    }

    @MainActor
    static func withTempDirectory<T>(
        _ prefix: String = "selfcheck",
        _ body: @MainActor (URL) async throws -> T
    ) async throws -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try await body(root)
    }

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
    static func runSuite(_ body: () -> Void) -> Int32 {
        PayloadCipher.useSelfCheckKey()
        activeReport = RunReport(lines: ["=== SelfCheck ==="])
        defer { activeReport = RunReport() }

        let started = Date()
        body()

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
