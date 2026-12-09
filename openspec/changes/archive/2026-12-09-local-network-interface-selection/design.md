# Design

## Context

参见 [proposal.md](proposal.md) 中的动机与变更范围，以及 [specs/local-network-direct-outbound/spec.md](specs/local-network-direct-outbound/spec.md) 中的全部外部行为契约（S1～S22）。

当前实现现状与约束：
- `Profile`（`Sources/SafarierCore/Profile.swift`）已具备 `bypassSystemProxy: Bool` 与强类型 `Outbound.direct(bypassSystemProxy:)`，与代理/订阅节点/自定义出站互斥；`SafarierCore` 不依赖 `SafarierNetwork`。
- `LocalNetworkInterfaceResolver`（`Sources/SafarierNetwork/LocalNetworkInterfaceResolver.swift`）当前仅读取 `State:/Network/Service/.*/IPv4` 与 `DNS`，因此只能看见当前有 IPv4 租约的活跃服务，无法获取服务展示名、网卡类型（Wi-Fi / 有线 / USB）或已断开但仍配置在系统中的物理网卡；且虚拟接口黑名单缺少 `vmnet`/`vboxnet`/`zt`/`wg`/`tailscale`/`vnic` 等常见前缀。
- `SingboxConfigBuilder.makeLocalDirectConfiguration` 当前只生成单个绑定 `bind_interface` 的 `direct` 出站，导致访问 `127.0.0.1` / `localhost` 也会被绑定到外部物理网卡进而连接失败；本机实测内置 `sing-box 1.14.4` 支持 `direct-loopback` + `type: "hosts"`（`path: []` + `predefined`）+ `route.rules`。
- `ManagerModel` 已监听 `NSApplication.didBecomeActiveNotification` 并在窗口激活时刷新配置；`ManagerAppearancePalette` 已提供完整语义色板（`positiveBadge*`、`warningBadge*`、`dangerBadge*`、`cardSecondaryBackground` 等），交互布局已通过原型 `local-interface-picker-prototype.html` 定稿。

## Goals / Non-Goals

**Goals:**
- 允许单个直连本机环境锁定到指定物理网卡（典型场景：宿主机有线主网跑 Clash Verge，指定环境锁定 Wi-Fi `en0` 连手机热点），对宿主机与其他环境零影响。
- 按 macOS 稳定的网络服务 ID 持久化锁定信息，兼具可读展示名与 BSD 接口名，向后兼容旧版 `profiles.json`，离线或删除时严格 Fail-Closed。
- 启动 `sing-box` 前通过绑定目标网卡（`IP_BOUND_IF` / `IPV6_BOUND_IF`）的 ≤250ms UDP 探活选出真实可达 DNS，避免手机热点或路由器 DNS 假死。
- 在 `sing-box` 路由层放行 `127.0.0.0/8`、`::1/128` 与 `localhost` 至不绑网卡的 `direct-loopback`，其余流量 100% Fail-Closed 走目标物理网卡。
- 管理端提供零后台高频轮询的离线防呆（窗口激活自动刷新 + 手动刷新 + 点击启动瞬间实时复检拦截）与 Clash TUN 下 WebRTC 一键关闭提醒。

**Non-Goals:**
- 不修改 macOS 系统路由表、系统代理、系统 DNS 或 Clash Verge 任何配置，不需要管理员权限。
- 不支持锁定虚拟网卡或 VPN 隧道网卡（如 `utun*`/`wg*`/`tailscale*`）。
- 不引入后台常驻轮询定时器监听物理网卡热插拔（避免无效耗电与主线程抖动）。
- 不新增独立顶层 CLI 子命令（沿用现有 `profile create/update/list` 入口，错误提示中附带当前可用物理网卡列表）。

## Decisions

### 1. 数据模型与向后兼容（`SafarierCore/Profile.swift`）
新增值类型 `LocalNetworkInterfacePin`：
```swift
public struct LocalNetworkInterfacePin: Codable, Equatable, Hashable, Sendable {
    public var serviceID: String      // macOS SCNetworkService UUID（主匹配键）
    public var displayName: String    // 展示名，如 "Wi-Fi"、"USB 10/100/1000 LAN"
    public var interfaceName: String  // 持久化时的 BSD 接口名，如 "en0"、"en5"
}
```
- 在 `Profile` 新增 `public var localNetworkInterface: LocalNetworkInterfacePin? = nil`，`Profile.Outbound.direct` 演进为 `case direct(bypassSystemProxy: Bool, localInterface: LocalNetworkInterfacePin? = nil)`。
- **兼容性**：`init(from:)` 使用 `decodeIfPresent` 解码 `localNetworkInterface`，旧版 `profiles.json` 缺字段默认 `nil`；`encode(to:)` 使用 `encodeIfPresent`，未锁定时不写冗余字段。
- **清理与校验**：`setOutbound` 切换为非直连或 `bypassSystemProxy == false` 时自动将 `localNetworkInterface` 置为 `nil`；`Profile.validate()` 校验若 `localNetworkInterface != nil`，则必须同时满足 `bypassSystemProxy == true`、`!hasOutboundProxy`、且 `serviceID` 与 `interfaceName` 去空白后非空（新增 `ProfileValidationError.invalidLocalNetworkInterface`）。`duplicated(...)` 原样复制该字段。
- **备选方案放弃原因**：若仅存 BSD 接口名（`en0`/`en5`），USB 网卡重插或系统重排接口号时会绑定到错误设备；存 `serviceID` 同时冗余 `displayName` 与 `interfaceName`，既能跨重插精确追踪，又能在服务被删除或离线时向用户准确报出原名称。

### 2. macOS 物理网卡枚举、虚拟黑名单与活跃隧道检测（`LocalNetworkInterfaceResolver.swift`）
- **虚拟网卡前缀黑名单**：在现有 17 项基础上补充 `"vmnet"`、`"vboxnet"`、`"zt"`、`"wg"`、`"tailscale"`、`"vnic"`。
- **统一快照模型扩展**：
  - `NetworkServiceState` 扩展字段（均带默认值，保持已有测试源码兼容）：
    - `displayName: String? = nil`
    - `kind: LocalNetworkInterfaceKind = .other`（枚举：`wifi` / `ethernet` / `usb` / `other`）
    - `isHidden: Bool = false`
    - `isInactive: Bool = false`
  - `NetworkStateSnapshot` 扩展：
    - `hasActiveTunnel: Bool = false`
- **双路径采集（`captureCurrentSnapshot`）**：
  1. 扫描 `Setup:/Network/Service/[^/]+$` 与 `Setup:/Network/Service/<id>/Interface`：读取 `UserDefinedName`、`DeviceName`、`Hardware`（`AirPort` → `.wifi`）、`Type`（过滤 `VPN`/`PPP`/`IPSec` 等非物理类型）、`HiddenConfiguration`、`Inactive`。
  2. 扫描 `State:/Network/Service/.*/IPv4` 与 `DNS`：合并在线 IPv4 地址、网关与 DHCP DNS。
  3. 仅在 `State:` 存在而无 `Setup:` 条目的物理服务同样并入快照；隐藏配置（`HiddenConfiguration == true`）且无可用单播 IPv4 的内部适配器（如 macOS 内部 `en4`/`en5`/`en6`）在物理可选列表 `physicalServices` 中过滤，避免干扰下拉选择。
  4. 按 `Setup:/Network/Global/IPv4` 的 `ServiceOrder` 排序（同优先级按接口名稳定排序），使下拉列表顺序与 macOS「系统设置 → 网络」一致。
- **活跃虚拟隧道检测（`hasActiveTunnel`）**：满足以下任一即判定宿主机存在活跃虚拟隧道（触发 WebRTC 提醒条件之一）：
  - `primaryInterface` 属于隧道/VPN 前缀（`utun`/`tun`/`ppp`/`ipsec`/`wg`/`tailscale`/`zt`）；
  - 任意 `State:/Network/Service/*/IPv4` 或 `DNS` 含有上述隧道接口或 `198.18.0.0/15` Fake-IP；
  - `getifaddrs` 中存在 `IFF_UP | IFF_RUNNING` 且携带非回环、非链路本地 IPv4 地址（特别是 `198.18.0.0/15`）的隧道接口（避开 macOS 默认仅有 IPv6 link-local 的系统 `utun0`～`utun3` 误报）。
- **锁定解析（`resolve(from:pinned:)`）**：
  - `pinned == nil`：沿用自动主网逻辑（优先 `primaryServiceID` → `primaryInterface` → 有网关且按 `serviceOrder` 排序的首个在线物理服务）。
  - `pinned != nil`：先检查 `!isVirtualInterface(pinned.interfaceName)`，再按 `service.id == pinned.serviceID` 精确查找；命中且 `!isVirtualInterface(service.interfaceName)` 且具备可用单播 IPv4 时返回该服务当前实时 `interfaceName`；否则严格抛出 `LocalNetworkDirectError.pinnedInterfaceUnavailable(displayName:interfaceName:)`，**绝不回退**至主网卡或其他服务。

### 3. 启动前绑定目标网卡的 UDP DNS 探活（`LocalNetworkDNSProber`）
- **候选列表构造（`candidateDNSServers(for:)`）**：按 `[sanitizedDirectDNSServers(service.dnsServers)..., valid(service.router), "223.5.5.5", "1.1.1.1"]` 保序去重。
- **探活机制**：
  - 通过可注入闭包 `DNSReachabilityProbe` 封装底层 BSD Socket 探活，保证单元测试 100% 离线确定性验证。
  - 默认实现 `LocalNetworkDNSProber.probeUDP(server:interfaceName:timeout: 0.25)`：
    - 使用 `if_nametoindex(interfaceName)` 获取接口索引；
    - IPv4 建 `AF_INET / SOCK_DGRAM / IPPROTO_UDP` 并调用 `setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIndex, ...)`；IPv6 使用 `AF_INET6` + `IPV6_BOUND_IF`；
    - 发送 17 字节最小标准 RFC 1035 根域查询（随机 16-bit `txid`，`RD=1`，`.` `NS` `IN`）至 `server:53`；
    - 使用 `poll()` 搭配单调时钟在剩余 ≤250ms 窗口内收包，校验 `len >= 12`、`txid` 匹配、`QR == 1` 且 `RCODE` 为 `0 (NOERROR)` 或 `3 (NXDOMAIN)`（拒绝 `SERVFAIL (2)` 与 `REFUSED (5)`）。
  - 顺序逐个探活候选列表，首个成功即立即返回（典型耗时 <15ms，避免向公网 DNS 发多余探测包）。
- **全部超时时的处理（已评估取舍）**：
  - 手机热点处于蜂窝节能态（RRC_IDLE）唤醒时，首包 RTT 偶发超过 250ms。若所有候选均在 250ms 内未响应，不硬性阻断启动，而是记录 `[proxy] local-direct dns probe exhausted, fallback=<first>` 告警日志并选用去重候选列表的首个合法直连 DNS 写入 `sing-box`——该 DNS 与全部出站流量仍严格绑定 `bind_interface`，**绝不破坏 Fail-Closed**。

### 4. `sing-box` 本地直连配置与 `localhost` 回环分流（`SingboxConfigBuilder.swift`）
经本机内置 `sing-box 1.14.4` 执行 `sing-box check` 实测零警告通过的完整结构如下：
```json
{
  "log": { "level": "warn" },
  "dns": {
    "servers": [
      {
        "tag": "local-direct-dns",
        "type": "udp",
        "server": "<probedDNS>",
        "server_port": 53,
        "bind_interface": "<interfaceName>"
      },
      {
        "tag": "loopback-hosts",
        "type": "hosts",
        "path": [],
        "predefined": {
          "localhost": ["127.0.0.1", "::1"]
        }
      }
    ],
    "final": "local-direct-dns"
  },
  "inbounds": [
    {
      "type": "socks",
      "tag": "socks-in",
      "listen": "127.0.0.1",
      "listen_port": 23456
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct",
      "bind_interface": "<interfaceName>",
      "domain_resolver": "local-direct-dns"
    },
    {
      "type": "direct",
      "tag": "direct-loopback",
      "domain_resolver": "loopback-hosts"
    }
  ],
  "route": {
    "rules": [
      { "ip_cidr": ["127.0.0.0/8", "::1/128"], "outbound": "direct-loopback" },
      { "domain": ["localhost"], "outbound": "direct-loopback" }
    ],
    "final": "direct"
  }
}
```
- **关键点**：`loopback-hosts` 显式设置 `"path": []` 仅使用 `predefined`，既避免在热点公网 DNS（如 `223.5.5.5`）下查询 `localhost` 返回 NXDOMAIN，又避免读取宿主机 `/etc/hosts` 导致非预期分流；其余所有域名与 IP 全部落入 `route.final = "direct"`，严格绑定 `bind_interface` 出网。

### 5. UI 联动、离线防呆与状态组合表
- **快照刷新策略（零轮询）**：
  - `ManagerModel` 持有 `@Published private(set) var localNetworkSnapshot: NetworkStateSnapshot`、`@Published private(set) var isRefreshingLocalNetworks = false` 以及可注入闭包 `localNetworkSnapshotProvider`（单测离线注入）。
  - `init`、`NSApplication.didBecomeActiveNotification` 与手动刷新按钮触发异步刷新（在后台线程采集 `SCDynamicStore` 与 `getifaddrs`，通过递增 `localNetworkRefreshGeneration` 丢弃迟到的旧快照）。
  - **点击启动瞬间实时复检拦截**：`ProfileDetailHeader` 在快照显示离线时在按钮下方展示红色提示（提示当前快照离线、启动将实时复检拦截，**不因过期快照把按钮永久锁死**，以免用户在 Safarier 保持前台时刚打开手机热点却点不了启动）；用户点击「启动浏览器」后，`ManagerModel.launchRunner` 同步/即时执行一次最新快照复检，更新 `localNetworkSnapshot`：若仍离线或服务缺失，立即中止启动并弹出 Fail-Closed 告警，绝不拉起 Runner；若已恢复在线，立即更新界面并放行启动。Runner 进程内部仍执行第二次 `resolveCurrent(pinned:)` 作为最终纵深防线。
- **视觉令牌**：摘要卡与 WebRTC 提醒条全部复用 `ManagerAppearancePalette`（`positiveBadge*`、`warningBadge*`、`dangerBadge*`、`cardSecondaryBackground`、`borderColor`），严禁硬编码野色，确保浅色/深色主题下文字对比度均 ≥ 4.5:1。

#### 状态组合表（出网网卡 × 在线/主副网 × Clash TUN × WebRTC）

| 网卡配置 | 实时物理快照状态 | Clash TUN | 关闭 WebRTC | 详情页摘要卡 | WebRTC 提醒条 | 侧边栏展示 | 点击启动结果 | 对应场景 |
|---|---|---|---|---|---|---|---|---|
| 自动 (`nil`) | 存在在线主物理网卡（如 `en5`） | 无 / 有 | 已开 | 中性「当前主网络」卡（IP/网关/DNS/localhost） | 隐藏 | `laptopcomputer` · 本机网络 | 正常启动（绑定主网） | S5, S14, S18 |
| 自动 (`nil`) | 存在在线主物理网卡 | 有 | 未开 | 中性「当前主网络」卡 | 显示（含「一键关闭 WebRTC」） | `laptopcomputer` · 本机网络 | 正常启动 | S17 |
| 自动 (`nil`) | 0 张在线物理网卡 | 任意 | 任意 | 红色「找不到可用物理网卡」Fail-Closed 卡 | 隐藏 | `laptopcomputer` · 本机网络 | 实时复检拦截，中止启动 | S9, S14, S16 |
| 锁定副网卡（如 Wi-Fi `en0`） | `en0` 在线且 ≠ 主网 `en5` | 有 | 已开 | 绿色「已与主网 en5 隔离」卡 | 隐藏 | `wifi` · 本机 · Wi-Fi (en0) | 正常启动（绑定 `en0`） | S6, S11, S14, S18 |
| 锁定副网卡（如 Wi-Fi `en0`） | `en0` 在线且 ≠ 主网 `en5` | 有 | 未开 | 绿色「已与主网 en5 隔离」卡 | 显示（含「一键关闭 WebRTC」） | `wifi` · 本机 · Wi-Fi (en0) | 正常启动（绑定 `en0`） | S17 |
| 锁定网卡（等于当前主网） | 在线且 == 主网 | 无 | 任意 | 中性「当前主网络」卡 | 隐藏 | 对应类型图标 · 本机 · 名称 (enX) | 正常启动 | S14, S18 |
| 锁定网卡（在系统中但断开） | `serviceID` 存在但无可用 IPv4 | 任意 | 任意 | 红色「已锁定网卡未连接」Fail-Closed 卡 | 隐藏 | 离线图标 · 本机 · 名称（未连接） | 实时复检：若仍离线则拦截；若已重连则刷新并启动 | S7, S14, S16, S18 |
| 锁定网卡（孤儿 `serviceID`） | `serviceID` 已不在系统服务中 | 任意 | 任意 | 红色「未找到已锁定网卡」Fail-Closed 卡；下拉保留占位项 | 隐藏 | 离线图标 · 本机 · 名称（未连接） | 实时复检拦截，中止启动 | S7, S14, S16 |

### 6. CLI 契约（`ManagerCLI.swift`、`ManagerCLI+Profile.swift`）
- `profile create` / `profile update` 新增 `--local-interface <VALUE>`：
  - `auto` / `none`：清空 `localNetworkInterface`（切回自动主网）；
  - 其他值：按 `serviceID`（精确）→ `interfaceName`（不区分大小写）→ `displayName`（不区分大小写，若匹配多条重名服务报错要求改用接口名或服务 ID）在当前系统物理网络服务中解析（含已配置但暂未连接的物理服务），拒绝虚拟网卡与不存在的值并在错误信息中列出当前可用物理网卡。
  - 严格互斥校验：传入非 `auto`/`none` 的 `--local-interface` 时，目标配置必须启用了 `--bypass-system-proxy`（且未同时传入 `--no-bypass-system-proxy` / `--proxy` / `--sub`/`--node`）；切走代理或传入 `--no-bypass-system-proxy` 时自动清空锁定。
- `profile list` 的 `PROXY` 列：自动模式保持 `direct(local)`，锁定模式输出 `direct(local:<interfaceName>)`。

## Risks / Trade-offs

- **蜂窝热点冷唤醒导致 DNS 探活首包超时** → 单候选限制 ≤250ms（最多约 4 个候选，最坏 ≤1s），且全超时不破 Fail-Closed 而是告警回退候选首项，兼顾快速失败与弱网可用性。
- **macOS `Setup:/Network/Service` 权限或沙盒差异** → `SCDynamicStore` 读 `Setup:` 与 `State:` 均为非特权公开读取（实测普通用户无 root 可读）；若 `Setup:` 某服务缺信息，仍回退使用 `State:` 已有字段，避免退化。
- **WebRTC 在 Clash TUN 下仍绕过浏览器代理配置** → 本次按已确认方案保持直连不强制关闭 WebRTC，但在检测到活跃虚拟隧道且未关闭 WebRTC 时在网卡区提供高可见度「一键关闭 WebRTC」提醒条，把控制权清晰交给用户。
- **已有测试对 `ProxyBinding.localDirect` 与 `SingboxConfigBuilder` 断言的适配** → 同步更新受影响单测并保留 `LocalDirectNetworkTarget` 旧构造器默认参数，最小化无关调用点改动。

## Migration Plan

- 无需数据迁移脚本：`profiles.json` 中缺失 `localNetworkInterface` 字段自动解码为 `nil`（自动模式），与历史版本完全双向兼容；若回退到旧版本二进制，旧版本 `JSONDecoder` 会自动忽略未知键 `localNetworkInterface`。

## 已定取舍

- **DNS 全超时兜底（对应 S22）**：采用 1A——全部候选 DNS 在 250ms 内均未响应时，记录 stderr 告警日志并在保持 `bind_interface` Fail-Closed 的前提下回退选用候选列表首个合法直连 DNS 启动 `sing-box`（用户已于本会话确认默认推荐）。
- **离线快照下的启动按钮交互（对应 S16）**：采用 2A——缓存快照显示锁定网卡离线时，「启动浏览器」按钮保持可点击并在下方提示当前快照离线，点击瞬间强制实时复检快照：若已重连则刷新并放行，若仍离线则立刻弹窗拦截且绝不回退主网/Clash（用户已于本会话确认默认推荐）。
- **`ManagerModel.init` 异步首刷（对应审查疑点 1A）**：生产环境默认在 `init` 触发后台异步首刷网卡快照，绝不阻塞 `@MainActor` 冷启动主线程；单测可通过 `syncInitialLocalNetworkSnapshot: true` 按需同步初始化（用户已于本会话确认 1A）。
- **网卡重命名或接口号重排的持久化刷新时机（对应审查疑点 2A）**：刷新网卡快照本身不静默写盘，仅在用户显式保存该环境时自动刷新同 `serviceID` 的最新 `displayName` 与 `interfaceName`（用户已于本会话确认 2A）。
- **CLI `--local-interface` 虚拟接口拒绝边界（对应审查疑点 3A）**：仅当命中系统快照中的真实虚拟服务或严格匹配 BSD 虚拟接口名格式（如 `utun4`/`vmnet8`/`wg0`）时报虚拟网卡不允许；其余拼错的展示名（如 `Apple LAN`/`Local Ethernet`）统一报找不到物理网卡并附可选列表（用户已于本会话确认 3A）。

## 方案自查

### 场景编号映射（对照 `specs/local-network-direct-outbound/spec.md`）

| 编号 | 对应规格场景标题 |
|---|---|
| S1 | 读取历史环境配置文件时默认关闭本机网络直连 |
| S2 | 复制环境时完整保留本机网络直连配置 |
| S3 | 与独立代理、订阅节点或自定义出站同时存在时校验失败 |
| S4 | 开启本机网络直连不触发代理专用默认策略 |
| S5 | 电脑同时存在物理网卡与 Clash 虚拟网卡时优先选择活跃物理网卡 |
| S6 | 锁定指定物理网卡时按服务 ID 精确匹配并跟踪接口名变化 |
| S7 | 锁定网卡离线、已删除或指向虚拟网卡时严格 Fail-Closed 中止启动 |
| S8 | 解析本地直连 DNS 时过滤回环与 Fake-IP 地址 |
| S9 | 仅存在虚拟网卡且无可用物理网卡时拒绝启动 |
| S10 | 生成绑定物理网卡的 sing-box 直连配置并校验通过 |
| S11 | 严格隔离于宿主机系统代理、路由表与其他软件 |
| S12 | 本地通道失败或物理网卡不可用时绝不静默回退 |
| S13 | 配置权限保护与进程生命周期清理 |
| S14 | 在详情页内联编辑中切换「强制使用本机网络」开关 |
| S15 | 开启开关后展示断连与切换网络提示，切走其他出站后隐藏 |
| S16 | 离线防呆采用窗口激活自动刷新与点击启动瞬间实时复检拦截 |
| S17 | 检测到 Clash TUN 等活跃虚拟隧道且未关闭 WebRTC 时提供一键关闭提醒 |
| S18 | 侧边栏、浏览器隐私报告与探针输出清晰体现本机网络状态 |
| S19 | 使用命令行创建或更新本机网络直连环境 |
| S20 | 多语言翻译完整且全量测试零警告通过 |
| S21 | 候选 DNS 探活依次跳过超时或异常响应并选用首个真实响应者 |
| S22 | 全部候选 DNS 均在 250ms 内超时时的安全兜底不破坏 Fail-Closed |

- 场景：共 22 条（S1…S22），写在 `openspec/changes/local-network-interface-selection/specs/local-network-direct-outbound/spec.md`（映射见上表）
- 数量：已覆盖：S5（多物理+多虚拟网卡枚举过滤）、S8（候选 DNS 去重与 0/多条处理）、S9（0 张物理网卡空态与拦截）、S14（单/多物理网卡与空态摘要卡展示）、S16（并发刷新去重）
- 内容：已覆盖：S1（旧版 JSON 缺字段兼容）、S3（空/空白服务 ID 或接口名及互斥字段校验）、S5/S7（虚拟网卡黑名单与篡改配置拦截）、S6（同展示名或 BSD 接口名变更按 serviceID 追踪）、S18（超长网卡名截断展示）、S19（CLI 重名歧义、无效值、auto/none 解析）、S20（多语言键与占位符覆盖）
- 时序：已覆盖：S14/S15/S16（窗口激活异步刷新、连续点击刷新按代次防旧结果覆盖、切出出站清零、未保存草稿保护与运行中修改下次生效、点击启动瞬间实时复检防热点热切竞态）、S21（DNS 按优先级短路探活）
- 身份：已覆盖：S2（复制环境保留网卡锁定但隔离数据沙盒与 ID）、S11（多环境并行与宿主机有线主网/Clash 进程及流量零串扰）；不涉及多用户账号权限体系（单机本地桌面应用，无账号登录与租户角色）
- 失败：已覆盖：S3（无效配置阻止保存）、S7/S9/S12/S16（锁定网卡断开、孤儿 serviceID、无物理网卡、缺 sing-box 或进程异常退出均严格 Fail-Closed）、S17（Clash TUN 下 WebRTC 出口分裂提醒）、S21/S22（单个或全部候选 DNS 探活超时/异常响应兜底）
- 待确认：无（原两项待确认已由用户确认采用默认推荐 1A、2A，见上方「已定取舍」）
