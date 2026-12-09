# Proposal

## Why

当前 Safarier 的「直连 → 强制使用本机网络」能力仅支持自动选择系统当前主物理网卡，当宿主机同时连接有线主网（用于日常办公与 Clash Verge 代理）和副网卡（如 Wi-Fi 连接手机热点）时，用户无法将单个 Safarier 环境精准锁定到副网卡实现出口隔离。同时，现有实现缺少常见虚拟网卡前缀过滤、启动前 DNS 真实可达性探活以及 `localhost` 回环分流，在手机热点或本地开发调试场景下容易出现 DNS 假死或无法访问本地服务的问题。

## What Changes

- **支持按环境锁定本机物理出网网卡**：在「直连 → 强制使用本机网络」下新增「出网网卡」选择能力（默认「自动」跟随主物理网卡，可锁定到指定副网卡如 Wi-Fi `en0`），底层按 macOS 网络服务 ID 持久化（兼保存展示名与 BSD 接口名），向后兼容缺少该字段的旧版 `profiles.json`，复制环境时完整保留，切出直连或关闭本机直连时自动清零。
- **补齐虚拟网卡过滤黑名单与服务枚举**：扩充 `LocalNetworkInterfaceResolver` 虚拟接口黑名单（补充 `vmnet`、`vboxnet`、`zt`、`wg`、`tailscale`、`vnic` 等），同时从 macOS `Setup:/Network/Service` 与 `State:/Network/Service` 采集配置态与运行态物理网卡信息（展示名、接口名、类型、在线状态、IPv4、网关与 DNS），过滤隐藏内部接口与虚拟隧道。
- **启动前绑定目标网卡的 DNS UDP 探活兜底**：Runner 启动 `sing-box` 前，对目标物理网卡的候选 DNS 列表 `[DHCP DNS..., 网卡网关, 223.5.5.5, 1.1.1.1]` 按优先级逐个绑定目标网卡（`IP_BOUND_IF` / `IPV6_BOUND_IF`）执行 ≤250ms UDP DNS 探活，优先选用首个真实响应者写入 `sing-box` 配置。
- **本机 `localhost` 回环分流放行**：在 `sing-box` 本地直连配置中新增不绑定物理网卡的 `direct-loopback` 出站与 `loopback-hosts` 静态主机解析，对 `127.0.0.0/8`、`::1/128` 与 `localhost` 分流放行；其余全部流量严格 Fail-Closed 走绑定物理网卡的 `direct` 出站，且配置经内置 `sing-box check` 实测校验通过。
- **界面联动、离线防呆、Clash TUN 提醒与 CLI/多语言同步**：
  - 参照已定稿交互原型在详情页与新建弹窗提供网卡选择器、手动刷新按钮、实时状态摘要卡（区分主网隔离绿态、当前主网中性态、离线 Fail-Closed 红态）；
  - 离线防呆采用「管理窗口激活自动刷新 + 点击启动瞬间实时复检拦截（绝不回退主网或 Clash）」双重门禁；
  - 检测到宿主机存在活跃虚拟隧道（如 Clash TUN）且当前环境未开启「关闭 WebRTC」时，展示一键关闭提醒条；
  - 同步更新侧边栏环境行的网卡名称与图标展示、浏览器「隐私报告」弹窗与 `probe` 输出、CLI 参数（`--local-interface` 及 `profile list` 展示）、`en`/`ru` 多语言表与全量自动化测试。

## Capabilities

### New Capabilities

（无：本次变更均是对既有本地物理网卡直连能力的增强与细化，不新设重复能力目录。）

### Modified Capabilities

- `local-network-direct-outbound`: 扩展环境持久化模型支持可选物理网卡锁定（按 macOS 网络服务 ID）；扩展物理网卡枚举与虚拟网卡过滤黑名单；新增启动前 `IP_BOUND_IF` UDP DNS 探活兜底；扩展 `sing-box` 本地直连配置增加 `direct-loopback` 放行 `127.0.0.0/8`、`::1/128`、`localhost`；更新详情页交互、窗口激活刷新与启动瞬间实时复检拦截、Clash TUN 下 WebRTC 一键关闭提醒、侧边栏/隐私报告/探针展示及 CLI `--local-interface` 参数契约。

## Impact

- **数据模型（`SafarierCore`）**：`Sources/SafarierCore/Profile.swift`（新增 `LocalNetworkInterfacePin` 结构、扩展 `Profile` 字段、`Outbound.direct`、编解码向后兼容、复制与校验规则）。
- **网络与核心通道（`SafarierNetwork`）**：
  - `Sources/SafarierNetwork/LocalNetworkInterfaceResolver.swift`（虚拟网卡黑名单、物理服务完整快照、活跃虚拟隧道检测、锁定网卡 Fail-Closed 解析、候选 DNS 构造与 `IP_BOUND_IF` UDP 探活）；
  - `Sources/SafarierNetwork/SingboxConfigBuilder.swift`（`direct-loopback` 出站、`loopback-hosts` DNS 与 `route.rules` 分流）；
  - `Sources/SafarierNetwork/SingboxProcessManager.swift`（按需透传目标信息）。
- **Runner 与浏览器（`Safarier`）**：`Sources/Safarier/RunnerMain.swift`（解析锁定网卡、执行 DNS 探活、更新 `outboundDescription` 与 `probe` 输出）、`Sources/Safarier/Browser/PrivacyReportPopover.swift`。
- **管理界面与 CLI（`Safarier`）**：`ProfileEditorState.swift`、`ProfileEditorView.swift`、`ProfileDetailView.swift`、`ManagerModel.swift`、`ManagerSidebarView.swift`、`DisplayText.swift`、`ManagerCLI.swift`、`ManagerCLI+Profile.swift`。
- **多语言与测试**：`Resources/en.lproj/Localizable.strings`、`Resources/ru.lproj/Localizable.strings`、`Tests/SafarierCoreTests/`、`Tests/SafarierNetworkTests/`、`Tests/SafarierAppTests/`。
- **非目标与零破坏边界**：不修改宿主机任何系统路由表、系统代理、系统 DNS 或 Clash Verge 配置；不新增后台高频轮询定时器；不影响非直连环境及宿主机其他应用。
