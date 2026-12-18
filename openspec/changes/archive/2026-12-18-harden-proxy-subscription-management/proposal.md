# Proposal

## Why

前期完成的代理与订阅管理 UI 重构在严格质量与安全审查中被检出 4 项阻断（Blocker）、7 项严重（Critical）、6 项主要（Major）缺陷及 1 项预取消无效测试，涵盖明文密码写入 `proxies.json` 与剪贴板、并发任务竞态导致 `sing-box` 进程残留与订阅状态撕裂、删除迁移覆盖或阻断环境草稿、跨模式订阅源污染内联文件，以及无障碍标签、选中态对比度、键盘导航和四语布局裁切等问题。当前改动尚未合并，必须在交付或合入上游前，按严格互斥模块并行完成系统性安全加固、状态一致性修复与原生 macOS 交互打磨，使之完全满足上游 `CONTRIBUTING.zh-CN.md`、Fail-Closed 契约与 OpenSpec 规格要求。

## What Changes

- **代理字符串解析与错误脱敏加固**：
  - 修复 `ProxyStringParser` 对 URL 密码中 `#`、CRLF 换行行号翻倍、UTF-8 BOM、`#` 注释行及多冒号 `user:pass@host:port` 的边界处理，确保密码绝不泄漏到 `suggestedName` 或 `proxies.json`。
  - 加固 `DisplayText.describe` 与订阅诊断卡片，补齐 `ProxyValidationError` 本地化，对错误摘要、单路由错误与一键复制内容统一执行凭据/Token/本地敏感路径脱敏。
- **并发任务代际隔离与订阅源原子生命周期**：
  - 为代理草稿测试、订阅拉取与节点检测任务引入代际令牌（generation token），并在切换编辑模式或取消时立即终止旧任务，消除 `sing-box` 子进程泄漏与旧结果覆盖新状态问题。
  - 为 `ManagerModel.updateSubscriptionSource` 增加 `refreshing` 并发互斥锁、原子临时文件替换（`0600` 权限）、并发删除防孤儿文件检查与真实取消回滚，并在 `SubscriptionSourceEditorView` 中按来源模式严格校验（阻断跨模式 `file://` 与篡改其他订阅的内联 `.txt` 文件）。
- **批量导入原子化、预览一致性与删除迁移草稿兼容**：
  - 在 `ManagerModel.importProxiesBatch` 中复用 `RecordRepository.mutateAll` 实现单锁原子落盘与密钥事务清理，修复重试重复导入、预览重名编号与实际不一致、`O(N²)` 主线程阻塞及无界本地文件读取。
  - 扩展 `ProfileEditorState.receive(_:)` 以兼容代理/订阅删除迁移引发的环境外部变更而不破坏未保存草稿，在 `ManagerModel.saveValidated` 前对引用 `proxyID`/`subscriptionID` 强制 Fail-Closed 校验。
  - 为代理与订阅删除确认弹窗补齐外层 `ScrollView` 与视口高度约束，确保 13"/14" 屏幕下底部操作栏绝不裁切；为单跳代理严格注册审计接入 `hostVPNPolicy` 宿主 VPN 策略。
- **原生 macOS 交互、无障碍、键盘导航与四语防裁切**：
  - 补齐所有纯图标按钮的无障碍标签、单选行/状态筛选胶囊的 `.isSelected` 语义，修复选中行上红绿延迟文本对比度不足问题。
  - 完善 `NodePickerView` 与 `ProxyPickerPopover` 键盘上下键导航及 `NetworkResourcesView` 的 `ScrollViewReader` 滚动定位；修复 6 处俄/土语及 `1280×820` 中文侧栏与表格截断。
  - 将本地文件选择切换为非阻塞 `NSOpenPanel.beginSheetModal` 并声明 `allowedContentTypes`；仅在表单存在未保存输入时启用点外关闭保护；修复密码显示切换失焦、用户名变更未重置密码显式要求与硬编码中文标点；优化百节点实时重校验/排序性能与重名节点区分。
- **有效回归测试体系**：
  - 替换 `testUpdateInlineSubscriptionSourceRestoresPreviousFileOnCancellation` 预取消无效用例，补齐真实中途取消回滚、凭据脱敏、解析器边界模糊样本、并发刷新锁、批量导入原子回滚、迁移草稿保留及四语本地化覆盖回归测试（全部使用 `example.com` / `.invalid` 与 RFC 5737 示例地址）。

## Capabilities

### New Capabilities
- `proxy-subscription-management`: 定义代理单条/批量解析与原子导入、错误与剪贴板凭据脱敏、订阅源模式隔离与并发原子生命周期、删除迁移安全确认，以及代理与订阅工作台原生无障碍、键盘导航与多语言排版契约。

### Modified Capabilities
- `host-vpn-adaptive-underlay`: 扩展手动公网单跳代理防套娃契约，明确严格注册审计面板中的单跳代理出口地理探测同样遵循工作区 `hostVPNPolicy`，绝不绕过宿主机 TUN 隔离策略。
- `manager-profile-tabs-and-extension-workspace`: 扩展环境详情页草稿保护契约，明确代理或订阅删除迁移引起的环境外部引用变更不清空未保存表单草稿，且保存前严格 Fail-Closed 校验出站引用存在性。

## Impact

- **Core 层**：[ProxyStringParser.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/SafarierCore/ProxyStringParser.swift)、[ProxySettings.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/SafarierCore/ProxySettings.swift)（只读引用或仅在需要时补充接口）。
- **ManagerGUI 状态与错误层**：[DisplayText.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/DisplayText.swift)、[ManagerModel.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/ManagerModel.swift)、[ManagerModel+NetworkResources.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/ManagerModel+NetworkResources.swift)、[ProfileEditorState.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/ProfileEditorState.swift)。
- **ManagerGUI 视图层**：[ProxyViews.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/ProxyViews.swift)、[SubscriptionViews.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/SubscriptionViews.swift)、[NetworkResourcesView.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/NetworkResourcesView.swift)、[ProfileEditorView.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/ProfileEditorView.swift)、[StrictSignupAuditView.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Sources/Safarier/ManagerGUI/StrictSignupAuditView.swift)。
- **本地化资源**：[en.lproj/Localizable.strings](file:///Users/zsq/Documents/persons/public_project/safarier/Resources/en.lproj/Localizable.strings)、[ru.lproj/Localizable.strings](file:///Users/zsq/Documents/persons/public_project/safarier/Resources/ru.lproj/Localizable.strings)、[tr.lproj/Localizable.strings](file:///Users/zsq/Documents/persons/public_project/safarier/Resources/tr.lproj/Localizable.strings)（严禁提交生成的 `zh-Hans.lproj`）。
- **测试层**：[ProxyStringParserTests.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Tests/SafarierCoreTests/ProxyStringParserTests.swift)、[ProxyManagementTests.swift](file:///Users/zsq/Documents/persons/public_project/safarier/Tests/SafarierAppTests/ProxyManagementTests.swift) 及相关本地化与审计测试。
- **架构与红线影响**：零新增三方依赖、零私有符号、零 `WKUserScript`、零 `SafarierObjCSupport` 改动；全部沿用 macOS 14+ 原生 SwiftUI 与公开 AppKit。

## 本次不动什么

- 不改动 WebKit / `SafarierObjCSupport` 原生桥接、浏览器窗口运行时（`RunnerMain`）、扩展中心、Userscripts 与外观配色系统。
- 不引入新数据库、ORM 或第三方 UI 框架；批量写入继续复用 `RecordRepository.mutateAll` 与现有钥匙串存储。
- 不提交自动生成的 `Resources/zh-Hans.lproj`，不改动代理底层 Fail-Closed 协议语义。

## 方案自查

方案自查
- 场景：共 13 条（S1～S13）及 2 处既有规格增补，详见 `specs/` 下 3 份增量规格与 `design.md`。
- 数量：已覆盖：S4、S5、S6、S11、S12（0 条/单条/重名多条/100+ 节点性能、4 MiB 文件上限、多关联环境滚动）。
- 内容：已覆盖：S1、S2、S3、S9、S13（密码含 `#`/多冒号、CRLF/BOM/`#` 注释、脱敏、`file://` 隔离、四语防裁切）。
- 时序：已覆盖：S5、S7、S8、S10 及迁移草稿保留（连点测速/切模式、刷新与改源并发、改源与删除并发、批导防重入）。
- 身份：已覆盖：S3、S8、S9（本机凭据隔离与禁止跨订阅篡改内联文件，`0600`/`0700` 原子写入）。
- 失败：已覆盖：S3、S5、S6、S8、S9 及悬空引用 Fail-Closed（脱敏错误、批写与钥匙串回滚、取消原子恢复）。
- 待确认：请用户确认单文件导入体积上限（推荐 `4 MiB`）及 Wave 1 四路并行 + Wave 2 合流方式。
