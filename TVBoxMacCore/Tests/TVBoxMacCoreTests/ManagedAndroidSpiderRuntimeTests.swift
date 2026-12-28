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

    /// 假 emulator 每次启动在 launches.txt 记一行；假 adb 把命令记进 adb.txt，并对启动流程都回答「已就绪」
    private func fakeRuntime(in root: URL, port: Int,
                             reachable: @escaping @Sendable (URL) async -> Bool) throws -> ManagedAndroidSpiderRuntime {
        for (path, body) in [
            ("sdk/emulator/emulator", "echo started >> '\(root.path)/launches.txt'; exec sleep 60"),
            ("sdk/platform-tools/adb", "echo \"$*\" >> '\(root.path)/adb.txt'; case \"$*\" in *get-state) echo device;; *boot_completed) echo 1;; esac")
        ] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let apk = root.appendingPathComponent("bridge.apk")
        try Data().write(to: apk)
        return ManagedAndroidSpiderRuntime(
            controller: ManagedAndroidRuntimeController(
                sdkRoot: root.appendingPathComponent("sdk"), avdName: "TestAVD", hostBridgePort: port,
                avdHome: root.appendingPathComponent("avd"), userHome: root.appendingPathComponent("home")),
            bridgeAPK: apk,
            networkCheck: EmulatorNetworkCheck(bridgePort: port, reachable: reachable))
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
}
