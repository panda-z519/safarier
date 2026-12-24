import AppKit
import WebKit

// WebKit 未提供公开构造器来创建传递给代理的导航/窗口特征对象，测试里通过子类模拟精确输入。
// 直接调用 `init()` 会使基类内嵌的原生对象未构造，在释放时触发异常终止测试进程；
// 因此所有测试桩在初始化时保留一次引用，仅在测试进程生命周期内常驻，避免释放崩溃。

private func keepForever(_ stub: NSObject) {
    _ = Unmanaged.passRetained(stub)
}

/// 指向指定 `url` 的主框架测试桩。
final class StubFrame: WKFrameInfo {
    private let url: URL
    private weak var view: WKWebView?

    init(url: URL, webView: WKWebView) {
        self.url = url
        view = webView
        super.init()
        keepForever(self)
    }

    override var isMainFrame: Bool { true }
    override var request: URLRequest { URLRequest(url: url) }
    override var webView: WKWebView? { view }
}

/// 页面中点击链接的导航动作测试桩；`opensNewView` 表示 `target=_blank`（尚无 `targetFrame`）。
final class StubLinkClick: WKNavigationAction {
    private let url: URL
    private let frame: WKFrameInfo
    private let flags: NSEvent.ModifierFlags
    private let opensNewView: Bool

    init(url: URL, frame: WKFrameInfo, flags: NSEvent.ModifierFlags = [], opensNewView: Bool = false) {
        self.url = url
        self.frame = frame
        self.flags = flags
        self.opensNewView = opensNewView
        super.init()
        keepForever(self)
    }

    override var request: URLRequest { URLRequest(url: url) }
    override var navigationType: WKNavigationType { .linkActivated }
    override var sourceFrame: WKFrameInfo { frame }
    override var targetFrame: WKFrameInfo? { opensNewView ? nil : frame }
    override var modifierFlags: NSEvent.ModifierFlags { flags }
    override var buttonNumber: Int { 0 }
    override var shouldPerformDownload: Bool { false }
}

/// `window.open` 窗口特征测试桩；未指定尺寸时按标签页打开。
final class StubWindowFeatures: WKWindowFeatures {
    private let size: NSSize?

    init(size: NSSize? = nil) {
        self.size = size
        super.init()
        keepForever(self)
    }

    override var width: NSNumber? { size.map { NSNumber(value: Double($0.width)) } }
    override var height: NSNumber? { size.map { NSNumber(value: Double($0.height)) } }
}
