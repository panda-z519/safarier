# Spec Delta

## Purpose
定义 Safarier 扩展的“全局默认启用”与“单环境单独启用/单环境单独禁用全局”作用域状态机，确保工作区持久化向后兼容以及管理器、浏览窗口热开关与命令行三端语义完全一致。

## ADDED Requirements

### Requirement: Global Extension Scope with Per-Profile Disable Override
系统 SHALL 支持将任意已安装扩展设为“全局扩展”（默认对所有环境生效），同时允许任意单个环境单独禁用该全局扩展而不影响其它环境。

#### Scenario: 全局扩展默认对所有环境生效（D9）
- **WHEN** 用户将某已安装扩展开启「全局启用」
- **THEN** 所有未将其加入单独禁用列表的环境（含新建环境）在启动或热加载时 MUST 自动启用该扩展

#### Scenario: 单环境单独禁用全局扩展与恢复继承（D9）
- **WHEN** 某扩展处于「全局启用」状态，且用户在环境 A 的详情页或浏览窗口热管理面板中关闭该扩展
- **THEN** 系统 MUST 仅在环境 A 将该扩展标记为“已在本环境单独禁用全局”并使其在环境 A 停用，环境 B 仍保持启用；用户点击「恢复全局」或重新打开开关时，环境 A MUST 恢复继承全局启用

#### Scenario: 关闭全局启用时清理孤立的禁用覆盖记录（D10）
- **WHEN** 用户将某扩展的「全局启用」从开启切换为关闭
- **THEN** 系统 MUST 清除该扩展关联的所有单环境禁用覆盖记录，退回仅按单环境启用列表生效，防止残留无效状态

### Requirement: Per-Profile Standalone Extension Scope
系统 SHALL 保持非全局扩展按单环境独立启用与停用的能力，确保环境间互不串号。

#### Scenario: 单环境单独启用与停用（D9）
- **WHEN** 某扩展未开启「全局启用」，用户在环境 A 启用该扩展
- **THEN** 该扩展 MUST 仅在环境 A 生效，环境 B 保持未启用状态

### Requirement: Backward-Compatible Persistence and Profile Cleanup
系统 MUST 兼容既有 `extensions.json` 数据文件，并在删除环境时同步清理该环境在扩展启用集与全局禁用覆盖集中的所有引用。

#### Scenario: 读取不含全局字段的旧版扩展元数据（D10）
- **WHEN** 系统加载升级前生成的旧版 `extensions.json`（缺少全局开关与禁用覆盖字段）
- **THEN** 系统 MUST 正常解码全部已有扩展记录，默认其全局开关为关闭、禁用覆盖集合为空，且完整保留既有单环境启用状态

#### Scenario: 删除环境同步清理双集合引用（D10）
- **WHEN** 用户删除某个环境并清理其运行产物
- **THEN** 系统 MUST 同时将该环境标识从所有扩展的单环境启用集合与全局禁用覆盖集合中移除

### Requirement: Cross-Entry Scope Consistency Across GUI, Browser Sheet, and CLI
系统 SHALL 在管理器图形界面、浏览窗口扩展管理面板与命令行中对全局/单环境作用域保持一致的行为语义。

#### Scenario: 命令行支持全局作用域开关与状态展示（D9）
- **WHEN** 用户执行带 `--global` 参数的 `ext enable` / `ext disable` 命令或执行 `ext list`
- **THEN** 命令行 MUST 正确切换扩展的全局状态并在列表中清晰标示扩展的全局/单环境生效状态（含被单独禁用的覆盖状态）
