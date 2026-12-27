import SwiftUI
import UIKit

extension View {
    /// 滚动时收起键盘。
    func keyboardDismissOnScroll() -> some View {
        scrollDismissesKeyboard(.interactively)
    }
}

/// 统一收起当前第一响应者与键盘。
enum KeyboardDismissal {
    @MainActor
    static func dismiss() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}
