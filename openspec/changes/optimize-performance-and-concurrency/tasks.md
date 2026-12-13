# Tasks

## 1. 分片 A：`SafarierCore` 底座（阻塞调度器与文件指纹缓存）

- [x] 1.1 新增 `Sources/SafarierCore/CooperativePoolOffloader.swift`：实现独立并发 `DispatchQueue` + `withCheckedThrowingContinuation` + 基于 `OSAllocatedUnfairLock` 的 `AtomicCancellationFlag` 共享辅助（支持 `run` 抛错与不抛错重载），并在 `Tests/SafarierCoreTests/JSONDocumentStoreCacheTests.swift` 补齐取消信号与高并发防合作线程池饥饿单测，运行 `swift test --filter CooperativePoolOffloader` 通过（覆盖 S5 基础能力）
- [x] 1.2 更新 `Sources/SafarierCore/JSONDocumentStore.swift`：新增线程安全进程级内存快照缓存（按规范化路径与记录类型索引、`stat()` `(st_dev, st_ino, st_size, st_mtimespec, st_ctimespec)` 校验、容量上限 128、`ENOENT` 清缓存返回空、`save` 失效缓存及解码计数统计），并在 `Tests/SafarierCoreTests/JSONDocumentStoreCacheTests.swift` 验证未改盘零重解码、外部原子替换/覆写/删除立即失效，运行 `swift test --filter JSONDocumentStoreCacheTests` 与 `RecordRepositoryTests` 通过（覆盖 S1）

## 2. 分片 A：`SafarierWebKit` 字体白名单跨进程磁盘缓存

- [x] 2.1 更新 `Sources/SafarierWebKit/FontAllowlistPlanner.swift`：使 `FontAllowlistPlan` 遵循 `Codable`，实现 `<SAFARIER_HOME>/cache/font-allowlist-v1.json` 跨进程文件锁合并读写（`0700` 目录、`0600` 原子写入）、`(osBuildVersion, 字体目录与 AssetsV2 mtime 指纹, languageKeys)` 命中/失效判定、损坏自愈与只读安全降级，以及自定义 `roots`/`assetRoots` 自动绕过默认缓存；在 `Tests/SafarierWebKitTests/FontAllowlistPlannerTests.swift` 补齐 S9 回归用例（首次 `0600` 写盘、二次命中跳过全盘枚举、目录变更重建、损坏自愈、多语言合并与测试路径隔离），运行 `swift test --filter FontAllowlistPlannerTests` 通过（覆盖 S9）

## 3. 分片 B：`SafarierNetwork` 并发执行器、管道防死锁与块流式拉取

- [x] 3.1 新增 `Sources/SafarierNetwork/BoundedPipeSubprocessRunner.swift`（共享非阻塞 POSIX `poll` + `read(fd)` + 单调时钟截止时间 + 对称关 fd + `SIGTERM -> 150ms -> SIGKILL + waitUntilExit()`），复用至 `LocalNetworkExitIPProber.swift` 与 `ProxyGeoResolver.swift`；同步将 `ProxyGeoResolver.resolve` 默认单次超时收敛至 `2.5s`（保持顺序探测）、为 `curlArguments` 补齐 `--max-filesize 65536` 与 `--connect-timeout`（浮点秒格式化）并支持内部可取消传递，在 `Tests/SafarierNetworkTests/ProxyGeoResolverTests.swift` 更新参数断言并新增 >128KB 劫持响应不死锁无泄漏瞬断顺延测试（覆盖 S4）
- [x] 3.2 更新 `Sources/SafarierNetwork/SingboxProcessManager.swift`、`ProxyConnectionTester.swift`、`ProxyChainBuilder.swift` 与 `NodeLatencyTester.swift`：为 `waitUntilReady` 增加 `isCancelled` 协作参数；将代理测速、链路启动与节点批量测速全部迁出 Swift 合作线程池（`runParallel` 采用 GCD 阻塞轮询 + `AsyncThrowingStream` 流式推回）；将 `NodeLatencyTester` 的 `--parallel-max` 封顶至 `512`、多 Mieru 节点收敛至最多 `8` 路并发上限；在 `Tests/SafarierNetworkTests/` 补齐 S2（226 节点 barrier + >512 封顶 512）与 S5（16 路并发阻塞及 Mieru 8 路并发上限与无线程池饥饿）测试并运行通过（覆盖 S2、S5）
- [x] 3.3 更新 `Sources/SafarierNetwork/ProxyRemoteTextFetcher.swift`：将 `fetchTextDirect` 从 `session.bytes` 逐字节循环替换为基于 `URLSessionDataDelegate` 的块流式读取，保持逐跳 SSRF、DNS Rebinding、`200...299` 状态码、`maxBytes` 边界截断（4.9MB 通过、5MB+1B 拦截 `responseTooLarge`）、超时与取消语义，并在 `Tests/SafarierNetworkTests/ProxyRemoteTextFetcherTests.swift` 补齐大包边界回归测试并运行通过（覆盖 S7）

## 4. 分片 C：`ManagerGUI` 状态拆分、合帧与后台异步刷新

- [x] 4.1 新增 `Sources/Safarier/ManagerGUI/ManagerProbeState.swift` 并更新 `ManagerModel.swift` 与 `ManagerModel+LocalNetwork.swift`：将 `proxyTests`、`nodeTests`、`localNetworkExitIPs`、`isRefreshingLocalNetworks` 迁入 `ManagerProbeState`，在 `ManagerModel` 保留同名转发属性；保留同步 `reload()` / `refreshRunningState()` 并新增带 `generation` 防覆盖与增量赋值的 `reloadInBackground()` / `refreshRunningStateInBackground()` 挂载到 2 秒定时器、`didBecomeActiveNotification` 与 `ProfilesSyncNotification`；迁移 `orphanCleanupTask` 与 `ManagerModel+LocalNetwork` 复用 `CooperativePoolOffloader`
- [x] 4.2 更新 `Sources/Safarier/ManagerGUI/ManagerModel+NetworkResources.swift`、`StrictSignupAuditView.swift`、`SubscriptionViews.swift`、`NetworkResourcesView.swift`、`ProxyViews.swift`、`LocalNetworkOutboundView.swift`、`ProfileDetailView.swift`、`ProfileEditorView.swift`：批次测速预建 `[UUID: SubscriptionNode]` 字典并采用 80ms 节流合帧刷新（结束立即 flush、取消立即清空缓冲防污染）；`protocolCounts` 改为单趟计数；`StrictSignupAuditView.probeGeo` 迁出合作线程池；视图层按细粒度拆出仅订阅 `probeState` 的子视图
- [x] 4.3 更新并新增 `Tests/SafarierAppTests/ManagerPerformanceTests.swift`、`NodeLatencyTests.swift` 与 `ManagerProbeStateTests.swift`：覆盖 S1（500 节点测速期间 `subscriptions.json` 仅 1 次 JSON 解码）、S3（取消后立即重试不被旧缓冲污染）、S6（100 环境后台轮询与连续前台激活零重解码及 `generation` 防旧快照覆盖）、S8（更新 `probeState` 不触发 `ManagerModel.objectWillChange`），运行全部 `SafarierAppTests` 相关用例通过（覆盖 S1、S3、S6、S8）

## 5. 全量集成、安全红线检查与差量自审

- [x] 5.1 执行 `.agents/rules/safarier-pr-redlines.md` 全部检查项：扫描本次 diff 确认零明文私有符号、零新增 `WKUserScript`、代理 Fail-Closed、目录 `0700`/文件 `0600` 原子写入与多语言文案完整性（如未引入新可见文案也运行 `LocalizationCoverageTests` 核对）
- [x] 5.2 注入本机 `SAFARIER_SINGBOX=/Applications/Safarier.app/Contents/Helpers/sing-box SAFARIER_MIERU=/Applications/Safarier.app/Contents/Helpers/mieru` 运行全量 `swift test` 验证零编译警告、零跳过全通过（覆盖 S10），并由独立只读子代理执行 1 轮差量审查后交付验收
