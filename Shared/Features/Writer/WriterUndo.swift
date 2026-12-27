// 创作页正文插入/追加的系统撤销栈入口（完全基于 SwiftUI `@Environment(\.undoManager)`）。

import CoreModelKit
import Foundation
import Observation
import UIKit

/// 单次正文插入或追加在 `UndoManager` 上的可逆动作（需由调用方维持强引用）。
@MainActor
final class WriterBodyUndoAction {
    nonisolated(unsafe) private weak var undoManager: UndoManager?
    private let session: ProjectSession
    private let store: AppStore
    private let actionName: String
    private let onUndo: (() -> Void)?
    private let onRedo: (() -> Void)?

    /// 当前仍在正文里的那一次插入或追加。重做成功后会换成新回执。
    private var receipt: BodyAppendReceipt
    /// 上一次撤销的段落，供重做时按原位置插回。
    private var undoneReceipt: BodyAppendReceipt?

    init(
        receipt: BodyAppendReceipt,
        actionName: String,
        undoManager: UndoManager,
        session: ProjectSession,
        store: AppStore,
        onUndo: (() -> Void)? = nil,
        onRedo: (() -> Void)? = nil
    ) {
        self.receipt = receipt
        self.actionName = actionName
        self.undoManager = undoManager
        self.session = session
        self.store = store
        self.onUndo = onUndo
        self.onRedo = onRedo
    }

    /// 把这次正文变更的撤销动作登记进系统栈（窗口栈或备用撤销栈）。
    func registerInitialUndo() {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            target.undo()
        }
        undoManager.setActionName(actionName)
    }

    func detachFromUndoManager() {
        undoManager?.removeAllActions(withTarget: self)
    }

    /// 撤销提示条上的「撤销」按钮：栈顶动作名与本次动作一致时走系统栈，否则只撤回本次动作。
    func undoViaButton() {
        guard session.bodyAppendReceipts.last?.id == receipt.id else {
            store.feedback.toast = "没有可撤销的插入"
            return
        }
        if let undoManager, undoManager.canUndo, undoManager.undoActionName == actionName {
            undoManager.undo()
        } else {
            undoManager?.removeAllActions(withTarget: self)
            removeInsertion()
        }
    }

    /// 撤销：移除这次插入或追加，并把重做登记进同一个撤销栈。
    func undo() {
        guard removeInsertion() != nil, let undoManager else { return }
        // UndoManager 的语义：撤销过程中登记的 registerUndo 进入重做栈。
        undoManager.registerUndo(withTarget: self) { target in
            target.redo()
        }
        undoManager.setActionName(actionName)
    }

    /// 重做：把刚才撤掉的段落插回原位置。
    ///
    /// 插入位置限制在当前正文有效长度内，重做生成新回执以保持后续撤销链条。
    func redo() {
        guard let undone = undoneReceipt else { return }
        let inserted = session.insertIntoManuscript(undone.text, at: undone.location)
        guard !inserted.text.isEmpty else {
            store.feedback.toast = "无法重做：正文当前处于窗口编辑或只读状态"
            return
        }
        receipt = inserted
        undoneReceipt = nil
        onRedo?()
        store.feedback.toast = "已重做"
        // 重做过程中登记的 registerUndo 回到撤销栈。
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            target.undo()
        }
        undoManager.setActionName(actionName)
    }

    /// 执行移除；仅在成功时提示「已撤销」。
    ///
    /// 若无有效回执或原插入位置文本已发生变更，提示对应原因。
    @discardableResult
    private func removeInsertion() -> BodyAppendReceipt? {
        guard session.bodyAppendReceipts.last?.id == receipt.id else {
            store.feedback.toast = "没有可撤销的插入"
            return nil
        }
        guard let undone = session.undoLastBodyAppend() else {
            store.feedback.toast = "插入位置已被改动，无法撤销"
            return nil
        }
        undoneReceipt = undone
        onUndo?()
        store.feedback.toast = "已撤销"
        return undone
    }
}

/// 撤销栈的可观察状态：菜单里的「撤销 / 重做」要跟着栈顶变化刷新。
@MainActor
@Observable
final class WriterUndoState {
    static let maxUndoLevels = 50

    private(set) var canUndo = false
    private(set) var canRedo = false
    private(set) var undoTitle = "撤销"
    private(set) var redoTitle = "重做"

    let manager: UndoManager
    /// 通知令牌。deinit 是非隔离上下文，读这个属性不能让编译器报隔离错误；
    /// 令牌只在主线程写入，removeObserver 本身线程安全。
    @ObservationIgnored
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(manager: UndoManager) {
        self.manager = manager
        if manager.levelsOfUndo == 0 || manager.levelsOfUndo > Self.maxUndoLevels {
            manager.levelsOfUndo = Self.maxUndoLevels
        }
        let center = NotificationCenter.default
        for name in [
            Notification.Name.NSUndoManagerDidUndoChange,
            Notification.Name.NSUndoManagerDidRedoChange,
            Notification.Name.NSUndoManagerDidCloseUndoGroup,
            Notification.Name.NSUndoManagerWillCloseUndoGroup,
        ] {
            observers.append(center.addObserver(forName: name, object: manager, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func refresh() {
        canUndo = manager.canUndo
        canRedo = manager.canRedo
        undoTitle = manager.undoMenuItemTitle
        redoTitle = manager.redoMenuItemTitle
    }

    func undo() {
        manager.undo()
        refresh()
    }

    func redo() {
        manager.redo()
        refresh()
    }
}
