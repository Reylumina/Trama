import CoreModelKit
import Foundation
import Observation

/// 全局反馈中心：集中承载轻提示与错误条状态。
@MainActor
@Observable
final class FeedbackCenter {
    /// 轻提示（文案与动作按钮），界面弹出横幅后清空。
    var toast: AppToast?
    /// 全局错误条文案，界面关闭后清空。
    var errorMessage: String?

    /// 轻提示，附可选操作（如「撤销」）。
    func showToast(_ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        toast = AppToast(message: text, actionTitle: actionTitle, action: action)
    }

    /// 清空当前轻提示（文案与动作按钮一并清除）。
    func dismissToast() {
        toast = nil
    }

    /// 仅当当前展示的仍是同一条提示时清空，避免旧计时器清掉新提示。
    func dismissToast(id: UUID) {
        guard toast?.id == id else { return }
        toast = nil
    }

    /// 上报全局错误条。
    func reportError(_ message: String) {
        errorMessage = message
    }

    /// 清空全局错误条。
    func clearError() {
        errorMessage = nil
    }
}
