// BridgePlaylist.swift — 让 AVPlayer 能播 Bridge 代理的 HLS
//
// jar 源的播放列表常由 spider 自己的代理生成，分片写成模拟器内部的 http://127.0.0.1:9979/proxy?…。
// 宿主机连不上这个端口（-1004）；就算转发出来，play 返回后它也一律回 410。
// Bridge 在会话端口上另有 /proxy?mediaSessionID=<id>&…，宿主机可达，会话有效期内一直可用。
// 所以播放列表由 App 代取，改写地址后再交给 AVPlayer；分片仍由 AVPlayer 直接向 Bridge 请求。
import Foundation

enum BridgePlaylist {
    /// AVPlayer 只会把自定义 scheme 的地址交给 resource loader
    static let scheme = "tvboxbridge"

    /// Bridge 媒体会话（…/proxy/media/<id>）。本机其他代理的地址 AVPlayer 能直接播，不归这里管
    static func isMediaSession(_ url: URL) -> Bool {
        StreamPreflight.isBridgeProxy(url) && url.path.hasPrefix("/proxy/media/")
    }

    /// - Parameter mediaURL: 该列表的地址：媒体会话 …/proxy/media/<id>，或由本函数改写出的子列表
    static func rewrite(_ playlist: String, mediaURL: URL) -> String {
        guard let host = mediaURL.host, let port = mediaURL.port,
              let session = sessionID(of: mediaURL) else { return playlist }
        // 主列表里的条目还是播放列表，要再经 loader 改写一次；媒体列表里的是分片/密钥，直接走 http
        let target = playlist.contains("#EXT-X-STREAM-INF") ? scheme : "http"
        // 只认行首和 URI=" 后面的地址：参数里嵌套的内部地址是给模拟器里的 spider 用的
        return playlist.replacingOccurrences(
            of: #"(?m)(^|URI=")http://(?:127\.0\.0\.1|localhost):\d+/proxy\?"#,
            with: "$1\(target)://\(host):\(port)/proxy?mediaSessionID=\(session)&",
            options: .regularExpression)
    }

    private static func sessionID(of url: URL) -> String? {
        if url.path.hasPrefix("/proxy/media/") { return url.lastPathComponent }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "mediaSessionID" }?.value
    }
}

#if canImport(AVFoundation)
import AVFoundation

/// 代 AVPlayer 加载 Bridge 的播放列表。AVURLAsset 只弱引用 delegate，调用方要持有本对象。
/// 可变状态（cache）只在 queue 上访问。
final class BridgePlaylistLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let http = HttpClient()
    private let queue = DispatchQueue(label: "tvboxmac.bridge-playlist")
    /// AVPlayer 起播会连着要几次列表，而 spider 每生成一次要几秒：内容不再变化的只取一次
    private var cache: [URL: Data] = [:]

    func asset(for mediaURL: URL, options: [String: Any]) -> AVURLAsset {
        let asset = AVURLAsset(url: Self.url(mediaURL, scheme: BridgePlaylist.scheme), options: options)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = request.request.url, url.scheme == BridgePlaylist.scheme else { return false }
        if let playlist = cache[url] {
            Self.finish(request, with: playlist)
            return true
        }
        let mediaURL = Self.url(url, scheme: "http")
        Task {
            do {
                let (data, _) = try await http.get(mediaURL)
                let text = BridgePlaylist.rewrite(String(decoding: data, as: UTF8.self), mediaURL: mediaURL)
                let playlist = Data(text.utf8)
                queue.async {
                    // 直播的媒体列表会不断更新，每次都要重新取
                    if text.contains("#EXT-X-ENDLIST") || text.contains("#EXT-X-STREAM-INF") {
                        self.cache[url] = playlist
                    }
                    Self.finish(request, with: playlist)
                }
            } catch {
                PlayerLog.append("❌ Bridge 播放列表加载失败: \(error.localizedDescription)")
                queue.async { request.finishLoading(with: error) }
            }
        }
        return true
    }

    private static func finish(_ request: AVAssetResourceLoadingRequest, with playlist: Data) {
        request.dataRequest?.respond(with: playlist)
        request.finishLoading()
    }

    private static func url(_ url: URL, scheme: String) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = scheme
        return components?.url ?? url
    }
}
#endif
