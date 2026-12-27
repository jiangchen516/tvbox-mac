// SpiderClientTests.swift — JS Spider（JavaScriptCore）：脚本由 mock HTTP 提供，不联网
#if canImport(JavaScriptCore)
import XCTest
@testable import TVBoxMacCore

/// 按地址返回预置脚本
private struct ScriptHTTP: HTTPFetching {
    let scripts: [String: String]
    var delay: UInt64 = 0   // 纳秒

    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        try await Task.sleep(nanoseconds: delay)
        guard let script = scripts[url.absoluteString] else {
            throw HTTPClientError.httpStatus(404, url.absoluteString)
        }
        return (Data(script.utf8), HTTPResponse(url: url, statusCode: 200))
    }
}

/// 接住脚本里 fetch() 发出的请求，把请求头写回响应体（.invalid 域名，不会真的联网）
private final class EchoHeadersProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "echo.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Token") ?? "-"
        let ua = request.value(forHTTPHeaderField: "User-Agent") ?? "-"
        let response = HTTPURLResponse(url: request.url!, statusCode: 203, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("\(token)|\(ua)".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class SpiderClientTests: XCTestCase {
    private var cacheDir: URL!

    override func setUp() {
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvboxtest-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cacheDir)
    }

    // MARK: - 四个入口

    private static let script = """
    function search_video(key, page) {
        return JSON.stringify({list: [{vod_id: '/detail/1', vod_name: key + ' p' + page}]});
    }
    function home_video(types, filters, page) {
        return JSON.stringify({page: page, pagecount: 9, list: [{vod_id: '/detail/2', vod_name: types + ' p' + page}]});
    }
    function detail_video(id) {
        return JSON.stringify({list: [{vod_id: id, vod_name: 'detail of ' + id,
            vod_play_from: '线路', vod_play_url: '第1集$/play/1#第2集$/play/2'}]});
    }
    function play_video(id) {
        return JSON.stringify({url: 'https://media.invalid' + id + '.m3u8'});
    }
    """

    private let site = Site(key: "js", name: "JS 源", api: "https://spider.invalid/a.js", type: 0)

    private func makeClient(_ scripts: [String: String] = ["https://spider.invalid/a.js": script]) -> SpiderClient {
        SpiderClient(cacheDir: cacheDir, http: ScriptHTTP(scripts: scripts))
    }

    func testSearchRunsTheScript() async throws {
        let page = try await makeClient().search(site: site, keyword: "abc", page: 2)
        XCTAssertEqual(page.list.map(\.vod_name), ["abc p2"])
    }

    func testBrowseRunsTheScript() async throws {
        let page = try await makeClient().browse(site: site, category: "电影", page: 3)
        XCTAssertEqual(page.list.map(\.vod_name), ["电影 p3"])
        XCTAssertEqual(page.pagecount, 9)
    }

    func testDetailRunsTheScript() async throws {
        let vod = try await makeClient().detail(site: site, vodId: "/detail/1")
        XCTAssertEqual(vod.vod_name, "detail of /detail/1")
    }

    /// 点第 2 集必须解析第 2 集的地址（TVBox 约定：play 的 id 是该集在 vod_play_url 里的原文）
    func testPlayResolvesTheChosenEpisode() async throws {
        let client = makeClient()
        let vod = try await client.detail(site: site, vodId: "/detail/1")
        let second = vod.episodes(group: "线路")[1]
        let url = try await client.resolvePlayUrl(site: site, vod: vod, episode: second)
        XCTAssertEqual(url, "https://media.invalid/play/2.m3u8")
    }

    /// 全站搜索会并发请求多个 JS 源，每个站点只能跑自己的脚本。
    /// 下载延时 + 加载耗时用来固定时序：两个脚本同时下载完，后一个在前一个加载期间排队。
    func testConcurrentSitesKeepTheirOwnScripts() async throws {
        func script(_ name: String) -> String {
            """
            var until = Date.now() + 100;
            while (Date.now() < until) {}
            function search_video(k, p) { return JSON.stringify({list: [{vod_id: 1, vod_name: '\(name)'}]}); }
            """
        }
        let http = ScriptHTTP(scripts: ["https://spider.invalid/a.js": script("A"),
                                        "https://spider.invalid/b.js": script("B")], delay: 50_000_000)
        let client = SpiderClient(cacheDir: cacheDir, http: http)
        let other = Site(key: "js2", name: "JS 源 2", api: "https://spider.invalid/b.js", type: 0)

        async let a = client.search(site: site, keyword: "k", page: 1)
        async let b = client.search(site: other, keyword: "k", page: 1)
        let names = try await [a, b].map { $0.list.first?.vod_name }

        XCTAssertEqual(names, ["A", "B"])
    }

    // MARK: - 暴露给脚本的宿主 API

    /// 加载脚本并调用 search_video，返回脚本的原始输出
    private func output(of script: String, key: String = "abc") async throws -> String {
        let runtime = SpiderRuntime(cacheDir: cacheDir)
        try await runtime.load(script)
        return try await runtime.search(key: key, page: 1)
    }

    func testDigestsMatchReferenceValues() async throws {
        let out = try await output(of: "function search_video(k) { return md5(k) + ' ' + sha1(k); }")
        XCTAssertEqual(out, "900150983cd24fb0d6963f7d28e17f72 a9993e364706816aba3e25717850c26c9cd0d89d")
    }

    func testBase64Helpers() async throws {
        let out = try await output(of: "function search_video(k) { return base64.encode(k) + ' ' + java.decodeBase64('5Lit5paH'); }")
        XCTAssertEqual(out, "YWJj 中文")
    }

    func testCacheReadsBackWhatWasWritten() async throws {
        let out = try await output(of: "function search_video(k) { writeCache('token', k); return readCache('token'); }")
        XCTAssertEqual(out, "abc")
    }

    func testFetchSendsHeadersAndReturnsResponse() async throws {
        URLProtocol.registerClass(EchoHeadersProtocol.self)
        defer { URLProtocol.unregisterClass(EchoHeadersProtocol.self) }
        let out = try await output(of: """
        function search_video(k) {
            var r = fetch('https://echo.invalid/list', {headers: {'X-Token': k}, ua: 'TestUA/1'});
            return r.status + '|' + r.content;
        }
        """)
        XCTAssertEqual(out, "203|abc|TestUA/1")
    }

    // MARK: - 错误

    func testMissingEntryIsReportedByName() async throws {
        do {
            _ = try await output(of: "var unrelated = 1;")
            XCTFail("缺少入口函数时应报错")
        } catch SpiderError.entryMissing(let name) {
            XCTAssertEqual(name, "search_video")
        }
    }

    func testScriptErrorKeepsTheReason() async throws {
        do {
            _ = try await output(of: "function search_video(k) { return noSuchHelper(k); }")
            XCTFail("脚本异常应抛出")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("noSuchHelper"), error.localizedDescription)
        }
    }

    /// ES module 写法（drpy 等）不支持：要说清是脚本语法问题，而不是「未知异常」
    func testUnsupportedModuleScriptKeepsTheReason() async throws {
        do {
            _ = try await output(of: "export default { search: function() {} };")
            XCTFail("ES module 脚本应加载失败")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("SyntaxError"), error.localizedDescription)
        }
    }
}
#endif
