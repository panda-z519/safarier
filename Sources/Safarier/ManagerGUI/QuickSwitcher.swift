import AppKit
import Combine
import SwiftUI
import SafarierCore

/// 快速切换面板（⌥⌘K）：输入环境名称、分组、备注、代理、网卡或网址（支持拼音与首字母）即可打开或切换到对应环境。
/// 归属图形管理器进程，因为只有管理器能执行完整启动前检查；浏览器窗口通过 `ManagerWakeup` 唤醒它，按 Esc 关闭时焦点交回发起浏览器。
@MainActor
final class QuickSwitcherController: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        /// 焦点不在输入框内时按 Esc 也能关闭面板。
        var onCancel: () -> Void = {}
        override func cancelOperation(_ sender: Any?) { onCancel() }
    }

    private let model: ManagerModel
    /// 启动失败时由主窗口展示弹窗，主窗口此时可能处于关闭状态。
    private let showMainWindow: () -> Void
    private var panel: Panel?
    private(set) var previousApplication: NSRunningApplication?
    private var messageObserver: AnyCancellable?
    private var launchObserver: AnyCancellable?
    private var shownAt = Date.distantPast

    init(model: ManagerModel, showMainWindow: @escaping () -> Void) {
        self.model = model
        self.showMainWindow = showMainWindow
    }

    var isVisible: Bool { panel?.isVisible == true }

    func toggle(returningTo requester: Int32? = nil) {
        if isVisible {
            dismiss(returning: true)
        } else {
            show(returningTo: requester)
        }
    }

    func show(returningTo requester: Int32? = nil) {
        guard !isVisible else {
            if let panel { TestWindowPresentation.present(panel) }
            return
        }
        model.reload()
        // 若管理器刚为此请求启动并已前置，需以浏览器传来的 PID 作为 Esc 返回目标。
        let previous = requester.flatMap { NSRunningApplication(processIdentifier: $0) } ?? NSWorkspace.shared.frontmostApplication
        previousApplication = previous?.processIdentifier == getpid() ? nil : previous

        let panel = Panel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        panel.title = L10n.text("快速切换环境")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss(returning: true) }
        // 每次唤出都构造全新视图，确保输入框总是以空查询开局，并自动同步当前外观与侧栏风格。
        let content = NSHostingView(rootView: QuickSwitcherRootView(
            model: model,
            onOpen: { [weak self] in self?.open($0) },
            onCancel: { [weak self] in self?.dismiss(returning: true) }
        ))
        content.sizingOptions = []
        panel.contentView = content
        if let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: frame.minY + (frame.height - panel.frame.height) * 0.65
            ))
        }
        self.panel = panel
        shownAt = Date()
        // 先展示面板再激活应用：避免无窗口激活时触发 `applicationDidBecomeActive` 意外弹出主窗口。
        TestWindowPresentation.present(panel)
        TestWindowPresentation.activateApp(ignoringOtherApps: true)
    }

    func open(_ profile: Profile) {
        dismiss(returning: false)
        messageObserver = model.$message.dropFirst().compactMap { $0 }.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.showMainWindow() }
        }
        model.openOrBringToFront(profile)
        // 启动阶段结束后立即退订，避免后续无关提示错误拉起主窗口。
        guard model.runState(profile.id) == .starting else { return stopObservingLaunch() }
        launchObserver = model.$starting.filter { !$0.contains(profile.id) }.sink { [weak self] _ in
            // 模型会先清理 starting 状态再写入错误 message，延后一拍退订以捕获同步报错。
            DispatchQueue.main.async { [weak self] in self?.stopObservingLaunch() }
        }
    }

    private func stopObservingLaunch() {
        messageObserver = nil
        launchObserver = nil
    }

    private func dismiss(returning: Bool) {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panel.close()
        if returning, !TestWindowPresentation.isQuietTesting {
            previousApplication?.activate(options: [])
        }
        previousApplication = nil
    }

    /// 点击其他位置时收起面板；刚唤出 0.5 秒内系统可能短暂偏爱主窗口，期间重新夺回焦点。
    func windowDidResignKey(_ notification: Notification) {
        let isAppearing = Date().timeIntervalSince(shownAt) < 0.5
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, !panel.isKeyWindow else { return }
            if isAppearing {
                TestWindowPresentation.present(panel)
            } else {
                self.dismiss(returning: false)
            }
        }
    }
}

/// 绑定持久化的侧栏风格与配色主题，确保快速切换面板始终以高对比度语义色板渲染。
private struct QuickSwitcherRootView: View {
    @ObservedObject var model: ManagerModel
    let onOpen: (Profile) -> Void
    let onCancel: () -> Void
    @AppStorage(ManagerSidebarStyle.defaultsKey) private var sidebarStyleRawValue = ManagerSidebarStyle.defaultStyle.rawValue
    @AppStorage(ManagerColorTheme.defaultsKey) private var colorThemeRawValue = ManagerColorTheme.defaultTheme.rawValue

    private var currentSidebarStyle: ManagerSidebarStyle {
        ManagerSidebarStyle.resolve(sidebarStyleRawValue)
    }

    private var currentColorTheme: ManagerColorTheme {
        ManagerColorTheme.resolve(colorThemeRawValue)
    }

    var body: some View {
        ManagerAppearanceProvider(sidebarStyle: currentSidebarStyle, colorTheme: currentColorTheme) {
            QuickSwitcherView(model: model, onOpen: onOpen, onCancel: onCancel)
        }
        .tint(currentColorTheme.accentColor)
    }
}

struct QuickSwitcherView: View {
    @ObservedObject var model: ManagerModel
    let onOpen: (Profile) -> Void
    let onCancel: () -> Void
    @Environment(\.managerAppearancePalette) private var palette
    @State private var query = ""
    @State private var selected: UUID?
    @State private var wantsFocus = true

    var body: some View {
        let hits = model.quickSwitcherHits(query)
        let ids = hits.map(\.id)
        let target = ResultNavigation.target(selected: selected, in: ids)
        VStack(spacing: 0) {
            ProfileSearchField(
                text: $query,
                prompt: L10n.text("搜索环境、账号或备注"),
                size: .large,
                wantsFocus: wantsFocus,
                onFocused: { wantsFocus = false }
            ) { command in
                switch command {
                case .next:
                    selected = ResultNavigation.neighbor(of: target, in: ids, offset: 1)
                case .previous:
                    selected = ResultNavigation.neighbor(of: target, in: ids, offset: -1)
                case .open:
                    if let hit = hits.first(where: { $0.id == target }) {
                        onOpen(hit.profile)
                    } else {
                        NSSound.beep()
                    }
                case .cancel:
                    onCancel()
                }
                return true
            }
            .padding(12)

            Divider()

            if hits.isEmpty {
                Group {
                    if model.profiles.isEmpty {
                        Text("还没有环境")
                            .foregroundStyle(palette.secondaryText)
                    } else {
                        NoSearchResults(query: query)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                results(hits, target: target)
            }

            Divider()

            Text("↩ 打开或切换到环境 · ↑↓ 选择 · Esc 关闭")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.sidebarBottomBarBackground)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.windowBackground)
        // 面板启用了透明标题栏，忽略顶部安全区避免内容整体下移。
        .ignoresSafeArea()
        .onChange(of: query) { _, _ in selected = nil }
    }

    private func results(_ hits: [ProfileSearchHit], target: UUID?) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(hits) { hit in
                        let isSelected = hit.id == target
                        ProfileRow(
                            profile: hit.profile,
                            proxy: model.proxyBinding(for: hit.profile),
                            state: model.runState(hit.id),
                            isSelected: isSelected,
                            extensionCount: model.effectiveExtensionCount(for: hit.id),
                            match: hit.match,
                            onSelect: { onOpen(hit.profile) }
                        )
                        .id(hit.id)
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                    }
                }
                .padding(6)
            }
            .onChange(of: target) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }
}
