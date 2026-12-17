# Tasks

> **最大并行实施编排说明**：完成第 1 组（Phase 0 共享契约）后，第 2、3、4、5、6 组（Track A～E）修改的文件集合严格互斥，可同时派发 5 路子代理完全并行实施与各自单测，全部通过后进入第 7 组集成连线与第 8 组全量验收。

## 1. Phase 0：共享网络策略模型与宿主机底座解析器（前置契约）

- [x] 1.1 在 `Sources/SafarierCore/HostNetworkSettings.swift` 与 `Sources/SafarierCore/SafarierWorkspace.swift` 新增工作区级宿主机 VPN 策略模型（`HostVPNPolicy`：`.bypassWhenTunnelActive` / `.allowRelay`、`HostNetworkSettings`、`HostNetworkSettingsStore`）及 `SafarierWorkspace.networkSettings`（`network-settings.json`，权限 `0600` 原子写入，缺失默认向后兼容），并编写 `Tests/SafarierCoreTests/HostNetworkSettingsTests.swift` 覆盖缺省解码、原子落盘、权限 `0600` 与跨进程读写，运行 `swift test --filter HostNetworkSettingsTests` 通过
- [x] 1.2 在 `Sources/SafarierNetwork/HostNetworkUnderlay.swift` 实现统一底座契约 `SingboxUnderlay`、`HostNetworkUnderlayDecision` 与 `HostNetworkUnderlayResolver`（复用 `LocalNetworkInterfaceResolver` + `LocalNetworkDNSProber`，实现仅 `hasActiveTunnel == true` 触发、15 秒网卡指纹缓存、无物理网卡 Fail-Closed 抛错、以及回环/RFC 1918/CGNAT/ULA/链路本地/`.local` 目标主机自动豁免 `shouldExemptHost`），编写 `Tests/SafarierNetworkTests/HostNetworkUnderlayTests.swift` 覆盖 S1/S6/S7/S10 核心判定，运行 `swift test --filter HostNetworkUnderlayTests` 通过

## 2. Track A（可与 3/4/5/6 并行）：`sing-box` 出站、链式、自定义与 Mieru 防套娃适配

- [x] 2.1 扩展 `Sources/SafarierNetwork/SingboxConfigBuilder.swift` 支持可选 `underlay: SingboxUnderlay?`，按 sing-box 1.14.6 规范为非豁免且不带 `detour` 的外层出站注入 `bind_interface` 与绑定同物理网卡的 `underlay-dns`（保留节点既有 `ip-version` 策略，不覆盖用户显式 `bind_interface`，避免与 `detour` 冲突），并更新 `Sources/SafarierNetwork/ProxyChainBuilder.swift` 与 `Sources/SafarierNetwork/CustomOutbound.swift` 透传 `underlay`；编写单元测试并使用真实 `sing-box check` 验证全部配置生成通过（覆盖 S3/S6），运行 `SAFARIER_SINGBOX=/Applications/Safarier.app/Contents/Helpers/sing-box swift test --filter "SingboxConfigBuilderTests|ProxyChainTests|CustomOutboundTests"` 通过
- [x] 2.2 更新 `Sources/SafarierNetwork/SingboxProcessManager.swift`，支持传入 `underlay` 启动订阅节点、链式代理、自定义出站与单跳 `ProxySettings` 托管配置，同时在拉起 Mieru 进程前清除父进程 `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY`（含小写）环境变量；补充单元测试验证单跳托管与 Mieru 环境变量剥离，运行 `SAFARIER_SINGBOX=/Applications/Safarier.app/Contents/Helpers/sing-box SAFARIER_MIERU=/Applications/Safarier.app/Contents/Helpers/mieru swift test --filter SingboxProcessManagerTests` 通过

## 3. Track B（可与 2/4/5/6 并行）：订阅批量测速与单跳代理测速防套娃

- [x] 3.1 更新 `Sources/SafarierNetwork/NodeLatencyTester.swift`，使 `nodeTestConfiguration` 与 `check(nodes:...)` 接入 `HostNetworkUnderlayResolver`（支持 `policy: HostVPNPolicy` 注入），在检测到活跃 TUN 时自动为所有非豁免公网节点注入共享 `underlay-dns` 与 `bind_interface`，并保持取消清理零孤儿进程（覆盖 S2/S6/S8），运行 `SAFARIER_SINGBOX=/Applications/Safarier.app/Contents/Helpers/sing-box swift test --filter NodeLatencyTesterTests` 通过
- [x] 3.2 更新 `Sources/SafarierNetwork/ProxyConnectionTester.swift`，在单跳公网代理连通性测试中接入 `HostNetworkUnderlayResolver`：存在活跃 TUN 且策略为绕过且目标非回环/私网时自动通过带 `underlay` 的临时本地 `sing-box` 通道完成测速，未开 TUN 或目标豁免时维持既有直连 `curl` 路径（覆盖 S1/S6/S9），编写离线与本地环回单测并运行 `SAFARIER_SINGBOX=/Applications/Safarier.app/Contents/Helpers/sing-box swift test --filter ProxyConnectionTesterTests` 通过

## 4. Track C（可与 2/3/5/6 并行）：订阅拉取双通道 3 秒错峰竞速适配

- [x] 4.1 新建 `Sources/SafarierNetwork/PhysicalDirectHTTPSFetcher.swift`，复用 `LocalNetworkInterfaceResolver`、`LocalNetworkDNSProber` 与 `LocalNetworkExitIPProber` 的物理网卡 UDP `A` 记录解析与 `/usr/bin/curl --interface --resolve --noproxy "*"` 能力，实现支持逐跳 `RemoteURLSafety` 重定向校验（最多 5 跳）、自定义 `User-Agent`、响应体上限与协作式取消的物理网卡直连 HTTP/HTTPS 拉取器；编写对应单元测试并运行 `swift test --filter PhysicalDirectHTTPSFetcherTests` 通过
- [x] 4.2 升级 `Sources/SafarierNetwork/SubscriptionParser.swift` 中的 `SubscriptionFetcher`：宿主机无系统代理与 TUN 时单路直连；存在系统代理或 TUN 时启用「系统网络主路 + 3 秒错峰/失败即时触发的物理网卡直连备路」双通道竞速，均执行完整解析与 `Shadowrocket`/`ClashMeta` 协议协商，以“率先解析出有效非空节点”为胜出门槛并立即取消另一路（覆盖 S4/S8），编写完整模拟单测（403/超时/被墙/HTTP 200 人机拦截页/中途取消）并运行 `swift test --filter SubscriptionFetcherTests` 通过

## 5. Track D（可与 2/3/4/6 并行）：修复 Userscripts 在 Clash TUN Fake-IP 下的 SSRF 误杀

- [x] 5.1 更新 `Sources/SafarierNetwork/RemoteURLSafety.swift` 与 `Sources/SafarierNetwork/ProxyRemoteTextFetcher.swift`：保持对所有字面量私网/保留/Fake-IP（`198.18.0.0/15`）的 100% 拦截；当普通直连路径对公网域名系统 DNS 解析全部命中 `198.18.0.0/15` 且宿主机存在活跃 TUN 时，通过可注入的物理网卡真实 DNS 复核器确认目标真实解析结果不含私网/回环地址后放行（真 DNS Rebinding 与字面量 Fake-IP 依然拦截，覆盖 S5）；编写专门单元测试并运行 `swift test --filter "RemoteURLSafetyTests|ProxyRemoteTextFetcherTests"` 通过

## 6. Track E（可与 2/3/4/5 并行）：宿主机 VPN 状态横幅与测速全败逃生 UI 组件

- [x] 6.1 新建 `Sources/Safarier/ManagerGUI/HostVPNStatusBannerView.swift`，实现两个无噪音高对比度组件（复用 `managerAppearancePalette` 语义令牌，遵循浅色/深色对比度要求）：① 工作台紧凑状态横幅（仅在 `hasActiveTunnel || allowHostVPNRelay` 时展示当前绕过/中转状态及一键切换开关）；② 订阅测速全败逃生提示条（绕过 TUN 测速全部失败时提供一键「切换经本机 VPN 复测」按钮）与 Mieru TUN 诚实提示微标；编写纯逻辑视图状态单测验证无 TUN 零噪音与四态切换，运行 `swift test --filter HostVPNStatusBannerTests` 通过

## 7. Phase 2：Runner / ManagerGUI / CLI 集成连线

- [x] 7.1 更新 `Sources/Safarier/RunnerMain.swift`：读取工作区 `HostNetworkSettings`，将 `underlay` 接入订阅节点、链式代理、自定义出站启动；当存在活跃 TUN、允许绕过且手动无前置代理目标为公网地址时，自动经本地 `sing-box` 单跳托管隔离（目标豁免或无 TUN 时直连 WebKit）；并在 `outbound` 探针字段与隐私报告描述中如实记录绕过状态、绑定接口与 Mieru 边界（覆盖 S3/S6/S7/S9/S10），补充对应集成测试运行通过
- [x] 7.2 更新 `Sources/Safarier/ManagerGUI/ManagerModel.swift`、`ManagerModel+NetworkResources.swift`、`NetworkResourcesView.swift`、`SubscriptionViews.swift`、`DisplayText.swift` 与 `Sources/Safarier/ManagerCLI.swift`：打通工作区 `HostNetworkSettings` 读写与刷新、将 `hostVPNPolicy` 注入节点批量测速与单跳代理测速、接入 `HostVPNStatusBannerView` 与一键「切换经本机 VPN 复测」闭环，并为 CLI 新增 `safarier network status` 与 `safarier network host-vpn bypass|relay` 子命令；编写对应 GUI 模型与 CLI 测试运行通过

## 8. Phase 3：四语本地化、隐私红线核查与全量零跳过验证

- [x] 8.1 补全 `Resources/en.lproj/Localizable.strings`、`Resources/ru.lproj/Localizable.strings`、`Resources/tr.lproj/Localizable.strings` 中全部新增用户可见文案，执行 `plutil -lint` 与 `swift test --filter LocalizationCoverageTests` 确认零缺失、零格式错误
- [x] 8.2 执行全量无跳过测试 `SAFARIER_SINGBOX=/Applications/Safarier.app/Contents/Helpers/sing-box SAFARIER_MIERU=/Applications/Safarier.app/Contents/Helpers/mieru swift test` 确认零编译警告与全部测试通过；对照 `.agents/rules/safarier-pr-redlines.md` 完成私有符号明文扫描、零网页 JS 注入核对与 `0600` 权限复查；按 `.agents/skills/safarier-local-verify/SKILL.md` 在 CUA 虚拟副屏后台完成临时 `.app` 的 GUI 真机无打扰验收与截图取证

## Workflow follow-up

- 待完成全部开发任务并通过独立验收与用户确认后，执行 `openspec archive` 归档变更并同步主规格。
