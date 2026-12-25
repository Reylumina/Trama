import Foundation

/// Anthropic Messages API 线格式模型、消息块编码与错误判定辅助。
extension AnthropicClient {

    static func cacheControl(for request: LLMRequest, provider: ProviderSetting) -> [String: Any] {
        if request.extendedCacheTTL && provider.kind == .anthropic {
            return ["type": "ephemeral", "ttl": "1h"]
        }
        return ["type": "ephemeral"]
    }

    static func isUnsupportedThinking(status: Int, body: String) -> Bool {
        guard status == 400 else { return false }
        let lower = body.lowercased()
        return lower.contains("thinking") || lower.contains("output_config")
    }

    // MARK: - 消息与工具编码

    /// Anthropic 要求非 system 消息从 user 开始且角色交替；连续同角色合并，同时保留工具调用与结果块。
    static func encodeAnthropicMessages(from messages: [LLMMessage]) -> [[String: Any]] {
        var chatMessages: [[String: Any]] = []
        for msg in messages where msg.role != "system" {
            if msg.role == "tool" {
                let toolResultBlock: [String: Any] = [
                    "type": "tool_result",
                    "tool_use_id": msg.toolCallID ?? "",
                    "content": msg.content,
                ]
                appendContentBlocks([toolResultBlock], role: "user", to: &chatMessages)
                continue
            }
            if msg.role == "assistant", let toolCalls = msg.toolCalls, !toolCalls.isEmpty {
                let blocks = encodeAssistantToolUseBlocks(content: msg.content, toolCalls: toolCalls)
                appendContentBlocks(blocks, role: "assistant", to: &chatMessages)
                continue
            }
            let role = msg.role == "assistant" ? "assistant" : "user"
            appendPlainText(msg.content, role: role, to: &chatMessages)
        }
        if chatMessages.first?["role"] as? String == "assistant" {
            chatMessages.insert(["role": "user", "content": " "], at: 0)
        }
        if chatMessages.isEmpty {
            chatMessages.append(["role": "user", "content": " "])
        }
        return chatMessages
    }

    private static func encodeAssistantToolUseBlocks(
        content: String,
        toolCalls: [LLMToolCall]
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(["type": "text", "text": content])
        }
        for call in toolCalls {
            let parsedInput: Any
            if let data = call.arguments.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                parsedInput = obj
            } else {
                parsedInput = [String: Any]()
            }
            blocks.append([
                "type": "tool_use",
                "id": call.id,
                "name": call.functionName,
                "input": parsedInput,
            ])
        }
        return blocks
    }

    private static func appendContentBlocks(
        _ blocks: [[String: Any]],
        role: String,
        to chatMessages: inout [[String: Any]]
    ) {
        guard let last = chatMessages.last, (last["role"] as? String) == role else {
            chatMessages.append(["role": role, "content": blocks])
            return
        }
        var merged = existingBlocks(from: last, dropWhitespaceOnlyText: role == "assistant")
        merged.append(contentsOf: blocks)
        chatMessages[chatMessages.count - 1]["content"] = merged
    }

    private static func appendPlainText(
        _ text: String,
        role: String,
        to chatMessages: inout [[String: Any]]
    ) {
        guard let last = chatMessages.last, (last["role"] as? String) == role else {
            chatMessages.append(["role": role, "content": text])
            return
        }
        if let prev = last["content"] as? String {
            chatMessages[chatMessages.count - 1]["content"] = prev + "\n\n" + text
            return
        }
        var blocks = existingBlocks(from: last, dropWhitespaceOnlyText: false)
        if !text.isEmpty {
            blocks.append(["type": "text", "text": text])
        }
        chatMessages[chatMessages.count - 1]["content"] = blocks
    }

    private static func existingBlocks(
        from message: [String: Any],
        dropWhitespaceOnlyText: Bool
    ) -> [[String: Any]] {
        if let existing = message["content"] as? [[String: Any]] {
            return existing
        }
        if let prev = message["content"] as? String {
            let isBlank = dropWhitespaceOnlyText
                ? prev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                : prev.isEmpty
            return isBlank ? [] : [["type": "text", "text": prev]]
        }
        return []
    }

    static func encodeTools(from tools: [LLMToolDefinition]?) -> [[String: Any]] {
        (tools ?? []).compactMap { tool in
            guard let data = tool.parametersJSON.data(using: .utf8),
                  let params = try? JSONSerialization.jsonObject(with: data) else {
                return nil
            }
            return [
                "name": tool.name,
                "description": tool.description,
                "input_schema": params,
            ]
        }
    }

    static func estimateToolsTokens(_ mappedTools: [[String: Any]]) -> Int {
        guard !mappedTools.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: mappedTools, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return 0
        }
        return TokenEstimator.estimate(json)
    }

    static func estimateMessageContentTokens(_ content: Any?) -> Int {
        if let text = content as? String {
            return text.isEmpty ? 0 : TokenEstimator.estimate(text)
        }
        if let blocks = content as? [[String: Any]] {
            return blocks.reduce(0) { sum, block in
                var blockTokens = 0
                if let text = block["text"] as? String, !text.isEmpty {
                    blockTokens += TokenEstimator.estimate(text)
                }
                if let toolResult = block["content"] as? String, !toolResult.isEmpty {
                    blockTokens += TokenEstimator.estimate(toolResult)
                }
                if let name = block["name"] as? String, !name.isEmpty {
                    blockTokens += TokenEstimator.estimate(name)
                }
                if let input = block["input"],
                   JSONSerialization.isValidJSONObject(input),
                   let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
                   let json = String(data: data, encoding: .utf8) {
                    blockTokens += TokenEstimator.estimate(json)
                }
                return sum + blockTokens
            }
        }
        return 0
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
            let input: AnyCodableValue?

            var inputObject: Any? { input?.jsonValue }
        }
        let content: [ContentBlock]?
        let stop_reason: String?
        let usage: UsagePayload?
        let error: APIError?
    }
}

/// 轻量 JSON 值包装，用于将 Anthropic `tool_use.input` 还原为 JSON 字符串。
enum AnyCodableValue: Decodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let b = try? container.decode(Bool.self) { self = .bool(b); return }
        if let d = try? container.decode(Double.self) { self = .number(d); return }
        if let s = try? container.decode(String.self) { self = .string(s); return }
        if let arr = try? container.decode([AnyCodableValue].self) { self = .array(arr); return }
        if let obj = try? container.decode([String: AnyCodableValue].self) { self = .object(obj); return }
        self = .null
    }

    var jsonValue: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .array(let arr): return arr.map(\.jsonValue)
        case .object(let obj): return obj.mapValues(\.jsonValue)
        case .null: return NSNull()
        }
    }
}
