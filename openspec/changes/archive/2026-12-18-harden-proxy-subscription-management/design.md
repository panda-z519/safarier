# Design

## Context

详见 [proposal.md](proposal.md) 的背景说明与 3 份增量规格。当前工作区已有 16 个未提交改动文件，在合并或提上游 PR 前需集中修复 4 项 Blocker、7 项 Critical、6 项 Major 与 1 项预取消无效测试，并按用户要求以**并行方式**推进修复，同时严格守住 Safarier 上游红线（零私有符号、零 `WKUserScript`、严格 Fail-Closed、`0700`/`0600` 原子写入、不引入新依赖、不提交自动生成的 `zh-Hans.lproj`）。

## Goals / Non-Goals

**Goals:**
- 根除明文凭据写入 `proxies.json` 与诊断文本/剪贴板泄漏路径。
- 通过代际令牌、单飞互斥锁与 `0600` 原子替换消除异步任务竞态、状态撕裂与 `sing-box` 进程泄漏。
- 保证批量导入预览与落盘 100% 一致且支持失败原子回滚，保障外部删除迁移不破坏环境未保存草稿。
- 全面补齐 macOS 14+ 原生无障碍、高对比度选中态、键盘导航、非阻塞文件选择与四语无裁切。
- 将实现拆分为 **4 条严格互斥文件的并行车道（Wave 1）+ 1 个统一合流与测试验证车道（Wave 2）**，确保多子代理并行修改零冲突、接口一次编译通过。

**Non-Goals:**
- 不重构 `SafarierObjCSupport`、浏览器核心窗口逻辑、扩展中心或 Userscripts。
- 不引入新的持久化引擎或第三方 UI 库。
- 不改变现有 `RecordRepository` / `SafarierWorkspace` 文件格式兼容性。

## Decisions

### 1. URL 解析与错误脱敏边界（Lane A）
- **决策**：在 `ProxyStringParser` 解析标准代理 URI 时，先按最后一个有效 `@` 分离 `userinfo` 与 `host:port/path#fragment`，再仅从 `host` 之后的子串提取 `#fragment` 作为 `suggestedName`；当密码本身含未转义 `#` 时，绝不将其切入备注字段。多行解析先剥离首部 UTF-8 BOM，再统一将 `\r\n` / `\r` 规范为 `\n`（保留真实物理行号），跳过空白行与以 `#` 开头的注释行；对 `user:pass@host:port` 中密码含冒号的情况按首冒号拆分用户名与密码并明确校验端口。
- **决策**：在 `DisplayText` 中补全 `ProxyValidationError` 本地化，并新增统一脱敏入口 `DisplayText.sanitizeDiagnosticText(_:)`：屏蔽 `scheme://user:pass@` 凭据段、脱敏 URL 查询串中的敏感参数键（`token`/`key`/`password`/`secret`/`auth`/`pass`/`pwd`）及掩码本机绝对用户路径（`/Users/<name>/...`、`/var/folders/...`），供 `DisplayText.describe` 与订阅诊断卡片复用。
- **备选方案**：在每个视图各自做正则替换。放弃原因：易遗漏分支且难以做统一单测防回归。

### 2. 任务代际隔离、订阅单飞互斥与 `0600` 原子替换（Lane B / C / D）
- **决策**：
  - 视图内异步句柄（`ProxyViews` 的 `draftTestTask`、`SubscriptionViews` 的 `fetchTask` 与节点测速句柄）均配套递增整型 `generation` 计数器；新任务启动或切换编辑模式时先 `cancel()` 旧任务并递增 `generation`，`defer` 清理与结果回写必须校验 `generation == currentGeneration`，防止旧任务抹掉新任务句柄或覆写新界面状态。
  - `ManagerModel.updateSubscriptionSource` 与 `refreshSubscription` 共用 `refreshing` 订阅 ID 集合做单飞互斥；内联内容更新先写入同目录临时文件（权限 `0600`）再通过原子替换落地；进入更新前先保存旧文件快照，若中途取消、拉取/解析失败，先检查订阅记录是否仍存在（防止并发删除后复活孤儿文件），仅在仍存在时原子恢复原文件内容与 `0600` 权限。
  - 来源模式隔离：`ManagerModel` 提供 `validateSubscriptionSourceInput(_:mode:subscriptionID:inlineDirectory:)`，远端 URL 模式严格限定 `http`/`https` 禁止 `file://`；本地文件模式禁止指向 `subscriptions-inline/` 目录下属于其他订阅 ID 的文件；单文件读取设上限 `maxImportFileBytes = 4 * 1024 * 1024`（4 MiB）。
- **备选方案**：使用全局串行 `Actor` 队列把所有订阅操作串行化。放弃原因：不同订阅互不干扰，按订阅 ID 细粒度单飞互斥更符合并行体验且改动最小。

### 3. 批量导入原子事务与环境草稿外部迁移兼容（Lane B / C）
- **决策**：
  - `ManagerModel` 提供纯函数 `resolveBatchProxyNames(draftNames:existingNames:) -> [String]`，预览列表与实际落盘共用同一套重名编号规则，确保所见即所得。
  - `importProxiesBatch` 改用 `workspace.proxies.mutateAll` 在单把排他文件锁内一次性校验全部代理并原子写入 `proxies.json`；密钥写入按“记录本批次已写入 ID，任意失败则按列表清理已写密钥并抛出错误”的事务模式处理，彻底消除 `O(N²)` 写盘与重试重复导入。
  - `ProfileEditorState.receive(_:)` 在 `hasChanges == true` 时，除已支持的 `groupID` 外部变更外，若检测到外部仅变更了出站引用字段（`proxyID` / `subscriptionID` / `subscriptionNodeID` / `outboundKind` 等由删除迁移引起的变更）且当前草稿尚未手动改动出站配置，则同步出站基准与草稿出站字段、保留用户未保存的其余草稿；若草稿已改动出站，则仅推进 `original` 中的非冲突字段并保留用户意图，且在 `ManagerModel.saveValidated` 前强制 Fail-Closed 校验目标 `proxyID` / `subscriptionID` 仍然存在。
- **备选方案**：删除迁移时强制重置打开中的环境编辑器草稿。放弃原因：直接违背 `manager-profile-tabs-and-extension-workspace` 不丢用户未保存草稿的规格要求。

### 4. 单跳代理严格注册审计对齐 `hostVPNPolicy`（Lane B）
- **决策**：`StrictSignupAuditView` 对手动公网单跳代理发起实时出口地理探测时，先经 `HostVPNUnderlayPlanner.plan(forSingleHopProxy:policy:snapshotProvider:)` 计算底座方案；当无需托管底座（无活跃 TUN、回环/私网豁免或策略为 `.allowRelay`）时沿用轻量直探，当需要物理网卡直连隔离（活跃 TUN 且策略为 `.bypassWhenTunnelActive`）时与两跳/节点路径一致经临时沙盒 `sing-box`（目录 `0700`、结束即销毁）实测，严格满足 Fail-Closed 与防套娃契约。

### 5. 原生 macOS 交互、无障碍、键盘导航与四语防裁切（Lane C / D）
- **决策**：
  - 删除确认弹窗（代理与订阅）外层统一包 `ScrollView` 并限定内容最大高度（配合固定底部操作栏），适配 13"/14" 视口。
  - 全部纯图标按钮补 `accessibilityLabel`，自定义单选行与筛选胶囊补 `.accessibilityAddTraits(isSelected ? .isSelected : [])`；选中行上的延迟状态在 `isSelected` 时切换为白色/高对比底色胶囊，解决蓝底红绿字低对比度问题。
  - `NodePickerView` 与 `ProxyPickerPopover` 在容器层使用公开 SwiftUI `.onKeyPress(.upArrow/.downArrow/.return)`（并避让中文输入法组合态）+ `ScrollViewReader` 滚动跟随；`NetworkResourcesView` 选中切换同样接入 `ScrollViewReader`。
  - 文件选择由阻塞式 `NSOpenPanel.runModal()` 改为 `beginSheetModal(for:)` 并声明 `allowedContentTypes`（`.plainText` / `.yaml` / `.json` / `.text`）；表单弹窗仅在 `hasUnsavedInput` 时拦截点外关闭；去除硬编码中文标点 `：` `；` 统一走 `L10n`。
  - 针对 100+ 节点列表，在 `SubscriptionViews` 中将排序/过滤计算收敛到稳定派生状态并避免在每次输入抖动时全量重校验，重名节点附协议/主机端口后缀区分；修复侧栏 `228pt` 截断与 6 处俄/土语按钮与列头裁切。

### 6. 并行修复车道划分与跨车道接口契约（严格文件互斥）

| 阶段 | 车道 | 独占文件（零重叠） | 核心职责 |
| :--- | :--- | :--- | :--- |
| **Wave 1（4 路并行）** | **Lane A**：Core 解析与脱敏 | `Sources/SafarierCore/ProxyStringParser.swift`<br>`Sources/Safarier/ManagerGUI/DisplayText.swift`<br>`Tests/SafarierCoreTests/ProxyStringParserTests.swift` | B-1、B-2（错误层）、Major 解析器边界、`DisplayText.sanitizeDiagnosticText`、Core 模糊与防泄漏单测 |
| **Wave 1（4 路并行）** | **Lane B**：模型状态、并发原子性与单跳审计 | `Sources/Safarier/ManagerGUI/ManagerModel+NetworkResources.swift`<br>`Sources/Safarier/ManagerGUI/ManagerModel.swift`<br>`Sources/Safarier/ManagerGUI/ProfileEditorState.swift`<br>`Sources/Safarier/ManagerGUI/StrictSignupAuditView.swift` | C-1、C-2、C-3（模型校验）、C-4（批写事务与命名纯函数）、Major #4 单跳审计 `hostVPNPolicy` |
| **Wave 1（4 路并行）** | **Lane C**：代理视图与工作台交互 | `Sources/Safarier/ManagerGUI/ProxyViews.swift`<br>`Sources/Safarier/ManagerGUI/NetworkResourcesView.swift` | B-3（代理删除滚动）、B-4（草稿测试代际）、C-4（预览一致）、C-5/6/7（代理与工作台无障碍/对比度/键盘/滚动/截断）、非阻塞文件选择与点外保护 |
| **Wave 1（4 路并行）** | **Lane D**：订阅视图、节点选择器与环境表单 | `Sources/Safarier/ManagerGUI/SubscriptionViews.swift`<br>`Sources/Safarier/ManagerGUI/ProfileEditorView.swift` | B-2（诊断脱敏）、B-3（订阅删除滚动）、B-4（拉取/测速代际）、C-3（来源模式护栏）、C-5/6/7（订阅与节点选择器无障碍/键盘/四语/百节点性能）、非阻塞文件选择 |
| **Wave 2（主代理合流）** | **Lane E**：三语合流、集成回归测试与全量验收 | `Resources/en.lproj/Localizable.strings`<br>`Resources/ru.lproj/Localizable.strings`<br>`Resources/tr.lproj/Localizable.strings`<br>`Tests/SafarierAppTests/ProxyManagementTests.swift` | 统一汇总新增/变更文案并同步三语（严禁提交 `zh-Hans.lproj`）、替换预取消假测试为真中途取消回滚测试、补并发/批写/草稿/审计回归测试、跑全量 `swift test` 与关键场景真机复验 |

**Wave 1 跨车道冻结契约（保证四路并行一次编通）：**
1. `DisplayText.sanitizeDiagnosticText(_ raw: String) -> String`（Lane A 定义，Lane D 调用）
2. `ManagerModel.resolveBatchProxyNames(draftNames: [String], existingNames: [String]) -> [String]`（Lane B 定义，Lane C 调用）
3. `ManagerModel.maxImportFileBytes: Int`（4 MiB）与 `ManagerModel.validateImportFileSize(at url: URL) throws`（Lane B 定义，Lane C / D 调用）
4. `ManagerModel.validateSubscriptionSourceInput(_ raw: String, mode: SubscriptionSourceMode, subscriptionID: UUID, inlineDirectory: URL) -> String?`（Lane B 定义，Lane D 调用）

## Risks / Trade-offs

- **[Risk] 并行修改期间各车道新增本地化文案若各自写 `.lproj` 会产生覆盖冲突** → **Mitigation**：Wave 1 各车道只编写源码中的 `L10n.text(...)` 调用并在完成回报中列出新增中文 key；由 Wave 2 主代理一次性合并写入 `en`/`ru`/`tr` 三份 `.strings` 并执行 `plutil -lint` 与 `LocalizationCoverageTests`。
- **[Risk] 单跳代理在活跃 TUN 下走临时 `sing-box` 地理探测会增加约 200~400ms 启动耗时** → **Mitigation**：仅在活跃 TUN 且策略为 `.bypassWhenTunnelActive`、目标为公网地址时启用，无 TUN 或回环/私网零额外开销，与两跳/节点探测架构一致。
- **[Risk] 批量导入原子事务中，若钥匙串写入中途报错，需精确回滚本次新写条目而不误删已有代理密钥** → **Mitigation**：每个新代理使用全新 `UUID` 作为钥匙串账户键，失败时仅删除本批次新生成的 `UUID` 集合，绝不触碰存量代理凭据。
- **[Risk] 并发测试中同时编译会导致 `.build/` 锁争用** → **Mitigation**：Wave 1 四路子代理专注静态源码改动，不并发跑 `swift test`；全部合流后由主代理串行执行完整编译、测试与真机抽验。

## 方案自查

方案自查
- 场景：共 13 条（S1～S13），分别写入 `specs/proxy-subscription-management/spec.md`（S1 密码含 `#` 不泄漏、S2 CRLF/BOM/注释行解析、S3 诊断与剪贴板脱敏、S4 批量导入预览重名一致、S5 批量导入中途失败/重试无重复、S6 超大本地文件拦截、S7 订阅刷新与改源并发互斥、S8 内联订阅中途取消回滚防孤儿、S9 远端模式拦截 `file://` 与跨订阅内联路径、S10 草稿测速连点/切模式零进程泄漏、S11 13 寸屏删除确认滚动无裁切、S12 无障碍/对比度/键盘导航、S13 四语防裁切与未保存表单防误关），另在 `specs/host-vpn-adaptive-underlay/spec.md` 与 `specs/manager-profile-tabs-and-extension-workspace/spec.md` 补充单跳代理审计遵循 `hostVPNPolicy` 与迁移保留未保存草稿/悬空引用 Fail-Closed。
- 数量：已覆盖：S4、S5、S6、S11、S12（空列表/单条/重名多条/100+ 节点排序过滤、4 MiB 单文件体积上限与多关联环境删除弹窗滚动）。
- 内容：已覆盖：S1、S2、S3、S9、S13（URL 密码含 `#`、多冒号密码、CRLF/BOM/`#` 注释、敏感查询参数与路径脱敏、跨模式 `file://` 拦截、四语长文案与标点本地化）。
- 时序：已覆盖：S5、S7、S8、S10 与外部迁移草稿保留场景（连点测速/切换编辑模式、刷新与改源并发、修改与并发删除、批量导入防重入、迁移与未保存草稿并发）。
- 身份：已覆盖：S3、S8、S9（单机应用无多租户账号，但涉及本机凭据与订阅归属隔离：禁止越权篡改其他订阅的 `subscriptions-inline/<ID>.txt`，`0600`/`0700` 权限与剪贴板零凭据泄漏）。
- 失败：已覆盖：S3、S5、S6、S8、S9 及悬空引用保存拦截（单路由/双路由失败脱敏、批写与钥匙串失败回滚、取消回滚防孤儿、悬空 `proxyID`/`subscriptionID` Fail-Closed 报错）。
- 待确认：请用户确认本地文件导入体积上限默认值（推荐 `4 MiB`）与 Wave 1 四路并行 + Wave 2 主代理合流的实施节奏。
