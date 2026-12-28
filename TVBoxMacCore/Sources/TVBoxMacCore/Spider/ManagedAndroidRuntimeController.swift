import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct AndroidRuntimeToolchain: Sendable, Equatable {
    public let sdkRoot: URL
    public let adb: URL
    public let emulator: URL
    public let avdManager: URL?

    public init(sdkRoot: URL) {
        self.sdkRoot = sdkRoot
        self.adb = sdkRoot.appendingPathComponent("platform-tools/adb")
        self.emulator = sdkRoot.appendingPathComponent("emulator/emulator")
        let latest = sdkRoot.appendingPathComponent("cmdline-tools/latest/bin/avdmanager")
        self.avdManager = FileManager.default.isExecutableFile(atPath: latest.path) ? latest : nil
    }

    public var isUsable: Bool {
        FileManager.default.isExecutableFile(atPath: adb.path)
            && FileManager.default.isExecutableFile(atPath: emulator.path)
    }
}

public enum AndroidRuntimeControllerError: LocalizedError, Sendable {
    case unavailableToolchain
    case bridgeAPKMissing
    case commandFailed(String)
    case bootTimeout
    case bridgeHealthTimeout

    public var errorDescription: String? {
        switch self {
        case .unavailableToolchain: return "Android SDK 缺少 adb 或 emulator"
        case .bridgeAPKMissing: return "应用包内缺少已签名 Android Dex Bridge APK"
        case .commandFailed(let message): return "Android Runtime 命令失败: \(message)"
        case .bootTimeout: return "Android Emulator 启动超时"
        case .bridgeHealthTimeout: return "Android Dex Bridge health 检查超时"
        }
    }
}

public actor ManagedAndroidRuntimeController {
    public let toolchain: AndroidRuntimeToolchain
    public let avdName: String
    public let consolePort: Int
    /// Dedicated ADB server port so shutdown never kills another Android tool's server.
    public let adbServerPort: Int
    public let hostBridgePort: Int
    public let guestBridgePort: Int
    private let avdHome: URL
    private let userHome: URL
    private var emulatorProcess: Process?

    public init(
        sdkRoot: URL,
        avdName: String,
        consolePort: Int = 5556,
        adbServerPort: Int = 5_038,
        hostBridgePort: Int = 19_978,
        guestBridgePort: Int = 9_978,
        avdHome: URL,
        userHome: URL
    ) {
        self.toolchain = AndroidRuntimeToolchain(sdkRoot: sdkRoot)
        self.avdName = avdName
        self.consolePort = consolePort
        self.adbServerPort = adbServerPort
        self.hostBridgePort = hostBridgePort
        self.guestBridgePort = guestBridgePort
        self.avdHome = avdHome
        self.userHome = userHome
    }

    public func start(bridgeAPK: URL) async throws {
        guard toolchain.isUsable else { throw AndroidRuntimeControllerError.unavailableToolchain }
        guard FileManager.default.isReadableFile(atPath: bridgeAPK.path) else {
            throw AndroidRuntimeControllerError.bridgeAPKMissing
        }
        if emulatorProcess == nil || emulatorProcess?.isRunning != true {
            try launchEmulator()
        }
        try await waitForBoot()
        _ = try runADB(["install", "-r", bridgeAPK.path], timeout: 120)
        _ = try? runADB([
            "shell", "setprop",
            "debug.wm.disable_deprecated_target_sdk_dialog", "true"
        ], timeout: 8)
        _ = try runADB(["shell", "am", "start", "-n", "com.okvideomac.dexbridge/.BridgeActivity"])
        _ = try runADB(["forward", "tcp:\(hostBridgePort)", "tcp:\(guestBridgePort)"])
        // spider 代理端口（9979）：播放走 spider 的 proxy 服务（/proxy?do=m3u8），
        // 与桥 API 端口不同，需要单独转发
        _ = try runADB(["forward", "tcp:\(hostBridgePort + 1)", "tcp:\(guestBridgePort + 1)"])
        try await waitForBridgeHealth()
    }

    /// Bridge 没有应答时重新启动它（不动模拟器）；已经恢复就什么都不做
    public func reviveBridge() async throws {
        if await bridgeIsHealthy() { return }
        PlayerLog.append("♻️ Bridge 没有应答（多半是某个源的 jar 崩溃），重新启动它")
        _ = try runADB(["shell", "am", "start", "-n", "com.okvideomac.dexbridge/.BridgeActivity"])
        try await waitForBridgeHealth()
    }

    public func stop() {
        guard let process = emulatorProcess else { return }
        if process.isRunning {
            // 安卓约 30 秒才把新文件写进磁盘，直接终止会让刚下载的 jar 变成打不开的空文件。平时 0.1 秒就好
            _ = try? runADB(["shell", "sync"], timeout: 1)
            process.terminate()
            let gracefulDeadline = Date().addingTimeInterval(1.5)
            while process.isRunning && Date() < gracefulDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                #if canImport(Darwin)
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                #elseif canImport(Glibc)
                _ = Glibc.kill(process.processIdentifier, SIGKILL)
                #endif
            }
        }
        emulatorProcess = nil

        // The server uses a TVBoxMac-specific port, so shutting it down cannot
        // terminate Android Studio or another tool's default adb server (5037).
        do {
            _ = try runADB(["kill-server"], timeout: 1, deviceScoped: false)
            PlayerLog.append("Android Runtime 已停止；专用 ADB server 已关闭（port=\(adbServerPort)）")
        } catch {
            PlayerLog.append("Android Runtime 已停止；专用 ADB server 清理结果: \(error.localizedDescription)")
        }
    }

    private func launchEmulator() throws {
        try FileManager.default.createDirectory(at: avdHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userHome, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = toolchain.emulator
        process.arguments = [
            "-avd", avdName,
            "-no-window", "-no-audio", "-no-boot-anim", "-no-snapshot",
            "-gpu", "swiftshader_indirect", "-port", String(consolePort)
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["ANDROID_AVD_HOME"] = avdHome.path
        environment["ANDROID_USER_HOME"] = userHome.path
        environment["ANDROID_EMULATOR_HOME"] = userHome.path
        environment["ANDROID_HOME"] = toolchain.sdkRoot.path
        environment["ANDROID_SDK_ROOT"] = toolchain.sdkRoot.path
        environment["ANDROID_ADB_SERVER_PORT"] = String(adbServerPort)
        environment["PATH"] = [
            toolchain.sdkRoot.appendingPathComponent("platform-tools").path,
            toolchain.sdkRoot.appendingPathComponent("emulator").path,
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ].joined(separator: ":")
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AndroidRuntimeControllerError.commandFailed(error.localizedDescription)
        }
        emulatorProcess = process
    }

    private func waitForBoot() async throws {
        for _ in 0..<300 {
            try Task.checkCancellation()
            if (try? runADB(["get-state"], timeout: 5).trimmingCharacters(in: .whitespacesAndNewlines)) == "device",
               (try? runADB(["shell", "getprop", "sys.boot_completed"], timeout: 5)
                .trimmingCharacters(in: .whitespacesAndNewlines)) == "1",
               (try? runADB(["shell", "cmd", "package", "list", "packages"], timeout: 15)) != nil {
                return
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw AndroidRuntimeControllerError.bootTimeout
    }

    private func waitForBridgeHealth() async throws {
        for _ in 0..<30 {
            if await bridgeIsHealthy() { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw AndroidRuntimeControllerError.bridgeHealthTimeout
    }

    private func bridgeIsHealthy() async -> Bool {
        let url = URL(string: "http://127.0.0.1:\(hostBridgePort)/health")!
        guard let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 2)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return String(data: data, encoding: .utf8)?.contains("\"ok\":true") == true
    }

    private func runADB(
        _ arguments: [String],
        timeout: TimeInterval = 30,
        deviceScoped: Bool = true
    ) throws -> String {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = toolchain.adb
        process.arguments = (deviceScoped ? ["-s", "emulator-\(consolePort)"] : []) + arguments
        process.standardOutput = output
        process.standardError = error
        var environment = ProcessInfo.processInfo.environment
        environment["ANDROID_HOME"] = toolchain.sdkRoot.path
        environment["ANDROID_SDK_ROOT"] = toolchain.sdkRoot.path
        environment["ANDROID_ADB_SERVER_PORT"] = String(adbServerPort)
        process.environment = environment
        do {
            try process.run()
        } catch {
            throw AndroidRuntimeControllerError.commandFailed(error.localizedDescription)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            throw AndroidRuntimeControllerError.commandFailed("adb 命令超时")
        }
        let stdout = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw AndroidRuntimeControllerError.commandFailed(stderr.isEmpty ? stdout : stderr)
        }
        return stdout
    }
}
