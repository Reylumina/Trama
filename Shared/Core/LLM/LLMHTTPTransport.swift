// LLM 客户端共用的 HTTP/SSE 传输层：统一状态码校验、取消异常归一化与流式错误体读取。

import CoreModelKit
import Foundation

enum LLMHTTPTransport {

    /// 规范化基础地址并拼接子路径；若传入 `versionPrefix`（如 `/v1`、`/v1beta`），避免重复拼接。
    static func endpointURL(
        base: String,
        path: String,
        versionPrefix: String? = nil
    ) throws -> URL {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        guard !b.isEmpty else { throw LLMError.badURL(base) }

        var suffix = path
        if let prefix = versionPrefix, !prefix.isEmpty {
            let hasPrefix = b.lowercased().hasSuffix(prefix.lowercased())
            suffix = hasPrefix ? path : prefix + path
        }
        let target = b + suffix
        guard let url = URL(string: target) else {
            throw LLMError.badURL(target)
        }
        return url
    }

    /// 构造统一的 JSON/SSE 请求，收口缓存策略、标准头、幂等键与会话亲和头。
    static func makeRequest(
        url: URL,
        method: String? = nil,
        body: Data? = nil,
        accept: String = "application/json",
        attemptId: String? = nil,
        authHeader: (field: String, value: String)? = nil,
        extraHeaders: [String: String] = [:],
        provider: ProviderSetting? = nil,
        timeoutInterval: TimeInterval? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        if let authHeader, !authHeader.value.isEmpty {
            request.setValue(authHeader.value, forHTTPHeaderField: authHeader.field)
        }
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        for (field, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let provider {
            let style = provider.requestStyle
            if let header = style.sessionHeader {
                request.setValue(ProviderSession.identifier(for: provider.id), forHTTPHeaderField: header)
            } else if style.sendsSessionAffinity {
                request.setValue(
                    ProviderSession.identifier(for: provider.id),
                    forHTTPHeaderField: "X-Session-Affinity"
                )
            }
        }
        if let attemptId, !attemptId.trimmingCharacters(in: .whitespaces).isEmpty {
            request.setValue(attemptId, forHTTPHeaderField: "Idempotency-Key")
        }
        request.httpBody = body
        return request
    }

    /// 包装异步流式任务，统一处理取消传递。
    static func makeStream(
        _ operation: @escaping @Sendable (AsyncThrowingStream<LLMStreamEvent, Error>.Continuation) async -> Void
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await operation(continuation)
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// 执行单次 HTTP 请求并校验 2xx 状态码，将 URLSession/Task 取消统一映射为 `LLMError.cancelled`。
    static func performData(
        _ urlRequest: URLRequest,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            if error.isLLMCancellation { throw LLMError.cancelled }
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.decoding("未获取到 HTTP 状态码")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }
        return (data, http)
    }

    /// 打开 SSE 字节流并返回原始状态码，供需要按 4xx 响应体决定降级重试的客户端使用。
    static func openRawBytes(
        _ urlRequest: URLRequest,
        session: URLSession
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.decoding("未获取到 HTTP 状态码")
        }
        return (bytes, http)
    }

    /// 打开 SSE 字节流并校验 2xx 状态码；非 2xx 时排空错误响应体并抛出 `LLMError.http`。
    static func openBytes(
        _ urlRequest: URLRequest,
        session: URLSession
    ) async throws -> URLSession.AsyncBytes {
        let (bytes, http) = try await openRawBytes(urlRequest, session: session)
        guard (200..<300).contains(http.statusCode) else {
            let body = try await drain(bytes)
            throw LLMError.http(status: http.statusCode, body: body)
        }
        return bytes
    }

    /// 排空非 2xx 响应的错误字节流，上限 16 KB 防止异常响应占满内存。
    private static let errorDrainLimitBytes = 16_384

    static func drain(_ bytes: URLSession.AsyncBytes) async throws -> String {
        var collected = ""
        for try await line in bytes.lines {
            collected += line + "\n"
            if collected.count >= errorDrainLimitBytes { break }
        }
        return collected
    }

    /// 解析单行 SSE 文本，统一处理 `data:` 前缀、空白与 `[DONE]` 结束标记。
    enum SSELine {
        case ignore
        case done
        case payload(String)
    }

    static func parseSSELine(_ rawLine: String) -> SSELine {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("data:") else { return .ignore }
        let payload = line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty { return .ignore }
        if payload == "[DONE]" { return .done }
        return .payload(payload)
    }

    /// 包装流式执行体，将结构化并发取消与 URLError 取消统一归类为 `LLMError.cancelled`。
    static func runStream(
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
        } catch is CancellationError {
            continuation.finish(throwing: LLMError.cancelled)
        } catch let urlError as URLError where urlError.code == .cancelled {
            continuation.finish(throwing: LLMError.cancelled)
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
