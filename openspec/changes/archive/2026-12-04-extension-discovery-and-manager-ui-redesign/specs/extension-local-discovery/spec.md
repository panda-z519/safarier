# Spec Delta

## Purpose
定义 Safarier 对本机已安装的 Safari Web 扩展及 Chromium 系浏览器扩展进行按需后台浅层发现、`.app` 应用包直接导入、宿主依赖风险标注及只读隐私边界的行为契约。

## ADDED Requirements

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

### Requirement: On-Demand Shallow Chromium Extension Discovery
系统 SHALL 支持按需在后台浅层扫描本机常见 Chromium 系浏览器（Google Chrome、Microsoft Edge、Arc、Brave）的标准扩展目录，且只读取扩展清单与图标，严禁访问外部浏览器的 Cookie、登录态或用户数据。

#### Scenario: 多版本扩展自动选取最高版本并解析国际化名称（D3）
- **WHEN** 本机 Chrome / Edge / Arc / Brave 的某个扩展目录下存在多个版本号子目录且 `manifest.json` 使用 `__MSG_*__` 名称占位符
- **THEN** 系统 MUST 仅选取最高语义版本号对应的目录，按扩展自身 `_locales` 安全解析本地化名称，并过滤缺失有效清单或系统内置扩展

#### Scenario: 外部浏览器未安装或目录无访问权限时优雅降级（D7）
- **WHEN** 本机未安装某款外部浏览器，或对应扩展目录不可读
- **THEN** 系统 MUST 安全跳过该来源而不抛错阻断其它来源的发现；当所有来源均无可导入扩展时展示清晰空态引导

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
