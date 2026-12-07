# Tasks

## 1. 纯 Safari 扩展发现与导入收敛（Core）

- [x] 1.1 在 `Sources/SafarierCore/LocalExtensionDiscovery.swift` 中移除 Chrome / Edge / Arc / Brave / Vivaldi / Opera 来源扫描、`ChromiumBrowserRoot`、内置组件过滤与 TCC 受限浏览器目录模型，仅保留 `/Applications`、`~/Applications` 与 `pluginkit` 的 Safari `.app` / `.appex` 发现与去重；更新 `Tests/SafarierCoreTests/LocalExtensionDiscoveryTests.swift` 并通过 `swift test --filter LocalExtensionDiscoveryTests` 验证。
- [x] 1.2 在 `Sources/SafarierCore/SafarierWorkspace+Extensions.swift` 与 `Sources/Safarier/ManagerGUI/ExtensionManagerViews.swift`（导入面板）将新导入入口收敛为仅面向 Safari 扩展（`.app`、`.appex`、`.zip`、Safari 解包目录），不再受理 `.crx`/`.xpi`，同时确保既有 `extensions.json` 遗留记录仍可安全解码与卸载；补充/更新 `Tests/SafarierCoreTests/WebExtensionWorkspaceTests.swift` 并通过 `swift test --filter WebExtensionWorkspaceTests` 验证。

## 2. Userscripts 三层启停模型与原生 Safari 同步（Core）

- [x] 2.1 在 `Sources/SafarierCore/UserscriptsSettings.swift` 中新增 `UserscriptsGlobalScriptPolicy`（`followNativeSafari` / `forceEnabled` / `forceDisabled`）与 `nativeStateDirectoryPath`，升级 `UserscriptsHostSettings` 实现「原生 Safari 基准 → 全局三态策略 → 单环境继承覆写 / 精选白名单」三层求值、旧版 `disabledFilenames` 无损兼容迁移及脚本重命名/删除引用清理；在 `Tests/SafarierCoreTests/UserscriptsNativeHostTests.swift` 覆盖全部状态组合表分支并验证通过。
- [x] 2.2 在 `Sources/SafarierCore/UserscriptsStore.swift` 与 `Sources/SafarierCore/UserscriptsNativeHost.swift` 中新增只读 `NativeSafariUserscriptsState` 解析（带 `mtime` 缓存，兼容 `manifest.json` 与已授权原生容器配置，遇沙盒拒绝返回 `.permissionRequired` 并安全降级），并让 `REQ_USERSCRIPTS`、`POPUP_MATCHES`、`POPUP_BADGE_COUNT`、`PAGE_ALL_FILES` 全部接入三层求值与跨进程通知热同步；通过 `swift test --filter UserscriptsNativeHostTests` 验证。

## 3. 外观收敛为经典三档系统模式（GUI）

- [x] 3.1 在 `Sources/Safarier/ManagerGUI/ManagerAppearance.swift` 中将 `ManagerColorTheme` 收敛为 `system` / `light` / `dark`，移除苹果蓝 / 极客暗黑 / 暖纸工坊自定义皮肤分支，统一使用系统语义色板（`usesSystemChrome = true`）并实现对旧持久值的平滑迁移（`appleBlue`/`warmPaper` → `light`，`darkConsole` → `dark`）；补充主题解析与迁移单测并验证通过。
- [x] 3.2 在 `Sources/Safarier/ManagerGUI/AppearancePickerToolbarButton.swift` 中将外观浮层配色区改为经典三段式「跟随系统 / 浅色 / 深色」（保留既有 4 种侧边栏布局风格），验证点击切换实时驱动 `NSApp.appearance` 且浅/深模式下全部文本清晰可读。

## 4. 环境详情页回归上游原生单页与内嵌 Safari 扩展（GUI）

- [x] 4.1 在 `Sources/Safarier/ManagerGUI/ProfileEditorView.swift` 与 `Sources/Safarier/ManagerGUI/ManagerModel.swift` 中移除 `ProfileDetailTab` 4 分段标签与切换状态，恢复上游单页 `Form.formStyle(.grouped)` 顺序（头部 → 所属分组 → 网络 → 区域与语言 → 机型模拟 → 隐私与指纹保护 → 沙盒 → 启动页签 → Safari 扩展 → 其他），保持顶栏去重、自定义语言/时区单图标菜单以及底部还原/保存栏与左侧底栏 0pt 齐平；验证草稿脏态、代理→WebRTC 自动联动与即时生效项互不打断。
- [x] 4.2 在 `Sources/Safarier/ManagerGUI/ExtensionManagerViews.swift` 与 `Sources/Safarier/ManagerGUI/ProfileUserscriptsSection.swift` 中移除 Chrome 兼容性受限徽章，更新内嵌 Userscripts 单环境面板以展示每条脚本的三层生效来源（继承原生 Safari / 继承全局 / 本环境单独启用或禁用 / 白名单）、覆写后提供「恢复继承」按钮并保持无双层嵌套滚动；验证运行中窗口实时热生效。

## 5. 纯 Safari 扩展中心与 Userscripts 全局三态面板（GUI）

- [x] 5.1 在 `Sources/Safarier/ManagerGUI/ExtensionDiscoveryView.swift` 与 `Sources/Safarier/ManagerGUI/ManagerModel+Extensions.swift` 中移除多浏览器来源筛选条、完全磁盘访问权限引导弹窗与授权目录管理，改为面向本机 Safari 扩展的简洁发现列表（搜索、仅看可导入/可升级、重新扫描与一键导入/升级）；验证零扩展与无匹配空态清晰无折行。
- [x] 5.2 在 `Sources/Safarier/ManagerGUI/ExtensionsWorkspaceView.swift`、`Sources/Safarier/ManagerGUI/InstalledExtensionDetailDrawer.swift`、`Sources/Safarier/ManagerGUI/UserscriptsExtensionAccessory.swift` 与 `Sources/Safarier/ManagerGUI/ManagerModel+Userscripts.swift` 中移除 Chrome 兼容性体检区块与受限筛选，在 Userscripts 右栏接入「原生 Safari 同步状态条（含未授权时的标准目录授权入口与刷新同步）」及逐脚本「跟随 Safari / 全局启用 / 全局禁用」三段切换；验证与单环境面板实时联动且无嵌套滚动。

## 6. 三语本地化、集成测试与安全红线收尾验证

- [x] 6.1 同步更新 `Resources/en.lproj/Localizable.strings`、`Resources/ru.lproj/Localizable.strings` 及中文资源脚本，运行 `plutil -lint Resources/*.lproj/Localizable.strings` 与 `swift test --filter LocalizationCoverageTests` 确认三语 100% 覆盖且格式合法。
- [x] 6.2 运行全量 `swift test` 确认零编译警告、全部测试通过，并按 `safarier-pr-redlines.md` 执行明文私有符号扫描与零网页 JS 注入核查。

## Workflow follow-up

- 待用户确认待拍板项并完成代码实施与验收后，按 `openspec archive` 流程归档本变更并同步更新主规格。
