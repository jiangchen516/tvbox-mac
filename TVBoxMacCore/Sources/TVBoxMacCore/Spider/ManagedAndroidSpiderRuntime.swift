import Foundation

/// Lazy bridge transport: the emulator and Bridge APK are started only when a
/// Java/Dex site is actually requested. Native CatVod/JS paths do not pay this
/// startup cost.
public actor ManagedAndroidSpiderRuntime: AndroidDexBridgeTransport {
    private let controller: ManagedAndroidRuntimeController
    private let transport: AndroidDexBridgeHTTPTransport
    private let bridgeAPK: URL
    private let networkCheck: EmulatorNetworkCheck
    private var started = false
    private var preparationTask: Task<Void, Error>?

    public init(
        controller: ManagedAndroidRuntimeController,
        bridgeAPK: URL,
        transport: AndroidDexBridgeHTTPTransport? = nil
    ) {
        self.init(controller: controller, bridgeAPK: bridgeAPK, transport: transport,
                  networkCheck: EmulatorNetworkCheck(bridgePort: controller.hostBridgePort))
    }

    init(
        controller: ManagedAndroidRuntimeController,
        bridgeAPK: URL,
        transport: AndroidDexBridgeHTTPTransport? = nil,
        networkCheck: EmulatorNetworkCheck
    ) {
        self.controller = controller
        self.networkCheck = networkCheck
        self.bridgeAPK = bridgeAPK
        self.transport = transport ?? AndroidDexBridgeHTTPTransport(
            hostPort: controller.hostBridgePort
        )
    }

    /// 仅启动 Emulator、安装/启动 Bridge 并建立端口转发，不发起任何站点请求。
    /// 可由用户选择在 App 启动后后台调用，减少第一次打开 csp_ 源的冷启动等待。
    public func prepare() async throws {
        if started { return }
        if let preparationTask {
            try await preparationTask.value
            started = true
            return
        }

        let controller = self.controller
        let bridgeAPK = self.bridgeAPK
        let networkCheck = self.networkCheck
        let task = Task {
            try await controller.start(bridgeAPK: bridgeAPK)
            // 上不了网的模拟器用下去，源会集体「失效」；只重启一次，仍不行就照常使用
            guard await networkCheck.emulatorIsCutOff() else { return }
            PlayerLog.append("♻️ 模拟器启动后上不了网，重启一次")
            await controller.stop()
            try await controller.start(bridgeAPK: bridgeAPK)
            _ = await networkCheck.emulatorIsCutOff()   // 只为在日志里留下重启是否有效
        }
        preparationTask = task
        do {
            try await task.value
            started = true
            preparationTask = nil
        } catch {
            preparationTask = nil
            throw error
        }
    }

    public func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        try await prepare()
        do {
            return try await transport.send(request)
        } catch let error as URLError where error.code == .networkConnectionLost || error.code == .cannotConnectToHost {
            // 某个源的 jar 崩溃会带走整个 Bridge，Android 只拉起进程、不恢复服务，其他源会一直断着
            try await controller.reviveBridge()
            return try await transport.send(request)
        }
    }

    public func isCutOff() async -> Bool {
        guard (try? await prepare()) != nil else { return false }   // 正在启动时当然连不上，等它启动完再看
        return await networkCheck.emulatorIsCutOff()
    }

    /// 重启模拟器与 Bridge（Android 内部 DNS 失效时唯一可靠的恢复方式）。
    public func restart() async throws {
        await stop()
        try await prepare()
    }

    public func stop() async {
        if let preparationTask {
            preparationTask.cancel()
            _ = try? await preparationTask.value
        }
        await controller.stop()
        preparationTask = nil
        started = false
    }
}
