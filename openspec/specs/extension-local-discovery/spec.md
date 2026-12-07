# Spec Delta

## Purpose
定义 Safarier 对本机已安装的 Safari Web 扩展及 Chromium 系浏览器扩展进行按需后台浅层发现、`.app` 应用包直接导入、宿主依赖风险标注及只读隐私边界的行为契约。

## Requirements

### Requirement: Safari-Only Local Web Extension Discovery and Import
系统 SHALL 将本机扩展发现与手动导入收敛为仅支持 Safari 原生 Web 扩展（`/Applications/*.app`、`~/Applications/*.app`、系统插件登记的 Safari `.appex` 以及 Safari 扩展包目录/归档），不再扫描、提示或导入 Chrome、Edge、Arc、Brave、Vivaldi、Opera 等 Chromium 系浏览器扩展或 `.crx`/`.xpi` 归档。

#### Scenario: 发现页仅扫描本机 Safari 扩展且无外部浏览器筛选噪音（S4）
- **WHEN** 用户打开扩展中心「发现本机 Safari 扩展」分页或点击「重新扫描」
- **THEN** 系统 MUST 仅在后台异步扫描应用程序目录与系统插件登记的 Safari Web 扩展并完成版本去重；界面 MUST 不展示 Chrome / Edge / Arc / Brave / Vivaldi / Opera 来源筛选按钮、不弹出「一键扫描 Chrome / Edge」或完全磁盘访问权限引导

#### Scenario: 手动导入入口与历史非 Safari 扩展兼容处置（S4、S7）
- **WHEN** 用户点击「导入 Safari 扩展…」，或本地已有升级前遗留的非 Safari 扩展记录
- **THEN** 导入选择器与说明文案 MUST 仅面向 `.app`、`.appex`、`.zip` 及解包 Safari Web 扩展目录，不再受理 `.crx`/`.xpi` 跨浏览器扩展导入；对于升级前磁盘上可能遗留的旧扩展记录，系统 MUST 保持安全加载与卸载能力而不崩溃

### Requirement: Direct .app Bundle Extension Import
系统 SHALL 支持用户在导入扩展时直接选择 `.app` 应用包，自动定位其中包含有效 `manifest.json` 的 Safari Web 扩展资源并完成安全导入。

#### Scenario: 导入包含 Safari Web 扩展的 .app 应用包（D1）
- **WHEN** 用户在管理器、浏览窗口或 CLI 中选择一个包含 `Contents/PlugIns/*.appex/Contents/Resources/manifest.json` 的 `.app` 应用包
- **THEN** 系统 MUST 自动提取其内嵌的 Web 扩展资源，校验 `manifest_version` 为 2 或 3，并将扩展复制到 Safarier 独立存储目录完成导入

#### Scenario: 拒绝不含 Web 扩展的普通 .app 应用包（D1）
- **WHEN** 用户选择一个不包含任何有效 Web 扩展 `manifest.json` 的普通 `.app` 应用包
- **THEN** 系统 MUST 拒绝导入并返回清晰的本地化错误提示，且不在本地扩展目录或临时目录遗留任何残留文件

### Requirement: On-Demand Asynchronous Local Safari Extension Discovery
系统 SHALL 支持按需在后台异步发现本机已安装的 Safari Web 扩展，并识别扩展是否声明原生宿主消息通信依赖。

#### Scenario: 发现本机已注册与已安装的 Safari Web 扩展（D2）
- **WHEN** 用户打开「发现本机扩展」视图或点击「重新扫描」
- **THEN** 系统 MUST 在后台线程结合系统插件登记信息与应用程序目录的浅层路径发现已安装的 Safari Web 扩展，并展示其名称、版本号、Manifest 版本、来源路径与图标

#### Scenario: 识别并标注原生宿主通信依赖（D2）
- **WHEN** 已发现的 Safari Web 扩展在其 `manifest.json` 中声明了 `nativeMessaging` 权限
- **THEN** 系统 MUST 将该扩展标注为“含原生宿主依赖（部分功能受限）”，以区别于完整兼容的纯 Web 扩展

### Requirement: Zero Main-Thread Blocking and Discovery Caching
系统 MUST 将本机扩展发现严格限制为按需后台执行，不得拖慢管理器启动或环境切换性能。

#### Scenario: 启动管理器与切换环境零磁盘发现（D7）
- **WHEN** 用户启动图形管理器、刷新环境列表或在侧边栏连续切换环境
- **THEN** 系统 MUST 触发 0 次本机扩展发现扫描，主线程不执行任何外部浏览器目录遍历

#### Scenario: 内存缓存与并发重新扫描取消防乱序（D7）
- **WHEN** 用户离开并再次进入「发现本机扩展」视图，或短时间内连续多次点击「重新扫描」
- **THEN** 再次进入时 MUST 直接复用已缓存结果；每次手动重新扫描 MUST 取消先前尚未完成的扫描任务并丢弃过期结果，避免列表重复或旧结果覆盖新结果

### Requirement: One-Click Import with Deduplication Sync
系统 SHALL 支持在发现列表中一键导入扩展，并实时同步已导入状态与卸载后的状态恢复。

#### Scenario: 一键导入与防重复导入（D4）
- **WHEN** 用户在发现列表中点击某个未导入扩展的「一键导入」
- **THEN** 系统 MUST 将扩展复制到 Safarier 独立目录并刷新该条目为「已导入」状态；当用户后续全局卸载该扩展时，发现列表中对应条目 MUST 自动恢复为可导入状态
