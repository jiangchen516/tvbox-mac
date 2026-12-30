import CryptoKit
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
    private let memoryMB: Int?
    private let wakeTimeout: TimeInterval
    private var emulatorProcess: Process?
    // 现在的状态配的是哪个 Bridge、哪版模拟器；启动没走完时是 nil，那样的状态不能存
    private var currentStateKey: String?
    // 有这个文件才说明上次正常停止、状态存好了
    private var stateFile: URL { avdHome.appendingPathComponent("\(avdName).avd/saved-state.txt") }

    /// 本机装好的安卓：优先用精简版（安卓 11，1 GB 内存就够），没有就用以前装的完整版
    public static func installed(
        sdkRoot: URL, avdHome: URL, userHome: URL,
        consolePort: Int = 5556, adbServerPort: Int = 5_038, hostBridgePort: Int = 19_978
    ) -> ManagedAndroidRuntimeController {
        let light = FileManager.default.fileExists(atPath: avdHome.appendingPathComponent("TVBoxMac_Light.ini").path)
        return ManagedAndroidRuntimeController(
            sdkRoot: sdkRoot, avdName: light ? "TVBoxMac_Light" : "TVBoxMac_Runtime",
            consolePort: consolePort, adbServerPort: adbServerPort, hostBridgePort: hostBridgePort,
            avdHome: avdHome, userHome: userHome, memoryMB: light ? 1024 : nil)
    }

    public init(
        sdkRoot: URL,
        avdName: String,
        consolePort: Int = 5556,
        adbServerPort: Int = 5_038,
        hostBridgePort: Int = 19_978,
        guestBridgePort: Int = 9_978,
        avdHome: URL,
        userHome: URL,
        memoryMB: Int? = nil,
        wakeTimeout: TimeInterval = 10
    ) {
        self.toolchain = AndroidRuntimeToolchain(sdkRoot: sdkRoot)
        self.avdName = avdName
        self.consolePort = consolePort
        self.adbServerPort = adbServerPort
        self.hostBridgePort = hostBridgePort
        self.guestBridgePort = guestBridgePort
        self.avdHome = avdHome
        self.userHome = userHome
        self.memoryMB = memoryMB
        self.wakeTimeout = wakeTimeout
    }

    /// - Returns: 接着上次存下的状态用（false 是完整启动）
    @discardableResult
    public func start(bridgeAPK: URL) async throws -> Bool {
        guard toolchain.isUsable else { throw AndroidRuntimeControllerError.unavailableToolchain }
        guard FileManager.default.isReadableFile(atPath: bridgeAPK.path) else {
            throw AndroidRuntimeControllerError.bridgeAPKMissing
        }
        let key = stateKey(bridgeAPK: bridgeAPK)
        if emulatorProcess == nil || emulatorProcess?.isRunning != true {
            terminateLeftover()
            // 存下的状态只用一次：这次要是崩溃了，下次从头启动，不会退回到更早的状态
            let saved = try? String(contentsOf: stateFile, encoding: .utf8)
            try? FileManager.default.removeItem(at: stateFile)
            currentStateKey = nil
            try launchEmulator(continuing: saved == key)
            if saved == key {
                if try await wakeUp() {
                    currentStateKey = key
                    return true
                }
                PlayerLog.append("⚠️ 存下的状态唤不醒，改为完整启动")
                terminateEmulator()
                try launchEmulator(continuing: false)
            }
        }
        try await waitForBoot()
        _ = try runADB(["install", "-r", bridgeAPK.path], timeout: 120)
        _ = try? runADB([
            "shell", "setprop",
            "debug.wm.disable_deprecated_target_sdk_dialog", "true"
        ], timeout: 8)
        _ = try? runADB(["shell", "su 0 sh -c '\(Self.giveUpOnDeadServers)'"], timeout: 3)
        _ = try runADB(["shell", "am", "start", "-n", "com.okvideomac.dexbridge/.BridgeActivity"])
        try forwardPorts()
        try await waitForBridgeHealth()
        currentStateKey = key
        return false
    }

    private func forwardPorts() throws {
        _ = try runADB(["forward", "tcp:\(hostBridgePort)", "tcp:\(guestBridgePort)"])
        // spider 代理端口（9979）：播放走 spider 的 proxy 服务（/proxy?do=m3u8），
        // 与桥 API 端口不同，需要单独转发
        _ = try runADB(["forward", "tcp:\(hostBridgePort + 1)", "tcp:\(guestBridgePort + 1)"])
    }

    /// 接着存下的状态用：Bridge 已经在里面运行，一两秒就能应答
    private func wakeUp() async throws -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < wakeTimeout, emulatorProcess?.isRunning == true {
            try Task.checkCancellation()
            if (try? forwardPorts()) != nil, await bridgeIsHealthy() {
                // 安卓的时钟停在存的那一刻，要拨回来：按时间签名的源会拒绝差太多的请求。
                // 存之前的网络连接对方早就没有了，不关掉的话，用到的请求要干等十来秒
                closeConnections(settingClock: true)
                PlayerLog.append(String(format: "⚡ 安卓接着上次的状态启动，用时 %.1f 秒", Date().timeIntervalSince(start)))
                return true
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// 服务器不应答时 7 秒就算连不上（连接最多重试 2 次）。安卓默认由源自己决定等多久，常是 15–30 秒，
    /// 期间别的播放请求都在 Bridge 里排队。实测能用的服务器最慢 3.3 秒接通，不能再短
    private static let giveUpOnDeadServers = "echo 2 > /proc/sys/net/ipv4/tcp_syn_retries"

    /// 关掉安卓里所有的网络连接，约 0.1 秒；关一遍偶尔会漏，所以两遍
    public func closeConnections(settingClock: Bool = false) {
        let setUp = settingClock ? "date @\(Int(Date().timeIntervalSince1970)); \(Self.giveUpOnDeadServers); " : ""
        _ = try? runADB(["shell", "su 0 sh -c '\(setUp)ss -K -t; ss -K -t'"], timeout: 3)
    }

    /// 存下的状态只能配同一个 Bridge、同一版模拟器和同样的内存
    private func stateKey(bridgeAPK: URL) -> String {
        let bridge = (try? Data(contentsOf: bridgeAPK)).map { "\(SHA256.hash(data: $0))" } ?? ""
        let emulator = toolchain.sdkRoot.appendingPathComponent("emulator/source.properties")
        return stableHash("\(bridge) \((try? String(contentsOf: emulator, encoding: .utf8)) ?? "") \(memoryMB ?? 0)")
    }

    /// 存下现在的状态（1 秒多）。没存成就不留标记，下次从头启动
    private func saveState() async {
        guard let currentStateKey, await bridgeIsHealthy(),
              let answer = try? runADB(["emu", "avd", "snapshot", "save", "ready"], timeout: 5), answer.contains("OK") else { return }
        try? currentStateKey.write(to: stateFile, atomically: true, encoding: .utf8)
    }

    /// Bridge 没有应答时重新启动它（不动模拟器）；已经恢复就什么都不做
    public func reviveBridge() async throws {
        if await bridgeIsHealthy() { return }
        PlayerLog.append("♻️ Bridge 没有应答（多半是某个源的 jar 崩溃），重新启动它")
        _ = try runADB(["shell", "am", "start", "-n", "com.okvideomac.dexbridge/.BridgeActivity"])
        try await waitForBridgeHealth()
    }

    /// - Parameter saving: 存下现在的状态，下次接着用；断网等原因要从头启动时传 false
    public func stop(saving: Bool = true) async {
        guard let process = emulatorProcess else { return }
        if process.isRunning {
            // 安卓约 30 秒才把新文件写进磁盘，直接终止会让刚下载的 jar 变成打不开的空文件。平时 0.1 秒就好
            _ = try? runADB(["shell", "sync"], timeout: 1)
            if saving { await saveState() }
        }
        terminateEmulator()

        // The server uses a TVBoxMac-specific port, so shutting it down cannot
        // terminate Android Studio or another tool's default adb server (5037).
        do {
            _ = try runADB(["kill-server"], timeout: 1, deviceScoped: false)
            PlayerLog.append("Android Runtime 已停止；专用 ADB server 已关闭（port=\(adbServerPort)）")
        } catch {
            PlayerLog.append("Android Runtime 已停止；专用 ADB server 清理结果: \(error.localizedDescription)")
        }
    }

    private func terminateEmulator() {
        guard let process = emulatorProcess else { return }
        if process.isRunning {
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
        // 模拟器停的时候会另开一个看门进程（emulator -kill <pid>），比 App 晚退半秒，macOS 就会提示「TVBoxMac 在后台运行」
        signal("KILL", to: "emulator/.*( -kill |--monitor-pid=)\(process.processIdentifier) ")
        emulatorProcess = nil
        currentStateKey = nil
    }

    /// App 崩溃或被强制退出时，它的模拟器会留下来：占着内存，再也没人停它
    private func terminateLeftover() {
        let emulator = " -avd \(avdName) .* -port \(consolePort) "
        guard signal("TERM", to: emulator) else { return }
        PlayerLog.append("🧹 停掉上次没有正常退出的模拟器")
        let deadline = Date().addingTimeInterval(5)
        while signal("0", to: emulator), Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        _ = signal("KILL", to: emulator)
    }

    /// - Parameter pattern: 命令行里有这样内容的进程
    /// - Returns: 有没有这样的进程
    @discardableResult
    private func signal(_ name: String, to pattern: String) -> Bool {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-\(name)", "-f", pattern]
        guard (try? pkill.run()) != nil else { return false }
        pkill.waitUntilExit()
        return pkill.terminationStatus == 0
    }

    private func launchEmulator(continuing: Bool) throws {
        try FileManager.default.createDirectory(at: avdHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userHome, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = toolchain.emulator
        process.arguments = [
            "-avd", avdName,
            "-no-window", "-no-audio", "-no-boot-anim",
            "-gpu", "swiftshader_indirect", "-port", String(consolePort)
        ]
        + (continuing ? ["-snapshot", "ready", "-no-snapshot-save"] : ["-no-snapshot"])
        // 模拟器自己规定的最小内存偏大，只有直接告诉 QEMU 才有效；必须放在最后
        + (memoryMB.map { ["-lowram", "-qemu", "-m", String($0)] } ?? [])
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
