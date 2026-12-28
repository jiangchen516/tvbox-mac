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

/// 模拟器里有的 jar 是打不开的空文件；报错照抄真实的
private actor BrokenJarBridge: AndroidDexBridgeTransport {
    private let isBroken: @Sendable (String) -> Bool
    private(set) var calls: [String] = []

    init(isBroken: @escaping @Sendable (String) -> Bool) { self.isBroken = isBroken }

    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        let jar = request.site.jar ?? ""
        calls.append(jar)
        if isBroken(jar) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: #"""
            Android Dex Bridge HTTP 500: {"ok":false,"error":"FileNotFoundException: \/data\/user\/0\/com.okvideomac.dexbridge\/cache\/jars\/8e71.jar: open failed: EACCES (Permission denied)"}
            """#])
        }
        return AndroidDexBridgeResponse(id: request.id, ok: true, data: .object(["categories": .array([.string("电影")])]))
    }
}

/// 只存在内存里：真的 UserDefaults 每跑一次测试都会在「资源库/Preferences」里留下一个空文件
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func dictionary(forKey name: String) -> [String: Any]? { values[name] as? [String: Any] }
    override func set(_ value: Any?, forKey name: String) { values[name] = value }
}

final class JarUpdateTests: XCTestCase {
    private let url = "https://e.example/a.jar"
    private let a = String(repeating: "a", count: 32)
    private let b = String(repeating: "b", count: 32)
    private let defaults: UserDefaults = MemoryDefaults(suiteName: nil)!

    /// 新建一个 client 相当于重启 App：只有写进 defaults 的东西留得下来
    private func launch(_ bridge: any AndroidDexBridgeTransport) -> ManagedAndroidSpiderClient {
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

    /// 模拟器里的 jar 是空文件：换个地址重新下载一次，这一次请求就能成功；以后一直用新的
    func testEmptyJarIsDownloadedAgain() async throws {
        for jar in [url, "\(url);md5;\(a)"] {
            let broken = jar == url ? url : "\(url)#\(a)"
            defaults.set([url: broken], forKey: "tvboxmac.jarsInUse")   // 上次启动时下载的
            let bridge = BrokenJarBridge { $0 == broken }
            let first = try await launch(bridge).categories(site: site(jar))
            XCTAssertEqual(first, ["电影"])
            _ = try await launch(bridge).categories(site: site(jar))

            let calls = await bridge.calls
            XCTAssertEqual(calls.count, 3, "\(calls)")
            XCTAssertEqual(calls.first, broken)
            XCTAssertTrue(calls[1].hasPrefix(broken) && calls[1] != broken)
            XCTAssertEqual(calls[2], calls[1])
        }
    }

    /// 一份配置的源会同时失败，只重新下载一次
    func testManySourcesShareOneNewDownload() async throws {
        let jar = url, bridge = BrokenJarBridge { $0 == jar }, client = launch(bridge)
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<8 {
                group.addTask { _ = try? await client.categories(site: Site(key: "s\(n)", name: "源", api: "csp_S", type: 3, jar: jar)) }
            }
        }
        let calls = await bridge.calls
        XCTAssertEqual(calls.filter { $0 != jar }.count, 8)
        XCTAssertEqual(Set(calls).count, 2)
    }

    /// 重新下载还是打不开：报错，不能没完没了地试
    func testJarThatStaysBrokenFails() async throws {
        let bridge = BrokenJarBridge { _ in true }
        do {
            _ = try await launch(bridge).categories(site: site(url))
            XCTFail("应当报错")
        } catch {}
        let count = await bridge.calls.count
        XCTAssertEqual(count, 2)
    }
}
