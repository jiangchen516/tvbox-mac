// TransportStreamTests.swift — 把整个 TS 文件切成 HLS 分段（不联网，文件是现造的）
import XCTest
@testable import TVBoxMacCore

/// 支持 Range 的假服务器；expire 之后旧地址一律 403
private actor FakeServer: HTTPFetching {
    private let file: [UInt8]
    private var expired: Set<URL> = []
    private(set) var requests = 0

    init(_ file: [UInt8]) { self.file = file }

    func expire(_ url: URL) { expired.insert(url) }

    func get(_ url: URL, headers: [String: String]?) async throws -> (data: Data, response: HTTPResponse) {
        requests += 1
        guard !expired.contains(url) else { throw HTTPClientError.httpStatus(403, "") }
        let bounds = (headers?["Range"] ?? "").dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
        guard bounds.count == 2, bounds[0] < file.count else { throw HTTPClientError.httpStatus(416, "") }
        let end = min(bounds[1], file.count - 1)
        return (Data(file[bounds[0]...end]),
                HTTPResponse(url: url, statusCode: 206,
                             headers: ["Content-Range": "bytes \(bounds[0])-\(end)/\(file.count)"]))
    }
}

/// 统计重新解析了几次
private actor Counter {
    private(set) var value = 0
    func add() { value += 1 }
}

final class TransportStreamTests: XCTestCase {
    private let link = URL(string: "https://cdn.example/old")!
    private let fresh = URL(string: "https://cdn.example/new")!
    private let origin = 1.4   // 真实文件的时钟通常不从 0 开始

    /// 每 0.1 秒一个带时钟的包，中间的普通包忽多忽少（码率相差几十倍）；PAT/PMT 只在开头出现一次
    private func makeFile(seconds: Int, videoType: UInt8 = 0x1b) -> [UInt8] {
        func packet(_ head: [UInt8]) -> [UInt8] { head + Array(repeating: 0xff, count: 188 - head.count) }
        var file = packet([0x47, 0x40, 0x00, 0x10, 0, 0x00, 0xb0, 0x0d, 0, 1, 0xc1, 0, 0, 0, 1, 0xe1, 0x00, 0, 0, 0, 0])
        file += packet([0x47, 0x41, 0x00, 0x10, 0, 0x02, 0xb0, 0x17, 0, 1, 0xc1, 0, 0, 0xe1, 0x01, 0xf0, 0,
                        videoType, 0xe1, 0x01, 0xf0, 0, 0x0f, 0xe1, 0x02, 0xf0, 0, 0, 0, 0, 0])
        var number: UInt32 = 0
        for tenth in 0...(seconds * 10) {
            let ticks = UInt64((origin * 90_000).rounded()) + UInt64(tenth) * 9_000
            file += packet([0x47, 0x01, 0x01, 0x30, 7, 0x10, UInt8(ticks >> 25 & 0xff), UInt8(ticks >> 17 & 0xff),
                            UInt8(ticks >> 9 & 0xff), UInt8(ticks >> 1 & 0xff), UInt8(ticks & 1) << 7 | 0x7e, 0])
            for _ in 0..<[3, 40, 8, 120, 15][tenth / 70 % 5] {
                number += 1   // 每个包内容不同，切错、漏掉、重复都看得出来
                file += packet([0x47, 0x01, 0x01, 0x10] + withUnsafeBytes(of: number.bigEndian, Array.init))
            }
        }
        return file
    }

    private func open(_ server: FakeServer, renewals: Counter = Counter()) async throws -> TransportStreamFile? {
        try await TransportStreamFile.open(link, headers: [:], http: server) { [fresh] in
            await renewals.add()
            return fresh
        }
    }

    /// 从头连续播：各段拼起来就是原文件，一个包不多一个包不少；顺着播不需要反复找位置
    func testSegmentsInOrderAreTheWholeFile() async throws {
        let bytes = makeFile(seconds: 100), server = FakeServer(bytes)
        let opened = try await open(server)
        let file = try XCTUnwrap(opened)
        XCTAssertEqual(file.duration, 100, accuracy: 0.01)
        XCTAssertEqual(file.segmentCount, 13)

        var joined: [UInt8] = []
        for index in 0..<file.segmentCount {
            let segment = [UInt8](try await file.segment(index))
            XCTAssertEqual(segment.prefix(376), bytes.prefix(376), "每段开头都要有 PAT/PMT")
            joined += segment.dropFirst(376)
        }
        XCTAssertTrue(joined == bytes)
        let requests = await server.requests
        XCTAssertLessThan(requests, 3 * 13)
    }

    /// 拖动和续播：直接要中间的某一段，内容必须正好从那个时间开始，码率再不均匀也一样
    func testAnySegmentStartsAtItsOwnTime() async throws {
        let server = FakeServer(makeFile(seconds: 300))
        for index in [30, 7, 21, 37] {
            let opened = try await open(server)
            let file = try XCTUnwrap(opened)
            let before = await server.requests
            let segment = [UInt8](try await file.segment(index))
            let clocks = TransportStream.clocks(in: segment).map { $0.seconds - origin }
            XCTAssertEqual(try XCTUnwrap(clocks.first), Double(index) * 8, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(clocks.last), min(Double(index) * 8 + 7.9, 300), accuracy: 0.01)
            let used = await server.requests - before
            XCTAssertLessThan(used, 30, "第 \(index) 段")
        }
    }

    /// 直链播到一半过期：重新解析一次，接着取到的内容不变
    func testExpiredLinkIsReplaced() async throws {
        let server = FakeServer(makeFile(seconds: 300)), renewals = Counter()
        let opened = try await open(server, renewals: renewals)
        let file = try XCTUnwrap(opened)
        let first = try await file.segment(0)
        await server.expire(link)

        let segment = [UInt8](try await file.segment(20))   // 找位置时几个请求同时失败，也只解析一次
        XCTAssertEqual(try XCTUnwrap(TransportStream.clocks(in: segment).first).seconds - origin, 160, accuracy: 0.01)
        let again = try await file.segment(0)
        XCTAssertEqual(again, first)
        let count = await renewals.value
        XCTAssertEqual(count, 1)
    }

    /// 刚解析出来的链接就取不到：直接报错换线路，不再解析一次
    func testDeadLinkFailsWithoutRenewing() async throws {
        let server = FakeServer(makeFile(seconds: 20)), renewals = Counter()
        await server.expire(link)
        let opened = try? await open(server, renewals: renewals)
        XCTAssertNil(opened ?? nil)
        let count = await renewals.value
        XCTAssertEqual(count, 0)
    }

    /// 不是 TS 的文件照旧报错换线路；HEVC 的 TS 硬播会只有声音没有画面，也不接
    func testOtherFilesAreRefused() async throws {
        let mp4 = FakeServer([0, 0, 0, 0x20] + Array("ftypisom".utf8) + Array(repeating: 0, count: 4_000))
        let notTS = try await open(mp4)
        XCTAssertNil(notTS)
        let hevc = try await open(FakeServer(makeFile(seconds: 20, videoType: 0x24)))
        XCTAssertNil(hevc)
    }

    /// AVPlayer 看到的是一份普通的 HLS：时长对得上，分段能取到
    func testLocalServerSpeaksHLS() async throws {
        let bytes = makeFile(seconds: 100)
        let started = try await TransportStreamServer.open(link, headers: [:], http: FakeServer(bytes)) { [fresh] in fresh }
        let server = try XCTUnwrap(started)
        XCTAssertEqual(server.playlist.host, "127.0.0.1")

        let list = String(decoding: try await URLSession.shared.data(from: server.playlist).0, as: UTF8.self)
        let lengths = list.components(separatedBy: "#EXTINF:").dropFirst().compactMap { Double($0.prefix { $0 != "," }) }
        XCTAssertEqual(lengths.count, 13)
        XCTAssertEqual(lengths.reduce(0, +), 100, accuracy: 0.01)
        XCTAssertTrue(list.hasSuffix("#EXT-X-ENDLIST\n"))

        let name = try XCTUnwrap(list.split(separator: "\n").first { !$0.hasPrefix("#") })
        let (segment, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: String(name), relativeTo: server.playlist)))
        XCTAssertGreaterThan(segment.count, 376)
        XCTAssertTrue(segment.dropFirst(376).elementsEqual(bytes.prefix(segment.count - 376)))
    }
}
