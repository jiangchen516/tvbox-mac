import XCTest
@testable import TVBoxMacCore

final class ManagedAndroidSpiderRuntimeTests: XCTestCase {
    func testStopWithoutStartIsSafeAndIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvbox-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = ManagedAndroidRuntimeController(
            sdkRoot: root.appendingPathComponent("sdk"),
            avdName: "TestAVD",
            avdHome: root.appendingPathComponent("avd"),
            userHome: root.appendingPathComponent("home")
        )
        let runtime = ManagedAndroidSpiderRuntime(
            controller: controller,
            bridgeAPK: root.appendingPathComponent("bridge.apk")
        )
        await runtime.stop()
        await runtime.stop()
    }

    /// 模拟器启动后上不了网而本机正常：重启一次。重启后仍不行也不再重试，避免无限循环
    func testEmulatorThatStartsWithoutInternetIsRestartedOnce() async throws {
        let launches = try await emulatorLaunches { $0.host != "127.0.0.1" }
        XCTAssertEqual(launches, 2)
    }

    func testEmulatorWithInternetIsStartedOnlyOnce() async throws {
        let launches = try await emulatorLaunches { _ in true }
        XCTAssertEqual(launches, 1)
    }

    /// 源的服务器回空内容时，jar 报的错和断网时一模一样，而一次搜索会换几种参数重试，一个源就能连着失败几次。
    /// 模拟器自己能上网就不能重启它：重启的二十几秒里其他源会全部失败
    func testFailingSourceDoesNotRestartAnEmulatorWithInternet() async throws {
        let launches = try await emulatorLaunches(whenASourceFailsAndInternetIsLost: false)
        XCTAssertEqual(launches, 1)
    }

    /// 启动时正常、用着用着断网的模拟器仍要重启
    func testEmulatorThatLosesInternetWhileRunningIsRestarted() async throws {
        let launches = try await emulatorLaunches(whenASourceFailsAndInternetIsLost: true)
        XCTAssertEqual(launches, 2)
    }

    /// 源打不开时用户可能正在设置里手动重启：启动途中当然连不上，不能当成断网再重启一次、打断它
    func testCheckWaitsForAnEmulatorThatIsStillStarting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvbox-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try LoopbackServer { $0 == "/health" ? #"{"ok":true}"# : nil }
        let port = Int(await bridge.start())
        defer { bridge.stop() }
        let runtime = try fakeRuntime(in: root, port: port) { url in
            url.host != "127.0.0.1" || FileManager.default.fileExists(atPath: root.path + "/launches.txt")
        }
        let cutOff = await runtime.isCutOff()
        await runtime.stop()
        XCTAssertFalse(cutOff)
    }

    /// 某个源的 jar 崩溃会带走整个 Bridge，Android 只拉起进程、不恢复服务：要把它启动回来，请求重发一次，
    /// 否则其他源会一直断到重启 App
    func testRequestSurvivesACrashedBridge() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvbox-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let commands = root.appendingPathComponent("adb.txt")
        // 第一次启动后 Bridge 一收到请求就崩溃，第二次启动后恢复正常
        let bridge = try LoopbackServer { target in
            let starts = ((try? String(contentsOf: commands, encoding: .utf8)) ?? "").components(separatedBy: "BridgeActivity").count - 1
            if target == "/health" { return starts == 1 && FileManager.default.fileExists(atPath: root.path + "/crashed") ? nil : #"{"ok":true}"# }
            if starts == 1 { try? Data().write(to: root.appendingPathComponent("crashed")); return LoopbackServer.hangUp }
            return #"{"ok":true,"result":"answer"}"#
        }
        let port = Int(await bridge.start())
        defer { bridge.stop() }
        let runtime = try fakeRuntime(in: root, port: port) { _ in true }
        let response = try await runtime.send(AndroidDexBridgeRequest(operation: "categories", site: Site(name: "源", api: "csp_S", type: 3)))
        await runtime.stop()
        XCTAssertEqual(response.data, .string("answer"))
    }

    /// 用假的 SDK 走完整个启动流程，返回模拟器被启动的次数。
    private func emulatorLaunches(reachable: @escaping @Sendable (URL) async -> Bool) async throws -> Int {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvbox-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try LoopbackServer { $0 == "/health" ? #"{"ok":true}"# : nil }
        let port = Int(await bridge.start())
        defer { bridge.stop() }
        let runtime = try fakeRuntime(in: root, port: port, reachable: reachable)
        try await runtime.prepare()
        await runtime.stop()
        return try String(contentsOf: root.appendingPathComponent("launches.txt"), encoding: .utf8).split(separator: "\n").count
    }

    /// 启动后一个源连着失败 4 次，返回模拟器被启动的次数。
    /// - Parameter lost: 启动后模拟器断网，重启才恢复；false 则一直能上网
    private func emulatorLaunches(whenASourceFailsAndInternetIsLost lost: Bool) async throws -> Int {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvbox-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = try LoopbackServer {
            $0 == "/health" ? #"{"ok":true}"# : #"{"ok":false,"error":"JSONException: End of input at character 0 of "}"#
        }
        let port = Int(await bridge.start())
        defer { bridge.stop() }
        let launches: @Sendable () -> Int = {
            ((try? String(contentsOf: root.appendingPathComponent("launches.txt"), encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        let runtime = try fakeRuntime(in: root, port: port) { url in
            url.host != "127.0.0.1" || launches() != 1 || !FileManager.default.fileExists(atPath: root.path + "/lost")
        }
        try await runtime.prepare()
        if lost { try Data().write(to: root.appendingPathComponent("lost")) }
        let client = ManagedAndroidSpiderClient(transport: runtime)
        for _ in 1...4 { _ = try? await client.categories(site: Site(name: "源", api: "csp_S", type: 3)) }
        await runtime.stop()
        return launches()
    }

    /// 假 emulator 每次启动在 launches.txt 记一行参数；假 adb 把命令记进 adb.txt，并对启动流程都回答「已就绪」
    private func fakeRuntime(in root: URL, port: Int, idleLimit: TimeInterval = 300,
                             reachable: @escaping @Sendable (URL) async -> Bool = { _ in true }) throws -> ManagedAndroidSpiderRuntime {
        for (path, body) in [
            ("sdk/emulator/emulator", "echo $$ > '\(root.path)/pid.txt'; echo \"$*\" >> '\(root.path)/launches.txt'; exec sleep 60"),
            ("sdk/platform-tools/adb", "echo \"$*\" >> '\(root.path)/adb.txt'; case \"$*\" in *get-state) echo device;; *boot_completed) echo 1;; *'snapshot save'*) sleep 0.3; echo OK;; esac")
        ] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("avd/\(root.lastPathComponent).avd"), withIntermediateDirectories: true)
        let apk = root.appendingPathComponent("bridge.apk")
        if !FileManager.default.fileExists(atPath: apk.path) { try Data("v1".utf8).write(to: apk) }
        return ManagedAndroidSpiderRuntime(
            controller: ManagedAndroidRuntimeController(
                sdkRoot: root.appendingPathComponent("sdk"), avdName: root.lastPathComponent, hostBridgePort: port,
                avdHome: root.appendingPathComponent("avd"), userHome: root.appendingPathComponent("home"), wakeTimeout: 1),
            bridgeAPK: apk,
            networkCheck: EmulatorNetworkCheck(bridgePort: port, reachable: reachable), idleLimit: idleLimit)
    }

    /// 停止模拟器之前要让安卓把新文件写进磁盘，否则刚下载的 jar 会变成空文件
    func testStoppingSavesFilesWhileTheEmulatorIsStillRunning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // 假的 emulator 只是等着；假的 adb 记下每条命令，以及那时 emulator 还在不在
        for (path, script) in [
            ("emulator/emulator", "echo $$ > '\(root.path)/pid'; exec sleep 30"),
            ("platform-tools/adb", """
            alive=no; kill -0 "$(cat '\(root.path)/pid')" 2>/dev/null && alive=yes
            echo "$* running=$alive" >> '\(root.path)/log'
            case "$*" in *get-state) echo device;; *boot_completed) echo 1;; esac
            """)
        ] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n\(script)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let bridge = try await LocalServer(pages: ["/health": #"{"ok":true}"#])
        let controller = ManagedAndroidRuntimeController(
            sdkRoot: root, avdName: "x", consolePort: 5570, hostBridgePort: Int(bridge.port),
            avdHome: root, userHome: root)

        try await controller.start(bridgeAPK: root.appendingPathComponent("platform-tools/adb"))
        await controller.stop()

        let log = try String(contentsOf: root.appendingPathComponent("log"), encoding: .utf8).split(separator: "\n")
        XCTAssertTrue(log.contains("-s emulator-5570 shell sync running=yes"), log.suffix(3).joined(separator: "; "))
        XCTAssertEqual(log.last, "kill-server running=no")
    }

    // MARK: - 存下状态、用不着时停掉

    /// 每个测试一套假 SDK 和假 Bridge
    private struct Fake {
        let root: URL, port: Int, bridge: LoopbackServer
        func lines(_ file: String) -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        /// 每次启动是从头开机，还是接着存下的状态
        var starts: [String] { lines("launches.txt").map { $0.contains("-snapshot ready") ? "接着用" : "从头" } }
        func count(_ command: String) -> Int { lines("adb.txt").filter { $0.contains(command) }.count }
    }

    private func withFake(health: @escaping @Sendable (Fake) -> Bool = { _ in true }, _ body: (Fake) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tvbox-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let box = Box()
        let bridge = try LoopbackServer { target in
            if target == "/health" { return box.fake.map(health) == false ? nil : #"{"ok":true}"# }
            return #"{"ok":true,"result":"answer"}"#
        }
        let fake = Fake(root: root, port: Int(await bridge.start()), bridge: bridge)
        box.fake = fake
        defer { bridge.stop() }
        try await body(fake)
    }
    private final class Box: @unchecked Sendable { var fake: Fake? }
    private let request = AndroidDexBridgeRequest(operation: "categories", site: Site(name: "源", api: "csp_S", type: 3))

    /// 完整启动要几十秒：停的时候把状态存下来，下次接着用。安卓的时钟停在存的那一刻，要拨回来；
    /// 存之前的网络连接对方早就没有了，不关掉的话，用到它们的请求要干等十来秒才失败
    func testSecondStartContinuesFromTheSavedState() async throws {
        try await withFake { fake in
            for _ in 1...2 {
                let runtime = try fakeRuntime(in: fake.root, port: fake.port)
                try await runtime.prepare()
                await runtime.stop()
            }
            XCTAssertEqual(fake.starts, ["从头", "接着用"])
            XCTAssertEqual(fake.count("install -r"), 1, "接着用时 Bridge 已经装好在运行")
            XCTAssertEqual(fake.count("date @"), 1)
            XCTAssertEqual(fake.count("ss -K -t"), 1)
            // 不应答的服务器 7 秒就算连不上：默认要等 15–30 秒，期间别的播放请求都在后面排队
            XCTAssertEqual(fake.count("echo 2 > /proc/sys/net/ipv4/tcp_syn_retries"), 2, "从头启动、接着用都要设")
        }
    }

    /// 自检要问三个网站，约 1 秒。接着用时不必先查：真的断网了，源一失败就会查、会重启
    func testContinuingDoesNotWaitForTheInternetCheck() async throws {
        try await withFake { fake in
            let first = try fakeRuntime(in: fake.root, port: fake.port)
            try await first.prepare()
            await first.stop()
            let checks = Counter()
            let second = try fakeRuntime(in: fake.root, port: fake.port) { _ in checks.add(); return true }
            try await second.prepare()
            XCTAssertEqual(checks.value, 0)
            let cutOff = await second.isCutOff()
            XCTAssertFalse(cutOff)
            XCTAssertGreaterThan(checks.value, 0, "源失败以后照样会查")
            await second.stop()
        }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// 模拟器停的时候会另开一个看门进程，比 App 晚退半秒：macOS 就会提示「TVBoxMac 在后台运行」
    func testNothingOfTheEmulatorIsLeftAfterStopping() async throws {
        try await withFake { fake in
            let runtime = try fakeRuntime(in: fake.root, port: fake.port)
            try await runtime.prepare()
            let pid = try XCTUnwrap(fake.lines("pid.txt").first)
            let script = fake.root.appendingPathComponent("sdk/emulator/helper")
            try "while :; do sleep 0.1; done".write(to: script, atomically: true, encoding: .utf8)
            let helpers = try [["-kill", pid, "-sleep", "20"], ["--monitor-pid=\(pid)", "--database=x"], ["-kill", "1\(pid)", "-sleep", "20"]].map { arguments in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = [script.path] + arguments
                try process.run()
                return process
            }
            defer { helpers.forEach { $0.terminate() } }
            await runtime.stop()
            try await waitUntil { !helpers[0].isRunning && !helpers[1].isRunning }
            XCTAssertTrue(helpers[2].isRunning, "别的模拟器的不归这里管")
        }
    }

    /// Bridge 传视频的线程等不到应答的服务器时会一直等，占满以后自检也卡住，看上去像断网：
    /// 关掉连接就好了，不用花近一分钟重启
    func testStuckConnectionsAreClosedInsteadOfRestarting() async throws {
        try await withFake { fake in
            let stuck = Counter()
            let runtime = try fakeRuntime(in: fake.root, port: fake.port) { url in
                url.host != "127.0.0.1" || stuck.value == 0 || fake.count("ss -K -t") > 0
            }
            try await runtime.prepare()
            stuck.add()
            let cutOff = await runtime.isCutOff()
            XCTAssertFalse(cutOff)
            XCTAssertEqual(fake.count("ss -K -t"), 1)
            await runtime.stop()
        }
    }

    /// 经模拟器放过视频以后，把等不到应答的连接清掉一次，不让它们越积越多
    func testConnectionsAreClosedOnceAfterAVideoThroughTheEmulator() async throws {
        try await withFake { fake in
            let runtime = try fakeRuntime(in: fake.root, port: fake.port, idleLimit: 1)
            try await runtime.prepare()
            EmulatorStreams.set("test", url: URL(string: "http://127.0.0.1:1/proxy/media/1"))
            try await Task.sleep(nanoseconds: 400_000_000)
            XCTAssertEqual(fake.count("ss -K -t"), 0, "还在放，不能断")
            EmulatorStreams.set("test", url: nil)
            try await waitUntil { fake.count("ss -K -t") == 1 }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(fake.count("ss -K -t"), 1)
            await runtime.stop()
        }
    }

    /// App 崩溃或被强制退出时，它的模拟器会留下来占着内存；下次启动要先停掉它，否则永远没人停
    func testEmulatorLeftBehindByACrashedAppIsStopped() async throws {
        try await withFake { fake in
            let runtime = try fakeRuntime(in: fake.root, port: fake.port)
            func leftOver(port: Int) throws -> Process {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "while :; do sleep 0.1; done", "-avd", fake.root.lastPathComponent, "-no-window", "-port", "\(port)", "-no-snapshot"]
                try process.run()
                return process
            }
            let mine = try leftOver(port: 5556), other = try leftOver(port: 5560)
            defer { mine.terminate(); other.terminate() }
            try await runtime.prepare()
            XCTAssertFalse(mine.isRunning)
            XCTAssertTrue(other.isRunning, "别的端口上的模拟器不是这个 App 的")
            await runtime.stop()
        }
    }

    /// 存下的状态只用一次。App 崩溃时来不及存新的，再用旧的会丢掉那次登录和下载的东西
    func testStateIsNotReusedAfterACrash() async throws {
        try await withFake { fake in
            let first = try fakeRuntime(in: fake.root, port: fake.port)
            try await first.prepare()
            await first.stop()
            let crashed = try fakeRuntime(in: fake.root, port: fake.port)
            try await crashed.prepare()   // 没有正常停止
            let next = try fakeRuntime(in: fake.root, port: fake.port)
            try await next.prepare()
            XCTAssertEqual(fake.starts, ["从头", "接着用", "从头"])
            await crashed.stop()
            await next.stop()
        }
    }

    /// App 更新带了新的 Bridge：存下的状态里还是旧的，要从头启动并安装
    func testNewBridgeStartsFromScratch() async throws {
        try await withFake { fake in
            try FileManager.default.createDirectory(at: fake.root, withIntermediateDirectories: true)
            for version in ["v1", "v2"] {
                try Data(version.utf8).write(to: fake.root.appendingPathComponent("bridge.apk"))
                let runtime = try fakeRuntime(in: fake.root, port: fake.port)
                try await runtime.prepare()
                await runtime.stop()
            }
            XCTAssertEqual(fake.starts, ["从头", "从头"])
            XCTAssertEqual(fake.count("install -r"), 2)
        }
    }

    /// 存下的状态唤醒后 Bridge 不应答：放弃它，从头启动，不能让用户卡住
    func testStateThatDoesNotWakeUpIsDropped() async throws {
        try await withFake(health: { $0.starts.last != "接着用" }) { fake in
            for _ in 1...2 {
                let runtime = try fakeRuntime(in: fake.root, port: fake.port)
                try await runtime.prepare()
                await runtime.stop()
            }
            XCTAssertEqual(fake.starts, ["从头", "接着用", "从头"])
            XCTAssertEqual(fake.count("install -r"), 2)
        }
    }

    /// 断网后的重启必须从头开机：存下断网时的状态再接着用，还是断网
    func testRestartNeverContinuesTheOldState() async throws {
        try await withFake { fake in
            let runtime = try fakeRuntime(in: fake.root, port: fake.port)
            try await runtime.prepare()
            try await runtime.restart()
            XCTAssertEqual(fake.starts, ["从头", "从头"])
            XCTAssertEqual(fake.count("snapshot save"), 0)
            await runtime.stop()
        }
    }

    /// 用不着时停掉，把内存还给系统；再有请求时自动接着用
    func testIdleEmulatorStopsAndComesBackForTheNextRequest() async throws {
        try await withFake { fake in
            let runtime = try fakeRuntime(in: fake.root, port: fake.port, idleLimit: 0.3)
            _ = try await runtime.send(request)
            try await waitUntil { fake.count("kill-server") == 1 }
            XCTAssertEqual(fake.count("snapshot save"), 1)
            let answer = try await runtime.send(request)
            XCTAssertEqual(answer.data, .string("answer"))
            XCTAssertEqual(fake.starts, ["从头", "接着用"])
            await runtime.stop()
        }
    }

    /// 停的那一两秒里来的请求要等它停完、重新起来，不能去问正在停的那个
    func testRequestDuringTheStopIsStillAnswered() async throws {
        try await withFake { fake in
            let runtime = try fakeRuntime(in: fake.root, port: fake.port)
            _ = try await runtime.send(request)
            async let stopped: Void = runtime.stop()
            try await waitUntil { fake.count("snapshot save") == 1 }   // 正在存，还要 0.3 秒
            let answer = try await runtime.send(request)
            await stopped
            XCTAssertEqual(answer.data, .string("answer"))
            XCTAssertEqual(fake.starts, ["从头", "接着用"])
            await runtime.stop()
        }
    }

    /// 有些源的视频全程经模拟器传输：放着、暂停着、下载着的时候都不能停
    func testEmulatorStaysWhileAVideoComesThroughIt() async throws {
        try await withFake { fake in
            EmulatorStreams.set("测试", url: URL(string: "http://127.0.0.1:19978/proxy/media/abc"))
            defer { EmulatorStreams.set("测试", url: nil) }
            let runtime = try fakeRuntime(in: fake.root, port: fake.port, idleLimit: 0.2)
            _ = try await runtime.send(request)
            try await Task.sleep(nanoseconds: 1_200_000_000)
            XCTAssertEqual(fake.count("kill-server"), 0)
            EmulatorStreams.set("测试", url: URL(string: "https://cdn.example/film.m3u8"))   // 换成直接从网上播的
            try await waitUntil { fake.count("kill-server") == 1 }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { return XCTFail("等了 8 秒也没有发生") }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }
}
