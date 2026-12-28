// ConfigLoaderTests.swift — 配置加载（本地文件 URL，不联网）
import XCTest
@testable import TVBoxMacCore

final class ConfigLoaderTests: XCTestCase {

    private func fixtureURL(_ name: String, _ ext: String) -> URL {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: name, withExtension: ext)!
    }

    func testLoadSingleConfig() throws {
        let url = fixtureURL("sample-config", "json")
        let config = try ConfigLoader.load(localFile: url)
        XCTAssertEqual(config.sites.count, 3)
        XCTAssertEqual(config.sites[0].key, "fty")
        XCTAssertEqual(config.sites[0].name, "饭太硬")
        XCTAssertEqual(config.sites[0].type, 1)
        XCTAssertEqual(config.sites[2].type, 0)          // spider 站
        XCTAssertEqual(config.parses.count, 2)
        XCTAssertEqual(config.parses[0].type, 1)
        XCTAssertEqual(config.flags, ["优酷", "爱奇艺"])
        // header 字符串解析
        let h = HeaderParser.parse(config.header)
        XCTAssertEqual(h["User-Agent"], "okhttp/3.10.0")
        XCTAssertEqual(h["Referer"], "https://tvbox.example.com")
    }

    func testMalformedConfigThrows() {
        let url = fixtureURL("malformed-config", "json")
        XCTAssertThrowsError(try ConfigLoader.load(localFile: url)) { error in
            guard case ConfigLoaderError.noSites = error else {
                return XCTFail("错误类型不对: \(error)")
            }
        }
    }

    /// 裸站点数组格式（单仓/单文件源，无 {"sites":...} 外层）
    func testParseBareSiteArray() throws {
        let json = """
        [
          {"key":"fty","name":"饭太硬","api":"https://www.fty.net/vod","type":1,"searchable":1},
          {"name":"某Spider站","api":"http://127.0.0.1:9999/spider","type":0}
        ]
        """
        let config = try ConfigLoader.parseConfig(Data(json.utf8), sourceDesc: "test")
        XCTAssertEqual(config.sites.count, 2)
        XCTAssertEqual(config.sites[0].key, "fty")
        XCTAssertEqual(config.sites[0].type, 1)
        XCTAssertEqual(config.sites[1].type, 0)          // 缺省键的 spider 站
        // 裸数组不带 parses/flags，应取默认空
        XCTAssertTrue(config.parses.isEmpty)
    }

    /// 裸数组带前导空白也能正确识别
    func testParseBareSiteArrayWithLeadingWhitespace() throws {
        let json = "\n  \n  [{\"name\":\"X\",\"api\":\"https://x.tv\",\"type\":1}]"
        let config = try ConfigLoader.parseConfig(Data(json.utf8), sourceDesc: "test")
        XCTAssertEqual(config.sites.count, 1)
        XCTAssertEqual(config.sites[0].name, "X")
    }

    func testAggregateJsonShape() throws {
        // 聚合列表结构解析（不实际展开，展开需要网络）
        let url = fixtureURL("sample-aggregate", "json")
        let data = try Data(contentsOf: url)
        let list = try JSONDecoder().decode(AggregateList.self, from: data)
        XCTAssertEqual(list.urls.count, 5)
        XCTAssertEqual(list.urls[0].name, "🚀游魂┃饭太硬")
        XCTAssertTrue(list.urls[0].url.hasPrefix("https://"))
    }

    func testConfigStoreRoundtrip() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvboxtest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = ConfigStore(directory: tmp)
        let config = TVBoxConfig(sites: [Site(key: "k", name: "测试站", api: "https://a.com/")])
        let loaded = LoadedConfig(name: "测试站", url: "local:测试.json", config: config)

        var entries = try await store.add(loaded)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].loaded.enabled)

        entries = try await store.remove(id: loaded.id)
        XCTAssertEqual(entries.count, 0)

        _ = try await store.add(loaded)
        entries = try await store.setEnabled(id: loaded.id, enabled: false)
        XCTAssertEqual(entries[0].loaded.enabled, false)

        // 重新开一个 store 实例，验证持久化落盘
        let store2 = ConfigStore(directory: tmp)
        let reloaded = try await store2.load()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded[0].loaded.name, "测试站")
        XCTAssertEqual(reloaded[0].loaded.config.sites.first?.key, "k")
    }

    /// 刷新期间用户停用、删除了配置：写回内容时不能把它重新启用或加回来，也不能打乱列表顺序
    func testRefreshedContentKeepsWhatTheUserChangedMeanwhile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tvbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)
        func config(_ site: String) -> TVBoxConfig { TVBoxConfig(sites: [Site(name: site, api: "https://e.example/api")]) }
        let first = LoadedConfig(name: "甲", url: "https://e.example/a.json", config: config("旧"))
        let second = LoadedConfig(name: "乙", url: "https://e.example/b.json", config: config("乙"))
        try await store.add(first)
        try await store.add(second)

        try await store.setEnabled(id: first.id, enabled: false)
        let updated = try await store.updateContent(of: first, to: config("新"))
        var entries = await store.load()
        XCTAssertTrue(updated)
        XCTAssertEqual(entries.map(\.loaded.name), ["甲", "乙"])
        XCTAssertEqual(entries.first?.loaded.enabled, false)
        XCTAssertEqual(entries.first?.loaded.config.sites.first?.name, "新")

        try await store.remove(id: first.id)
        let gone = try await store.updateContent(of: first, to: config("更新"))
        entries = await store.load()
        XCTAssertFalse(gone)
        XCTAssertEqual(entries.map(\.loaded.name), ["乙"])
    }

    /// 两份启用的配置里有同名（key 相同）的源时要分得开；先启用的那份保持原样，已有的历史和收藏才对得上
    func testSourcesWithTheSameKeyAreKeptApart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)
        func loaded(_ name: String, enabled: Bool) -> LoadedConfig {
            LoadedConfig(name: name, url: "https://e.example/\(name)", config: TVBoxConfig(sites: [
                Site(key: "豆瓣", name: "豆瓣-\(name)", api: "csp_A", ext: .string(name)),
                Site(key: "只有\(name)", name: name, api: "csp_B")
            ]), enabled: enabled)
        }
        func sites() async -> [Site] {
            ConfigStore.separatingDuplicates(await store.load()).map(\.loaded).filter(\.enabled).flatMap(\.config.sites)
        }
        // 甲在列表里排前面，但乙先启用
        try await store.add(loaded("甲", enabled: false))
        try await store.add(loaded("乙", enabled: true))
        let alone = await sites()
        XCTAssertEqual(alone.map(\.id), ["豆瓣", "只有乙"])
        try await store.setEnabled(id: loaded("甲", enabled: true).id, enabled: true)

        let both = await sites()
        XCTAssertEqual(Set(both.map(\.id)).count, 4)
        XCTAssertEqual(both.first { $0.name == "豆瓣-乙" }?.id, "豆瓣")
        XCTAssertTrue(both.contains { $0.id == "只有甲" })
        let later = try XCTUnwrap(both.first { $0.name == "豆瓣-甲" })
        XCTAssertEqual(both.site(withID: later.id)?.name, "豆瓣-甲")
        XCTAssertEqual(both.site(withID: "豆瓣")?.name, "豆瓣-乙")

        // Bridge 按 siteKey 复用实例，两份配置用同一个 jar 时也不能混
        func siteKey(_ site: Site) -> String {
            BridgeInvokeRequest(request: AndroidDexBridgeRequest(operation: "categories", site: site)).siteKey
        }
        XCTAssertNotEqual(siteKey(later), "豆瓣")

        // 停用乙以后，甲恢复原名；之前按带后缀的名字记下的历史仍然找得到
        try await store.setEnabled(id: loaded("乙", enabled: true).id, enabled: false)
        let rest = await sites()
        XCTAssertEqual(rest.map(\.id), ["豆瓣", "只有甲"])
        XCTAssertEqual(rest.site(withID: later.id)?.name, "豆瓣-甲")
        XCTAssertNil(rest.site(withID: "只有乙"))
    }
}
