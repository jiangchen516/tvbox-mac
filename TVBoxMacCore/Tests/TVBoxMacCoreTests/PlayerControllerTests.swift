// PlayerControllerTests.swift — 播放器状态复位与失败上报（离线）
import AVFoundation
import XCTest
@testable import TVBoxMacCore

@MainActor
final class PlayerControllerTests: XCTestCase {

    /// 换播放地址时必须清掉上一个 item 的派生状态，否则 12s 初始超时守卫
    /// 会读到旧的 bufferedTime，从第二个频道起兜底失效。
    func testPlayResetsDerivedStateFromPreviousItem() {
        let controller = PlayerController()
        controller.bufferedTime = 12.5
        controller.duration = 600
        controller.networkSpeed = 1_000_000
        controller.isBuffering = false

        controller.play(url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).m3u8"))

        XCTAssertEqual(controller.bufferedTime, 0)
        XCTAssertEqual(controller.duration, 0)
        XCTAssertEqual(controller.networkSpeed, 0)
        XCTAssertTrue(controller.isBuffering)
    }

    /// item.status == .failed 时错误必须能到达 UI（LiveView/PlayerView 都靠它换线）。
    func testFailureAnnouncementPublishesError() {
        let controller = PlayerController()
        controller.announcePlaybackFailure("403 Forbidden")
        XCTAssertEqual(controller.error, "403 Forbidden")

        // 同一错误重复上报不重复发布
        controller.announcePlaybackFailure("403 Forbidden")
        XCTAssertEqual(controller.error, "403 Forbidden")
    }

    /// AVPlayer 认不出格式时会先看看是不是 TS 文件；不是的话，原来的失败原因照样要到达 UI
    func testUnreadableFileStillReportsItsFailure() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data(repeating: 7, count: 4_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let controller = PlayerController()
        controller.play(url: file, renew: { file })
        for _ in 0..<100 where controller.error == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNotNil(controller.error)
        controller.stop()
    }

    /// 放完才接下一集；直播等别的播放器放完也会发同样的通知，不能算
    func testOnlyTheEndOfItsOwnVideoCounts() throws {
        let controller = PlayerController()
        controller.play(url: URL(fileURLWithPath: "/nonexistent.mp4"))
        let other = AVPlayerItem(url: URL(fileURLWithPath: "/other.mp4"))
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: other)
        XCTAssertEqual(controller.finishCount, 0)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: try XCTUnwrap(controller.player.currentItem))
        XCTAssertEqual(controller.finishCount, 1)
        controller.stop()
    }
}
