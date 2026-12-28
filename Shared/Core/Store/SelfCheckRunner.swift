#if DEBUG
import Foundation

/// Trama 与 Muse 共用的 Debug 集成自检运行器（`-runSelfCheck`）。
///
/// 支持 `-only=prefix1,prefix2` 多前缀过滤、`-list` 枚举用例、并发/串行隔离车道、
/// 单用例耗时统计与末尾集中失败摘要。
enum SelfCheckRunner {

    struct Failure: Error, Sendable {
        let message: String
    }

    enum ExecutionLane: Sendable {
        case concurrent
        case mainActor
        case serialKeychain
        case serialUserDefaults
    }

    struct CheckCase: Sendable {
        enum Body: Sendable {
            case concurrent(@Sendable () async throws -> String)
            case mainActor(@MainActor () async throws -> String)
        }

        let name: String
        let lane: ExecutionLane
        let body: Body

        static func concurrent(
            _ name: String,
            _ body: @escaping @Sendable () async throws -> String
        ) -> CheckCase {
            CheckCase(name: name, lane: .concurrent, body: .concurrent(body))
        }

        static func mainActor(
            _ name: String,
            lane: ExecutionLane = .mainActor,
            _ body: @escaping @MainActor () async throws -> String
        ) -> CheckCase {
            precondition(lane != .concurrent, "mainActor case cannot use .concurrent lane")
            return CheckCase(name: name, lane: lane, body: .mainActor(body))
        }
    }

    private struct CheckOutcome: Sendable {
        let name: String
        let line: String
        let failed: Bool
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

    static func expect(
        _ condition: Bool,
        _ message: @autoclosure () -> String,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws(Failure) {
        if !condition {
            throw Failure(message: "[\(file):\(line)] \(message())")
        }
    }

    static func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws(Failure) {
        guard actual != expected else { return }
        let label = message()
        let prefix = label.isEmpty ? "" : "\(label) — "
        throw Failure(
            message: "[\(file):\(line)] \(prefix)actual=\(String(describing: actual)) expected=\(String(describing: expected))"
        )
    }

    static func expectUnwrap<T>(
        _ value: T?,
        _ message: @autoclosure () -> String,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws(Failure) -> T {
        guard let value else {
            throw Failure(message: "[\(file):\(line)] \(message())")
        }
        return value
    }

    static func expectThrows<E: Error>(
        _ errorType: E.Type = E.self,
        _ message: @autoclosure () -> String,
        _ body: () throws -> some Any,
        validate: ((E) throws -> Void)? = nil,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws(Failure) {
        do {
            _ = try body()
        } catch let error as E {
            if let validate {
                do {
                    try validate(error)
                } catch let failure as Failure {
                    throw failure
                } catch {
                    throw Failure(message: "[\(file):\(line)] \(message()) — validate failed: \(error)")
                }
            }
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

    private static func formatOutcome(name: String, started: Date, result: Result<String, any Error>) -> CheckOutcome {
        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        switch result {
        case .success(let detail):
            return CheckOutcome(
                name: name,
                line: "PASS  \(name)  [\(elapsedMs)ms]  \(detail)",
                failed: false
            )
        case .failure(let error):
            let message = (error as? Failure)?.message ?? error.localizedDescription
            return CheckOutcome(
                name: name,
                line: "FAIL  \(name)  [\(elapsedMs)ms]  \(message)",
                failed: true
            )
        }
    }

    private static func runConcurrent(_ name: String, _ body: @Sendable () async throws -> String) async -> CheckOutcome {
        let started = Date()
        do {
            return formatOutcome(name: name, started: started, result: .success(try await body()))
        } catch {
            return formatOutcome(name: name, started: started, result: .failure(error))
        }
    }

    @MainActor
    private static func runMainActor(_ name: String, _ body: @MainActor () async throws -> String) async -> CheckOutcome {
        let started = Date()
        do {
            return formatOutcome(name: name, started: started, result: .success(try await body()))
        } catch {
            return formatOutcome(name: name, started: started, result: .failure(error))
        }
    }

    @MainActor
    static func runSuite(_ cases: [CheckCase]) async -> Int32 {
        PayloadCipher.useSelfCheckKey()
        let selected = cases.filter { matchesFilter($0.name) }
        var lines = ["=== SelfCheck ==="]

        if selected.isEmpty {
            let filterLabel = filterPrefixes.isEmpty ? "<none>" : filterPrefixes.joined(separator: ",")
            let entry = "FAIL  runner.selection  [0ms]  未匹配到任何自检用例（-only=\(filterLabel)）"
            lines.append(entry)
            lines.append("--- FAILURES (1) ---")
            lines.append(entry)
            lines.append("SUMMARY  passed=0  failed=1  elapsed=0ms")
            lines.append("=== 1 FAILED ===")
            for line in lines { print(line) }
            fflush(nil)
            return 1
        }

        if listOnly {
            for checkCase in selected {
                lines.append("CASE  \(checkCase.name)")
            }
            lines.append("LISTED  count=\(selected.count)")
            for line in lines { print(line) }
            fflush(nil)
            return 0
        }

        let started = Date()
        var outcomes = Array<CheckOutcome?>(repeating: nil, count: selected.count)

        let concurrentEntries = selected.enumerated().compactMap { index, checkCase -> (Int, String, @Sendable () async throws -> String)? in
            guard case .concurrent(let body) = checkCase.body else { return nil }
            return (index, checkCase.name, body)
        }
        let serialEntries = selected.enumerated().compactMap { index, checkCase -> (Int, String, @MainActor () async throws -> String)? in
            guard case .mainActor(let body) = checkCase.body else { return nil }
            return (index, checkCase.name, body)
        }

        if !concurrentEntries.isEmpty {
            await withTaskGroup(of: (Int, CheckOutcome).self) { group in
                for (index, name, body) in concurrentEntries {
                    group.addTask {
                        (index, await runConcurrent(name, body))
                    }
                }
                for await (index, outcome) in group {
                    outcomes[index] = outcome
                }
            }
        }

        for (index, name, body) in serialEntries {
            outcomes[index] = await runMainActor(name, body)
        }

        var passedCount = 0
        var failures: [String] = []
        for outcome in outcomes.compactMap({ $0 }) {
            lines.append(outcome.line)
            if outcome.failed {
                failures.append(outcome.line)
            } else {
                passedCount += 1
            }
        }

        let totalElapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let failureCount = failures.count
        if !failures.isEmpty {
            lines.append("--- FAILURES (\(failureCount)) ---")
            lines.append(contentsOf: failures)
        }
        lines.append("SUMMARY  passed=\(passedCount)  failed=\(failureCount)  elapsed=\(totalElapsedMs)ms")
        lines.append("=== \(failureCount == 0 ? "ALL PASS" : "\(failureCount) FAILED") ===")
        for line in lines { print(line) }
        fflush(nil)
        return failureCount == 0 ? 0 : 1
    }
}
#endif
