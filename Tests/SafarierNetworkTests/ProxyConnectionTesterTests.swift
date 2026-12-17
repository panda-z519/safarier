import Foundation
import os
import XCTest
import SafarierCore
@testable import SafarierNetwork

@MainActor
final class ProxyConnectionTesterTests: XCTestCase {
    func testBothProtocolsUseAuthenticatedTunnelDespiteNoProxyEnvironment() async throws {
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        let previous = ProcessInfo.processInfo.environment["NO_PROXY"]
        setenv("NO_PROXY", "*", 1)
        defer { if let previous { setenv("NO_PROXY", previous, 1) } else { unsetenv("NO_PROXY") } }
        for kind in ProxyKind.allCases {
            let result = try await fixture.check(kind, password: "test-secret")
            XCTAssertEqual(result.exitIP, "203.0.113.7")
            XCTAssertGreaterThan(result.duration, 0)
        }
        let requests = try String(contentsOf: fixture.root.appendingPathComponent("proxy-requests"), encoding: .utf8)
        XCTAssertTrue(requests.contains("http authenticated"))
        XCTAssertTrue(requests.contains("socks authenticated"))
    }

    func testAuthenticationFailureDoesNotReachTargetOrFallBackDirect() async throws {
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        for kind in ProxyKind.allCases {
            do {
                _ = try await fixture.check(kind, password: "wrong")
                XCTFail("错误密码不能测试成功")
            } catch let error as ProxyConnectionError {
                switch (kind, error) {
                case (.httpConnect, .authentication), (.socks5, .handshake): break
                default: XCTFail("错误分类不正确：\(error)")
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("target-requests").path))
    }

    func testRejectsUntrustedCertificateAndInvalidExitIP() async throws {
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        do {
            _ = try await fixture.check(.httpConnect, trusted: false)
            XCTFail("不能绕过证书校验")
        } catch let error as ProxyConnectionError {
            guard case .tls = error else { return XCTFail("预期 TLS 错误：\(error)") }
        }
        do {
            _ = try await fixture.check(.socks5, path: "invalid")
            XCTFail("无效 IP 不能显示为成功")
        } catch let error as ProxyConnectionError {
            guard case .invalidResponse = error else { return XCTFail("预期响应错误：\(error)") }
        }
    }

    func testTargetErrorTimeoutAndCancellation() async throws {
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        do {
            _ = try await fixture.check(.httpConnect, path: "status")
            XCTFail("HTTP 503 不能显示成功")
        } catch let error as ProxyConnectionError {
            guard case .http(503) = error else { return XCTFail("预期 HTTP 错误：\(error)") }
        }
        do {
            _ = try await fixture.check(.socks5, path: "stall", timeout: 0.2)
            XCTFail("应当超时")
        } catch let error as ProxyConnectionError {
            guard case .timeout = error else { return XCTFail("预期超时：\(error)") }
        }
        let task = Task { try await fixture.check(.httpConnect, path: "stall") }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后不能返回成功")
        } catch is CancellationError { XCTAssertTrue(task.isCancelled) }
    }

    func testTwoHopChainsAuthenticateAndStopWhenEitherHopFails() async throws {
        guard SingboxProcessManager.locateExecutable() != nil else { throw XCTSkip("本机没有 sing-box") }
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        let previous = ProcessInfo.processInfo.environment["NO_PROXY"]
        setenv("NO_PROXY", "*", 1)
        defer { if let previous { setenv("NO_PROXY", previous, 1) } else { unsetenv("NO_PROXY") } }
        for entry in ProxyKind.allCases {
            for exit in ProxyKind.allCases {
                let result = try await fixture.checkChain(entry: entry, exit: exit)
                XCTAssertEqual(result.exitIP, "203.0.113.7")
            }
        }
        let entries = try String(contentsOf: fixture.root.appendingPathComponent("entry-requests"), encoding: .utf8)
        XCTAssertTrue(entries.contains("http exit.invalid"))
        XCTAssertTrue(entries.contains("socks exit.invalid"))
        let targetBefore = try Data(contentsOf: fixture.root.appendingPathComponent("target-requests"))
        for offline in ["entry-offline", "exit-offline"] {
            let marker = fixture.root.appendingPathComponent(offline)
            try Data().write(to: marker)
            do {
                _ = try await fixture.checkChain(entry: .socks5, exit: .httpConnect)
                XCTFail("任一跳失败都不能绕过链路")
            } catch { }
            try FileManager.default.removeItem(at: marker)
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("target-requests")), targetBefore)
        }
        do {
            _ = try await fixture.checkChain(entry: .socks5, exit: .httpConnect, path: "stall", timeout: 0.2)
            XCTFail("链路测试应当超时")
        } catch let error as ProxyConnectionError {
            guard case .timeout = error else { return XCTFail("预期超时：\(error)") }
        }
        let task = Task { try await fixture.checkChain(entry: .socks5, exit: .httpConnect, path: "stall") }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消链路测试后不能成功")
        } catch is CancellationError { XCTAssertTrue(task.isCancelled) }
    }

    /// S5：同时发起 16 路以上阻塞代理测试期间，Swift Concurrency 合作线程池上的独立异步任务必须能在 100ms 内完成调度响应。
    func testConcurrentBlockingChecksDoNotStarveSwiftConcurrencyCooperativePool() async throws {
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        let stallPort = try XCTUnwrap(fixture.ports["stall-http"])
        let targetPort = try XCTUnwrap(fixture.ports["https"])
        let target = URL(string: "https://localhost:\(targetPort)/trace")!
        let certificate = fixture.root.appendingPathComponent("cert.pem")
        let proxy = ProxySettings(name: "Stall", kind: .httpConnect, host: "127.0.0.1", port: stallPort, username: "test-user")

        let blockingTasks = (0..<16).map { _ in
            Task {
                try await ProxyConnectionTester.check(
                    proxy: proxy,
                    password: "test-secret",
                    target: target,
                    certificate: certificate,
                    timeout: 4
                )
            }
        }
        defer {
            for task in blockingTasks { task.cancel() }
        }

        // 留出足够时间确保 16 路阻塞请求全部进入后台等待循环。
        try await Task.sleep(for: .milliseconds(120))

        for round in 0..<4 {
            let scheduledAt = ContinuousClock.now
            let ping = Task.detached(priority: .userInitiated) {
                await Task.yield()
                return true
            }
            let ok = await ping.value
            let elapsed = scheduledAt.duration(to: .now)
            XCTAssertTrue(ok)
            XCTAssertLessThan(
                elapsed,
                .milliseconds(100),
                "第 \(round) 轮独立异步任务调度耗时过长（\(elapsed)），疑似合作线程池发生饥饿"
            )
        }

        for task in blockingTasks {
            task.cancel()
        }
        for task in blockingTasks {
            do {
                _ = try await task.value
                XCTFail("已取消的阻塞代理测试不能成功返回")
            } catch is CancellationError {
            } catch {
                XCTFail("取消后预期 CancellationError，实际：\(error)")
            }
        }
    }

    func testSingleHopCheckPassthroughWithoutTunnelOrAllowRelayOrExemptHostDoesNotLaunchSingbox() async throws {
        let fixture = try HTTPSProxyFixture()
        defer { fixture.stop() }
        let socksPort = try XCTUnwrap(fixture.ports["socks"])
        let targetPort = try XCTUnwrap(fixture.ports["https"])
        let target = URL(string: "https://localhost:\(targetPort)/trace")!
        let certificate = fixture.root.appendingPathComponent("cert.pem")
        let proxy = ProxySettings(name: "Loopback", kind: .socks5, host: "127.0.0.1", port: socksPort, username: "test-user")
        // 传入不存在的 sing-box 路径，确保任何误触发托管 sing-box 的分支都会立刻暴露失败。
        let missingExecutable = URL(fileURLWithPath: "/nonexistent/safarier-sing-box-\(UUID().uuidString)")

        let noTunnelSnapshot = NetworkStateSnapshot(
            primaryInterface: "en0",
            primaryServiceID: "svc-wifi",
            serviceOrder: ["svc-wifi"],
            services: [
                NetworkServiceState(
                    id: "svc-wifi",
                    interfaceName: "en0",
                    displayName: "Wi-Fi",
                    kind: .wifi,
                    ipv4Addresses: ["192.168.1.25"],
                    router: "192.168.1.1",
                    dnsServers: ["223.5.5.5"]
                )
            ],
            hasActiveTunnel: false,
            hasActiveSystemProxy: false
        )
        let tunOnlySnapshot = NetworkStateSnapshot(
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun",
            serviceOrder: ["svc-tun"],
            services: [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ],
            hasActiveTunnel: true,
            hasActiveSystemProxy: false
        )

        // 1. 无活跃 TUN：走直连 curl
        let noTunnelResult = try await ProxyConnectionTester.check(
            proxy: proxy,
            password: "test-secret",
            target: target,
            certificate: certificate,
            timeout: 5,
            executableURL: missingExecutable,
            hostVPNPolicy: .bypassWhenTunnelActive,
            underlayDecisionProvider: { policy, hosts in
                try HostNetworkUnderlayResolver.resolve(
                    policy: policy,
                    snapshot: noTunnelSnapshot,
                    targetHosts: hosts,
                    useCache: false
                )
            }
        )
        XCTAssertEqual(noTunnelResult.exitIP, "203.0.113.7")

        // 2. 允许经本机 VPN 中转：即使存在活跃 TUN 也走直连 curl
        let allowRelayResult = try await ProxyConnectionTester.check(
            proxy: proxy,
            password: "test-secret",
            target: target,
            certificate: certificate,
            timeout: 5,
            executableURL: missingExecutable,
            hostVPNPolicy: .allowRelay,
            underlayDecisionProvider: { policy, hosts in
                try HostNetworkUnderlayResolver.resolve(
                    policy: policy,
                    snapshot: tunOnlySnapshot,
                    targetHosts: hosts,
                    useCache: false
                )
            }
        )
        XCTAssertEqual(allowRelayResult.exitIP, "203.0.113.7")

        // 3. 活跃 TUN + 默认绕过策略，但目标为 127.0.0.1 回环豁免主机：不启动 sing-box，直接走直连 curl
        let exemptResult = try await ProxyConnectionTester.check(
            proxy: proxy,
            password: "test-secret",
            target: target,
            certificate: certificate,
            timeout: 5,
            executableURL: missingExecutable,
            hostVPNPolicy: .bypassWhenTunnelActive,
            underlayDecisionProvider: { policy, hosts in
                try HostNetworkUnderlayResolver.resolve(
                    policy: policy,
                    snapshot: tunOnlySnapshot,
                    targetHosts: hosts,
                    useCache: false
                )
            }
        )
        XCTAssertEqual(exemptResult.exitIP, "203.0.113.7")
    }

    func testSingleHopCheckFailsClosedWhenTunnelActiveAndNoPhysicalInterface() async {
        let proxy = ProxySettings(name: "Public SOCKS", kind: .socks5, host: "proxy.example.com", port: 1080)
        let tunOnlySnapshot = NetworkStateSnapshot(
            primaryInterface: "utun4",
            primaryServiceID: "svc-tun",
            serviceOrder: ["svc-tun"],
            services: [
                NetworkServiceState(
                    id: "svc-tun",
                    interfaceName: "utun4",
                    displayName: "Clash TUN",
                    ipv4Addresses: ["198.18.0.1"]
                )
            ],
            hasActiveTunnel: true,
            hasActiveSystemProxy: false
        )
        let missingExecutable = URL(fileURLWithPath: "/nonexistent/safarier-sing-box-\(UUID().uuidString)")

        do {
            _ = try await ProxyConnectionTester.check(
                proxy: proxy,
                password: nil,
                target: URL(string: "https://localhost:443/trace")!,
                certificate: nil,
                timeout: 2,
                executableURL: missingExecutable,
                hostVPNPolicy: .bypassWhenTunnelActive,
                underlayDecisionProvider: { policy, hosts in
                    try HostNetworkUnderlayResolver.resolve(
                        policy: policy,
                        snapshot: tunOnlySnapshot,
                        targetHosts: hosts,
                        useCache: false
                    )
                }
            )
            XCTFail("活跃 TUN 且无在线物理网卡时必须 Fail-Closed 抛错")
        } catch let error as LocalNetworkDirectError {
            XCTAssertEqual(error, .noPhysicalInterface)
        } catch {
            XCTFail("预期 LocalNetworkDirectError.noPhysicalInterface，实际：\(error)")
        }
    }

    func testSingleHopCheckEntersManagedSingboxPathWhenTunnelActiveAndPublicHost() async {
        let proxy = ProxySettings(
            name: "Public HTTP",
            kind: .httpConnect,
            host: "proxy.example.com",
            port: 8080,
            username: "alice"
        )
        let missingExecutable = URL(fileURLWithPath: "/nonexistent/safarier-sing-box-\(UUID().uuidString)")
        let observedHosts = OSAllocatedUnfairLock<[String]>(initialState: [])

        do {
            _ = try await ProxyConnectionTester.check(
                proxy: proxy,
                password: "secret",
                target: URL(string: "https://localhost:443/trace")!,
                certificate: nil,
                timeout: 2,
                executableURL: missingExecutable,
                hostVPNPolicy: .bypassWhenTunnelActive,
                underlayDecisionProvider: { _, hosts in
                    observedHosts.withLock { $0 = hosts }
                    return .bindPhysical(
                        SingboxUnderlay(
                            interfaceName: "en0",
                            dnsServer: "223.5.5.5",
                            displayName: "Wi-Fi",
                            serviceID: "svc-wifi"
                        )
                    )
                }
            )
            XCTFail("缺少 sing-box 可执行文件时应 Fail-Closed 报错，绝不能回退直连")
        } catch let error as SingboxProcessError {
            XCTAssertEqual(error, .executableNotFound(missingExecutable))
        } catch {
            XCTFail("预期 SingboxProcessError.executableNotFound，实际：\(error)")
        }

        XCTAssertEqual(observedHosts.withLock { $0 }, ["proxy.example.com"])
    }

    func testSingleHopCheckValidatesProxyAndPasswordBeforeUnderlayResolution() async {
        let proxy = ProxySettings(
            name: "Missing Secret",
            kind: .socks5,
            host: "proxy.example.com",
            port: 1080,
            username: "alice"
        )
        let decisionCalled = OSAllocatedUnfairLock(initialState: false)

        do {
            _ = try await ProxyConnectionTester.check(
                proxy: proxy,
                password: nil,
                target: URL(string: "https://localhost:443/trace")!,
                certificate: nil,
                timeout: 2,
                underlayDecisionProvider: { _, _ in
                    decisionCalled.withLock { $0 = true }
                    return .passthrough(reason: .noActiveTunnel)
                }
            )
            XCTFail("缺少密码时必须优先抛出 missingPassword")
        } catch let error as ProxyConnectionError {
            guard case .missingPassword = error else {
                return XCTFail("预期 missingPassword，实际：\(error)")
            }
        } catch {
            XCTFail("预期 ProxyConnectionError.missingPassword，实际：\(error)")
        }

        XCTAssertFalse(decisionCalled.withLock { $0 })
    }
}

/// 只连接本机：临时 CA、HTTPS 目标及 HTTP/SOCKS5 认证代理，不修改系统证书或使用公网服务。
@MainActor
final class HTTPSProxyFixture {
    let root: URL
    let process = Process()
    let ports: [String: Int]

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let script = root.appendingPathComponent("fixture.py")
            try Self.script.write(to: script, atomically: true, encoding: .utf8)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, root.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let ready = root.appendingPathComponent("ports.json")
            let deadline = Date().addingTimeInterval(10)
            while process.isRunning, !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            ports = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: ready))
        } catch {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func check(_ kind: ProxyKind, password: String = "test-secret", path: String = "trace", trusted: Bool = true, timeout: TimeInterval = 5) async throws -> ProxyConnectionResult {
        let port = try XCTUnwrap(ports[kind == .socks5 ? "socks" : "http"])
        let targetPort = try XCTUnwrap(ports["https"])
        let proxy = ProxySettings(name: "Fixture", kind: kind, host: "127.0.0.1", port: port, username: "test-user")
        return try await ProxyConnectionTester.check(
            proxy: proxy, password: password, target: URL(string: "https://localhost:\(targetPort)/\(path)")!,
            certificate: trusted ? root.appendingPathComponent("cert.pem") : nil, timeout: timeout
        )
    }

    func checkChain(entry entryKind: ProxyKind, exit exitKind: ProxyKind, path: String = "trace", timeout: TimeInterval = 5) async throws -> ProxyConnectionResult {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace"))
        let credentials = InMemoryCredentialStore()
        let entry = ProxySettings(name: "Entry", kind: entryKind, host: "127.0.0.1", port: try XCTUnwrap(ports[entryKind == .socks5 ? "entry-socks" : "entry-http"]), username: "test-user")
        try workspace.proxies.insert(entry)
        let exit = ProxySettings(name: "Exit", kind: exitKind, host: "exit.invalid", port: try XCTUnwrap(ports[exitKind == .socks5 ? "socks" : "http"]), username: "test-user", upstream: .proxy(entry.id))
        try credentials.setPassword("test-secret", forKey: entry.credentialKey)
        try credentials.setPassword("test-secret", forKey: exit.credentialKey)
        let chain = try XCTUnwrap(ProxyChainBuilder.resolve(exit, in: workspace, credentials: credentials))
        let target = URL(string: "https://localhost:\(try XCTUnwrap(ports["https"]))/\(path)")!
        let certificate = root.appendingPathComponent("cert.pem")
        return try await ProxyConnectionTester.check(chain: chain) { local, password in
            try await ProxyConnectionTester.check(proxy: local, password: password, target: target, certificate: certificate, timeout: timeout)
        }
    }

    func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: root)
    }

    private static let script = #"""
import base64,http.server,json,pathlib,select,signal,socket,socketserver,ssl,subprocess,sys,threading,time
root=pathlib.Path(sys.argv[1])
(root/'cert.cnf').write_text('[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost\nbasicConstraints=critical,CA:TRUE\n')
subprocess.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1','-keyout',str(root/'key.pem'),'-out',str(root/'cert.pem'),'-config',str(root/'cert.cnf')],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=8)
def record(file,text):
    with (root/file).open('a') as f:f.write(text+'\n')
class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        record('target-requests',self.path)
        if self.path=='/barrier':
            deadline=time.monotonic()+5
            while not (root/'barrier-release').exists() and time.monotonic()<deadline:time.sleep(0.01)
        if self.path=='/stall':time.sleep(4)
        body=b'ip=invalid\n' if self.path=='/invalid' else b'ip=203.0.113.7\n'
        self.send_response(503 if self.path=='/status' else 200)
        self.send_header('Content-Length',str(len(body)));self.end_headers()
        try:self.wfile.write(body)
        except OSError:pass
    def log_message(self,*args):pass
class PageServer(http.server.ThreadingHTTPServer):
    request_queue_size=512
    # TLS handshakes belong in workers so a pending client cannot block the accept loop.
    def finish_request(self,request,address):
        with context.wrap_socket(request,server_side=True) as connection:self.RequestHandlerClass(connection,address,self)
page=PageServer(('127.0.0.1',0),Page)
context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);context.load_cert_chain(root/'cert.pem',root/'key.pem')
threading.Thread(target=page.serve_forever,daemon=True).start()
def readn(s,n):
    data=b''
    while len(data)<n:
        part=s.recv(n-len(data))
        if not part:raise EOFError()
        data+=part
    return data
def readable(connections):
    pending=[s for s in connections if isinstance(s,ssl.SSLSocket) and s.pending()]
    return pending or select.select(connections,[],[],6)[0]
class Proxy(socketserver.BaseRequestHandler):
    def setup(self):
        if getattr(self.server,'tls',False):self.request=context.wrap_socket(self.request,server_side=True)
    def handle(self):
        if (root/'exit-offline').exists():return
        if getattr(self.server,'stall',False):time.sleep(4);return
        s=self.request;s.settimeout(6)
        try:
            if self.server.kind=='http':
                head=b''
                while not head.endswith(b'\r\n\r\n'):head+=readn(s,1)
                expected=b'proxy-authorization: basic '+base64.b64encode(b'test-user:test-secret')
                if expected.lower() not in head.lower():
                    s.sendall(b'HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');return
                assert head.startswith(('CONNECT localhost:'+str(page.server_port)+' ').encode())
                s.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
            else:
                version,count=readn(s,2);methods=readn(s,count);assert version==5 and 2 in methods
                s.sendall(b'\x05\x02');version,n=readn(s,2);user=readn(s,n);password=readn(s,readn(s,1)[0])
                if user!=b'test-user' or password!=b'test-secret':s.sendall(b'\x01\x01');return
                s.sendall(b'\x01\x00');version,command,_,typ=readn(s,4);assert command==1 and typ==3
                host=readn(s,readn(s,1)[0]);port=int.from_bytes(readn(s,2),'big');assert host==b'localhost' and port==page.server_port
                s.sendall(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
            record('proxy-requests',self.server.kind+' authenticated')
            with socket.create_connection(('127.0.0.1',page.server_port)) as upstream:
                while True:
                    ready=readable([s,upstream])
                    if not ready:return
                    for source in ready:
                        data=source.recv(65536)
                        if not data:return
                        (upstream if source is s else s).sendall(data)
        except (OSError,EOFError):pass
class Server(socketserver.ThreadingTCPServer):
    daemon_threads=True
    request_queue_size=512
ports={'https':page.server_port}
for kind in ['http','socks']:
    server=Server(('127.0.0.1',0),Proxy);server.kind=kind;ports[kind]=server.server_address[1]
    threading.Thread(target=server.serve_forever,daemon=True).start()
server=Server(('127.0.0.1',0),Proxy);server.kind='http';server.stall=True;ports['stall-http']=server.server_address[1]
threading.Thread(target=server.serve_forever,daemon=True).start()
server=Server(('127.0.0.1',0),Proxy);server.kind='http';server.tls=True;ports['https-proxy']=server.server_address[1]
threading.Thread(target=server.serve_forever,daemon=True).start()
class Entry(Proxy):
    def handle(self):
        if (root/'entry-offline').exists():return
        s=self.request;s.settimeout(6)
        try:
            if self.server.kind=='http':
                head=b''
                while not head.endswith(b'\r\n\r\n'):head+=readn(s,1)
                expected=b'proxy-authorization: basic '+base64.b64encode(b'test-user:test-secret')
                assert expected.lower() in head.lower()
                command,destination,_=head.split(b'\r\n',1)[0].split(b' ')
                assert command==b'CONNECT'
                host,port=destination.rsplit(b':',1);port=int(port)
            else:
                version,count=readn(s,2);methods=readn(s,count);assert version==5 and 2 in methods
                s.sendall(b'\x05\x02');version,n=readn(s,2);user=readn(s,n);password=readn(s,readn(s,1)[0])
                assert user==b'test-user' and password==b'test-secret'
                s.sendall(b'\x01\x00');version,command,_,typ=readn(s,4);assert command==1 and typ==3
                host=readn(s,readn(s,1)[0]);port=int.from_bytes(readn(s,2),'big')
            # 此域名只在前置代理中识别，本机 DNS 无法解析。
            assert host==b'exit.invalid' and port in [ports['http'],ports['socks']]
            record('entry-requests',self.server.kind+' '+host.decode())
            with socket.create_connection(('127.0.0.1',port)) as upstream:
                s.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n' if self.server.kind=='http' else b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
                while True:
                    ready=readable([s,upstream])
                    if not ready:return
                    for source in ready:
                        data=source.recv(65536)
                        if not data:return
                        (upstream if source is s else s).sendall(data)
        except (OSError,EOFError,AssertionError):pass
for kind in ['http','socks']:
    server=Server(('127.0.0.1',0),Entry);server.kind=kind;ports['entry-'+kind]=server.server_address[1]
    threading.Thread(target=server.serve_forever,daemon=True).start()
server=Server(('127.0.0.1',0),Entry);server.kind='http';server.tls=True;ports['entry-https']=server.server_address[1]
threading.Thread(target=server.serve_forever,daemon=True).start()
(root/'ports.tmp').write_text(json.dumps(ports));(root/'ports.tmp').rename(root/'ports.json')
signal.pause()
"""#
}
