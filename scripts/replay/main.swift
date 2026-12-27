// main.swift — 冷启动重放，由 scripts/replay-check.sh 编译运行，不进 App
//
// 按用户的顺序走一遍：启动 → 点首页海报全站搜索 → 打开几个源 → 播放。
// 搜索弹层和播放窗口就是 App 自己的界面，只是放在屏幕外并静音；结果从播放器和日志里读。
import AppKit
import AVKit
import Network
import SwiftUI
import TVBoxMacCore
@testable import TVBoxMac

setvbuf(stdout, nil, _IOLBF, 0)
let environment = ProcessInfo.processInfo.environment
let work = URL(fileURLWithPath: environment["REPLAY_DIR"] ?? "/")
// App 会改写历史、缓存和续播位置：数据目录没有隔离就不跑
let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
guard environment["REPLAY_DIR"] != nil,
      support.resolvingSymlinksInPath().path.hasPrefix(work.resolvingSymlinksInPath().path + "/") else {
    print("❌ 请用 bash scripts/replay-check.sh 运行")
    exit(2)
}
PlayerLog.fileURL = work.appendingPathComponent("player.log")
try? Data().write(to: PlayerLog.fileURL)

/// 只会回答「播放地址在本机 port 端口」的假 Bridge，用来播放一个响应很慢的视频
private struct SlowVideoBridge: AndroidDexBridgeTransport {
    let port: UInt16
    func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        AndroidDexBridgeResponse(id: request.id, ok: true,
                                 data: .object(["url": .string("http://127.0.0.1:\(port)/slow.m3u8")]))
    }
}

@MainActor
final class Replay {
    private let runtime: ManagedAndroidSpiderRuntime
    private let state: AppState
    private let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 900, height: 640),
                                  styleMask: .borderless, backing: .buffered, defer: false)
    private var problems: [String] = []
    private var step = "启动"
    private var stall = (seconds: 0.0, step: "")
    private var lastTick = Date()

    init() {
        let controller = ManagedAndroidRuntimeController(
            sdkRoot: URL(fileURLWithPath: environment["REPLAY_SDK"]!), avdName: "TVBoxMac_Runtime",
            consolePort: 5560, adbServerPort: 5039, hostBridgePort: 29_978,
            avdHome: work.appendingPathComponent("avd"), userHome: work.appendingPathComponent("android-home"))
        runtime = ManagedAndroidSpiderRuntime(controller: controller,
                                              bridgeAPK: URL(fileURLWithPath: environment["REPLAY_APK"]!))
        let spider = ManagedAndroidSpiderClient(transport: runtime, hostProxyPort: 29_978)
        state = AppState(backend: (TVBoxClient(managedAndroidSpider: spider), runtime))
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        // 主线程每 20 毫秒报到一次，迟到多久就是窗口卡了多久
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func run(keyword: String?) async -> Bool {
        _ = await waitUntil(5) { !self.state.enabledSites.isEmpty }
        guard !state.enabledSites.isEmpty else {
            print("❌ 没有启用的配置，先在 App 里启用一份")
            exit(2)
        }
        await refreshConfigs()
        var title = keyword ?? ""
        if title.isEmpty { title = await posterTitle() }
        await play(from: await search(title), keyword: title)
        await playSlowVideo()
        checkRuntime()
        if stall.seconds > 1 {
            problems.append(String(format: "窗口卡住 %.1f 秒（%@时）", stall.seconds, stall.step))
        }
        window.contentView = nil
        await runtime.stop()

        print(String(format: "   窗口最长卡顿 %.1f 秒", stall.seconds))
        print(problems.isEmpty ? "\n✅ 通过" : "\n❌ 有问题：\n" + problems.map { "   - \($0)" }.joined(separator: "\n"))
        return problems.isEmpty
    }

    // MARK: - 步骤

    /// 等启动时的配置刷新完成。用户点第一下时它早就好了；抢在前面搜，用的会是上次保存的旧版本
    private func refreshConfigs() async {
        step = "刷新配置"
        let enabled = state.configs.map(\.loaded).filter(\.enabled)
        var refreshed = false
        if enabled.contains(where: { $0.url.hasPrefix("http") }) {
            refreshed = await waitUntil(15) {
                self.lines("配置加载: ").count > 1 || self.log.contains("没有远程配置更新成功")
            } && !log.contains("没有远程配置更新成功")
            await pause(0.3)
        }
        print("▶ 配置：\(enabled.map(\.name).joined(separator: "、"))（\(refreshed ? "已刷新" : "上次保存的版本")）")
    }

    /// 首页热门剧集的第一部
    private func posterTitle() async -> String {
        step = "加载首页海报"
        let rows = await DoubanClient().home().collections
        if let title = (rows.first { $0.title.contains("剧集") } ?? rows.first)?.subjects.first?.title { return title }
        problems.append("首页海报加载失败")
        return "西游记"
    }

    /// 模拟器还没启动就搜，和用户一打开 App 就点海报一样。返回有结果的源，先返回的在前
    private func search(_ keyword: String) async -> [String] {
        step = "搜索"
        print("▶ 搜索「\(keyword)」（同时冷启动模拟器）…")
        let opened = Date()
        show(AllSitesSearchSheet(keyword: keyword))
        var boot = ""   // 配置里没有 jar 源时不会启动安卓
        if await waitUntil(60, { self.log.contains("🌐 模拟器联网自检") || self.log.contains("」完成：") }),
           log.contains("🌐 模拟器联网自检") {
            boot = String(format: "（其中启动安卓 %.0f 秒）", Date().timeIntervalSince(opened))
            // 单站限时 12 秒，安卓刚就绪就出现的超时只可能是把启动时间也算进去了
            await pause(1)
            let early = lines("⚠️ 海报搜索 ").filter { $0.contains("请求超时") }.count
            if early > 0 { problems.append("安卓还在启动，就有 \(early) 个源被报超时") }
        }
        let finished = await waitUntil(100) { self.log.contains("」完成：") }

        let total = state.enabledSites.filter { $0.searchable == 1 }.count
        let hits = lines("✅ 搜索命中 ").compactMap { $0.components(separatedBy: " → ").first }
        let failures = lines("⚠️ 海报搜索 "), timeouts = failures.filter { $0.contains("请求超时") }.count
        print(String(format: "   用时 %.0f 秒%@：%d 个源里 %d 个有结果，%d 个超时，%d 个报错",
                     Date().timeIntervalSince(opened), boot, total, hits.count, timeouts, failures.count - timeouts))
        if !finished { problems.append("搜索 100 秒还没结束") }
        if hits.isEmpty { problems.append("没有任何源搜到「\(keyword)」") }
        if timeouts * 5 > total { problems.append("\(total) 个源里有 \(timeouts) 个搜索超时") }
        return hits
    }

    /// 依次打开有结果的源并播放，3 部能播就够了。网盘和失效的源播不了很正常，所以多试几个
    private func play(from names: [String], keyword: String) async {
        let deadline = Date().addingTimeInterval(90)
        var played = 0
        for name in names.prefix(8) where played < 3 && Date() < deadline {
            guard let site = state.enabledSites.first(where: { $0.name == name }) else { continue }
            let result = await play(site, keyword: keyword)
            print("   \(result.ok ? "✅" : "·") \(name)：\(result.detail)")
            if result.ok { played += 1 }
        }
        if !names.isEmpty, played < 2 { problems.append("只有 \(played) 部能播") }
    }

    private func play(_ site: Site, keyword: String) async -> (ok: Bool, detail: String) {
        step = "打开 \(site.name) "
        let start = Date()
        let shelf: String, vod: Vod
        do {
            let category = try await state.client.categories(site: site).first
            shelf = "分类页 \(try await state.client.browse(site: site, category: category, page: 1).list.count) 部"
        } catch {
            return (false, "打不开：\(error.localizedDescription)")
        }
        do {
            let found = try await state.client.search(site: site, keyword: keyword, page: 1).list
            guard let hit = found.first(where: { SearchRelevance.matches($0.vod_name, keyword) }) else {
                return (false, "\(shelf)，再搜一次却没有结果")
            }
            vod = try await state.client.detail(site: site, vodId: hit.displayId)
        } catch {
            return (false, "\(shelf)，详情打不开：\(error.localizedDescription)")
        }
        guard let group = vod.playGroups.first, let episode = vod.episodes(group: group).first else {
            return (false, "\(shelf)，没有可播放的剧集")
        }

        step = "播放 \(site.name) "
        let session = PlayerSession(), before = log.count, opening = Date()
        session.payload = PlayerPayload(site: site, vod: vod, episode: episode, episodes: vod.episodes(group: group))
        show(PlayerWindowView(), session: session)
        defer { window.contentView = nil }
        // 失败时 App 会自己换线路，全部试完才算播不了；只有一条线路时报错就是最终结果
        _ = await waitUntil(35) {
            let errors = self.lines("❌ ", after: before)
            return self.position > 0.3 || errors.contains { $0.hasPrefix("所有线路均失败") }
                || (vod.playGroups.count == 1 && !errors.isEmpty)
        }
        let waited = Date().timeIntervalSince(opening), from = position
        let switches = lines("⇄ 已切换到线路", after: before).count
        let note = switches == 0 ? "" : "（自动换了 \(switches) 次线路）"
        guard from > 0.3 else {
            let reason = lines("❌ ", after: before).last ?? "没有画面"
            return (false, String(format: "%@，%.0f 秒没播起来%@：%@", shelf, waited, note, reason))
        }
        await pause(3)
        guard position - from > 1.5 else { return (false, "\(shelf)，起播后停住") }
        return (true, String(format: "%@，打开 %.1f 秒，起播 %.1f 秒%@",
                             shelf, opening.timeIntervalSince(start), waited, note))
    }

    /// 真实的源不一定碰得上慢服务器，所以自己造一个：接受连接，3 秒不应答。这期间窗口不能卡
    private func playSlowVideo() async {
        step = "等待很慢的视频服务器"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let queue = DispatchQueue(label: "slow-video"), asked = DispatchSemaphore(value: 0)
        let server = try? NWListener(using: parameters)
        server?.newConnectionHandler = { connection in
            asked.signal()
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { connection.cancel() }
        }
        server?.start(queue: queue)
        defer { server?.cancel() }
        _ = await waitUntil(2) { server?.port?.rawValue ?? 0 != 0 }
        let port = server?.port?.rawValue ?? 0

        let spider = ManagedAndroidSpiderClient(transport: SlowVideoBridge(port: port))
        let slowState = AppState(backend: (TVBoxClient(managedAndroidSpider: spider), nil))
        let episode = Episode(title: "1", url: "1", group: "慢", index: 0), session = PlayerSession()
        session.payload = PlayerPayload(site: Site(name: "慢", api: "csp_Slow", type: 3), vod: Vod(vod_id: 1, vod_name: "慢"),
                                        episode: episode, episodes: [episode])
        show(PlayerWindowView(), session: session, state: slowState)
        await pause(4)
        window.contentView = nil
        if asked.wait(timeout: .now()) == .timedOut { problems.append("慢视频没播起来，窗口会不会卡住没检查到") }
    }

    private func checkRuntime() {
        let checks = lines("🌐 模拟器联网自检：")
        if let last = checks.last, !last.contains(" 0 个打不开"), !last.contains(" 1 个打不开") {
            problems.append("模拟器上不了网：\(last)")
        }
        for line in lines("♻️ ") { print("   ♻️ \(line)") }
    }

    // MARK: - 工具

    private var log: String { (try? String(contentsOf: PlayerLog.fileURL, encoding: .utf8)) ?? "" }

    /// 日志里以 prefix 开头的行（去掉时间和 prefix）。源地址不外露
    private func lines(_ prefix: String, after offset: Int = 0) -> [String] {
        log.dropFirst(offset).split(separator: "\n").compactMap { line in
            guard let body = line.range(of: "] " + prefix) else { return nil }
            return String(line[body.upperBound...])
                .replacingOccurrences(of: #"[a-z]+://\S+"#, with: "<地址>", options: .regularExpression)
        }
    }

    private func show(_ view: some View, session: PlayerSession? = nil, state: AppState? = nil) {
        window.contentView = NSHostingView(
            rootView: view.environmentObject(state ?? self.state).environmentObject(session ?? PlayerSession()))
        window.orderBack(nil)
    }

    /// 播放窗口里的播放器走到第几秒
    private var position: Double {
        func find(_ view: NSView?) -> AVPlayerView? {
            (view as? AVPlayerView) ?? view?.subviews.lazy.compactMap(find).first
        }
        guard let player = find(window.contentView)?.player else { return 0 }
        player.isMuted = true
        return player.currentTime().seconds
    }

    private func tick() {
        let late = Date().timeIntervalSince(lastTick)
        if late > stall.seconds { stall = (late, step) }
        lastTick = Date()
    }

    private func waitUntil(_ seconds: Double, _ done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if done() { return true }
            await pause(0.05)
        }
        return done()
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

// 续播位置、正在用的 jar 等设置按进程名单独存放，前后都清空
let settings = ProcessInfo.processInfo.processName
UserDefaults.standard.removePersistentDomain(forName: settings)
NSApplication.shared.setActivationPolicy(.prohibited)
// 主线程彻底卡死时上面的步骤都不会再走，由后台线程收场（模拟器由脚本关闭）
Thread.detachNewThread {
    Thread.sleep(forTimeInterval: 300)
    print("\n❌ 有问题：\n   - 5 分钟还没跑完，窗口可能卡死")
    _exit(1)
}
Task { @MainActor in
    let passed = await Replay().run(keyword: CommandLine.arguments.dropFirst().first)
    UserDefaults.standard.removePersistentDomain(forName: settings)
    exit(passed ? 0 : 1)
}
NSApplication.shared.run()
