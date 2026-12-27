// SpiderClient.swift — 把 VodFetching 调用翻译成 spider JS 入口调用
import Foundation

/// 针对 type==0（spider）站点的取数实现；与 CatVodClient 平级，
/// 组合层（TVBoxClient）将来按 site.type 分发。
public actor SpiderClient {
    private let cacheDir: URL?
    private let http: HTTPFetching
    public var parses: [ParseRule] = []
    public var globalHeader: [String: String] = [:]
    public var globalSpiderURL: String?          // 配置级 spider 地址（jar/js）

    public init(cacheDir: URL? = nil, http: HTTPFetching = HttpClient()) {
        self.cacheDir = cacheDir
        self.http = http
    }

    public func setParses(_ p: [ParseRule]) { parses = p }

    public func setGlobalHeader(_ h: [String: String]) { globalHeader = h }

    public func setGlobalSpiderURL(_ u: String?) { globalSpiderURL = u }

    /// 每个脚本地址一个独立运行时：脚本都往全局作用域写同名入口（search_video 等），
    /// 共用一个 JSContext 时，全站搜索并发会把 A 站的请求跑到 B 站的脚本上
    private var runtimes: [String: SpiderRuntime] = [:]

    /// spider 实现地址候选：site.spider → site.jar → site.api（老约定 js 文件）→ 配置级 spider。
    /// 多配置共存时 globalSpiderURL 是第一份配置的 jar，必须排在 site.api 之后，
    /// 否则其他配置的 js 站点（api 即 js URL）会先被别人的 jar 盖掉。
    /// 剥 ";md5;hash" 校验后缀；csp_ 类名不是地址，会被过滤。
    private func spiderURLs(for site: Site) -> [String] {
        let candidates = [site.spider, site.jar, site.api, globalSpiderURL].compactMap { $0 }
        var out: [String] = []
        for raw in candidates {
            let u = raw.split(separator: ";").first.map(String.init) ?? raw
            if u.lowercased().hasPrefix("http") && !out.contains(u) { out.append(u) }
        }
        return out
    }

    /// 取该站点的运行时；首次使用时下载并加载 spider 实现，之后复用
    private func ensureLoaded(_ site: Site) async throws -> SpiderRuntime {
        let candidates = spiderURLs(for: site)
        guard !candidates.isEmpty else {
            throw SpiderError.jsLoadFailed(
                "此源是 Spider 型站点（api=\(site.api)），配置里没有可下载的 spider 实现（jar/js 地址）")
        }
        var lastError: Error = SpiderError.jsLoadFailed("找不到 spider 实现: \(candidates.joined(separator: ", "))")
        for u in candidates {
            if let loaded = runtimes[u] { return loaded }
            do {
                let source = try await fetchSpiderSource(u, site: site)
                let runtime = SpiderRuntime(cacheDir: cacheDir)
                try await runtime.load(source)
                runtimes[u] = runtime
                return runtime
            } catch let e as SpiderError {
                // jar 型（无法运行）→ 试下一个候选；全部候选都是 jar 时抛 jar 错误（说人话）
                if case .unsupportedJar = e { lastError = e; continue }
                throw e
            }
        }
        throw lastError
    }

    /// 下载并分类 spider 内容：JS 文本可加载；zip/dex jar 是安卓实现，macOS 无法运行
    private func fetchSpiderSource(_ u: String, site: Site) async throws -> String {
        guard let url = URL(string: IDNA.urlString(u)) else {
            throw SpiderError.jsLoadFailed("spider 地址无效: \(u)")
        }
        let (data, _) = try await http.get(url, headers: ["User-Agent": site.ua ?? HTTPDefaults.defaultUA])
        if let s = String(data: data, encoding: .utf8), s.contains("function") || s.contains("=>") {
            return s
        }
        if Self.looksLikeJar(data) {
            throw SpiderError.unsupportedJar(site.api.isEmpty ? u : site.api)
        }
        throw SpiderError.jsLoadFailed("spider 内容不是 JS: \(u)")
    }

    /// zip（PK）或 dex（"dex\n"）魔数 → 安卓 jar
    static func looksLikeJar(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(4))
        if b.count >= 2 && b[0] == 0x50 && b[1] == 0x4B { return true }
        if b.elementsEqual(Array("dex\n".utf8)) { return true }
        return false
    }

    // MARK: - VodFetching
    public func categories(site: Site) async throws -> [String] {
        // spider 站的分类来自 home_video 或配置；这里先回配置
        site.categories ?? [""]
    }

    public func browse(site: Site, category: String?, page: Int) async throws -> VodPage {
        let runtime = try await ensureLoaded(site)
        let types = category ?? ""
        let jsonStr = try await runtime.home(types: types, filters: nil, page: page)
        struct R: Decodable { let list: [Vod]; let page: Int?; let pagecount: Int?; let total: Int? }
        guard let r = try? JSONDecoder().decode(R.self, from: Data(jsonStr.utf8)) else {
            throw SpiderError.jsException("home_video 返回非法 JSON")
        }
        return VodPage(page: r.page ?? page, pagecount: r.pagecount ?? 0,
                       limit: 20, total: r.total ?? r.list.count, list: r.list)
    }

    public func search(site: Site, keyword: String, page: Int) async throws -> VodPage {
        let runtime = try await ensureLoaded(site)
        let jsonStr = try await runtime.search(key: keyword, page: page)
        struct R: Decodable { let list: [Vod] }
        guard let r = try? JSONDecoder().decode(R.self, from: Data(jsonStr.utf8)) else {
            throw SpiderError.jsException("search_video 返回非法 JSON")
        }
        return VodPage(page: page, pagecount: 1, limit: 20, total: r.list.count, list: r.list)
    }

    public func detail(site: Site, vodId: String) async throws -> Vod {
        let runtime = try await ensureLoaded(site)
        let jsonStr = try await runtime.detail(id: "\(vodId)")
        struct R: Decodable { let list: [Vod] }
        guard let r = try? JSONDecoder().decode(R.self, from: Data(jsonStr.utf8)),
              let vod = r.list.first else {
            throw SpiderError.jsException("detail_video 未找到")
        }
        return vod
    }

    public func resolvePlayUrl(site: Site, vod: Vod, episode: Episode) async throws -> String {
        let runtime = try await ensureLoaded(site)
        // play_video 的 id 是该集在 vod_play_url 里的原文（TVBox 约定，与 Bridge 的 play 一致）
        let jsonStr = try await runtime.play(id: episode.url)
        struct R: Decodable { let url: String?; let parse: Int?; let header: String? }
        guard let r = try? JSONDecoder().decode(R.self, from: Data(jsonStr.utf8)),
              let u = r.url, !u.isEmpty else {
            throw SpiderError.jsException("play_video 未返回 url")
        }
        return u
    }
}
