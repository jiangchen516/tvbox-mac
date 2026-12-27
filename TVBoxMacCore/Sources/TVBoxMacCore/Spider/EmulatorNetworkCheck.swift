// EmulatorNetworkCheck.swift — 模拟器联网自检
//
// 模拟器断网或半断网时（例如 IPv4 全部瞬间失败、只有个别 IPv6 站点还通），Bridge 照常应答，
// 但多数源立刻返回空数据或崩溃，看起来像「源失效」；重启模拟器即恢复。
import Foundation

struct EmulatorNetworkCheck: Sendable {
    let bridgePort: Int
    var reachable: @Sendable (URL) async -> Bool = Self.responds

    /// 单个网站打不开（被墙、维护）不说明问题，所以看多数
    private static let hosts = ["www.baidu.com", "www.qq.com", "www.apple.com"]

    /// 经模拟器多数网站打不开，而本机能打开
    func emulatorIsCutOff() async -> Bool {
        let port = bridgePort
        let failed = await failures { "http://127.0.0.1:\(port)/v1/media?url=https%3A%2F%2F\($0)%2Ffavicon.ico" }
        PlayerLog.append("🌐 模拟器联网自检：\(Self.hosts.count) 个网站中 \(failed) 个打不开")
        guard failed > Self.hosts.count / 2 else { return false }
        return await failures { "https://\($0)/favicon.ico" } <= Self.hosts.count / 2
    }

    private func failures(_ address: (String) -> String) async -> Int {
        let urls = Self.hosts.compactMap { URL(string: address($0)) }
        return await withTaskGroup(of: Bool.self) { group in
            for url in urls { group.addTask { await reachable(url) } }
            return await group.reduce(0) { $0 + ($1 ? 0 : 1) }
        }
    }

    @Sendable private static func responds(_ url: URL) async -> Bool {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return false }
        return status < 500   // Bridge 打不开上游时回 502
    }
}
