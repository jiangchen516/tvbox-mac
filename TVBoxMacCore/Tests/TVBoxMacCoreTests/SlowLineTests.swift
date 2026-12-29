// SlowLineTests.swift — 慢的线路和死的线路：播放器都是等不到画面，要分得出来
#if os(macOS)
import AVFoundation
import XCTest
@testable import TVBoxMacCore

@MainActor
final class SlowLineTests: XCTestCase {
    /// 播放列表正常，播放器要的分片一直没有应答；自己去查时给 segment（nil：也没有应答）
    private func line(_ segment: String?) async throws -> (server: LoopbackServer, url: URL) {
        let server = try LoopbackServer { target in
            switch target {
            case "/index.m3u8": return "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:4,\n1.ts\n#EXT-X-ENDLIST\n"
            case "/1.ts": return segment
            default: return nil
            }
        }
        server.ignores = { $0.target == "/1.ts" && (segment == nil || $0.headers["user-agent"] != LineCheck.userAgent) }
        let port = await server.start()
        return (server, URL(string: "http://127.0.0.1:\(port)/index.m3u8")!)
    }

    /// 服务器远、文件索引大时，播放器要十几秒才攒够：视频取得到就继续等，不能当成死线路
    func testLineThatDeliversSlowlyIsNotGivenUp() async throws {
        let (server, url) = try await line(String(repeating: "G\0", count: 2_000))
        defer { server.stop() }
        let controller = PlayerController()
        defer { controller.stop() }
        controller.loadingLimit = 1.5
        controller.play(url: url)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertNil(controller.error)
        XCTAssertEqual(controller.deliversVideo, true, "自动换线路时会参考")
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertNotNil(controller.error, "也不能一直等下去")
    }

    func testLineWithoutVideoIsGivenUp() async throws {
        let (server, url) = try await line(nil)
        defer { server.stop() }
        let controller = PlayerController()
        defer { controller.stop() }
        controller.loadingLimit = 1.5
        controller.play(url: url)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(controller.error)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertNotNil(controller.error)
    }

    // MARK: - 先加载好，换过去直接放

    func testLineIsLoadedSilentlyAndStartsWhereTheUserWas() async throws {
        let file = try Self.tone(seconds: 30)
        defer { try? FileManager.default.removeItem(at: file) }
        let controller = try await PlayerController.loaded(file)
        defer { controller.stop() }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.player.currentTime().seconds, 0, "还没换过去，不能自己往下放")

        let key = "test-\(UUID().uuidString)"
        UserDefaults.standard.set(12.0, forKey: "tvboxpos.\(key)")
        defer { UserDefaults.standard.removeObject(forKey: "tvboxpos.\(key)") }
        controller.player.isMuted = true
        controller.setPositionKey(key)
        controller.startLoaded()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertGreaterThan(controller.player.currentTime().seconds, 12)
    }

    func testLineThatDoesNotLoadReportsWhy() async throws {
        let server = try LoopbackServer { _ in nil }
        let port = await server.start()
        defer { server.stop() }
        do {
            _ = try await PlayerController.loaded(URL(string: "http://127.0.0.1:\(port)/index.m3u8")!)
            XCTFail("404 不能算加载好")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    /// 播放列表打得开、分片取不到：播放器自己要 12 秒才放弃，后台加载时马上就能知道
    func testDeadLineIsSortedOutWhileLoading() async throws {
        let (server, url) = try await line("<html>请换一条线路</html>")
        defer { server.stop() }
        let start = Date()
        do {
            _ = try await PlayerController.loaded(url)
            XCTFail("没有视频，不能算加载好")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// 一段正弦音，当作能播的文件
    private static func tone(seconds: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tvbox-tone-\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(8_000 * seconds))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = sinf(Float(i) * 0.3) * 0.1 }
        try file.write(from: buffer)
        return url
    }
}
#endif
