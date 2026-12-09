# local-network-direct-outbound Specification

## Purpose
定义单个 Safarier 环境在「直连」出站模式下启用「强制使用本机网络」时的完整行为契约，使该浏览器窗口绕过 macOS 系统代理、Clash 等代理软件的虚拟网卡（TUN）及假 IP DNS，直接经本机物理网卡与本地直连 DNS 出网，同时严格遵守 Fail-Closed、不修改宿主机网络配置，并确保对电脑上其他软件与 Safarier 其他环境零影响。

## Requirements

### Requirement: 环境配置支持本机网络直连标志并保持向后兼容与互斥校验
系统 MUST 在环境配置中提供可选的本机网络直连标志（默认关闭）与可选的本机物理网卡锁定配置（默认为空，表示自动选择当前主物理网卡；锁定时按 macOS 网络服务 ID 持久化并兼保存展示名与 BSD 接口名），兼容缺少相关字段的历史配置，并在保存与校验阶段确保相关配置与代理出站严格互斥。

#### Scenario: 读取历史环境配置文件时默认关闭本机网络直连
- **GIVEN** 一份由旧版本生成的 `profiles.json`，记录中不包含 `bypassSystemProxy` 与 `localNetworkInterface` 字段（或仅包含 `bypassSystemProxy: true` 而无 `localNetworkInterface`）
- **WHEN** 系统加载并解码该环境配置
- **THEN** 缺少 `bypassSystemProxy` 时 SHALL 默认为 `false`；缺少 `localNetworkInterface` 时 SHALL 默认为 `nil`（自动模式），原有直连与本机直连行为保持完全兼容，不产生任何破坏性变化

#### Scenario: 复制环境时完整保留本机网络直连配置
- **GIVEN** 源环境配置为直连、开启「强制使用本机网络」（`bypassSystemProxy == true`）并处于自动或锁定指定物理网卡（如 Wi-Fi `en0` 对应服务 ID）状态
- **WHEN** 用户执行复制环境操作（GUI 或 CLI）
- **THEN** 新生成的环境副本 SHALL 完整保留 `bypassSystemProxy == true` 与相同的 `localNetworkInterface` 配置，并使用全新的独立数据目录与环境 ID

#### Scenario: 与独立代理、订阅节点或自定义出站同时存在时校验失败
- **GIVEN** 某环境满足以下任意一种无效组合：① `bypassSystemProxy == true` 且同时配置了独立代理、订阅节点或自定义出站 JSON；② `localNetworkInterface != nil` 但 `bypassSystemProxy == false` 或同时配置了远程代理；③ `localNetworkInterface` 的服务 ID 或 BSD 接口名为空/纯空白
- **WHEN** 系统对该环境执行校验
- **THEN** 校验 SHALL 抛出冲突或非法网卡错误并阻止保存或启动该无效配置；切出直连模式或关闭「强制使用本机网络」后保存时，`localNetworkInterface` SHALL 自动清零

#### Scenario: 开启本机网络直连不触发代理专用默认策略
- **GIVEN** 环境选择直连、开启「强制使用本机网络」并选择自动或锁定物理网卡
- **WHEN** 系统判断该环境是否配置了出站代理以及确定默认隐私能力与区域来源
- **THEN** 系统 SHALL 仍将其视作直连而非远程代理：不默认强制关闭 WebRTC，且语言与时区不允许设置为「跟随代理」

---

### Requirement: 自动识别活跃物理网卡与本地真实 DNS
在枚举本机物理网卡及启动开启「强制使用本机网络」的环境时，系统 MUST 过滤全部常见虚拟与隧道网卡（含 `utun`/`tun`/`tap`/`ppp`/`ipsec`/`lo`/`bridge`/`awdl`/`llw`/`gif`/`stf`/`anpi`/`ap`/`vmenet`/`feth`/`pktap`/`xhc` 及补充的 `vmnet`/`vboxnet`/`zt`/`wg`/`tailscale`/`vnic` 等）与无可用 IPv4 的系统隐藏内部适配器，识别活跃虚拟隧道状态，支持自动选择主物理网卡或按 macOS 网络服务 ID 精确解析锁定网卡并在目标不可用时严格 Fail-Closed。

#### Scenario: 电脑同时存在物理网卡与 Clash 虚拟网卡时优先选择活跃物理网卡
- **GIVEN** 宿主机当前同时存在活跃物理网卡（如 `en5`、`en0`）与虚拟隧道/虚拟化网卡（如 `utun1024`、`vmnet8`、`vboxnet0`、`zt0`、`wg0`、`tailscale0`、`vnic0`、`ppp*`/`awdl*`/`bridge*`/`lo*`，包括默认路由指向 `utun1024`）
- **WHEN** 系统枚举可选物理网卡或在自动模式下解析本地物理网络出口
- **THEN** 系统 SHALL 彻底过滤所有非物理/虚拟接口及无可用 IPv4 的隐藏内部适配器，按系统服务顺序展示物理网卡，且自动模式 SHALL 准确选出当前活跃的主物理网卡

#### Scenario: 锁定指定物理网卡时按服务 ID 精确匹配并跟踪接口名变化
- **GIVEN** 宿主机同时连接有线主网（`en5`，主服务）与副网卡 Wi-Fi 热点（`en0`，服务 ID 为 `svc-wifi`，展示名为 `Wi-Fi`），且某环境锁定了 `serviceID == "svc-wifi"`
- **WHEN** 系统解析该环境的本地物理网络出口（包括同一服务在系统重枚举后 BSD 接口名变为 `en6`、或存在其他同名网络服务的场景）
- **THEN** 系统 SHALL 严格按 `serviceID` 精确命中 `svc-wifi` 并使用其当前实时 BSD 接口名与网络参数，不受主网 `en5` 或重名服务影响

#### Scenario: 锁定网卡离线、已删除或指向虚拟网卡时严格 Fail-Closed 中止启动
- **GIVEN** 某环境锁定了特定物理网卡，但启动时出现以下任一情况：① 该网卡当前已断开（无可用单播 IPv4）；② 该 `serviceID` 已从系统网络配置中删除（即便宿主机仍有其他在线有线主网）；③ 配置文件被手工篡改为虚拟接口名（如 `utun4`、`vmnet8`）
- **WHEN** 系统解析该环境的本地物理网络出口
- **THEN** 系统 SHALL 立即抛出明确的不可用/非法网卡错误并中止启动，绝不静默回退到宿主机主物理网卡、系统代理或 Clash 虚拟网卡

#### Scenario: 解析本地直连 DNS 时过滤回环与 Fake-IP 地址
- **GIVEN** 所选物理网卡下存在 DHCP 下发的 DNS 列表，其中混有 `198.18.0.2`（Fake-IP 段）或 `127.0.0.1`、`::1` 或重复项，以及路由器网关 IP
- **WHEN** 系统确定直连 DNS 候选列表与默认直连 DNS 地址
- **THEN** 系统 SHALL 自动丢弃 `127.0.0.0/8`、`::1`、链路本地、多播及 `198.18.0.0/15` 地址，优先选用该物理网卡剩余的有效 DHCP DNS（IPv4 优先），并按 `[有效 DHCP DNS, 有效网卡网关, 223.5.5.5, 1.1.1.1]` 保序去重构造候选列表

#### Scenario: 仅存在虚拟网卡且无可用物理网卡时拒绝启动
- **GIVEN** 宿主机物理网络已断开（例如 Wi-Fi 与有线网均未连接），系统中仅剩 `lo0` 与 `utun*`/`vmnet*` 虚拟接口
- **WHEN** 用户尝试启动开启「强制使用本机网络」的环境（无论自动模式或锁定模式）
- **THEN** 解析 SHALL 直接返回无可用物理网络接口的错误并中止启动，绝不选入虚拟网卡

---

### Requirement: 隔离本地通道生成、Fail-Closed 拦截与零宿主机影响
系统 MUST 为开启「强制使用本机网络」的环境生成独立配置并运行专属本地代理核心，将浏览器内核流量强制指向该本地通道：仅对本机回环流量（`127.0.0.0/8`、`::1/128`、`localhost`）分流至不绑定物理网卡的 `direct-loopback` 出站，其余全部外部流量与域名解析在物理网卡层直接出站；该过程 SHALL 不需要管理员权限、不修改宿主机任何网络状态，并在异常时严格 Fail-Closed 阻断，绝不静默回退到系统代理或虚拟网卡。

#### Scenario: 生成绑定物理网卡的 sing-box 直连配置并校验通过
- **GIVEN** 已解析出有效物理网卡名（如 `en0`）与非空生效本地直连 DNS 地址（如 `172.20.10.1`）
- **WHEN** 系统构造该环境的 `sing-box` 运行配置
- **THEN** 配置 SHALL 包含仅监听 `127.0.0.1` 随机可用端口的 `socks` 入站、声明 `bind_interface` 为该物理网卡且绑定 `domain_resolver` 的 `direct` 出站、绑定同一 `bind_interface` 的 `udp` DNS 服务器、不绑定物理网卡且使用本地静态 `localhost` 解析（`127.0.0.1` / `::1`）的 `direct-loopback` 出站，以及将 `127.0.0.0/8`、`::1/128`、`localhost` 路由至 `direct-loopback` 而默认路由 `final` 指向 `direct` 的路由规则；完整配置 MUST 通过内置 `sing-box check` 校验

#### Scenario: 严格隔离于宿主机系统代理、路由表与其他软件
- **GIVEN** 用户电脑正开启 Clash TUN 或系统代理（例如宿主机有线主网 `en5` 跑 Clash），且同时运行系统 Safari、终端及其他配置了普通直连或订阅节点的 Safarier 环境
- **WHEN** 启动并运行开启「强制使用本机网络」（自动或锁定副网卡 Wi-Fi 热点 `en0`）的 Safarier 环境并访问外部站点及本机回环服务（`http://127.0.0.1:<port>`、`http://localhost:<port>`）
- **THEN** 当前环境的外部网页请求与域名解析 SHALL 经 `WKWebsiteDataStore.proxyConfigurations`（`allowFailover = false`）进入其专属本地 `sing-box` 并经目标物理网卡直接出网；本机回环请求 SHALL 经 `direct-loopback` 正常可达；宿主机系统代理、路由表、系统 DNS、Clash 配置，以及电脑上其他软件和 Safarier 其他环境的网络走向均 MUST 保持完全不变

#### Scenario: 本地通道失败或物理网卡不可用时绝不静默回退
- **GIVEN** 本地物理网卡不可用、内置 `sing-box` 缺失或启动失败，或在运行过程中该环境专属 `sing-box` 进程意外退出
- **WHEN** 环境启动或尝试加载网页
- **THEN** 启动阶段 SHALL 直接提示错误并中止启动；运行阶段网页加载 SHALL 立即失败，绝不静默退回宿主机主网卡、系统代理或 Clash 虚拟网卡

#### Scenario: 配置权限保护与进程生命周期清理
- **GIVEN** 本机网络直连环境正在运行且生成了临时配置与 PID 文件
- **WHEN** 环境窗口正常关闭、收到终止信号，或下次启动时发现残留孤儿进程
- **THEN** 配置文件权限 MUST 为 `0600`，且专属 `sing-box` 子进程及其状态文件 SHALL 被完整清理，不遗留后台残留进程

---

### Requirement: 详情页内联编辑、界面展示与隐私报告同步
环境管理界面与浏览器界面 MUST 使用通俗易懂的中文交互文案（及对应多语言翻译），清晰区分「普通直连」「本机自动直连」与「锁定指定物理网卡直连」，提供网卡选择与刷新、实时状态摘要、离线防呆复检及 Clash TUN 下的 WebRTC 一键关闭提醒，并在缺少运行时依赖时给出明确提示。

#### Scenario: 在详情页内联编辑中切换「强制使用本机网络」开关
- **GIVEN** 用户在环境管理器详情页（或新建环境弹窗）中将出站方式选为「直连」
- **WHEN** 查看「网络」分组表单并开启「强制使用本机网络」开关
- **THEN** 界面 SHALL 显示标题为「强制使用本机网络」的开关及清晰说明；开关打开后 SHALL 渐进展开「出网网卡」下拉选择器（首项为「自动（当前主网：…）」或「自动（当前主网络）」，其余按系统服务顺序列出物理网卡及在线 IP/未连接状态，孤儿已存服务保留可读占位项）、手动刷新按钮与语义色区分的实时状态摘要卡（副网卡隔离显示绿色「已与主网隔离」态、当前主网显示中性态、刷新中显示加载态、离线/无物理网显示红色 Fail-Closed 警告态）

#### Scenario: 开启开关后展示断连与切换网络提示，切走其他出站后隐藏
- **GIVEN** 用户在详情页内联编辑中将「强制使用本机网络」开关打开
- **WHEN** 开关处于开启状态
- **THEN** 「网络」分组底部 SHALL 显示提示，说明支持 DNS 探活与 `localhost` 放行，目标网络断开时将直接停止加载且绝不回退到其他网卡或代理软件，切换网络后需重启本环境生效
- **WHEN** 用户将出站切换为「独立代理」「订阅节点」或「高级 JSON」（或关闭「强制使用本机网络」开关）
- **THEN** 「强制使用本机网络」开关（或「出网网卡」选择区）SHALL 自动隐藏，保存时对应的 `bypassSystemProxy` 与 `localNetworkInterface` 标志自动清除

#### Scenario: 离线防呆采用窗口激活自动刷新与点击启动瞬间实时复检拦截
- **GIVEN** 某环境锁定了副网卡（如 Wi-Fi `en0`），用户可能在后台断开或重连手机热点，或在管理窗口始终保持前台时切换热点状态，或快速多次点击刷新按钮
- **WHEN** 管理窗口重新激活、用户点击手动刷新，或用户点击「启动浏览器」
- **THEN** 窗口激活 SHALL 自动异步刷新网卡快照（并发刷新按代次防旧结果覆盖新状态）；点击「启动浏览器」瞬间 SHALL 强制执行一次实时快照复检：若网卡已离线或不存在，立即拦截启动并弹出明确 Fail-Closed 提示（说明绝不回退主网或 Clash），不拉起 Runner；若网卡已恢复在线，立即更新界面状态并正常放行启动

#### Scenario: 检测到 Clash TUN 等活跃虚拟隧道且未关闭 WebRTC 时提供一键关闭提醒
- **GIVEN** 环境已开启「强制使用本机网络」且当前有效目标网卡在线，宿主机存在活跃虚拟隧道（如 Clash TUN），且当前环境未开启「关闭 WebRTC」
- **WHEN** 用户查看「网络」分组表单并点击提醒条中的「一键关闭 WebRTC」按钮
- **THEN** 提醒条 SHALL 清晰说明 WebRTC UDP 可能在虚拟隧道下造成出口分裂；点击「一键关闭 WebRTC」后 SHALL 立即同步打开「隐私与指纹保护」中的「关闭 WebRTC」开关（并标记用户已手动切换），提醒条随即隐藏；当宿主机无虚拟隧道或已开启「关闭 WebRTC」时，提醒条 SHALL 不显示

#### Scenario: 侧边栏、浏览器隐私报告与探针输出清晰体现本机网络状态
- **GIVEN** 某环境配置了直连且开启「强制使用本机网络」（自动或锁定 Wi-Fi `en0`，在线或离线），实际生效 DNS 为 `172.20.10.1`
- **WHEN** 在环境管理器侧边栏查看该环境、点击「启动浏览器」并查看浏览器「隐私报告」弹窗，或运行 `safarier probe`
- **THEN** 侧边栏该环境行 SHALL 区分展示对应类型图标与简明文案（自动模式为「本机网络」，锁定在线如 `本机 · Wi-Fi (en0)`，锁定离线如 `本机 · Wi-Fi（未连接）`，超长名单行截断不挤破布局）；若启动时缺少 `sing-box` 可执行文件，管理器 SHALL 提前拦截并提示；浏览器「隐私报告」弹窗出站项 SHALL 展示 `本机网络 · Wi-Fi (en0) · DNS 172.20.10.1 · Fail-Closed 零泄漏保护已启用`（无展示名时退化展示接口名与 DNS）；探针输出的 `outbound` 对象 SHALL 包含 `kind: "localDirect"`、`interface`、`serviceID`、`displayName`、`pinned`、`dns`、`dnsCandidates`、`dnsProbed`、`singboxPID` 与 `localProxy` 字段

---

### Requirement: 命令行管理与多语言本地化覆盖
命令行管理工具 MUST 支持创建、更新与展示本机网络直连及指定出网网卡配置，且所有新增用户可见文案 MUST 完成多语言覆盖并通过本地化覆盖率校验。

#### Scenario: 使用命令行创建或更新本机网络直连环境
- **GIVEN** 用户通过 `safarier profile create` 或 `safarier profile update` 管理环境
- **WHEN** 传入 `--bypass-system-proxy`（可选配合 `--local-interface <服务ID|接口名|展示名>` 或 `--local-interface auto|none`，且未同时传入 `--proxy` 或 `--sub`/`--node`）
- **THEN** 环境 SHALL 保存为直连并开启 `bypassSystemProxy` 及对应网卡锁定信息，`safarier profile list` 在出站列显示 `direct(local)`（自动）或 `direct(local:<ifname>)`（锁定）；传入 `--local-interface auto|none` 或 `--no-bypass-system-proxy` SHALL 清除锁定或关闭本机直连；若未启用 `--bypass-system-proxy` 却传非 `auto|none` 的 `--local-interface`、同时传入互斥参数、指向虚拟网卡、不存在或展示名重名歧义，系统 SHALL 拒绝并输出清晰中文错误

#### Scenario: 多语言翻译完整且全量测试零警告通过
- **GIVEN** 本次变更在源码中引入了新的中文 UI 文案、CLI 提示与错误说明
- **WHEN** 同步更新 `Resources/en.lproj/Localizable.strings` 与 `Resources/ru.lproj/Localizable.strings` 并运行 `swift test`
- **THEN** 本地化覆盖率校验（`LocalizationCoverageTests`）及全部测试套件 SHALL 全部通过且编译无警告

---

### Requirement: 启动前绑定目标网卡执行候选 DNS 探活兜底
Runner 在启动本机网络直连的 `sing-box` 前，MUST 按优先级对目标物理网卡的候选 DNS 列表逐个绑定目标网卡（`IP_BOUND_IF` / `IPV6_BOUND_IF`）发起单次不超过 250ms 的 UDP DNS 探活，优先选取首个真实返回有效 DNS 响应的服务器写入配置。

#### Scenario: 候选 DNS 探活依次跳过超时或异常响应并选用首个真实响应者
- **GIVEN** 目标物理网卡 `en0` 的去重候选 DNS 列表为 `[172.20.10.1, 223.5.5.5, 1.1.1.1]`，其中首个候选在 250ms 内超时或返回 `SERVFAIL`/`REFUSED`，第二个候选 `223.5.5.5` 在 250ms 内通过绑定 `en0` 的 UDP 套接字返回合法 DNS 响应（匹配事务 ID 且为 `NOERROR`/`NXDOMAIN`）
- **WHEN** Runner 在启动 `sing-box` 前执行候选 DNS 探活
- **THEN** 系统 SHALL 跳过无效的首个候选，选中 `223.5.5.5` 作为唯一生效 DNS 写入 `sing-box` 配置并立即停止后续探测，不再向 `1.1.1.1` 发包

#### Scenario: 全部候选 DNS 均在 250ms 内超时时的安全兜底不破坏 Fail-Closed
- **GIVEN** 目标物理网卡在线且候选 DNS 列表非空，但所有候选 DNS 在 250ms 探测窗口内均未及时返回响应（例如蜂窝热点冷唤醒产生瞬时高延迟）
- **WHEN** Runner 完成全部候选 DNS 探活
- **THEN** 系统 SHALL 向 stderr 记录探活超时告警日志，并在严格保持 `bind_interface` 绑定目标物理网卡（绝不切回系统 DNS、主网卡或 Clash）的前提下，选用候选列表的首个合法直连 DNS 启动 `sing-box`；若候选列表为空则直接抛出 `noUsableDNSServer` 中止启动

---

### Requirement: 按需绑定物理网卡探测并展示公网出口 IP
环境管理器 MUST 仅在用户进入「强制使用本机网络」网卡配置区域或显式点击刷新按钮时，在后台按在线物理网卡绑定 `IP_BOUND_IF` 绕过系统 DNS 与虚拟隧道探测真实公网出口 IP，并在下拉选项与状态摘要卡中将公网出口 IP 作为主信息展示、局域网内网地址退居次行显式标为内网。

#### Scenario: 未打开本机直连配置面板时启动管理器不产生多余外联
- **GIVEN** 用户启动环境管理器，仅浏览或编辑普通直连/独立代理/订阅节点环境
- **WHEN** 管理器初始化或窗口重新激活刷新本地物理网卡快照
- **THEN** 系统 SHALL 仅采集本机 `SCDynamicStore` 网卡快照而不发起任何外部公网 IP 探测请求

#### Scenario: 打开本机直连配置区或点击刷新时并发探测并按指纹缓存公网出口 IP
- **GIVEN** 宿主机开启 Clash TUN 并同时连接有线主网与 Wi-Fi 手机热点，用户打开开启「强制使用本机网络」的环境配置区
- **WHEN** 网卡选择区域展示或用户点击右侧刷新按钮
- **THEN** 系统 SHALL 在独立后台并发队列上按各在线物理网卡通过 `IP_BOUND_IF` 直连 DNS 解析回显端点（按区域/时区自动选序，海外优先国际端点、中国大陆优先低延迟直连端点）并直连探测公网出口 IPv4，不阻塞界面与「启动浏览器」；下拉选项与摘要卡主标题 SHALL 展示各网卡真实公网出口 IP（检测中显示检测状态、不可达时明确提示），局域网地址退居次行并标为「内网」；网卡指纹未变化时复用缓存，点击刷新按钮强制重探
