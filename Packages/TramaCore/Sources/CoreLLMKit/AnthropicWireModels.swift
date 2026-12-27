import CoreContextKit
import CoreModelKit
import Foundation

/// Anthropic Messages API 线格式模型、消息块编码与错误判定辅助。
extension AnthropicClient {

    static func cacheControl(for request: LLMRequest, provider: ProviderSetting) -> AnthropicCacheControl {
        if request.extendedCacheTTL && provider.kind == .anthropic {
            return AnthropicCacheControl(type: "ephemeral", ttl: "1h")
        }
        return AnthropicCacheControl(type: "ephemeral")
    }

    public static func isUnsupportedThinking(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let lower = body.lowercased()
        if lower.contains("output_config.format")
            || lower.contains("json_schema")
            || lower.contains("structured") {
            return false
        }
        return lower.contains("thinking")
            || lower.contains("effort")
            || lower.contains("output_config")
    }

    // MARK: - 消息与工具编码

    /// Anthropic 要求非 system 消息从 user 开始且角色交替；连续同角色合并，同时保留工具调用与结果块。
    static func encodeAnthropicMessages(from messages: [LLMMessage]) -> [AnthropicMessage] {
        var chatMessages: [AnthropicMessage] = []
        for message in messages where message.role != .system {
            if message.role == .tool {
                appendContentBlocks(
                    [.toolResult(toolUseID: message.toolCallID ?? "", content: message.content, cacheControl: nil)],
                    role: "user",
                    to: &chatMessages
                )
                continue
            }
            if message.role == .assistant, let toolCalls = message.toolCalls, !toolCalls.isEmpty {
                let blocks = encodeAssistantToolUseBlocks(
                    content: message.content,
                    reasoningContent: message.reasoningContent,
                    reasoningSignature: message.reasoningSignature,
                    toolCalls: toolCalls
                )
                appendContentBlocks(blocks, role: "assistant", to: &chatMessages)
                continue
            }
            let role = message.role == .assistant ? "assistant" : "user"
            appendPlainText(message.content, role: role, to: &chatMessages)
        }
        if chatMessages.first?.role == "assistant" {
            chatMessages.insert(AnthropicMessage(role: "user", content: .text(" ")), at: 0)
        }
        if chatMessages.isEmpty {
            chatMessages.append(AnthropicMessage(role: "user", content: .text(" ")))
        }
        return chatMessages
    }

    private static func encodeAssistantToolUseBlocks(
        content: String,
        reasoningContent: String?,
        reasoningSignature: String?,
        toolCalls: [LLMToolCall]
    ) -> [AnthropicContentBlock] {
        var blocks: [AnthropicContentBlock] = []
        if let reasoning = reasoningContent, !reasoning.isEmpty,
           let signature = reasoningSignature, !signature.isEmpty {
            blocks.append(.thinking(thinking: reasoning, signature: signature))
        }
        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(.text(text: content, cacheControl: nil))
        }
        for call in toolCalls {
            let input = JSONValue.parse(call.arguments) ?? .object([:])
            blocks.append(.toolUse(id: call.id, name: call.functionName, input: input, cacheControl: nil))
        }
        return blocks
    }

    private static func appendContentBlocks(
        _ blocks: [AnthropicContentBlock],
        role: String,
        to chatMessages: inout [AnthropicMessage]
    ) {
        guard let last = chatMessages.last, last.role == role else {
            chatMessages.append(AnthropicMessage(role: role, content: .blocks(blocks)))
            return
        }
        var merged = existingBlocks(from: last, dropWhitespaceOnlyText: role == "assistant")
        merged.append(contentsOf: blocks)
        chatMessages[chatMessages.count - 1].content = .blocks(merged)
    }

    private static func appendPlainText(
        _ text: String,
        role: String,
        to chatMessages: inout [AnthropicMessage]
    ) {
        guard let last = chatMessages.last, last.role == role else {
            chatMessages.append(AnthropicMessage(role: role, content: .text(text)))
            return
        }
        if case .text(let previous) = last.content {
            chatMessages[chatMessages.count - 1].content = .text(previous + "\n\n" + text)
            return
        }
        var blocks = existingBlocks(from: last, dropWhitespaceOnlyText: false)
        if !text.isEmpty {
            blocks.append(.text(text: text, cacheControl: nil))
        }
        chatMessages[chatMessages.count - 1].content = .blocks(blocks)
    }

    private static func existingBlocks(
        from message: AnthropicMessage,
        dropWhitespaceOnlyText: Bool
    ) -> [AnthropicContentBlock] {
        switch message.content {
        case .blocks(let existing):
            return existing
        case .text(let previous):
            let isBlank = dropWhitespaceOnlyText
                ? previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                : previous.isEmpty
            return isBlank ? [] : [.text(text: previous, cacheControl: nil)]
        }
    }

    static func encodeTools(from tools: [LLMToolDefinition]?) -> [AnthropicTool] {
        (tools ?? []).compactMap { tool in
            guard let schema = JSONValue.parse(tool.parametersJSON) else { return nil }
            return AnthropicTool(
                name: tool.name,
                description: tool.description,
                input_schema: schema,
                cache_control: nil
            )
        }
    }

    static func estimateToolsTokens(_ mappedTools: [AnthropicTool]) -> Int {
        guard !mappedTools.isEmpty else { return 0 }
        let data = LLMWireJSON.encode(mappedTools)
        guard let json = String(data: data, encoding: .utf8) else { return 0 }
        return TokenEstimator.estimate(json)
    }

    static func estimateMessageContentTokens(_ content: AnthropicMessageContent) -> Int {
        switch content {
        case .text(let text):
            return text.isEmpty ? 0 : TokenEstimator.estimate(text)
        case .blocks(let blocks):
            return blocks.reduce(0) { sum, block in
                sum + estimateBlockTokens(block)
            }
        }
    }

    private static func estimateBlockTokens(_ block: AnthropicContentBlock) -> Int {
        switch block {
        case .text(let text, _):
            return text.isEmpty ? 0 : TokenEstimator.estimate(text)
        case .thinking(let thinking, _):
            return thinking.isEmpty ? 0 : TokenEstimator.estimate(thinking)
        case .toolResult(_, let content, _):
            return content.isEmpty ? 0 : TokenEstimator.estimate(content)
        case .toolUse(_, let name, let input, _):
            var tokens = name.isEmpty ? 0 : TokenEstimator.estimate(name)
            let json = input.jsonString()
            if json != "null" {
                tokens += TokenEstimator.estimate(json)
            }
            return tokens
        }
    }

    // MARK: - 响应模型

    struct APIError: Decodable {
        let type: String?
        let message: String?

        var detail: String {
            let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !msg.isEmpty {
                if let type, !type.isEmpty { return "\(type)：\(msg)" }
                return msg
            }
            return type ?? "服务端返回了错误"
        }
    }

    struct UsagePayload: Decodable {
        let input_tokens: Int?
        let output_tokens: Int?
        let cache_creation_input_tokens: Int?
        let cache_read_input_tokens: Int?
    }

    struct StreamEvent: Decodable {
        struct ContentBlock: Decodable {
            let type: String?
            let id: String?
            let name: String?
        }
        struct Delta: Decodable {
            let type: String?
            let text: String?
            let thinking: String?
            let signature: String?
            let partial_json: String?
            let stop_reason: String?
        }
        struct MessageStartPayload: Decodable {
            let usage: UsagePayload?
        }
        let type: String?
        let index: Int?
        let content_block: ContentBlock?
        let delta: Delta?
        let message: MessageStartPayload?
        let usage: UsagePayload?
        let error: APIError?
    }

    struct MessageResponse: Decodable {
        struct ContentBlock: Decodable {
            let type: String
            let text: String?
            let thinking: String?
            let id: String?
            let name: String?
            let input: JSONValue?
        }
        let content: [ContentBlock]?
        let stop_reason: String?
        let usage: UsagePayload?
        let error: APIError?
    }
}

struct AnthropicCacheControl: Encodable, Equatable {
    var type: String
    var ttl: String? = nil
}

struct AnthropicTextBlock: Encodable {
    var type: String = "text"
    var text: String
    var cache_control: AnthropicCacheControl? = nil
}

enum AnthropicSystemContent: Encodable {
    case text(String)
    case blocks([AnthropicTextBlock])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .blocks(let blocks):
            try container.encode(blocks)
        }
    }
}

enum AnthropicMessageContent: Encodable {
    case text(String)
    case blocks([AnthropicContentBlock])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .blocks(let blocks):
            try container.encode(blocks)
        }
    }
}

enum AnthropicContentBlock: Encodable {
    case text(text: String, cacheControl: AnthropicCacheControl? = nil)
    case thinking(thinking: String, signature: String)
    case toolUse(id: String, name: String, input: JSONValue, cacheControl: AnthropicCacheControl? = nil)
    case toolResult(toolUseID: String, content: String, cacheControl: AnthropicCacheControl? = nil)

    private enum CodingKeys: String, CodingKey {
        case type, text, thinking, signature, cache_control, id, name, input, tool_use_id, content
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text, let cacheControl):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(cacheControl, forKey: .cache_control)
        case .thinking(let thinking, let signature):
            try container.encode("thinking", forKey: .type)
            try container.encode(thinking, forKey: .thinking)
            try container.encode(signature, forKey: .signature)
        case .toolUse(let id, let name, let input, let cacheControl):
            try container.encode("tool_use", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(input, forKey: .input)
            try container.encodeIfPresent(cacheControl, forKey: .cache_control)
        case .toolResult(let toolUseID, let content, let cacheControl):
            try container.encode("tool_result", forKey: .type)
            try container.encode(toolUseID, forKey: .tool_use_id)
            try container.encode(content, forKey: .content)
            try container.encodeIfPresent(cacheControl, forKey: .cache_control)
        }
    }

    func attachingCacheControl(_ cacheControl: AnthropicCacheControl) -> AnthropicContentBlock {
        switch self {
        case .text(let text, _):
            return .text(text: text, cacheControl: cacheControl)
        case .thinking:
            return self
        case .toolUse(let id, let name, let input, _):
            return .toolUse(id: id, name: name, input: input, cacheControl: cacheControl)
        case .toolResult(let toolUseID, let content, _):
            return .toolResult(toolUseID: toolUseID, content: content, cacheControl: cacheControl)
        }
    }
}

struct AnthropicMessage: Encodable {
    var role: String
    var content: AnthropicMessageContent
}

struct AnthropicTool: Encodable {
    var name: String
    var description: String
    var input_schema: JSONValue
    var cache_control: AnthropicCacheControl? = nil
}

struct AnthropicToolChoice: Encodable {
    var type: String
    var name: String? = nil
    var disable_parallel_tool_use: Bool? = nil
}

struct AnthropicThinking: Encodable {
    var type: String
}

struct AnthropicOutputFormat: Encodable {
    var type: String
    var schema: JSONValue? = nil
}

struct AnthropicOutputConfig: Encodable {
    var effort: String? = nil
    var format: AnthropicOutputFormat? = nil
}

struct AnthropicRequestBody: Encodable {
    var model: String
    var max_tokens: Int
    var messages: [AnthropicMessage]
    var stream: Bool
    var system: AnthropicSystemContent? = nil
    var tools: [AnthropicTool]? = nil
    var tool_choice: AnthropicToolChoice? = nil
    var thinking: AnthropicThinking? = nil
    var output_config: AnthropicOutputConfig? = nil
}
