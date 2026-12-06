# Tasks

## 1. 视觉语义令牌与顶栏/原生表单收口

- [x] 1.1 在 `Sources/Safarier/ManagerGUI/ManagerAppearance.swift` 中为 4 套主题补齐 `canvasBackground`、`accentSoftBackground` 与 `floatingShadowColor` 语义令牌，确保零硬编码野色
- [x] 1.2 保持 `ProfileDetailView.swift`、`ProfileEditorView.swift`、`StartupTabsSection.swift` 纯原生 `Form.formStyle(.grouped)` 风格；移除顶栏重复的「启动浏览器 / 复制环境」图标，统一自定义语言/时区菜单 `.menuIndicator(.hidden)`，并在「扩展」无改动标签页底栏补齐隐藏占位按钮保持 0pt 齐平

## 2. 侧边栏去噪与单行 4 图标分组停靠栏

- [x] 2.1 优化 `Sources/Safarier/ManagerGUI/ManagerSidebarView.swift` 与 `ProfileGroupViews.swift`：移除持久环境重复渲染的蓝色「持久」胶囊，保留「临时」琥珀微标、运行中绿点与右侧生效扩展数轻胶囊
- [x] 2.2 重构 `ManagerSidebar.footerBar` 为单行 4 图标分组停靠栏（新建环境 / 新建分组 ｜ 代理订阅 / 扩展中心角标与可升级告警高亮），与右侧原生底栏 0pt 对齐并补齐 `.help` 与无障碍标签

## 3. 环境扩展原生分组与无嵌套滚动 Userscripts 面板

- [x] 3.1 优化 `Sources/Safarier/ManagerGUI/ExtensionManagerViews.swift`：沿用原生 `Form` `Section` 分组，顶部摘要仅在当前环境启用 Userscripts 且状态已加载时展示脚本策略与计数；行尾移除红垃圾桶改为「详情」直达扩展中心，卸载收进右键菜单与扩展中心右栏
- [x] 3.2 优化 `Sources/Safarier/ManagerGUI/ProfileUserscriptsSection.swift`：移除内嵌 `ScrollView` 与 `LazyVStack`，改为可折叠策略胶囊 + 单列脚本清单 + 「仅看已启用」筛选 + `ViewThatFits` 自适应工具条 + 空目录「打开目录」入口

## 4. 扩展中心双栏 Master-Detail Inspector

- [x] 4.1 在 `Sources/Safarier/ManagerGUI/ManagerModel.swift` / `ManagerModel+Extensions.swift` 支持 `openExtensionsWorkspace(tab:selecting:)` 深链选中、卸载回退与批量升级防重入
- [x] 4.2 重构 `Sources/Safarier/ManagerGUI/ExtensionsWorkspaceView.swift`、`InstalledExtensionDetailDrawer.swift` 与 `UserscriptsExtensionAccessory.swift`：宽屏（`>= 800pt`）双栏 Inspector（左栏 2 层精简卡 + 右栏常驻体检/权限/无嵌套滚动 Userscripts/分组批量矩阵），切换扩展通过 `.id(record.id)` 重置滚位与瞬时态，按钮与长徽章使用 `ViewThatFits` 防窄栏及多语言裁切

## 5. 本地化、独立审查、全量测试与实机验证

- [x] 5.1 同步中/英/俄三语本地化（`Resources/{en,ru}.lproj/Localizable.strings`），`plutil -lint` 与 `LocalizationCoverageTests` 100% 通过
- [x] 5.2 完成独立只读差量审查并修复全部 P1/P2 缺陷；确认全量测试通过、零编译警告、零明文私有符号、零新增网页 JS 注入
- [x] 5.3 通过 `./scripts/dev.sh` 实机启动并经用户确认，同步主规格并归档本变更
