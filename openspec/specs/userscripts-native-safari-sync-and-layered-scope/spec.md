# userscripts-native-safari-sync-and-layered-scope Specification

## Purpose
定义 Userscripts 油猴扩展的三层脚本启停状态机（跟随原生 Safari 基准状态、Safarier 全局默认三态策略、单环境继承覆写与精选白名单隔离），以及 macOS 沙盒授权降级与跨进程实时热生效行为契约。

## Requirements

### Requirement: Native Safari Userscripts State Observation with Sandbox-Safe Fallback
系统 SHALL 支持只读检测原生 Safari `Userscripts` 的单脚本启停状态作为「跟随原生 Safari」策略的基准输入，并在受 macOS 沙盒/隐私保护无法直接读取时提供合规的用户显式授权入口与安全降级，严禁绕过系统权限检查。

#### Scenario: 成功同步原生 Safari 单脚本启停状态（S8）
- **WHEN** 原生 Safari Userscripts 的状态配置可读（通过脚本目录同级清单或用户已授权的原生容器目录）
- **THEN** 系统 MUST 在后台只读解析原生已禁用脚本集合并缓存，在扩展中心 Userscripts 面板展示同步摘要（已启用/已禁用数）及每条脚本的原生 Safari 状态，并支持手动「刷新同步」

#### Scenario: 沙盒未授权或未安装原版应用时安全降级（S10）
- **WHEN** 本机未安装原版 `Userscripts.app`，或原版容器目录受 macOS 沙盒保护拒绝读取
- **THEN** 系统 MUST 不抛错阻断脚本运行；受保护时在面板顶部展示清晰的未授权提示与「授权读取原生状态…」按钮（调用系统标准目录选择面板一次性授权并持久化），未授权前对「跟随原生 Safari」策略的脚本按默认启用安全降级

### Requirement: Three-State Global Default Policy per Userscript
系统 SHALL 在扩展中心的 Userscripts 全局面板中，为每条已加载脚本提供三态全局默认策略：`跟随原生 Safari`（默认）、`全局默认启用` 与 `全局默认禁用`，且向后兼容既有 `userscripts-host.json` 持久化格式。

#### Scenario: 逐脚本切换全局三态策略并实时联动（S8）
- **WHEN** 用户在扩展中心 Userscripts 面板将某脚本切换为「跟随原生 Safari」「全局默认启用」或「全局默认禁用」
- **THEN** 系统 MUST 串行原子落盘该策略，立即刷新全局生效结果，并使所有处于「继承全局/原生」模式且未对该脚本单独覆写的环境实时联动生效

#### Scenario: 旧版配置向后兼容迁移与脚本重命名清理（S10）
- **WHEN** 系统加载旧版 `userscripts-host.json`（仅含 `disabledFilenames`），或用户在目录中重命名/删除某脚本文件
- **THEN** 旧版 `disabledFilenames` 中的脚本 MUST 自动映射为「全局默认禁用」，其余脚本默认采用「跟随原生 Safari」且保留全部既有单环境配置；脚本重命名或删除时 MUST 同步更新三层配置中的文件名引用

### Requirement: Per-Profile Userscripts Override and Allowlist Isolation
系统 SHALL 支持单个浏览器环境按「继承全局/原生（支持单脚本覆写与恢复继承）」或「精选白名单（仅运行勾选脚本）」控制多条脚本的启停，且三层计算结果在管理器与所有运行中浏览窗口实时热生效。

#### Scenario: 继承模式单环境覆写与恢复继承（S9）
- **WHEN** 某环境处于「继承全局/原生」模式，用户关闭一条全局/原生启用的脚本或开启一条全局/原生禁用的脚本
- **THEN** 系统 MUST 仅在该环境记录覆写状态、在界面标示「本环境单独启用/禁用」并显示「恢复继承」按钮；点击「恢复继承」或切回与全局基准一致时 MUST 清除冗余覆写记录，杜绝幽灵状态残留

#### Scenario: 精选白名单完全隔离与多窗口热生效（S9）
- **WHEN** 某环境切换为「精选白名单」模式并仅勾选部分脚本，随后原生 Safari 或全局策略新增或启用了其他脚本
- **THEN** 该环境 MUST 严格只向网页注入白名单中勾选的脚本，不受原生 Safari 或全局策略变更污染；所有脚本启停修改 MUST 通过跨进程通知在已打开的对应浏览窗口中实时热生效，互不串号
