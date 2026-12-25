import Foundation

/// 单条对话消息在上下文组装中的参与策略（非破坏性，不影响本地展示与存档）。
enum MessageContextMode: String, Codable, Hashable {
    /// 正常发送完整内容。
    case normal
    /// 发送中性事实摘要，隔离原感官/细节描写对注意力的干扰。
    case summaryOnly
    /// 暂时不发给模型，但仍保留在本地对话流中。
    case excluded
}

/// Muse 里的一条消息。
///
/// 分支/版本用 `variants` 表达：同一条助手回复重新生成时追加一个变体，
/// 切换变体只改 `selectedVariant`，不新增消息。这样正文锚点不会因为
/// 重新生成而失效。
struct ChatMessage: Identifiable, Codable, Hashable {
    enum Role: String, Codable {
        case user
        case assistant
        case system
    }

    var id: String
    var role: Role
    var variants: [String]
    var selectedVariant: Int
    var createdAt: Date
    /// 生成该回复所使用的模型名称，便于历史回溯。
    var model: String?
    /// 各版本对应的思考过程（思维链），与 `variants` 下标一一对应；nil 表示未记录。
    var variantReasonings: [String]?
    /// 上下文剪枝策略；缺省为 `.normal`。
    var contextMode: MessageContextMode
    /// 当 `contextMode == .summaryOnly` 时发给模型的中性摘要。
    var prunedSummary: String

    var content: String {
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
            }
        }
    }

    var reasoning: String? {
        guard let list = variantReasonings,
              list.indices.contains(selectedVariant) else { return nil }
        let text = list[selectedVariant]
        return text.isEmpty ? nil : text
    }

    mutating func setReasoning(_ text: String?, forVariant index: Int) {
        let value = text ?? ""
        if value.isEmpty, variantReasonings == nil { return }
        var list = variantReasonings ?? Array(repeating: "", count: variants.count)
        while list.count < variants.count { list.append("") }
        if list.indices.contains(index) {
            list[index] = value
        }
        variantReasonings = list
    }

    var hasBranches: Bool { variants.count > 1 }

    init(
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

