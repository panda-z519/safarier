# Design

## Context

参见 [proposal.md](proposal.md) 的背景说明。当前仓库存在三处架构与体验负担：
1. `ProfileEditorView` 在 `2026-12-04` 后拆分为 4 分段标签，虽然 `2026-12-06` 保持了原生 `Form.formStyle(.grouped)`，但用户仍须在 4 个标签间反复切换才能核对出站、区域、隐私与扩展联动。
2. `LocalExtensionDiscovery` 与扩展中心承载了 6 个 Chromium 浏览器目录扫描、TCC 磁盘权限引导及 `WebExtensionUnsupportedAPI` 兼容性受限告警，复杂度远高于 Safari 原生扩展需求。
3. `ManagerAppearance` 维护了 4 套硬编码配色主题，其中 3 套自定义彩色皮肤与 macOS 原生控件融合度不如系统默认浅色/深色。
4. `UserscriptsHostSettings` 已支持全局禁用与单环境继承/白名单，但尚未接入原生 Safari `Userscripts` 的脚本启停状态作为默认基准。

## Goals / Non-Goals

**Goals:**
- 恢复上游（参考提交 `0734b93`）单页原生 `Form.formStyle(.grouped)` 环境详情流，去掉 4-Tab 切换，同时保留顶栏去重、自定义菜单单图标与左右底栏 0pt 齐平。
- 扩展发现、导入与管理全面收敛为纯 Safari 原生 Web 扩展，删除 Chrome / Edge 等 Chromium 浏览器扫描与 Chrome 兼容体检告警。
- 外观收敛为经典三档「跟随系统 / 浅色 / 深色」，完全消费 macOS 原生系统语义色与 `NSAppearance`。
- 建立 Userscripts 三层启停模型（原生 Safari 基准 → 全局三态默认 → 单环境继承覆写 / 白名单），并妥善处理 macOS 沙盒授权边界与旧配置向后兼容。

**Non-Goals:**
- 不改动代理/订阅核心引擎（`SafarierNetwork`）、WebKit 隐私桥接（`SafarierWebKit` / `SafarierObjCSupport`）或浏览器 Runner 核心生命周期。
- 不绕过 macOS TCC 沙盒强行读取未授权的外部应用容器。
- 本次变更不改动已有的侧边栏 4 种布局风格（经典原生 / 分组胶囊 / 抽屉卡片 / 紧凑极客），仅移除自定义彩色皮肤。

## Decisions

### Decision 1：环境详情页恢复上游原生单页流，Safari 扩展置于「启动页签」下方
- **选择**：移除 `ProfileDetailTab` 与分段 `Picker`，在 `ProfileEditorView`（`inline == true`）恢复上游纵向顺序：头部 → 所属分组 → 网络 → 区域与语言 → 机型模拟 → 隐私与指纹保护 → 沙盒 → 启动页签 → **Safari 扩展** → 其他。底栏在单页内恒定展示「还原 / 保存」与状态提示，天然与左侧底栏 0pt 齐平（不再需要扩展页的隐藏按钮占位）。
- **替代方案**：宽屏自定义双栏仪表盘 → 经原型对比，用户更偏好上游原汁原味的 macOS 分组表单，故采纳上游单页方案。
- **已定假设（待确认 1A/1B）**：默认将「Safari 扩展」放在「启动页签」下方（`1A`），若用户偏好高频前置可低成本调整至「网络」下方（`1B`）。

### Decision 2：彻底收敛为纯 Safari 扩展，移除 Chromium 发现与兼容告警
- **选择**：
  - `LocalExtensionDiscovery` 删除 `chrome / edge / arc / brave / vivaldi / opera` 枚举值、Chromium 根目录探测、内置组件过滤及 TCC 受限浏览器目录模型，仅保留 `/Applications`、`~/Applications` 与 `pluginkit` 的 Safari `.app` / `.appex` 扫描。
  - `ExtensionDiscoveryView` 移除多浏览器来源筛选胶囊、完全磁盘访问权限弹窗及授权目录管理，仅保留「本机 Safari 扩展」搜索、可操作过滤与重新扫描。
  - `ExtensionsWorkspaceView`、`ExtensionManagerViews`、`InstalledExtensionDetailDrawer` 移除 `ExtensionCompatibilityBadge` 与 `.crx`/`.xpi` 导入入口。
- **兼容性边界（待确认 2A/2B）**：默认（`2A`）仅删除扫描、导入入口与 UI 兼容告警，对磁盘上历史遗留的旧非 Safari 记录保持安全解码与卸载能力，避免升级后旧数据崩溃。

### Decision 3：外观收敛为经典三档系统模式（跟随系统 / 浅色 / 深色）
- **选择**：将 `ManagerColorTheme` 枚举收敛为 `system`（`NSAppearance = nil`）、`light`（`.aqua`）、`dark`（`.darkAqua`），`ManagerAppearancePalette` 统一复用 `.system` 系统语义色板（`usesSystemChrome = true`），彻底删除 `appleBlue`、`darkConsole`、`warmPaper` 自定义皮肤分支。
- **迁移规则**：`ManagerColorTheme.resolve(_:)` 对旧持久值平滑映射：`appleBlue` / `warmPaper` → `.light`，`darkConsole` → `.dark`，未知值 → `.system`。

### Decision 4：Userscripts 三层脚本启停模型与原生 Safari 基准读取
- **数据模型扩展**（`UserscriptsSettings.swift`）：
  - 新增 `UserscriptsGlobalScriptPolicy: String, Codable`：`followNativeSafari`（默认）、`forceEnabled`、`forceDisabled`。
  - `UserscriptsHostSettings` 新增 `globalScriptPolicies: [String: UserscriptsGlobalScriptPolicy]`（未登记文件名默认 `.followNativeSafari`）以及可选 `nativeStateDirectoryPath: String?`（持久化用户通过标准 `NSOpenPanel` 授权的原生配置目录，如需要）；编码时同步维护兼容语义，解码旧版 `userscripts-host.json` 时把旧 `disabledFilenames` 中未在 `globalScriptPolicies` 出现的条目自动转为 `.forceDisabled`，保证零数据丢失。
- **原生 Safari 状态读取**（`UserscriptsStore.swift`）：
  - 新增只读方法 `readNativeSafariScriptState() -> NativeSafariUserscriptsState`（包含 `authorizationStatus: .synced / .permissionRequired / .notInstalled` 与 `disabledFilenames: Set<String>`）。
  - 读取顺序：1）脚本目录同级 `manifest.json`（若存在且包含 `disabled` 数组）；2）用户显式授权的 `nativeStateDirectoryPath` 下的 `manifest.json` 或 plist；3）默认原版容器/App Group 路径（仅当系统允许只读访问时读取，遇 `EACCES`/`EPERM` 立即返回 `.permissionRequired` 而不抛错）。
- **三层求值优先级**：
  1. `profileConfig.mode == .allowlistOnly` → `profileConfig.enabledFilenames.contains(filename)`
  2. `profileConfig.mode == .inheritGlobal`：
     - 存在单环境 `disabledFilenames` 覆写 → `false`
     - 存在单环境 `enabledFilenames` 覆写 → `true`
     - 否则回落至第 2 层全局策略：
       - `.forceEnabled` → `true`
       - `.forceDisabled` → `false`
       - `.followNativeSafari` → 若原生状态 `.synced` 则 `!nativeDisabled.contains(filename)`，否则按降级默认值（默认 `3A` 为 `true`）。

### 状态组合表（Userscripts 多层规则写同一脚本启停态）

| 第 1 层：原生 Safari 状态 | 第 2 层：全局策略 | 第 3 层：单环境策略 | 最终生效结果 | 对应场景 |
|---|---|---|---|---|
| 已同步：已禁用 | `followNativeSafari` | `inheritGlobal`（无覆写） | 禁用（继承原生 Safari） | S8 |
| 已同步：已禁用 | `forceEnabled` | `inheritGlobal`（无覆写） | 启用（全局默认启用覆盖原生） | S8 |
| 已同步：已启用 | `forceDisabled` | `inheritGlobal`（无覆写） | 禁用（全局默认禁用覆盖原生） | S8 |
| 已同步：已禁用 | `followNativeSafari` | `inheritGlobal` + 单环境启用覆写 | 启用（行内显「恢复继承」） | S9 |
| 已同步：已启用 | `forceEnabled` | `allowlistOnly`（未勾选） | 禁用（白名单隔离优先） | S9 |
| 未授权（沙盒限制） | `followNativeSafari` | `inheritGlobal`（无覆写） | 降级默认启用并提示授权入口 | S10 |

## Risks / Trade-offs

- **[Risk] 原版 Safari Userscripts 不同版本存储格式差异（`manifest.json` vs App Group plist）** → Mitigation：解析器同时兼容 `manifest.json` 的 `disabled` 字符串数组与 plist 键，并做好畸形 JSON/缺失字段容错；解析失败时安全降级并记录状态。
- **[Risk] `UserscriptsNativeHost` 每次网页注入请求都扫盘读原生状态会拖慢加载** → Mitigation：复用 `UserscriptsStore` 既有 `mtime` 缓存，仅当原生配置文件 `mtime` 或大小变化时重解析，零热路径 I/O 开销。
- **[Risk] 移除 Chromium 相关符号后导致既有单元测试和三语本地化键失效** → Mitigation：同步清理对应测试与 `Localizable.strings`，执行 `swift test` 与 `LocalizationCoverageTests` + `plutil -lint` 门禁全绿验证。

## Migration Plan

1. 升级启动时：`ManagerColorTheme.resolve` 自动将历史彩色主题键平滑映射到经典三档；`UserscriptsHostSettings` 自动将旧 `disabledFilenames` 映射进 `globalScriptPolicies`；历史已安装的非 Safari 扩展记录保持可读可卸载。
2. 回滚策略：不改写磁盘目录结构，不破坏既有 JSON 顶层字段，必要时可安全回退代码分支。

## 方案自查

- 场景：共 10 条（`S1`–`S10`），定义于本变更目录下的 3 份增量规格文件（`specs/manager-profile-tabs-and-extension-workspace/spec.md`、`specs/extension-local-discovery/spec.md`、`specs/userscripts-native-safari-sync-and-layered-scope/spec.md`）
- 数量：已覆盖：S4（0 个/多个本机 Safari 扩展）、S7（0 扩展空态、筛选无匹配）、S8/S9（0 个/多条脚本同时受三层策略控制、多环境不同白名单与覆写）
- 内容：已覆盖：S2（名称空、自定义语言/时区空、直连选跟随代理校验）、S6（旧主题键平滑迁移与中英俄三语覆盖）、S10（旧版 `userscripts-host.json` 兼容迁移与脚本重命名/删除同步清理三层引用）
- 时序：已覆盖：S3（即时生效项与草稿脏状态并发互不打断）、S7（卸载当前选中扩展自动回退）、S8/S9（原生 Safari 外部修改后刷新同步、与后台串行写盘队列并发不回弹、多浏览窗口热生效）
- 身份：不涉及：Safarier 为本地单用户 macOS 桌面管理器，无多账号/多角色权限矩阵（仅涉及持久/临时沙盒模式差异，已在现有清理禁用逻辑中覆盖）
- 失败：已覆盖：S2（表单与 sing-box JSON 校验报错展示在底栏）、S4（无 Safari 扩展与加载中态）、S10（macOS TCC 沙盒拒绝读取原版容器或未安装原版应用时的安全降级与授权引导）
- 待确认：1）`1A/1B` 单页中「Safari 扩展」放启动页签后（默认 `1A`）还是网络后；2）`2A/2B` 仅删扫描/导入/告警保留旧记录卸载（默认 `2A`）还是连同兼容结构体全删；3）`3A/3B` 原生 Safari 未授权时「跟随 Safari」默认启用（默认 `3A`）还是默认禁用
