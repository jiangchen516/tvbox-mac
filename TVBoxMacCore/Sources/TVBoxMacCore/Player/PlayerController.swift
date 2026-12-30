// PlayerController.swift — AVFoundation 播放封装
// 非 macOS 平台退化为空 stub，保证 Linux CI 也能过编译。
#if canImport(AVFoundation)
import AVFoundation
import CoreMedia
import Combine

@MainActor
public final class PlayerController: ObservableObject {
    @Published public var isPlaying: Bool = false
    @Published public var isBuffering: Bool = false
    @Published public var currentTime: Double = 0
    @Published public var duration: Double = 0
    @Published public var bufferedTime: Double = 0
    @Published public var networkSpeed: Double = 0   // 实测下载吞吐（bits/s，accessLog.observedBitrate）
    @Published public var rate: Float = 1.0
    @Published public private(set) var finishCount = 0   // 每放完一次加一
    @Published public var error: String?
    /// 用户主动暂停（区别于启动缓冲时的非播放状态）
    @Published public private(set) var isUserPaused: Bool = false

    public private(set) var player: AVPlayer
    private var timeObserver: Any?
    private var observersSetup: Bool = false
    private var positionKey: String?
    private let streamID = UUID().uuidString
    private var saveTask: Task<Void, Never>?
    private var lastObservedPlaybackTime: Double = 0
    private var lastPlaybackProgressCAC: TimeInterval = 0
    private var automaticReconnectAttempts: Int = 0
    private let maxAutomaticReconnectAttempts = 3
    private var playbackIntent = false
    private var reconnectWhilePaused = false
    private var lastTimeControlStatus: AVPlayer.TimeControlStatus = .paused
    private var hasPlayedOnce = false
    @Published public private(set) var reconnectRequestID: Int = 0
    @Published public private(set) var reconnectAutoPlay: Bool = false
    private var lastSpeedRead: TimeInterval = 0   // 网速读取限频（5s 一次，降低对加载管线的干扰）
    private var lastBufferingState: Bool?
    private var initialTimeoutFired: Bool = false
    private var loadingWatch: Task<Void, Never>?
    var loadingLimit: TimeInterval = 12   // 测试里调小
    /// 起播几秒还没有画面时，自己去取过一次视频：取到了（只是慢）、没取到；还没有结论时是 nil
    public private(set) var deliversVideo: Bool?
    private var logObservers: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?
    private var tcObservation: NSKeyValueObservation?
    private var bridgeLoader: BridgePlaylistLoader?   // AVURLAsset 只弱引用它，这里负责持有
    private var transportStream: TransportStreamServer?   // 整个 TS 文件的本机分段服务，播放期间要一直持有
    private var transportStreamTask: Task<Void, Never>?
    /// AVPlayer 认不出格式时，看看是不是整个 TS 文件；参数是原来的失败原因。每次 play 最多用一次
    private var retryAsTransportStream: ((String) -> Void)?

    public init() {
        self.player = AVPlayer()
    }

    /// 从 AVPlayerItem 的 accessLog 读实测吞吐（observedBitrate，bps）。
    /// 用 KVC（value(forKey:)）而不是 perform：observedBitrate 返回 double 基础类型，
    /// perform 会把 double 原始位重解释成对象指针 → takeUnretainedValue 对垃圾指针
    /// retain → SIGSEGV（实测崩溃栈 swift_unknownObjectRetain @0x1）。
    /// KVC 自动装箱成 NSNumber，全程安全；键不存在时 responds(to:) 预检。
    /// ⚠️ 必须主线程调用：AVPlayerItem 有线程亲和性
    static func readNetworkSpeed(from item: AVPlayerItem, handler: (Double) -> Void) {
        guard let log = PlayerLog.kv(item, "accessLog") as? NSObject,
              let events = PlayerLog.kv(log, "events") as? [Any],
              let event = events.last as? NSObject,
              let bps = PlayerLog.kv(event, "observedBitrate") as? Double else {
            handler(0)
            return
        }
        handler(bps)
    }

    private func ensureObservers() {
        guard !observersSetup else { return }
        observersSetup = true
        // 诊断日志：item 状态 / 时间控制状态 / access & error log 新条目
        statusObservation = player.observe(\.currentItem?.status, options: [.new]) { [weak self] _, _ in
            guard let item = self?.player.currentItem else { return }
            PlayerLog.append("item.status=\(item.status.rawValue) error=\(item.error?.localizedDescription ?? "-")")
            if item.status == .readyToPlay {
                DispatchQueue.main.async { [weak self] in
                    // 按超时处理过的慢线路，后来还是放出来了
                    guard let self, self.player.currentItem === item, self.initialTimeoutFired else { return }
                    self.error = nil
                }
            }
            if item.status == .failed {
                PlayerLog.append(PlayerLog.errorEntrySummary(item))
                if let err = item.error { PlayerLog.append("item.error 详情: \(err)") }
                // 立即把失败原因发布给 UI，并停掉 12s 兜底。
                // 不能只依赖周期 time observer：流卡死/403 时它不保证触发，
                // 换线路和错误提示都会失灵（表现为黑屏无反馈）。
                let message = item.error?.localizedDescription ?? "播放失败"
                let unknownFormat = [.fileFormatNotRecognized, .fileFailedToParse].contains((item.error as? AVError)?.code)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.player.currentItem === item else { return }
                    if unknownFormat, let retry = self.retryAsTransportStream {
                        self.retryAsTransportStream = nil
                        self.player.replaceCurrentItem(with: nil)   // 否则周期 observer 会抢先把失败报给界面
                        retry(message)
                    } else {
                        self.announcePlaybackFailure(message)
                    }
                }
            }
        }
        tcObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            let item = p.currentItem
            PlayerLog.append("timeControlStatus=\(status.rawValue) t=\(PlayerLog.safeInt(p.currentTime().seconds))s")
            if status != self?.lastTimeControlStatus {
                // KVO 回调线程不确定，所有 @Published 状态统一切回主线程。
                DispatchQueue.main.async { [weak self] in
                    guard let self, status != self.lastTimeControlStatus else { return }
                    self.lastTimeControlStatus = status
                    // 从暂停恢复到播放时重置停滞计时：否则暂停前的时间戳
                    // 会让“刚恢复、正在缓冲”被误判为断流并触发重连。
                    if status == .playing {
                        self.lastPlaybackProgressCAC = CACurrentMediaTime()
                        self.hasPlayedOnce = true
                        self.isUserPaused = false
                    } else if status == .paused, self.hasPlayedOnce,
                              self.player.currentItem?.error == nil {
                        // 只有播放过之后出现的 paused 才算“用户暂停”；
                        // 首次加载/缓冲时的非播放状态不算。
                        self.isUserPaused = true
                    }
                }
            }
            // 原生 AVPlayerView 的播放/暂停控制不经过 SwiftUI 按钮，借助 KVO
            // 同步播放意图，供停滞重连判断；系统唤醒恢复始终显式保持暂停。
            if status == .playing || status == .paused {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isPlaying = status == .playing
                    if status == .playing {
                        self.playbackIntent = true
                        self.reconnectWhilePaused = false
                    } else if item?.error == nil && item?.isPlaybackLikelyToKeepUp != false {
                        self.playbackIntent = false
                        self.reconnectWhilePaused = false
                    }
                }
            }
        }
        logObservers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
            self.isPlaying = false
            self.finishCount += 1
        })
        logObservers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry, object: nil, queue: .main
        ) { [weak self] note in
            guard let item = note.object as? AVPlayerItem, item === self?.player.currentItem else { return }
            PlayerLog.append("accessLog \(PlayerLog.accessEntrySummary(item))")
        })
        logObservers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewErrorLogEntry, object: nil, queue: .main
        ) { [weak self] note in
            guard let item = note.object as? AVPlayerItem, item === self?.player.currentItem else { return }
            PlayerLog.append(PlayerLog.errorEntrySummary(item))
        })
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let s = self else { return }
            let now = CACurrentMediaTime()
            s.currentTime = time.seconds
            if time.seconds.isFinite, time.seconds > s.lastObservedPlaybackTime + 0.25 {
                s.lastObservedPlaybackTime = time.seconds
                s.lastPlaybackProgressCAC = now
                s.automaticReconnectAttempts = 0
            }
            // d.seconds.isFinite 同时排除 invalid(NaN) 与 indefinite(inf)
            // （不用 C 函数 CMTimeIsValid：部分工具链下该 C 符号导入异常）
            // 不能读 asset.duration：它会同步等服务器响应，把主线程（整个窗口）卡住
            if let d = s.player.currentItem?.duration, d.seconds.isFinite {
                s.duration = d.seconds
            }
            // 缓冲跟踪：已缓冲前沿位置 + 是否还需缓冲（屏显用）
            if let item = s.player.currentItem {
                if let range = item.loadedTimeRanges.last?.timeRangeValue {
                    s.bufferedTime = range.start.seconds + range.duration.seconds
                }
                s.isBuffering = !item.isPlaybackLikelyToKeepUp
                if s.lastBufferingState != s.isBuffering {
                    PlayerLog.append("缓冲状态→\(s.isBuffering ? "缓冲中" : "稳定") 已缓冲=\(PlayerLog.safeInt(s.bufferedTime))s t=\(PlayerLog.safeInt(s.currentTime))s")
                    s.lastBufferingState = s.isBuffering
                }
                // 网速：AVPlayerItemAccessLog 的实测吞吐（bps），限频 5s 一次（降低对加载管线的干扰）
                if CACurrentMediaTime() - s.lastSpeedRead >= 5 {
                    s.lastSpeedRead = CACurrentMediaTime()
                    if let server = s.transportStream {
                        Task { [weak self] in self?.networkSpeed = await server.speed }
                    } else {
                        Self.readNetworkSpeed(from: item) { [weak self] bps in
                            self?.networkSpeed = bps
                        }
                    }
                }
            }
            // 通用断流重试：播放中卡住自动重连并续播；睡醒后的 paused-preroll
            // 无法取得缓冲也会重连，但不会擅自开始播放。
            if let item = s.player.currentItem {
                let waiting = s.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    || item.status == .failed
                    || (s.reconnectWhilePaused && !item.isPlaybackLikelyToKeepUp)
                if (s.playbackIntent || s.reconnectWhilePaused), waiting,
                   now - s.lastPlaybackProgressCAC >= 10 {
                    s.requestAutomaticReconnect(now: now)
                }
                if s.reconnectWhilePaused, item.isPlaybackLikelyToKeepUp {
                    s.reconnectWhilePaused = false
                    PlayerLog.append("✅ 睡眠恢复流已预缓冲，保持暂停等待用户播放")
                }
            }
            // 播放失败时把 AVPlayer 的错误暴露给 UI（否则只有黑屏没提示）
            if let err = s.player.currentItem?.error,
               s.error != err.localizedDescription {
                s.error = err.localizedDescription
                PlayerLog.append("❌ player.error: \(err.localizedDescription)")
            }
        }
    }

    private func requestAutomaticReconnect(now: TimeInterval) {
        guard automaticReconnectAttempts < maxAutomaticReconnectAttempts else {
            playbackIntent = false
            reconnectWhilePaused = false
            player.pause()
            isPlaying = false
            error = "播放连接中断，已自动重试 3 次"
            PlayerLog.append("❌ 自动重连已达 3 次上限")
            return
        }
        automaticReconnectAttempts += 1
        lastPlaybackProgressCAC = now
        reconnectAutoPlay = playbackIntent
        reconnectRequestID += 1
        PlayerLog.append("🔁 播放停滞，自动重连 \(automaticReconnectAttempts)/\(maxAutomaticReconnectAttempts)，从 \(PlayerLog.safeInt(currentTime))s 继续（自动播放=\(reconnectAutoPlay)）")
    }

    /// item 失败时把原因发布给 UI（KVO 回调与单测共用入口）。
    /// 同时置 initialTimeoutFired，避免 12s 兜底的“无数据”文案覆盖更准确的 403/404 原因。
    func announcePlaybackFailure(_ message: String) {
        guard error != message else { return }
        initialTimeoutFired = true
        error = message
        PlayerLog.append("❌ player.error: \(message)")
    }

    /// 已经收到视频数据。起播超时、换线路都看它：没有数据的线路才可能是死的
    public var hasData: Bool { bufferedTime > 0 || player.currentItem?.status == .readyToPlay }

    /// 初始加载超时：独立定时器（不能用周期时间 observer——AVPlayer 卡死在 t=0 时
    /// 时间不前进，observer 不触发，实测超时永不执行 → 换线路永不启动）。
    /// 没有画面的线路可能是死的，也可能只是慢（服务器远、文件索引大，播放器十几秒才攒够）：
    /// 自己去取一次视频，取得到就多等一会儿
    private func watchLoading(of url: URL, headers: [String: String]) {
        loadingWatch?.cancel()
        deliversVideo = nil
        loadingWatch = Task { [weak self, limit = loadingLimit] in
            let start = Date()
            func sleep(until seconds: TimeInterval) async {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds - Date().timeIntervalSince(start)) * 1e9))
            }
            await sleep(until: limit / 4)
            guard self?.isWaitingForData == true else { return }
            // 本机分段播放 TS 时不用查，服务器肯定有应答，只是续播要先取好几 MB
            var delivers = self?.transportStream != nil
            if !delivers {
                delivers = await LineCheck.firstPlayable(among: [url], timeLimit: limit * 3 / 4) {
                    try await LineCheck.confirmVideo(at: $0, headers: headers)
                } != nil
            }
            guard self?.isWaitingForData == true else { return }
            self?.deliversVideo = delivers
            await sleep(until: limit)
            guard self?.isWaitingForData == true else { return }
            guard delivers else { return self?.giveUpLoading("流服务器 12 秒无数据（分段 CDN 无响应）") ?? () }
            PlayerLog.append("⏳ 线路取得到视频，只是慢，再等一会儿")
            await sleep(until: limit * 2.5)
            guard self?.isWaitingForData == true else { return }
            self?.giveUpLoading("线路太慢，30 秒还没有画面")
        }
    }

    private var isWaitingForData: Bool { !Task.isCancelled && !initialTimeoutFired && !hasData }

    private func giveUpLoading(_ reason: String) {
        initialTimeoutFired = true
        transportStreamTask?.cancel()
        PlayerLog.append("❌ 初始加载超时：\(reason) → 触发换线路")
        error = reason
    }

    /// 在后台加载一条线路，停在开头；能流畅地开始放了才返回，播不了就抛出原因。
    /// 自动换线路时用：换过去马上有画面，不用再加载一次
    public static func loaded(
        _ url: URL, headers: [String: String] = [:], renew: (@Sendable () async throws -> URL)? = nil
    ) async throws -> PlayerController {
        let controller = PlayerController()
        controller.play(url: url, headers: headers, autoPlay: false, renew: renew)
        do {
            try await withThrowingTaskGroup(of: Bool.self) { group in   // true：加载好了
                // 死线路 AVPlayer 要 12 秒才放弃，自己查几秒就知道
                group.addTask { try await LineCheck.confirmVideo(at: url, headers: headers); return false }
                group.addTask { @MainActor in
                    while controller.player.currentItem?.isPlaybackLikelyToKeepUp != true {
                        if let error = controller.error { throw LineCheck.NoVideo(error) }
                        try await Task.sleep(nanoseconds: 100_000_000)
                    }
                    return true
                }
                while try await group.next() == false {}
                group.cancelAll()
            }
            return controller
        } catch {
            controller.stop()
            throw error
        }
    }

    /// 开始放已经加载好的线路；以前看过的从上次的位置接着放
    public func startLoaded() {
        if let position = resumePosition {
            PlayerLog.append("续播 seek 到 \(PlayerLog.safeInt(position))s")
            seek(to: position)
        }
        resume()
    }

    /// 重建媒体项；resumeAt 用于断流重连，autoPlay=false 用于睡眠唤醒后保持暂停。
    /// - Parameter renew: 重新解析这一集，返回新的地址。给了它，服务器直接返回整个 TS 文件时也能播
    public func play(
        url: URL,
        headers: [String: String] = [:],
        resumeAt: Double? = nil,
        autoPlay: Bool = true,
        retryWhilePaused: Bool = false,
        renew: (@Sendable () async throws -> URL)? = nil
    ) {
        error = nil
        EmulatorStreams.set(streamID, url: url)
        transportStreamTask?.cancel()
        transportStream = nil
        retryAsTransportStream = renew.map { renew in
            { [weak self] failure in
                self?.transportStreamTask = Task { [weak self] in
                    let server = try? await TransportStreamServer.open(url, headers: headers, renew: renew)
                    guard let self, !Task.isCancelled else { return }
                    guard let server else { return self.announcePlaybackFailure(failure) }
                    PlayerLog.append("▶ 服务器给的是整个 TS 文件，改为本机分段播放")
                    self.play(url: server.playlist, resumeAt: resumeAt, autoPlay: autoPlay, retryWhilePaused: retryWhilePaused)
                    self.transportStream = server
                    EmulatorStreams.set(self.streamID, url: url)   // 本机只是转手，数据还是从原来的地址来
                }
            }
        }
        ensureObservers()
        PlayerLog.append("▶ play \(url.absoluteString) headers=\(headers.isEmpty ? "无" : "\(headers.count) 项")")
        var opts: [String: Any] = [:]
        if !headers.isEmpty {
            // 未公开的选项键，写错会被 AVFoundation 静默忽略（请求头根本发不出去）
            opts["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        // 新 item 的派生状态清零：否则 12s 初始超时守卫会读到上一个频道的
        // bufferedTime（从第二个频道起兜底永久失效），时长/网速也会残留。
        bufferedTime = 0
        duration = 0
        networkSpeed = 0
        isBuffering = true
        lastBufferingState = nil
        lastTimeControlStatus = .paused
        let asset: AVURLAsset
        if BridgePlaylist.isMediaSession(url) {
            let loader = BridgePlaylistLoader()
            asset = loader.asset(for: url, options: opts)
            bridgeLoader = loader
        } else {
            asset = AVURLAsset(url: url, options: opts)
        }
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        initialTimeoutFired = false
        watchLoading(of: url, headers: headers)

        let savedPosition: Double?
        if let resumeAt {
            savedPosition = resumeAt
        } else if let key = positionKey {
            savedPosition = Self.savedPosition(key)
        } else {
            savedPosition = nil
        }
        let targetPosition = savedPosition.flatMap { $0.isFinite ? $0 : nil } ?? 0
        lastObservedPlaybackTime = targetPosition
        lastPlaybackProgressCAC = CACurrentMediaTime()
        if resumeAt == nil { automaticReconnectAttempts = 0 }
        playbackIntent = autoPlay
        reconnectWhilePaused = retryWhilePaused && !autoPlay
        hasPlayedOnce = false
        isUserPaused = false

        if autoPlay {
            player.play()
            if rate != 1 { player.rate = rate }
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
            PlayerLog.append("⏸ 新播放流保持暂停；retryWhilePaused=\(reconnectWhilePaused)")
        }
        currentTime = 0

        let beginPreroll = { [weak self] in
            guard let self, self.player.currentItem === item, self.reconnectWhilePaused else { return }
            self.player.preroll(atRate: self.rate) { [weak self] finished in
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item, self.reconnectWhilePaused else { return }
                    if finished {
                        self.reconnectWhilePaused = false
                        self.lastPlaybackProgressCAC = CACurrentMediaTime()
                        PlayerLog.append("✅ 睡眠恢复流预缓冲完成，保持暂停")
                    } else {
                        self.lastPlaybackProgressCAC = CACurrentMediaTime()
                        PlayerLog.append("⚠️ 睡眠恢复预缓冲未完成，等待自动重连")
                    }
                }
            }
        }

        if targetPosition > 5 {
            PlayerLog.append("续播 seek 到 \(PlayerLog.safeInt(targetPosition))s（0.8s 后）")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.player.currentItem === item else { return }
                self.player.seek(
                    to: CMTime(seconds: targetPosition, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                ) { [weak self] finished in
                    DispatchQueue.main.async {
                        guard let self, self.player.currentItem === item else { return }
                        self.currentTime = targetPosition
                        self.lastObservedPlaybackTime = targetPosition
                        self.lastPlaybackProgressCAC = CACurrentMediaTime()
                        if self.reconnectWhilePaused { beginPreroll() }
                        if !finished { PlayerLog.append("⚠️ 续播 seek 未完成，AVPlayer 将继续等待数据") }
                    }
                }
            }
        } else if reconnectWhilePaused {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: beginPreroll)
        }
    }

    /// - Parameter old: 以前每条线路各记各的：把这条线路的旧位置搬过来，两边都有时取看得更远的
    public func setPositionKey(_ key: String, old: String? = nil) {
        positionKey = key
        guard let old, old != key, let position = Self.savedPosition(old) else { return }
        Self.setPosition(max(position, Self.savedPosition(key) ?? 0), for: key)
        Self.setPosition(nil, for: old)
    }

    /// 换到一条认不出是同一集的线路前，把现在的位置抄给它
    public func handOverPosition(to key: String) {
        savePosition()
        guard let positionKey, let position = Self.savedPosition(positionKey) else { return }
        Self.setPosition(position, for: key)
    }

    /// 上次看到哪里；没看过、看完了或只看了开头几秒是 nil
    public var resumePosition: Double? {
        positionKey.flatMap(Self.savedPosition).flatMap { $0 > 5 ? $0 : nil }
    }

    /// 从头放：连记下的位置一起忘掉，否则换线路又会跳回去
    public func forgetPosition() {
        if let positionKey { Self.setPosition(nil, for: positionKey) }
    }

    private static func savedPosition(_ key: String) -> Double? {
        UserDefaults.standard.object(forKey: "tvboxpos.\(key)") as? Double
    }

    private static func setPosition(_ position: Double?, for key: String) {
        UserDefaults.standard.set(position, forKey: "tvboxpos.\(key)")
    }

    public func pause() {
        isUserPaused = true
        playbackIntent = false
        reconnectWhilePaused = false
        player.pause()
        isPlaying = false
    }

    public func resume() {
        isUserPaused = false
        playbackIntent = true
        reconnectWhilePaused = false
        // 暂停期间时间戳会变旧；恢复播放时重新计时，避免刚恢复就误判断流重连。
        lastObservedPlaybackTime = currentTime
        lastPlaybackProgressCAC = CACurrentMediaTime()
        automaticReconnectAttempts = 0
        player.play()
        if rate != 1 { player.rate = rate }
        isPlaying = true
    }

    public func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    public func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
        if seconds.isFinite {
            lastObservedPlaybackTime = seconds
            lastPlaybackProgressCAC = CACurrentMediaTime()
        }
    }

    public func setRate(_ r: Float) {
        rate = r
        player.rate = r
    }

    /// 定时存续播位置
    public func startAutoSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.savePosition()
            }
        }
    }

    public func savePosition() {
        guard let key = positionKey, currentTime > 0 else { return }
        // 看完的集下次从头放，不要停在片尾
        let finished = duration > 0 && duration - currentTime < 10
        Self.setPosition(finished ? nil : currentTime, for: key)
    }

    deinit { EmulatorStreams.set(streamID, url: nil) }

    public func stop() {
        EmulatorStreams.set(streamID, url: nil)
        PlayerLog.append("⏹ stop t=\(PlayerLog.safeInt(currentTime))s")
        isUserPaused = false
        hasPlayedOnce = false
        playbackIntent = false
        reconnectWhilePaused = false
        saveTask?.cancel()
        loadingWatch?.cancel()
        transportStreamTask?.cancel()
        transportStream = nil
        retryAsTransportStream = nil
        savePosition()
        currentTime = 0   // 关窗口会停两次，第二次不能再存
        player.pause()
        player.replaceCurrentItem(with: nil)
        bufferedTime = 0
        duration = 0
        networkSpeed = 0
        isBuffering = false
        lastBufferingState = nil
        isPlaying = false
    }
}
#else
// 非 macOS 平台 stub（Linux CI 过编译用；不依赖 Combine/AVFoundation）
import Foundation

@MainActor
public final class PlayerController {
    public var isPlaying: Bool { false }
    public var isBuffering: Bool { false }
    public var bufferedTime: Double { 0 }
    public var networkSpeed: Double { 0 }
    public var currentTime: Double { 0 }
    public var duration: Double { 0 }
    public var rate: Float { 1.0 }
    public var finishCount: Int { 0 }
    public var error: String? { nil }
    public var isUserPaused: Bool { false }

    public init() {}
    public func play(url: URL, headers: [String: String] = [:], resumeAt: Double? = nil, autoPlay: Bool = true, retryWhilePaused: Bool = false, renew: (@Sendable () async throws -> URL)? = nil) {}
    public func setPositionKey(_ key: String, old: String? = nil) {}
    public var resumePosition: Double? { nil }
    public func forgetPosition() {}
    public func handOverPosition(to key: String) {}
    public func pause() {}
    public func resume() {}
    public func togglePlayPause() {}
    public func seek(to seconds: Double) {}
    public func setRate(_ r: Float) {}
    public func startAutoSave() {}
    public func savePosition() {}
    public func stop() {}
}
#endif
