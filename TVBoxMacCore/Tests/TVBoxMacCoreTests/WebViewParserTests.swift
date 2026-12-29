// WebViewParserTests.swift — parse=1 网页解析：页面用 data: URL 提供，不联网
#if canImport(WebKit)
import XCTest
@testable import TVBoxMacCore

@MainActor
final class WebViewParserTests: XCTestCase {

    /// 第二个页面必须解析出自己的流，而不是一直等到超时
    func testSecondPageResolvesAfterFirst() async throws {
        for name in ["first", "second"] {
            let stream = "https://media.invalid/\(name).m3u8"
            let url = try await WebViewParser().resolve(Self.page(opening: stream))
            XCTAssertEqual(url.absoluteString, stream)
        }
    }

    /// 上一部还在解析时用户换了一部：旧的取消后立即结束，不等它自己超时；新的不受影响
    func testNewPageReplacesTheOneStillLoading() async throws {
        let old = Task { try await WebViewParser().resolve(URL(string: "data:text/html,nothing")!, timeout: 10) }
        try await Task.sleep(nanoseconds: 300_000_000)

        let start = Date(), stream = "https://media.invalid/new.m3u8"
        old.cancel()
        let url = try await WebViewParser().resolve(Self.page(opening: stream))
        XCTAssertEqual(url.absoluteString, stream)
        do { _ = try await old.value; XCTFail("旧的解析应当结束") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
    }

    /// 几条线路一起查时，每条都可能要解析网页：不能互相打断
    func testTwoLinesWithWebPagesAreResolvedSideBySide() async throws {
        struct Pages: AndroidDexBridgeTransport {
            let pages: [String: String]
            func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
                guard case .object(let episode)? = request.arguments["episode"], case .string(let name)? = episode["url"] else { throw URLError(.badURL) }
                return AndroidDexBridgeResponse(id: request.id, ok: true,
                                                data: .object(["parse": .number(1), "url": .string(pages[name] ?? "")]))
            }
        }
        let names = ["a", "b"]
        let client = ManagedAndroidSpiderClient(transport: Pages(pages: Dictionary(uniqueKeysWithValues: names.map {
            ($0, Self.page(opening: "https://media.invalid/\($0).m3u8").absoluteString)
        })))
        let vod = Vod(vod_id: 1, vod_name: "影片", vod_play_from: "甲$$$乙", vod_play_url: "1$a$$$1$b")
        let site = Site(key: "k", name: "k", api: "csp_X", type: 3)
        let found = await withTaskGroup(of: String?.self) { group in
            for line in ["甲", "乙"] {
                group.addTask { try? await client.resolvePlay(site: site, vod: vod, episode: vod.episodes(group: line)[0]).url }
            }
            return await group.reduce(into: Set<String>()) { if let url = $1 { $0.insert(url) } }
        }
        XCTAssertEqual(found, ["https://media.invalid/a.m3u8", "https://media.invalid/b.m3u8"])
    }

    /// 页面只 open 不 send：会触发解析钩子，但不产生网络请求
    private static func page(opening stream: String) -> URL {
        let html = "<script>new XMLHttpRequest().open('GET', '\(stream)')</script>"
        return URL(string: "data:text/html;base64,\(Data(html.utf8).base64EncodedString())")!
    }
}
#endif
