import CoreModelKit
import Foundation

/// 流式事件枚举。
public enum LLMStreamEvent: Equatable, Sendable {
    case delta(String)
    case reasoning(String)
    case reasoningSignature(String)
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

/// 线格式请求体的统一编码入口：固定键序并保留斜杠，保证服务端 KV Cache 前缀稳定。
public enum LLMWireJSON {
    public static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        do {
            return try encoder.encode(value)
        } catch {
            assertionFailure("LLMWireJSON encode failed: \(error)")
            return Data("{}".utf8)
        }
    }
}
