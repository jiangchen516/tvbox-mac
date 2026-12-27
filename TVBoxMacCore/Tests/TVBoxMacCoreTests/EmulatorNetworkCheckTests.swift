// EmulatorNetworkCheckTests.swift — 模拟器联网自检的判定（不联网）
import XCTest
@testable import TVBoxMacCore

final class EmulatorNetworkCheckTests: XCTestCase {

    /// - Parameters:
    ///   - viaBridge: 经模拟器能打开的站点（按域名片段）
    ///   - fromMac: 本机能否上网
    private func check(viaBridge: [String], fromMac: Bool) -> EmulatorNetworkCheck {
        EmulatorNetworkCheck(bridgePort: 19978) { url in
            guard url.host == "127.0.0.1" else { return fromMac }
            return viaBridge.contains { url.absoluteString.contains($0) }
        }
    }

    /// 半断网（实测形态）：个别站点还通，多数瞬间失败，本机正常 → 该重启模拟器
    func testMostSitesFailingOnlyInTheEmulatorMeansCutOff() async {
        let cutOff = await check(viaBridge: ["apple"], fromMac: true).emulatorIsCutOff()
        XCTAssertTrue(cutOff)
    }

    func testHealthyEmulatorIsNotCutOff() async {
        let cutOff = await check(viaBridge: ["baidu", "qq", "apple"], fromMac: true).emulatorIsCutOff()
        XCTAssertFalse(cutOff)
    }

    /// 单个检测站点打不开（被墙、维护）不能触发重启
    func testOneBlockedSiteIsTolerated() async {
        let cutOff = await check(viaBridge: ["baidu", "qq"], fromMac: true).emulatorIsCutOff()
        XCTAssertFalse(cutOff)
    }

    /// 本机自己就没网：重启模拟器没有意义
    func testOfflineMacIsNotTheEmulatorsFault() async {
        let cutOff = await check(viaBridge: [], fromMac: false).emulatorIsCutOff()
        XCTAssertFalse(cutOff)
    }
}
