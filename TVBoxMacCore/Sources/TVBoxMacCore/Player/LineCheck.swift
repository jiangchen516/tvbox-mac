// LineCheck.swift — 同时检查几条线路，找出真的能播的
//
// 很多线路给得出播放列表，视频分片却取不到。AVPlayer 遇到这种线路不报错，只会一直等，靠 12 秒超时兜底；
// 一条一条试，六条死线路就要等一分多钟。这里照播放器的走法，取到真正的视频数据为止：几秒就有结论，还能几条一起查。
import Foundation

public enum LineCheck {
    struct NoVideo: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    /// 有的服务器按它决定给不给，要和 AVPlayer 说的一样
    static let userAgent = "AppleCoreMedia/1.0.0 (Macintosh; U; Intel Mac OS X 14_0)"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    // MARK: - 一条线路

    /// 取到视频数据就返回，否则抛出原因
    /// - Parameter url: 要交给播放器的地址（预检之后的）
    public static func confirmVideo(at url: URL, headers: [String: String] = [:]) async throws {
        guard !url.isFileURL else { return }
        var url = url
        for step in 0..<4 {   // 总列表 → 某个清晰度的列表 → 分片
            guard let next = try await follow(url, isFirst: step == 0, headers: headers) else { return }
            url = next
        }
        throw NoVideo("播放列表套了太多层")
    }

    /// - Returns: 播放列表里的第一个地址；已经是视频数据时返回 nil
    private static func follow(_ url: URL, isFirst: Bool, headers: [String: String]) async throws -> URL? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // 直接给整个文件的线路，服务器要支持按范围取，AVPlayer 才肯播
        let mayBeFile = isFirst && url.pathExtension.lowercased() != "m3u8"
        if mayBeFile { request.setValue("bytes=0-65535", forHTTPHeaderField: "Range") }

        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }   // 只要开头
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw NoVideo("HTTP \(status)") }
        var head = Data()
        for try await byte in bytes {
            head.append(byte)
            if head.count == 65_536 { break }
        }

        let text = String(decoding: head, as: UTF8.self)
        if text.prefix(20).contains("#EXT") {
            // 经模拟器传输的线路，列表里写的是安卓内部的地址，和播放时一样改写
            let entry = BridgePlaylist.rewrite(text, mediaURL: url).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") }?
                .replacingOccurrences(of: "\(BridgePlaylist.scheme)://", with: "http://")
            guard let entry, let next = URL(string: entry, relativeTo: response.url ?? url) else {
                throw NoVideo("播放列表是空的")
            }
            return next.absoluteURL
        }
        if isText(head) { throw NoVideo("给的是文字，不是视频") }
        if head.count < 1024 { throw NoVideo("只有 \(head.count) 字节") }
        if mayBeFile, status != 206 { throw NoVideo("服务器不支持按范围取") }
        return nil
    }

    /// 网页、JSON 之类：服务器常用它们代替视频，说「链接已失效」
    private static func isText(_ head: Data) -> Bool {
        let start = head.prefix(512)
        if start.first(where: { !" \r\n\t".utf8.contains($0) }) == UInt8(ascii: "<") { return true }   // 网页不一定是 UTF-8
        // 可能正好切在一个汉字中间，所以去掉末尾几个字节再试；视频里总有 0 字节或不成字的内容
        return (0...3).contains { String(data: start.dropLast($0), encoding: .utf8).map { !$0.contains("\0") } ?? false }
    }

    // MARK: - 几条一起查

    /// 同时检查几条线路，返回能播的那条的结果；都不行、时间到了或者被取消时返回 nil。
    ///
    /// 源把好的线路排在前面：有一条能播了，再给排在它前面、还没有结论的一点时间，然后用最靠前的那条。
    /// - Parameters:
    ///   - atOnce: 安卓里的解析是排队做的，一次全塞进去，用户接着要的东西就得等它们
    ///   - check: 能播时返回结果，不能播时抛出原因
    ///   - discard: 能播但没用上的结果
    public static func firstPlayable<Line: Sendable, Found: Sendable>(
        among lines: [Line], atOnce: Int = 4, headStart: TimeInterval = 1, timeLimit: TimeInterval = 30,
        check: @escaping @Sendable (Line) async throws -> Found,
        onFailure: @MainActor @Sendable (Line, Error) -> Void = { _, _ in },
        discard: @escaping @MainActor @Sendable (Found) -> Void = { _ in }
    ) async -> Found? {
        // 线路的序号和结论；nil 表示时间到了。不用 TaskGroup：它要等每个检查都结束，而有的解析不理会取消
        let (events, report) = AsyncStream<(line: Int, result: Result<Found, Error>)?>.makeStream()
        var tasks: [Task<Void, Never>] = [], next = 0, checking: Set<Int> = []
        var best: (line: Int, found: Found)?
        func startNext() {
            guard next < lines.count else { return }
            let index = next, line = lines[index]
            next += 1
            checking.insert(index)
            tasks.append(Task {
                do {
                    let found = try await check(line)
                    if case .terminated = report.yield((index, .success(found))) { await discard(found) }   // 已经选好了
                } catch { report.yield((index, .failure(error))) }
            })
        }
        func stop(after seconds: TimeInterval) {
            tasks.append(Task {
                guard (try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))) != nil else { return }
                report.yield(nil)
            })
        }

        for _ in 0..<atOnce { startNext() }
        guard !checking.isEmpty else { return nil }
        stop(after: timeLimit)
        for await event in events {
            guard let (line, result) = event else { break }
            checking.remove(line)
            switch result {
            case .success(let found):
                if best == nil { stop(after: headStart) }
                if line < best?.line ?? .max {
                    if let best { await discard(best.found) }
                    best = (line, found)
                } else {
                    await discard(found)
                }
            case .failure(let error):
                await onFailure(lines[line], error)
                if best == nil { startNext() }
            }
            if !checking.contains(where: { $0 < best?.line ?? .max }) { break }
        }
        tasks.forEach { $0.cancel() }
        report.finish()
        for await event in events {   // 同时有结论、还没来得及看的
            if case .success(let found)? = event?.result { await discard(found) }
        }
        return best?.found
    }
}
