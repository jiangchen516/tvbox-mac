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
    private var stopping: Task<Void, Never>?
    // 用不着时停掉模拟器，见 stopWhenIdle
    private let idleLimit: TimeInterval
    private var idleWatch: Task<Void, Never>?
    private var runningRequests = 0
    private var lastUsed = Date()
    private var closedAfter = EmulatorStreams.count   // 上次清理连接时，一共放过几次视频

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
        networkCheck: EmulatorNetworkCheck,
        idleLimit: TimeInterval = 300
    ) {
        self.controller = controller
        self.networkCheck = networkCheck
        self.idleLimit = idleLimit
        self.bridgeAPK = bridgeAPK
        self.transport = transport ?? AndroidDexBridgeHTTPTransport(
            hostPort: controller.hostBridgePort
        )
    }

    /// 仅启动 Emulator、安装/启动 Bridge 并建立端口转发，不发起任何站点请求。
    /// 可由用户选择在 App 启动后后台调用，减少第一次打开 csp_ 源的冷启动等待。
    public func prepare() async throws {
        if let stopping { await stopping.value }   // 正在停：等它停完再启动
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
            // 自检约 1 秒，接着用时不必先等它：真断网了，源一失败就会查（见 ManagedAndroidSpiderClient）
            if try await controller.start(bridgeAPK: bridgeAPK) { return }
            // 上不了网的模拟器用下去，源会集体「失效」；只重启一次，仍不行就照常使用
            guard await networkCheck.emulatorIsCutOff() else { return }
            PlayerLog.append("♻️ 模拟器启动后上不了网，重启一次")
            await controller.stop(saving: false)
            try await controller.start(bridgeAPK: bridgeAPK)
            _ = await networkCheck.emulatorIsCutOff()   // 只为在日志里留下重启是否有效
        }
        preparationTask = task
        do {
            try await task.value
            started = true
            preparationTask = nil
            stopWhenIdle()
        } catch {
            preparationTask = nil
            throw error
        }
    }

    public func send(_ request: AndroidDexBridgeRequest) async throws -> AndroidDexBridgeResponse {
        runningRequests += 1
        defer {
            runningRequests -= 1
            lastUsed = Date()
        }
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
        guard await networkCheck.emulatorIsCutOff() else { return false }
        // 也可能没断网，只是 Bridge 传视频的线程（一共 12 个）全在等不应答的服务器：关掉连接再查一次
        await controller.closeConnections()
        return await networkCheck.emulatorIsCutOff()
    }

    /// 从头重启模拟器与 Bridge（Android 内部 DNS 失效时唯一可靠的恢复方式）。存下断网时的状态再接着用，还是断网
    public func restart() async throws {
        await stop(saving: false)
        try await prepare()
    }

    /// - Parameter saving: 存下现在的状态，下次一两秒就能接着用
    public func stop(saving: Bool = true) async {
        if let stopping { return await stopping.value }
        let starting = preparationTask
        // 先改状态再停：停的一两秒里来的请求会等新的启动，而不是去问正在停的那个
        preparationTask = nil
        started = false
        idleWatch?.cancel()
        let task = Task { [controller] in
            if let starting {
                starting.cancel()
                _ = try? await starting.value
            }
            await controller.stop(saving: saving)
        }
        stopping = task
        await task.value
        stopping = nil
    }

    /// 一段时间用不着就停掉模拟器，把一个多 GB 内存还给系统；再有请求时自动接着用
    private func stopWhenIdle() {
        lastUsed = Date()
        idleWatch?.cancel()
        idleWatch = Task { [weak self, idleLimit] in
            repeat {
                try? await Task.sleep(nanoseconds: UInt64(idleLimit / 10 * 1_000_000_000))
            } while await self?.stopIfIdle() == false
        }
    }

    /// - Returns: 停掉了，或者本来就没在运行
    private func stopIfIdle() async -> Bool {
        guard started, !Task.isCancelled else { return true }
        if runningRequests > 0 || !EmulatorStreams.isEmpty {
            lastUsed = Date()
        } else if closedAfter != EmulatorStreams.count {
            // 刚经模拟器放过视频：Bridge 等不应答的服务器时会一直等，不关掉连接，这些线程就再也用不了
            closedAfter = EmulatorStreams.count
            await controller.closeConnections()
        }
        guard Date().timeIntervalSince(lastUsed) >= idleLimit else { return false }
        PlayerLog.append("💤 \(Int(idleLimit / 60)) 分钟没有用到安卓，先停掉模拟器")
        await stop()
        return true
    }
}
