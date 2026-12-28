// LiveCacheTests.swift — 直播列表磁盘缓存兜底（离线）
import XCTest
@testable import TVBoxMacCore

private struct CacheOKHTTP: HTTPFetching {
    let data: Data
    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        (data, HTTPResponse(url: url, statusCode: 200))
    }
}

private struct CacheFailHTTP: HTTPFetching {
    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

final class LiveCacheTests: XCTestCase {
    func testFallsBackToDiskCacheWhenNetworkFails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = LiveSource(name: "测试源", url: "https://example.com/live.txt")

        let online = LiveClient(http: CacheOKHTTP(data: Data("央视,#genre#\nCCTV-1,http://example.com/a.m3u8".utf8)),
                                diskCacheDirectory: dir)
        let first = try await online.load(source)
        XCTAssertEqual(first.first?.channels.count, 1)

        let offline = LiveClient(http: CacheFailHTTP(), diskCacheDirectory: dir)
        let cached = try await offline.load(source)
        XCTAssertEqual(cached.first?.channels.first?.name, "CCTV-1")
    }

    func testWithoutCacheNetworkErrorStillThrows() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = LiveClient(http: CacheFailHTTP(), diskCacheDirectory: dir)
        do {
            _ = try await client.load(LiveSource(name: "x", url: "https://example.com/none.txt"))
            XCTFail("没有缓存时应抛错")
        } catch let error as LiveError {
            guard case .requestFailed = error else { return XCTFail("错误类型不对: \(error)") }
        } catch {
            XCTFail("错误类型不对: \(error)")
        }
    }

    /// 服务器有应答但列表突然空了（只剩 m3u 头、换成一张网页）：和断网一样用最近一次成功的列表
    func testFallsBackToDiskCacheWhenTheListIsSuddenlyEmpty() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = LiveSource(name: "测试源", url: "https://example.com/live.txt")
        let full = LiveClient(http: CacheOKHTTP(data: Data("央视,#genre#\nCCTV-1,http://example.com/a.m3u8".utf8)), diskCacheDirectory: dir)
        _ = try await full.load(source)

        let empty = LiveClient(http: CacheOKHTTP(data: Data("#EXTM3U x-tvg-url=\"https://example.com/e.xml\"\n".utf8)), diskCacheDirectory: dir)
        let cached = try await empty.load(source)
        XCTAssertEqual(cached.first?.channels.first?.name, "CCTV-1")
    }

    /// 被服务器拒绝时说清楚原因，而不是给一串网址
    func testRefusalIsExplained() async {
        struct Refusing: HTTPFetching {
            func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
                throw HTTPClientError.httpStatus(403, url.absoluteString)
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LiveCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try await LiveClient(http: Refusing(), diskCacheDirectory: dir).load(LiveSource(name: "x", url: "https://example.com/a.txt"))
            XCTFail("应当抛错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("拒绝访问"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("example.com"), error.localizedDescription)
        }
    }

    /// 不少直播源指向安卓里源程序自带的代理（127.0.0.1），Mac 上没有：要说明白，不能只报「连不上服务器」
    func testSourcesServedInsideAndroidAreExplained() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LiveCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try await LiveClient(http: CacheFailHTTP(), diskCacheDirectory: dir)
                .load(LiveSource(name: "x", url: "http://127.0.0.1:9978/proxy?do=live&type=txt"))
            XCTFail("应当抛错")
        } catch { XCTAssertTrue(error.localizedDescription.contains("安卓"), error.localizedDescription) }
    }

    /// txt 列表里某个网址混进了 "#EXTINF"：不能因此把整份列表当成 m3u（实测一份 6642 个频道的列表全部丢失）
    func testStrayExtinfInsideATxtListKeepsAllChannels() {
        let genres = LiveParser.parse("""
        央视,#genre#
        CCTV-1,http://example.com/1.m3u8
        诸暨新闻,http://example.com/2.m3u8#EXTINF:-1%20group-title=%22x%22
        CCTV-2,http://example.com/3.m3u8
        """)
        XCTAssertEqual(genres.first?.channels.map(\.name), ["CCTV-1", "诸暨新闻", "CCTV-2"])
        // 没有 #EXTM3U 开头、但有 #EXTINF 行的仍是 m3u
        XCTAssertEqual(LiveParser.parse("# 说明\n#EXTINF:-1,CCTV-3\nhttp://example.com/3.m3u8").first?.channels.map(\.name), ["CCTV-3"])
    }
}
