import AppKit
import Foundation

/// 测试运行态下的无打扰窗口与进程激活控制：
/// - 正式运行态（非 XCTest）或显式设置 `SAFARIER_TEST_VISIBLE_WINDOWS=1` 时完全透传，不改变任何既有行为；
/// - 单元测试运行态默认生效：
///   1. 跳过进程级前台激活（`NSApp.activate`），彻底避免抢走宿主机当前应用的键盘焦点；
///   2. 对测试窗口及其附属 Sheet 应用全透明、无阴影、鼠标穿透与无动画属性，
///      同时完整保留 `isVisible`、`NSApp.orderedWindows` 顺序、`firstResponder`、`tabGroup`、`frame` 与 `WKWebView` 真实渲染语义。
@MainActor
enum TestWindowPresentation {
    /// 当前进程是否处于静默无打扰测试模式。
    nonisolated static var isQuietTesting: Bool {
        isQuietTesting(environment: ProcessInfo.processInfo.environment)
    }

    /// 供单元测试注入环境变量字典验证开关优先级。
    /// 仅依赖运行进程真实加载了 XCTest（`NSClassFromString("XCTestCase") != nil`），
    /// 避免外部测试脚手架未清理 `XCTestConfigurationFilePath` 时误伤独立启动的正式 `Safarier.app`。
    nonisolated static func isQuietTesting(environment: [String: String], hasXCTestRuntime: Bool = NSClassFromString("XCTestCase") != nil) -> Bool {
        guard hasXCTestRuntime else { return false }
        return environment["SAFARIER_TEST_VISIBLE_WINDOWS"] != "1"
    }

    /// 进程级前台激活：静默测试模式下直接跳过，防止把测试进程拉到前台抢焦点。
    static func activateApp(ignoringOtherApps flag: Bool = true) {
        guard !isQuietTesting else { return }
        NSApp.activate(ignoringOtherApps: flag)
    }

    /// 进程级激活策略切换：静默测试模式下跳过，避免测试进程变成常规前台应用进入 Dock 并抢焦点。
    static func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        guard !isQuietTesting else { return }
        NSApp.setActivationPolicy(policy)
    }

    /// 静默模式透明度：高于 1/255 阈值以确保 macOS WindowServer 维持真实 Z-order 与 Sheet 语义，同时在视觉上几乎不可见。
    static let quietAlphaValue: CGFloat = 0.005

    /// 为窗口应用测试态静默属性（视觉不可见、无阴影、鼠标穿透、关闭动画），不改动窗口真实坐标、尺寸或可见标记。
    static func silenceIfTesting(_ window: NSWindow) {
        guard isQuietTesting else { return }
        if window.alphaValue != quietAlphaValue {
            window.alphaValue = quietAlphaValue
        }
        if window.hasShadow {
            window.hasShadow = false
        }
        if !window.ignoresMouseEvents {
            window.ignoresMouseEvents = true
        }
        if window.animationBehavior != .none {
            window.animationBehavior = .none
        }
    }

    /// 静默展示窗口：在静默测试模式下先剥离可见外观、阴影与鼠标拦截，再按原语义更新本进程 `orderedWindows` 层级（因未调用 `NSApp.activate`，不会抢占宿主机前台焦点）。
    static func present(_ window: NSWindow, makeKey: Bool = true) {
        silenceIfTesting(window)
        if makeKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    /// 静默后置窗口。
    static func sendToBack(_ window: NSWindow) {
        silenceIfTesting(window)
        window.orderBack(nil)
    }

    /// 在 `NSAlert.beginSheetModal(for:)` 前同步静默其弹窗窗口，防止孤立可见弹窗浮现。
    static func silenceAlertSheetIfTesting(_ alert: NSAlert) {
        guard isQuietTesting else { return }
        silenceIfTesting(alert.window)
    }
}
