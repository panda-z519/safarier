# Design

## Context

本次精修聚焦于 `Sources/Safarier/ManagerGUI/` 中真正影响效率与清晰度的三块区域（侧边栏、环境「扩展」页、扩展中心），同时在 macOS 实机验证后明确了桌面原生质感边界：环境详情页的表单配置（「常规与网络」「环境与伪装」「隐私与沙盒」「启动页签」）必须保留苹果原生 `Form.formStyle(.grouped)`，避免手搓网页风控件与系统原生窗口产生视觉割裂。

## Goals / Non-Goals

**Goals:**
- 环境详情页维持 100% 原生 macOS `Form.formStyle(.grouped)`、原生分段导航与原生底栏，并移除顶部工具栏重复按钮、消除自定义语言/时区菜单双箭头，保证 4 个标签页与左侧底栏 0pt 齐平。
- 侧边栏去掉重复的默认「持久」蓝色胶囊，底栏升级为单行 4 图标分组停靠栏（新建环境 / 新建分组 ｜ 代理订阅 / 扩展中心角标）。
- 环境「扩展」页保留原生 `Form` `Section` 分组风格，用「详情」直达跳转取代行尾红垃圾桶，消除 Userscripts 嵌套 `ScrollView` 与 `LazyVStack` 行高失步。
- 扩展中心「已安装」分页升级为宽屏（`>= 800pt`）响应式双栏 Master-Detail Inspector（左栏约 46%、最大 440pt，右栏常驻检查器），窄屏自动上下堆叠；按钮与长徽章统一用 `ViewThatFits` 防止英/俄文与窄栏裁切。
- 100% 消费 `ManagerAppearancePalette` 语义令牌，零硬编码野色、零 Emoji，全量单文件控制在 1,000 行以内。

**Non-Goals:**
- 不改动 `SafarierCore`、`SafarierNetwork`、`SafarierWebKit`、浏览器 Runner 或 CLI 的接口契约。
- 不替换环境详情页的原生 `Form.formStyle(.grouped)` 为自绘表单控件。

## Decisions

### Decision 1：环境详情页保持原生 `Form.formStyle(.grouped)` 与底栏 0pt 对齐
- **选择**：保留 `ProfileDetailView`、`ProfileEditorView`、`StartupTabsSection` 的原生分组表单布局；在 `ProfileEditorView` 移除顶栏重复的启动/复制按钮，为自定义语言与时区菜单统一添加 `.menuIndicator(.hidden)` 消除双箭头；在「扩展」无改动标签页的底栏放置隐藏的 `Button("保存")` 高度占位，与 `ManagerSidebar.footerBar` 同步保持 0pt 齐平。
- **替代方案**：自绘吸顶头、下划线导航与网页风下拉框 → 经 macOS 实机对比，手搓控件与原生系统窗口、原生开关和菜单字体格格不入，已否决并彻底回退。

### Decision 2：侧边栏去噪与单行 4 图标分组停靠栏
- **选择**：`ProfileRow` 仅对非默认的「临时」环境渲染琥珀微标、运行中环境展示头像绿点、行尾展示克制的生效扩展数轻胶囊；`ManagerSidebar.footerBar` 采用单行 4 图标分组（左：新建环境 `plus` / 新建分组 `folder.badge.plus` `|` 右：网络 `network` / 扩展中心 `puzzlepiece.extension`），扩展中心角标复用 `palette.selectedPill*` 语义色并在有可升级扩展时以告警色高亮。

### Decision 3：环境「扩展」页原生融合 + 无嵌套滚动 Userscripts 单列清单
- **选择**：`ProfileExtensionsSection` 使用原生 `Section` 分组；顶部摘要仅在当前环境已启用 Userscripts 且状态已加载完成后显示脚本策略与生效数；行尾移除红垃圾桶改为「详情」跳转（`model.openExtensionsWorkspace(tab: .installed, selecting: record.id)`），卸载保留在右键菜单和扩展中心右栏；`ProfileUserscriptsSection` 使用普通 `VStack` 单列清单（避免在 `Form(.grouped)` 单行内嵌 `ScrollView` 或 `LazyVStack`），提供可折叠策略胶囊、「仅看已启用」筛选与 `ViewThatFits` 工具条。

### Decision 4：扩展中心双栏 Master-Detail Inspector 与去嵌套滚动
- **选择**：`ExtensionsWorkspaceView` 宽屏（`>= 800pt`）左栏宽度 `min(max(340, width * 0.46), 440)` 展示 2 层精简卡片，右栏常驻 `InstalledExtensionDetailDrawer` 并以 `.id(record.id)` 在切换扩展时自动重置滚动位置与瞬时态；`UserscriptsExtensionAccessoryView` 去掉内层固定高度 `ScrollView`，随右栏外层 `ScrollView` 自然滚动；右栏操作按钮与长徽章统一使用 `ViewThatFits(in: .horizontal)` 自适应回退两行。
