import Foundation

/// 全局轻提示值：一次展示一条，动作按钮与文案随同一条提示原子替换或清除。
public struct AppToast: Equatable {
    public let id: UUID
    public var message: String
    public var actionTitle: String?
    public var action: (() -> Void)?

    public init(
        id: UUID = UUID(),
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.id = id
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public static func == (lhs: AppToast, rhs: AppToast) -> Bool {
        lhs.id == rhs.id
    }
}

extension AppToast: ExpressibleByStringInterpolation {
    public init(stringLiteral value: String) {
        self.init(message: value)
    }

    public init(stringInterpolation: DefaultStringInterpolation) {
        self.init(message: String(stringInterpolation: stringInterpolation))
    }
}
