# Tasks

## 1. 环境模型与向后兼容校验（SafarierCore）

- [x] 1.1 在 `Sources/SafarierCore/Profile.swift` 新增 `LocalNetworkInterfacePin`（`serviceID`、`displayName`、`interfaceName`），扩展 `Profile.localNetworkInterface`、`Outbound.direct(bypassSystemProxy:localInterface:)`、编解码、复制与校验逻辑（含 `ProfileValidationError.invalidLocalNetworkInterface` 及切出直连/关闭本机直连时清零），并在 `Tests/SafarierCoreTests/ProfileTests.swift` 补齐旧版 JSON 解码、复制保留与非法/冲突组合校验单测，运行 `swift test --filter ProfileTests` 通过（覆盖 S1～S4）

## 2. 物理网卡枚举、虚拟过滤、活跃隧道检测与 DNS 探活（SafarierNetwork）

- [x] 2.1 在 `Sources/SafarierNetwork/LocalNetworkInterfaceResolver.swift` 补齐虚拟网卡黑名单（新增 `vmnet`/`vboxnet`/`zt`/`wg`/`tailscale`/`vnic` 等）、扩展 `NetworkServiceState` 与 `NetworkStateSnapshot`（读取 `Setup:/Network/Service` 展示名/硬件类型/隐藏状态/停用状态并合并 `State:` 在线 IPv4/网关/DNS、识别宿主机活跃虚拟隧道 `hasActiveTunnel`），支持按 `serviceID` 精确解析锁定网卡并在离线/已删除/虚拟网卡时严格抛出 Fail-Closed 错误；同步在 `Tests/SafarierNetworkTests/LocalNetworkInterfaceResolverTests.swift` 覆盖虚拟过滤、多网卡排序、按 `serviceID` 跟踪接口名变化及离线/删除/篡改 Fail-Closed 单测，运行 `swift test --filter LocalNetworkInterfaceResolverTests` 通过（覆盖 S5～S9）
- [x] 2.2 在 `Sources/SafarierNetwork/LocalNetworkInterfaceResolver.swift`（或同模块独立文件 `LocalNetworkDNSProber.swift`）实现候选 DNS 列表构造 `[有效 DHCP DNS..., 有效网关, 223.5.5.5, 1.1.1.1]` 与基于 `IP_BOUND_IF`/`IPV6_BOUND_IF` 的 ≤250ms UDP DNS 探活（支持注入 mock 探活器，校验 `txid`/`QR`/`NOERROR|NXDOMAIN`，全超时记录告警并回退候选首项而不破 Fail-Closed）；在 `Tests/SafarierNetworkTests/LocalNetworkInterfaceResolverTests.swift` 补齐探活短路、跳过超时/`SERVFAIL`/`REFUSED` 与全超时兜底单测，运行 `swift test --filter LocalNetworkInterfaceResolverTests` 通过（覆盖 S8、S21、S22）
- [x] 2.3 在 `Sources/SafarierNetwork/SingboxConfigBuilder.swift` 升级 `makeLocalDirectConfiguration`，加入不绑网卡的 `direct-loopback` 出站、`loopback-hosts`（`type: "hosts"`、`path: []`、`predefined: {"localhost": ["127.0.0.1", "::1"]}`）及将 `127.0.0.0/8`、`::1/128`、`localhost` 路由至 `direct-loopback`、`final` 仍指向绑定 `bind_interface` 的 `direct` 出站；更新 `Tests/SafarierNetworkTests/SingboxConfigBuilderTests.swift` 断言新路由与出站结构，并运行 `swift test --filter SingboxConfigBuilderTests` 验证本机内置 `sing-box check` 零警告通过（覆盖 S10）

## 3. Runner 启动、浏览器隐私报告与探针输出（Safarier）

- [x] 3.1 更新 `Sources/Safarier/RunnerMain.swift`：按 `profile.localNetworkInterface` 调用 `LocalNetworkInterfaceResolver.resolveCurrent(pinned:)` 并在启动 `sing-box` 前执行 ≤250ms 绑定网卡 UDP DNS 探活；更新 `outboundDescription` 为 `本机网络 · <展示名> (<接口名>) · DNS <生效DNS>`（无展示名时退化展示接口名），更新 `outbound` 探针字典补齐 `serviceID`、`displayName`、`pinned`、`dnsCandidates`、`dnsProbed` 字段，并在 `Tests/SafarierAppTests/PrivacyReportPopoverTests.swift` 验证「隐私报告」弹窗展示指定网卡与 DNS 文案，运行 `swift test --filter PrivacyReportPopoverTests` 通过（覆盖 S11～S13、S18、S21、S22）

## 4. 管理界面交互、离线防呆与 Clash TUN 提醒（ManagerGUI）

- [x] 4.1 更新 `Sources/Safarier/ManagerGUI/ManagerModel.swift`、`Sources/Safarier/ManagerGUI/DisplayText.swift` 与 `Sources/Safarier/ManagerGUI/ManagerSidebarView.swift`：接入可注入的异步网卡快照刷新（含窗口激活自动刷新、手动刷新与代次防乱序）、`launchRunner` 启动瞬间实时快照复检 Fail-Closed 拦截，以及扩展 `ProxyBinding.localDirect` 在侧边栏区分展示网卡类型图标与在线/未连接名称；更新 `Tests/SafarierAppTests/InlineProfileEditorTests.swift` 覆盖侧边栏文案与启动前实时复检拦截，运行 `swift test --filter InlineProfileEditorTests` 通过（覆盖 S16、S18）
- [x] 4.2 更新 `Sources/Safarier/ManagerGUI/ProfileEditorState.swift`、`Sources/Safarier/ManagerGUI/ProfileEditorView.swift` 与 `Sources/Safarier/ManagerGUI/ProfileDetailView.swift`：参照定稿原型在「直连 → 强制使用本机网络」下实现「出网网卡」选择器（含自动项、物理网卡列表与孤儿服务占位项）、手动刷新按钮、基于 `ManagerAppearancePalette` 的四态摘要卡（隔离绿态/主网中性态/加载态/离线红态）、Clash TUN + 未关 WebRTC 时的「一键关闭 WebRTC」联动提醒条及详情页顶部离线提示；在 `Tests/SafarierAppTests/InlineProfileEditorTests.swift` 补充草稿脏状态、一键关闭 WebRTC 联动与切出直连清零网卡锁定的测试并运行通过（覆盖 S3、S14～S17）

## 5. 命令行管理（CLI）

- [x] 5.1 更新 `Sources/Safarier/ManagerCLI.swift` 与 `Sources/Safarier/ManagerCLI+Profile.swift`：在 `profile create`/`profile update` 增加 `--local-interface` 参数（支持 `auto`/`none`、服务 ID、接口名、展示名解析与重名/虚拟/互斥校验），在 `profile list` 出站列输出 `direct(local:<ifname>)` 并更新帮助文档；在 `Tests/SafarierAppTests/ManagerCLITests.swift` 补齐 CLI 创建、更新、清空、冲突拦截与列表展示测试，运行 `swift test --filter ManagerCLITests` 通过（覆盖 S19）

## 6. 多语言同步与全量集成验证

- [x] 6.1 同步补全 `Resources/en.lproj/Localizable.strings` 与 `Resources/ru.lproj/Localizable.strings` 中全部新增中文文案及错误提示（核对占位符顺序一致），运行 `swift test --filter LocalizationCoverageTests` 通过（覆盖 S20）
- [x] 6.2 运行全量 `swift test`（确认零编译警告、全部测试通过），并使用内置 `sing-box check` 实测生成的本地直连含 `direct-loopback` 配置；若本机具备双物理网卡环境，按验收清单完成端到端实测验证（覆盖 S10～S22）
