// LLM 客户端共用的 HTTP/SSE 传输层与唯一通用客户端执行器。
// 统一状态码校验、4xx 降级重试、多行 SSE 帧解析、非流式解码与流式收尾。

import CoreContextKit
import CoreModelKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 跨平台 HTTP 执行器协议，隔离底层网络实现并支持注入测试桩。
public protocol LLMHTTPExecutor: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func bytes(
        for request: URLRequest
    ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
}

/// 纯同步字节行解码器：按 LF/CR/CRLF 分行，跨 chunk 保留未完成行与 UTF-8 字节，并限制单行上限。
public struct ByteLineDecoder: Sendable {
    public static let maxLineBufferBytes = 4 * 1024 * 1024

    private var lineBuffer: [UInt8] = []
    private var pendingCR = false

    public init() {}

    public mutating func push(_ chunk: Data) -> [String] {
        var lines: [String] = []
        let bytes = Array(chunk)
        var sliceStart = 0
        var idx = 0

        if pendingCR {
            pendingCR = false
            lines.append(String(decoding: lineBuffer, as: UTF8.self))
            lineBuffer.removeAll(keepingCapacity: true)
            if !bytes.isEmpty, bytes[0] == 0x0A {
                sliceStart = 1
                idx = 1
            }
        }

        while idx < bytes.count {
            let byte = bytes[idx]
            if byte == 0x0A {
                appendCapped(bytes[sliceStart..<idx])
                lines.append(String(decoding: lineBuffer, as: UTF8.self))
                lineBuffer.removeAll(keepingCapacity: true)
                sliceStart = idx + 1
            } else if byte == 0x0D {
                appendCapped(bytes[sliceStart..<idx])
                if idx + 1 < bytes.count {
                    lines.append(String(decoding: lineBuffer, as: UTF8.self))
                    lineBuffer.removeAll(keepingCapacity: true)
                    if bytes[idx + 1] == 0x0A {
                        idx += 1
                    }
                    sliceStart = idx + 1
                } else {
                    pendingCR = true
                    sliceStart = bytes.count
                }
            }
            idx += 1
        }
        if sliceStart < bytes.count {
            appendCapped(bytes[sliceStart..<bytes.count])
        }
        return lines
    }

    public mutating func finish() -> String? {
        pendingCR = false
        guard !lineBuffer.isEmpty else { return nil }
        let line = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll(keepingCapacity: true)
        return line
    }

    private mutating func appendCapped(_ slice: ArraySlice<UInt8>) {
        guard !slice.isEmpty else { return }
        let remaining = Self.maxLineBufferBytes - lineBuffer.count
        guard remaining > 0 else { return }
        if slice.count <= remaining {
            lineBuffer.append(contentsOf: slice)
        } else {
            lineBuffer.append(contentsOf: slice.prefix(remaining))
        }
    }
}

/// 各协议非流式响应解码后的统一载荷，由通用传输客户端完成用量统计、截断与空响应判定。
public struct LLMCompletionPayload: Sendable {
    public var text: String = ""
    public var reasoning: String = ""
    public var toolCalls: [LLMToolCall] = []
    /// 已归一化的结束原因；输出达上限统一为 `"length"`。
    public var finishReason: String? = nil
    public var promptTokens: Int? = nil
    public var completionTokens: Int? = nil
    public var totalTokens: Int? = nil
    public var cachedTokens: Int? = nil
    /// 空响应时附带的服务端原文片段（如有）。
    public var rawDetail: String? = nil

    public init(
        text: String = "",
        reasoning: String = "",
        toolCalls: [LLMToolCall] = [],
        finishReason: String? = nil,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        totalTokens: Int? = nil,
        cachedTokens: Int? = nil,
        rawDetail: String? = nil
    ) {
        self.text = text
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.finishReason = finishReason
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
        self.cachedTokens = cachedTokens
        self.rawDetail = rawDetail
    }
}

/// 协议纯编解码接口：只负责请求体编码、流事件解码与非流式响应解码。
public protocol LLMWireCodec: Sendable {
    associatedtype StreamState

    var provider: ProviderSetting { get }
    var probeFallbackModel: String? { get }
    var probeMaxTokens: Int { get }
    var emptyResponseDetail: String { get }
    var requiresEndMarkerOnUndecodable: Bool { get }
    var supportsStreamOptionsFallback: Bool { get }
    var supportsToolsFallback: Bool { get }
    var usesThinkTagSplitter: Bool { get }

    func makeStreamRequest(for request: LLMRequest) throws -> URLRequest
    func makeCompleteRequest(for request: LLMRequest) throws -> URLRequest
    func makeModelsRequest() throws -> URLRequest

    func makeStreamState() -> StreamState
    func consumeStreamPayload(
        _ payload: Data,
        event: String?,
        state: inout StreamState,
        collector: inout LLMStreamCollector,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws -> Bool
    func finalizedToolCalls(state: StreamState) -> [LLMToolCall]

    func decodeCompletion(from data: Data) throws -> LLMCompletionPayload
    func decodeModels(from data: Data) throws -> ExtractedModelList
    func shouldRetryWithoutThinking(status: Int, body: String) -> Bool
}

public extension LLMWireCodec {
    var probeFallbackModel: String? { nil }
    var probeMaxTokens: Int { 64 }
    var emptyResponseDetail: String { "服务端未返回任何文本内容" }
    var requiresEndMarkerOnUndecodable: Bool { true }
    var supportsStreamOptionsFallback: Bool { false }
    var supportsToolsFallback: Bool { false }
    var usesThinkTagSplitter: Bool { true }

    func shouldRetryWithoutThinking(status: Int, body: String) -> Bool {
        LLMHTTPTransport.isUnsupportedReasoning(status: status, body: body)
    }
}

/// 显式注入的 LLM 传输层依赖环境。
public struct LLMTransportEnvironment: Sendable {
    public var executor: any LLMHTTPExecutor
    public var sessionStore: any ProviderSessionStore
    public var sessionKeyBuilder: @Sendable (String) -> String
    public var thinkingCache: ModelThinkingCache

    public init(
        executor: any LLMHTTPExecutor,
        sessionStore: any ProviderSessionStore,
        sessionKeyBuilder: @escaping @Sendable (String) -> String,
        thinkingCache: ModelThinkingCache
    ) {
        self.executor = executor
        self.sessionStore = sessionStore
        self.sessionKeyBuilder = sessionKeyBuilder
        self.thinkingCache = thinkingCache
    }

    public func sessionIdentifier(for providerID: String) -> String {
        ProviderSession.identifier(
            for: providerID,
            store: sessionStore,
            keyBuilder: sessionKeyBuilder
        )
    }

    public static func inMemory(
        executor: any LLMHTTPExecutor = UnconfiguredLLMHTTPExecutor(),
        sessionKeyBuilder: @escaping @Sendable (String) -> String = { "provider.session.\($0)" },
        thinkingCache: ModelThinkingCache = .shared
    ) -> LLMTransportEnvironment {
        LLMTransportEnvironment(
            executor: executor,
            sessionStore: InMemoryProviderSessionStore(),
            sessionKeyBuilder: sessionKeyBuilder,
            thinkingCache: thinkingCache
        )
    }
}

public struct UnconfiguredLLMHTTPExecutor: LLMHTTPExecutor {
    public init() {}

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw LLMError.decoding("未注册 LLMHTTPExecutor")
    }

    public func bytes(
        for request: URLRequest
    ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        throw LLMError.decoding("未注册 LLMHTTPExecutor")
    }
}

public enum LLMHTTPTransport {
    /// 规范化各协议结束原因：将 `max_tokens` / `MAX_TOKENS` 统一为 `"length"`。
    static func normalizedFinishReason(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.uppercased() == "MAX_TOKENS" { return "length" }
        return trimmed.lowercased()
    }

    /// 合并所有非空系统提示消息。
    static func systemPromptText(for messages: [LLMMessage]) -> String {
        messages
            .filter { $0.role == .system }
            .map(\.content)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    /// 解析工具定义中的 JSON Schema 参数，跳过无法解析的条目。
    static func parsedTools(
        from tools: [LLMToolDefinition]?
    ) -> [(tool: LLMToolDefinition, parameters: JSONValue)] {
        (tools ?? []).compactMap { tool in
            guard let parameters = JSONValue.parse(tool.parametersJSON) else { return nil }
            return (tool, parameters)
        }
    }

    /// 规范化基础地址并拼接子路径；若传入 `versionPrefix`（如 `/v1`、`/v1beta`），避免重复拼接。
    public static func endpointURL(
        base: String,
        path: String,
        versionPrefix: String? = nil
    ) throws -> URL {
        var normalizedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalizedBase.hasSuffix("/") { normalizedBase.removeLast() }
        guard !normalizedBase.isEmpty else { throw LLMError.badURL(base) }

        var suffix = path
        if let prefix = versionPrefix, !prefix.isEmpty {
            let hasPrefix = normalizedBase.lowercased().hasSuffix(prefix.lowercased())
            suffix = hasPrefix ? path : prefix + path
        }
        let target = normalizedBase + suffix
        guard let components = URLComponents(string: target),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            throw LLMError.badURL(target)
        }
        return url
    }

    /// 构造 JSON/SSE 请求，统一设置缓存策略、默认超时、标准头与幂等键。
    static func makeRequest(
        url: URL,
        method: String? = nil,
        body: Data? = nil,
        accept: String = "application/json",
        attemptId: String? = nil,
        authHeader: (field: String, value: String)? = nil,
        extraHeaders: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutInterval ?? 180
        if let authHeader, !authHeader.value.isEmpty {
            request.setValue(authHeader.value, forHTTPHeaderField: authHeader.field)
        }
        if body != nil {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        for (field, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let attemptId, !attemptId.trimmingCharacters(in: .whitespaces).isEmpty {
            request.setValue(attemptId, forHTTPHeaderField: "Idempotency-Key")
        }
        request.httpBody = body
        return request
    }

    /// 为请求补齐服务商会话亲和头。
    static func applySessionHeader(
        to request: inout URLRequest,
        provider: ProviderSetting,
        environment: LLMTransportEnvironment
    ) {
        let style = provider.requestStyle
        if let header = style.sessionHeader {
            request.setValue(
                environment.sessionIdentifier(for: provider.id),
                forHTTPHeaderField: header
            )
        } else if style.sendsSessionAffinity {
            request.setValue(
                environment.sessionIdentifier(for: provider.id),
                forHTTPHeaderField: "X-Session-Affinity"
            )
        }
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

    /// 执行单次 HTTP 请求并校验 2xx 状态码，取消时统一映射为 `LLMError.cancelled`。
    public static func performData(
        _ urlRequest: URLRequest,
        executor: any LLMHTTPExecutor
    ) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await executor.data(for: urlRequest)
        } catch {
            if error.isLLMCancellation { throw LLMError.cancelled }
            throw error
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }
        return (data, http)
    }

    /// 打开 SSE 字节流并校验 2xx 状态码；非 2xx 时按 UTF-8 字节上限排空错误响应体并抛出 `LLMError.http`。
    public static func openBytes(
        _ urlRequest: URLRequest,
        executor: any LLMHTTPExecutor
    ) async throws -> AsyncThrowingStream<Data, Error> {
        let bytes: AsyncThrowingStream<Data, Error>
        let http: HTTPURLResponse
        do {
            (bytes, http) = try await executor.bytes(for: urlRequest)
        } catch {
            if error.isLLMCancellation { throw LLMError.cancelled }
            throw error
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = try await drain(bytes)
            throw LLMError.http(status: http.statusCode, body: body)
        }
        return bytes
    }

    /// 非 2xx 错误体读取上限（16 KB，按 UTF-8 字节计数），防止异常响应占满内存。
    public static let errorDrainLimitBytes = 16_384

    public static func drain(_ bytes: AsyncThrowingStream<Data, Error>) async throws -> String {
        var buffer = Data()
        for try await chunk in bytes {
            buffer.append(chunk)
            if buffer.count >= errorDrainLimitBytes { break }
        }
        if buffer.count > errorDrainLimitBytes {
            buffer = Data(buffer.prefix(errorDrainLimitBytes))
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    /// W3C SSE 帧：支持 `event:`、多行 `data:` 合并与空行分帧。
    public struct SSEFrame: Sendable, Equatable {
        public var event: String?
        public var data: String

        public init(event: String?, data: String) {
            self.event = event
            self.data = data
        }
    }

    public struct SSEFrameParser: Sendable {
        private var eventName: String?
        private var dataLines: [String] = []
        private var isFirstLine = true

        public init() {}

        public mutating func consume(_ rawLine: String) -> SSEFrame? {
            var line = rawLine
            if isFirstLine {
                isFirstLine = false
                if line.hasPrefix("\u{FEFF}") {
                    line.removeFirst()
                }
            }
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty { return flush() }
            if line.hasPrefix(":") { return nil }

            let field: String
            let value: String
            if let colon = line.firstIndex(of: ":") {
                field = String(line[..<colon])
                var raw = String(line[line.index(after: colon)...])
                if raw.hasPrefix(" ") { raw.removeFirst() }
                value = raw
            } else {
                field = line
                value = ""
            }

            switch field {
            case "event":
                eventName = value
            case "data":
                dataLines.append(value)
            default:
                break
            }
            return nil
        }

        public mutating func finish() -> SSEFrame? {
            flush()
        }

        private mutating func flush() -> SSEFrame? {
            defer {
                eventName = nil
                dataLines.removeAll(keepingCapacity: true)
            }
            guard !dataLines.isEmpty else { return nil }
            return SSEFrame(event: eventName, data: dataLines.joined(separator: "\n"))
        }
    }

    /// 统一解码并保留 `DecodingError` 的诊断路径。
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let error as DecodingError {
            throw LLMError.decoding(describe(error))
        } catch {
            throw LLMError.decoding(error.localizedDescription)
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "缺少字段 \(key.stringValue)（\(codingPath(context.codingPath))）"
        case .typeMismatch(let type, let context):
            return "字段类型不匹配，期望 \(type)（\(codingPath(context.codingPath))）"
        case .valueNotFound(let type, let context):
            return "字段缺失值，期望 \(type)（\(codingPath(context.codingPath))）"
        case .dataCorrupted(let context):
            let reason = context.debugDescription
            return context.codingPath.isEmpty ? reason : "\(codingPath(context.codingPath))：\(reason)"
        @unknown default:
            return error.localizedDescription
        }
    }

    private static func codingPath(_ path: [CodingKey]) -> String {
        guard !path.isEmpty else { return "根对象" }
        return path.map { key in
            if let index = key.intValue { return "[\(index)]" }
            return key.stringValue
        }.joined(separator: ".")
    }

    /// 截断服务端原文片段，保留足以识别错误分类的信息。
    static func clip(_ text: String, limit: Int = 600) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    // MARK: - 4xx 降级判定

    static func isUnsupportedStreamOptions(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let lower = body.lowercased()
        guard lower.contains("stream_options") else { return false }
        let markers = [
            "unsupported", "not supported", "unknown", "unrecognized",
            "not allowed", "not permitted", "extra fields", "invalid",
            "不支持", "不允许",
        ]
        return markers.contains { lower.contains($0) }
    }

    static func isUnsupportedTools(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let lower = body.lowercased()
        let mentionsTools = lower.contains("tool") || lower.contains("function")
        guard mentionsTools else { return false }
        let markers = [
            "unsupported", "not supported", "unknown", "unrecognized",
            "not allowed", "not permitted", "invalid", "disabled",
            "不支持", "不允许",
        ]
        return markers.contains { lower.contains($0) }
    }

    public static func isUnsupportedReasoning(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let lower = body.lowercased()
        let mandatoryPhrases = [
            "reasoning is mandatory",
            "reasoning cannot be disabled",
            "reasoning can not be disabled",
            "reasoning cannot be turned off",
            "reasoning must be enabled",
            "cannot disable reasoning",
            "不能禁用推理", "推理不可关闭", "推理不能关闭", "推理为必选项", "必须开启推理",
        ]
        if mandatoryPhrases.contains(where: { lower.contains($0) }) {
            return true
        }
        let fields = ["reasoning", "effort", "thinking", "enable_thinking"]
        let markers = [
            "unsupported", "not supported", "unknown", "unrecognized",
            "invalid", "不支持", "未知",
        ]
        return markers.contains { lower.contains($0) }
            && fields.contains { lower.contains($0) }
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

/// 通用客户端执行器：串联协议编解码、传输、重试与收尾流程。
public struct LLMTransportClient<Codec: LLMWireCodec>: LLMClient {
    private let codec: Codec
    private let environment: LLMTransportEnvironment
    private let onUsage: (@Sendable (LLMUsageRecord) -> Void)?

    public init(
        codec: Codec,
        environment: LLMTransportEnvironment,
        onUsage: (@Sendable (LLMUsageRecord) -> Void)? = nil
    ) {
        self.codec = codec
        self.environment = environment
        self.onUsage = onUsage
    }

    // MARK: - 流式

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        LLMHTTPTransport.makeStream { continuation in
            await self.runStream(request, continuation: continuation)
        }
    }

    private func runStream(
        _ request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async {
        await LLMHTTPTransport.runStream(continuation: continuation) {
            var streamRequest = request
            streamRequest.stream = true
            _ = try await self.withFallback(streamRequest, allowsStreamOptions: true) { req in
                var urlRequest = try self.codec.makeStreamRequest(for: req)
                LLMHTTPTransport.applySessionHeader(
                    to: &urlRequest,
                    provider: self.codec.provider,
                    environment: self.environment
                )
                let bytes = try await LLMHTTPTransport.openBytes(
                    urlRequest,
                    executor: self.environment.executor
                )
                try await self.consumeStream(bytes, request: req, continuation: continuation)
            }
        }
    }

    private func consumeStream(
        _ bytes: AsyncThrowingStream<Data, Error>,
        request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        let splitProse = codec.usesThinkTagSplitter && request.responseFormat == nil
        var collector = LLMStreamCollector(useThinkTagSplitter: splitProse)
        var state = codec.makeStreamState()
        var parser = LLMHTTPTransport.SSEFrameParser()
        var decoder = ByteLineDecoder()

        defer {
            collector.reportUsageIfNeeded(
                providerKind: codec.provider.kind.rawValue,
                request: request,
                pendingToolCalls: codec.finalizedToolCalls(state: state),
                onUsage: onUsage
            )
        }

        streamLoop: for try await chunk in bytes {
            try Task.checkCancellation()
            for line in decoder.push(chunk) {
                if try consumeLine(
                    line,
                    parser: &parser,
                    collector: &collector,
                    state: &state,
                    continuation: continuation
                ) {
                    break streamLoop
                }
            }
        }

        if !collector.sawDone, let trailingLine = decoder.finish() {
            _ = try consumeLine(
                trailingLine,
                parser: &parser,
                collector: &collector,
                state: &state,
                continuation: continuation
            )
        }

        if !collector.sawDone, let frame = parser.finish() {
            try handle(
                frame,
                collector: &collector,
                state: &state,
                continuation: continuation
            )
        }

        try collector.finishStream(
            continuation: continuation,
            pendingToolCalls: codec.finalizedToolCalls(state: state),
            requireDoneOrReasonOnUndecodable: codec.requiresEndMarkerOnUndecodable,
            emptyDetailFallback: codec.emptyResponseDetail,
            failOnTruncatedReason: request.failOnLength ? "length" : nil
        )
    }

    /// 消费一行 SSE 文本，返回是否已收到 `[DONE]` 结束标记。
    private func consumeLine(
        _ line: String,
        parser: inout LLMHTTPTransport.SSEFrameParser,
        collector: inout LLMStreamCollector,
        state: inout Codec.StreamState,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws -> Bool {
        collector.recordRawLine(line)
        guard let frame = parser.consume(line) else { return false }
        try handle(
            frame,
            collector: &collector,
            state: &state,
            continuation: continuation
        )
        return collector.sawDone
    }

    private func handle(
        _ frame: LLMHTTPTransport.SSEFrame,
        collector: inout LLMStreamCollector,
        state: inout Codec.StreamState,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        if frame.data == "[DONE]" {
            collector.sawDone = true
            return
        }
        guard !frame.data.isEmpty else { return }
        let handled = try codec.consumeStreamPayload(
            Data(frame.data.utf8),
            event: frame.event,
            state: &state,
            collector: &collector,
            continuation: continuation
        )
        if !handled {
            collector.noteUndecodableLine()
        }
    }

    // MARK: - 非流式

    public func complete(_ request: LLMRequest) async throws -> String {
        var req = request
        req.stream = false
        let payload = try await withFallback(req, allowsStreamOptions: false) { current in
            var urlRequest = try self.codec.makeCompleteRequest(for: current)
            LLMHTTPTransport.applySessionHeader(
                to: &urlRequest,
                provider: self.codec.provider,
                environment: self.environment
            )
            let (data, _) = try await LLMHTTPTransport.performData(
                urlRequest,
                executor: self.environment.executor
            )
            return try self.codec.decodeCompletion(from: data)
        }
        let shouldSplitThinkTags = codec.usesThinkTagSplitter && req.responseFormat == nil
        let split: (prose: String, reasoning: String) = shouldSplitThinkTags
            ? ThinkTagStreamSplitter.stripThinkTags(from: payload.text)
            : (payload.text, "")
        let reasoning = payload.reasoning + split.reasoning
        let hasPayload = !payload.text.isEmpty
            || !reasoning.isEmpty
            || !payload.toolCalls.isEmpty
            || (payload.promptTokens ?? 0) > 0
            || (payload.completionTokens ?? 0) > 0
            || (payload.totalTokens ?? 0) > 0
        LLMTokenUsage.recordAndReport(
            providerKind: codec.provider.kind.rawValue,
            reportedPrompt: payload.promptTokens,
            reportedCompletion: payload.completionTokens,
            reportedTotal: payload.totalTokens,
            reportedCached: payload.cachedTokens,
            request: req,
            outputText: split.prose,
            reasoningText: reasoning,
            toolCalls: payload.toolCalls,
            emittedAnything: hasPayload,
            onUsage: onUsage
        )

        if req.failOnLength, payload.finishReason == "length" {
            throw LLMError.truncated(detail: "finish_reason=length")
        }

        guard !split.prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw LLMError.emptyResponse(
                    detail: "仅返回思考内容（\(reasoning.count) 字），正文为空。"
                )
            }
            throw LLMError.emptyResponse(
                detail: payload.rawDetail ?? codec.emptyResponseDetail
            )
        }
        return split.prose
    }

    // MARK: - 模型列表与连通性

    public func listModels() async throws -> [String] {
        var urlRequest = try codec.makeModelsRequest()
        LLMHTTPTransport.applySessionHeader(
            to: &urlRequest,
            provider: codec.provider,
            environment: environment
        )
        let (data, _) = try await LLMHTTPTransport.performData(
            urlRequest,
            executor: environment.executor
        )
        let extracted = try codec.decodeModels(from: data)
        environment.thinkingCache.recordBatch(
            providerID: codec.provider.id,
            specs: extracted.specs,
            contextWindows: extracted.contextWindows
        )
        return extracted.ids
    }

    public func testConnection() async throws {
        try await probeConnection(
            provider: codec.provider,
            fallbackModel: codec.probeFallbackModel,
            maxTokens: codec.probeMaxTokens
        )
    }

    // MARK: - 4xx 降级重试

    private func withFallback<Result>(
        _ request: LLMRequest,
        allowsStreamOptions: Bool,
        _ operation: (LLMRequest) async throws -> Result
    ) async throws -> Result {
        var current = request
        var retriedStreamOptions = false
        var retriedTools = false
        var retriedThinking = false

        while true {
            do {
                return try await operation(current)
            } catch let LLMError.http(status, body) {
                if Task.isCancelled { throw LLMError.cancelled }
                if allowsStreamOptions,
                   !retriedStreamOptions,
                   codec.supportsStreamOptionsFallback,
                   current.stream,
                   current.sendStreamOptions,
                   codec.provider.requestStyle.sendsStreamOptions,
                   LLMHTTPTransport.isUnsupportedStreamOptions(status: status, body: body) {
                    retriedStreamOptions = true
                    current.sendStreamOptions = false
                    current.attemptId = Self.retryAttemptId(current.attemptId, suffix: "no-stream-options")
                    continue
                }
                if !retriedTools,
                   codec.supportsToolsFallback,
                   !(current.tools?.isEmpty ?? true),
                   LLMHTTPTransport.isUnsupportedTools(status: status, body: body) {
                    retriedTools = true
                    current.tools = nil
                    current.toolChoiceName = nil
                    current.parallelToolCalls = nil
                    current.attemptId = Self.retryAttemptId(current.attemptId, suffix: "no-tools")
                    continue
                }
                if !retriedThinking,
                   !current.omitThinking,
                   status == 400 || status == 422,
                   current.resolveThinking(
                       for: codec.provider,
                       thinkingCache: environment.thinkingCache
                   ).wireFormat != .none,
                   codec.shouldRetryWithoutThinking(status: status, body: body) {
                    retriedThinking = true
                    current.omitThinking = true
                    current.attemptId = Self.retryAttemptId(current.attemptId, suffix: "omit-thinking")
                    continue
                }
                throw LLMError.http(status: status, body: body)
            }
        }
    }

    private static func retryAttemptId(_ current: String?, suffix: String) -> String {
        let base = current.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        return "\(base)-\(suffix)"
    }
}
