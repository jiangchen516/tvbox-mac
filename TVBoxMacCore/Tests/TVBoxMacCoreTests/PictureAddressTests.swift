// PictureAddressTests.swift — 海报地址由源给出，什么都可能有
import XCTest
@testable import TVBoxMacCore

final class PictureAddressTests: XCTestCase {
    func testHeadersAreTakenOutOfTheAddress() {
        let picture = PictureAddress.parse("https://img.example/a.jpg@Referer=https://site.example/@User-Agent=TV")
        XCTAssertEqual(picture.url?.absoluteString, "https://img.example/a.jpg")
        XCTAssertEqual(picture.headers, ["Referer": "https://site.example/", "User-Agent": "TV"])
    }

    /// 有的源把图片包在安卓里的代理后面，端口还是 -1：真正的地址在参数里
    func testPictureBehindTheAndroidProxyIsFetchedDirectly() {
        let picture = PictureAddress.parse(
            "http://127.0.0.1:-1/proxy?do=dnsPic&url=https%3A%2F%2Fimg.example%2Fa.jpg%3Fw%3D1&referer=https%3A%2F%2Fsite.example")
        XCTAssertEqual(picture.url?.absoluteString, "https://img.example/a.jpg?w=1")
        XCTAssertEqual(picture.headers, ["Referer": "https://site.example"])
    }

    /// 问号后面有不合规的字符（# 汉字 空格 竖线 单独的百分号）时，以前整个 App 直接退出
    func testBadlyWrittenAddressesDoNotStopTheApp() {
        for query in ["name=attachment;filename*=UTF-8&#039;&#039;a.webp", "name=海报", "a=b c", "a=1|2", "a=100%", "a=%zz", "[\"x\"]", "?", ""] {
            let picture = PictureAddress.parse("https://img.example/a.webp?" + query)
            XCTAssertEqual(picture.url?.host, "img.example", query)
        }
    }
}
