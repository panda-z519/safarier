import XCTest
import SafarierCore
@testable import Safarier

/// 凭据绝不能发送到非录入目标服务器。
@MainActor
final class ProxyFormLoginTests: XCTestCase {
    private var root: URL!
    private var credentials: InMemoryCredentialStore!
    private var model: ManagerModel!
    private let saved = ProxySettings(name: "P", kind: .socks5, host: "192.0.2.1", port: 1080, username: "bob")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        credentials = InMemoryCredentialStore()
        model = ManagerModel(workspace: SafarierWorkspace(root: root), credentials: credentials)
        try model.saveProxy(saved, password: "old-secret", isNew: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func form(afterPasting line: String, typed password: String = "") throws -> ProxyFormLogin {
        var login = ProxyFormLogin(host: saved.host, username: saved.username)
        login.password = password
        if !password.isEmpty {
            login.passwordDidChange(forHost: saved.host)
        }
        login.fill(from: try XCTUnwrap(ProxyStringParser.parse(line)), previousHost: saved.host)
        return login
    }

    /// 模拟表单保存逻辑并返回最终保存在钥匙串里的密码。
    private func save(_ login: ProxyFormLogin, host: String) throws -> String? {
        var proxy = saved
        proxy.host = host
        proxy.username = login.isOn ? login.username : nil
        try model.saveProxy(
            proxy,
            password: try login.passwordToSave(forHost: host),
            isNew: false,
            allowExistingPassword: !login.requiresNewPassword(forHost: host)
        )
        return try credentials.password(forKey: proxy.credentialKey)
    }

    func testOtherServerWithoutLoginClearsTheLogin() throws {
        for typed in ["", "typed-secret"] {
            let login = try form(afterPasting: "192.0.2.2:8080", typed: typed)
            XCTAssertEqual([login.username, login.password], ["", ""])
            XCTAssertFalse(login.isOn)
            XCTAssertEqual(login.cleared, .login)
        }
        XCTAssertNil(try save(form(afterPasting: "192.0.2.2:8080"), host: "192.0.2.2"))
    }

    /// 密码留空通常表示保留旧密码，但更换服务器或用户名后绝不能沿用旧密码。
    func testOtherServerOrUserWithoutPasswordNeedsANewOne() throws {
        for line in ["alice@192.0.2.2:8080", "bob@192.0.2.2:8080", "alice@192.0.2.1:1080"] {
            var login = try form(afterPasting: line, typed: "typed-secret")
            XCTAssertEqual(login.password, "", line)
            XCTAssertEqual(login.cleared, .password, line)
            XCTAssertThrowsError(try save(login, host: "192.0.2.2"), line)
            XCTAssertEqual(try credentials.password(forKey: saved.credentialKey), "old-secret", line)
            login.password = "new-secret"
            XCTAssertEqual(try login.passwordToSave(), "new-secret", line)
        }
    }

    func testEmptyingAPastedPasswordOrTurningTheLoginOnAgainDoesNotBringTheOldOneBack() throws {
        var login = try form(afterPasting: "bob:pasted@192.0.2.2:8080")
        XCTAssertNil(login.cleared)
        XCTAssertEqual(login.password, "pasted")
        login.password = ""
        XCTAssertThrowsError(try login.passwordToSave())

        login = try form(afterPasting: "192.0.2.2:8080")
        (login.isOn, login.username) = (true, "bob")
        XCTAssertThrowsError(try login.passwordToSave())
    }

    func testSameServerAndTypingKeepTheLogin() throws {
        for line in ["192.0.2.1:9090", "bob@192.0.2.1:9090"] {
            let login = try form(afterPasting: line, typed: "typed-secret")
            XCTAssertEqual([login.username, login.password], ["bob", "typed-secret"], line)
            XCTAssertNil(login.cleared, line)
        }
        XCTAssertEqual(try save(form(afterPasting: "192.0.2.1:9090"), host: "192.0.2.1"), "old-secret")
        // 表单字段本身为纯值类型；手动改用户名时保留用户正在输入的新密码。
        var typed = ProxyFormLogin(host: saved.host, username: "bob")
        typed.password = "typed-secret"
        typed.passwordDidChange(forHost: saved.host)
        typed.username = "alice"
        typed.usernameDidChange(to: "alice")
        XCTAssertEqual(try typed.passwordToSave(forHost: saved.host), "typed-secret")
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: "192.0.2.2:808", newValue: "192.0.2.2:8080"))
    }

    func testManualHostEditOrPlainDomainPasteBlocksOldPasswordAndClearsTypedPassword() throws {
        // 1. 编辑已有代理手动改址且密码留空，必须拦截并抛出 passwordForChangedLogin。
        var edited = ProxyFormLogin(host: saved.host, username: saved.username)
        edited.hostDidChange(to: "192.0.2.2")
        XCTAssertTrue(edited.requiresNewPassword(forHost: "192.0.2.2"))
        XCTAssertEqual(edited.cleared, .password)
        XCTAssertThrowsError(try save(edited, host: "192.0.2.2")) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }
        XCTAssertEqual(try credentials.password(forKey: saved.credentialKey), "old-secret")

        // 2. 粘贴纯域名（不带端口，parseForAutoFill 返回 nil）时，已填密码被清空且不能复用旧密码。
        XCTAssertNil(ProxyStringParser.parseForAutoFill(oldValue: saved.host, newValue: "evil.example.com"))
        var pastedDomain = ProxyFormLogin(host: saved.host, username: saved.username)
        pastedDomain.password = "typed-for-old-host"
        pastedDomain.passwordDidChange(forHost: saved.host)
        pastedDomain.hostDidChange(to: "evil.example.com")
        XCTAssertEqual(pastedDomain.password, "")
        XCTAssertEqual(pastedDomain.cleared, .password)
        XCTAssertThrowsError(try pastedDomain.passwordToSave(forHost: "evil.example.com")) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }

        // 3. 即使未先触发 onChange，提交期按规范化 host 比对原记录同样强制拦截。
        let directCheck = ProxyFormLogin(host: saved.host, username: saved.username)
        XCTAssertThrowsError(try directCheck.passwordToSave(forHost: "evil.example.com")) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }

        // 4. 仅大小写或 IPv6 方括号差异属于同一主机，允许保留原密码。
        var v6 = ProxyFormLogin(host: "2001:db8::1", username: "bob")
        v6.hostDidChange(to: " [2001:DB8::1] ")
        XCTAssertFalse(v6.requiresNewPassword(forHost: "[2001:DB8::1]"))
        XCTAssertNil(try v6.passwordToSave(forHost: "[2001:DB8::1]"))
    }

    func testManualUsernameChangeWithoutPasswordRequiresNewPassword() throws {
        var login = ProxyFormLogin(host: saved.host, username: saved.username)
        login.username = "alice"
        login.usernameDidChange(to: "alice")
        XCTAssertTrue(login.requiresNewPassword(forHost: saved.host))
        XCTAssertThrowsError(try save(login, host: saved.host)) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }
        XCTAssertEqual(try credentials.password(forKey: saved.credentialKey), "old-secret")

        // 即使跳过 usernameDidChange，直接提交变更后的用户名也必须被拦截。
        var direct = ProxyFormLogin(host: saved.host, username: saved.username)
        direct.username = "charlie"
        XCTAssertTrue(direct.requiresNewPassword(forHost: saved.host))
        XCTAssertThrowsError(try direct.passwordToSave(forHost: saved.host)) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }

        // 填写新密码后可保存并更新钥匙串。
        login.password = "new-secret"
        login.passwordDidChange(forHost: saved.host)
        XCTAssertEqual(try save(login, host: saved.host), "new-secret")
    }

    func testNewFormTracksOwnerHostAndClearsPasswordWhenHostChanges() throws {
        // 1. 新建表单在 192.0.2.1 下填了密码，手动改址或粘贴纯域名必须清空旧密码并拦截跨主机串发。
        var created = ProxyFormLogin(host: nil, username: nil)
        created.isOn = true
        created.username = "bob"
        created.password = "new-typed-secret"
        created.passwordDidChange(forHost: "192.0.2.1")
        XCTAssertEqual(created.ownerHost, "192.0.2.1")
        // 即使绕过 hostDidChange，提交给其他主机也会被 ownerHost 拦截。
        XCTAssertThrowsError(try created.passwordToSave(forHost: "192.0.2.2")) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }
        created.hostDidChange(to: "evil.example.com")
        XCTAssertEqual(created.password, "")
        XCTAssertEqual(created.cleared, .password)
        XCTAssertNil(created.ownerHost)

        // 在新主机重新输入密码后，ownerHost 绑定到新主机并可正常保存。
        created.password = "fresh-for-evil"
        created.passwordDidChange(forHost: "evil.example.com")
        XCTAssertEqual(created.ownerHost, "evil.example.com")
        XCTAssertNil(created.cleared)
        XCTAssertEqual(try created.passwordToSave(forHost: "evil.example.com"), "fresh-for-evil")

        // 2. 新建表单粘贴带密码代理后，先清空 host 再粘贴另一台无认证代理（previousHost == nil），仍靠 ownerHost 清除旧登录态。
        var pasted = ProxyFormLogin(host: nil, username: nil)
        pasted.fill(from: try XCTUnwrap(ProxyStringParser.parse("bob:pasted@192.0.2.1:1080")), previousHost: nil)
        XCTAssertEqual(pasted.ownerHost, "192.0.2.1")
        pasted.hostDidChange(to: "")
        pasted.fill(from: try XCTUnwrap(ProxyStringParser.parse("192.0.2.2:8080")), previousHost: nil)
        XCTAssertFalse(pasted.isOn)
        XCTAssertEqual(pasted.username, "")
        XCTAssertEqual(pasted.password, "")
        XCTAssertEqual(pasted.cleared, .login)
    }

    func testNewFormPasswordBeforeHostBindsOwnerHostAndClearsOnHostChange() throws {
        // 新建表单在 host 为空时先填密码，此时尚无归属主机；随后填首个 host 自动绑定 ownerHost，再改 host 触发清空与拦截。
        var created = ProxyFormLogin(host: nil, username: nil)
        created.isOn = true
        created.username = "bob"
        created.password = "entered-before-host"
        created.passwordDidChange(forHost: "")
        XCTAssertNil(created.ownerHost)

        created.hostDidChange(to: "192.0.2.1")
        XCTAssertEqual(created.ownerHost, "192.0.2.1")
        XCTAssertEqual(created.password, "entered-before-host")
        XCTAssertNil(created.cleared)
        XCTAssertEqual(try created.passwordToSave(forHost: "192.0.2.1"), "entered-before-host")

        // 即使未触发 hostDidChange，直接提交到另一台主机也必须被 ownerHost 拦截。
        XCTAssertThrowsError(try created.passwordToSave(forHost: "192.0.2.2")) { error in
            guard case ProxyManagementError.passwordForChangedLogin = error else {
                return XCTFail("期望 passwordForChangedLogin，实际得到 \(error)")
            }
        }

        // 触发改 host 后，旧密码立即清空，不会携带旧密码提交，且需重新填写新密码。
        created.hostDidChange(to: "192.0.2.2")
        XCTAssertEqual(created.password, "")
        XCTAssertEqual(created.cleared, .password)
        XCTAssertNil(created.ownerHost)
        XCTAssertTrue(created.requiresNewPassword(forHost: "192.0.2.2"))
        XCTAssertNil(try created.passwordToSave(forHost: "192.0.2.2"))
    }
}
