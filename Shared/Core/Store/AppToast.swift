import Foundation

/// 全局轻提示值：一次展示一条，动作按钮与文案随同一条提示原子替换或清除。
struct AppToast: Equatable {
    let id: UUID
    var message: String
    var actionTitle: String?
    var action: (() -> Void)?

    init(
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

    static func == (lhs: AppToast, rhs: AppToast) -> Bool {
        lhs.id == rhs.id
    }
}

extension AppToast: ExpressibleByStringInterpolation {
    init(stringLiteral value: String) {
        self.init(message: value)
    }

    init(stringInterpolation: DefaultStringInterpolation) {
        self.init(message: String(stringInterpolation: stringInterpolation))
    }
}
