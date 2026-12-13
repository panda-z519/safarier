# Proposal

## Why

当前 Safarier 在多环境高并发与大数据量场景下存在明显的性能瓶颈与潜在卡死风险：主线程频繁对 JSON 元数据解码与执行同步锁轮询（`reload()` 与 2 秒 `Timer`）、节点批量测速逐条高频触发全表重绘与无界并发、GeoIP 探测存在先等进程退出再读管道的 64KB 死锁缺陷、阻塞子进程与 BSD socket 轮询直接占用 Swift Concurrency 合作线程池导致并发饥饿、直连文本拉取采用逐字节异步循环、以及每次启动 Runner 都会全盘枚举解析系统字体。本次变更有必要系统性根治上述 P0–P2 性能、卡死与卡顿问题，同时保持零 API 破坏与全量向后兼容。

## What Changes

- **P0-1：元数据文件指纹缓存、节点测速合帧与并发封顶**
  - 为 `JSONDocumentStore` 增加基于 `stat()` 文件指纹 `(st_dev, st_ino, st_size, st_mtimespec, st_ctimespec)` 的线程安全进程级快照缓存，在外部未改盘期间实现零 JSON 解码，同时确保外部 CLI 或其他进程原子/原地修改后立即失效重读；
  - 优化 `ManagerModel+NetworkResources` 节点测速接收逻辑：批次启动预建 `[UUID: SubscriptionNode]` 索引，将逐节点回写收敛为 80ms 节流合帧缓冲并在批次结束或取消时立即 flush/清空；将 `SubscriptionViews` 的 `protocolCounts` 改为单趟计数；
  - 将 `NodeLatencyTester` 中 `curl --parallel-max` 上限从 `10_000` 封顶至 `512`，同时保持 `226` 节点全并发 barrier 契约。
- **P0-2：GeoIP 管道死锁修复与冷启动提速**
  - 优化 `ProxyGeoResolver.curlFetch`：补齐 `--max-filesize 65536` 与 `--connect-timeout`，单次默认探测超时由 `4s` 收敛至 `2.5s`（保持顺序探测）；复用非阻塞 POSIX `poll` + `read(fd)` 同步边读边排空，对称关闭父进程对端管道描述符，并在超时或超限时执行 `SIGTERM` → 150ms → `SIGKILL` + `waitUntilExit()` 回收。
- **P1-3：同步阻塞操作全部迁出 Swift Concurrency 合作线程池**
  - 在 `SafarierCore` 提供基于独立并发 `DispatchQueue` + `withCheckedThrowingContinuation` + 原子取消标志的共享轻量调度辅助，并迁移 `ProxyConnectionTester`、`ProxyChainBuilder`、`NodeLatencyTester`（同时限制多 Mieru 节点最多 `8` 路并发）、`ManagerModel.orphanCleanupTask` 与 `StrictSignupAuditView.probeGeo` 共 5 处阻塞点，同步扩展 `SingboxProcessManager.waitUntilReady` 支持协作取消检查闭包。
- **P1-4：主线程 2 秒锁轮询与前台激活同步刷新异步化**
  - 在保留同步 `ManagerModel.reload()` 与 `refreshRunningState()` 以兼容既有调用方及全部单测的前提下，新增带 `generation` 代次防覆盖与增量差分赋值的 `reloadInBackground()` 与 `refreshRunningStateInBackground()`，并挂载到 2 秒 `Timer`、`didBecomeActiveNotification` 与 `ProfilesSyncNotification`。
- **P2-5：直连远端文本拉取块流式读取**
  - 将 `ProxyRemoteTextFetcher.fetchTextDirect` 从 `session.bytes` 逐字节循环替换为基于 `URLSessionDataDelegate` 的块流式累加读取，保留并严格执行 `maxBytes` 实时超限截断、逐跳 SSRF 校验、DNS Rebinding 防护、超时与取消语义。
- **P2-6：`ManagerModel` 高频动态探活状态解耦（零 API 破坏）**
  - 提取 `@MainActor final class ManagerProbeState: ObservableObject` 承载 `proxyTests`、`nodeTests`、`localNetworkExitIPs`、`isRefreshingLocalNetworks` 挂载在 `ManagerModel.probeState`；`ManagerModel` 保留同名转发计算属性确保既有单测零修改通过；仅消费测速或本机出口 IP 状态的视图改为订阅 `probeState`，隔离侧边栏与环境编辑表单免受高频重绘。
- **P2-7：`FontAllowlistPlanner` 跨进程安全磁盘缓存**
  - 在 `<SAFARIER_HOME>/cache/font-allowlist-v1.json`（目录 `0700`、文件 `0600` 原子写入，结合 `AdvisoryFileLock` 跨进程并发合并）按 `(osBuildVersion, 字体目录与 AssetsV2 mtime 指纹, languageKeys)` 缓存字体白名单规划结果；自定义测试 `roots`/`assetRoots` 自动绕过默认磁盘缓存；系统升级、目录变化或缓存损坏时安全自愈重建。

## Capabilities

### New Capabilities

- `document-and-font-cache`: 定义本地 JSON 文档基于文件系统指纹的线程安全缓存失效契约，以及系统字体白名单规划的跨进程私有磁盘缓存、指纹校验与测试隔离契约。
- `network-probe-and-stream-safety`: 定义 GeoIP 探测非阻塞管道防死锁、Swift Concurrency 合作线程池阻塞隔离与并发上限（curl 512 / Mieru 8），以及直连文本拉取的块流式安全限流契约。
- `manager-responsive-state`: 定义图形管理器后台异步刷新防覆盖、高频探活状态独立发布（`ManagerProbeState`）零破坏解耦，以及订阅测速合帧节流与单趟统计契约。

### Modified Capabilities

（无：上述三项为新增内聚能力域，不改变既有已归档能力的核心业务语义。）

## Impact

- **`SafarierCore`**：新增 `Sources/SafarierCore/CooperativePoolOffloader.swift`，修改 `Sources/SafarierCore/JSONDocumentStore.swift`。
- **`SafarierNetwork`**：新增或抽取共享内部非阻塞进程管道读取辅助，修改 `ProxyGeoResolver.swift`、`LocalNetworkExitIPProber.swift`、`SingboxProcessManager.swift`、`ProxyConnectionTester.swift`、`ProxyChainBuilder.swift`、`NodeLatencyTester.swift`、`ProxyRemoteTextFetcher.swift`。
- **`SafarierWebKit`**：修改 `Sources/SafarierWebKit/FontAllowlistPlanner.swift`。
- **`Safarier` (`ManagerGUI`)**：新增 `Sources/Safarier/ManagerGUI/ManagerProbeState.swift`，修改 `ManagerModel.swift`、`ManagerModel+NetworkResources.swift`、`ManagerModel+LocalNetwork.swift`、`SubscriptionViews.swift`、`StrictSignupAuditView.swift`、`NetworkResourcesView.swift`、`ProxyViews.swift`、`LocalNetworkOutboundView.swift`、`ProfileDetailView.swift`、`ProfileEditorView.swift`。
- **测试套件**：更新或新增 `Tests/SafarierCoreTests/`、`Tests/SafarierNetworkTests/`、`Tests/SafarierWebKitTests/`、`Tests/SafarierAppTests/` 中对应 S1–S10 回归测试。
- **非目标与红线约束**：零新增 `WKUserScript`，零明文系统/WebKit 私有符号，严格保留代理 Fail-Closed 与目录 `0700`/文件 `0600` 原子写盘要求，不触碰根目录下未跟踪目录 `safarier/` 与其他 worktree。
