// WebViewParserTests.swift — parse=1 网页解析：页面用 data: URL 提供，不联网
#if canImport(WebKit)
import XCTest
@testable import TVBoxMacCore

@MainActor
final class WebViewParserTests: XCTestCase {

    /// 解析器全局共用一个实例：第二个页面必须解析出自己的流，而不是一直等到超时
    func testSecondPageResolvesAfterFirst() async throws {
        let parser = WebViewParser()
        for name in ["first", "second"] {
            let stream = "https://media.invalid/\(name).m3u8"
            let url = try await parser.resolve(Self.page(opening: stream))
            XCTAssertEqual(url.absoluteString, stream)
        }
    }

    /// 页面只 open 不 send：会触发解析钩子，但不产生网络请求
    private static func page(opening stream: String) -> URL {
        let html = "<script>new XMLHttpRequest().open('GET', '\(stream)')</script>"
        return URL(string: "data:text/html;base64,\(Data(html.utf8).base64EncodedString())")!
    }
}
#endif
