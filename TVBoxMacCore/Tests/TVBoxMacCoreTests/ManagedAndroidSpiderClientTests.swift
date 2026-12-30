import XCTest
@testable import TVBoxMacCore

private actor FakeDexTransport: AndroidDexBridgeTransport {
    private let responses: [AndroidDexBridgeResponse]
    private var responseIndex = 0
    private(set) var lastSentRequest: AndroidDexBridgeRequest?
    private(set) var sentRequests: [AndroidDexBridgeRequest] = []

    init(response: AndroidDexBridgeResponse) {
        self.responses = [response]
    }

    init(responses: [AndroidDexBridgeResponse]) {
        self.responses = responses
    }

    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        lastSentRequest = request
        sentRequests.append(request)
        let response = responses[min(responseIndex, responses.count - 1)]
        responseIndex += 1
        return response
    }

    func lastRequest() -> AndroidDexBridgeRequest? {
        lastSentRequest
    }
}

private actor CancelledDexTransport: AndroidDexBridgeTransport {
    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        throw URLError(.cancelled)
    }
}

private actor PreparedTransport: AndroidDexBridgeTransport {
    private(set) var prepared = 0
    func prepare() async throws { prepared += 1 }
    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        AndroidDexBridgeResponse(id: request.id, ok: true)
    }
}

/// 断网的模拟器，应答和真的一样：分类报错，列表是空的、不报错；重启后都有内容。
/// hasInternet 为 true 时是模拟器正常、源自己没有内容；hangs 为 true 时断网的请求一直没有应答；
/// fixedCategories 为 true 时分类写在 jar 里，断网也照常给
private actor CutOffTransport: AndroidDexBridgeTransport {
    private let hasInternet: Bool, hangs: Bool, fixedCategories: Bool
    private(set) var requests = 0, checks = 0, restarts = 0
    init(hasInternet: Bool = false, hangs: Bool = false, fixedCategories: Bool = false) {
        self.hasInternet = hasInternet; self.hangs = hangs; self.fixedCategories = fixedCategories
    }

    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        requests += 1
        if hangs, restarts == 0 { try await Task.sleep(nanoseconds: 60_000_000_000) }
        if request.operation == "categories", restarts == 0, !fixedCategories {
            return AndroidDexBridgeResponse(id: request.id, ok: false, error: "IndexOutOfBoundsException: Index 0 out of bounds for length 0")
        }
        let film: JSONValue = .object(["vod_id": .string("a"), "vod_name": .string("片")])
        return AndroidDexBridgeResponse(id: request.id, ok: true, data: .object([
            "class": .array([.object(["type_name": .string("电影"), "type_id": .string("1")])]),
            "list": .array(restarts > 0 ? [film] : [])
        ]))
    }
    /// 自检要花一点时间，中途被取消就得不出结论
    func isCutOff() async -> Bool {
        checks += 1
        return (try? await Task.sleep(nanoseconds: 200_000_000)) != nil && !hasInternet
    }
    func restart() async throws { restarts += 1 }
}

/// 按 B 站公开接口的真实格式应答；和真的一样，拒绝没带 Cookie 却自称浏览器的详情请求
private struct BilibiliHTTP: HTTPFetching {
    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        if url.path.hasSuffix("/view"), value("bvid") == "BV1MJS5z8EwS" {
            guard headers?["User-Agent"]?.contains("Mozilla") == false else {
                return (Data("<!DOCTYPE html>".utf8), HTTPResponse(url: url, statusCode: 412))
            }
            return (Data(##"{"code":0,"data":{"aid":117,"title":"小学数学","pic":"http://i.example/a.jpg","desc":"简介","owner":{"name":"老师"},"pages":[{"cid":101,"part":"第一课 1#2"},{"cid":202,"part":"第二课"}]}}"##.utf8),
                    HTTPResponse(url: url, statusCode: 200))
        }
        if url.path.hasSuffix("/playurl"), value("avid") == "117", let cid = value("cid") {
            return (Data(#"{"data":{"durl":[{"url":"https://upos.bilivideo.example/\#(cid).mp4"}]}}"#.utf8), HTTPResponse(url: url, statusCode: 200))
        }
        return (Data(), HTTPResponse(url: url, statusCode: 404))
    }
}

private struct FakeBiliHTTP: HTTPFetching {
    let data: Data
    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        (data, HTTPResponse(url: url, statusCode: 200))
    }
}

final class ManagedAndroidSpiderClientTests: XCTestCase {
    func testTransportCancellationIsNotWrappedAsBridgeFailure() async throws {
        let client = ManagedAndroidSpiderClient(transport: CancelledDexTransport())
        let site = Site(name: "糯米", api: "csp_NmyswvGuard", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("应保留任务取消")
        } catch is CancellationError {
            // Expected: navigation cancellation must not be reported as a source error.
        } catch {
            XCTFail("取消不应包装成普通 Bridge 错误: \(error)")
        }
    }

    func testCategoriesDecodesBridgeResponse() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object(["categories": .array([.string("电影"), .string("电视剧")])])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        let categories = try await client.categories(site: site)

        XCTAssertEqual(categories, ["电影", "电视剧"])
    }

    /// 实测有源返回重名分类，曾让整个 App 闪退。界面按名字区分分类，重名只保留第一个
    func testDuplicateCategoryNamesKeepTheFirst() async throws {
        func category(_ name: String, _ id: String) -> JSONValue {
            .object(["type_name": .string(name), "type_id": .string(id)])
        }
        let transport = FakeDexTransport(responses: [
            AndroidDexBridgeResponse(id: "1", ok: true, data: .object(["class": .array([
                category("电影", "1"), category("剧集", "2"), category("电影", "3")
            ])])),
            AndroidDexBridgeResponse(id: "2", ok: true, data: .object(["list": .array([
                .object(["vod_id": .string("a"), "vod_name": .string("片")])
            ])]))
        ])
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        let names = try await client.categories(site: site)
        XCTAssertEqual(names, ["电影", "剧集"])

        _ = try await client.browse(site: site, category: "电影", page: 1)
        let request = await transport.lastRequest()
        XCTAssertEqual(request?.arguments["category"], .string("1"))
    }

    func testSpiderPageDecodesStringPageNumberAndVodStringID() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object([
                "page": .string("1"),
                "pagecount": .number(2_147_483_647),
                "limit": .number(29),
                "total": .number(2_147_483_647),
                "list": .array([.object([
                    "vod_id": .string("/vod-detail-id-112330.html"),
                    "vod_name": .string("远方的魔法树"),
                    "vod_pic": .string("https://img.example/poster.jpg"),
                    "vod_remarks": .string("HD中字")
                ])])
            ])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(key: "糯米", name: "糯米", api: "csp_NmyswvGuard", type: 3)

        let result = try await client.search(site: site, keyword: "测试", page: 1)

        XCTAssertEqual(result.page, 1)
        XCTAssertEqual(result.pagecount, 2_147_483_647)
        XCTAssertEqual(result.limit, 29)
        XCTAssertEqual(result.list.first?.displayId, "/vod-detail-id-112330.html")
        XCTAssertEqual(result.list.first?.vod_name, "远方的魔法树")
    }

    func testBrowseDecodesGuardStringPageNumber() async throws {
        let transport = FakeDexTransport(responses: [
            AndroidDexBridgeResponse(
                id: "1", ok: true,
                data: .object(["class": .array([.object([
                    "type_name": .string("电影"),
                    "type_id": .string("1")
                ])])])
            ),
            AndroidDexBridgeResponse(
                id: "2", ok: true,
                data: .object([
                    "page": .string("1"),
                    "pagecount": .number(2_147_483_647),
                    "limit": .number(29),
                    "total": .number(2_147_483_647),
                    "list": .array([.object([
                        "vod_id": .string("/vod-detail-id-112330.html"),
                        "vod_name": .string("远方的魔法树"),
                        "vod_pic": .string("https://img.example/poster.jpg"),
                        "vod_remarks": .string("HD中字")
                    ])])
                ])
            )
        ])
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(key: "糯米", name: "糯米", api: "csp_NmyswvGuard", type: 3)

        let result = try await client.browse(site: site, category: "电影", page: 1)

        XCTAssertEqual(result.page, 1)
        XCTAssertEqual(result.pagecount, 2_147_483_647)
        XCTAssertEqual(result.limit, 29)
        XCTAssertEqual(result.list.first?.displayId, "/vod-detail-id-112330.html")
        XCTAssertEqual(result.list.first?.vod_name, "远方的魔法树")
    }

    func testEmptyPlayResponseDoesNotClaimSpiderClassIsMissing() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true, data: .string("")
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "易听音乐", api: "csp_MusicGuard", type: 3)
        let vod = Vod(vod_id: 0, vod_name: "歌曲")
        let episode = Episode(title: "试听", url: "/mp3/track.html", group: "饭太硬", index: 0)

        do {
            _ = try await client.resolvePlayUrl(site: site, vod: vod, episode: episode)
            XCTFail("空播放响应应显示播放地址问题")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("播放接口没有返回地址"))
            XCTAssertFalse(error.localizedDescription.contains("jar 里可能没有"))
        }
    }

    // 瓜子 AppgzGuard 只实现 searchContent(key, quick)：三参搜索返回空，
    // 客户端必须自动退回两参再搜一次。
    func testSearchFallsBackToTwoArgumentSpiders() async throws {
        let transport = FakeDexTransport(responses: [
            AndroidDexBridgeResponse(id: "1", ok: true, data: .string("")),
            AndroidDexBridgeResponse(id: "2", ok: true, data: .object([
                "list": .array([.object([
                    "vod_id": .string("136609"),
                    "vod_name": .string("两京十五日")
                ])])
            ]))
        ])
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(key: "瓜子", name: "瓜子", api: "csp_AppgzGuard", type: 3)

        let result = try await client.search(site: site, keyword: "两京十五日", page: 1)

        XCTAssertEqual(result.list.first?.vod_name, "两京十五日")
        let requests = await transport.sentRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.arguments["__searchTwoArg"], .bool(true))
    }

    // 哔哔合集（BiliGuard）返回 DASH：url 是 [画质,地址,...] 数组 + dash+xml。
    // 应改走 B 站 playurl 取 mp4，而不是 JSON 解码失败。
    func testBilibiliDASHFallsBackToMP4() async throws {
        let playJSON = """
        {"parse":0,"format":"application/dash+xml",
         "url":["清晰 480P","http://127.0.0.1:9978/proxy/media/abc",
                "流畅 360P","http://127.0.0.1:9978/proxy/media/def"]}
        """.data(using: .utf8)!
        let apiJSON = """
        {"code":0,"data":{"durl":[{"url":"https://upos.example/1080050195-1-16.mp4"}]}}
        """.data(using: .utf8)!
        let client = ManagedAndroidSpiderClient(
            transport: FakeDexTransport(response: AndroidDexBridgeResponse(id: "1", ok: true, data: .string(String(data: playJSON, encoding: .utf8)!))),
            http: FakeBiliHTTP(data: apiJSON)
        )
        let site = Site(key: "哔哔", name: "哔哔合集", api: "csp_BiliGuard", type: 3)
        let vod = Vod(vod_id: 0, vod_name: "探索发现")
        let episode = Episode(title: "第一集", url: "484442726+1080050195+32:16+清晰 480P:流畅 360P",
                              group: "B站", index: 0)

        let resolved = try await client.resolvePlay(site: site, vod: vod, episode: episode)

        XCTAssertEqual(resolved.url, "https://upos.example/1080050195-1-16.mp4")
        XCTAssertEqual(resolved.headers["Referer"], "https://www.bilibili.com/")
    }

    /// 公网直链由播放器自己请求：源在 header 里要求的头必须交出去，否则 CDN 回 403/404。
    /// 实测源返回的是 JSON 字符串；TVBox 约定里也可以直接是对象。
    func testPlayPassesOnTheHeadersTheSourceRequires() async throws {
        let shapes: [JSONValue] = [
            .string(#"{"User-Agent":"UA/1 (a; b)","Referer":"https://r.example/"}"#),
            .object(["User-Agent": .string("UA/1 (a; b)"), "Referer": .string("https://r.example/")])
        ]
        for header in shapes {
            let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
                id: "1", ok: true,
                data: .object(["url": .string("https://cdn.example/a.m3u8"), "header": header])
            ))
            let result = try await ManagedAndroidSpiderClient(transport: transport).resolvePlay(
                site: Site(name: "测试", api: "csp_Test", type: 3), vod: Vod(vod_id: 1, vod_name: "v"),
                episode: Episode(title: "1", url: "id", group: "g", index: 0))
            XCTAssertEqual(result.headers, ["User-Agent": "UA/1 (a; b)", "Referer": "https://r.example/"])
        }
    }

    /// danmaku 字段里带着源处理前的播放列表地址，实测两种形态：直接给出，或再包一层模拟器内的代理
    func testPlayKeepsTheOriginalPlaylistAddress() async throws {
        let shapes = [
            "http://127.0.0.1:9979/proxy?do=danmu&act=&url=https%3A%2F%2Fcdn.example%2Fa%2Findex.m3u8",
            "http://127.0.0.1:9979/proxy?do=danmu&act=&url=http%3A%2F%2F127.0.0.1%3A9979%2Fproxy%3Fdo%3Dm3u8%26url%3Dhttps%253A%252F%252Fcdn.example%252Fa%252Findex.m3u8"
        ]
        for danmaku in shapes {
            let original = try await originalAddress(danmaku: .string(danmaku))
            XCTAssertEqual(original?.absoluteString, "https://cdn.example/a/index.m3u8")
        }
    }

    /// 没有弹幕字段、或里面不是网址时，不能编出一个地址
    func testPlayWithoutAnOriginalAddress() async throws {
        for danmaku: JSONValue in [.null, .string(""), .string("http://127.0.0.1:9979/proxy?do=danmu&act=&url=")] {
            let original = try await originalAddress(danmaku: danmaku)
            XCTAssertNil(original)
        }
    }

    private func originalAddress(danmaku: JSONValue) async throws -> URL? {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object(["url": .string("http://127.0.0.1:9978/proxy/media/abc"), "danmaku": danmaku])
        ))
        return try await ManagedAndroidSpiderClient(transport: transport).resolvePlay(
            site: Site(name: "测试", api: "csp_Test", type: 3), vod: Vod(vod_id: 1, vod_name: "v"),
            episode: Episode(title: "1", url: "id", group: "g", index: 0)).original
    }

    /// 限时搜索先等安卓运行时就绪再计时；不走安卓的站点不能因此拉起模拟器
    func testOnlyAndroidSourcesWaitForTheRuntime() async throws {
        let transport = PreparedTransport()
        let client = TVBoxClient(managedAndroidSpider: ManagedAndroidSpiderClient(transport: transport))
        try await client.prepare(for: Site(name: "接口站", api: "https://e.example/api", type: 1))
        var count = await transport.prepared
        XCTAssertEqual(count, 0)
        try await client.prepare(for: Site(name: "jar 源", api: "csp_Test", type: 3))
        count = await transport.prepared
        XCTAssertEqual(count, 1)
    }

    /// 源站偶尔没应答时，有的源回空列表，有的回空文本：两种都要重试一次
    func testEmptyAnswerIsRetriedLikeAnEmptyList() async throws {
        func answer(_ data: JSONValue) -> AndroidDexBridgeResponse { AndroidDexBridgeResponse(id: "1", ok: true, data: data) }
        let categories = answer(.object(["class": .array([.object(["type_id": .string("1"), "type_name": .string("榜")])])]))
        let list = answer(.object(["list": .array([.object(["vod_id": .string("a"), "vod_name": .string("歌")])])]))
        let transport = FakeDexTransport(responses: [categories, answer(.string("")), answer(.null), categories, list])
        let page = try await ManagedAndroidSpiderClient(transport: transport)
            .browse(site: Site(name: "测试", api: "csp_Test", type: 3), category: "榜", page: 1)
        XCTAssertEqual(page.list.map(\.vod_name), ["歌"])
    }

    /// 音乐源常给 parse=1，地址却已经是音频文件：直接播放，不要当网页去找视频
    func testMediaFileMarkedForParsingIsPlayedDirectly() async throws {
        let resolution = try await resolve(["url": .string("https://cdn.example/a_b.mp3"), "parse": .number(1)])
        XCTAssertEqual(resolution.url, "https://cdn.example/a_b.mp3")
    }

    /// 源自己说明了原因（如「比赛尚未开始」）时要原样告诉用户
    func testTheSourcesOwnExplanationIsShown() async throws {
        let answer: [String: JSONValue] = ["list": .array([]), "msg": .string("比赛尚未开始"), "parse": .number(0)]
        do { _ = try await resolve(answer); XCTFail("应当抛错") } catch { XCTAssertEqual(error.localizedDescription, "比赛尚未开始") }
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(id: "1", ok: true, data: .object(answer)))
        do {
            _ = try await ManagedAndroidSpiderClient(transport: transport).detail(site: Site(name: "测试", api: "csp_Test", type: 3), vodId: "1")
            XCTFail("应当抛错")
        } catch { XCTAssertEqual(error.localizedDescription, "比赛尚未开始") }
    }

    func testScriptSourcesAreNamedAsUnsupported() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: false, error: "IllegalArgumentException: Only csp_ Java/Dex APIs are allowed"))
        do {
            _ = try await ManagedAndroidSpiderClient(transport: transport).categories(site: Site(name: "测试", api: "https://e.example/drpy2.min.js", type: 3))
            XCTFail("应当抛错")
        } catch { XCTAssertTrue(error.localizedDescription.contains("JS"), error.localizedDescription) }
    }

    /// B 站拒绝没有登录 Cookie 的 jar，详情必然失败；改用 B 站公开接口取分集，再用已有的 mp4 方式播放
    func testBilibiliTitlesOpenWithoutTheJar() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: false, error: "JsonSyntaxException: Expected BEGIN_OBJECT but was STRING at line 1 column 1 path $"))
        let http = BilibiliHTTP()
        let client = ManagedAndroidSpiderClient(transport: transport, http: http), site = Site(name: "哔哩", api: "csp_Bili", type: 3)
        let vod = try await client.detail(site: site, vodId: "BV1MJS5z8EwS@117850345838823")
        XCTAssertEqual(vod.vod_name, "小学数学")
        let episodes = vod.episodes(group: try XCTUnwrap(vod.playGroups.first))
        XCTAssertEqual(episodes.map(\.title), ["第一课 1 2", "第二课"])
        let resolution = try await client.resolvePlay(site: site, vod: vod, episode: episodes[1])
        XCTAssertEqual(resolution.url, "https://upos.bilivideo.example/202.mp4")
        XCTAssertEqual(resolution.headers["Referer"], "https://www.bilibili.com/")   // 不带会被视频服务器回 403
    }

    private func resolve(_ answer: [String: JSONValue]) async throws -> PlayResolution {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(id: "1", ok: true, data: .object(answer)))
        return try await ManagedAndroidSpiderClient(transport: transport).resolvePlay(
            site: Site(name: "测试", api: "csp_Test", type: 3), vod: Vod(vod_id: 1, vod_name: "v"),
            episode: Episode(title: "1", url: "id", group: "g", index: 0))
    }

    func testPlayResponseRequiresUrl() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true, data: .object(["value": .string("missing")])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)
        let vod = Vod(vod_id: 1, vod_name: "片")
        let episode = Episode(title: "第1集", url: "https://example.invalid/ep", group: "直连", index: 0)

        do {
            _ = try await client.resolvePlayUrl(site: site, vod: vod, episode: episode)
            XCTFail("应当拒绝缺少 url 的响应")
        } catch let error as ManagedAndroidSpiderError {
            guard case .invalidResponse(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssertTrue(message.contains("没有给出播放地址"), "用户看得懂的原因，不是「缺少 url」: \(message)")
        }
    }

    func testBridgeErrorIsSurfaced() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: false, error: "class not found"
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        do {
            _ = try await client.search(site: site, keyword: "测试", page: 1)
            XCTFail("应当抛出 Bridge 错误")
        } catch let error as ManagedAndroidSpiderError {
            guard case .bridge(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            // ok=false "class not found" 包装成可行动的中文结论（jar 与配置不匹配）
            XCTAssertEqual(message, "源的接口类缺失（jar 与站点配置不匹配），请换源或更新配置")
        }
    }

    // ok=false 的 Java 崩溃栈不该原样给用户：原始细节进日志（PlayerLog），
    // UI 只看到可行动的中文结论。
    func testJavaCrashBridgeErrorIsFriendlyWrapped() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: false,
            error: "NullPointerException: Attempt to invoke virtual method 'java.util.List com.github.catvod.spider.merge.F1.yq()' on a null object reference"
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("应当抛错")
        } catch let error as ManagedAndroidSpiderError {
            guard case .bridge(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssertTrue(message.contains("源内部错误"), "message = \(message)")
            XCTAssertFalse(message.contains("NullPointerException"), "原始崩溃栈不该给用户: \(message)")
        }
    }

    // UnknownHostException 含 "Exception"，但它是网络失效不是 spider 崩溃——
    // 网络特征判定必须先于泛化 Exception 包装。
    func testNetworkSignatureBridgeErrorGetsNetworkHint() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: false, error: "java.net.UnknownHostException: api.example.com"
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("应当抛错")
        } catch let error as ManagedAndroidSpiderError {
            guard case .bridge(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssertTrue(message.contains("模拟器网络异常"), "message = \(message)")
            XCTAssertFalse(message.contains("spider 执行崩溃"), "网络失效不该误报为崩溃: \(message)")
        }
    }

    /// 用着用着断网：打开一个源就该发现并重启，再问一次，页面照常显示内容，不用用户自己重试
    func testSourceOpenedWithoutInternetRecoversByItself() async throws {
        for fixedCategories in [false, true] {
            let transport = CutOffTransport(fixedCategories: fixedCategories)
            let client = ManagedAndroidSpiderClient(transport: transport)
            let page = try await client.browse(site: Site(name: "源", api: "csp_S", type: 3), category: "电影", page: 1)
            let restarts = await transport.restarts
            XCTAssertEqual(restarts, 1)
            XCTAssertEqual(page.list.map(\.vod_name), ["片"])
        }
    }

    /// 有的源（如酷狗音乐）首页只有分类、没有内容，这很正常：不自检，否则打开它要多等一两秒
    func testCategoriesWithoutFilmsDoNotCheckTheEmulator() async throws {
        let transport = CutOffTransport(hasInternet: true, fixedCategories: true)
        let client = ManagedAndroidSpiderClient(transport: transport)
        let categories = try await client.categories(site: Site(name: "源", api: "csp_S", type: 3))
        let checks = await transport.checks
        XCTAssertEqual(categories, ["电影"])
        XCTAssertEqual(checks, 0)
    }

    /// 搜索时断网，许多源一起失败，自检和重启期间也在继续：只重启一次（第二次会打断正在启动的模拟器），
    /// 而且每个源都要等它启动好再问一次，否则这场搜索几乎什么都找不到
    func testManySourcesFailingAtOnceRestartTheEmulatorOnceAndAllRecover() async throws {
        let transport = CutOffTransport()
        let found = await searchManySources(ManagedAndroidSpiderClient(transport: transport))
        let restarts = await transport.restarts
        XCTAssertEqual(restarts, 1)
        XCTAssertEqual(found, 12)
    }

    /// 没搜到很常见：模拟器正常时，一次搜索只自检一次，不重启
    func testManyEmptyAnswersCheckAWorkingEmulatorOnce() async throws {
        let transport = CutOffTransport(hasInternet: true)
        _ = await searchManySources(ManagedAndroidSpiderClient(transport: transport))
        let checks = await transport.checks, restarts = await transport.restarts
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(restarts, 0)
    }

    /// 自检时换页面、或搜索的限时到了，那次请求会被取消；自检照样要有结论，否则一分钟内都发现不了断网
    func testCheckFinishesWhenItsRequestIsCancelled() async throws {
        let transport = CutOffTransport()
        let client = ManagedAndroidSpiderClient(transport: transport)
        let search = Task { try? await client.search(site: Site(name: "源", api: "csp_S", type: 3), keyword: "片", page: 1) }
        let deadline = Date().addingTimeInterval(3)
        while await transport.checks == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        search.cancel()
        _ = await search.value
        let restarts = await transport.restarts
        XCTAssertEqual(restarts, 1)
    }

    /// 有的断网是请求一直没有应答，到搜索的 12 秒限时被取消：也要自检，否则整场搜索全部超时都发现不了
    func testRequestsThatHangUntilTheyAreCancelledAlsoCheckTheEmulator() async throws {
        let transport = CutOffTransport(hangs: true)
        let client = ManagedAndroidSpiderClient(transport: transport)
        let search = Task { try await client.search(site: Site(name: "源", api: "csp_S", type: 3), keyword: "片", page: 1) }
        let deadline = Date().addingTimeInterval(3)
        while await transport.requests == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        search.cancel()
        _ = await search.result
        let restarts = await transport.restarts
        XCTAssertEqual(restarts, 1)
    }

    /// 同时搜 12 个源，返回有结果的个数
    private func searchManySources(_ client: ManagedAndroidSpiderClient) async -> Int {
        await withTaskGroup(of: Bool.self) { group in
            for number in 1...12 {
                group.addTask {
                    let page = try? await client.search(site: Site(name: "源\(number)", api: "csp_S", type: 3), keyword: "片", page: 1)
                    return page?.list.isEmpty == false
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
    }

    // 非 Java 异常的自定义错误信息（如限流提示）原样透出
    func testCustomBridgeErrorPassesThrough() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: false, error: "今日访问次数受限，请稍后再试"
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("应当抛错")
        } catch let error as ManagedAndroidSpiderError {
            guard case .bridge(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssertEqual(message, "今日访问次数受限，请稍后再试")
        }
    }

    func testConfigLevelSpiderURLFillsMissingSiteJar() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object(["categories": .array([])])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        await client.setGlobalSpiderURL("https://example.com/tvbox.jar")
        let site = Site(name: "饭太硬", api: "csp_Test", type: 3)

        _ = try await client.categories(site: site)

        let request = await transport.lastRequest()
        XCTAssertEqual(request?.site.jar, "https://example.com/tvbox.jar")
    }

    // 实测：dex spider 的 detail 返回 FongMi/CatVod 信封 {"list":[vod]}，
    // 直接按 Vod 解码得到全空字段 → 详情页「未知/空白/无链接」
    func testDetailDecodesListEnvelope() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object(["list": .array([.object([
                "vod_id": .number(93431),
                "vod_name": .string("剧场版 紧急审讯室"),
                "vod_play_from": .string("线路1$$$线路2"),
                "vod_play_url": .string("第1集|https://a/1.m3u8$$$第1集|https://b/1.m3u8")
            ])])])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        let vod = try await client.detail(site: site, vodId: "93431")

        XCTAssertEqual(vod.vod_name, "剧场版 紧急审讯室")
        XCTAssertEqual(vod.vod_id, 93431)
        XCTAssertNotNil(vod.vod_play_url)
    }

    // detail 直接返回 Vod（无信封）的形态也要兼容
    func testDetailDecodesDirectVod() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object([
                "vod_id": .number(5),
                "vod_name": .string("直连片"),
                "vod_play_url": .string("第1集|https://a/1.m3u8")
            ])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        let vod = try await client.detail(site: site, vodId: "5")
        XCTAssertEqual(vod.vod_name, "直连片")
    }

    // class 键在但数组为空（dm84 宕机实测返回）：应提示源站无响应，而非格式错误
    func testCategoriesEmptyClassGivesSourceSiteHint() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object(["parse": .number(0), "jx": .number(0), "filters": .object([:]), "list": .array([]), "class": .array([])])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("应当抛出源站无响应错误")
        } catch let error as ManagedAndroidSpiderError {
            guard case .invalidResponse = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssert(error.localizedDescription.contains("源站当前无响应"), "error.localizedDescription = \(error.localizedDescription)")
        }
    }

    // class 键完全缺失：保持原有格式错误信息
    func testCategoriesMissingClassKeepsFormatError() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true,
            data: .object(["list": .array([])])
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "测试", api: "csp_Test", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("应当抛出格式错误")
        } catch let error as ManagedAndroidSpiderError {
            guard case .invalidResponse = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssert(error.localizedDescription.contains("缺少 class/type_id/type_name"), "error.localizedDescription = \(error.localizedDescription)")
        }
    }

    // HANDOFF 已知问题 #1：csp_ 源 categories/detail 返回空数据是源侧问题
    // （源失效/站点接口与配置不匹配/缺 ext），不是 jar 缺类——jar 真缺类时
    // Bridge 返回 ok=false "class not found"（见 testBridgeErrorIsSurfaced）。
    // 提示应指导「源不可用」，不再误导用户去查 jar。
    func testEmptyDetailResponseSaysSourceUnavailableNotJarMissing() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true, data: .string("")
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "玩偶哥哥", api: "csp_WoogeGuard", type: 3)

        do {
            _ = try await client.detail(site: site, vodId: "123")
            XCTFail("空 detail 响应应当抛错")
        } catch let error as ManagedAndroidSpiderError {
            guard case .invalidResponse(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssertTrue(message.contains("源「玩偶哥哥」不可用"), "message = \(message)")
            XCTAssertFalse(message.contains("jar 里可能没有"), "不应误导查 jar: \(message)")
            XCTAssertFalse(message.contains("operation="), "调试后缀不该给用户: \(message)")
        }
    }

    func testEmptyCategoriesResponseSaysSourceUnavailableNotJarMissing() async throws {
        let transport = FakeDexTransport(response: AndroidDexBridgeResponse(
            id: "1", ok: true, data: .string("")
        ))
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "厂长", api: "csp_CzSpp", type: 3)

        do {
            _ = try await client.categories(site: site)
            XCTFail("空 categories 响应应当抛错")
        } catch let error as ManagedAndroidSpiderError {
            guard case .invalidResponse(let message) = error else {
                return XCTFail("错误类型不对: \(error)")
            }
            XCTAssertTrue(message.contains("源「厂长」不可用"), "message = \(message)")
            XCTAssertFalse(message.contains("jar 里可能没有"), "不应误导查 jar: \(message)")
            XCTAssertFalse(message.contains("operation="), "调试后缀不该给用户: \(message)")
        }
    }

    /// 不同配置里 key 相同的源可能完全不是一个站：换一份配置后，不能沿用上一份记下的分类
    func testCategoriesAreNotSharedBetweenSourcesWithTheSameKey() async throws {
        func answer(_ name: String) -> AndroidDexBridgeResponse {
            AndroidDexBridgeResponse(id: "1", ok: true, data: .object(["categories": .array([.string(name)])]))
        }
        let client = ManagedAndroidSpiderClient(transport: FakeDexTransport(responses: [answer("NBA"), answer("电影")]))
        let sports = try await client.categories(site: Site(key: "瓜子", name: "体育", api: "csp_A", type: 3))
        let films = try await client.categories(site: Site(key: "瓜子", name: "影视", api: "csp_B", type: 3))
        XCTAssertEqual(sports, ["NBA"])
        XCTAssertEqual(films, ["电影"])
    }

    /// 源的应答常是一段 JSON 文本：里面很长的数字 id 要原样用来打开详情
    func testLongNumericIdSurvivesFromListToDetail() async throws {
        let list = AndroidDexBridgeResponse(id: "1", ok: true, data: .string(#"{"list":[{"vod_id":1234567890123456789,"vod_name":"片"}]}"#))
        let transport = FakeDexTransport(response: list)
        let client = ManagedAndroidSpiderClient(transport: transport)
        let site = Site(name: "源", api: "csp_S", type: 3)
        let film = try await client.search(site: site, keyword: "片", page: 1).list[0]
        _ = try await client.detail(site: site, vodId: film.displayId)
        let request = await transport.lastRequest()
        XCTAssertEqual(request?.arguments["vodId"], .string("1234567890123456789"))
    }
}
