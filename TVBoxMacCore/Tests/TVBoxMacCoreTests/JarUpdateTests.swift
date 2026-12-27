// JarUpdateTests.swift — 配置里的 jar 校验值变了要换成新 jar，换不了时原来能用的不能坏（不联网）
import XCTest
@testable import TVBoxMacCore

/// 假 Bridge：记录每次请求用的 jar 地址；核对新版本的请求（init）只认 available 里的
private actor JarBridge: AndroidDexBridgeTransport {
    private let available: Set<String>
    private let checkDelay: TimeInterval
    private(set) var checks: [String] = []
    private(set) var calls: [String] = []

    init(available: Set<String>, checkDelay: TimeInterval = 0) {
        self.available = available
        self.checkDelay = checkDelay
    }

    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        let jar = request.site.jar ?? ""
        if request.operation == "init" {
            checks.append(jar)
            try? await Task.sleep(nanoseconds: UInt64(checkDelay * 1_000_000_000))
            return available.contains(jar)
                ? AndroidDexBridgeResponse(id: request.id, ok: true, data: .object([:]))
                : AndroidDexBridgeResponse(id: request.id, ok: false, error: "SecurityException: DEX package MD5 mismatch")
        }
        calls.append(jar)
        return AndroidDexBridgeResponse(id: request.id, ok: true, data: .object([
            "class": .array([.object(["type_id": .string("1"), "type_name": .string("电影")])])
        ]))
    }
}

final class JarUpdateTests: XCTestCase {
    private let url = "https://e.example/a.jar"
    private let a = String(repeating: "a", count: 32)
    private let b = String(repeating: "b", count: 32)
    private let suite = "TVBoxMacTests.JarUpdate.\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    /// 新建一个 client 相当于重启 App：只有写进 defaults 的东西留得下来
    private func launch(_ bridge: JarBridge) -> ManagedAndroidSpiderClient {
        ManagedAndroidSpiderClient(transport: bridge, defaults: defaults)
    }

    private func site(_ jar: String) -> Site { Site(key: "s", name: "源", api: "csp_S", type: 3, jar: jar) }

    private func check(_ md5: String) -> String { "\(url)#\(md5);md5;\(md5)" }

    func testFirstUseTakesTheVersionNamedByTheChecksum() async throws {
        let bridge = JarBridge(available: [check(a)])
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a)"))
        let calls = await bridge.calls
        XCTAssertEqual(calls, ["\(url)#\(a)"])
    }

    func testUnchangedChecksumIsNotCheckedAgain() async throws {
        let bridge = JarBridge(available: [check(a)])
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a)"))
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a.uppercased())"))
        let (checks, calls) = await (bridge.checks, bridge.calls)
        XCTAssertEqual(checks, [check(a)])
        XCTAssertEqual(calls, ["\(url)#\(a)", "\(url)#\(a)"])
    }

    /// 校验值变了：不让用户等，先用手头的版本；新版本在后台核对好就换过去，旧 jar 的分类缓存一并作废
    func testChangedChecksumSwitchesToTheNewJar() async throws {
        let bridge = JarBridge(available: [check(a), check(b)])
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a)"))
        let client = launch(bridge), updated = site("\(url);md5;\(b)")
        for _ in 0..<200 {
            _ = try await client.categories(site: updated)
            if await bridge.calls.count == 3 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let calls = await bridge.calls
        XCTAssertEqual(calls, ["\(url)#\(a)", "\(url)#\(a)", "\(url)#\(b)"])
    }

    /// 校验值写错、服务器下线、CDN 还没更新：继续用手头的版本，下次启动再试
    func testUnavailableNewVersionKeepsTheOldJar() async throws {
        let bridge = JarBridge(available: [check(a)])
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a)"))
        for _ in 0..<2 {
            let client = launch(bridge)
            for id in ["1", "2", "3"] { _ = try await client.search(site: site("\(url);md5;\(b)"), keyword: id, page: 2) }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let (checks, calls) = await (bridge.checks, bridge.calls)
        XCTAssertEqual(Set(calls), ["\(url)#\(a)"])
        XCTAssertEqual(checks, [check(a), check(b), check(b)])   // 每次启动只试一次
    }

    /// 第一次用就遇到写错的校验值：照样能用；以后每次启动仍会再试，但不能让用户等
    func testWrongChecksumOnFirstUseFallsBackToThePlainAddress() async throws {
        let bridge = JarBridge(available: [])
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a)"))
        let slow = JarBridge(available: [], checkDelay: 3), start = Date()
        _ = try await launch(slow).categories(site: site("\(url);md5;\(a)"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        let (calls, later) = await (bridge.calls, slow.calls)
        XCTAssertEqual(calls + later, [url, url])
    }

    /// 有的配置在 ;md5; 后面写的不是校验值；没有校验值时也不能退回比手头更旧的版本
    func testOnlyRealChecksumsCount() async throws {
        let bridge = JarBridge(available: [check(a)])
        _ = try await launch(bridge).categories(site: site("\(url);md5;https://e.example/a.md5"))
        _ = try await launch(bridge).categories(site: site("\(url);md5;\(a)"))
        _ = try await launch(bridge).categories(site: site(url))
        let calls = await bridge.calls
        XCTAssertEqual(calls, [url, "\(url)#\(a)", "\(url)#\(a)"])
    }

    /// 配置级 jar 的校验值要带到每个 csp_ 源上；JS 源用的配置级地址仍是纯地址
    func testChecksumReachesTheSourcesOfAConfiguration() async throws {
        let config = TVBoxConfig(sites: [Site(key: "s", name: "源", api: "csp_S", type: 3)], spider: "./jar/a.jar;md5;\(a)")
        let loaded = LoadedConfig(name: "c", url: "https://e.example/c.json", config: config)
        let spider = SpiderClient(), client = TVBoxClient(spider: spider)
        await client.loadConfigs([loaded])
        let (jar, script) = await (client.allSites().first?.jar, spider.globalSpiderURL)
        XCTAssertEqual(jar, "https://e.example/jar/a.jar;md5;\(a)")
        XCTAssertEqual(script, "https://e.example/jar/a.jar")
    }
}
