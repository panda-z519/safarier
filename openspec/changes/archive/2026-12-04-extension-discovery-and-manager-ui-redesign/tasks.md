# Tasks

## 1. Core：全局/单环境作用域模型、`.app` 导入与本机扩展浅层发现

- [x] 1.1 在 `Sources/SafarierCore/SafarierWorkspace.swift` 为 `SafarierExtensionRecord` 扩展向后兼容的 `isEnabledGlobally` 与 `disabledProfileIDs` 字段、`ExtensionProfileScopeState` 判定、原子方法 `setGlobalExtension(_:enabled:)` 及更新 `enableExtension` / `disableExtension` / `enabledExtensions` / `removeRunnerArtifacts`，并在 `Tests/SafarierCoreTests/WebExtensionWorkspaceTests.swift` 补齐旧 JSON 兼容解码、全局/单独禁用/恢复继承/关全局清空覆盖集与删除环境双集合清理测试，运行 `swift test --filter WebExtensionWorkspaceTests` 确认全绿。
- [x] 1.2 在 `Sources/SafarierCore/ExtensionArchiveExtractor.swift` 支持直接导入 `.app` 应用包（自动扫描 `Contents/PlugIns/*.appex/Contents/Resources/manifest.json`，无有效 Web 扩展的 `.app` 拒绝并零残留），并在 `Tests/SafarierCoreTests/WebExtensionWorkspaceTests.swift` 补齐有效/无效 `.app` 导入回归测试，运行 `swift test --filter WebExtensionWorkspaceTests` 确认通过。
- [x] 1.3 新建 `Sources/SafarierCore/LocalExtensionDiscovery.swift` 实现纯 Foundation、支持目录注入的按需浅层本机扩展发现器（Safari `pluginkit` + `/Applications/*.app` 与 Chrome/Edge/Arc/Brave 最高语义版本 `manifest.json` 扫描、`__MSG_*__` 名称解析、`nativeMessaging` 宿主依赖检测、跳过损坏/无权限来源、绝不触碰外部浏览器用户数据），新建 `Tests/SafarierCoreTests/LocalExtensionDiscoveryTests.swift` 覆盖全部来源、多版本择优、缺失目录降级与宿主依赖识别，运行 `swift test --filter LocalExtensionDiscoveryTests` 确认通过。

## 2. ManagerGUI：独立扩展工作台、按需后台扫描与详情页 4 分区重构

- [x] 2.1 在 `Sources/Safarier/ManagerGUI/ManagerModel.swift` 新增 `.extensions` 选中态、`toggleExtensionsWorkspace()`、全局/覆盖写操作（`setExtensionGlobal` 等）以及带取消令牌与代数校验的按需后台异步发现（`discoverLocalExtensions(force:)`），确保 `reload()` 与切换环境触发 0 次扫描，并在 `Tests/SafarierAppTests/ManagerExtensionWorkspaceTests.swift`（新建）验证 0 I/O 切环境、缓存复用、并发取消防覆盖与全局/单独禁用状态流转，运行 `swift test --filter ManagerExtensionWorkspaceTests` 确认通过。
- [x] 2.2 更新 `Sources/Safarier/ManagerGUI/ManagerSidebarView.swift` 与 `Sources/Safarier/ManagerGUI/SafarierAppView.swift`，在侧栏 56pt 底栏与「代理与订阅」并排新增 SF Symbols 图标的「扩展工作台」入口与计数微章并接入路由；新建 `Sources/Safarier/ManagerGUI/ExtensionsWorkspaceView.swift`（复刻 `NetworkResourcesView` 顶栏、双分段器「已安装 / 发现本机扩展」、来源筛选胶囊、全局启用开关、`nativeMessaging` 警示标签、带 `NSCache` 上限的 32×32 缩略图加载、支持 `.app` 手动导入与一键导入同步），同步回归 `swift test --filter "ManagerSkinAndNavigationTests|ManagerPerformanceTests"` 确认零回归。
- [x] 2.3 重构 `Sources/Safarier/ManagerGUI/ProfileEditorView.swift` 与 `Sources/Safarier/ManagerGUI/ExtensionManagerViews.swift`：保留既有 60pt 渐变大头像头部与操作条，嵌入 4 分区原生分段标签页（`常规与网络` / `环境与伪装` / `隐私与沙盒` / `扩展 (N)`），确保切换标签不丢 `ProfileEditorState` 草稿、`常规与网络` 保留多行自适应备注（`axis: .vertical`、`lineLimit(3...6)`）、`扩展 (N)` 以「全局扩展（可单独禁用 + 恢复全局）」与「本环境单独扩展」双卡呈现且零 Emoji，更新并运行 `swift test --filter "InlineProfileEditorTests|ManagerFixesTests|ManagerExtensionWorkspaceTests"` 确认通过。

## 3. Browser、CLI 与中英本地化同步

- [x] 3.1 更新 `Sources/Safarier/Browser/BrowserWindowController.swift`（文件选择框允许 `.application` 直接选 `.app`）与 `Sources/Safarier/Browser/BrowserExtensionsSheet.swift`（展示全局默认 / 本环境已禁用全局 / 单独启用标签，热关闭全局扩展仅禁用当前环境且提供恢复全局操作），在 `Tests/SafarierAppTests/BrowserExtensionTests.swift` 补齐全局扩展热禁用与跨环境隔离回归测试，运行 `swift test --filter BrowserExtensionTests` 确认通过。
- [x] 3.2 更新 `Sources/Safarier/ManagerCLI.swift` 支持 `ext enable/disable <NAME_OR_ID> --global`（与 `--profile` 互斥）、在 `ext list` 显示作用域与覆盖状态并在 `usage` 末尾追加说明，在 `Tests/SafarierAppTests/ExtensionCLITests.swift` 补齐 `--global`、单环境覆盖禁用及互斥参数报错（退出码 64）测试，运行 `swift test --filter ExtensionCLITests` 确认通过。
- [x] 3.3 在 `Resources/en.lproj/Localizable.strings` 补齐全部新增中文文案的英文翻译（逐条核对 `%@` / `%lld` 占位符顺序），运行 `swift test --filter LocalizationCoverageTests` 确认 6/6 全通过。

## 4. 跨层联调、红线核查与实机验证

- [x] 4.1 执行全套扩展、管理器与本地化回归测试 `swift test --filter "WebExtension|LocalExtensionDiscovery|ExtensionCLI|BrowserExtension|ManagerExtensionWorkspace|InlineProfileEditor|ManagerSkinAndNavigation|LocalizationCoverage"`，确认零编译警告、全部通过，并扫描全部改动确认零 WebKit 私有符号与零新增 `WKUserScript`。
- [x] 4.2 使用 `scripts/dev.sh` 启动真实图形管理器实机验证 4 套配色主题下的 4 分区详情页、多行备注保存、独立扩展工作台异步扫描本机 Safari/Chrome 扩展（耗时与流畅度）、一键导入与全局/单环境覆盖开关生效。

## Workflow follow-up

- 实施与独立验收全部收敛后，按团队流程执行 OpenSpec 归档并同步主规格。
