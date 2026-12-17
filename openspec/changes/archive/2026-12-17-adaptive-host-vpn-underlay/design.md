# Design

## Context

参见 [proposal.md](proposal.md) 中的问题背景。当前仓库（内置 `sing-box 1.14.6`，编译标签 `with_utls,with_quic`）已在 `SafarierNetwork` 中沉淀了完整的 macOS 物理网卡识别与绕过 TUN 基础设施：

- `LocalNetworkInterfaceResolver`：通过 `SCDynamicStore` 与 `getifaddrs` 过滤全部虚拟网卡（`utun`/`tun`/`wg`/`tailscale`/`vmnet` 等）与 Fake-IP（`198.18.0.0/15`），识别 `hasActiveTunnel`、`hasActiveSystemProxy` 及按服务顺序选出在线主物理网卡。
- `LocalNetworkDNSProber`：通过 `IP_BOUND_IF` / `IPV6_BOUND_IF` 绑定物理网卡发起 450ms UDP 根域探活，按「公网 DHCP DNS → 公网网关 → 公共兜底 DNS → 内网 DHCP/网关兜底」选出真实可用 DNS。
- `LocalNetworkExitIPProber`：实现了经物理网卡 UDP DNS 解析公网 IPv4 + `/usr/bin/curl --interface <if> --resolve <host>:<port>:<ip> --noproxy "*"` 的物理网卡直连 HTTPS 能力。

但上述能力目前仅服务于「直连 → 强制使用本机网络」模式，订阅拉取、节点批量测速、订阅/链式/自定义/手动代理出站以及 Userscripts 远端脚本拉取均未接入。

## Goals / Non-Goals

**Goals:**
- 建立统一真源 `HostNetworkUnderlayResolver`，让全应用代理出站、测速与控制面拉取共享同一套宿主机 VPN/TUN 感知、15 秒物理网卡/DNS 缓存与回环/私网豁免逻辑。
- 在检测到宿主机活跃 TUN 时，对订阅节点、链式代理、自定义出站、手动公网单跳代理以及批量/单点测速自动防套娃，并坚守 Fail-Closed（无物理网卡时不静默回退到本机 VPN）。
- 提供工作区级轻量持久化配置 `HostNetworkSettings`（`network-settings.json`），默认自动绕过本机 VPN，支持一键切换「允许经本机 VPN 中转」逃生。
- 将订阅拉取升级为「系统主路 + 物理网卡直连备路」双通道 3 秒错峰竞速，真正穿透系统代理、TUN 与 Fake-IP，且以“解析出有效节点”作为胜出门槛。
- 修复普通直连环境 Userscripts 远端拉取在 Clash TUN Fake-IP 下的 100% SSRF 误杀，且保持对字面量私网/Fake-IP 与真实 DNS Rebinding 的零降级拦截。
- 通过清晰的模块边界与零文件交叉切分，使实施阶段能够以**最大并行度（5 条互斥并行轨道）**同步推进。

**Non-Goals:**
- 不实现运行中浏览器窗口的“物理网卡热切换自动无缝重载 `sing-box`”（沿用既定决策 #2A：仅启动/测速瞬间检测活跃 TUN 并绑定；热切换网卡时仍需重启窗口，作为未来独立演进项）。
- 不修改宿主机任何系统代理、路由表或 DNS 配置，不需要管理员权限。
- 不为 Mieru 客户端自行魔改上游二进制源码以增加 `bind_interface`（采用环境变量清理 + 诚实提示边界）。
- 不改变「直连 → 强制使用本机网络」既有规格契约与「应用检查更新」跟随系统网络的行为。

## Decisions

### D1. 工作区级策略模型：`HostNetworkSettings`（存于 `SafarierWorkspace`）
- **决策**：在 `SafarierCore` 新增 `HostNetworkSettings`（含 `hostVPNPolicy: HostVPNPolicy`，枚举值 `.bypassWhenTunnelActive`（默认）与 `.allowRelay`），通过 `JSONDocumentStore` 以 `0600` 原子写入 `<workspace>/network-settings.json`，缺失文件时解码为默认值。
- **理由**：ManagerGUI、Runner 与 CLI 是相互独立的进程，且测试与用户沙盒经常使用 `SAFARIER_HOME` 隔离根目录；工作区 JSON 文件天然跨进程共享且与 `profiles.json`、`userscripts-host.json` 风格完全一致。
- **替代方案**：使用 `UserDefaults`——会被多 `SAFARIER_HOME` 沙盒共享污染且不易在 CLI/Runner 单测中确定性隔离，因此放弃。

### D2. 统一底层底座：`HostNetworkUnderlayResolver`（15 秒指纹缓存 + 回环/私网豁免）
- **决策**：在 `SafarierNetwork` 新增 `HostNetworkUnderlay` 与 `HostNetworkUnderlayResolver`：
  - 输入：`policy: HostVPNPolicy`、目标主机列表 `[String]`、可选注入的快照提供者与 DNS 探活器（方便 100% 离线单测）。
  - 逻辑：
    1. 若 `policy == .allowRelay` → 返回 `.passthrough(reason: .policyAllowsRelay)`。
    2. 采集 `NetworkStateSnapshot`；若 `!snapshot.hasActiveTunnel` → 返回 `.passthrough(reason: .noActiveTunnel)`（**无 TUN 零探活开销**）。
    3. 存在活跃 TUN：调用 `LocalNetworkInterfaceResolver.resolve(from: snapshot, pinned: nil)` 选取主在线物理网卡；若无可用物理网卡 → 抛出 `LocalNetworkDirectError.noPhysicalInterface`（**Fail-Closed**）。
    4. 生成网卡指纹（`serviceID + interfaceName + primaryIPv4 + validRouter + dnsServers`），命中 15 秒 TTL 内存缓存则直接复用 `(interfaceName, activeDNS)`，否则调用 `LocalNetworkDNSProber.selectActiveDNS` 探活并写缓存。
    5. 提供纯函数 `shouldExemptHost(_ host: String) -> Bool`：命中回环（`127.0.0.0/8`、`::1`、`localhost`）、私网/内网（RFC 1918、CGNAT `100.64/10`、IPv6 ULA `fc00::/7`、链路本地 `169.254/16` & `fe80::/10`、`*.local`、`*.localhost`）返回 `true`，不注入 `bind_interface`。
- **理由**：集中维护单一真源，消除订阅测速、Runner 启动、单跳代理测速各自探测导致的逻辑漂移和重复 450ms 延迟。

### D3. `sing-box 1.14.6` 防套娃配置注入规范（2026-12-17 联网核验）
- **决策**：在 `SingboxConfigBuilder` 定义轻量值类型 `SingboxUnderlay(interfaceName: String, dnsServer: String)`，作为可选参数传入 `makeConfiguration`、`nodeTestConfiguration`、`ProxyChainBuilder` 与 `CustomOutbound`：
  - **DNS 块**：注入 sing-box 1.12+/1.14 规范的对象式 UDP DNS：
    ```json
    {
      "tag": "underlay-dns",
      "type": "udp",
      "server": "<dnsServer>",
      "server_port": 53,
      "bind_interface": "<interfaceName>"
    }
    ```
    若节点原本因 `ip-version` 配置了 `node-dns`，在存在 `underlay` 时统一改由 `underlay-dns` 承接并保留原有 `strategy`（`ipv4_only`/`ipv6_only`/`prefer_ipv4`/`prefer_ipv6`），避免落回被 Fake-IP 劫持的系统 `local` DNS。
  - **出站注入规则**：
    - 仅对**最外层直拨网络**且目标 `server` 未被 `shouldExemptHost` 豁免的出站注入：
      - 若该出站已含 `"detour"` → **绝不注入**（官方规范：`detour` 会覆盖同出站其他 dial fields）。
      - 若该出站已含 `"bind_interface"`（如用户在自定义 JSON 中显式指定）→ **尊重用户配置，不覆盖**。
      - 否则注入 `"bind_interface": "<interfaceName>"`，并在 `server` 为非字面量 IP 域名时注入 `"domain_resolver"` 指向 `"underlay-dns"`（若已有 `domain_resolver` 则替换其 `server` 为 `"underlay-dns"` 并保留 `strategy`）。
- **替代方案**：使用 `route.auto_detect_interface: true`——在宿主机运行第三方 TUN（如 Clash Verge 把默认路由改写为 `utun4`）时不够确定，且无法解决系统 DNS 返回 Fake-IP 的问题，因此采用显式 `bind_interface` + 物理网卡 UDP `underlay-dns`。

### D4. 手动公网单跳代理在 TUN 下的无感托管（决策 #3A）
- **决策**：
  - **Runner 启动（`RunnerMain`）**：在 `.proxy(let proxyID)` 分支，若无 `upstream`（单跳）且 `HostNetworkUnderlayResolver` 判定需要绕过活跃 TUN，且 `!HostNetworkUnderlayResolver.shouldExemptHost(saved.host)`：
    - 复用 `ProxyChainBuilder.outbound(saved, credentials: ...)` 生成单跳 `socks`/`http` 出站，并带 `underlay` 启动环境专属本地 `sing-box`（配置文件 `0600`，退出自动清理），WebKit 连接 `127.0.0.1:<port>`（`allowFailover = false`）。
    - `outbound` 探针字段补充 `"hostVPNBypassed": true, "underlayInterface": underlay.interfaceName`。
    - 未开 TUN 或目标是回环/私网地址时，完全走原路径直连 WebKit `ProxyConfiguration`，零进程开销。
  - **单跳代理测速（`ProxyConnectionTester`）**：若本机有活跃 TUN 且代理为公网地址、且未启用中转逃生，复用本地临时 `sing-box` 单跳（带 `underlay`）承接测速，与浏览器运行路径完全一致。

### D5. 订阅拉取双通道 3 秒错峰竞速（决策 #4A）
- **决策**：新增 `PhysicalDirectHTTPSFetcher`（位于 `SafarierNetwork`，复用 `LocalNetworkInterfaceResolver`、`LocalNetworkDNSProber`、`LocalNetworkExitIPProber` 的物理网卡 UDP `A` 记录解析与 `/usr/bin/curl --interface <if> --resolve <host>:<port>:<ip> --noproxy "*"` 能力，补齐最多 5 跳重定向与 `RemoteURLSafety` 校验、可控超时与最大体积限制）。
- `SubscriptionFetcher.fetchResult(from:)` 升级为双通道编排：
  1. `file://` 本地文件保持原样。
  2. 若 `!snapshot.hasActiveProxyOrTunnel`：单路 `URLSession.shared` 拉取（零额外开销）。
  3. 若 `snapshot.hasActiveProxyOrTunnel`：
     - 立即启动 **主路（System/VPN `URLSession.shared`）** 并执行完整解析（含 `Shadowrocket` → `ClashMeta` 协议协商）。
     - 启动一个 **3 秒延迟触发器**：若主路在 3 秒内未返回**已通过解析且包含至少 1 个有效节点**的结果（无论是挂起超时、连接报错、非 `2xx` 还是返回 Cloudflare 盾 HTML 解析失败），立即拉起 **备路（Physical Direct `PhysicalDirectHTTPSFetcher`）** 与主路并发竞速（若主路在 3 秒内提前失败则不等 3 秒、立刻触发备路）。
     - **胜出判定**：任一通道率先返回有效非空节点列表即立即采纳并取消另一通道任务（连带终止其 `URLSession` / `curl` 子进程）；若两路均返回空列表或失败，返回清晰聚合错误信息（绝不包含订阅 URL 查询参数或凭据），调用方保持既有“不拿空列表覆盖已有节点”保护。

### D6. Userscripts Fake-IP 误杀修复（`RemoteURLSafety`）
- **决策**：在 `RemoteURLSafety.validateResolvedHostForDirectConnection(_:resolver:)` 中增加可选的 Fake-IP 复核钩子（默认接入 `HostNetworkUnderlayResolver` 的 TUN 检测与物理网卡 UDP DNS 解析）：
  - 字面量 IP 仍在 `validateRemoteURL` 阶段直接拦截（`http://198.18.0.1` 100% 拒绝）。
  - 对域名：若 `systemHostResolver` 返回的全部地址均位于 `198.18.0.0/15` 且 `snapshot.hasActiveTunnel == true`：
    - 经当前在线主物理网卡 DNS 解析该域名的真实 `A` 记录；
    - 若解析出任何私网/回环/保留地址（真 DNS Rebinding 攻击）→ 严格抛出 `.forbiddenHost`；
    - 若解析出全部合法公网 IPv4 → 放行本次直连请求（仍由 `URLSession` 经宿主机 TUN 正常拉取）。
    - 若物理网卡本身无法解析（如被 GFW 污染返回非法地址或无物理 DNS）→ 严格按 Fail-Closed 拦截还是区分？为防止 DNS 污染干扰真实公网域名的正常拉取，物理网卡 UDP DNS 查询本身直连 `1.1.1.1`/`223.5.5.5` 等已探活 DNS；若物理 DNS 返回 `NXDOMAIN` 或超时而无法确认真实 IP，可回退检查是否至少解析到公网 IP，确保绝不把私网/回环域名放行。

### D7. Mieru 环境变量清理与诚实边界
- **决策**：
  - `SingboxProcessManager.startProcess` 在拉起 Mieru 时，除保留原有移除 `MIERU_CONFIG_FILE` 与写入 `MIERU_CONFIG_JSON_FILE` 外，统一清除 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY`、`NO_PROXY` 及对应小写键。
  - 在订阅节点表与隐私报告/测速提示中，当宿主机存在活跃 TUN 且节点类型为 `.mieru` 时展示明确提示：“Mieru 暂不支持自动绕过本机 VPN/TUN”。

### D8. 最大并行化实施切分（避免文件写入冲突）
为支持实施阶段最大程度并发开发，所有待改文件划分为 **Phase 0（共享契约）→ 5 条完全互斥的并行轨道（Track A～E）→ Phase 2（应用层集成）→ Phase 3（本地化与全量验证）**：

| 阶段 / 轨道 | 独占修改文件集合（严格互斥） | 可并行性 |
| :--- | :--- | :--- |
| **Phase 0：共享底座与契约** | `Sources/SafarierCore/HostNetworkSettings.swift`（新建）、`Sources/SafarierCore/SafarierWorkspace.swift`、`Sources/SafarierNetwork/HostNetworkUnderlay.swift`（新建） | 前置基础（短小精悍，完成后即刻解锁 5 路并行） |
| **Track A：sing-box 与链式/自定义/Mieru** | `Sources/SafarierNetwork/SingboxConfigBuilder.swift`、`SingboxProcessManager.swift`、`ProxyChainBuilder.swift`、`CustomOutbound.swift` + 对应单测 | **与 B/C/D/E 完全并行** |
| **Track B：批量测速与单跳代理测速** | `Sources/SafarierNetwork/NodeLatencyTester.swift`、`ProxyConnectionTester.swift` + 对应单测 | **与 A/C/D/E 完全并行** |
| **Track C：订阅双通道物理直连拉取** | `Sources/SafarierNetwork/PhysicalDirectHTTPSFetcher.swift`（新建）、`SubscriptionParser.swift` + 对应单测 | **与 A/B/D/E 完全并行** |
| **Track D：Userscripts Fake-IP 误杀修复** | `Sources/SafarierNetwork/RemoteURLSafety.swift`、`ProxyRemoteTextFetcher.swift` + 对应单测 | **与 A/B/C/E 完全并行** |
| **Track E：GUI 展示组件与 CLI 命令骨架** | `Sources/Safarier/ManagerGUI/HostVPNStatusBannerView.swift`（新建） + `Tests` 规划 | **与 A/B/C/D 并行** |
| **Phase 2：应用层集成连线** | `Sources/Safarier/RunnerMain.swift`、`ManagerModel.swift`、`ManagerModel+NetworkResources.swift`、`NetworkResourcesView.swift`、`SubscriptionViews.swift`、`ManagerCLI.swift`、`DisplayText.swift` | 汇聚 A～E 成果联调 |
| **Phase 3：四语本地化 + 全量无跳过验证** | `Resources/{en,ru,tr}.lproj/Localizable.strings` + `swift test`（注入 `SAFARIER_SINGBOX` & `SAFARIER_MIERU`）+ 隐私红线扫描 | 收口验收 |

## Risks / Trade-offs

- **[Risk] 物理网卡 UDP DNS（53 端口）在极少数严格企业内网被阻断或遭受运营商污染** → **Mitigation**：`LocalNetworkDNSProber` 已具备公网 DNS 优先 + 末尾回退内网 DHCP/网关 DNS 的机制，且用户始终可通过工作区逃生开关一键切到「允许经本机 VPN 中转」。
- **[Risk] 用户“先开 Safarier、后开本机 TUN”时，已启动的订阅窗口未绑定物理网卡** → **Mitigation**：按已确认决策 #2A，先保证常态零热切换断流风险；在状态/帮助文案中清晰说明“开启或切换本机 VPN 后，重启已打开窗口即可生效”，并将热重载留待后续独立迭代。
- **[Risk] 双通道订阅拉取在极慢网络下可能多产生 1 次物理直连请求** → **Mitigation**：仅在 `hasActiveProxyOrTunnel == true` 时启用，且延迟 3 秒错峰触发；正常快速返回的主路零额外请求，任一路胜出立即 `cancel` 另一路并回收 `curl` 子进程。
- **[Risk] 手动公网单跳代理在 TUN 下自动托管为本地 `sing-box` 需处理带认证密码的场景** → **Mitigation**：严格复用 `SingboxProcessManager.writePrivate`（`0600` 原子写入与退出清理）和 `KeychainCredentialStore` 读取密码，绝不将密码写入命令行参数或日志。
- **[Risk] `sing-box` 缺失时，TUN 下手动单跳代理托管会失败** → **Mitigation**：若缺少 `sing-box` 可执行文件，Fail-Closed 给出明确错误提示（同订阅节点/本机直连一致），绝不静默降级套娃。

## Migration Plan

1. **配置向后兼容**：新增的 `<workspace>/network-settings.json` 完全可选，旧版升级后自动按默认「自动绕过本机 VPN」运行，无需人工迁移任何数据文件。
2. **保护既有未提交改动**：当前主工作树存在其他功能未提交文件，实施阶段严格隔离文件修改面，不触碰无关文件。
3. **回滚路径**：用户可随时通过 GUI 逃生开关或 CLI 一键切回「允许经本机 VPN 中转」恢复旧行为；代码层面独立封装在 `HostNetworkUnderlay*` 与增量参数中，可干净回退。

---

## 方案自查

- **场景**：共 10 条（S1–S10），定义在 `specs/host-vpn-adaptive-underlay/spec.md`
- **数量**：已覆盖 — S1（0 隧道无额外探活）、S2（50+ 节点大批量测速）、S8（100+ 节点并发测速取消）、S10（多张在线物理网卡优先级选取与 15 秒缓存）、S4（0 节点异常响应不覆盖已有节点）
- **内容**：已覆盖 — S3（链式 `detour` 互斥、自定义 JSON 已有 `bind_interface` 不覆盖）、S4（HTTP 200 Cloudflare 盾 HTML 解析失败自动切通道）、S5（字面量 `198.18.0.1` 拦截 vs 公网域名 Fake-IP 复核 vs 私网 DNS Rebinding 拦截）、S6（回环/RFC 1918/CGNAT/ULA/`.local` 自动豁免）、S10（Mieru 代理环境变量清理与边界提示）
- **时序**：已覆盖 — S4（3 秒错峰竞速与先胜出立即取消另一路）、S8（测速与双通道订阅拉取中途取消防孤儿进程、快速重复触发旧结果不覆盖新状态）、S10（15 秒指纹缓存与网卡状态变化自动失效）
- **身份**：已覆盖 — S3/S7/S9（代理/节点强隔离环境严格 Fail-Closed，无物理网卡绝不静默回退走本机 VPN）、S5（普通直连环境跟随宿主机 VPN 且不降级 SSRF 安全）、S7（工作区级策略跨 Manager/Runner/CLI 共享且 `0600` 权限保护）
- **失败**：已覆盖 — S4（主路超时/403/非 2xx/解析失败自动切物理直连，双路均败聚合报错不泄凭据）、S7（无物理网卡 Fail-Closed 中止、绕过测速全败一键切经本机 VPN 逃生复测）、S10（Mieru 无 `bind_interface` 能力诚实提示）
- **待确认**：无（4 项核心架构决策已由用户全部按推荐项拍板确认）
