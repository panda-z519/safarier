# Design

## Context

`Safarier` 由核心数据层（`SafarierCore`）、网络探测与通道管理层（`SafarierNetwork`）、原生 WebKit 配置层（`SafarierWebKit`）以及管理界面与 Runner 进程（`Safarier`）组成。参见 [proposal.md](proposal.md) 中的问题定位，系统当前在以下方面存在主线程卡顿、协作并发饥饿或冷启动高耗时：

1. `SafarierWorkspace` 每次访问 `profiles` / `proxies` / `subscriptions` 均构造新的 `RecordRepository` 与 `JSONDocumentStore` 实例，每次 `load()` 均全量读取并解码 JSON；
2. 订阅批量测速将每个节点回调逐一发布到 `@MainActor` 并直接写入 `@Published`，同时 `curl --parallel-max` 设为 `10_000`，`protocolCounts` 对节点列表做 9 趟过滤；
3. `ProxyGeoResolver.curlFetch` 在等待子进程退出后再读 stdout 管道且缺少 `--max-filesize 65536` / `--connect-timeout`，存在经典 64KB 管道死锁风险，单次默认 4s 超时拖慢冷启动；
4. `ProxyConnectionTester`、`ProxyChainBuilder`、`NodeLatencyTester`、`ManagerModel.orphanCleanupTask`、`StrictSignupAuditView.probeGeo` 均使用 `Task.detached` 执行阻塞系统调用或子进程轮询，占满 Swift Concurrency 合作线程池；多 Mieru 节点无并发上限；
5. `ManagerModel` 每 2 秒在主线程同步扫描全部环境文件锁，窗口激活与同步通知在主线程执行同步 `reload()`；
6. `ProxyRemoteTextFetcher.fetchTextDirect` 使用 `session.bytes` 逐字节调度；
7. `ManagerModel` 将高频探活状态直接标为 `@Published`，拖累侧边栏与编辑表单级联重绘；
8. `FontAllowlistPlanner.plan` 每次启动 Runner 均重扫系统字体并解析 OpenType `name` 表。

## Goals / Non-Goals

**Goals:**

- 消除全部 7 项已识别的 P0–P2 主线程阻塞、管道死锁、合作线程池饥饿、高频级联重绘与冷启动冗余扫描瓶颈。
- 严格保留全部既有公开类型签名、同步方法（`ManagerModel.reload()`、`refreshRunningState()`）与既有单测兼容性（`NodeLatencyTests`、`ManagerPerformanceTests`、`ProxyRemoteTextFetcherTests` 等）。
- 严格遵守仓库安全红线：零明文 WebKit/系统私有符号、零新增 `WKUserScript`、代理链路严格 Fail-Closed、敏感文件与缓存保持目录 `0700` 与文件 `0600` 原子写入。
- 按互斥文件所有权划分 3 个并行开发分片，由主代理集成验证与差量自审。

**Non-Goals:**

- 不修改任何已归档 OpenSpec 规范的核心业务契约；不改动浏览器进程内部 `BrowserWindow` 导航逻辑；不触碰根目录未跟踪目录 `safarier/` 与其他 worktree；本次开发完成后暂不执行 `git commit` / `git push`。

## Decisions

### 1. `JSONDocumentStore` 进程级文件路径指纹缓存（P0-1）

- **决策**：在 `SafarierCore` 为 `JSONDocumentStore<Record>` 维护线程安全的进程级快照缓存（`OSAllocatedUnfairLock` 保护，key 为 `(规范化文件路径, ObjectIdentifier(Record.self))`，带合理容量上限 128 条以防长跑/测试内存堆积），记录 `stat()` 文件指纹 `(st_dev, st_ino, st_size, st_mtimespec, st_ctimespec)` 与已解码 `[Record]`（`SafarierCore` 记录模型均为值语义 `struct`）。
- **为什么用进程级缓存而非实例字段**：`SafarierWorkspace.profiles` / `subscriptions` / `proxies` 每次调用均构造新的 `RecordRepository` 与 `JSONDocumentStore` 实例；若缓存仅挂在实例字段上，跨方法或轮询调用命中率为 0%。
- **失效与一致性边界**：
  - `load()` 前先对 `fileURL.path` 执行 `stat()`：
    - 若 `ENOENT`，清除对应缓存条目并返回 `[]`；
    - 若其他 `stat()` 失败，清除缓存并继续走 `Data(contentsOf:)` 维持原有错误语义；
    - 若 `stat()` 成功且指纹完全匹配，直接返回内存快照（0 次磁盘读取与 JSON 解码）；
    - 否则重新读取解码：解码成功更新缓存，解码失败清缓存并抛错。
  - `save(_:)` 写入成功后直接使当前路径缓存条目失效（不尝试写后猜 `stat` 以免与外部跨进程并发替换竞态），下次 `load()` 仅解码一次后即继续命中缓存。
  - 提供内部只读解码计数器供单测精确验证 S1（500 节点测速期间解码次数 == 1）。

### 2. `ProxyGeoResolver.curlFetch` 非阻塞管道排空与超时收敛（P0-2）

- **决策**：在 `SafarierNetwork` 抽取共享内部辅助 `BoundedPipeSubprocessRunner`（复用并统一 `LocalNetworkExitIPProber.httpsGetBoundIPv4ViaCurl` 已验证的 POSIX `O_NONBLOCK` + `poll` + `read(fd)` + 单调时钟 `CLOCK_UPTIME_RAW` + `SIGTERM` → 150ms → `SIGKILL` + `waitUntilExit()` 流程）。
- `ProxyGeoResolver.resolve(...)` 默认 `timeout` 从 `4` 秒收敛至 `2.5` 秒（保持顺序探测）；`curlArguments(timeout:)` 增加 `--max-filesize 65536` 与 `--connect-timeout`（使用 `en_US_POSIX` 浮点格式化避免小数被 `Int` 截断，极小值夹紧至少 `0.1` 秒，同时同步更新 `ProxyGeoResolverTests.testCurlArgumentsAndEnvironmentAreIsolated`）。
- 启动后对称关闭父进程不使用的管道对端 fd（`input` 读端与 `output` 写端），`read(fd)` 发现总字节超过 `65536` 时立刻标超限、终止读循环并触发 `SIGTERM -> 150ms -> SIGKILL + waitUntilExit()`，返回 `nil` 顺延下一端点（覆盖 S4）。

### 3. 共享阻塞执行器迁出 Swift Concurrency 合作线程池（P1-3）

- **决策**：在 `SafarierCore` 新增 `CooperativePoolOffloader`（独立并发 `DispatchQueue` + `withCheckedThrowingContinuation` + 基于 `OSAllocatedUnfairLock` 的 `AtomicCancellationFlag`），统一供 `SafarierNetwork` 与 `Safarier` 复用（并可消除 `ManagerModel+LocalNetwork.swift` 中的重复私有实现）。
- **关键竞态修正**：在 GCD 线程中 `Task.isCancelled` 永远返回 `false`；因此为 `SingboxProcessManager.waitUntilReady` 增加默认参数 `isCancelled: () -> Bool = { Task.isCancelled }`，所有迁移点均通过传入 `flag.isCancelled` 闭包实现毫秒级协作取消：
  1. `ProxyConnectionTester.check`（单代理测速）：由 `Task.detached` 迁移至 `CooperativePoolOffloader.run`；
  2. `ProxyChainBuilder`（`checkLocal` 启动节点/链式代理）：由 `Task.detached` 迁移至 `CooperativePoolOffloader.run`；
  3. `NodeLatencyTester`：
     - `checkBatch` 启动阶段迁移至 `CooperativePoolOffloader.run`；
     - `runParallel` 的 `curl --parallel`（`--parallel-max` 封顶 `512`）通过 `AsyncThrowingStream` 将 GCD 阻塞轮询读结果流式推回调用方，保证全量 `await update(...)` 完成并清理 `sing-box` 进程与临时目录后才返回（保持 S2 与 `NodeLatencyBatchTests` 全部语义）；
     - 多 Mieru 节点通过窗口上限为 `8`（`maxConcurrentMieruTests = 8`）的 `withThrowingTaskGroup` 滑动入队执行；
  4. `ManagerModel.orphanCleanupTask`：保留 `Task<Void, Never>?` 句柄语义以兼容 `ManagerPerformanceTests`，内部通过 `CooperativePoolOffloader.run` 在独立并发队列执行 `reapOrphanIfIdle`；
  5. `StrictSignupAuditView.probeGeo`：两处 `Task.detached` 迁移至 `CooperativePoolOffloader.run`，且 `ProxyGeoResolver` 增加内部可取消入口支持提前中断 curl 子进程。

### 4. `ManagerModel` 后台异步刷新与防覆盖（P1-4）

- **决策**：保留同步 `reload()` 与 `refreshRunningState()` 供 `init`、显式保存及全部既有单测调用；新增 `reloadInBackground()` 与 `refreshRunningStateInBackground()` 供 `startMonitoring()` 的 2 秒 `Timer`、`NSApplication.didBecomeActiveNotification` 与 `ProfilesSyncNotification` 使用。
- **防覆盖契约**：`ManagerModel` 维护单调递增的 `reloadGeneration` 与 `runningStateGeneration`；每次同步 `reload()` / `refreshRunningState()` 或新一轮后台任务启动时均递增对应代次并取消在途后台任务，确保较早发起的后台快照在用户已编辑保存后回写时被直接丢弃（覆盖 S6）。抽离共享 `@MainActor` 差分更新方法 `applyReloadedSnapshot(...)`，同步与异步路径复用同一逻辑，数组/状态未变时不触发 `@Published` 赋值。

### 5. `ProxyRemoteTextFetcher.fetchTextDirect` 块流式读取（P2-5）

- **决策**：将 `RedirectValidatingDelegate` 扩展为同时遵守 `URLSessionDataDelegate` 的 `DirectFetchDelegate`，以 `session.dataTask(with: request)` 替代 `session.bytes(for:request, delegate:)`。
- **逐跳与限流保证**：
  - 在 `willPerformHTTPRedirection` 异步回调 `RemoteURLSafety.validateResolvedHostForDirectConnection` 验证每一跳 SSRF 与 DNS Rebinding（上限 5 跳）；
  - 在 `didReceive response` 复检 `response.url`（若与已检 URL 不同）、校验 `200...299` 状态码与 `expectedContentLength <= Int64(maxBytes)`；
  - 在 `didReceive data` 中以 `data.count > maxBytes - collected.count` 判断是否严格超限（允许恰好等于 `maxBytes` 字节通过，`maxBytes + 1` 立即取消任务并记录 `responseTooLarge(limit: maxBytes)`）；
  - 在 `didCompleteWithError` 按优先级输出 `blockedError` → 自定义终止错 → `CancellationError` → 底层错误或完整 `Data`，随后按原有 `decodeText` 解码（覆盖 S7）。

### 6. `ManagerModel` 高频动态探活状态拆分（P2-6）

- **决策**：提取 `@MainActor final class ManagerProbeState: ObservableObject`（含 `@Published var proxyTests`、`nodeTests`、`localNetworkExitIPs`、`isRefreshingLocalNetworks` 及查询 helper `nodeTestState` / `isTestingNodes` / `localNetworkExitIPState`），作为只读常量 `let probeState = ManagerProbeState()` 挂载于 `ManagerModel`。
- `ManagerModel` 移除这 4 个字段的 `@Published` 标记，保留同名计算属性与转发方法；仅需响应测速或本机出口 IP 变化的细粒度子视图改为 `@ObservedObject var probeState: ManagerProbeState`（覆盖 `NetworkResourcesView` 行内徽章、`ProxyViews` 连通性区域、`SubscriptionViews` 节点表与测速按钮、`NodePickerView`、`LocalNetworkOutboundView`、`ProfileDetailView` 离线提示条），侧边栏 `ManagerSidebarView` 与 `ProfileEditorView` 主体不订阅 `probeState`（覆盖 S8）。

### 7. 节点测速合帧与 `FontAllowlistPlanner` 私有磁盘缓存（P0-1 / P2-7）

- **合帧节流**：`ManagerModel+NetworkResources` 批次启动时构建 `[UUID: SubscriptionNode]` 字典；`receiveNodeTest` 先通过 `JSONDocumentStore` 缓存检查外部更改，并将结果写入每订阅专属的缓冲字典，启动 80ms 定时刷新任务；刷新时创建 `probeState.nodeTests` 局部副本批量写入后一次性赋值（单帧最多 1 次 `objectWillChange`）。整批结束时立刻 `flush`，`cancelNodeTests` 时立即取消计时器并物理清空缓冲区（覆盖 S3）。`SubscriptionDetailView.protocolCounts` 改为单趟字典统计。
- **字体磁盘缓存**：`FontAllowlistPlan` 遵循 `Codable`；缓存文件位于 `<SAFARIER_HOME>/cache/font-allowlist-v1.json`，外层校验 `(osBuildVersion, rootsFingerprint)`（`kern.osversion` + `operatingSystemVersionString` + 默认字体根目录及 `AssetsV2` 资产目录 `stat()` `(dev, ino, mtime)`），内层按规范排序后的 `languageKeys` 存储多环境映射（容量上限 32 组）。读写通过 `AdvisoryFileLock`（`.lock` 同在 `0700` 目录）与 `FileSystemSecurity.writePrivateAtomically`（`0700` 目录 + `0600` 原子替换）。传入自定义 `roots` 或 `assetRoots` 时自动跳过默认缓存，文件损坏或目录只读失败时安全自愈或降级，绝不阻塞启动（覆盖 S9）。

### 8. 并行开发文件所有权分片

- **分片 A（`SafarierCore` + `SafarierWebKit`）**：
  - 新增 `Sources/SafarierCore/CooperativePoolOffloader.swift`
  - 修改 `Sources/SafarierCore/JSONDocumentStore.swift`
  - 修改 `Sources/SafarierWebKit/FontAllowlistPlanner.swift`
  - 测试：`Tests/SafarierCoreTests/JSONDocumentStoreCacheTests.swift`（含 `CooperativePoolOffloader` 并发测试）、`Tests/SafarierWebKitTests/FontAllowlistPlannerTests.swift`
- **分片 B（`SafarierNetwork`）**：
  - 新增 `Sources/SafarierNetwork/BoundedPipeSubprocessRunner.swift`
  - 修改 `ProxyGeoResolver.swift`、`LocalNetworkExitIPProber.swift`、`SingboxProcessManager.swift`、`ProxyConnectionTester.swift`、`ProxyChainBuilder.swift`、`NodeLatencyTester.swift`、`ProxyRemoteTextFetcher.swift`
  - 测试：`ProxyGeoResolverTests.swift`、`NodeLatencyBatchTests.swift`、`ProxyRemoteTextFetcherTests.swift`、`ProxyConnectionTesterTests.swift`
- **分片 C（`Safarier` / `ManagerGUI`）**：
  - 新增 `Sources/Safarier/ManagerGUI/ManagerProbeState.swift`
  - 修改 `ManagerModel.swift`、`ManagerModel+NetworkResources.swift`、`ManagerModel+LocalNetwork.swift`、`SubscriptionViews.swift`、`StrictSignupAuditView.swift`、`NetworkResourcesView.swift`、`ProxyViews.swift`、`LocalNetworkOutboundView.swift`、`ProfileDetailView.swift`、`ProfileEditorView.swift`
  - 测试：`Tests/SafarierAppTests/ManagerPerformanceTests.swift`、`Tests/SafarierAppTests/NodeLatencyTests.swift`、`Tests/SafarierAppTests/ManagerProbeStateTests.swift`

### 9. 已定取舍

- 已定取舍：全量 7 项协同实施，P0/P1/P2 按推荐方案执行，保留同步 `reload()` / `refreshRunningState()` 与 `ManagerModel` 同名转发属性确保既有测试零破坏（依据：用户指令确认默认选项 A+A，见 `proposal.md`）。

## Risks / Trade-offs

- [跨分片编译依赖：分片 B 与分片 C 均依赖分片 A 在 `SafarierCore` 新增的 `CooperativePoolOffloader`] → 先与分片 B/C 约定固定公开接口签名或先行落地 `CooperativePoolOffloader.swift` 基线后再并行，或确保接口完全一致并在主代理阶段统一编译集成。
- [`ProxyGeoResolver.curlArguments` 新增 `--max-filesize` 与 `--connect-timeout` 后原有精确数组断言失败] → 已提前核对 `ProxyGeoResolverTests.testCurlArgumentsAndEnvironmentAreIsolated`，由分片 B 同步更新该测试断言以覆盖新参数与 2.5s 浮点格式。
- [80ms 节流合帧在测试刚收到部分回调时可能短暂停留在缓冲区] → 在 `cancelNodeTests` 立刻清空、批次完成立刻 `flush`，确保不出现延迟状态残留。
- [SwiftUI `@ObservedObject` 视图拆分遗漏导致部分界面不随 `probeState` 刷新] → 已全仓扫描 `proxyTests`、`nodeTests`、`localNetworkExitIPs`、`isRefreshingLocalNetworks`、`nodeTestState`、`isTestingNodes`、`localNetworkExitIPState` 所有调用点并全部纳入分片 C 视图改造清单。

## 方案自查

- 场景：共 10 条（S1–S10），定义于各能力 `specs/*/spec.md` 与用户验收清单
- 数量：已覆盖：S1（500 节点仅 1 次 JSON 解码）、S2（226 并发 barrier 与 >512 封顶 512）、S4（>64KB/128KB 超限截断）、S5（16 路并发与多 Mieru 8 路上限）、S6（100 环境轮询）、S7（4.9MB 通过与 5MB+1B 拦截）
- 内容：已覆盖：S1（外部 CLI 改盘立即失效）、S4（恶意劫持 HTML）、S7（逐跳 SSRF 与 DNS Rebinding 拦截）、S9（缓存损坏自愈、`0600` 权限与自定义测试 `roots` 隔离）
- 时序：已覆盖：S3（取消后立即重试清空合帧缓冲防污染）、S5（合作线程池不饥饿 <100ms 响应）、S6（连续 `didBecomeActive` 与编辑保存期间 `generation` 防旧快照覆盖）、S9（跨进程 `AdvisoryFileLock` 并发读写）
- 身份：已覆盖：S6（`runnerPID != getpid()` 隔离管理锁与 Runner 进程身份）、S8（`ManagerProbeState` 发布隔离不触发 `ManagerModel.objectWillChange`）、S9（测试自定义 `roots` 与宿主机用户缓存隔离）
- 失败：已覆盖：S4（超时与超限 `SIGTERM -> 150ms -> SIGKILL` + `waitUntilExit()` 回收顺延下跳）、S7（HTTP 错误与 `responseTooLarge` 与取消错误）、S9（缓存不可写或损坏降级重建不阻塞启动）、S10（零跳过全量 `swift test` 零警告通过）
- 待确认：无
