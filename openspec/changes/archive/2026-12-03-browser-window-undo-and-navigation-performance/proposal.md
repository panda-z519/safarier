# Proposal

## Why

在同一个 Safarier 浏览器环境中打开多个独立窗口时，用户误关其中一个窗口后按下原生 Safari 习惯的 `⌘Z` 无法撤销恢复，且即使改按 `⇧⌘T` 也只能把零散网址逐条塞回现有窗口，无法将原窗口及全部标签页成组还原。同时，实测与代码排查发现打开网址及切换页面时存在明显卡顿与加载偏慢：浏览历史在主线程同步全量 JSON 编码落盘、加载进度高频 KVO 引发地址栏与标题栏全量重绘、每个带网址的新标签均急切创建整套起始页子视图树，以及每次导航（含子框架）都在主线程重复构造 ObjC 方法签名与丢弃型本地化字符串。现在将“同环境关闭窗口与标签页的原生一致撤销还原”与“打开网址及批量恢复性能治理”一并纳入规范化改造，避免整窗恢复多标签时进一步放大主线程卡顿。

## What Changes

- **同环境关闭窗口与标签页栈及整窗还原**：将 `BrowserSession` 的扁平关闭网址列表升级为区分「单个标签页」与「整个窗口」的关闭栈（支持多标签整窗与单标签独立窗口，按原生 Safari 一致的行为还原为独立窗口并恢复原有标签顺序、激活标签索引与窗口几何位置；多标签窗口内关闭单个标签则恢复回当前窗口）。
- **接入 `⌘Z` 撤销关闭并保持文本编辑优先**：在 `BrowserMenu`、`BrowserWindowController` 与 `BrowserSession` 之间建立不破坏地址栏、查找栏与网页输入框文本编辑撤销的 `⌘Z` 分发机制；无文本编辑可撤销时按关闭栈执行还原，并随栈顶类型动态更新「编辑」与「文件 / 历史记录」菜单文案（补齐简体中文、英文与俄文本地化条目）。
- **浏览历史异步防抖落盘**：将 `BrowsingHistoryStore` 的热路径写入（`recordVisit`、`updateTitle`）改为内存立即生效、后台串行队列异步防抖原子落盘（保持 `0700` 目录 / `0600` 临时文件 + `rename` 语义），并在环境退出、保存上次会话及清空历史等关键节点提供同步 `flush()` 保证零数据丢失。
- **地址栏与窗口状态差分更新**：拆分 `WKWebView.estimatedProgress` 进度更新路径，缓存地址栏图标与展示态并在字段真正变化时才刷新文本框、按钮与 `window.title`，消除页面加载期间几十次冗余的文本重排与标题栏重绘，同时消除地址栏回车提交时的双重焦点抖动。
- **起始页按需懒加载与批量恢复前台优先**：将 `StartPageView` 改为仅在真正展示起始页时惰性创建（直接打开网址或批量恢复标签不再白建近百个隐藏视图）；整窗恢复多标签时优先立即加载原激活标签，后台标签采用惰性延迟加载（切到即加载，未加载前仍完整保留待恢复网址与标题显示），防止瞬间并发加载拖慢前台页面。
- **导航热路径运行时签名核验缓存与零丢弃分配**：在不放松 `CONTRIBUTING.zh-CN.md` 要求的运行时签名校验与安全降级前提下，缓存 `WKWebpagePreferences` 类上已核验的 selector 签名结果，并消除每次导航（含 iframe）快速路径上被丢弃的 `L10n.text` 格式化开销。
- **非本次范围（Out of Scope）**：不改动跨环境（不同独立 Runner 进程退出后）的窗口恢复机制；不修改代理/sing-box 协议路由与 Fail-Closed 策略；不引入任何页面 JS 注入。

## Capabilities

### New Capabilities

- `browser-window-undo`: 同环境浏览会话中关闭独立窗口（含单标签与多标签窗口）及窗口内单个标签页的记录、`⌘Z` 与 `⇧⌘T` 原生一致撤销/还原、文本编辑撤销优先级、动态菜单文案与多语言本地化契约。
- `browser-navigation-performance`: 打开网址、页面加载与多标签窗口恢复路径的主线程与渲染性能保障契约，覆盖浏览历史异步防抖持久化、地址栏与标题栏差分更新、起始页视图懒加载、导航偏好校验热路径开销治理与多标签恢复前台优先惰性加载。

### Modified Capabilities

（无既有规格的需求变更。）

## Impact

- **受影响模块与核心文件**：
  - `Sources/Safarier/Browser/BrowserSession.swift`：关闭栈数据结构、整窗/单标签恢复、后台惰性标签协调、退出时历史记录 `flush()`。
  - `Sources/Safarier/Browser/BrowserWindowController.swift`：整窗/单标签关闭识别、`⌘Z` 撤销路由与动态菜单校验、`StartPageView` 懒加载、KVO 进度与状态差分更新、惰性后台标签激活加载。
  - `Sources/Safarier/Browser/BrowserMenu.swift`：撤销与重新打开菜单项动作路由及动态标题协作。
  - `Sources/Safarier/Browser/AddressBar.swift`：图标静态缓存、字段差分更新、轻量进度条重绘、回车提交焦点切换优化。
  - `Sources/SafarierCore/BrowsingHistoryStore.swift`：异步防抖后台串行落盘与显式同步 `flush()`。
  - `Sources/SafarierWebKit/SPIPrivacyAdapter.swift` 与 `Sources/SafarierObjCSupport/SFRRuntime.m`：导航决策热路径签名核验缓存与快速路径零无用本地化分配。
  - `Resources/en.lproj/Localizable.strings`、`Resources/ru.lproj/Localizable.strings`：补齐新增动态菜单文案翻译。
- **兼容性与测试**：
  - 保留 `BrowserSession.closedTabURLs` 等既有测试入口兼容性，并在 `Tests/SafarierAppTests/` 与 `Tests/SafarierCoreTests/`、`Tests/SafarierWebKitTests/` 补充窗口撤销、`⌘Z` 文本编辑优先级、异步落盘与退出 flush、起始页懒加载、差分刷新与导航热路径回归测试，同时通过 `LocalizationCoverageTests` 与全套 `swift test`。
