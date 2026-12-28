// PlaybackPositionTests.swift — 续播位置：换线路、看完、升级前的旧位置
import XCTest
@testable import TVBoxMacCore

@MainActor
final class PlaybackPositionTests: XCTestCase {
    private let first = "测试#\(UUID().uuidString)", second = "测试#\(UUID().uuidString)"

    override func tearDown() {
        for key in [first, second] { UserDefaults.standard.removeObject(forKey: "tvboxpos.\(key)") }
    }

    private func saved(_ key: String) -> Double? { UserDefaults.standard.object(forKey: "tvboxpos.\(key)") as? Double }

    /// 两条线路认不出是同一集时，换线路也要接着看
    func testPositionIsHandedOverToAnotherLine() {
        let controller = PlayerController()
        controller.setPositionKey(first)
        controller.currentTime = 50
        controller.handOverPosition(to: second)
        XCTAssertEqual(saved(second), 50)
    }

    /// 线路一打开就失败，还没播过：接上次看到的位置，不能记成 0
    func testLineThatNeverPlayedHandsOverTheSavedPosition() {
        UserDefaults.standard.set(50.0, forKey: "tvboxpos.\(first)")
        let controller = PlayerController()
        controller.setPositionKey(first)
        controller.handOverPosition(to: second)
        XCTAssertEqual(saved(second), 50)
    }

    /// 看完的集下次从头放，不能停在片尾
    func testFinishedEpisodeStartsFromTheBeginningNextTime() {
        let controller = PlayerController()
        controller.setPositionKey(first)
        controller.duration = 100
        controller.currentTime = 60
        controller.savePosition()
        XCTAssertEqual(saved(first), 60)
        controller.currentTime = 99
        controller.savePosition()
        XCTAssertNil(saved(first))
    }

    /// 关窗口会停两次（窗口关闭通知、视图消失），第二次不能又把片尾记下来
    func testStoppingTwiceDoesNotSaveTheEndOfAFinishedEpisode() {
        let controller = PlayerController()
        controller.setPositionKey(first)
        controller.duration = 100
        controller.currentTime = 99
        controller.stop()
        controller.stop()
        XCTAssertNil(saved(first))
    }

    /// 升级前每条线路各记各的：旧位置要接过来；已经有共用的位置时，取看得更远的
    func testPositionSavedForALineBeforeTheUpdateIsKept() {
        UserDefaults.standard.set(50.0, forKey: "tvboxpos.\(second)")
        PlayerController().setPositionKey(first, old: second)
        XCTAssertEqual(saved(first), 50)
        XCTAssertNil(saved(second), "搬走就删掉，否则看完以后旧位置又会回来")

        UserDefaults.standard.set(20.0, forKey: "tvboxpos.\(second)")
        PlayerController().setPositionKey(first, old: second)
        XCTAssertEqual(saved(first), 50)
    }
}
