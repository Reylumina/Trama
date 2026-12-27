import Foundation

/// 单条对话消息在上下文组装中的参与策略（非破坏性，不影响本地展示与存档）。
public enum MessageContextMode: String, Codable, Hashable, Sendable {
    case normal
    case summaryOnly
    case excluded
}

/// 写作台中的一条消息。
public struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    public enum Role: String, Codable, Hashable, Sendable {
        case user
        case assistant
        case system
    }

    public var id: String
    public var role: Role
    public var variants: [String]
    public var selectedVariant: Int
    public var createdAt: Date
    public var model: String?
    public var variantReasonings: [String]?
    public var contextMode: MessageContextMode
    public var prunedSummary: String

    public var content: String {
        get {
            guard variants.indices.contains(selectedVariant) else { return "" }
            return variants[selectedVariant]
        }
        set {
            if variants.indices.contains(selectedVariant) {
                variants[selectedVariant] = newValue
            } else if variants.isEmpty {
                variants = [newValue]
                selectedVariant = 0
            } else {
                let clamped = max(0, min(selectedVariant, variants.count - 1))
                selectedVariant = clamped
                variants[clamped] = newValue
            }
        }
    }

    public var reasoning: String? {
        guard let list = variantReasonings,
              list.indices.contains(selectedVariant) else { return nil }
        let text = list[selectedVariant]
        return text.isEmpty ? nil : text
    }

    public mutating func setReasoning(_ text: String?, forVariant index: Int) {
        let value = text ?? ""
        if value.isEmpty, variantReasonings == nil { return }
        var list = variantReasonings ?? Array(repeating: "", count: variants.count)
        while list.count < variants.count { list.append("") }
        if list.indices.contains(index) {
            list[index] = value
        }
        variantReasonings = list
    }

    public var hasBranches: Bool { variants.count > 1 }

    public init(
        id: String = UUID().uuidString,
        role: Role,
        content: String = "",
        createdAt: Date = Date(),
        model: String? = nil,
        variantReasonings: [String]? = nil,
        contextMode: MessageContextMode = .normal,
        prunedSummary: String = ""
    ) {
        self.id = id
        self.role = role
        self.variants = [content]
        self.selectedVariant = 0
        self.createdAt = createdAt
        self.model = model
        self.variantReasonings = variantReasonings
        self.contextMode = contextMode
        self.prunedSummary = prunedSummary
    }
}
