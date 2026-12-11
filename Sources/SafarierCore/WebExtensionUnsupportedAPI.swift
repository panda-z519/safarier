import Foundation

/// 当前内核暂未实现的跨浏览器专属能力与运行时 API 的单一权威声明。
/// 同时供 `WebExtensionManifest` 静态体检与 `SafarierWebKit` 的 `WKWebExtensionContext.unsupportedAPIs` 共用，杜绝两处清单漂移。
/// 注意：告警文案通过 `warningKey` 延迟按需调用 `L10n.text(_:)` 计算，绝不在静态存储中缓存已翻译结果。
public enum WebExtensionUnsupportedAPI: Sendable {
    /// 单项不支持能力或权限的静态体检与运行时映射描述。
    public struct Descriptor: Equatable, Sendable {
        /// 权限或 API 短名（如 `"sidePanel"`、`"sidebarAction"`、`"webRequestBlocking"`）。
        public let name: String
        /// 静态体检告警的中文基准本地化键（用于动态查表 `L10n.text(warningKey)`）。
        public let warningKey: String
        /// 静态体检本地化告警说明（每次读取按当前语言动态解析）。
        public var warning: String {
            L10n.text(warningKey)
        }
        /// 当该项出现在必选 `permissions` 中时，是否直接将扩展判定为 `.unsupported`。
        public let blockingWhenRequired: Bool
        /// 是否作为运行时 JS 命名空间加入 `WKWebExtensionContext.unsupportedAPIs`（例如 `webRequestBlocking` 仅为权限声明）。
        public let exposeAsRuntimeAPI: Bool

        public init(
            name: String,
            warning: String,
            blockingWhenRequired: Bool,
            exposeAsRuntimeAPI: Bool = true
        ) {
            self.name = name
            self.warningKey = warning
            self.blockingWhenRequired = blockingWhenRequired
            self.exposeAsRuntimeAPI = exposeAsRuntimeAPI
        }
    }

    /// 全部不支持的跨浏览器专属权限与能力的有序权威清单。
    /// 已对照 macOS 15.4+ WebKit SDK 公开 `WKWebExtension.Permission` 清单核实：
    /// Firefox `sidebarAction` 与 Chrome MV3 `userScripts` 均不在公开原生扩展权限集合内。
    public static let descriptors: [Descriptor] = [
        Descriptor(name: "sidePanel", warning: "声明了 Chrome 侧边栏权限（sidePanel），当前内核暂不支持侧边栏视图", blockingWhenRequired: false),
        Descriptor(name: "sidebarAction", warning: "声明了 Firefox 侧边栏接口（sidebarAction），当前 macOS 15.4+ Safari 内核暂不支持侧边栏视图", blockingWhenRequired: false),
        Descriptor(name: "offscreen", warning: "声明了离屏文档权限（offscreen），当前内核暂不支持离屏文档", blockingWhenRequired: false),
        Descriptor(name: "downloads", warning: "声明了下载管理权限（downloads），当前内核暂不支持浏览器下载接口", blockingWhenRequired: false),
        Descriptor(name: "identity", warning: "声明了账号身份认证权限（identity），当前内核暂不支持 Chrome Identity 接口", blockingWhenRequired: false),
        Descriptor(name: "proxy", warning: "声明了代理接管权限（proxy），当前内核暂不支持扩展级代理接管", blockingWhenRequired: true),
        Descriptor(name: "bookmarks", warning: "声明了书签权限（bookmarks），当前内核暂不支持书签接口", blockingWhenRequired: false),
        Descriptor(name: "history", warning: "声明了浏览历史权限（history），当前内核暂不支持历史接口", blockingWhenRequired: false),
        Descriptor(name: "notifications", warning: "声明了系统通知权限（notifications），当前内核暂不支持扩展通知接口", blockingWhenRequired: false),
        Descriptor(name: "tabGroups", warning: "声明了标签页分组权限（tabGroups），当前内核暂不支持标签组接口", blockingWhenRequired: false),
        Descriptor(name: "debugger", warning: "声明了远程调试器权限（debugger），当前内核暂不支持调试协议附着", blockingWhenRequired: true),
        Descriptor(
            name: "webRequestBlocking",
            warning: "声明了阻塞式网络拦截权限（webRequestBlocking），请改用 declarativeNetRequest",
            blockingWhenRequired: true,
            exposeAsRuntimeAPI: false
        ),
        Descriptor(name: "devtools", warning: "声明了开发者工具扩展权限（devtools），当前内核暂不支持开发者工具面板", blockingWhenRequired: false),
        Descriptor(name: "browsingData", warning: "声明了清理浏览数据权限（browsingData），当前内核暂不支持", blockingWhenRequired: false),
        Descriptor(name: "sessions", warning: "声明了会话恢复权限（sessions），当前内核暂不支持", blockingWhenRequired: false),
        Descriptor(name: "management", warning: "声明了扩展管理权限（management），当前内核暂不支持", blockingWhenRequired: false),
        Descriptor(name: "pageCapture", warning: "声明了整页抓取权限（pageCapture），当前内核暂不支持", blockingWhenRequired: false),
        Descriptor(name: "tabCapture", warning: "声明了标签页音视频捕获权限（tabCapture），当前内核暂不支持", blockingWhenRequired: false),
        Descriptor(name: "desktopCapture", warning: "声明了桌面共享捕获权限（desktopCapture），当前内核暂不支持", blockingWhenRequired: false),
        Descriptor(
            name: "userScripts",
            warning: "声明了 MV3 动态用户脚本权限（userScripts），当前 macOS 15.4+ Safari 内核暂未公开支持，运行油猴脚本请使用内置 Userscripts 宿主",
            blockingWhenRequired: false
        ),
    ]

    /// 宿主与 Apple `WKWebExtension` 明确未实现的 Chrome 独有运行时 API 短名集合。
    public static let runtimeAPINames: Set<String> = Set(
        descriptors.filter(\.exposeAsRuntimeAPI).map(\.name)
    )

    /// 传入 `WKWebExtensionContext.unsupportedAPIs` 的完整禁用声明集合（含短名、`browser.*` 与 `chrome.*` 命名空间路径），
    /// 让扩展可通过标准特性探测优雅降级。
    public static let runtimeUnsupportedAPIIdentifiers: Set<String> = {
        var apis = Set<String>()
        apis.reserveCapacity(runtimeAPINames.count * 3)
        for api in runtimeAPINames {
            apis.insert(api)
            apis.insert("browser.\(api)")
            apis.insert("chrome.\(api)")
        }
        return apis
    }()
}
