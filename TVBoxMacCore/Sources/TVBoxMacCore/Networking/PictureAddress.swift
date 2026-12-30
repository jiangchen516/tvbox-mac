// PictureAddress.swift — 源给的海报地址：可能带着请求头，或者包着一层安卓里的代理
import Foundation

public enum PictureAddress {
    /// 解析 FongMi 图片 URL："...jpg@Referer=...@User-Agent=..." → (干净 URL, 请求头)
    public static func parse(_ raw: String) -> (url: URL?, headers: [String: String]) {
        var headers: [String: String] = [:]
        var urlPart = raw
        if let r = raw.range(of: "@Referer=") {
            let after = String(raw[r.upperBound...])
            let parts = after.components(separatedBy: "@User-Agent=")
            if !parts[0].isEmpty { headers["Referer"] = parts[0] }
            if parts.count > 1, !parts[1].isEmpty { headers["User-Agent"] = parts[1] }
            urlPart = String(raw[..<r.lowerBound])
        } else if let r = raw.range(of: "@User-Agent=") {
            headers["User-Agent"] = String(raw[r.upperBound...])
            urlPart = String(raw[..<r.lowerBound])
        }
        // 部分 Guard 源（如瓜子 AppgzGuard）把图片包装成
        // http://127.0.0.1:-1/proxy?do=dnsPic&url=<真实图片>&referer=<来源>。
        // -1 是 Android 侧动态代理占位符，macOS 不能直接请求；图片本身是普通
        // 外链，解包真实 URL 并带 Referer 直连即可。
        if let proxy = unwrapDNSPictureProxy(urlPart) {
            if headers["Referer"] == nil, let referer = proxy.referer {
                headers["Referer"] = referer
            }
            return (proxy.url, headers)
        }
        return (URL(string: urlPart), headers)
    }

    private static func unwrapDNSPictureProxy(_ raw: String) -> (url: URL, referer: String?)? {
        // 端口 -1 的地址解析不了，只看问号后面的参数。不能把它们直接赋给 percentEncodedQuery：
        // 里面有不合规的字符（# 汉字 空格）时，系统会终止整个程序
        guard let question = raw.firstIndex(of: "?"),
              let items = URLComponents(string: "http://proxy/" + raw[question...])?.queryItems,
              items.first(where: { $0.name == "do" })?.value == "dnsPic",
              let rawURL = items.first(where: { $0.name == "url" })?.value,
              let url = URL(string: rawURL) else { return nil }
        return (url, items.first(where: { $0.name.lowercased() == "referer" })?.value)
    }
}
