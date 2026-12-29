// PlayerRequestTests.swift — AVPlayer 实际发出的请求（只连本机回环，不联网）
import Network
import XCTest
@testable import TVBoxMacCore

/// 只监听 127.0.0.1 的极简 HTTP 服务，记录收到的请求。
/// AVPlayer 的请求不经过 URLSession，URLProtocol 拦不到，只能用真实连接观察。
final class LoopbackServer: @unchecked Sendable {
    struct Request { let target: String; let headers: [String: String] }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-server")
    private let body: @Sendable (String) -> String?
    private var requests: [Request] = []
    private var waiting: [NWConnection] = []
    /// 接受连接，但一直不应答的请求（start 之前设置）
    var ignores: (Request) -> Bool = { _ in false }

    /// body 返回它表示不应答、直接断开连接
    static let hangUp = "<hang up>"
    /// 以它开头的内容按 206 回答（服务器支持按范围取）
    static let partial = "<206>"

    /// - Parameter body: 请求路径 → 响应内容；nil 回 404
    init(body: @escaping @Sendable (String) -> String?) throws {
        self.body = body
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async -> UInt16 {
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state { ready.resume(returning: listener.port!.rawValue) }
            }
            listener.newConnectionHandler = { [weak self] in self?.serve($0) }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func count(of target: String) -> Int { queue.sync { requests.filter { $0.target == target }.count } }

    /// 等到第一个满足条件的请求；超时返回 nil
    func request(where matches: (Request) -> Bool) async -> Request? {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if let hit = queue.sync(execute: { requests.first(where: matches) }) { return hit }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
            let lines = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")
            let target = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            requests.append(Request(target: target, headers: headers))
            if ignores(requests.last!) { return waiting.append(connection) }
            var text = body(target), status = text == nil ? "404 Not Found" : "200 OK"
            if text == Self.hangUp { return connection.cancel() }
            if text?.hasPrefix(Self.partial) == true { text?.removeFirst(Self.partial.count); status = "206 Partial Content" }
            let head = "HTTP/1.1 \(status)\r\nContent-Type: application/vnd.apple.mpegurl\r\n"
                + "Content-Length: \(text?.utf8.count ?? 0)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((head + (text ?? "")).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

@MainActor
final class PlayerRequestTests: XCTestCase {

    /// 播放列表里的分片写的是模拟器内部端口（宿主机连不上）：AVPlayer 必须改向 Bridge 的会话地址要分片。
    /// AVPlayer 起播会连续要几次列表，而 spider 每生成一次要几秒，所以点播列表只能向 Bridge 取一次。
    func testBridgeSegmentsAreRequestedThroughTheMediaSession() async throws {
        let server = try LoopbackServer { target in
            target == "/proxy/media/abc" ? """
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXTINF:4.0,
            http://127.0.0.1:1/proxy?do=seg&n=0
            #EXT-X-ENDLIST
            """ : nil
        }
        let port = await server.start()
        defer { server.stop() }
        let controller = PlayerController()
        defer { controller.stop() }

        controller.play(url: URL(string: "http://127.0.0.1:\(port)/proxy/media/abc")!)

        let segment = await server.request { $0.target.hasPrefix("/proxy?") }
        XCTAssertEqual(segment?.target, "/proxy?mediaSessionID=abc&do=seg&n=0")
        XCTAssertEqual(server.count(of: "/proxy/media/abc"), 1)
    }

    /// 时长要等服务器给出播放列表才知道，不能在主线程上干等：服务器慢时整个窗口会卡住，12 秒换线路也不会触发
    func testSlowServerDoesNotFreezeTheMainThread() async throws {
        let server = try LoopbackServer { _ in Thread.sleep(forTimeInterval: 2); return nil }
        let port = await server.start()
        defer { server.stop() }
        let controller = PlayerController()
        defer { controller.stop() }

        controller.play(url: URL(string: "http://127.0.0.1:\(port)/slow.m3u8")!)

        var longestGap = 0.0, last = Date()
        let end = Date().addingTimeInterval(1.5)
        while Date() < end {
            try await Task.sleep(nanoseconds: 20_000_000)
            longestGap = max(longestGap, Date().timeIntervalSince(last))
            last = Date()
        }
        XCTAssertLessThan(longestGap, 1)
    }

    /// 本机其他 HLS 代理（常见于自建直播）的相对路径分片仍由 AVPlayer 直接请求，不能被 Bridge 的处理截走
    func testOtherLocalProxiesAreLeftAlone() async throws {
        let server = try LoopbackServer { target in
            target == "/proxy/live/tv.m3u8" ? """
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXTINF:4.0,
            seg0.ts
            """ : nil
        }
        let port = await server.start()
        defer { server.stop() }
        let controller = PlayerController()
        defer { controller.stop() }

        controller.play(url: URL(string: "http://127.0.0.1:\(port)/proxy/live/tv.m3u8")!)

        let segment = await server.request { $0.target == "/proxy/live/seg0.ts" }
        XCTAssertEqual(segment?.headers["user-agent"]?.hasPrefix("AppleCoreMedia"), true)
    }

    /// 源要求的 UA / Referer 必须真的发出去（选项键写错时 AVFoundation 会静默忽略）
    func testCustomHeadersAreSent() async throws {
        let server = try LoopbackServer { _ in nil }
        let port = await server.start()
        defer { server.stop() }
        let controller = PlayerController()
        defer { controller.stop() }

        controller.play(url: URL(string: "http://127.0.0.1:\(port)/a.m3u8")!,
                        headers: ["User-Agent": "TestUA/1", "Referer": "https://ref.invalid/"])

        let request = await server.request { $0.target == "/a.m3u8" }
        XCTAssertEqual(request?.headers["user-agent"], "TestUA/1")
        XCTAssertEqual(request?.headers["referer"], "https://ref.invalid/")
    }
}
