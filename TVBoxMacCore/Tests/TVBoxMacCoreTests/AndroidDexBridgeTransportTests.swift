// AndroidDexBridgeTransportTests.swift — 发给 Bridge 的请求格式（不联网）
import XCTest
@testable import TVBoxMacCore

final class AndroidDexBridgeTransportTests: XCTestCase {

    private func wire(_ site: Site) throws -> [String: Any] {
        let request = BridgeInvokeRequest(request: AndroidDexBridgeRequest(operation: "categories", site: site))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    }

    /// Bridge 把 configurationID 变化当作「切换配置」：等所有进行中的调用结束才执行下一个。
    /// 每个源各用一个 ID 时，全站搜索会退化成一个接一个，后面的源全部超时。
    func testAllSourcesShareOneConfigurationSoTheyRunInParallel() throws {
        let first = try wire(Site(key: "a", name: "甲", api: "csp_A", type: 3, ext: .string("x"), jar: "https://e.example/a.jar"))
        let second = try wire(Site(key: "b", name: "乙", api: "csp_B", type: 3, ext: .string("y"), jar: "https://e.example/b.jar"))
        XCTAssertEqual(first["configurationID"] as? String, second["configurationID"] as? String)
        XCTAssertEqual(first["hosts"] as? [String], second["hosts"] as? [String])
        // 媒体会话按 providerOwnerID 归属，仍要逐源区分
        XCTAssertNotEqual(first["providerOwnerID"] as? String, second["providerOwnerID"] as? String)
    }

    /// 配置里的 ext 地址前后常带空格。源会拿它直接拼网址，不去掉就每个分类都是空的
    func testSpacesAroundExtAreRemoved() throws {
        let request = try wire(Site(key: "a", name: "甲", api: "csp_A", type: 3, ext: .string(" https://e.example \n")))
        XCTAssertEqual(request["ext"] as? String, "https://e.example")
    }
}
