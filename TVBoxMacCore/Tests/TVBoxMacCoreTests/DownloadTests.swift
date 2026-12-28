// DownloadTests.swift — 下载器播放列表解析（离线）
import XCTest
@testable import TVBoxMacCore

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
}
