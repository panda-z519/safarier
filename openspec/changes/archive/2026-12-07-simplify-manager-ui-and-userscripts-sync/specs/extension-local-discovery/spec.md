# Spec Delta

## ADDED Requirements

### Requirement: Safari-Only Local Web Extension Discovery and Import
系统 SHALL 将本机扩展发现与手动导入收敛为仅支持 Safari 原生 Web 扩展（`/Applications/*.app`、`~/Applications/*.app`、系统插件登记的 Safari `.appex` 以及 Safari 扩展包目录/归档），不再扫描、提示或导入 Chrome、Edge、Arc、Brave、Vivaldi、Opera 等 Chromium 系浏览器扩展或 `.crx`/`.xpi` 归档。

#### Scenario: 发现页仅扫描本机 Safari 扩展且无外部浏览器筛选噪音（S4）
- **WHEN** 用户打开扩展中心「发现本机 Safari 扩展」分页或点击「重新扫描」
- **THEN** 系统 MUST 仅在后台异步扫描应用程序目录与系统插件登记的 Safari Web 扩展并完成版本去重；界面 MUST 不展示 Chrome / Edge / Arc / Brave / Vivaldi / Opera 来源筛选按钮、不弹出「一键扫描 Chrome / Edge」或完全磁盘访问权限引导

#### Scenario: 手动导入入口与历史非 Safari 扩展兼容处置（S4、S7）
- **WHEN** 用户点击「导入 Safari 扩展…」，或本地已有升级前遗留的非 Safari 扩展记录
- **THEN** 导入选择器与说明文案 MUST 仅面向 `.app`、`.appex`、`.zip` 及解包 Safari Web 扩展目录，不再受理 `.crx`/`.xpi` 跨浏览器扩展导入；对于升级前磁盘上可能遗留的旧扩展记录，系统 MUST 保持安全加载与卸载能力而不崩溃

## REMOVED Requirements

### Requirement: On-Demand Shallow Chromium Extension Discovery
**Reason**: 扩展体系收敛为仅支持 Safari 原生 Web 扩展，不再处理 Chrome、Edge 等 Chromium 系浏览器扩展及其 TCC 磁盘权限授权链路。
**Migration**: 全部本机发现逻辑由 `Safari-Only Local Web Extension Discovery and Import` 承接。
