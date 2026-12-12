import AppKit
import SwiftUI

/// 允许内部视图（例如保存中/导入中状态）声明当前弹窗暂时禁止点击外部关闭。
private struct OutsideClickDismissDisabledPreferenceKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// 为 macOS SwiftUI `.sheet` 弹窗增加「点击弹框外父窗口区域关闭」能力：
/// - 仅在当前弹窗是父窗口的最顶层 sheet、无子弹窗（Alert/OpenPanel/嵌套 sheet）且未禁用关闭时生效；
/// - 消费触发关闭的 `leftMouseDown` 事件，避免 macOS 对被模态锁住的父窗口发出提示音；
/// - 视图离开窗口或销毁时彻底移除事件监听，零泄漏。
enum SheetOutsideClickDismiss {
    /// 纯几何与状态判定，便于离线单元测试覆盖。
    static func shouldDismiss(
        eventWindowIsParent: Bool,
        clickPointInScreen: NSPoint,
        sheetFrame: NSRect,
        hasChildSheet: Bool,
        hasVisibleChildWindow: Bool = false,
        hasAppModalWindow: Bool = false,
        isDisabled: Bool
    ) -> Bool {
        guard eventWindowIsParent,
              !hasChildSheet,
              !hasVisibleChildWindow,
              !hasAppModalWindow,
              !isDisabled else {
            return false
        }
        return !sheetFrame.contains(clickPointInScreen)
    }
}

private struct SheetOutsideClickMonitorView: NSViewRepresentable {
    let isDisabled: Bool
    let onDismiss: @MainActor () -> Void

    func makeNSView(context: Context) -> MonitorHostView {
        let view = MonitorHostView()
        view.isDisabled = isDisabled
        view.onDismiss = onDismiss
        return view
    }

    func updateNSView(_ nsView: MonitorHostView, context: Context) {
        nsView.isDisabled = isDisabled
        nsView.onDismiss = onDismiss
    }

    static func dismantleNSView(_ nsView: MonitorHostView, coordinator: ()) {
        nsView.stopMonitoring()
    }

    @MainActor
    final class MonitorHostView: NSView {
        var isDisabled = false
        var onDismiss: (@MainActor () -> Void)?
        private var eventMonitor: Any?
        private var isDismissing = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                isDismissing = false
                startMonitoringIfNeeded()
            } else {
                stopMonitoring()
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                stopMonitoring()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        deinit {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        private func startMonitoringIfNeeded() {
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self,
                      !self.isDismissing,
                      let sheetWindow = self.window,
                      sheetWindow.isVisible,
                      let parentWindow = sheetWindow.sheetParent,
                      parentWindow.attachedSheet === sheetWindow else {
                    return event
                }
                let screenPoint = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) }
                    ?? NSEvent.mouseLocation
                let hasVisibleChildWindow = sheetWindow.childWindows?.contains(where: { $0.isVisible }) == true
                let hasAppModalWindow = NSApp.modalWindow != nil
                let shouldDismiss = SheetOutsideClickDismiss.shouldDismiss(
                    eventWindowIsParent: event.window === parentWindow,
                    clickPointInScreen: screenPoint,
                    sheetFrame: sheetWindow.frame,
                    hasChildSheet: sheetWindow.attachedSheet != nil,
                    hasVisibleChildWindow: hasVisibleChildWindow,
                    hasAppModalWindow: hasAppModalWindow,
                    isDisabled: self.isDisabled
                )
                guard shouldDismiss else { return event }
                self.isDismissing = true
                let dismissAction = self.onDismiss
                DispatchQueue.main.async {
                    dismissAction?()
                }
                return nil
            }
        }

        func stopMonitoring() {
            isDismissing = false
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
                eventMonitor = nil
            }
        }
    }
}

private struct DismissOnOutsideClickModifier: ViewModifier {
    let isDisabled: Bool
    let action: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var childDisabled = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(OutsideClickDismissDisabledPreferenceKey.self) { disabled in
                childDisabled = disabled
            }
            .background(
                SheetOutsideClickMonitorView(
                    isDisabled: isDisabled || childDisabled,
                    onDismiss: {
                        if let action {
                            action()
                        } else {
                            dismiss()
                        }
                    }
                )
                .frame(width: 0, height: 0)
            )
    }
}

extension View {
    /// 挂载到 `.sheet` 根内容视图：点击弹窗外父窗口区域时关闭当前弹窗。
    func dismissOnOutsideClick(
        isDisabled: Bool = false,
        action: (@MainActor () -> Void)? = nil
    ) -> some View {
        modifier(DismissOnOutsideClickModifier(isDisabled: isDisabled, action: action))
    }

    /// 供弹窗内部视图声明当前正处于保存/导入等不可打断状态，临时禁用点外关闭。
    func outsideClickDismissDisabled(_ disabled: Bool) -> some View {
        preference(key: OutsideClickDismissDisabledPreferenceKey.self, value: disabled)
    }
}
