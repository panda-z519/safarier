# Tasks

## 1. Wave 1 · 车道 A（Core 解析与错误脱敏，可与车道 B/C/D 并行）

- [x] 1.1 修复 `Sources/SafarierCore/ProxyStringParser.swift` 中 URL 密码含 `#` 泄漏至 `suggestedName`、多冒号 `user:pass@host:port` 误拆、CRLF 换行行号翻倍、UTF-8 BOM 及 `#` 注释行处理，并在 `Tests/SafarierCoreTests/ProxyStringParserTests.swift` 补齐对应模糊与防泄漏单测（验证：`ProxyStringParserTests` 全绿且 `suggestedName` 绝不含密码片段）
- [x] 1.2 在 `Sources/Safarier/ManagerGUI/DisplayText.swift` 补齐 `ProxyValidationError` 本地化分支并新增 `DisplayText.sanitizeDiagnosticText(_:)` 对 URL 凭据、敏感查询参数与本机绝对路径脱敏，同时确保 `DisplayText.describe` 输出均经脱敏（验证：单测断言错误描述与脱敏辅助均不含明文密码/Token/用户目录路径）

## 2. Wave 1 · 车道 B（模型状态、并发原子性与单跳审计，可与车道 A/C/D 并行）

- [x] 2.1 在 `Sources/Safarier/ManagerGUI/ManagerModel+NetworkResources.swift` 为 `updateSubscriptionSource` 加入与刷新共享的 `refreshing` 单飞互斥锁、内联文件 `0600` 原子临时文件替换、并发删除防孤儿写回与中途取消真实原子回滚，并新增 `validateSubscriptionSourceInput(_:mode:subscriptionID:inlineDirectory:)` 与 `maxImportFileBytes`（4 MiB）体积校验（验证：真实中途取消与并发锁集成测试通过，磁盘文件保持原内容与 `0600` 权限）
- [x] 2.2 在 `Sources/Safarier/ManagerGUI/ManagerModel+NetworkResources.swift` 抽出 `resolveBatchProxyNames(draftNames:existingNames:)` 统一重名编号纯函数，并将 `importProxiesBatch` 改用 `workspace.proxies.mutateAll` 单锁一次性原子落盘配合失败密钥回滚清理（验证：预览名称与落盘一致，重试不产生重复记录，失败后无残留代理与孤立钥匙串项）
- [x] 2.3 在 `Sources/Safarier/ManagerGUI/ProfileEditorState.swift` 与 `Sources/Safarier/ManagerGUI/ManagerModel.swift` 兼容代理/订阅删除迁移引起的外部出站引用更新（不清空未保存草稿），并在 `saveValidated` 保存前 Fail-Closed 强校验 `proxyID`/`subscriptionID` 存在性（验证：草稿保留与悬空引用拦截回归测试通过）
- [x] 2.4 在 `Sources/Safarier/ManagerGUI/StrictSignupAuditView.swift` 使手动公网单跳代理实时出口地理探测接入 `model.hostVPNPolicy` 与 `HostVPNUnderlayPlanner.plan(forSingleHopProxy:policy:snapshotProvider:)`，活跃 TUN 默认策略下经临时沙盒 `sing-box`（`0700`、结束销毁）探测（验证：代码编译通过且无绕过宿主 VPN 策略路径）

## 3. Wave 1 · 车道 C（代理视图与工作台交互，可与车道 A/B/D 并行）

- [x] 3.1 修复 `Sources/Safarier/ManagerGUI/ProxyViews.swift` 的删除确认弹窗（补外层 `ScrollView` 与最大高度防小屏裁切）、`draftTestTask` 代际令牌与切换模式即时取消防 `sing-box` 泄漏、批量导入预览复用 `ManagerModel.resolveBatchProxyNames` 与防重入提交、非阻塞 `NSOpenPanel.beginSheetModal` + `allowedContentTypes` + 4 MiB 上限校验（验证：代码通过编译，小屏删除弹窗可滚动且底部按钮完整露出）
- [x] 3.2 完善 `Sources/Safarier/ManagerGUI/ProxyViews.swift` 与 `Sources/Safarier/ManagerGUI/NetworkResourcesView.swift` 的原生体验：补齐纯图标按钮 `accessibilityLabel`、单选行与筛选胶囊 `.isSelected`、高亮选中行 `ProxyLatencyView` 高对比配色、`ProxyPickerPopover` 方向键与回车导航、`NetworkResourcesView` 的 `ScrollViewReader` 滚入选中项、仅未保存输入时拦截点外关闭、密码显隐保焦与用户名变更重置密码显式标记、去除硬编码中文标点并修复 `228pt` 侧栏与四语截断（验证：编译零警告且本地化键清单同步交付 Wave 2）

## 4. Wave 1 · 车道 D（订阅视图、节点选择器与环境表单，可与车道 A/B/C 并行）

- [x] 4.1 修复 `Sources/Safarier/ManagerGUI/SubscriptionViews.swift` 的 `SubscriptionErrorDiagnosticCard` 展示与剪贴板复制脱敏（调用 `DisplayText.sanitizeDiagnosticText`）、删除确认弹窗外层 `ScrollView` 与最大高度、`fetchTask`/节点测速代际令牌与模式切换即时取消、`SubscriptionSourceEditorView` 按来源模式调用 `ManagerModel.validateSubscriptionSourceInput` 严格隔离，以及非阻塞 `NSOpenPanel.beginSheetModal` + `allowedContentTypes` + 体积上限校验（验证：远端模式拒绝 `file://` 与跨订阅内联路径，剪贴板不含凭据与路径）
- [x] 4.2 完善 `Sources/Safarier/ManagerGUI/SubscriptionViews.swift` 与 `Sources/Safarier/ManagerGUI/ProfileEditorView.swift` 的原生交互：补齐纯图标按钮 `accessibilityLabel`、`.isSelected` 与选中行高对比延迟显示；修复 `NodePickerView` 失焦与中文输入法组合态方向键导航；修复 8 列表格与俄/土语 6 处截断；优化 100+ 节点列表排序/过滤稳定性与重名节点区分展示；仅未保存草稿时拦截点外关闭并去除硬编码中文标点（验证：编译零警告且本地化键清单同步交付 Wave 2）

## 5. Wave 2 · 主代理合流、本地化、全量回归测试与真机复验

- [x] 5.1 汇总车道 A～D 新增/变更的全部本地化字符串并同步更新 `Resources/en.lproj/Localizable.strings`、`Resources/ru.lproj/Localizable.strings`、`Resources/tr.lproj/Localizable.strings`（绝不提交生成的 `zh-Hans.lproj`），执行 `plutil -lint Resources/*.lproj/Localizable.strings` 校验（验证：全部 `plutil -lint` 返回 OK 且 `LocalizationCoverageTests` 全绿）
- [x] 5.2 重写 `Tests/SafarierAppTests/ProxyManagementTests.swift` 中预取消假测试 `testUpdateInlineSubscriptionSourceRestoresPreviousFileOnCancellation` 为真实中途取消回滚测试，并补齐并发刷新互斥、跨模式来源拦截、批量导入原子回滚、迁移保留未保存草稿、悬空引用 Fail-Closed 与错误脱敏回归测试（全部使用 `example.com`/`.invalid` 与 RFC 5737 示例地址）（验证：所有新增与既有测试真实命中目标分支并通过）
- [x] 5.3 执行上游 PR 红线自查（零明文私有符号、零 `WKUserScript`、`0700`/`0600` 权限、Fail-Closed）、全量 `swift test`（零警告零失败）以及 `cua-driver` 虚拟副屏关键场景视觉复验（含小屏删除滚动弹窗、选中行延迟对比度、批量导入预览一致性、剪贴板脱敏与四语截断核查），清理临时进程与虚拟副屏（验证：`swift test` 全绿且实机截图验证全部通过）

## Workflow follow-up

- 所有任务与验收通过并经用户审查确认后，再执行 `openspec archive harden-proxy-subscription-management` 合并增量规格并归档变更。
