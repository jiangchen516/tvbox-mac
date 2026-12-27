// StreamPreflightTests.swift — 代理播放地址预检（全离线）
import XCTest
@testable import TVBoxMacCore

private struct ClosureHTTP: HTTPFetching {
    let handler: @Sendable (URL) async throws -> (Data, HTTPResponse)

    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        try await handler(url)
    }
}

final class StreamPreflightTests: XCTestCase {
    private let proxy = URL(string: "http://127.0.0.1:19978/proxy/media/abc")!

    func testNonProxyURLPassesThroughWithoutRequest() async throws {
        let http = ClosureHTTP { _ in
            XCTFail("普通直链不应触发预检请求")
            throw URLError(.badURL)
        }
        let preflight = StreamPreflight(http: http)
        let url = URL(string: "https://example.com/a.m3u8")!
        let result = try await preflight.prepare(url, headers: [:])
        XCTAssertEqual(result, url)
    }

    func testProxyPlaylistPassesThrough() async throws {
        let http = ClosureHTTP { _ in
            (Data("#EXTM3U\n#EXTINF:3,\nhttp://example.com/a.ts\n".utf8),
             HTTPResponse(url: nil, statusCode: 200))
        }
        let result = try await StreamPreflight(http: http).prepare(proxy, headers: [:])
        XCTAssertEqual(result, proxy)
    }

    func testProxyBareURLFallsBackToUpstream() async throws {
        let upstream = URL(string: "https://up.example/a.m3u8")!
        let http = ClosureHTTP { url in
            if url == upstream {
                return (Data("#EXTM3U\n".utf8), HTTPResponse(url: url, statusCode: 200))
            }
            return (Data(upstream.absoluteString.utf8), HTTPResponse(url: url, statusCode: 200))
        }
        let result = try await StreamPreflight(http: http).prepare(proxy, headers: [:])
        XCTAssertEqual(result, upstream)
    }

    /// 源有时把原站的播放列表原样交出来，分片只是相对文件名：Bridge 上没有这些文件（410），要改播原地址
    func testRelativeSegmentsPlayFromTheOriginalAddress() async throws {
        let original = URL(string: "https://cdn.example/show/index.m3u8")!
        let http = ClosureHTTP { url in
            (Data("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\n0000000.ts\n".utf8), HTTPResponse(url: url, statusCode: 200))
        }
        let result = try await StreamPreflight(http: http).prepare(proxy, headers: [:], original: original)
        XCTAssertEqual(result, original)
    }

    /// 不知道原地址时立即报错换线路，不让播放器去要 Bridge 上不存在的文件
    func testRelativeSegmentsWithoutTheOriginalFailRightAway() async {
        let http = ClosureHTTP { url in
            (Data("#EXTM3U\n#EXTINF:3,\n0000000.ts\n".utf8), HTTPResponse(url: url, statusCode: 200))
        }
        do {
            _ = try await StreamPreflight(http: http).prepare(proxy, headers: [:])
            XCTFail("应当抛错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("分片地址"), error.localizedDescription)
        }
    }

    /// 预检只取列表开头：完整地址正好被截断在 "htt" 时不能误判成相对文件名
    func testAddressCutOffByTheProbeIsNotRelative() {
        XCTAssertFalse(StreamPreflight.startsWithRelativeEntry("#EXTM3U\n#EXTINF:3,\nhtt"))
        XCTAssertTrue(StreamPreflight.startsWithRelativeEntry("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n1000k/hls/index.m3u8"))
    }

    /// 源处理过的列表（去广告、改成完整地址）仍走 Bridge，不因为知道原地址就绕开
    func testProcessedPlaylistStaysOnTheBridge() async throws {
        let http = ClosureHTTP { url in
            (Data("#EXTM3U\n#EXTINF:3,\nhttp://127.0.0.1:9979/proxy?do=seg&n=0\n".utf8), HTTPResponse(url: url, statusCode: 200))
        }
        let result = try await StreamPreflight(http: http)
            .prepare(proxy, headers: [:], original: URL(string: "https://cdn.example/show/index.m3u8"))
        XCTAssertEqual(result, proxy)
    }

    func testProxy403Throws() async {
        let http = ClosureHTTP { url in (Data(), HTTPResponse(url: url, statusCode: 403)) }
        do {
            _ = try await StreamPreflight(http: http).prepare(proxy, headers: [:])
            XCTFail("应报 HTTP 403")
        } catch let error as StreamPreflightError {
            guard case .httpStatus(403) = error else { return XCTFail("错误类型不对: \(error)") }
        } catch {
            XCTFail("错误类型不对: \(error)")
        }
    }

    func testProxyHTMLThrowsNotPlaylist() async {
        let http = ClosureHTTP { url in
            (Data("<html>blocked</html>".utf8), HTTPResponse(url: url, statusCode: 200))
        }
        do {
            _ = try await StreamPreflight(http: http).prepare(proxy, headers: [:])
            XCTFail("应报不是播放列表")
        } catch let error as StreamPreflightError {
            guard case .notPlaylist = error else { return XCTFail("错误类型不对: \(error)") }
        } catch {
            XCTFail("错误类型不对: \(error)")
        }
    }
}
