# Proposal

## Why

当前 Safarier 虽然已具备原生 Web 扩展（`WKWebExtension`）运行时、工具栏弹窗与基础导入能力，但在真实使用中仍有三个明显短板：
1. 普通用户不熟悉手动挑选 `manifest.json` 文件夹或 `.zip` / `.crx`，且 macOS 文件弹窗无法点进 `/Applications/*.app` 选择内部的 `.appex`，导致不知道如何把本机已安装的 Safari 或 Chrome 扩展导入进来。
2. 扩展目前只能逐个环境单独勾选启用，缺少“全局默认启用、且允许特定环境单独禁用覆盖”的常用能力。
3. 管理器环境详情页将 9 个配置区块纵向堆叠在同一滚动表单中（约 3.4 屏长度），继续叠加扩展管理会使主内容区无限拉长；同时若在日常切换环境时同步扫描磁盘会直接影响界面流畅度。

## What Changes

- **支持 `.app` 直接导入与本机扩展按需异步发现**：
  - 扩展导入器支持直接选择 `.app` 应用包，自动定位并校验 `Contents/PlugIns/*.appex/Contents/Resources/manifest.json`。
  - 新增后台按需浅层扫描器，一键发现本机已安装的 Safari Web 扩展（`pluginkit` + `/Applications/*.app`）与 Chromium 系浏览器（Chrome / Edge / Arc / Brave）已安装扩展，多版本自动取最高版本，自动识别 `__MSG_*__` 名称与 `nativeMessaging` 宿主依赖警示，扫描结果内存缓存、切环境零 I/O。
- **支持全局扩展与单环境单独禁用覆盖**：
  - 在 `SafarierExtensionRecord` 中向后兼容扩展 `isEnabledGlobally` 与 `disabledProfileIDs` 字段：全局扩展默认对所有环境生效，任意环境可单独关闭（记入 `disabledProfileIDs`）并可一键恢复继承全局；关闭全局时自动清空覆盖集，删除环境时同步清理两套引用。
  - 在扩展工作台、环境详情页、浏览窗口热管理面板及 CLI（`--global`）中统一支持该作用域模型。
- **管理器主内容区 4 分区重构与独立扩展工作台（1:1 沿用现有 macOS 视觉语言）**：
  - 侧边栏底部新增独立「扩展工作台」图标入口（与现有「代理与订阅」工作台对称，沿用同源 56pt 底栏与顶栏结构），集中承载「已安装（含全局开关与卸载）」与「发现本机扩展（来源筛选 + 一键导入）」。
  - 环境详情页保留既有 60pt 渐变大头像头部与操作条，将原有 9 个纵向堆叠分区收口为 **4 个原生分段标签页**：`常规与网络`、`环境与伪装`、`隐私与沙盒`、`扩展 (N)`；切换标签保留未保存表单草稿，`常规与网络` 中的备注保持多行自适应编辑。
  - 全量沿用 `ManagerAppearance` 4 套真实配色令牌与 SF Symbols 线性图标（零 Emoji），并同步补齐中英文 `Localizable.strings`。

## Capabilities

### New Capabilities
- `extension-local-discovery`: 本机 Safari 与 Chromium 系浏览器扩展的按需后台浅层发现、`.app` 应用包直接导入、`nativeMessaging` 宿主依赖识别与图标/结果缓存。
- `extension-global-and-profile-scope`: 全局扩展默认启用、单环境单独启用、单环境覆盖禁用全局扩展及恢复继承的状态机与跨入口一致性（ManagerGUI / Browser / CLI / Workspace）。
- `manager-profile-tabs-and-extension-workspace`: 管理器环境详情页 4 分区原生分段标签、多行备注保留、以及侧边栏独立的「扩展工作台」信息架构与性能边界。

### Modified Capabilities
<!-- 无现有 specs/ 需求变更 -->

## Impact

- **SafarierCore**：
  - `ExtensionArchiveExtractor.swift`（新增 `.app` 解析）、`SafarierWorkspace.swift`（`SafarierExtensionRecord` 向后兼容新增全局与禁用覆盖字段及原子方法）、新建 `LocalExtensionDiscovery.swift`（按需异步浅层发现器）。
- **Safarier/ManagerGUI**：
  - `ManagerModel.swift`（扩展工作台选中态、按需异步扫描任务与取消令牌、全局/覆盖写操作）、`ManagerSidebarView.swift`（底栏新增扩展工作台按钮与徽标）、`SafarierAppView.swift`（接入独立 `ExtensionsWorkspaceView`）、`ProfileEditorView.swift`（4 分区原生分段控制与多行备注保留）、`ExtensionManagerViews.swift`（重构为详情页轻量双卡「全局扩展 / 本环境单独扩展」+ 新建独立 `ExtensionsWorkspaceView.swift`）。
- **Safarier/Browser 与 ManagerCLI**：
  - `BrowserExtensionsSheet.swift`（热关闭全局扩展自动记为本环境单独禁用并清晰标注状态）、`BrowserWindowController.swift`（文件选择框允许 `.app`）、`ManagerCLI.swift`（支持 `ext enable/disable --global` 与全局状态列展示）。
- **本地化与测试**：
  - `Resources/en.lproj/Localizable.strings` 补齐全部新增中文文案英文翻译；新增 Core / CLI / ManagerGUI / Browser 对应单元测试与回归测试。
- **范围排除**：
  - 不做远程 Chrome 应用商店 URL 自动下载（仅做本地发现与本地文件/`.app` 导入）；不引入任何 WebKit 私有接口或页面脚本注入；不读取外部浏览器的 Cookie、登录态或用户数据。
