# Design

## Context

详见 `proposal.md - Why` 与 `specs/` 中的行为契约。当前 Safarier 的运行与代码约束如下：

- **多进程环境隔离**：每个浏览环境（`Profile`）运行在独立的 Runner 进程中，由单个 `BrowserSession` 管理该环境内的全部窗口和标签页；同一窗口内的多个标签通过 macOS 原生 `NSWindow.tabGroup` 组织（每个标签页对应一个 `BrowserWindowController` 与 `NSWindow`）。
- **真 Safari 原生一致性与安全红线**（见 `CONTRIBUTING.zh-CN.md`）：零页面 JS 注入；所有 WebKit 私有接口必须经 `SafarierObjCSupport` 做运行时签名校验、异常兜底与安全降级；代理严格 Fail-Closed；历史记录文件权限必须保持目录 `0700`、文件 `0600` 与原子替换；所有新增用户可见文案必须补齐简体中文、`en.lproj` 与 `ru.lproj`。
- **现有卡顿来源**：
  1. `BrowsingHistoryStore.recordVisit` / `updateTitle` 在 `@MainActor` 主线程同步执行全量 JSON 编码（最多 500 条 + `.sortedKeys`）及临时文件创建 + `rename`；
  2. `BrowserWindowController` 将 `estimatedProgress` KVO 绑定到全量 `updateState()`，每次进度上报都重复创建 SF Symbol、查表 `L10n.text`、重设 `NSTextField` 文本与 `window.title`；
  3. `BrowserWindowController.init` 无论是否显示起始页都急切创建整套 `StartPageView`（含 16+ 收藏磁贴、卡片与横幅等近百个视图）；
  4. `decidePolicyFor` 每次导航（含子框架）都会重复构造 `NSMethodSignature` 并在快速路径分配被丢弃的 `L10n.text` 字符串。

## Goals / Non-Goals

**Goals:**

- 在同一 `BrowserSession` 内完整实现与 macOS 原生 Safari 一致的 `⌘Z` / `⇧⌘T` 关闭窗口与关闭标签页还原（含多标签整窗、单标签独立窗口、多标签内单标签三种场景），同时严格保证输入框与网页编辑区 `⌘Z` 文本撤销优先。
- 消除打开网址、加载进度推进、SPA 标题变更以及批量恢复多标签窗口时的主线程阻塞和冗余重绘。
- 保持所有既有单元测试（含 `SafariBehaviorTests`、`BrowsingHistoryTests`、`LocalizationCoverageTests` 与 `SPIPrivacyAdapter` 测试）向后兼容并补充完整回归覆盖。

**Non-Goals:**

- 不实现跨已退出 Runner 进程的“撤销关闭其他环境窗口”。
- 不改变代理、sing-box、Mieru 或本地直连的网络协议栈与 Fail-Closed 语义。
- 不保存和重建 `WKBackForwardList` 历史栈或网页表单内存状态（与 Safarier 现有纯 URL 会话模型保持一致）。

## Decisions

### Decision 1: 区分窗口与单标签的关闭栈模型及准确关闭边界判定

- **选择**：在 `BrowserSession` 中将存储升级为 `private(set) var closedItems: [ClosedItem] = []`（上限仍为 `closedTabLimit = 20`）：
  ```swift
  enum ClosedItem: Equatable {
      case tab(URL)
      case window(ClosedWindow)
  }
  struct ClosedWindow: Equatable {
      var urls: [URL]
      var selectedIndex: Int
      var frame: NSRect?
  }
  ```
  - 保留 `var closedTabURLs: [URL]` 只读视图与 `recordClosedTab(_:)` 接口以兼容既有测试与外部调用。
  - **整窗关闭（多标签）**：在 `BrowserWindowController.closeAllTabs(savingSession:)` 中，于循环 `close()` 之前统一采集该窗口的 `tabControllers`，逐个读取 `sessionURL`（详见 Decision 3，优先含 `deferredURL ?? failedURL ?? webView.url`），记录原选中标签映射到过滤后数组中的 `selectedIndex` 与 `window.frame`；若有效网址非空则压入 1 条 `.window(ClosedWindow)`，并把这批控制器的 `suppressCloseRecord` 标记为 `true`，防止后续每个标签的 `windowWillClose` 拆散重复写入。
  - **单标签独立窗口 vs 多标签内单标签**：在 `windowWillClose` 中，当 `!suppressCloseRecord` 时，不能仅依赖 `window.tabGroup?.windows.count == 1`（因为 AppKit 在 `windowWillClose` 时机可能已将该窗口移出 `tabGroup`）。改为结合 `session.openControllers` 中是否还存在“属于同一 `tabGroup` 且不是 `self` 的其它未关闭控制器”来判定：
    - 若不存在其它同组标签控制器 → 该标签关闭导致整个独立窗口消失 → 若 `sessionURL` 有效则记录 `.window(ClosedWindow(urls: [url], selectedIndex: 0, frame: window.frame))`；
    - 若仍存在其它同组标签控制器 → 仅关掉窗口内一个标签 → 若 `sessionURL` 有效则记录 `.tab(url)`。
- **替代方案**：继续使用扁平 `[URL]` 数组并附加 `windowID` 聚合。拒绝原因：连续关同一窗口的多个单个标签与一次关掉整窗的语义不同，显式枚举 `.tab` / `.window` 语义最清晰，不易误合并。

### Decision 2: `⌘Z` 撤销路由与 `WKWebView` / `NSTextView` 文本撤销优先级

- **选择**：将 `BrowserMenu` 中「编辑 → 撤销」（`⌘Z`）的 action 路由到 `BrowserActions.performUndo(_:)`（`⇧⌘Z` 继续保持原生 `redo:` 不变），由 `BrowserWindowController`（窗口存在时）和 `BrowserSession`（无浏览窗口时）承接：
  1. 在 `BrowserWindowController` 中实现 `nativeUndoTarget()` 探测逻辑：从 `window.firstResponder` 沿 `nextResponder` 向上遍历至 `window`（不包含 `BrowserWindowController` 与 `BrowserSession`），查找首个响应 `Selector(("undo:"))` 的原生对象（地址栏/查找栏的字段编辑器 `NSTextView`、网页视图内部的 `WKContentView` 等）。
  2. 对该原生对象使用轻量探测 `NSMenuItem(title: L10n.text("撤销"), action: Selector(("undo:")), keyEquivalent: "")` 进行可用性核验：
     - 若实现 `NSMenuItemValidation` 或 `NSUserInterfaceValidations`（`NSTextView` 与 `WKContentView` 均支持），调用其校验方法；若返回 `true`，判定当前存在原生文本撤销。
  3. **分流规则**：
     - 原生文本撤销可用 → `validateMenuItem` 保留/同步原生菜单标题并返回 `true`；`performUndo(_:)` 通过 `NSApp.sendAction(Selector(("undo:")), to: target, from: sender)` 原样交给文本/网页编辑器执行。
     - 原生文本撤销不可用且 `session.lastClosedItem != nil` → `validateMenuItem` 动态将标题设为「撤销关闭窗口」或「撤销关闭标签页」并返回 `true`；`performUndo(_:)` 调用 `session.reopenLastClosed(in: self)`。
     - 两者均不可用 → `validateMenuItem` 恢复默认标题「撤销」并返回 `false`（置灰）。
  4. 同步在「文件」「历史记录」菜单的 `reopenClosedTab(_:)` 校验中，根据 `session.lastClosedItem` 动态更新标题为「重新打开上次关闭的窗口」或「重新打开上次关闭的标签页」。
- **替代方案**：
  - 方案 A：直接在 `BrowserWindowController` 实现 `@objc func undo(_:)`。拒绝原因：AppKit 菜单验证在响应链上遇到第一个 `responds(to: undo:)` 的对象（即 `WKContentView`）就停止，当网页内无可撤销编辑时菜单直接置灰，消息永远不会冒泡到 `BrowserWindowController`。
  - 方案 B：使用共享 `UndoManager`。拒绝原因：共享 `UndoManager` 会把不同窗口的输入编辑撤销栈混在一起，且需要侵入每个 `WKWebView` 的内部撤销栈生命周期，风险高。
- **边界补充**：若当前激活窗口是非浏览窗口（如 `PageSourceWindowController`），其只读文本视图不响应 `performUndo(_:)`，动作沿响应链传给 `NSApp.delegate`（`BrowserSession`）同样可安全恢复刚关掉的浏览窗口，符合直觉。

### Decision 3: 整窗还原与前台优先 / 后台惰性加载

- **选择**：在 `BrowserSession.reopenLastClosed(in:)` 弹出 `.window(closedWindow)` 时：
  1. **窗口位置恢复与安全裁剪**：新增纯函数 `BrowserSession.resolvedRestoredFrame(_ saved: NSRect?, visibleFrames: [NSRect]) -> NSRect?`（便于单元测试）：若 `saved` 有效且与任一屏幕可见区域存在足够可见面积（如宽度 ≥ 120pt、高度 ≥ 80pt），则将其平移/裁剪至最匹配屏幕的 `visibleFrame` 内；否则返回 `nil` 回退默认级联/居中布局。
  2. **构建窗口与标签组**：
     - 先用 `closedWindow.urls` 按原顺序构建标签组（首个窗口临时 `tabbingMode = .disallowed` 确保成为独立窗口，其余标签经 `addTabbedWindow(_, ordered: .above)` 挂入）；
     - 将 `tabGroup?.selectedWindow` 设为 `selectedIndex` 对应的窗口，并将其前置。
  3. **前台立即加载 + 后台惰性加载**：
     - 对 `selectedIndex` 对应的前台标签立即调用 `load(url)`；
     - 对其余后台标签调用 `prepareDeferredLoad(url)`：在 `BrowserWindowController` 上保存 `private(set) var deferredURL: URL?`，不立即触发 `webView.load(...)`，但立刻刷新标题（显示域名）与地址栏状态；
     - 当该后台标签触发 `windowDidBecomeKey`、`selectTab` 或用户对其执行 `reloadPage` 时，若 `deferredURL != nil`，立即取出清空并调用 `webView.load(URLRequest(url: url))`；
     - `displayURL` 在 `webView.url == nil` 且非起始页/非历史页时回退 `deferredURL`，`sessionURL` 统一按 `deferredURL ?? failedURL ?? webView.url` 取值，确保未加载的后台标签若再次被关闭或保存会话，网址绝不丢失。
- **替代方案**：恢复整窗时立刻对所有标签同时 `webView.load(...)`。拒绝原因：5~10 个标签同时发起 WebContent 进程启动、TLS 握手与代理通道建连，会严重抢占前台标签带宽与 CPU，放大卡顿。

### Decision 4: 浏览历史异步防抖落盘与同步 `flush()` 保障

- **选择**：重构 `BrowsingHistoryStore`（保持 `@MainActor` 外部接口完全兼容）：
  - 内存数组 `entries` / `lastSessionTabURLs` 在调用 `recordVisit`、`updateTitle`、`remove`、`clear`、`setLastSessionTabURLs` 时仍**立即同步更新**，并立即发送 `didChangeNotification`。
  - 磁盘持久化改为串行后台队列 `ioQueue` + 可配置防抖间隔（默认 `0.4` 秒，构造器提供默认参数 `saveDebounceInterval: TimeInterval = 0.4` 供单元测试注入或显式测试防抖合并）：
    - `recordVisit` / `updateTitle` 标记 `hasPendingSave = true` 并重置防抖 `DispatchWorkItem`；到期时在 `@MainActor` 捕获不可变 `Document` 快照，交由 `ioQueue.async` 执行 `JSONEncoder` 编码与 `0700` 目录 + `0600` 临时文件 + `rename` 原子替换；
    - 新增公开方法 `public func flush()`：取消挂起防抖计时器，若存在未落盘变更则捕获最新快照并在 `ioQueue.sync` 中立即完成原子写盘，保证此前所有排队中的异步写入都已按顺序完成；
    - 在 `setLastSessionTabURLs`、`clear()`、`remove(_:)` 后，以及 `BrowserSession.applicationWillTerminate` / `closeAllTabs(savingSession: true)` 路径中调用 `flush()`，保证退出与清空操作绝对可靠。
- **替代方案**：每次写入直接 `DispatchQueue.global().async`。拒绝原因：并发队列会导致先后两次写盘乱序覆盖，串行 `ioQueue` 才能严格保序且支持 `ioQueue.sync` 精确同步屏障。

### Decision 5: 地址栏 / 窗口状态差分更新与 `StartPageView` 懒加载

- **选择**：
  1. **`AddressBar` 差分更新与图层化进度条**：
     - 静态缓存 `NSImage`（安全锁、警告、搜索镜、停止、刷新）与对应提示文案；
     - 维护上次渲染快照 `lastRenderedState`，仅当 `url`、`isLoading`、`secure`、`isEditing` 任一变化时才更新对应控件；
     - 提供轻量 `updateProgress(_ value: Double, isLoading: Bool)` 专供 `estimatedProgress` KVO 调用；
     - `ProgressLine` 改为子 `CALayer` 填充条，通过 `CATransaction` 禁用隐式动画更新 `frame.size.width`（并在值未变化或未达到可见变化阈值时直接早退），避免每次进度上报触发 CPU `draw(_:)`；
     - 回车提交导航时，不在 `AddressBar` 内先 `makeFirstResponder(nil)`，而是直接触发 `onSubmit?(text)`，由 `BrowserWindowController.open(_:)` 一次性把焦点切到 `webView`，消除旧网址闪回重绘。
  2. **`BrowserWindowController` KVO 拆分与 `StartPageView` 懒加载**：
     - `estimatedProgress` KVO 改为仅调用 `updateProgress()`；`updateTitle()` 增加 `guard window.title != nextTitle` 去重；
     - `startPage` 改为 `private var startPage: StartPageView?`，新增 `ensureStartPage()`，仅当 `shouldShowStartPage` 为 `true`（需要显示起始页）时创建、加约束并挂载；当 `shouldShowStartPage` 为 `false` 且 `startPage == nil` 时什么都不做；`isShowingStartPage` 改为 `startPage?.isHidden == false`。
     - 核查对现有测试的影响：读取 `isShowingStartPage`、`startPage` 的测试均在打开空白起始页或 `⇧⌘H` 场景下访问，届时 `ensureStartPage()` 已触发，行为完全一致。

### Decision 6: 导航隐私偏好校验热路径缓存

- **选择**：
  1. **ObjC 桥接层签名核验缓存**（`Sources/SafarierObjCSupport/SFRRuntime.m`）：
     - 引入以 `(Class, SEL, const char *returnType, const char *argumentType)` 为键的 `os_unfair_lock` 固定容量缓存（与同文件内已有的 `sCallerVerdicts` 风格完全一致），缓存 `SFRPrepare` 对已验证类的签名结果（仅缓存已验证通过的 `SEL` 或失败码）；
     - 首次见到某类与 selector 仍完整执行 `respondsToSelector:` 与 `methodSignatureForSelector:` 严格核验；后续高频调用（如页面内数十个 iframe 的 `WKWebpagePreferences` 导航决策）直接复用校验结果并保留 `@try/@catch` 保护。
  2. **Swift 快速路径零无用分配**（`Sources/SafarierWebKit/SPIPrivacyAdapter.swift`）：
     - `alignNavigationPreferences(_:)` 内部调用轻量 bool/void 快速路径：读取掩码若已包含 `fingerprintingPolicyMask` 直接返回，不再执行 `L10n.text("单次导航已带 %@", Self.hex(current))` 查表和格式化；
     - 原有的 `navigationPreferencesState(_:)`（供单元测试验证返回 `CapabilityState`）保持完整语义不变。

## Risks / Trade-offs

- **[Risk] `WKContentView` 在不同 macOS/WebKit 版本上对 `validateUserInterfaceItem:` 的实现可能存在差异，导致 `⌘Z` 误判网页输入框撤销状态** → Mitigation：实现阶段在当前 macOS 上用真实 `WKWebView` 编写集成测试，覆盖“普通页面”、“网页 `<input>` 输入后”、“网页 `<input>` 清空撤销栈后”、“地址栏编辑中”、“查找栏编辑中”五种焦点状态，并确保仅在原生探测明确返回 `false` 或无响应者时才回退恢复关闭窗口/标签。
- **[Risk] `BrowsingHistoryStore` 异步防抖导致既有单元测试若立即从磁盘重读文件可能读到旧快照** → Mitigation：在 `BrowsingHistoryStore` 暴露 `flush()` 方法，对 `clear()` / `setLastSessionTabURLs(_:)` / `remove(_:)` 同步落盘，并审查 `BrowsingHistoryTests.swift` 中直接读取磁盘文件的断言，必要时在测试中验证防抖合并行为与 `flush()` 后落盘一致性。
- **[Risk] 后台惰性标签（`deferredURL`）在尚未切过去前 `webView.url` 为 `nil`，可能影响依赖 `webView.url` 的工具栏状态、Agent 桥接或 `⌘D` 启动页签** → Mitigation：统一通过 `displayURL` / `sessionURL` / `initialStartupTabURL` 读取 `deferredURL` 作为回退；用户一旦切到该标签（`windowDidBecomeKey`）或调用 `reloadPage` / `AgentBridge` 访问即立刻触发加载。
- **[Risk] `SFRPrepare` 缓存若缓存失败结果，在测试里动态替换方法（swizzle）可能命中过期缓存** → Mitigation：仅缓存 `SFRCallStatusOK` 或在缓存键中同时校验 `IMP`（通过极轻量的 `class_getMethodImplementation` 指针比对，单次纳秒级），既彻底避免 `NSMethodSignature` 分配，又能 100% 感知运行时方法替换。
