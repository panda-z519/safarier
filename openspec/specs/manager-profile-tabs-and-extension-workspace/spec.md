# manager-profile-tabs-and-extension-workspace

## Purpose
定义 Safarier 图形管理器的核心界面布局契约：在环境详情页保持原生 macOS `Form.formStyle(.grouped)` 4 分区标签质感的同时，通过侧边栏去噪与单行 4 图标分组底栏、原生分组环境扩展页与无嵌套滚动 Userscripts 单环境精控台，以及双栏 Master-Detail Inspector 扩展中心提升多环境与扩展管理效率，严格遵循 4 套配色主题令牌与三语本地化。

## Requirements

### Requirement: Four-Tab Profile Detail Organization Preserving Drafts
管理器环境详情页 SHALL 保留原生 macOS `Form.formStyle(.grouped)` 头部与 4 个原生分段标签页（常规与网络 / 环境与伪装 / 隐私与沙盒 / 扩展 (N)）及原生底部栏，同时去除窗口顶栏重复动作、统一自定义语言与时区菜单单图标呈现，并保证 4 个标签页切换时底部栏与左侧边栏底栏保持 0pt 齐平且不丢失未保存草稿。

#### Scenario: 原生分组表单与顶栏去重
- **WHEN** 用户在侧边栏选中任意环境查看「常规与网络」「环境与伪装」「隐私与沙盒」或「扩展 (N)」标签页
- **THEN** 界面 MUST 使用原生 `Form.formStyle(.grouped)` 与原生分段控件保持系统级对齐；窗口顶部工具栏 MUST 仅保留外观切换、AI Agent 接入与「更多（检查更新 / 关于 / GitHub）」入口，不再重复显示「启动浏览器」「复制环境」图标；自定义语言与时区预设菜单 MUST 统一隐藏多余系统箭头，且 4 个标签页底部栏高度与左侧底栏 0pt 对齐

#### Scenario: 跨标签草稿保留与多行备注保存
- **WHEN** 用户修改环境名称、出站、启动页签或多行备注后在 4 个标签页间切换，或清空名称尝试保存
- **THEN** 系统 MUST 完整保留所有未保存草稿与多行换行内容，底部还原/保存栏准确反映脏状态与校验报错并在名称为空时禁用「保存」

### Requirement: Dedicated Extension Workspace Symmetric with Network Resources
管理器 SHALL 在侧边栏底部以单行 4 图标分组停靠栏提供独立「扩展中心」入口（与「代理与订阅」并排），并在「已安装」分页采用宽屏（`>= 800pt`）双栏 Master-Detail Inspector 布局（窄屏平滑折叠）承载扩展筛选、全局启用、兼容性体检、权限摘要、无嵌套滚动的 Userscripts 面板、按环境分组批量编排与安全卸载。

#### Scenario: 侧栏底部单行 4 图标分组停靠栏
- **WHEN** 用户查看侧边栏底部停靠栏，并在「环境详情」「代理与订阅」与「扩展中心」间切换
- **THEN** 底栏 MUST 以单行 4 等分轻量图标布局呈现，中间以淡竖线分隔左组「新建环境 / 新建分组」与右组「代理与订阅 / 扩展中心」，并与右侧底栏 0pt 对齐；悬停任意图标显示中文提示，激活工作台时对应图标格高对比高亮，扩展中心角标在 0 个扩展时隐藏、超过 99 个时显示 `99+`，有可升级扩展时以告警语义色提示

#### Scenario: 扩展中心双栏 Master-Detail Inspector 与多语言自适应
- **WHEN** 用户在「扩展中心」的「已安装」分页查看扩展列表并点选不同扩展（或从环境详情页点击「详情」跳转）
- **THEN** 宽屏（`>= 800pt`）下左栏 MUST 仅展示 2 层精简信息与右侧「全局」开关，右栏常驻展示完整简介、原地升级横幅、兼容性体检与权限胶囊、无嵌套滚动的 Userscripts 全局开关与按分组环境矩阵，切换扩展时自动重置右栏滚动位置并取消过期异步读取任务；窄屏下平滑切换为上下布局；右栏按钮组与长徽章 MUST 通过 `ViewThatFits` 自适应换行，在中文/英文/俄文及窄宽下均无裁切

#### Scenario: 零扩展、无匹配与卸载回退
- **WHEN** 扩展库为空、筛选无匹配结果或卸载当前选中的扩展
- **THEN** 零扩展与筛选无结果时 MUST 展示带明确恢复动作的空态；卸载当前选中扩展后 MUST 自动回退选中剩余列表中的有效项或清空选中，不残留悬空 ID

### Requirement: Sidebar Noise Reduction with Exceptional State Emphasis
侧边栏环境列表 SHALL 去除高频默认的「持久」蓝色胶囊噪音，仅突出显示非默认与需要关注的状态（临时环境、运行中绿点与生效扩展微角标）。

#### Scenario: 侧边栏环境行去噪与超长名称防溢出
- **WHEN** 侧边栏展示包含多个分组、超长环境名以及混合「持久/临时」「运行中/未运行」状态的列表
- **THEN** 持久环境行 MUST 不再渲染重复蓝色「持久」胶囊，仅对「临时」环境展示琥珀色微标、对运行中环境在头像右下角展示运行绿点，并在行尾以克制微数字展示生效扩展数；超长环境名与代理名 MUST 单行省略号截断

### Requirement: Profile Extensions Native Sections and Nested-Scroll-Free Userscripts Panel
环境详情页「扩展 (N)」标签 SHALL 沿用原生 `Form` `Section` 分组风格，提供精炼顶部摘要、防误删的「详情」直达跳转，以及无双层滚动嵌套的 Userscripts 单环境脚本隔离单列面板。

#### Scenario: 环境扩展原生分组与安全防误删
- **WHEN** 用户在环境详情页打开「扩展 (N)」查看已安装扩展，并关闭某条全局扩展的开关
- **THEN** 顶部摘要 MUST 展示当前环境生效扩展数（仅在当前环境已启用 Userscripts 且脚本状态已加载时附带脚本策略与生效数）；关闭全局扩展后行内立即出现「恢复全局」按钮；行尾仅保留高频开关与直达扩展中心的「详情」按钮，卸载统一收敛至右键菜单与扩展中心 Inspector

#### Scenario: Userscripts 策略胶囊与无双层滚动单列脚本清单
- **WHEN** 当前环境已启用 Userscripts，用户在内嵌面板切换「继承全局 / 精选白名单」、搜索脚本、切换「仅看已启用」或批量「全选 / 清空」
- **THEN** 面板 MUST 展示可折叠的策略胶囊摘要条与随原生 `Form` 自然滚动的单列脚本清单（无内嵌 `ScrollView` 与 `LazyVStack` 行高失步），支持 `ViewThatFits` 工具条折行防裁切，并在目录为空或无匹配时提供「打开目录 / 重置筛选」快捷按钮

### Requirement: Native Visual Fidelity, Four-Theme Consistency, and Localization
本次 UI 精修 MUST 严格消费 `ManagerAppearance.swift` 既有 4 套配色主题语义令牌（跟随系统 / 苹果蓝 / 极客暗黑 / 暖纸工坊）与 macOS 原生 SF Symbols 矢量图标，禁止硬编码野色与 Emoji 图标，并同步维护中/英/俄三语本地化全覆盖。

#### Scenario: 四套配色主题与三语本地化校验
- **WHEN** 用户在 4 套配色主题间实时切换，或以简体中文 / English / Русский 启动应用
- **THEN** 侧栏四图标停靠栏、扩展中心双栏 Inspector、状态语义色（绿/琥珀/红）与文本对比度 MUST 保持清晰可读，且 `LocalizationCoverageTests` 与 `plutil -lint` 100% 通过
