# Design

## Context

详见 `proposal.md` 中的动机与范围。当前仓库已经具备以下可复用基础：
- `SafarierCore`：`SafarierWorkspace` 维护 `extensions.json` 与 `extensions/<UUID>/`；`ExtensionArchiveExtractor` 已支持目录、`.appex`、`.zip`、`.crx`（含 Zip Slip 与 `default_locale` 路径穿越防护）及 `__MSG_*__` 本地化名称解析。
- `SafarierWebKit`：`WebExtensionSupport` 与 `WebViewConfigurationFactory` 已实现按环境隔离的 `WKWebExtensionController` 及与当前环境 `WKWebsiteDataStore`/代理的强绑定。
- `Safarier/ManagerGUI`：`ManagerAppearance.swift` 已提供 4 套精确配色令牌；`NetworkResourcesView.swift` 已建立“侧栏底部图标 → 独立全局工作台 + `‹ 返回环境` + 顶栏分段器”的成熟导航模式；`ProfileEditorView.swift` 目前将 9 个 `Form` 分区全部纵向排列。
- 约束：严禁引入 WebKit 私有接口或页面 JS 注入；不得在主线程或环境切换时做同步磁盘扫描；必须保持 `extensions.json` 向后兼容并通过 `LocalizationCoverageTests`。

## Goals / Non-Goals

**Goals:**
- 在 `SafarierCore` 内以纯 Foundation 实现 `.app` 解析与本机扩展浅层发现，与 GUI 解耦，可完整单元测试。
- 在 `SafarierExtensionRecord` 中建立无歧义、向后兼容的“全局默认 + 单环境覆盖禁用 + 单环境单独启用”状态机，并统一至 ManagerGUI、Browser 热面板与 CLI。
- 1:1 沿用 Safarier 现有 macOS 视觉体系（4 套配色令牌、60pt 渐变大头像头部、56pt 齐平底栏、SF Symbols 图标），通过环境详情页 4 分段标签与独立「扩展工作台」消除长瀑布表单。
- 保证启动管理器与切换环境零磁盘发现开销，后台扫描定向浅层、可取消且带内存缓存与缩略图缓存。

**Non-Goals:**
- 不实现远程 Chrome 应用商店 URL 在线下载安装。
- 不突破 macOS 沙盒去桥接外部 Safari 扩展 App 的原生宿主二进制进程（仅通过 `nativeMessaging` 检测如实提示兼容性边界）。
- 不改动 `SafarierWebKit` 已验证的代理 Fail-Closed 绑定或新建环境弹窗（Sheet）的核心创建流程（新建弹窗继续保持紧凑，但备注保持多行）。

## Decisions

### 1. `.app` 应用包解析与本机扩展浅层发现（`SafarierCore`）
- **决策**：
  - 扩展 `ExtensionArchiveExtractor`：当 `source.pathExtension.lowercased() == "app"` 时，遍历 `source/Contents/PlugIns/*.appex`，查找包含 `Contents/Resources/manifest.json` 的 Web 扩展包（若存在多个，按稳定字典序选首个有效 Web 扩展包；若没有则抛 `WorkspaceError.invalidExtensionManifest`）。
  - 新建 `LocalExtensionDiscovery`（`Sendable` 结构体，支持路径依赖注入以方便纯单测）：
    - **Safari 来源**：合并 `/usr/bin/pluginkit -m -v -p com.apple.Safari.web-extension`（带短超时且失败可降级）与 `/Applications/*.app/Contents/PlugIns/*.appex`、`~/Applications/*.app/Contents/PlugIns/*.appex` 固定浅层路径，按标准化路径去重；检查 `manifest.json` 的 `permissions` / `optional_permissions` 是否含 `"nativeMessaging"`，标记 `requiresNativeHost: Bool`。
    - **Chromium 来源**：仅扫描固定标准目录列表（Google Chrome、Microsoft Edge、Arc、Brave 的 `Default` 与 `Profile *` 下的 `Extensions/<extID>/`），对每个 `<extID>` 的子目录按语义版本号排序**仅读取最高版本目录的 `manifest.json`**，忽略内置系统组件（如无有效 `name` 或 `manifest_version` 非 2/3）与无权限目录；复用 `ExtensionArchiveExtractor.resolveLocalizedManifestName` 解析 `__MSG_*__` 名称，并提取最接近 `32–64px` 的图标路径（仅记 URL，不立即解码整图）。
- **备选方案与取舍**：
  - 放弃全盘递归 `find`（I/O 不可控且易触发 macOS TCC 权限弹窗）；
  - 放弃在扫描线程中直接解码全部 `NSImage`（把 `SafarierCore` 保持零 AppKit 依赖，图标按需在 GUI 层降采样至 `32×32` 放进带上限的 `NSCache`）。

### 2. 全局扩展与单环境覆盖禁用数据模型（`SafarierCore`）
- **决策**：在 `SafarierExtensionRecord` 新增两个向后兼容字段，并通过自定义 `init(from:)` 使用 `decodeIfPresent` 默认兜底（兼容升级前旧 `extensions.json`）：
  - `public var isEnabledGlobally: Bool = false`
  - `public var disabledProfileIDs: Set<UUID> = []`
  - 保持现有 `public var enabledProfileIDs: Set<UUID> = []`。
- **统一判定方法**：
  - `record.isEnabled(for: profileID) -> Bool`：`isEnabledGlobally ? !disabledProfileIDs.contains(profileID) : enabledProfileIDs.contains(profileID)`
  - `record.scopeState(for: profileID) -> ExtensionProfileScopeState`：枚举 `.globalInherited`、`.globalDisabledForProfile`、`.profileEnabled`、`.disabled`。
- **原子状态迁移**：
  - `setGlobalExtension(_ id: UUID, enabled: Bool)`：设 `isEnabledGlobally = enabled`；当 `enabled == false` 时强制清空 `disabledProfileIDs = []`（消除“非全局却含禁用覆盖”幽灵态）。
  - `enableExtension(_ id: UUID, for profileID: UUID)`：全局态下从 `disabledProfileIDs` 移除 `profileID`；非全局态下加入 `enabledProfileIDs`。
  - `disableExtension(_ id: UUID, for profileID: UUID)`：全局态下加入 `disabledProfileIDs`（单独禁用全局）；非全局态下从 `enabledProfileIDs` 移除 `profileID`。
  - `enabledExtensions(for: profileID)`：统一使用 `records.filter { $0.isEnabled(for: profileID) }`，天然驱动 `WebExtensionSupport`、Browser 热管理面板与 CLI。
  - `removeRunnerArtifacts(for: profileID)`：同步从 `enabledProfileIDs` 与 `disabledProfileIDs` 移除 `profileID`。

#### 状态组合表

| `isEnabledGlobally` | `profileID ∈ enabledProfileIDs` | `profileID ∈ disabledProfileIDs` | 实际生效 | 用户操作后迁移 | 场景 |
|---|---|---|---|---|---|
| `true` | 任意 | `false` | 启用（继承全局默认） | 本环境关闭 → 加入 `disabledProfileIDs` | D9 |
| `true` | 任意 | `true` | 停用（本环境单独禁用全局） | 本环境开启 / 恢复全局 → 移出 `disabledProfileIDs` | D9 |
| `false` | `true` | `false`（关闭全局时已清空） | 启用（本环境单独启用） | 本环境关闭 → 移出 `enabledProfileIDs` | D9 |
| `false` | `false` | `false`（关闭全局时已清空） | 停用（未启用） | 本环境开启 → 加入 `enabledProfileIDs` | D9 |
| `true → false` | 保留原有值 | 强制清空为 `∅` | 退回按单环境列表生效 | 杜绝非全局态残留覆盖集 | D10 |
| 删除环境 | 移出 `profileID` | 移出 `profileID` | 清理完成 | 双集合原子清理，不空建文件 | D10 |

### 3. 管理器 UI 分区与性能隔离架构（`Safarier/ManagerGUI`）
- **决策**：
  - **独立扩展工作台**：在 `ManagerModel.Selection` 新增 `.extensions`（附带 `isViewingExtensions` 与 `toggleExtensionsWorkspace()`），在 `ManagerSidebarView` 底栏与「代理与订阅」并排放置 `puzzlepiece.extension` 按钮（带已安装数微章）；在 `SafarierAppView` 路由至新建的 `ExtensionsWorkspaceView`，顶栏 100% 复用 `NetworkResourcesView` 结构（`‹ 返回环境` + 原生分段器 `已安装 / 发现本机扩展` + 右侧主操作按钮）。
  - **按需后台扫描与取消令牌**：在 `ManagerModel` 中以 `discoveryTask: Task<Void, Never>?`、`discoveryGeneration: UInt64`、`discoveredExtensions: [DiscoveredLocalExtension]`、`isDiscoveringExtensions: Bool`、`hasCompletedExtensionDiscovery: Bool` 管理发现态。`reload()` **绝不触发**发现扫描；仅当首次进入「发现本机扩展」分页且未缓存时，或用户点击「重新扫描」时，取消旧任务、递增代数并在 `Task.detached(priority: .userInitiated)` 执行浅层扫描，回主线程校验代数后更新 UI。
  - **详情页 4 分区标签与多行备注**：
    - `ProfileEditorView`（`inline == true`）在 `ProfileDetailHeader` 下方放置原生 `.segmented` 分段器（4 个分页：`常规与网络`、`环境与伪装`、`隐私与沙盒`、`扩展 (N)`），状态存在 `ProfileDetailTab`（切换时仍共用同一个 `ProfileEditorState`，不丢任何草稿）；
    - `常规与网络` 中的备注保持 `TextField("备注", text: $editor.values.notes, prompt: Text("可选"), axis: .vertical).lineLimit(3...6)`，支持多行换行展示与保存；
    - `扩展 (N)` 分页内通过轻量组件展示「全局扩展」与「本环境单独扩展」两张卡片，并使用 `LazyVStack` 与降采样 `NSCache`（上限 64 张 `32×32` 图标）保证滚动 60fps。
  - **与 Browser / CLI 同步**：
    - `BrowserWindowController.extensionAllowedContentTypes()` 增加 `.application`（支持直接选 `.app`）；
    - `BrowserExtensionsSheet` 读取 `record.scopeState(for: session.profile.id)`，清晰区分「全局默认」与「本环境已禁用全局」，热开关复走 `workspace.enableExtension / disableExtension` 自动遵循覆盖语义；
    - `ManagerCLI` 为 `ext enable` / `ext disable` 新增 `--global` 开关（与 `--profile` 互斥），并在 `ext list` 表格增加 `SCOPE` 列（`global` / `local`）及 `--profile` 下的精确状态（`global-on` / `global-off` / `enabled` / `disabled`）。

## Risks / Trade-offs

- **[Risk] 本机外部浏览器扩展目录数量较多或包含损坏 JSON** → **Mitigation**：按目录浅层只读最高版本 `manifest.json`，单条解析失败跳过并继续，整体在后台 `Task.detached` 执行且支持随时取消，绝不卡主线程。
- **[Risk] 含 `nativeMessaging` 的 Safari 扩展（如 `Userscripts.app`）导入后用户误以为原生读写本地磁盘也能工作** → **Mitigation**：扫描与卡片显式标出琥珀色「含原生宿主依赖（部分受限）」警示标签，纯 Web 扩展标绿色「完整兼容」，提前管理预期。
- **[Risk] 旧版 `extensions.json` 缺少 `isEnabledGlobally` / `disabledProfileIDs` 导致解码失败** → **Mitigation**：为 `SafarierExtensionRecord` 实现向后兼容的 `Codable` 默认解码，并编写旧 JSON 夹具单测验证无缝升级。
- **[Risk] `SafarierAppView` 与既有 `ManagerSkinAndNavigationTests` 对 `ManagerModel.Selection` 做了 exhaustive switch 或导航断言** → **Mitigation**：同步更新 `SafarierAppView` 与相关导航测试，确保现有 4 套配色主题与侧栏风格零回归。

## 方案自查

```text
方案自查
- 场景：共 10 条（D1–D10），分别写在 specs/extension-local-discovery/spec.md（D1–D4、D7）、specs/extension-global-and-profile-scope/spec.md（D9–D10）与 specs/manager-profile-tabs-and-extension-workspace/spec.md（D5–D6、D8、D10）中
- 数量：已覆盖：D3（多版本取最高、多来源聚合）、D7（零扩展/未装外部浏览器空态、懒加载与图标缓存上限）、D9（多环境同时覆盖禁用全局扩展）
- 内容：已覆盖：D1（非扩展 .app、缺失或非法 manifest 拒绝）、D2（nativeMessaging 宿主依赖标注）、D3（__MSG_*__ 本地化名称解析与系统组件过滤）、D10（多行备注换行持久化、旧版 extensions.json 兼容解码）
- 时序：已覆盖：D5（切换 4 分区标签保留未保存草稿）、D7（启动/切环境 0 次扫盘、连续点击重新扫描取消旧任务与代数防覆盖）、D9（运行中窗口热关闭全局扩展仅影响本环境）
- 身份：已覆盖：D4、D6、D9（全局默认 vs 单环境白名单/黑名单覆盖严格隔离；本机扫描严格只读扩展清单与图标、不碰外部浏览器 Cookie/凭据；运行时延续既有单环境存储与代理 Fail-Closed）
- 失败：已覆盖：D1（无效 .app 清晰本地化报错且不留临时残留）、D2/D3/D7（pluginkit 不可用或外部浏览器目录无权限时优雅跳过不阻断全局发现）
- 待确认：无（核心交互、多行备注、全局与单环境覆盖禁用模型及 1:1 真实视觉原型已与用户对齐）
```
