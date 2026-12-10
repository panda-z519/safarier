import CryptoKit
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SafarierCore

final class UpdateCheckerTests: XCTestCase {
    func testVersionParsingAcceptsPrefixAndPadding() {
        XCTAssertEqual(SemanticVersion("1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("v1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("V2.0"), SemanticVersion(major: 2))
        XCTAssertEqual(SemanticVersion(" 3 "), SemanticVersion(major: 3))
        XCTAssertEqual(
            SemanticVersion("1.2.3-beta.1+7"),
            SemanticVersion(major: 1, minor: 2, patch: 3, prerelease: [.alphanumeric("beta"), .numeric(1)])
        )
        XCTAssertEqual(SemanticVersion("1.2.3-beta.1+7")?.description, "1.2.3-beta.1")
        XCTAssertEqual(SemanticVersion("1.2.3-beta.1+7")?.isPrerelease, true)
        XCTAssertEqual(SemanticVersion("1.2.3")?.isPrerelease, false)
        XCTAssertEqual(SemanticVersion("v1.2.3").map(String.init(describing:)), "1.2.3")
    }

    func testVersionParsingRejectsGarbage() {
        for text in [
            "", "v", "abc", "1.x.3", "1..3", "1.2.3.4", "-1.2.3", "１.２.３",
            "1.2.3-", "1.2.3-beta..1", "1.2.3+", "1.2.3-β.1",
            "1.6.0-beta.01", "1.6.0-beta.99999999999999999999999999",
        ] {
            XCTAssertNil(SemanticVersion(text), text)
        }
    }

    func testVersionComparisonIsNumeric() throws {
        let v = { (text: String) throws -> SemanticVersion in try XCTUnwrap(SemanticVersion(text)) }
        XCTAssertTrue(try v("1.2.3") > v("1.2.2"))
        XCTAssertTrue(try v("1.10.0") > v("1.2.9"))
        XCTAssertTrue(try v("2.0.0") > v("1.99.99"))
        XCTAssertTrue(try v("v1.2.2") == v("1.2.2"))
        XCTAssertTrue(try v("1.2.2") < v("v1.2.3"))
    }

    func testPrereleaseVersionOrderingAndPromotion() throws {
        let v = { (text: String) throws -> SemanticVersion in try XCTUnwrap(SemanticVersion(text)) }
        // 正式版热修低于下一版本的预发布
        XCTAssertTrue(try v("1.5.21") < v("1.6.0-beta.1"))
        // 纯数字预发布段按数值排序，不按字典序
        XCTAssertTrue(try v("1.6.0-beta.2") < v("1.6.0-beta.10"))
        // 阶段排序 alpha < beta < rc < 正式版（转正）
        XCTAssertTrue(try v("1.6.0-alpha.9") < v("1.6.0-beta.1"))
        XCTAssertTrue(try v("1.6.0-beta.10") < v("1.6.0-rc.1"))
        XCTAssertTrue(try v("1.6.0-rc.1") < v("1.6.0"))
        XCTAssertTrue(try v("1.6.0-beta.1") < v("1.6.0-beta.1.1"))
        // +build 元数据不参与比较
        XCTAssertEqual(try v("1.6.0-beta.2+100"), try v("1.6.0-beta.2+200"))
        // 大小写混合预发布标识保持严格弱序与等价一致
        XCTAssertEqual(try v("1.6.0-Beta.1"), try v("1.6.0-beta.1"))
        XCTAssertTrue(try v("1.6.0-Beta.1") < v("1.6.0-beta.2"))
        XCTAssertFalse(try v("1.6.0-beta.2") < v("1.6.0-Beta.1"))
        XCTAssertTrue(try v("1.6.0-RC.1") < v("1.6.0-rc.2"))
    }

    func testParseReleaseReadsGitHubFields() throws {
        let json = """
        {"tag_name":"v1.3.0","name":"Safarier 1.3.0","body":"- 新增检查更新","html_url":"https://github.com/panda-z519/safarier/releases/tag/v1.3.0","draft":false}
        """
        let release = try UpdateChecker.parseRelease(from: Data(json.utf8))
        XCTAssertEqual(release.tagName, "v1.3.0")
        XCTAssertEqual(release.name, "Safarier 1.3.0")
        XCTAssertEqual(release.body, "- 新增检查更新")
        XCTAssertEqual(release.htmlURL.absoluteString, "https://github.com/panda-z519/safarier/releases/tag/v1.3.0")
    }

    func testParseReleaseFallsBackWhenOptionalFieldsAreMissing() throws {
        let release = try UpdateChecker.parseRelease(from: Data(#"{"tag_name":"v1.3.0"}"#.utf8))
        XCTAssertEqual(release.name, "v1.3.0")
        XCTAssertEqual(release.body, "")
        XCTAssertEqual(release.htmlURL, UpdateChecker.releasesURL)

        let preview = try UpdateChecker.parseRelease(from: Data(#"{"tag_name":"v1.6.0-beta.1","prerelease":true}"#.utf8))
        XCTAssertEqual(preview.htmlURL, UpdateChecker.allReleasesURL)

        let previewByTag = try UpdateChecker.parseRelease(from: Data(#"{"tag_name":"v1.6.0-beta.2","prerelease":false}"#.utf8))
        XCTAssertEqual(previewByTag.htmlURL, UpdateChecker.allReleasesURL)
    }

    func testParseReleaseIgnoresLinksOutsideTheRepository() throws {
        for link in [
            "https://evil.example/releases",
            "http://github.com/panda-z519/safarier/releases/tag/v9",
            "https://github.com/Cd1s/safarier/releases/tag/v9",
            "https://github.com/other/repo/releases/tag/v9",
            "file:///etc/passwd",
        ] {
            let json = #"{"tag_name":"v9.0.0","html_url":"\#(link)"}"#
            XCTAssertEqual(try UpdateChecker.parseRelease(from: Data(json.utf8)).htmlURL, UpdateChecker.releasesURL, link)
        }
    }

    func testParseReleaseRejectsInvalidPayloads() {
        for json in ["", "[]", "{}", #"{"tag_name":""}"#, #"{"message":"Not Found"}"#] {
            XCTAssertThrowsError(try UpdateChecker.parseRelease(from: Data(json.utf8)), json) {
                XCTAssertEqual($0 as? UpdateCheckError, .invalidResponse)
            }
        }
    }

    func testCompareReportsUpdateUpToDateAndNewerLocalBuild() throws {
        let release = ReleaseInfo(tagName: "v1.2.3", name: "1.2.3", body: "", htmlURL: UpdateChecker.releasesURL)
        XCTAssertEqual(try UpdateChecker.compare(currentVersion: "1.2.2", latest: release), .updateAvailable(current: "1.2.2", latest: release))
        XCTAssertEqual(try UpdateChecker.compare(currentVersion: "1.2.3", latest: release), .upToDate(current: "1.2.3", latest: release))
        XCTAssertEqual(try UpdateChecker.compare(currentVersion: "1.3.0", latest: release), .upToDate(current: "1.3.0", latest: release))
        XCTAssertThrowsError(try UpdateChecker.compare(currentVersion: "dev", latest: release)) {
            XCTAssertEqual($0 as? UpdateCheckError, .invalidVersion("dev"))
        }
    }

    func testCheckLatestUsesInjectedLoaderAndChecksStatus() async throws {
        let body = Data(#"{"tag_name":"v1.10.0","html_url":"https://github.com/panda-z519/safarier/releases/tag/v1.10.0"}"#.utf8)
        func response(_ code: Int, _ request: URLRequest) -> URLResponse {
            HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }

        let status = try await UpdateChecker.checkLatest(currentVersion: "1.2.9") { request in
            XCTAssertEqual(request.url, UpdateChecker.latestReleaseAPIURL)
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Safarier/1.2.9")
            return (body, response(200, request))
        }
        guard case .updateAvailable(let current, let latest) = status else { return XCTFail("应提示有新版本：\(status)") }
        XCTAssertEqual(current, "1.2.9")
        XCTAssertEqual(latest.tagName, "v1.10.0")

        do {
            _ = try await UpdateChecker.checkLatest(currentVersion: "1.2.9") { request in (Data(), response(403, request)) }
            XCTFail("非 200 应该报错")
        } catch {
            XCTAssertEqual(error as? UpdateCheckError, .httpStatus(403))
        }
    }

    func testLinksPointAtTheRepository() {
        XCTAssertEqual(UpdateChecker.repositorySlug, "panda-z519/safarier")
        XCTAssertEqual(UpdateChecker.repositoryURL.absoluteString, "https://github.com/panda-z519/safarier")
        XCTAssertEqual(UpdateChecker.releasesURL.absoluteString, "https://github.com/panda-z519/safarier/releases/latest")
        XCTAssertEqual(UpdateChecker.issuesURL.absoluteString, "https://github.com/panda-z519/safarier/issues")
        XCTAssertEqual(UpdateChecker.latestReleaseAPIURL.absoluteString, "https://api.github.com/repos/panda-z519/safarier/releases/latest")
    }

    private let downloadBase = "https://github.com/panda-z519/safarier/releases/download/v1.3.0"

    private func releaseJSON(assets: [(String, String)]) -> Data {
        let list = assets.map { #"{"name":"\#($0.0)","browser_download_url":"\#($0.1)"}"# }.joined(separator: ",")
        return Data(#"{"tag_name":"v1.3.0","assets":[\#(list)]}"#.utf8)
    }

    func testParseReleaseReadsAssets() throws {
        let data = releaseJSON(assets: [
            ("Safarier-v1.3.0-macOS-arm64.zip", "\(downloadBase)/Safarier-v1.3.0-macOS-arm64.zip"),
            ("Safarier-v1.3.0-macOS-arm64.zip.sha256", "\(downloadBase)/Safarier-v1.3.0-macOS-arm64.zip.sha256"),
        ])
        let release = try UpdateChecker.parseRelease(from: data)
        XCTAssertEqual(release.assets.map(\.name), ["Safarier-v1.3.0-macOS-arm64.zip", "Safarier-v1.3.0-macOS-arm64.zip.sha256"])
        XCTAssertEqual(release.assets[0].downloadURL.absoluteString, "\(downloadBase)/Safarier-v1.3.0-macOS-arm64.zip")
        XCTAssertEqual(try UpdateChecker.parseRelease(from: Data(#"{"tag_name":"v1.3.0"}"#.utf8)).assets, [])
    }

    func testParseReleaseDropsAssetsOutsideTheRepository() throws {
        let data = releaseJSON(assets: [
            ("a.zip", "https://evil.example/panda-z519/safarier/releases/download/v1/a.zip"),
            ("b.zip", "http://github.com/panda-z519/safarier/releases/download/v1/b.zip"),
            ("c.zip", "https://github.com/Cd1s/safarier/releases/download/v1/c.zip"),
            ("d.zip", "https://github.com/panda-z519/safarier/archive/main.zip"),
            ("e.zip", "https://github.com/panda-z519/safarier/releases/download/../../../evil/e.zip"),
            ("f.zip", "file:///tmp/f.zip"),
            ("ok.zip", "\(downloadBase)/ok.zip"),
        ])
        XCTAssertEqual(try UpdateChecker.parseRelease(from: data).assets.map(\.name), ["ok.zip"])
    }

    func testPreferredZipAssetMatchesArchAndFallsBackToUniversal() {
        func asset(_ name: String) -> ReleaseAsset { ReleaseAsset(name: name, downloadURL: URL(string: "\(downloadBase)/\(name)")!) }
        func release(_ names: [String]) -> ReleaseInfo {
            ReleaseInfo(tagName: "v1.3.0", name: "", body: "", htmlURL: UpdateChecker.releasesURL, assets: names.map(asset))
        }
        let all = release(["Safarier-v1.3.0-macOS-universal.zip", "Safarier-v1.3.0-macOS-x86_64.zip", "Safarier-v1.3.0-macOS-arm64.zip", "Safarier-v1.3.0-macOS-arm64.zip.sha256"])
        XCTAssertEqual(all.preferredZipAsset(arch: "arm64")?.name, "Safarier-v1.3.0-macOS-arm64.zip")
        XCTAssertEqual(all.preferredZipAsset(arch: "x86_64")?.name, "Safarier-v1.3.0-macOS-x86_64.zip")
        let universalOnly = release(["Safarier-v1.3.0-macOS-universal.zip", "Safarier-v1.3.0-macOS-universal.zip.sha256"])
        XCTAssertEqual(universalOnly.preferredZipAsset(arch: "arm64")?.name, "Safarier-v1.3.0-macOS-universal.zip")
        XCTAssertNil(release(["Safarier-v1.3.0-macOS-arm64.zip.sha256", "notes.txt"]).preferredZipAsset(arch: "arm64"))
        XCTAssertNil(release([]).preferredZipAsset(arch: "x86_64"))
    }

    func testSHA256AssetMatchesTheZipByName() {
        let zip = ReleaseAsset(name: "Safarier-macOS-arm64.zip", downloadURL: URL(string: "\(downloadBase)/Safarier-macOS-arm64.zip")!)
        let sha = ReleaseAsset(name: zip.name + ".sha256", downloadURL: URL(string: "\(downloadBase)/\(zip.name).sha256")!)
        let other = ReleaseAsset(name: "Safarier-macOS-universal.zip.sha256", downloadURL: URL(string: "\(downloadBase)/x.sha256")!)
        let release = ReleaseInfo(tagName: "v1.3.0", name: "", body: "", htmlURL: UpdateChecker.releasesURL, assets: [other, zip, sha])
        XCTAssertEqual(release.sha256Asset(for: zip), sha)
        XCTAssertNil(ReleaseInfo(tagName: "v1.3.0", name: "", body: "", htmlURL: UpdateChecker.releasesURL, assets: [zip, other]).sha256Asset(for: zip))
    }

    func testVerifySHA256() {
        let data = Data("safarier".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(UpdateChecker.verifySHA256(data: data, expectedFileText: digest))
        XCTAssertTrue(UpdateChecker.verifySHA256(data: data, expectedFileText: "\(digest.uppercased())  Safarier-macOS-arm64.zip\n"))
        XCTAssertFalse(UpdateChecker.verifySHA256(data: data, expectedFileText: String(repeating: "0", count: 64)))
        XCTAssertFalse(UpdateChecker.verifySHA256(data: Data("tampered".utf8), expectedFileText: digest))
        XCTAssertFalse(UpdateChecker.verifySHA256(data: data, expectedFileText: ""))
        XCTAssertFalse(UpdateChecker.verifySHA256(data: data, expectedFileText: "  \n"))
    }

    func testSelectLatestReleaseFiltersByChannelDraftAndNonStandardTags() {
        let url = UpdateChecker.releasesURL
        let releases = [
            ReleaseInfo(tagName: "v1.7.0-beta.1", name: "Draft", body: "", htmlURL: url, isPrerelease: true, isDraft: true),
            ReleaseInfo(tagName: "v1.6.0-exp.1", name: "Exp", body: "", htmlURL: url, isPrerelease: true),
            ReleaseInfo(tagName: "nightly", name: "Nightly", body: "", htmlURL: url, isPrerelease: true),
            ReleaseInfo(tagName: "v1.6.0-beta.2", name: "Beta 2", body: "", htmlURL: url, isPrerelease: true),
            ReleaseInfo(tagName: "v1.6.0-beta.10", name: "Beta 10", body: "", htmlURL: url, isPrerelease: true),
            ReleaseInfo(tagName: "v1.5.20", name: "Stable", body: "", htmlURL: url, isPrerelease: false),
        ]

        // 正式通道只认稳定版
        XCTAssertEqual(UpdateChecker.selectLatestRelease(from: releases, channel: .stable)?.tagName, "v1.5.20")
        // 测试通道过滤草稿与非标准标签，按数字排序选 beta.10
        XCTAssertEqual(UpdateChecker.selectLatestRelease(from: releases, channel: .beta)?.tagName, "v1.6.0-beta.10")

        // 当 v1.6.0 正式转正发布后，测试通道也应选中正式版实现平滑转正
        let withPromoted = releases + [
            ReleaseInfo(tagName: "v1.6.0", name: "Stable 1.6.0", body: "", htmlURL: url, isPrerelease: false)
        ]
        XCTAssertEqual(UpdateChecker.selectLatestRelease(from: withPromoted, channel: .beta)?.tagName, "v1.6.0")
        XCTAssertEqual(UpdateChecker.selectLatestRelease(from: withPromoted, channel: .stable)?.tagName, "v1.6.0")
    }

    func testBetaChannelCheckSupportsPromotionAndCrossPageStableFallback() async throws {
        func response(_ code: Int, _ request: URLRequest) -> URLResponse {
            HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }

        // 构造原始 30 条填满第一页（含 1 条空 tag 无效条目 + 1 条旧分支热修 v1.5.21 + 28 条预发布），仍应触发 /releases/latest 跨页兜底
        let betas = (1...28).map { idx in
            #"{"tag_name":"v1.6.0-beta.\#(idx)","prerelease":true,"draft":false}"#
        } + [
            #"{"tag_name":"v1.5.21","prerelease":false,"draft":false}"#,
            #"{"tag_name":"","prerelease":true,"draft":false}"#,
        ]
        let listBody = Data("[\(betas.joined(separator: ","))]".utf8)
        let latestStableBody = Data(#"{"tag_name":"v1.6.0","prerelease":false,"draft":false}"#.utf8)

        var requestedURLs: [URL] = []
        let status = try await UpdateChecker.checkLatest(currentVersion: "1.6.0-beta.28", channel: .beta) { request in
            requestedURLs.append(request.url!)
            if request.url == UpdateChecker.releasesListAPIURL {
                return (listBody, response(200, request))
            }
            if request.url == UpdateChecker.latestReleaseAPIURL {
                return (latestStableBody, response(200, request))
            }
            XCTFail("未预期的请求地址：\(String(describing: request.url))")
            return (Data(), response(404, request))
        }

        XCTAssertEqual(requestedURLs, [UpdateChecker.releasesListAPIURL, UpdateChecker.latestReleaseAPIURL])
        guard case .updateAvailable(_, let latest) = status else {
            return XCTFail("应检测到跨页兜底后的正式转正版本 v1.6.0：\(status)")
        }
        XCTAssertEqual(latest.tagName, "v1.6.0")
        XCTAssertFalse(latest.isPreviewRelease)
    }

    func testStableChannel404AndNonSemverTagMapToNoReleaseAvailable() async {
        func response(_ code: Int, _ request: URLRequest) -> URLResponse {
            HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }
        do {
            _ = try await UpdateChecker.checkLatest(currentVersion: "1.5.20", channel: .stable) { request in
                (Data(), response(404, request))
            }
            XCTFail("正式通道无正式发布（404）应抛出 noReleaseAvailable")
        } catch {
            XCTAssertEqual(error as? UpdateCheckError, .noReleaseAvailable)
        }
        do {
            _ = try await UpdateChecker.checkLatest(currentVersion: "1.5.20", channel: .stable) { request in
                (Data(#"{"tag_name":"nightly","prerelease":false,"draft":false}"#.utf8), response(200, request))
            }
            XCTFail("正式通道非 SemVer 标签应抛出 noReleaseAvailable")
        } catch {
            XCTAssertEqual(error as? UpdateCheckError, .noReleaseAvailable)
        }
    }

    func testBetaChannelEmptyOrAllDraftThrowsNoReleaseAvailable() async {
        func response(_ code: Int, _ request: URLRequest) -> URLResponse {
            HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }
        let draftOnly = Data(#"[{"tag_name":"v1.6.0-beta.1","prerelease":true,"draft":true}]"#.utf8)
        do {
            _ = try await UpdateChecker.checkLatest(currentVersion: "1.5.20", channel: .beta) { request in
                (draftOnly, response(200, request))
            }
            XCTFail("全草稿列表应抛出 noReleaseAvailable")
        } catch {
            XCTAssertEqual(error as? UpdateCheckError, .noReleaseAvailable)
        }
    }

    func testRequiresPreBetaConfigBackupAndSnapshotRetention() throws {
        let betaRelease = ReleaseInfo(tagName: "v1.6.0-beta.1", name: "Beta 1", body: "", htmlURL: UpdateChecker.releasesURL, isPrerelease: true)
        let stableRelease = ReleaseInfo(tagName: "v1.6.0", name: "1.6.0", body: "", htmlURL: UpdateChecker.releasesURL, isPrerelease: false)

        // 仅首次从正式版切入测试版需要备份；测试版升测试版或转正不重复备份
        XCTAssertTrue(UpdateChecker.requiresPreBetaConfigBackup(currentVersion: "1.5.20", targetRelease: betaRelease))
        XCTAssertFalse(UpdateChecker.requiresPreBetaConfigBackup(currentVersion: "1.6.0-beta.1", targetRelease: betaRelease))
        XCTAssertFalse(UpdateChecker.requiresPreBetaConfigBackup(currentVersion: "1.6.0-beta.1", targetRelease: stableRelease))
        XCTAssertFalse(UpdateChecker.requiresPreBetaConfigBackup(currentVersion: "1.5.20", targetRelease: stableRelease))

        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-prebeta-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let workspace = SafarierWorkspace(root: tempRoot)
        // 空目录不创建无意义备份
        XCTAssertNil(try workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.1"))

        // 写入配置文件与非配置子目录
        try Data("{\"version\":1,\"records\":[]}".utf8).write(to: tempRoot.appendingPathComponent("profiles.json"))
        try Data("{\"version\":2,\"records\":[]}".utf8).write(to: tempRoot.appendingPathComponent("proxies.json"))
        try FileManager.default.createDirectory(at: workspace.logsDirectory, withIntermediateDirectories: true)
        try Data("log".utf8).write(to: workspace.logsDirectory.appendingPathComponent("runner.log"))

        let snapshot = try XCTUnwrap(
            workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.1", now: Date(timeIntervalSince1970: 1_700_000_000), maxRetained: 2)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.appendingPathComponent("profiles.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.appendingPathComponent("proxies.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.appendingPathComponent("logs").path))

        // 验证 0700 目录与 0600 文件权限
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: snapshot.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: snapshot.appendingPathComponent("proxies.json").path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)

        // 连续创建 3 次跨位版本快照（beta.2 -> beta.10 -> beta.11），目录名时间前置，必须精准保留最新的 beta.10 与 beta.11
        let second = try XCTUnwrap(
            workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.10", now: Date(timeIntervalSince1970: 1_700_000_010), maxRetained: 2)
        )
        let third = try XCTUnwrap(
            workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.11", now: Date(timeIntervalSince1970: 1_700_000_020), maxRetained: 2)
        )
        let remainingNames = try FileManager.default.contentsOfDirectory(at: workspace.preBetaBackupsDirectory, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .sorted()
        XCTAssertEqual(remainingNames, [second.lastPathComponent, third.lastPathComponent].sorted())
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path))
    }

    /// 同一时间戳连续建多份快照时，冲突序号追加在末尾保证字典序即创建时序，不误删最新快照，且忽略意外普通文件。
    func testPreBetaBackupSameTimestampRetentionKeepsNewestAndIgnoresPlainFiles() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-prebeta-same-ts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let workspace = SafarierWorkspace(root: tempRoot)
        try Data("{\"version\":1,\"records\":[]}".utf8).write(to: tempRoot.appendingPathComponent("profiles.json"))
        try FileSystemSecurity.ensurePrivateDirectory(workspace.preBetaBackupsDirectory)
        let strayFile = workspace.preBetaBackupsDirectory.appendingPathComponent("pre-beta-99999999-note.txt")
        try Data("keep".utf8).write(to: strayFile)

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try XCTUnwrap(workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.1", now: fixedNow, maxRetained: 2))
        let second = try XCTUnwrap(workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.1", now: fixedNow, maxRetained: 2))
        let third = try XCTUnwrap(workspace.createPreBetaConfigBackup(fromVersion: "1.5.20", toTag: "v1.6.0-beta.1", now: fixedNow, maxRetained: 2))

        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "应清理最旧的第 1 份快照")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path), "应保留第 2 份快照")
        XCTAssertTrue(FileManager.default.fileExists(atPath: third.path), "不得误删最新创建的第 3 份快照")
        XCTAssertTrue(FileManager.default.fileExists(atPath: strayFile.path), "轮转清理不得删除普通文件")
    }

    func testUpdateChannelPersistenceDefaultsToStable() {
        let suiteName = "sh.safarier.test.updatechannel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(UpdateChannel.load(from: defaults), .stable)
        UpdateChannel.save(.beta, to: defaults)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .beta)
        defaults.set("unknown-channel", forKey: UpdateChannel.defaultsKey)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .stable)
    }
}
