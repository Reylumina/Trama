import SwiftUI
import UIKit

/// 声明式上下文菜单项，仅在长按触发时惰性转换为 `UIAction`。
struct ContextMenuAction {
    let title: String
    let systemImage: String
    let isDestructive: Bool
    let isDisabled: Bool
    let handler: @MainActor () -> Void

    init(
        _ title: String,
        systemImage: String,
        destructive: Bool = false,
        disabled: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isDestructive = destructive
        self.isDisabled = disabled
        self.handler = action
    }

    @MainActor
    func makeUIAction() -> UIAction {
        var attributes: UIMenuElement.Attributes = []
        if isDestructive { attributes.insert(.destructive) }
        if isDisabled { attributes.insert(.disabled) }
        let perform = handler
        return UIAction(
            title: title,
            image: UIImage(systemName: systemImage),
            attributes: attributes
        ) { _ in
            MainActor.assumeIsolated {
                perform()
            }
        }
    }
}

/// 上下文菜单分组，每组在系统菜单中以分隔线隔开。
struct ContextMenuSection {
    let actions: [ContextMenuAction]

    init(@ContextMenuActionBuilder _ build: () -> [ContextMenuAction]) {
        self.actions = build()
    }
}

@resultBuilder
enum ContextMenuActionBuilder {
    static func buildExpression(_ expression: ContextMenuAction) -> [ContextMenuAction] {
        [expression]
    }

    static func buildExpression(_ expression: [ContextMenuAction]) -> [ContextMenuAction] {
        expression
    }

    static func buildBlock(_ components: [ContextMenuAction]...) -> [ContextMenuAction] {
        components.flatMap { $0 }
    }

    static func buildOptional(_ component: [ContextMenuAction]?) -> [ContextMenuAction] {
        component ?? []
    }

    static func buildEither(first component: [ContextMenuAction]) -> [ContextMenuAction] {
        component
    }

    static func buildEither(second component: [ContextMenuAction]) -> [ContextMenuAction] {
        component
    }

    static func buildArray(_ components: [[ContextMenuAction]]) -> [ContextMenuAction] {
        components.flatMap { $0 }
    }
}

@resultBuilder
enum ContextMenuSectionBuilder {
    static func buildExpression(_ expression: ContextMenuSection) -> [ContextMenuSection] {
        [expression]
    }

    static func buildExpression(_ expression: [ContextMenuSection]) -> [ContextMenuSection] {
        expression
    }

    static func buildBlock(_ components: [ContextMenuSection]...) -> [ContextMenuSection] {
        components.flatMap { $0 }
    }

    static func buildOptional(_ component: [ContextMenuSection]?) -> [ContextMenuSection] {
        component ?? []
    }

    static func buildEither(first component: [ContextMenuSection]) -> [ContextMenuSection] {
        component
    }

    static func buildEither(second component: [ContextMenuSection]) -> [ContextMenuSection] {
        component
    }

    static func buildArray(_ components: [[ContextMenuSection]]) -> [ContextMenuSection] {
        components.flatMap { $0 }
    }
}

extension View {
    /// 透明覆盖层挂载 `UIContextMenuInteraction`：原地弹出原生菜单且不展示抬起预览卡，
    /// 同时注册 VoiceOver 自定义动作，方便无障碍用户触发全部菜单项。
    @ViewBuilder
    func writerContextMenu(
        enabled: Bool = true,
        sections: (@MainActor () -> [ContextMenuSection])?
    ) -> some View {
        if enabled, let sections {
            overlay {
                WriterContextMenuOverlay(buildSections: sections)
            }
            .accessibilityActions {
                ForEach(
                    Array(sections().flatMap(\.actions).enumerated()),
                    id: \.offset
                ) { _, item in
                    Button(item.title, action: item.handler)
                        .disabled(item.isDisabled)
                }
            }
        } else {
            self
        }
    }
}

private struct WriterContextMenuOverlay: UIViewRepresentable {
    let buildSections: @MainActor () -> [ContextMenuSection]

    func makeCoordinator() -> Coordinator {
        Coordinator(buildSections: buildSections)
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))

        let anchor = context.coordinator.anchorView
        anchor.backgroundColor = .clear
        anchor.isUserInteractionEnabled = false
        container.addSubview(anchor)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.buildSections = buildSections
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        let anchorView = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        var buildSections: @MainActor () -> [ContextMenuSection]

        init(buildSections: @escaping @MainActor () -> [ContextMenuSection]) {
            self.buildSections = buildSections
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            anchorView.center = location
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return UIMenu(children: []) }
                    let nonEmpty = self.buildSections().filter { !$0.actions.isEmpty }
                    if nonEmpty.count <= 1 {
                        return UIMenu(
                            title: "",
                            children: nonEmpty.first?.actions.map { $0.makeUIAction() } ?? []
                        )
                    }
                    let groups = nonEmpty.map { section in
                        UIMenu(
                            title: "",
                            options: .displayInline,
                            children: section.actions.map { $0.makeUIAction() }
                        )
                    }
                    return UIMenu(title: "", children: groups)
                }
            }
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
        ) -> UITargetedPreview? {
            emptyPreview(in: interaction.view)
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
        ) -> UITargetedPreview? {
            emptyPreview(in: interaction.view)
        }

        private func emptyPreview(in container: UIView?) -> UITargetedPreview? {
            guard let container else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath()
            let target = UIPreviewTarget(container: container, center: anchorView.center)
            return UITargetedPreview(view: anchorView, parameters: parameters, target: target)
        }
    }
}
