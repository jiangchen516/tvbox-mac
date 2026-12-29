// LineCheckTests.swift — 同时检查几条线路：本机服务器扮演好线路和各种死线路
import XCTest
@testable import TVBoxMacCore

final class LineCheckTests: XCTestCase {
    private static let video = String(repeating: "G\0", count: 2_000)   // 和视频一样是二进制内容

    // MARK: - 一条线路能不能播

    /// 播放列表能打开、分片却取不到，是最常见的死线路：AVPlayer 不报错，只会一直等
    func testLineCountsOnlyWhenVideoArrives() async throws {
        let list = "#EXTM3U\n#EXTINF:4,\n1.ts\n#EXTINF:4,\n2.ts\n"
        let server = try LoopbackServer { target in
            switch target {
            case "/good/index.m3u8": return "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nhd/list.m3u8\n"
            case "/good/hd/list.m3u8": return list
            case "/good/hd/1.ts": return Self.video
            case "/file.mp4": return LoopbackServer.partial + Self.video
            case "/no-range.mp4": return Self.video
            case "/gone/index.m3u8", "/cut/index.m3u8", "/page/index.m3u8", "/message/index.m3u8": return list
            case "/cut/1.ts": return LoopbackServer.hangUp
            case "/page/1.ts": return "\n<!DOCTYPE html>" + String(repeating: "请换一条线路", count: 300)
            case "/message/1.ts": return #"{"msg":""# + String(repeating: "链接已经过期", count: 300)
            case "/empty/index.m3u8": return "#EXTM3U\n"
            default: return nil
            }
        }
        let port = await server.start()
        defer { server.stop() }
        func plays(_ path: String) async -> Bool {
            (try? await LineCheck.confirmVideo(at: URL(string: "http://127.0.0.1:\(port)\(path)")!)) != nil
        }
        for path in ["/good/index.m3u8", "/file.mp4"] {
            let ok = await plays(path)
            XCTAssertTrue(ok, path)
        }
        // no-range：服务器不支持按范围取，AVPlayer 播不了整个文件
        for path in ["/gone/index.m3u8", "/cut/index.m3u8", "/page/index.m3u8", "/message/index.m3u8",
                     "/empty/index.m3u8", "/missing.m3u8", "/no-range.mp4"] {
            let ok = await plays(path)
            XCTAssertFalse(ok, path)
        }
    }

    /// 经模拟器传输的线路：列表里写的是安卓内部的地址，要和播放时一样改写了再取
    func testLineThroughTheEmulatorIsFollowedLikeInThePlayer() async throws {
        let server = try LoopbackServer { target in
            switch target {
            case "/proxy/media/abc": return "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nhttp://127.0.0.1:1/proxy?do=list\n"
            case "/proxy?mediaSessionID=abc&do=list": return "#EXTM3U\n#EXTINF:4,\nhttp://127.0.0.1:1/proxy?do=seg\n"
            case "/proxy?mediaSessionID=abc&do=seg": return Self.video
            default: return nil
            }
        }
        let port = await server.start()
        defer { server.stop() }
        try await LineCheck.confirmVideo(at: URL(string: "http://127.0.0.1:\(port)/proxy/media/abc")!)
        XCTAssertEqual(server.count(of: "/proxy?mediaSessionID=abc&do=seg"), 1)
    }

    // MARK: - 几条一起查

    private struct Dead: Error {}
    /// 过几秒有结论，能不能播
    private struct Line: Sendable { let name: String, seconds: Double, plays: Bool }
    private static let check: @Sendable (Line) async throws -> String = { line in
        try await Task.sleep(nanoseconds: UInt64(line.seconds * 1e9))
        if line.plays { return line.name }
        throw Dead()
    }

    /// 源把好的线路排在前面：先有结论的不一定用，排在它前面的还有一点时间
    func testEarlierLineWinsWhenItIsOnlyALittleSlower() async {
        let lines = [Line(name: "死", seconds: 0.1, plays: false), Line(name: "蓝光", seconds: 0.5, plays: true),
                     Line(name: "高清", seconds: 0.2, plays: true), Line(name: "枪版", seconds: 0.1, plays: true)]
        let start = Date(), found = await LineCheck.firstPlayable(among: lines, check: Self.check)
        XCTAssertEqual(found, "蓝光")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.9, "前面的都有结论了，不用等满 1 秒")
    }

    func testSlowLineDoesNotHoldUpTheOthers() async {
        let lines = [Line(name: "慢", seconds: 8, plays: true), Line(name: "快", seconds: 0.1, plays: true)]
        let start = Date(), found = await LineCheck.firstPlayable(among: lines, headStart: 0.3, check: Self.check)
        XCTAssertEqual(found, "快")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    /// 有的解析不理会取消，要等它自己结束：不能让找到的线路陪着等
    func testCheckThatIgnoresCancellationDoesNotHoldUpTheResult() async {
        let start = Date()
        let found = await LineCheck.firstPlayable(among: [false, true], headStart: 0.2) { plays -> String in
            if plays { return "能播" }
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 6) { done.resume() } }
            throw Dead()
        }
        XCTAssertEqual(found, "能播")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// 安卓里的解析是排队做的：一次全塞进去，别的请求就要等很久
    @MainActor
    func testEveryLineIsCheckedButOnlyFourAtOnce() async {
        actor Counter {
            var now = 0, most = 0
            func begin() { now += 1; most = max(most, now) }
            func end() { now -= 1 }
        }
        let counter = Counter()
        var failed: [Int] = []
        let start = Date()
        let found: String? = await LineCheck.firstPlayable(among: Array(0..<10)) { _ in
            await counter.begin()
            try? await Task.sleep(nanoseconds: 200_000_000)
            await counter.end()
            throw Dead()
        } onFailure: { line, _ in failed.append(line) }
        XCTAssertNil(found)
        XCTAssertEqual(failed.sorted(), Array(0..<10))
        let most = await counter.most
        XCTAssertEqual(most, 4)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "一条一条查要 2 秒")
    }

    /// 能播但没用上的结果（已经加载好的播放器）要交出来停掉，否则会在后台一直下载
    @MainActor
    func testResultsThatAreNotUsedAreHandedBack() async {
        let lines = [Line(name: "蓝光", seconds: 0.4, plays: true), Line(name: "高清", seconds: 0.1, plays: true),
                     Line(name: "枪版", seconds: 0.2, plays: true)]
        var unused: [String] = []
        let found = await LineCheck.firstPlayable(among: lines, check: Self.check, discard: { unused.append($0) })
        XCTAssertEqual(found, "蓝光")
        XCTAssertEqual(unused.sorted(), ["枪版", "高清"].sorted())

        // 不理会取消、有了结论之后才加载好的
        let late = await LineCheck.firstPlayable(among: [0.6, 0.1], headStart: 0.1, check: { seconds in
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { done.resume() } }
            return "\(seconds)"
        }, discard: { unused.append($0) })
        XCTAssertEqual(late, "0.1")
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(unused.last, "0.6")
    }

    func testGivesUpAtTheTimeLimitAndWhenCancelled() async {
        let never = [Line(name: "没有应答", seconds: 20, plays: true)]
        var start = Date()
        let late = await LineCheck.firstPlayable(among: never, timeLimit: 0.3, check: Self.check)
        XCTAssertNil(late)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)

        start = Date()
        let search = Task { await LineCheck.firstPlayable(among: never, check: Self.check) }
        try? await Task.sleep(nanoseconds: 200_000_000)
        search.cancel()
        let cancelled = await search.value
        XCTAssertNil(cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}
