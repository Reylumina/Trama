import CoreLLMKit
import CoreModelKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Apple 平台唯一薄 HTTP 适配器：通过 `URLSessionDataDelegate` 将分块数据零停顿桥接至 `LLMHTTPExecutor`。
final class URLSessionLLMHTTPExecutor: LLMHTTPExecutor {
    static let shared = URLSessionLLMHTTPExecutor()

    private let session: URLSession
    private let delegate: StreamSessionDelegate

    private init(configuration: URLSessionConfiguration = URLSessionLLMHTTPExecutor.makeDefaultConfiguration()) {
        let delegate = StreamSessionDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func invalidate() {
        session.finishTasksAndInvalidate()
    }

    private static func makeDefaultConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 900
        #if !os(Linux)
        config.waitsForConnectivity = false
        #endif
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 4
        return config
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.decoding("未获取到 HTTP 状态码")
        }
        return (data, http)
    }

    func bytes(
        for request: URLRequest
    ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier
        let delegate = self.delegate

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { responseContinuation in
                let (stream, continuation) = AsyncThrowingStream.makeStream(
                    of: Data.self,
                    throwing: Error.self
                )
                let bridge = StreamBridge(
                    stream: stream,
                    responseContinuation: responseContinuation,
                    dataContinuation: continuation
                )
                delegate.register(bridge, forTaskID: taskID)
                continuation.onTermination = { _ in
                    if let removed = delegate.remove(forTaskID: taskID) {
                        removed.cancelTask(task)
                    } else {
                        task.cancel()
                    }
                }
                if Task.isCancelled {
                    if let removed = delegate.remove(forTaskID: taskID) {
                        removed.failResponse(LLMError.cancelled)
                        removed.finishData(throwing: LLMError.cancelled)
                    }
                    task.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            if let removed = delegate.remove(forTaskID: taskID) {
                removed.failResponse(LLMError.cancelled)
                removed.finishData(throwing: LLMError.cancelled)
            }
            task.cancel()
        }
    }
}

private final class StreamBridge: Sendable {
    private struct State {
        var stream: AsyncThrowingStream<Data, Error>?
        var responseContinuation: CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>?
        var dataContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        var completed = false
    }

    private let state: LockedState<State>

    init(
        stream: AsyncThrowingStream<Data, Error>,
        responseContinuation: CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>,
        dataContinuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        self.state = LockedState(
            initialState: State(
                stream: stream,
                responseContinuation: responseContinuation,
                dataContinuation: dataContinuation
            )
        )
    }

    func resumeResponse(with http: HTTPURLResponse) -> Bool {
        let pending: (
            CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>,
            AsyncThrowingStream<Data, Error>
        )? = state.withLock { state in
            guard let continuation = state.responseContinuation, let stream = state.stream else {
                return nil
            }
            state.responseContinuation = nil
            state.stream = nil
            return (continuation, stream)
        }
        guard let (continuation, stream) = pending else { return false }
        continuation.resume(returning: (stream, http))
        return true
    }

    func failResponse(_ error: Error) {
        let continuation = state.withLock { state -> CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>? in
            let current = state.responseContinuation
            state.responseContinuation = nil
            state.stream = nil
            return current
        }
        continuation?.resume(throwing: error)
    }

    func yield(_ data: Data) {
        guard !data.isEmpty else { return }
        let continuation = state.withLock { state -> AsyncThrowingStream<Data, Error>.Continuation? in
            state.completed ? nil : state.dataContinuation
        }
        continuation?.yield(data)
    }

    func finishData(throwing error: Error? = nil) {
        let continuation = state.withLock { state -> AsyncThrowingStream<Data, Error>.Continuation? in
            guard !state.completed else { return nil }
            state.completed = true
            let current = state.dataContinuation
            state.dataContinuation = nil
            return current
        }
        guard let continuation else { return }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }

    func cancelTask(_ task: URLSessionDataTask) {
        failResponse(LLMError.cancelled)
        finishData(throwing: LLMError.cancelled)
        task.cancel()
    }
}

private final class StreamSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let bridges = LockedState<[Int: StreamBridge]>(initialState: [:])

    func register(_ bridge: StreamBridge, forTaskID taskID: Int) {
        bridges.withLock { $0[taskID] = bridge }
    }

    func bridge(forTaskID taskID: Int) -> StreamBridge? {
        bridges.withLock { $0[taskID] }
    }

    @discardableResult
    func remove(forTaskID taskID: Int) -> StreamBridge? {
        bridges.withLock { $0.removeValue(forKey: taskID) }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let bridge = bridge(forTaskID: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            let removed = remove(forTaskID: dataTask.taskIdentifier) ?? bridge
            let error = LLMError.decoding("未获取到 HTTP 状态码")
            removed.failResponse(error)
            removed.finishData(throwing: error)
            completionHandler(.cancel)
            return
        }
        if bridge.resumeResponse(with: http) {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard let bridge = bridge(forTaskID: dataTask.taskIdentifier) else { return }
        bridge.yield(data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let bridge = remove(forTaskID: task.taskIdentifier) else { return }
        if let error {
            let normalized: Error = error.isLLMCancellation ? LLMError.cancelled : error
            bridge.failResponse(normalized)
            bridge.finishData(throwing: normalized)
        } else {
            bridge.failResponse(LLMError.decoding("未获取到 HTTP 状态码"))
            bridge.finishData()
        }
    }
}
