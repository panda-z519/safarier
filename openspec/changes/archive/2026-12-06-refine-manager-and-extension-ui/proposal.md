# Proposal

## Why

Safarier 已完成 Chrome 扩展通用兼容性增强与 Userscripts 单环境白名单隔离，但图形管理器在真实使用中仍有三处明显痛点：左侧边栏充斥重复的蓝色「持久」标签且底部四个入口比例失衡；环境「扩展」标签内嵌固定高度滚动框造成滚轮打架，且高频开关紧贴删除图标容易误触；独立扩展中心采用单列卡片折展，徽章拥挤且展开跳动明显。同时经过 macOS 实机对比验证，环境详情页的表单控件必须保持 100% 原生 macOS `Form.formStyle(.grouped)` 风格以保证系统级对齐与质感。

## What Changes

- **保持环境详情页纯原生 macOS 表单并精简顶栏**：保留 `ProfileDetailView` 与 `ProfileEditorView` 原生 `Form.formStyle(.grouped)`、原生分段 4 标签导航（常规与网络 / 环境与伪装 / 隐私与沙盒 / 扩展 (N)）与原生底栏；移除顶部工具栏与详情头部重复的「启动浏览器 / 复制环境」图标，收口为外观切换、AI Agent 接入与「更多」菜单；修正自定义语言/时区菜单双箭头重叠，并保证 4 个标签页与左侧底栏全程 0pt 齐平。
- **侧边栏去噪与单行 4 图标分组底栏**：环境列表去掉重复渲染的默认「持久」蓝色胶囊（仅高亮非默认的「临时」标签、运行态绿点与右侧微弱生效扩展数）；底部 4 项入口（新建环境、新建分组、代理与订阅、扩展中心）收敛为单行无厚边框的 4 等分图标栏，以淡竖线区分「创建组」与「工作台组」，与右侧原生底栏 0pt 齐平并支持角标与可升级告警提示。
- **环境详情「扩展 (N)」页原生融合与无双层滚动 Userscripts 面板**：沿用原生 `Form` `Section` 分组风格；顶部摘要按需展示当前环境生效扩展与已启用 Userscripts 的策略计数；移除高频开关旁的红垃圾桶防误删，改为「详情」按钮直达扩展中心对应扩展（卸载保留在右键菜单与扩展中心右栏）；Userscripts 单环境隔离区升级为可折叠策略胶囊（「继承全局 / 精选白名单」一键切 + 生效计数）+ 无嵌套滚动的单列脚本清单（支持「仅看已启用」筛选与空目录直达按钮）。
- **扩展中心升级为双栏 Master-Detail Inspector**：扩展工作台「已安装」分页采用宽屏（`>= 800pt`）左栏 2 层精简卡片（消除多徽章撞车）+ 右栏常驻详情检查器（完整简介、原地升级横幅、兼容性体检与缺失能力标签、权限胶囊、Userscripts 目录与无嵌套滚动全局开关、按分组环境生效矩阵及 Finder 显示 / 覆盖修复 / 卸载动作），窄屏自动折叠为上下布局；支持从环境详情页深链选中并在卸载后安全回退；所有按钮组与徽章采用 `ViewThatFits` 防止窄栏及英/俄文裁切。
- **4 套主题令牌与三语本地化同步**：严格复用 `ManagerAppearance.swift` 既有 4 套语义色板（跟随系统 / 苹果蓝 / 极客暗黑 / 暖纸工坊），零硬编码野色、零 Emoji，同步更新中/英/俄本地化文案。

## Capabilities

### New Capabilities
<!-- 本次变更聚焦于既有管理器详情页与扩展工作台布局契约的升级，无需新增重叠能力域 -->

### Modified Capabilities
- `manager-profile-tabs-and-extension-workspace`: 保留环境详情页原生 `Form.formStyle(.grouped)` 与顶栏去重，新增侧边栏去噪与 4 图标分组底栏、原生分组环境扩展页与无嵌套滚动 Userscripts 单环境面板、以及扩展工作台双栏 Master-Detail Inspector 布局契约。

## Impact

- **受影响源码**：图形管理器表现层 `Sources/Safarier/ManagerGUI/`（`SafarierAppView.swift`、`ManagerSidebarView.swift`、`ProfileGroupViews.swift`、`ProfileEditorView.swift`、`ExtensionManagerViews.swift`、`ProfileUserscriptsSection.swift`、`ExtensionsWorkspaceView.swift`、`InstalledExtensionDetailDrawer.swift`、`UserscriptsExtensionAccessory.swift`、`ManagerModel.swift`、`ManagerModel+Extensions.swift`、`ManagerAppearance.swift`）及多语言文件 `Resources/{en,ru}.lproj/Localizable.strings`。
- **验证与验收**：全量 `swift test`（含 `LocalizationCoverageTests` 与 `ManagerExtensionWorkspaceTests`）、`plutil -lint` 以及 `scripts/dev.sh` macOS 实机视觉确认。
