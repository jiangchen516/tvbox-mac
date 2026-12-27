// BridgePlaylistTests.swift — Bridge 代理 HLS 的地址改写（纯文本）
import XCTest
@testable import TVBoxMacCore

final class BridgePlaylistTests: XCTestCase {
    private let media = URL(string: "http://127.0.0.1:19978/proxy/media/abc")!

    /// 分片和密钥指向模拟器内部端口：改走宿主机可达的会话地址；公网地址和其余行原样保留
    func testEmulatorAddressesGoThroughTheMediaSession() {
        let playlist = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1:9979/proxy?do=key&id=1",IV=0x01
        #EXTINF:4.0,
        http://127.0.0.1:9979/proxy?do=seg&url=https%3A%2F%2Fcdn.example%2F1.ts
        #EXTINF:4.0,
        https://cdn.example/2.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(BridgePlaylist.rewrite(playlist, mediaURL: media), """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1:19978/proxy?mediaSessionID=abc&do=key&id=1",IV=0x01
        #EXTINF:4.0,
        http://127.0.0.1:19978/proxy?mediaSessionID=abc&do=seg&url=https%3A%2F%2Fcdn.example%2F1.ts
        #EXTINF:4.0,
        https://cdn.example/2.ts
        #EXT-X-ENDLIST
        """)
    }

    /// 参数里嵌套的内部地址是给模拟器里的 spider 用的，不能动
    func testNestedAddressInsideAQueryIsKept() {
        let line = "http://127.0.0.1:9979/proxy?do=seg&url=http://127.0.0.1:9979/proxy?do=raw"
        XCTAssertEqual(BridgePlaylist.rewrite(line, mediaURL: media),
                       "http://127.0.0.1:19978/proxy?mediaSessionID=abc&do=seg&url=http://127.0.0.1:9979/proxy?do=raw")
    }

    /// 主列表里的条目仍是播放列表，必须再经 loader 改写一次；子列表沿用同一个会话
    func testVariantPlaylistsStayWithTheLoader() {
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000
        http://127.0.0.1:9979/proxy?do=m3u8&q=720
        """
        XCTAssertEqual(BridgePlaylist.rewrite(master, mediaURL: media), """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000
        tvboxbridge://127.0.0.1:19978/proxy?mediaSessionID=abc&do=m3u8&q=720
        """)

        let variant = URL(string: "http://127.0.0.1:19978/proxy?mediaSessionID=abc&do=m3u8&q=720")!
        XCTAssertEqual(BridgePlaylist.rewrite("http://127.0.0.1:9979/proxy?do=seg", mediaURL: variant),
                       "http://127.0.0.1:19978/proxy?mediaSessionID=abc&do=seg")
    }
}
