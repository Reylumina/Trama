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
    public var reasoningSignature: String?
    public var toolCalls: [LLMToolCall]?
    public var toolCallID: String?

    public init(
        role: LLMRole,
        content: String,
        reasoningContent: String? = nil,
        reasoningSignature: String? = nil,
        toolCalls: [LLMToolCall]? = nil,
        toolCallID: String? = nil
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.reasoningSignature = reasoningSignature
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }

    public static func system(_ s: String) -> LLMMessage { .init(role: .system, content: s) }
    public static func user(_ s: String) -> LLMMessage { .init(role: .user, content: s) }
    public static func assistant(
        _ s: String,
        reasoningContent: String? = nil,
        reasoningSignature: String? = nil
    ) -> LLMMessage {
        .init(
            role: .assistant,
            content: s,
            reasoningContent: reasoningContent,
            reasoningSignature: reasoningSignature
        )
    }
    public static func assistantToolCalls(
        _ calls: [LLMToolCall],
        content: String = "",
        reasoningContent: String? = nil,
        reasoningSignature: String? = nil
    ) -> LLMMessage {
        .init(
            role: .assistant,
            content: content,
            reasoningContent: reasoningContent,
            reasoningSignature: reasoningSignature,
            toolCalls: calls.isEmpty ? nil : calls
        )
    }
    public static func toolResult(callID: String, content: String) -> LLMMessage {
        .init(role: .tool, content: content, toolCallID: callID)
    }
}
