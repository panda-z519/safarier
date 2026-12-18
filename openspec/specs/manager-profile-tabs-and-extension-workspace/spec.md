# manager-profile-tabs-and-extension-workspace

## Purpose
定义 Safarier 图形管理器的核心界面布局契约：在环境详情页保持原生 macOS `Form.formStyle(.grouped)` 4 分区标签质感的同时，通过侧边栏去噪与单行 4 图标分组底栏、原生分组环境扩展页与无嵌套滚动 Userscripts 单环境精控台，以及双栏 Master-Detail Inspector 扩展中心提升多环境与扩展管理效率，严格遵循 4 套配色主题令牌与三语本地化。

## Requirements

### Requirement: Single-Page Native Profile Detail Preserving Drafts
管理器环境详情页 SHALL 采用上游原生 macOS 单页 `Form.formStyle(.grouped)` 纵向分组表单（头部 → 所属分组 → 网络 → 区域与语言 → 机型模拟 → 隐私与指纹保护 → 沙盒 → 启动页签 → Safari 扩展 → 其他），移除分段标签页切换，同时保留顶栏去重、自定义语言与时区菜单单图标呈现以及底部栏与左侧边栏底栏 0pt 齐平；当外部即时操作（包括分组变更、代理删除迁移或订阅删除迁移）更新当前环境的持久化引用字段时，系统 MUST 保留用户未保存的其他表单草稿并同步出站基准，且在环境保存前 MUST 严格 Fail-Closed 校验目标 `proxyID` 与 `subscriptionID` 仍然存在，绝不落盘悬空引用。

#### Scenario: 单页原生分组表单免切换与底栏齐平（S1）
- **WHEN** 用户在侧边栏选中任意环境查看详情页
- **THEN** 界面 MUST 在单一原生 `Form.formStyle(.grouped)` 滚动流内依次展示头部、所属分组、网络、区域与语言、机型模拟、隐私与指纹保护、沙盒、启动页签、Safari 扩展与其他信息，不再显示 4 分段标签切换栏；窗口顶部工具栏 MUST 仅保留外观设置、AI Agent 接入与「更多」入口；底部还原/保存栏 MUST 与左侧边栏底栏保持 0pt 齐平

#### Scenario: 草稿保留、联动校验与即时生效项互不打断（S2、S3）
- **WHEN** 用户在单页内修改名称、出站（含直连切代理自动联动关闭 WebRTC）、区域/时区、机型、隐私、启动页签或备注，并同时调整「所属分组」或开关「Safari 扩展 / Userscripts 脚本」
- **THEN** 草稿类字段 MUST 保留未保存状态、在名称为空或自定义区域缺失时拦截保存并禁用「启动浏览器」与「复制环境」；即时生效项（所属分组、Safari 扩展开关、Userscripts 脚本启停）MUST 立即生效并同步侧边栏计数，且绝不清空或覆盖未保存的表单草稿

#### Scenario: 存在未保存草稿时外部迁移代理或订阅引用
- **WHEN** 用户正在编辑某环境的名称或备注（尚未保存），期间在代理与订阅工作台删除了该环境原绑定的代理或订阅并选择迁移到新出站
- **THEN** 环境编辑器 MUST 保留用户未保存的草稿字段，同时将对应出站基准同步至迁移后的有效目标，不弹出误报冲突也不清空未保存输入

#### Scenario: 保存环境时目标代理或订阅已被删除
- **WHEN** 用户环境草稿仍指向已被外部删除的 `proxyID` 或 `subscriptionID` 并点击保存
- **THEN** 系统 MUST 在落盘前以 Fail-Closed 拦截并提示所选代理或订阅已不存在，绝不写入悬空引用

### Requirement: Dedicated Extension Workspace Symmetric with Network Resources
管理器 SHALL 在侧边栏底部以单行 4 图标分组停靠栏提供独立「Safari 扩展中心」入口（与「代理与订阅」并排），并在「已安装」分页采用宽屏（`>= 800pt`）双栏 Master-Detail Inspector 布局（窄屏平滑折叠）承载 Safari 原生扩展筛选、全局启用、权限摘要、无嵌套滚动的 Userscripts 三层全局策略面板、按环境分组批量编排、原地升级与安全卸载，不再展示 Chromium 兼容体检或受限告警。

#### Scenario: 侧栏底部单行 4 图标分组停靠栏
- **WHEN** 用户查看侧边栏底部停靠栏，并在「环境详情」「代理与订阅」与「Safari 扩展中心」间切换
- **THEN** 底栏 MUST 以单行 4 等分轻量图标布局呈现，中间以淡竖线分隔左组「新建环境 / 新建分组」与右组「代理与订阅 / 扩展中心」，并与右侧底栏 0pt 对齐；悬停任意图标显示中文提示，激活工作台时对应图标格高对比高亮，扩展中心角标在 0 个扩展时隐藏、超过 99 个时显示 `99+`，有可升级 Safari 扩展时以告警语义色提示

#### Scenario: 扩展中心双栏 Master-Detail Inspector 与多语言自适应
- **WHEN** 用户在扩展中心的「已安装」分页查看 Safari 扩展列表并点选不同扩展（或从环境详情页点击「详情」跳转，对应场景 S5）
- **THEN** 宽屏（`>= 800pt`）下左栏 MUST 仅展示 2 层精简信息与右侧「全局」开关，右栏常驻展示完整简介、原地升级横幅、权限胶囊、Userscripts 全局脚本策略与按环境开关矩阵；界面 MUST 不出现 Chrome / Edge 专属 API 兼容性体检或「部分受限/核心受限」告警；窄屏下平滑折为上下布局，三语文本均无裁切

#### Scenario: 零扩展、无匹配与卸载回退
- **WHEN** 扩展库为空、筛选无匹配结果或卸载当前选中的扩展（对应场景 S7）
- **THEN** 零扩展与筛选无结果时 MUST 展示面向 Safari 扩展的明确空态引导；卸载当前选中扩展后 MUST 自动回退选中剩余列表中的有效项或清空选中，不残留悬空 ID

### Requirement: Sidebar Noise Reduction with Exceptional State Emphasis
侧边栏环境列表 SHALL 去除高频默认的「持久」蓝色胶囊噪音，仅突出显示非默认与需要关注的状态（临时环境、运行中绿点与生效扩展微角标）。

#### Scenario: 侧边栏环境行去噪与超长名称防溢出
- **WHEN** 侧边栏展示包含多个分组、超长环境名以及混合「持久/临时」「运行中/未运行」状态的列表
- **THEN** 持久环境行 MUST 不再渲染重复蓝色「持久」胶囊，仅对「临时」环境展示琥珀色微标、对运行中环境在头像右下角展示运行绿点，并在行尾以克制微数字展示生效扩展数；超长环境名与代理名 MUST 单行省略号截断

### Requirement: Profile Extensions Native Sections and Nested-Scroll-Free Userscripts Panel
环境详情页单页流内的「Safari 扩展」分区 SHALL 沿用原生 `Form` `Section` 分组风格，提供精炼顶部摘要与「发现本机 Safari 扩展 / 管理全部」快捷入口、防误删的「详情」直达跳转，以及无双层滚动嵌套的 Userscripts 单环境三层脚本精控台。

#### Scenario: 环境扩展原生分组与安全防误删
- **WHEN** 用户在环境详情页查看「Safari 扩展」分区，并关闭某条全局扩展的开关（对应场景 S3、S5）
- **THEN** 分区标题 MUST 展示当前环境生效扩展数并标明立即生效；关闭全局扩展后行内立即出现「恢复全局」按钮；行尾仅保留高频开关与直达扩展中心的「详情」按钮，卸载收纳于右键菜单与扩展中心 Inspector，且不显示 Chrome 兼容性徽章

#### Scenario: Userscripts 策略胶囊与无双层滚动单列脚本清单
- **WHEN** 当前环境已启用 Userscripts，用户在单页流内嵌面板切换「继承全局/原生」与「精选白名单」或逐条调整脚本开关（对应场景 S9）
- **THEN** 面板 MUST 随外层原生 `Form` 自然滚动（无内嵌 `ScrollView` 或 `LazyVStack`），清晰标注每条脚本的生效来源（跟随原生 Safari / 全局默认 / 本环境覆写 / 白名单），单环境覆写后提供「恢复继承」快捷操作，并在运行中窗口实时热生效

### Requirement: Classic Three-Mode System Appearance and Localization
管理器外观设置 SHALL 收敛为 macOS 经典三档模式（跟随系统 / 浅色 / 深色），由原生系统外观机制驱动浅色与深色语义色板，移除自定义彩色皮肤，并保持中/英/俄三语本地化全覆盖。

#### Scenario: 经典三档外观切换与旧配置平滑迁移（S6）
- **WHEN** 用户在顶栏外观浮层切换「跟随系统」「浅色」「深色」，或从曾保存旧彩色主题（苹果蓝 / 极客暗黑 / 暖纸工坊）的历史配置升级启动
- **THEN** 界面 MUST 仅提供经典三档外观选项并实时应用原生系统明暗对比度；旧彩色主题配置 MUST 自动平滑回退为对应的浅色/深色/跟随系统模式且不崩溃，中/英/俄三语本地化校验 MUST 100% 通过
