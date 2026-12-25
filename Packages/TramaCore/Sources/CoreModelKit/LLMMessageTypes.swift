import Foundation

/// 对话消息角色。JSON 编解码沿用 `system` / `user` / `assistant` / `tool` 字符串。
public enum LLMRole: String, Codable, Hashable, Sendable, CustomStringConvertible {
    case system
    case user
    case assistant
    case tool

    public var description: String { rawValue }
}

/// 模型返回的函数调用（各协议解析后统一为此结构）。
public struct LLMToolCall: Codable, Hashable, Sendable {
    public var id: String
    public var functionName: String
    public var arguments: String

    public init(id: String, functionName: String, arguments: String) {
        self.id = id
        self.functionName = functionName
        self.arguments = arguments
    }
}

/// 发给 `tools` 的函数定义（OpenAI function calling）。
public struct LLMToolDefinition: Sendable, Hashable {
    public var name: String
    public var description: String
    public var parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

/// 发送给 LLM 的消息结构。
public struct LLMMessage: Codable, Hashable, Sendable {
    public var role: LLMRole
    public var content: String
    public var reasoningContent: String?
    public var toolCalls: [LLMToolCall]?
    public var toolCallID: String?

    public init(
        role: LLMRole,
        content: String,
        reasoningContent: String? = nil,
        toolCalls: [LLMToolCall]? = nil,
        toolCallID: String? = nil
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }

    public static func system(_ s: String) -> LLMMessage { .init(role: .system, content: s) }
    public static func user(_ s: String) -> LLMMessage { .init(role: .user, content: s) }
    public static func assistant(
        _ s: String,
        reasoningContent: String? = nil
    ) -> LLMMessage {
        .init(role: .assistant, content: s, reasoningContent: reasoningContent)
    }
    public static func assistantToolCalls(
        _ calls: [LLMToolCall],
        content: String = "",
        reasoningContent: String? = nil
    ) -> LLMMessage {
        .init(
            role: .assistant,
            content: content,
            reasoningContent: reasoningContent,
            toolCalls: calls.isEmpty ? nil : calls
        )
    }
    public static func toolResult(callID: String, content: String) -> LLMMessage {
        .init(role: .tool, content: content, toolCallID: callID)
    }
}

/// 流式事件枚举。
public enum LLMStreamEvent: Equatable, Sendable {
    case delta(String)
    case reasoning(String)
    case toolCalls([LLMToolCall])
    case finished(reason: String?)
}

public enum LLMError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case missingAPIKey(String)
    case badURL(String)
    case http(status: Int, body: String)
    case decoding(String)
    case cancelled
    case emptyResponse(detail: String)
    case truncated(detail: String)
    case streamError(detail: String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "暂无可用的 AI 服务商，请先在设置中填写服务地址与 API Key。"
        case .missingAPIKey(let name):
            return "尚未填写 \(name) 的 API Key。"
        case .badURL(let url):
            return "服务地址不合法：\(url)"
        case .http(let status, let body):
            let snippet = body.prefix(300)
            return "请求失败（HTTP \(status)）：\(snippet)"
        case .decoding(let detail):
            return "响应解析失败：\(detail)"
        case .cancelled:
            return "已取消。"
        case .emptyResponse(let detail):
            if detail.isEmpty {
                return "模型返回了空响应，请检查模型兼容性或切换流式模式。"
            }
            return "模型返回了空响应。服务端原始返回：\(detail)"
        case .truncated(let detail):
            return "模型输出触及上限，响应被截断；本段未应用。\(detail)"
        case .streamError(let detail):
            return "生成中断：\(detail)"
        }
    }
}

public extension Error {
    /// 取消操作包含三种形态：结构化并发取消、URLSession 错误及客户端统一映射后的 `LLMError`。
    var isLLMCancellation: Bool {
        if self is CancellationError { return true }
        if let llm = self as? LLMError { return llm == .cancelled }
        if let url = self as? URLError { return url.code == .cancelled }
        return false
    }
}
