# Proposal

## Why

当宿主机开启本机 VPN（尤其是 Clash TUN、Surge 增强模式、WireGuard 或商业全局 VPN 等接管系统路由表与 Fake-IP DNS 的虚拟隧道）时，Safarier 当前除「直连 → 强制使用本机网络」之外的全部网络链路均缺乏宿主机 VPN 感知与自适应分派能力：订阅拉取在 TUN 下无法绕过封代理拦截，节点批量测速与订阅节点/链式代理/手动公网代理出站全部陷入双层套娃代理（延迟失真、假阳性/假阴性、国内中转与 UDP 节点失败、高并发打爆 TUN 连接表），且普通直连环境下的 Userscripts 远端脚本拉取会被 Clash TUN Fake-IP（`198.18.0.0/15`）100% 误杀为 SSRF 攻击。我们需要在底层提供一套自动检测宿主机网络状态、按流量语义无感处理且坚守 Fail-Closed 安全边界的统一网络底座。

## What Changes

- **统一宿主机网络底座解析器（`HostNetworkUnderlayResolver`）**：在 `SafarierNetwork` 中统一复用 `LocalNetworkInterfaceResolver` 与 `LocalNetworkDNSProber`，自动检测宿主机活跃系统代理与 TUN 隧道；仅在检测到活跃 TUN 时按需解析主物理网卡与可用物理直连 DNS（按网卡指纹缓存 15 秒避免重复探活），并对回环地址（`127.0.0.0/8`、`::1`、`localhost`）与局域网/公司私网地址（RFC 1918、CGNAT、ULA、链路本地、`*.local`）自动豁免防误断。
- **工作区级逃生策略持久化（`HostNetworkSettings`）**：在 `SafarierCore` 中新增工作区级轻量配置文件（`network-settings.json`，权限 `0600`，缺省向后兼容），默认启用自动绕过本机 VPN（`allowHostVPNRelay == false`），同时支持用户按需切换「允许经本机 VPN 中转」以兼容企业强制 VPN 等特殊环境，Manager、Runner 与 CLI 共享同一配置真源。
- **代理与测速链路全量防套娃**：
  - `SingboxConfigBuilder`、`NodeLatencyTester`、`ProxyChainBuilder` 与 `CustomOutbound` 支持统一注入物理网卡 `bind_interface` 与绑定同网卡的 sing-box 1.14 对象式 UDP `domain_resolver`（链式代理仅注入最外层入口跳，避免与 `detour` 冲突；尊重自定义出站 JSON 中显式填写的 `bind_interface`）。
  - `ProxyConnectionTester` 测试公网单跳代理在 TUN 模式下自动经物理网卡底座测速，避免套娃失真。
  - `RunnerMain` 在检测到活跃 TUN 且允许绕过时，对订阅节点、链式代理、自定义出站自动注入物理网卡底座；对**手动公网单跳代理（无前置）**无感包装为本地 `sing-box` 单跳配置绑定物理网卡隔离（未开 TUN 或目标为回环/私网时零开销维持原样直连 WebKit）。
  - Mieru 独立进程启动前清理父进程代理环境变量（`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY` 及小写），并在 TUN 环境下诚实提示其暂不支持自动绕过本机 VPN/TUN。
- **订阅拉取双通道无感适配（`SubscriptionFetcher`）**：当宿主机存在系统代理或 TUN 时，主路沿用系统网络（支持被墙订阅），若主路遇到连接失败、非 `2xx`、解析不出有效节点（如 Cloudflare 盾页面）或超过 3 秒无响应头，自动启用复用 `IP_BOUND_IF` 物理网卡 UDP DNS + `curl --interface --resolve` 的物理网卡直连通道竞速补救；任一路成功解析出有效节点即采纳并取消另一路，绝不以空列表覆盖已有节点。
- **修复 Userscripts 在 Clash TUN Fake-IP 下的 SSRF 误杀（`RemoteURLSafety` / `ProxyRemoteTextFetcher`）**：字面量 IP（含 `198.18.0.0/15`）继续严格拦截；当普通直连模式对公网域名执行系统 DNS 解析全部命中 `198.18.0.0/15` 且宿主机存在活跃 TUN 时，自动改用物理网卡真实 DNS 复核确认目标非私网/回环后再放行。
- **界面与 CLI 透明可控（无 VPN 零噪音）**：仅在检测到本机 TUN 或已开启「允许经本机 VPN 中转」时在「代理与订阅」工作台展示紧凑自适应状态与逃生开关；订阅批量测速在绕过 TUN 下全部失败时展示一键“切经本机 VPN 复测”温和提示；CLI 同步支持查询与切换宿主机 VPN 中转策略，并完成全部多语言翻译（en/ru/tr/zh-Hans）。

## Capabilities

### New Capabilities
- `host-vpn-adaptive-underlay`: 宿主机 VPN/TUN 自适应网络底座——涵盖宿主机隧道检测与物理网卡/DNS 缓存、目标地址回环/私网自动豁免、订阅双通道竞速拉取、订阅测速与代理出站（含手动公网代理无感托管与链式/自定义出站）防套娃、`Userscripts` Fake-IP 误杀修复、Mieru 诚实边界以及工作区级全局逃生策略与 UI/CLI 控制。

### Modified Capabilities
<!-- 本次不修改既有 capability 的需求契约，仅复用 local-network-direct-outbound 的底层网卡与 DNS 探活组件。 -->

## Impact

- **SafarierCore**：新增工作区级网络策略模型与存储（`HostNetworkSettings` / `SafarierWorkspace.networkSettings`）。
- **SafarierNetwork**：新增 `HostNetworkUnderlayResolver` 与物理网卡直连 HTTPS 拉取辅助；扩展 `SingboxConfigBuilder`、`SingboxProcessManager`、`NodeLatencyTester`、`ProxyConnectionTester`、`ProxyChainBuilder`、`CustomOutbound`、`SubscriptionParser`（`SubscriptionFetcher`）与 `RemoteURLSafety`。
- **Safarier (Runner / ManagerGUI / CLI)**：更新 `RunnerMain`（手动公网代理 TUN 无感托管、订阅/链式/自定义出站底座注入、探针 `outbound` 诊断字段）、`ManagerModel`、`NetworkResourcesView`、`SubscriptionViews`、`ManagerCLI` 与四语本地化字符串文件。
- **兼容性与安全**：缺省配置文件向后兼容，无 VPN 环境下零额外网络探测；严格保持 Fail-Closed（物理网卡不可用时不静默回退走本机 VPN），不新增任何网页 JS 注入或私有接口符号。
