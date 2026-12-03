# Tasks

## 1. 浏览历史异步防抖落盘与退出刷盘保障

- [x] 1.1 改造 `Sources/SafarierCore/BrowsingHistoryStore.swift`，在保留 `@MainActor` 内存即时更新与 `didChangeNotification` 的前提下，将 `recordVisit` 与 `updateTitle` 改为后台串行 `ioQueue` 异步防抖（默认 400ms，可配置）原子写盘（保持目录 `0700` 与临时文件 `0600` + `rename`），提供显式同步 `flush()`，并在 `setLastSessionTabURLs`、`clear` 与 `remove` 路径保证同步落盘；在 `BrowserSession.applicationWillTerminate` 中调用 `history.flush()`。运行 `swift test --filter BrowsingHistoryTests` 验证既有历史记录测试全部通过。
- [x] 1.2 在 `Tests/SafarierAppTests/BrowsingHistoryTests.swift`（及/或 `SafarierCoreTests`）新增单元测试，覆盖：短时间多次 `updateTitle` / `recordVisit` 合并为一次写盘、调用 `flush()` 前后磁盘一致性、文件权限保持 `0600`、以及临时无痕环境不写盘。运行对应测试目标验证全部通过。

## 2. 地址栏与窗口状态差分更新及起始页懒加载

- [x] 2.1 优化 `Sources/Safarier/Browser/AddressBar.swift`：静态缓存常用 SF Symbol 图标与本地化提示文本；缓存上次渲染的 `(url, isLoading, secure, isEditing)` 状态实现差分刷新；拆分轻量 `updateProgress(_:isLoading:)`；将 `ProgressLine` 改为无隐式动画的 `CALayer` 宽度更新并去重；移除回车提交时多余的 `makeFirstResponder(nil)` 焦点抖动。运行 `swift test --filter SafariBehaviorTests` 验证地址栏与粘贴前往行为无回归。
- [x] 2.2 优化 `Sources/Safarier/Browser/BrowserWindowController.swift`：将 `webView.estimatedProgress` KVO 拆离全量 `updateState()` 仅调用进度更新；对 `window.title` 赋值做变化去重；将 `StartPageView` 改为按需惰性创建（直接带网址或弹窗打开时不构建起始页子视图树，空白新标签或 `⇧⌘H` 回起始页时正常创建展示）。补充单元测试验证带 URL 新建标签时不构建 `StartPageView`、空白页与 `⇧⌘H` 正常展示起始页，以及连续进度变化不触发多余标题/地址栏重写，运行对应测试验证通过。

## 3. 导航隐私偏好校验热路径优化

- [x] 3.1 在 `Sources/SafarierObjCSupport/SFRRuntime.m` 中为 `SFRPrepare` 增加基于 `(Class, SEL, IMP, returnType, argumentType)` 的 `os_unfair_lock` 签名校验缓存（首次仍完整执行 `respondsToSelector:` 与 `methodSignatureForSelector:` 核验，保留 `@try/@catch` 异常保护与安全降级）；在 `Sources/SafarierWebKit/SPIPrivacyAdapter.swift` 中为 `alignNavigationPreferences(_:)` 增加无冗余 `L10n.text` 分配的快速路径（保留 `navigationPreferencesState(_:)` 完整诊断语义）。运行 `swift test --filter SPIPrivacyAdapterTests`（及 `SafarierWebKitTests`）验证签名核验、回读、异常降级与重复导航热路径全部通过。

## 4. 同环境关闭窗口/标签栈与整窗惰性还原

- [x] 4.1 升级 `Sources/Safarier/Browser/BrowserSession.swift` 关闭栈为 `ClosedItem`（`.tab(URL)` / `.window(ClosedWindow)`，含 `urls`、`selectedIndex`、`frame` 及 20 条上限），保留 `closedTabURLs` 与 `recordClosedTab(_:)` 兼容接口；实现纯函数 `resolvedRestoredFrame(_:visibleFrames:)` 屏幕边界裁剪；实现 `reopenLastClosed(in:)`，按原生 Safari 语义将 `.window` 恢复为独立窗口、`.tab` 恢复到当前窗口；整窗恢复多标签时立即加载原选中前台标签，其余后台标签使用 `prepareDeferredLoad(_:)` 惰性加载。运行 `swift test --filter SafariBehaviorTests` 验证基础关闭与恢复逻辑通过。
- [x] 4.2 更新 `Sources/Safarier/Browser/BrowserWindowController.swift`：在 `closeAllTabs` 中一次性记录整窗快照并抑制子标签在 `windowWillClose` 中拆散重复记录；在 `windowWillClose` 中通过同组其它存活控制器准确区分“单标签独立窗口关闭（记录 `.window`）”与“多标签窗口内关闭单标签（记录 `.tab`）”；将 `deferredURL` 接入 `displayURL`、`sessionURL`、`initialStartupTabURL` 及 `windowDidBecomeKey` / `selectTab` / `reloadPage` 激活触发加载。补充单元测试覆盖：多标签整窗还原（顺序、选中标签、独立窗口、后台标签惰性加载与切换触发加载、未加载后台标签再次关闭/保存会话不丢 URL）、单标签独立窗口还原为独立窗口、多标签内关闭单标签还原到当前窗口、历史页/出错页关闭不丢原 URL、全空白窗口不污染关闭栈，以及断屏 `frame` 裁剪回退，运行对应测试全部通过。

## 5. `⌘Z` 撤销路由、动态菜单文案与多语言本地化

- [x] 5.1 更新 `Sources/Safarier/Browser/BrowserMenu.swift`、`Sources/Safarier/Browser/BrowserWindowController.swift` 与 `Sources/Safarier/Browser/BrowserSession.swift`：将「编辑 → 撤销」（`⌘Z`）接入 `BrowserActions.performUndo(_:)`，先探测当前第一响应者（地址栏/查找栏 `NSTextView` 与网页 `WKContentView`）是否存在原生可撤销文本编辑，有则原样转发 `undo:`，无且关闭栈非空时执行 `reopenLastClosed`；动态更新「编辑」与「文件 / 历史记录」菜单文案（「撤销关闭窗口」「撤销关闭标签页」「重新打开上次关闭的窗口」「重新打开上次关闭的标签页」）；保持 `⇧⌘Z` 重做不受影响。补充单元测试覆盖地址栏编辑优先撤销文字、无可撤销文字时 `⌘Z` 恢复关闭窗口/标签、连续 `⌘Z` 逆序恢复直至栈空置灰、以及动态菜单标题切换，运行对应测试全部通过。
- [x] 5.2 在 `Resources/en.lproj/Localizable.strings` 与 `Resources/ru.lproj/Localizable.strings` 补齐所有新增菜单文案译文，并运行 `swift test --filter LocalizationCoverageTests` 验证简体中文、英文与俄文本地化键完整且占位符一致。

## 6. 跨模块集成验证与开发规范核查

- [x] 6.1 运行完整 `swift test` 验证全部单元测试通过且零编译警告，确认无页面 JS 注入、代理仍保持 Fail-Closed、原生引擎桥接签名校验与安全降级完好。
- [x] 6.2 在本地运行 `scripts/dev.sh` 实测同一环境打开多窗口（含多标签窗口与单标签窗口）关闭后按 `⌘Z` / `⇧⌘T` 整窗还原、地址栏/网页输入框 `⌘Z` 撤销文字不冲突，以及打开网址与多标签窗口恢复流畅无卡顿。
