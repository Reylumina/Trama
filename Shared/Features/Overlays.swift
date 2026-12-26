import CoreModelKit
import SwiftUI

/// 底部轻提示。
///
/// 只写结果（「已插入正文」），一次一条，用系统材质浮在内容上，自动消失；
/// 淡入淡出与位移统一走 `motionLayout`，减弱动态效果时由 `Theme.motion` 关闭动画。
struct ToastView: View {
    let text: String
    /// 可选的动作按钮（「撤销」一类）。没有动作时就是纯文字提示。
    var actionTitle: String?
    var action: (() -> Void)?

    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            Text(text)
                .font(Theme.label)
                .foregroundStyle(.primary)
            if let actionTitle, let action {
                Button(actionTitle) {
                    store.feedback.dismissToast()
                    action()
                }
                .font(Font.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
                .frame(minHeight: Theme.Layout.hitTarget)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.s)
        .glassSurface(Capsule())
        .accessibilityAddTraits(.isStaticText)
    }
}

/// 轻提示的展示与自动消失。根视图和 sheet 共用一套计时逻辑，
/// 避免两处分别维护 `Task.sleep` 与取消逻辑。
struct ToastPresenter: View {
    let toast: AppToast
    var bottomPadding: CGFloat = Theme.Spacing.xxl

    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ToastView(
            text: toast.message,
            actionTitle: toast.actionTitle,
            action: toast.action
        )
            .padding(.bottom, bottomPadding)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            .task(id: toast.id) {
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                withAnimation(Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)) {
                    store.feedback.dismissToast(id: toast.id)
                }
            }
    }
}

/// 顶部错误条。可点关闭。
struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        VStack {
            HStack(alignment: .top, spacing: Theme.Spacing.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(Theme.metadata)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(Font.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(
                            minWidth: Theme.Layout.hitTarget,
                            minHeight: Theme.Layout.hitTarget
                        )
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("关闭")
            }
            .padding(Theme.Spacing.m)
            .glassSurface(radius: Theme.Radius.medium)
            .padding(Theme.Spacing.l)
            Spacer()
        }
    }
}

/// sheet 内的轻提示。根视图的 toast 会被 sheet 的展示层盖住，
/// 在会写 `store.feedback.toast` 的 sheet 根上挂这一层。
struct SheetToastOverlay: ViewModifier {
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let toast = store.feedback.toast {
                ToastPresenter(toast: toast)
            }
        }
    }
}

extension View {
    /// 在 sheet 里也能看到全局轻提示。
    func sheetToast() -> some View {
        modifier(SheetToastOverlay())
    }
}
