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
}
