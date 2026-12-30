// RemoteImage.swift — 带请求头的图片加载
// 豆瓣类 Guard 源的海报需要 Referer 头（防防盗链），AsyncImage 不支持头；
// FongMi 约定：图片 URL 的 @flags 携带头（...jpg@Referer=...@User-Agent=...）
import SwiftUI
import AppKit
import TVBoxMacCore

struct RemoteImage: View {
    let rawPic: String?          // 原始 vod_pic（含 @flags，从中解析请求头）
    var cornerRadius: CGFloat = 8

    @State private var image: NSImage?
    @State private var finished: Bool = false
    @State private var loading: String?   // 正在取的图；图换了以后，旧的晚到也不能用

    // 进程级缓存：同一海报跨页面/跨站点不重复下载
    private static let cache = NSCache<NSString, NSImage>()

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        if finished {
                            Image(systemName: "film").foregroundStyle(.tertiary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
            }
        }
        .onAppear {
            if image == nil, !finished { load(rawPic) }
        }
        // 详情、历史的图片地址常常晚一步才到，换台时台标也会变。新图到之前先留着旧的，免得闪一下
        .onChange(of: rawPic) { load($0) }
    }

    private func load(_ rawPic: String?) {
        loading = rawPic
        finished = false
        guard let raw = rawPic, !raw.isEmpty else {
            image = nil
            finished = true   // 没有图片：显示占位图标，不要一直转圈
            return
        }
        if let cached = Self.cache.object(forKey: raw as NSString) {
            image = cached
            finished = true
            return
        }
        let (url, headers) = PictureAddress.parse(raw)
        guard let url else {
            image = nil
            finished = true
            return
        }
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let img = data.flatMap(NSImage.init(data:))
            DispatchQueue.main.async {
                if let img { Self.cache.setObject(img, forKey: raw as NSString) }
                guard loading == raw else { return }
                finished = true
                image = img
            }
        }.resume()
    }
}
