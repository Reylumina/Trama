import CoreLLMKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 运行时自检入口：通过 `-runSelfCheck` 启动参数执行纯业务逻辑断言并输出 PASS/FAIL。
enum SelfCheck {

    static var isRequested: Bool {
        LaunchArguments.runsSelfCheck
    }

    struct Failure: Error {
        let message: String
    }

    private static let filterPrefix: String? = {
        ProcessInfo.processInfo.arguments
            .first(where: { $0.hasPrefix("-only=") })
            .map { String($0.dropFirst(6)) }
    }()

    private struct RunReport {
        var lines: [String] = []
        var failureCount = 0

        mutating func recordPass(_ name: String, detail: String) {
            lines.append("PASS  \(name)  \(detail)")
        }

        mutating func recordFailure(_ name: String, message: String) {
            failureCount += 1
            lines.append("FAIL  \(name)  \(message)")
        }
    }

    private final class AsyncOutcomeBox {
        var result: Result<String, Error>?
    }

    private static var activeReport = RunReport()

    static func check(_ name: String, _ body: () throws -> String) {
        if let prefix = filterPrefix, !name.hasPrefix(prefix) { return }
        do {
            activeReport.recordPass(name, detail: try body())
        } catch let failure as Failure {
            activeReport.recordFailure(name, message: failure.message)
        } catch {
            activeReport.recordFailure(name, message: error.localizedDescription)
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
    static func checkAsync(
        _ name: String,
        _ body: @escaping @MainActor () async throws -> String
    ) {
        if let prefix = filterPrefix, !name.hasPrefix(prefix) { return }
        let box = AsyncOutcomeBox()
        Task { @MainActor in
            do {
                box.result = .success(try await body())
            } catch {
                box.result = .failure(error)
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while box.result == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        guard let result = box.result else {
            activeReport.recordFailure(name, message: "等待主线程回调超时")
            return
        }
        switch result {
        case .success(let detail):
            activeReport.recordPass(name, detail: detail)
        case .failure(let error):
            let message = (error as? Failure)?.message ?? error.localizedDescription
            activeReport.recordFailure(name, message: message)
        }
    }

    @MainActor
    static func run() -> Int32 {
        #if DEBUG
        PayloadCipher.useSelfCheckKey()
        #endif
        activeReport = RunReport(lines: ["=== SelfCheck ==="])
        defer { activeReport = RunReport() }

        runSessionAndPayloadChecks()
        runArchiveAndStoreChecks()
        runWorldAndWriterChecks()

        let failureCount = activeReport.failureCount
        activeReport.lines.append("=== \(failureCount == 0 ? "ALL PASS" : "\(failureCount) FAILED") ===")
        for line in activeReport.lines { print(line) }
        fflush(stdout)
        return failureCount == 0 ? 0 : 1
    }
}
#endif
