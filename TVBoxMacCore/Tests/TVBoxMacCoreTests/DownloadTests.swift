// DownloadTests.swift — 下载器播放列表解析（离线）
import Network
import XCTest
@testable import TVBoxMacCore

/// 只在本机的小服务器：按路径（含参数）回固定内容
final class LocalServer: @unchecked Sendable {
    private let listener: NWListener
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(pages: [String: String]) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first ?? ""
                let body = pages[String(path)]
                let head = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Length: \(body?.utf8.count ?? 0)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + (body ?? "")).utf8), contentContext: .finalMessage,
                                isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        while port == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    deinit { listener.cancel() }
}

final class DownloadTests: XCTestCase {
    func testMasterPicksHighestBandwidth() throws {
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080
        high/index.m3u8
        """
        let url = DownloadManager.bestVariant(in: text, base: URL(string: "https://cdn.example/master.m3u8")!)
        XCTAssertEqual(url?.absoluteString, "https://cdn.example/high/index.m3u8")
    }

    func testMediaPlaylistParsesSegmentsAndDurations() throws {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:9.009,
        seg0.ts
        #EXTINF:8.5,
        https://cdn.example/seg1.ts
        #EXT-X-ENDLIST
        """
        let items = try DownloadManager.parseMediaPlaylist(
            text, base: URL(string: "https://cdn.example/path/index.m3u8")!)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].duration, 9.009, accuracy: 0.001)
        XCTAssertEqual(items[0].url.absoluteString, "https://cdn.example/path/seg0.ts")
        XCTAssertEqual(items[1].url.absoluteString, "https://cdn.example/seg1.ts")
    }

    func testEncryptedPlaylistDetected() {
        XCTAssertTrue(DownloadManager.isEncrypted("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"k.bin\""))
        XCTAssertFalse(DownloadManager.isEncrypted("#EXTM3U\n#EXT-X-KEY:METHOD=NONE"))
    }

    func testSanitizeTitle() {
        XCTAssertEqual(DownloadManager.sanitize("片名/第1集: 试看"), "片名-第1集- 试看")
    }

    /// 直链常常没有扩展名，内容却是整个 TS 文件：存成 .mp4 会打不开
    func testTransportStreamIsSavedAsTS() throws {
        let link = try XCTUnwrap(URL(string: "https://cdn.example/abc?sign=1"))
        let ts = Data((0..<5 * 188).map { $0 % 188 == 0 ? 0x47 : 0xff })
        XCTAssertEqual(DownloadManager.fileExtension(for: link, head: ts), "ts")
        XCTAssertEqual(DownloadManager.fileExtension(for: link, head: Data("....ftypisom".utf8)), "mp4")
        XCTAssertEqual(DownloadManager.fileExtension(for: try XCTUnwrap(URL(string: "https://cdn.example/a.mkv")), head: Data()), "mkv")
    }

    /// 安卓代理给的播放列表：地址里没有 .m3u8，条目写的是模拟器内部地址。
    /// 以前只存下几百字节的列表，还叫 .mp4
    func testPlaylistBehindTheEmulatorIsDownloadedWithItsSegments() async throws {
        let inner = "http://127.0.0.1:9979/proxy?do="
        let server = try await LocalServer(pages: [
            "/proxy/media/abc": "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000\n\(inner)list\n",
            "/proxy?mediaSessionID=abc&do=list": "#EXTM3U\n#EXTINF:4,\n\(inner)1\n#EXTINF:3,\n\(inner)2\n#EXT-X-ENDLIST\n",
            "/proxy?mediaSessionID=abc&do=1": "one",
            "/proxy?mediaSessionID=abc&do=2": "two"
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await DownloadManager(directory: directory).download(
            mediaURL: XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/proxy/media/abc")), headers: [:], title: "片")
        XCTAssertTrue(result.isPlaylist)
        let folder = directory.appendingPathComponent("片")
        XCTAssertEqual(try? String(contentsOf: folder.appendingPathComponent("seg00000.ts"), encoding: .utf8), "one")
        XCTAssertEqual(try? String(contentsOf: folder.appendingPathComponent("seg00001.ts"), encoding: .utf8), "two")
    }
}
