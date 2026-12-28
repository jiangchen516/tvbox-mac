// TransportStream.swift — 让 AVPlayer 能播「服务器直接给整个 TS 文件」的线路
//
// AVPlayer 只认 HLS 里的 TS，单独一个 TS 文件打不开（Cannot Open）。这里在本机开一个小服务器，
// 把文件当作每段 8 秒的 HLS 交给 AVPlayer，每一段要用时才从原地址取。
// 不让 AVPlayer 自己按字节范围去取（EXT-X-BYTERANGE），因为：
//   - 码率忽高忽低，按比例估算的位置能差几分钟，拖动后时间和画面对不上；这里按文件自带的时钟切，是准的；
//   - 这类直链常常十几分钟就过期，播放途中要换上重新解析的链接。
import Foundation

/// TS 由 188 字节的包组成，这里只读用得到的几样
enum TransportStream {
    typealias Clock = (offset: Int, seconds: Double)
    static let packetSize = 188

    /// 看开头几个包的同步字节
    static func isTransportStream(_ head: [UInt8]) -> Bool {
        head.count >= 5 * packetSize && (0..<5).allSatisfy { head[$0 * packetSize] == 0x47 }
    }

    /// 所有带时钟（PCR）的包。bytes 要从一个包的开头开始
    static func clocks(in bytes: [UInt8]) -> [Clock] {
        stride(from: 0, through: bytes.count - packetSize, by: packetSize).compactMap { p in
            guard bytes[p] == 0x47, bytes[p + 3] & 0x20 != 0, bytes[p + 4] > 0, bytes[p + 5] & 0x10 != 0 else { return nil }
            let high = bytes[(p + 6)...(p + 9)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return (p, Double(high << 1 | UInt64(bytes[p + 10] >> 7)) / 90_000)
        }
    }

    /// 文件开头的 PAT、PMT 两个包（写明了画面和声音在哪）。不是 TS，或视频不是 H.264 时返回 nil：
    /// AVPlayer 在 TS 里只支持 H.264，硬播 HEVC 会只有声音没有画面
    static func tables(in head: [UInt8]) -> [UInt8]? {
        guard isTransportStream(head) else { return nil }
        let packets = stride(from: 0, through: head.count - packetSize, by: packetSize)
            .map { Array(head[$0..<($0 + packetSize)]) }
        guard let pat = packets.first(where: { pid($0, 1) == 0 }), let programs = section(of: pat),
              programs.count > 11 else { return nil }
        let pmtID = pid(programs, 10)
        guard let pmt = packets.first(where: { pid($0, 1) == pmtID && $0[1] & 0x40 != 0 }),
              let streams = section(of: pmt), streams.count > 11 else { return nil }
        let end = min(streams.count, 3 + length(streams, 1) - 4)   // 末尾 4 字节是校验和
        var next = 12 + length(streams, 10)
        while next + 4 < end {
            if streams[next] == 0x1b { return pat + pmt }
            next += 5 + length(streams, next + 3)
        }
        return nil
    }

    private static func pid(_ bytes: [UInt8], _ at: Int) -> Int { Int(bytes[at] & 0x1f) << 8 | Int(bytes[at + 1]) }
    private static func length(_ bytes: [UInt8], _ at: Int) -> Int { Int(bytes[at] & 0x0f) << 8 | Int(bytes[at + 1]) }

    private static func section(of packet: [UInt8]) -> [UInt8]? {
        let payload = packet[3] & 0x20 != 0 ? 5 + Int(packet[4]) : 4
        guard payload < packetSize else { return nil }
        let start = payload + 1 + Int(packet[payload])
        return start < packetSize ? Array(packet[start...]) : nil
    }
}

/// 会过期的直链：取不到就重新解析一次，用新地址再试
private actor ExpiringLink {
    private var url: URL
    private let headers: [String: String]
    private let http: HTTPFetching
    private let renew: @Sendable () async throws -> URL
    private var renewing: Task<URL, Error>?
    private(set) var fileSize = 0
    private(set) var speed = 0.0   // 最近一次大块下载的速度（字节/秒）

    init(_ url: URL, headers: [String: String], http: HTTPFetching, renew: @escaping @Sendable () async throws -> URL) {
        self.url = url
        self.headers = headers
        self.http = http
        self.renew = renew
    }

    func bytes(_ range: Range<Int>) async throws -> [UInt8] {
        let used = url
        do {
            return try await request(used, range)
        } catch {
            try Task.checkCancellation()
            guard fileSize > 0 else { throw error }   // 刚解析出来就取不到，再解析也没用，早点换线路
            if url == used {   // 几个请求会同时失败，只解析一次
                let task = renewing ?? Task {
                    let fresh = try await renew()
                    PlayerLog.append("🔗 TS 直链失效，已换上新链接")
                    return fresh
                }
                renewing = task
                defer { renewing = nil }
                url = try await task.value
            }
            return try await request(url, range)
        }
    }

    private func request(_ url: URL, _ range: Range<Int>) async throws -> [UInt8] {
        let wanted = headers.merging(["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"]) { $1 }
        let started = Date()
        let (data, response) = try await http.get(url, headers: wanted)
        if data.count >= 256 * 1024 { speed = Double(data.count) / max(0.001, Date().timeIntervalSince(started)) }
        let total = response.headers.first { $0.key.lowercased() == "content-range" }?.value
            .split(separator: "/").last.flatMap { Int($0) }
        // 不支持按范围取的服务器没法拖动；换来的链接如果是另一个文件，时钟也对不上
        guard response.statusCode == 206, !data.isEmpty, let total, fileSize == 0 || fileSize == total else {
            throw URLError(.badServerResponse)
        }
        fileSize = total
        return [UInt8](data)
    }
}

/// 一个远端 TS 文件，按时间取分段
actor TransportStreamFile {
    static let segmentSeconds = 8.0

    nonisolated let duration: Double
    private let link: ExpiringLink
    private let size: Int
    private let tables: [UInt8]        // 有的文件只在开头写一次 PAT/PMT，所以每段前面都补上
    private let origin: Double         // 文件开头的时钟
    private var marks: [TransportStream.Clock]                // 已知的位置和秒数，从小到大
    private var starts = [0: 0]                               // 已经知道准确开头的分段
    private var spare: (offset: Int, bytes: [UInt8]) = (0, [])   // 上一段多取的部分，顺着播正好是下一段的开头
    private var rate: Double                                  // 附近的码率（字节/秒），用来估计要取多少

    /// 不是能这样播的 TS 文件时返回 nil
    static func open(_ url: URL, headers: [String: String], http: HTTPFetching,
                     renew: @escaping @Sendable () async throws -> URL) async throws -> TransportStreamFile? {
        let link = ExpiringLink(url, headers: headers, http: http, renew: renew)
        let head = try await link.bytes(0..<65_536)
        guard let tables = TransportStream.tables(in: head),
              let origin = TransportStream.clocks(in: head).first?.seconds else { return nil }
        let size = await link.fileSize
        let tail = max(0, size - 262_144) / TransportStream.packetSize * TransportStream.packetSize
        guard let end = TransportStream.clocks(in: try await link.bytes(tail..<size)).last?.seconds,
              end > origin else { return nil }
        return TransportStreamFile(link: link, size: size, tables: tables, origin: origin, duration: end - origin)
    }

    private init(link: ExpiringLink, size: Int, tables: [UInt8], origin: Double, duration: Double) {
        self.link = link
        self.size = size
        self.tables = tables
        self.origin = origin
        self.duration = duration
        marks = [(0, 0), (size, duration)]
        rate = Double(size) / duration
    }

    nonisolated var segmentCount: Int { Int((duration / Self.segmentSeconds).rounded(.up)) }

    nonisolated var playlist: String {
        let entries = (0..<segmentCount).map { index in
            String(format: "#EXTINF:%.3f,\n%d.ts\n", min(Self.segmentSeconds, duration - Double(index) * Self.segmentSeconds), index)
        }
        return "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(Int(Self.segmentSeconds))\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            + entries.joined() + "#EXT-X-ENDLIST\n"
    }

    /// 时钟落在这一段 8 秒里的所有包。不论先取哪一段，相邻两段都正好接上
    func segment(_ index: Int) async throws -> Data {
        let begin = startTime(index), end = index + 1 < segmentCount ? startTime(index + 1) : .infinity
        let known = starts[index]
        let start: TransportStream.Clock
        if let known { start = (known, begin) } else { start = try await position(before: begin) }
        let from = start.offset
        var bytes = spare.offset == from ? spare.bytes : []
        while true {
            let clocks = TransportStream.clocks(in: bytes).map { (offset: $0.offset, seconds: $0.seconds - origin) }
            let cut = clocks.first { $0.seconds >= end }
            if let a = clocks.first, let b = clocks.last, b.seconds - a.seconds > 0.5 {
                rate = Double(b.offset - a.offset) / (b.seconds - a.seconds)
            }
            // 时钟乱掉的文件可能永远等不到这一段的结尾，取够 64 MB 就算了
            if cut != nil || from + bytes.count >= size || bytes.count >= 64 << 20 {
                let first = known == nil ? clocks.first { $0.seconds >= begin }?.offset ?? 0 : 0
                let last = cut?.offset ?? bytes.count
                if let cut {
                    starts[index + 1] = from + last
                    spare = (from + last, Array(bytes[last...]))
                    add((from + last, cut.seconds))
                }
                return Data(tables + bytes[min(first, last)..<last])
            }
            // 服务器够快就顺便取后面两段：拖动后 AVPlayer 要连着拿到三段才出画面，一次取完比分三次快
            let speed = await link.speed
            let ahead = index > 0 && speed > 4 * rate ? 2 * Self.segmentSeconds : 0
            let missing = min(end, duration) - (clocks.last?.seconds ?? start.seconds) + ahead
            let count = min(max(Int(rate * missing * 1.2), 65_536), 4 << 20)
            let next = from + bytes.count
            bytes += try await link.bytes(next..<min(size, next + aligned(count)))
        }
    }

    /// 稍微提前一点，免得小数误差把正好在边界上的包分到上一段
    private nonisolated func startTime(_ index: Int) -> Double { Double(index) * Self.segmentSeconds - 0.001 }

    private nonisolated func aligned(_ offset: Int) -> Int {
        offset / TransportStream.packetSize * TransportStream.packetSize
    }

    /// 下载速度（比特/秒），给界面显示：AVPlayer 自己量到的是从本机读的速度，偏高很多
    var speed: Double { get async { await link.speed * 8 } }

    /// 打开后在后台均匀地记下一些时钟，拖动时就不用从头找。每次只读三处，不和正在播的抢带宽
    func survey() async {
        let step = aligned(max(size / 17, 1 << 20))
        let places = Array(stride(from: step, to: size - step / 2, by: step))
        for first in stride(from: 0, to: places.count, by: 3) where !Task.isCancelled {
            await sample(Set(places[first..<min(first + 3, places.count)]))
        }
    }

    /// time 之前不远的一个位置。码率不均匀，要反复取样逼近；每轮都要等服务器响应，
    /// 离目标只剩半秒的下载量就不再找，多取的部分由 segment 去掉
    private func position(before time: Double) async throws -> TransportStream.Clock {
        let near = min(max(Int(await link.speed / 2), 512 * 1024), 4 << 20)
        while true {
            let (low, high) = neighbors(of: time), gap = high.offset - low.offset
            rate = Double(gap) / (high.seconds - low.seconds)
            guard gap > max(near, Int(rate)) else { return low }

            // 在估计的位置前后由近到远各取三处。用真实文件算过：平均两三轮就够，比均匀取点少一半
            let guess = low.offset + Int(Double(gap) * (time - low.seconds) / (high.seconds - low.seconds))
            let places = Set([-0.18, -0.06, -0.015, 0.015, 0.06, 0.18].map { distance in
                aligned(min(max(guess + Int(Double(gap) * distance), low.offset), high.offset - window))
            })
            let before = marks.count
            await sample(places, around: time)
            // 一个新的时钟都没读到就报错：位置不对，硬播只会放出别处的内容
            guard marks.count > before else { throw URLError(.cannotParseResponse) }
        }
    }

    /// 一次取样读多少：要够读到一个时钟（最多隔 0.1 秒一个）
    private var window: Int { aligned(min(max(65_536, Int(rate / 4)), 1 << 20)) }

    /// 同时读几处的时钟，记进 marks。给了 time 时，剩下的几处不可能再缩小它的范围就不等了：总有个别请求特别慢
    private func sample(_ places: Set<Int>, around time: Double? = nil) async {
        let window = window
        var waiting = places
        await withTaskGroup(of: (Int, [TransportStream.Clock]).self) { group in
            for place in places {
                group.addTask { [link] in   // 个别位置取不到不要紧，还有别的
                    (place, TransportStream.clocks(in: (try? await link.bytes(place..<(place + window))) ?? []))
                }
            }
            for await (place, clocks) in group {
                waiting.remove(place)
                for clock in [clocks.first, clocks.last].compactMap({ $0 }) {
                    add((place + clock.offset, clock.seconds - origin))
                }
                guard let time else { continue }
                let (low, high) = neighbors(of: time)
                if !waiting.contains(where: { $0 > low.offset && $0 < high.offset }) {
                    group.cancelAll()
                    return
                }
            }
        }
    }

    /// 已知的时钟里，紧挨着 time 的前后两个
    private func neighbors(of time: Double) -> (low: TransportStream.Clock, high: TransportStream.Clock) {
        let next = max(1, marks.firstIndex { $0.seconds >= time } ?? marks.count - 1)
        return (marks[next - 1], marks[next])
    }

    /// 只收和前后都不矛盾的，marks 才能一直按时间排好
    private func add(_ mark: TransportStream.Clock) {
        guard let next = marks.firstIndex(where: { $0.offset >= mark.offset }), next > 0,
              marks[next].offset > mark.offset, marks[next].seconds > mark.seconds,
              marks[next - 1].seconds < mark.seconds else { return }
        marks.insert(mark, at: next)
    }
}

#if canImport(Network)
import Network

/// 只在本机 127.0.0.1 上提供 list.m3u8 和 <序号>.ts。播放期间要一直持有，放掉就停
final class TransportStreamServer: @unchecked Sendable {
    let playlist: URL
    var speed: Double { get async { await file.speed } }
    private let file: TransportStreamFile
    private let listener: NWListener
    private let survey: Task<Void, Never>

    /// 不是能这样播的 TS 文件时返回 nil
    static func open(_ url: URL, headers: [String: String], http: HTTPFetching = HttpClient(),
                     renew: @escaping @Sendable () async throws -> URL) async throws -> TransportStreamServer? {
        guard let file = try await TransportStreamFile.open(url, headers: headers, http: http, renew: renew) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "tvboxmac.transport-stream")
        listener.newConnectionHandler = { serve(file, to: $0, on: queue) }
        let port: UInt16 = try await withCheckedThrowingContinuation { ready in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: ready.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): ready.resume(throwing: error)
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: queue)
        }
        return TransportStreamServer(playlist: URL(string: "http://127.0.0.1:\(port)/list.m3u8")!, file: file, listener: listener)
    }

    private init(playlist: URL, file: TransportStreamFile, listener: NWListener) {
        self.playlist = playlist
        self.file = file
        self.listener = listener
        survey = Task { await file.survey() }
    }

    deinit {
        listener.cancel()
        survey.cancel()
    }

    private static func serve(_ file: TransportStreamFile, to connection: NWConnection, on queue: DispatchQueue) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
            // 只看第一行：GET /<名字> HTTP/1.1
            let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first ?? ""
            let work = Task {
                let reply = await answer(String(path.dropFirst()), from: file)
                connection.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
            // 拖动时 AVPlayer 会断开还没收完的请求：跟着停下，别占着带宽
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in work.cancel() }
        }
    }

    private static func answer(_ name: String, from file: TransportStreamFile) async -> Data {
        var status = "200 OK", type = "video/mp2t", body = Data()
        if name == "list.m3u8" {
            type = "application/vnd.apple.mpegurl"
            body = Data(file.playlist.utf8)
        } else if let index = Int(name.prefix { $0 != "." }), (0..<file.segmentCount).contains(index) {
            do {
                body = try await file.segment(index)
            } catch {
                if !Task.isCancelled { PlayerLog.append("⚠️ TS 第 \(index) 段没取到: \(error.localizedDescription)") }
                status = "502 Bad Gateway"
            }
        } else {
            status = "404 Not Found"
        }
        return Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }
}
#endif
