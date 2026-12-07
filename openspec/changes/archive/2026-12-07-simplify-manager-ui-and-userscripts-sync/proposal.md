# Proposal

## Why

当前管理器环境详情页拆成 4 个分段标签，导致改代理后还要来回切换标签核对区域、隐私与扩展；同时历史迭代引入了 Chromium 系浏览器扩展扫描/兼容受限告警与 4 套自定义彩色皮肤，与 macOS 原生质感冲突且维护负担重。此外，Userscripts 这类油猴扩展在多脚本、多环境场景下尚未支持「跟随原生 Safari 判断脚本启停」，无法平滑衔接用户在原生 Safari 的既有脚本配置。

## What Changes

- **环境详情页回归上游原生单页布局**：移除 `ProfileDetailTab` 4 分段标签切换，恢复上游原生 `Form.formStyle(.grouped)` 单页纵向分组表单（头部 → 所属分组 → 网络 → 区域与语言 → 机型模拟 → 隐私与指纹保护 → 沙盒 → 启动页签 → Safari 扩展 → 其他），彻底消除切来切去；保留顶栏去重、自定义菜单单图标与左右底栏 0pt 齐平。
- **BREAKING — 扩展体系收敛为纯 Safari 原生支持**：彻底移除 Chrome / Edge / Arc / Brave / Vivaldi / Opera 等 Chromium 系浏览器扩展目录扫描、TCC 权限与「一键扫描 Chrome / Edge」引导、多浏览器来源筛选条、`.crx`/`.xpi` 跨浏览器导入入口以及 Chrome 专属 API 兼容性体检/受限告警；仅保留 Safari 原生 Web 扩展（`/Applications/*.app`、`.appex`、`.zip` 或解包 Safari 扩展目录）的发现、导入、升级、全局启用与单环境编排。
- **BREAKING — 窗口外观收敛为经典三档**：移除「苹果蓝 / 极客暗黑 / 暖纸工坊」3 套自定义彩色皮肤，改为 macOS 经典三档外观「跟随系统 / 浅色 / 深色」（直接由原生 `NSAppearance` 驱动系统语义色），并平滑迁移旧持久值。
- **Userscripts 三层脚本启停模型**：新增「跟随原生 Safari 基准 → Safarier 全局三态默认（跟随原生 Safari / 全局默认启用 / 全局默认禁用）→ 单环境策略（继承全局并支持单脚本覆写与恢复继承 / 精选白名单）」完整链路，并在 macOS 沙盒限制读取原版容器时提供显式授权入口与安全降级。

## Capabilities

### New Capabilities
- `userscripts-native-safari-sync-and-layered-scope`: 定义 Userscripts 油猴扩展的三层脚本启停状态机（原生 Safari 状态读取与沙盒授权降级、Safarier 全局三态默认策略、单环境继承覆写与精选白名单隔离）及跨进程热生效契约。

### Modified Capabilities
- `manager-profile-tabs-and-extension-workspace`: 移除环境详情页 4-Tab 分段切换、回归上游原生单页分组表单；将外观体系从 4 套自定义主题令牌收敛为经典三档系统外观（跟随系统 / 浅色 / 深色）；移除扩展中心与环境扩展区的 Chrome 兼容受限告警与多浏览器来源元素。
- `extension-local-discovery`: 移除 Chromium 系浏览器浅层目录扫描与跨浏览器来源分类，本机发现能力收敛为仅发现和导入 Safari 原生 Web 扩展（`.app` / `.appex`）。

## Impact

- **Core 层**：`Sources/SafarierCore/LocalExtensionDiscovery.swift`、`Sources/SafarierCore/UserscriptsSettings.swift`、`Sources/SafarierCore/UserscriptsStore.swift`、`Sources/SafarierCore/UserscriptsNativeHost.swift`、`Sources/SafarierCore/SafarierWorkspace+Extensions.swift` 及相关单元测试（`Tests/SafarierCoreTests/`）。
- **GUI 层**：`Sources/Safarier/ManagerGUI/{ProfileEditorView,ManagerModel,ManagerAppearance,AppearancePickerToolbarButton,ExtensionDiscoveryView,ExtensionsWorkspaceView,ExtensionManagerViews,InstalledExtensionDetailDrawer,UserscriptsExtensionAccessory,ProfileUserscriptsSection,ManagerModel+Extensions,ManagerModel+Userscripts}.swift`。
- **本地化与规格**：`Resources/{en,ru}.lproj/Localizable.strings`、`scripts/make-zh-strings.swift` 及对应 `openspec/specs/` 同步更新。
- **非改动边界**：不改动代理/订阅核心引擎、WebKit 隐私桥接与浏览器 Runner 基本契约；保留既有旧版 `extensions.json`、`userscripts-host.json` 与 `UserDefaults` 外观键的向后兼容解码/迁移。
