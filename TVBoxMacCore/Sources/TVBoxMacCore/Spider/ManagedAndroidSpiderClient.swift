import Foundation

public enum ManagedAndroidSpiderError: LocalizedError, Sendable {
    case runtimeUnavailable
    case bridge(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            return "Android Dex Runtime 不可用"
        case .bridge(let message):
            // 消息本身已是用户可见质量（friendlyBridgeError 包装或自解释中文），
            // 不再叠加 "Android Dex Bridge 错误:" 之类技术前缀；完整上下文在 PlayerLog
            return message
        case .invalidResponse(let message):
            return message
        }
    }
}

public actor ManagedAndroidSpiderClient: VodFetching {
    private let transport: any AndroidDexBridgeTransport
    private var globalSpiderURL: String?
    // 按完整定义记，不能只按 id：换一份配置后，同名的源可能完全是另一个站
    private var categoryIDs: [Site: [String: String]] = [:]
    private var categoryNames: [Site: [String]] = [:]
    // 模拟器断网时的自动重启，见 restartedAfterLosingInternet
    private var networkCheck: Task<Bool, Never>?
    private var lastNetworkCheckAt = Date.distantPast
    private var lastRuntimeRestartAt = Date.distantPast
    // Bridge 返回的播放地址指向安卓侧 loopback（guest:9978 的 FongMi 兼容代理）；
    // 宿主机通过 adb 端口转发（host 19978 → guest 9978）访问，需改写端口
    private let guestProxyPort: Int
    private let hostProxyPort: Int
    private let http: HTTPFetching
    private let defaults: UserDefaults
    // 正在使用的 jar：配置里的地址 → 交给 Bridge 的地址（见 jarAddress）
    private var jarsInUse: [String: String] {
        get { defaults.dictionary(forKey: "tvboxmac.jarsInUse") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "tvboxmac.jarsInUse") }
    }
    private var jarChecks: [String: Task<Void, Never>] = [:]

    public static let bilibiliUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    public init(transport: any AndroidDexBridgeTransport,
                guestProxyPort: Int = 9978, hostProxyPort: Int = 19978,
                http: HTTPFetching = HttpClient(), defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.transport = transport
        self.guestProxyPort = guestProxyPort
        self.hostProxyPort = hostProxyPort
        self.http = http
    }

    public func setGlobalSpiderURL(_ url: String?) {
        globalSpiderURL = url
    }

    public func prepare() async throws {
        try await transport.prepare()
    }

    public func categories(site: Site) async throws -> [String] {
        if let names = categoryNames[site] {
            return names
        }
        let data = try await call(operation: "categories", site: site)
        let response = try decodeCategoryResponse(from: data)
        categoryIDs[site] = response.ids
        categoryNames[site] = response.names
        return response.names
    }

    public func browse(site: Site, category: String?, page: Int) async throws -> VodPage {
                _ = try await categories(site: site)
                let displayCategory = category ?? ""
                let resolvedCategory = categoryIDs[site]?[displayCategory] ?? displayCategory
                do {
                    let result = try await browse(site: site, categoryValue: resolvedCategory, page: page, filter: false)
                    if result.list.isEmpty {
                        await resetSpider(site: site)
                        _ = try? await categories(site: site)
                        let retry = try await browse(site: site, categoryValue: resolvedCategory, page: page, filter: false)
                        return retry.list.isEmpty
                            ? try await browse(site: site, categoryValue: resolvedCategory, page: page, filter: true)
                            : retry
                    }
                    return result
                } catch let error as ManagedAndroidSpiderError
                                        where displayCategory != resolvedCategory
                                        && error.localizedDescription.localizedCaseInsensitiveContains("category invalid") {
                        // Some legacy spiders expose names instead of numeric type IDs.
                        return try await browse(site: site, categoryValue: displayCategory, page: page, filter: false)
                }
    }

                private func browse(site: Site, categoryValue: String, page: Int, filter: Bool) async throws -> VodPage {
                let data: Data
                do {
                    data = try await call(operation: "browse", site: site, arguments: [
                        "category": .string(categoryValue),
                        "page": .number(Double(page)),
                        "filter": .bool(filter)
                    ])
                } catch where Self.isNoResultError(error) {
                    // 空文本和空列表一样，交给上层重试
                    return VodPage(page: page, pagecount: page, limit: 0, total: 0, list: [])
                }
                return try decodeSpiderPage(from: data, page: page, operation: "browse")
        }

    public func search(site: Site, keyword: String, page: Int) async throws -> VodPage {
        // 不同 spider 实现的重载不一样：三参/两参 × quick 开关。
        // 依次尝试，返回第一个有结果的组合；都空则视为“没搜到”。
        let variants: [(twoArg: Bool, quick: Bool)] = page == 1
            ? [(false, false), (true, false), (false, true), (true, true)]
            : [(false, false)]
        var lastError: Error?
        for variant in variants {
            do {
                let data = try await call(operation: "search", site: site, arguments: [
                    "keyword": .string(keyword),
                    "page": .number(Double(page)),
                    "__searchTwoArg": .bool(variant.twoArg),
                    "__searchQuick": .bool(variant.quick)
                ])
                let result = try decodeSpiderPage(from: data, page: page, operation: "search")
                if !result.list.isEmpty { return result }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if let lastError, !Self.isNoResultError(lastError) { throw lastError }
        return VodPage(page: page, pagecount: page, limit: 0, total: 0, list: [])
    }

    private static func isNoResultError(_ error: Error) -> Bool {
        if case ManagedAndroidSpiderError.invalidResponse(let message) = error {
            // search 的空结果提示固定以「没有找到结果」开头；只有这类「没搜到」
            // 被吞成空页继续走其他重载，其余错误（格式错/缺数据/崩溃）照常抛出
            return message.contains("没有找到结果")
        }
        return false
    }

    /// 网络/DNS 失效类错误特征
    private static let networkFailureSignatures = [
        "UnknownHostException", "EAI_NODATA", "Unable to resolve host",
        "End of input at character 0", "Network is unreachable",
        "Connection refused", "connect timed out", "SocketTimeout"
    ]

    /// 源报错或没给内容，可能是源的问题，也可能是模拟器断网了。光看应答分不清：断网时多数源只返回空列表；
    /// 而源的服务器回空内容时，jar 报的错又和断网时一模一样。所以让模拟器自己上网试试（最多每分钟一次），
    /// 确实上不了网才重启（10 分钟内不重复）。
    /// - Returns: 断过网，已经重启好了，值得再问一次
    private func restartedAfterLosingInternet() async -> Bool {
        // 别的请求已经在查：一起等，不然自检和重启期间搜索的源全都白问了
        if let networkCheck { return await networkCheck.value }
        let now = Date()
        guard now.timeIntervalSince(lastNetworkCheckAt) > 60,
              now.timeIntervalSince(lastRuntimeRestartAt) > 600 else { return false }
        lastNetworkCheckAt = now
        // 单独的任务：这次请求中途被取消（换页面、搜索限时）也要查完
        let check = Task { await restartIfCutOff() }
        networkCheck = check
        defer { networkCheck = nil }
        return await check.value
    }

    private func restartIfCutOff() async -> Bool {
        guard await transport.isCutOff() else { return false }
        lastRuntimeRestartAt = Date()
        PlayerLog.append("♻️ 模拟器上不了网，自动重启 Android 运行时…")
        do {
            try await transport.restart()
            PlayerLog.append("♻️ Android 运行时已重启（DNS/网络恢复）")
            return true
        } catch {
            PlayerLog.append("♻️ Android 运行时重启失败: \(error.localizedDescription)")
            return false
        }
    }

    /// Bridge 错误原文常是 Java 异常栈或类缺失文本，直接展示给用户是噪声。
    /// 原始细节已由调用处记入 PlayerLog；UI 只看到可行动的中文结论。
    /// 判定顺序：类缺失 → 网络特征（含 Exception 字样但不是崩溃）→ 泛化 Java 异常 → 原样。
    private static func friendlyBridgeError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("classnotfoundexception") || lower.contains("class not found") {
            return "源的接口类缺失（jar 与站点配置不匹配），请换源或更新配置"
        }
        if networkFailureSignatures.contains(where: { raw.localizedCaseInsensitiveContains($0) }) {
            return "模拟器网络异常（DNS/连接失败），请稍后重试"
        }
        if raw.contains("Only csp_ Java") {
            return "这个源是 JS 脚本（如 drpy），本应用还不支持"
        }
        if raw.contains("Exception") || raw.contains("Error:") {
            return "源内部错误（spider 执行崩溃）：源可能已失效或存在 bug，请换源重试"
        }
        return raw
    }

    private func resetSpider(site: Site) async {
        _ = try? await call(operation: "destroy", site: site)
        categoryIDs[site] = nil
        categoryNames[site] = nil
    }

    public func detail(site: Site, vodId: String) async throws -> Vod {
        // vodId 保留原始形态：豆瓣类 Guard 源是复合字符串（"msearch:###名字###图片@headers"）
        do {
            let data = try await call(operation: "detail", site: site,
                                      arguments: ["vodId": .string(vodId)])
            return try decodeDetailVod(from: data, site: site)
        } catch {
            if let vod = await Self.bilibiliVod(id: vodId, http: http) { return vod }
            throw error
        }
    }

    /// detail 响应两种形态：直接 Vod，或 FongMi/CatVod 信封 {"list":[Vod,...]}。
    /// 实测：dex spider 的 detail 返回信封 {"list":[{vod_play_from, vod_play_url, ...}]}，
    /// 直接按 Vod 解码会得到全空字段 → 详情页「未知/空白/无链接」
    /// （实测日志：Bridge← detail OK {"list":[...]} 而 🎬 详情 未知 id=0）
    private func decodeDetailVod(from data: Data, site: Site) throws -> Vod {
        struct DetailEnvelope: Decodable { let list: [Vod]?; let msg: JSONValue? }
        // 信封优先判断——Vod 宽容解码的默认名是「未知」（非空），不能用名字判空
        if let env = try? decode(DetailEnvelope.self, from: data),
           let first = env.list?.first,
           first.vod_play_url != nil || first.vod_play_from != nil || first.vod_id != 0 {
            return first
        }
        // 没有内容，但源说明了原因（如「比赛尚未开始」）
        if let env = try? decode(DetailEnvelope.self, from: data), env.list?.isEmpty == true,
           let message = env.msg?.stringValue, !message.isEmpty {
            throw ManagedAndroidSpiderError.invalidResponse(message)
        }
        if let vod = try? decode(Vod.self, from: data) {
            return vod
        }
        let preview = String(data: data.prefix(400), encoding: .utf8) ?? "<binary>"
        throw ManagedAndroidSpiderError.invalidResponse(
            "detail 响应无法映射为 Vod（site=\(site.name)）：\(preview)")
    }

    public func resolvePlayUrl(site: Site, vod: Vod, episode: Episode) async throws -> String {
        try await resolvePlay(site: site, vod: vod, episode: episode).url
    }

    /// 解析播放地址 + 源内置字幕（subtitle 字段）。
    public func resolvePlay(site: Site, vod: Vod, episode: Episode) async throws -> PlayResolution {
        if episode.group == Self.bilibiliGroup {
            guard let mp4 = await Self.bilibiliMP4URL(episode: episode, http: http) else {
                throw ManagedAndroidSpiderError.invalidResponse("B 站没有给出可播放的地址（可能需要登录）")
            }
            return PlayResolution(url: mp4, headers: Self.bilibiliHeaders)
        }
        let data = try await call(operation: "play", site: site, arguments: [
            "vod": try jsonValue(vod),
            "episode": try jsonValue(episode)
        ])
        let response = try decode(BridgePlayResponse.self, from: data)
        var headers = response.requestHeaders
        guard var rawURL = response.bestURL else {
            let message = response.msg?.stringValue ?? ""
            throw ManagedAndroidSpiderError.invalidResponse(message.isEmpty ? "播放响应缺少 url" : message)
        }
        // B 站类 Spider 返回 DASH（url 是 [画质,地址,...] 数组 + application/dash+xml）。
        // AVPlayer 不支持 MPD、也不支持音视频分离的 DASH，这里改用 B 站 playurl
        // 接口取同集的 mp4（匿名最高 360P），否则这类源永远无法播放。
        if response.isDASH {
            if let mp4 = await Self.bilibiliMP4URL(episode: episode, http: http) {
                PlayerLog.append("▶ B站 DASH → mp4 回退: \(mp4.prefix(90))")
                rawURL = mp4
                headers.merge(Self.bilibiliHeaders) { _, required in required }
            } else if Self.looksLikeBilibiliDASH(episode: episode) {
                throw ManagedAndroidSpiderError.invalidResponse(
                    "该视频只提供 DASH 流（AVPlayer 不支持），且 B 站 mp4 回退失败（可能需要登录）")
            } else {
                throw ManagedAndroidSpiderError.invalidResponse(
                    "该线路只提供 DASH 流（AVPlayer 不支持 MPD），请换线路或换源")
            }
        }
        // Bridge 返回的地址指向安卓侧 loopback（guest:9978）；宿主机通过 adb 端口转发
        // （host 19978 → guest 9978）访问——改写为主机侧端口，否则连不上（实测 -1004）
        // parse=1 → jx 解析页（网页 URL，Dm84Guard 类源）——webview 解析出真流
        // （手机端 FongMi 的 parse 子系统做法；webview 加载页面 + JS 捕获真 m3u8）
        // 音乐源常标 parse=1，地址却已经是音频文件，直接播放
        if Self.isParseOne(response.parse), !WebViewParser.isMediaURL(rawURL) {
            PlayerLog.append("🌐 parse=1：jx 页面，走 webview 解析")
            if let page = URL(string: rawURL) {
                let real = try await WebViewParser.shared.resolve(page)
                return PlayResolution(url: real.absoluteString, subtitle: nil)
            }
        }
        // 代理形状（url 指向 bridge 的媒体会话 /proxy/media/<uuid>）：这是桥的
        // 设计路径——writeSessionMedia 直接调 spider 的 proxy()（绕过 play 后即关
        // 的租约）拉流。9979 的 spider 代理 URL 在 play 返回后租约已关（410），不能用
        var hostPlayURL = rawURL.replacingOccurrences(
            of: "127.0.0.1:\(guestProxyPort)",
            with: "127.0.0.1:\(hostProxyPort)")
        // FongMi 播放地址可能带 @标记后缀（url@线路名@集数序号）——剥掉，
        // 否则 CDN 看到畸形路径返回 403（手机端 TVBox 会剥）
        if let at = hostPlayURL.firstIndex(of: "@") {
            let candidate = String(hostPlayURL[..<at])
            let low = candidate.lowercased()
            if low.contains(".m3u8") || low.contains(".mp4") {
                PlayerLog.append("▶ 剥 @后缀: \(hostPlayURL.prefix(90)) → \(candidate.prefix(90))")
                hostPlayURL = candidate
            }
        }
        PlayerLog.append("▶ play URL 改写: \(rawURL.prefix(80)) → \(hostPlayURL.prefix(80))")
        // 源内置字幕：与播放地址同样把 guest 端口改写为宿主机端口
        var subtitleURL = response.bestSubtitle
        if let sub = subtitleURL {
            subtitleURL = sub.replacingOccurrences(
                of: "127.0.0.1:\(guestProxyPort)",
                with: "127.0.0.1:\(hostProxyPort)")
            PlayerLog.append("📝 源内置字幕: \(subtitleURL?.prefix(90) ?? "-")")
        }
        return PlayResolution(url: hostPlayURL, subtitle: subtitleURL, headers: headers,
                              original: Self.originalURL(inDanmaku: response.danmaku))
    }

    private static let bilibiliGroup = "B站直连"
    /// 视频服务器没有这个 Referer 会回 403，而且域名不固定（bilivideo、akamaized…），所以跟着地址一起给
    private static let bilibiliHeaders = ["User-Agent": bilibiliUserAgent, "Referer": "https://www.bilibili.com/"]

    /// B 站会拒绝没有登录 Cookie 的 jar（回一个网页，jar 随即崩溃），而公开接口不需要登录：
    /// 自己取标题和分集，播放走下面的 mp4 方式，所以分集地址沿用 "avid+cid" 格式。
    private static func bilibiliVod(id: String, http: HTTPFetching) async -> Vod? {
        guard let bvid = id.range(of: "BV[0-9A-Za-z]{10}", options: .regularExpression),
              let url = URL(string: "https://api.bilibili.com/x/web-interface/view?bvid=\(id[bvid])") else { return nil }
        struct Response: Decodable {
            struct Video: Decodable {
                struct Owner: Decodable { let name: String? }
                struct Page: Decodable { let cid: Int; let part: String? }
                let aid: Int, title: String, pic: String?, desc: String?, owner: Owner?, pages: [Page]
            }
            let data: Video?
        }
        // 自称浏览器却不带 Cookie 会被 412 拒绝
        guard let (data, _) = try? await http.get(url, headers: ["User-Agent": HTTPDefaults.defaultUA]),
              let video = try? JSONDecoder().decode(Response.self, from: data).data else { return nil }
        let episodes = video.pages.enumerated().map { index, page in
            // # 和 $ 是剧集列表的分隔符
            let title = (page.part ?? "").components(separatedBy: CharacterSet(charactersIn: "#$")).joined(separator: " ")
            return "\(title.isEmpty ? "第 \(index + 1) 集" : title)$\(video.aid)+\(page.cid)"
        }
        var vod = Vod(vod_id: 0, vod_name: video.title, vod_pic: video.pic, vod_director: video.owner?.name,
                      vod_content: video.desc, vod_play_from: bilibiliGroup, vod_play_url: episodes.joined(separator: "#"))
        vod.vodIdString = id
        PlayerLog.append("▶ B站详情改用公开接口：\(video.pages.count) 集")
        return vod
    }

    /// B 站剧集 url 形如 "avid+cid+…"；非 B 站 DASH 没有 mp4 回退可试。
    private static func looksLikeBilibiliDASH(episode: Episode) -> Bool {
        let parts = episode.url.components(separatedBy: "+")
        return parts.count >= 2 && Int(parts[0]) != nil && Int(parts[1]) != nil
    }

    /// 用 B 站 playurl 接口把 DASH 集转换为可直连的 mp4。
    /// episode.url 形如 "484442726+1080050195+32:16+清晰 480P:流畅 360P"
    private static func bilibiliMP4URL(episode: Episode, http: HTTPFetching) async -> String? {
        let parts = episode.url.components(separatedBy: "+")
        guard parts.count >= 2, Int(parts[0]) != nil, Int(parts[1]) != nil else { return nil }
        // 设置里填了 SESSDATA 才尝试 1080P（qn=80）；匿名只能 360P
        let sessdata = (UserDefaults.standard.string(forKey: "tvboxmac.bilibiliSESSDATA") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var headers = bilibiliHeaders
        if !sessdata.isEmpty { headers["Cookie"] = "SESSDATA=\(sessdata)" }

        struct Resp: Decodable {
            struct Payload: Decodable {
                struct Durl: Decodable { let url: String }
                let durl: [Durl]?
            }
            let data: Payload?
        }

        for qn in (sessdata.isEmpty ? [64] : [80, 64]) {
            let endpoint = "https://api.bilibili.com/x/player/playurl?avid=\(parts[0])&cid=\(parts[1])&qn=\(qn)&fnval=1&fourk=0"
            guard let url = URL(string: endpoint) else { continue }
            do {
                let (data, _) = try await http.get(url, headers: headers)
                if let parsed = try? JSONDecoder().decode(Resp.self, from: data),
                   let mp4 = parsed.data?.durl?.first?.url, !mp4.isEmpty {
                    PlayerLog.append("B站 mp4 回退：qn=\(qn)\(sessdata.isEmpty ? "（匿名）" : "（已带 Cookie）")")
                    return mp4
                }
            } catch {
                PlayerLog.append("B站 mp4 回退请求失败(qn=\(qn)): \(error.localizedDescription)")
            }
        }
        return nil
    }

    /// 源处理前的原站播放列表地址。弹幕地址里带着它，逐层剥掉模拟器内的代理：
    /// "http://127.0.0.1:9979/proxy?do=danmu&act=&url=<原地址，或 http://127.0.0.1:9979/proxy?do=m3u8&url=<原地址>>"
    private static func originalURL(inDanmaku danmaku: String?) -> URL? {
        var address = danmaku.flatMap { URLComponents(string: $0) }
        while let proxy = address, proxy.host == "127.0.0.1" {
            address = proxy.queryItems?.first { $0.name == "url" }?.value.flatMap { URLComponents(string: $0) }
        }
        guard let scheme = address?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        return address?.url
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private func callDecoded<Response: Decodable>(
        operation: String,
        site: Site,
        arguments: [String: JSONValue]
    ) async throws -> Response {
        try decode(Response.self, from: try await call(operation: operation, site: site,
                                                        arguments: arguments))
    }

    /// 交给 Bridge 的 jar 地址。
    ///
    /// 配置把 jar 写成「地址;md5;校验值」，作者更新 jar 时往往只换校验值；Bridge 却按地址缓存，不会重新下载。
    /// 所以把校验值接在 # 后面（不会发给服务器）：校验值一变就是另一个缓存文件，旧文件还留着。
    /// 新版本核对无误才换过去；校验值写错、CDN 还没更新或服务器下线时继续用手头的，下次启动再试。
    private func jarAddress(for jar: String) async -> String {
        let parts = jar.components(separatedBy: ";md5;")
        let url = parts[0], inUse = jarsInUse[url]
        let md5 = parts.dropFirst().joined().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard md5.count == 32, md5.allSatisfy(\.isHexDigit) else { return inUse ?? url }
        let wanted = "\(url)#\(md5)"
        if let inUse, inUse.hasPrefix(wanted) { return inUse }   // 重新下载过的后面还有别的字样
        let check = jarChecks[wanted] ?? Task { await switchJar(url, to: wanted, md5: md5) }
        jarChecks[wanted] = check
        // 只在第一次用这个 jar 时等结果；否则先用手头的，不耽误用户
        if inUse == nil { await check.value }
        return jarsInUse[url] ?? url
    }

    /// 让 Bridge 下载、核对并装载新版本，成功才换过去。
    /// 请求里的类名并不存在：Bridge 会先备好 jar，找不到类只当作空源，不会访问任何站点。
    private func switchJar(_ url: String, to address: String, md5: String) async {
        let probe = Site(name: "jar", api: "csp_TVBoxMacJarCheck", type: 3, jar: "\(address);md5;\(md5)")
        var failure: String?
        do {
            let response = try await transport.send(AndroidDexBridgeRequest(operation: "init", site: probe))
            if !response.ok { failure = response.error ?? "未知错误" }
        } catch {
            failure = error.localizedDescription
        }
        if let failure {
            PlayerLog.append("📦 配置里的 jar 版本用不了，继续用手头的: \(failure.prefix(200))")
            if jarsInUse[url] == nil { jarsInUse[url] = url }
            return
        }
        jarsInUse[url] = address
        categoryIDs.removeAll()   // 新 jar 的分类 id 可能不同
        categoryNames.removeAll()
        PlayerLog.append("📦 jar 已换成配置里的版本（校验值 \(md5.prefix(8))…）")
    }

    /// 模拟器里的 jar 成了打不开的空文件（下载后没来得及写进磁盘，模拟器就停了），Bridge 自己不会重新下载，
    /// 这份配置的源会一直全部失败。换一个地址就是另一个缓存文件，会重新下载。
    /// - Returns: 是这种错误，值得再试一次
    private func replaceEmptyJar(_ address: String?, failure: String) -> Bool {
        guard let address, failure.contains(".jar: open failed: EACCES") else { return false }
        let parts = address.components(separatedBy: "#"), url = parts[0]
        if (jarsInUse[url] ?? url) == address {   // 几个源会同时失败，换过一次就够了
            let md5 = parts.count > 1 ? String(parts[1].prefix(32)) : ""
            let mark = md5.count == 32 && md5.allSatisfy(\.isHexDigit) ? md5 + "-" : ""
            jarsInUse[url] = "\(url)#\(mark)\(Int(Date().timeIntervalSince1970))"
            PlayerLog.append("📦 模拟器里的 jar 是空文件，重新下载")
        }
        return true
    }

    private func call(
        operation: String,
        site: Site,
        arguments: [String: JSONValue] = [:]
    ) async throws -> Data {
        do {
            let data = try await ask(operation: operation, site: site, arguments: arguments)
            let isEmpty = data.range(of: Data(#""list":[]"#.utf8)) != nil
            guard isEmpty, await restartedAfterLosingInternet() else { return data }
        } catch {
            // 被取消的也算：断网时有的请求一直没有应答，等到搜索限时才被取消
            guard await restartedAfterLosingInternet() else { throw error }
        }
        return try await ask(operation: operation, site: site, arguments: arguments)
    }

    private func ask(
        operation: String,
        site: Site,
        arguments: [String: JSONValue],
        canReplaceJar: Bool = true
    ) async throws -> Data {
        var resolvedSite = site
        if resolvedSite.jar == nil || resolvedSite.jar?.isEmpty == true {
            // site.spider 是 TVBox 配置允许的站点级实现，优先于配置级全局 jar。
            // 某些配置把多个 Guard 类放在不同 jar 中，不能统一回退到第一份配置的 jar。
            resolvedSite.jar = resolvedSite.spider ?? globalSpiderURL
        }
        if let jar = resolvedSite.jar { resolvedSite.jar = await jarAddress(for: jar) }
        // 诊断日志：Bridge 请求（含 ext 预览——ext 是 Guard 源最常见的失败原因）
        let extPreview: String
        if case .string(let s)? = resolvedSite.ext { extPreview = String(s.prefix(120)) }
        else if case .object(let d)? = resolvedSite.ext {
            // d 是 [String: JSONValue]（原始枚举）——直接给 NSJSONSerialization 会抛
            // ObjC 异常（_writeJSONValue，Swift try? 接不住 → 启动即崩，实测）。
            // 必须先转成 JSON 安全类型（.asAny）再序列化
            let safe = d.mapValues { $0.asAny }
            let json = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            extPreview = String(json.prefix(120))
        } else { extPreview = "-" }
        PlayerLog.append("Bridge→ \(operation) site=\(site.name) api=\(site.api) jar=\((resolvedSite.jar ?? "-").prefix(90)) ext=\(extPreview)")
        let request = AndroidDexBridgeRequest(operation: operation, site: resolvedSite, arguments: arguments)
        let response: AndroidDexBridgeResponse
        do {
            response = try await transport.send(request)
        } catch {
            if Self.isCancellation(error) {
                // 切换站点/分类时 SwiftUI 会取消旧任务，这是正常导航行为，
                // 不要包装成 Bridge 失败，否则页面会弹错误提示。
                PlayerLog.append("Bridge← \(operation) 已取消（页面切换或请求替换）")
                throw CancellationError()
            }
            PlayerLog.append("Bridge← \(operation) 传输失败: \(error.localizedDescription)")
            if canReplaceJar, replaceEmptyJar(resolvedSite.jar, failure: error.localizedDescription) {
                return try await ask(operation: operation, site: site, arguments: arguments, canReplaceJar: false)
            }
            throw ManagedAndroidSpiderError.bridge(Self.friendlyBridgeError(error.localizedDescription))
        }
        guard response.ok else {
            let message = response.error ?? "未知错误"
            PlayerLog.append("Bridge← \(operation) ok=false error=\(message)")
            throw ManagedAndroidSpiderError.bridge(Self.friendlyBridgeError(message))
        }
        guard let value = response.data else {
            PlayerLog.append("Bridge← \(operation) 缺少 data")
            throw ManagedAndroidSpiderError.invalidResponse("缺少可解码 data（operation=\(operation), site=\(site.name)）")
        }
        // 归一化 + 记录响应预览（raw dex spider 返回的字段名可能是任意形状）
        var current = value
        let jarDescription = site.jar ?? globalSpiderURL ?? ""
        for _ in 0..<3 {
            if case .string(let text) = current,
               text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // 空串 = spider 正常返回但没有数据。注意：jar 真缺类时 Bridge 返回
                // ok=false "class not found"（走上面 guard 的错误分支）；ok=true + 空数据
                // 说明类找到并执行了、但源没给数据——原因是源失效/站点接口与当前配置
                // 不匹配/缺 ext，不是 jar 的问题，别误导用户去查 jar（HANDOFF 已知问题 #1：
                // 糯米/玩偶哥哥/厂长等源都属于这类）
                // search/browse 的空结果只是"没搜到/没数据"，不该提示源不可用；
                // categories/detail 空了才是源接口失效的信号
                let hint: String
                if operation == "search" || operation == "browse" {
                    hint = "没有找到结果（无匹配或源已失效）"
                } else if operation == "play" {
                    hint = "播放接口没有返回地址（可能是该歌曲/线路失效，或当前 Spider 版本与源不兼容）"
                } else if site.api.lowercased().hasPrefix("csp_") {
                    hint = "源「\(site.name)」不可用（源可能已失效、站点接口与当前配置不匹配或缺少 ext 配置）。请换源或更新配置后重试"
                } else {
                    hint = "源返回了空数据（可能已失效）"
                }
                PlayerLog.append("Bridge← \(operation) 空数据 jar=\(jarDescription.prefix(90)) ext=\(extPreview)")
                // 只抛用户可读的 hint；operation/api/jar 等调试细节上面已进 PlayerLog，
                // 不再拼进错误消息（搜索回退靠「没有找到结果」识别空结果，见 isNoResultError）
                throw ManagedAndroidSpiderError.invalidResponse(hint)
            }
            if case .string(let text) = current,
               let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) {
                PlayerLog.append("Bridge← \(operation) 字符串响应(\(text.count)B) 前 400: \(String(text.prefix(400)))")
                current = Self.jsonValue(from: object)
                continue
            }
            break
        }
        guard JSONSerialization.isValidJSONObject(current.asAny) else {
            PlayerLog.append("Bridge← \(operation) 非 JSON: \(String(describing: current).prefix(400))")
            throw ManagedAndroidSpiderError.invalidResponse(
                "data 不是 JSON 容器（operation=\(operation), site=\(site.name), api=\(site.api), jar=\(jarDescription), value=\(String(describing: current).prefix(400))）"
            )
        }
        let out = try JSONSerialization.data(withJSONObject: current.asAny)
        PlayerLog.append("Bridge← \(operation) OK(\(out.count)B) 前 300: \(String(data: out.prefix(300), encoding: .utf8) ?? "")")
        return out
    }
    /// parse 标志：实测有数字 1 和字符串 "1" 两种形态
    private static func isParseOne(_ v: JSONValue?) -> Bool {
        switch v {
        case .number(let n): return n == 1
        case .string(let s): return s == "1"
        default: return false
        }
    }

    private func decode<Response: Decodable>(_ type: Response.Type, from data: Data) throws -> Response {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let preview = String(data: data.prefix(800), encoding: .utf8) ?? "<binary>"
            throw ManagedAndroidSpiderError.invalidResponse(
                "JSON 解码失败（operation=\(type), bytes=\(data.count)）：\(error.localizedDescription)；响应前缀=\(preview)"
            )
        }
    }

    private func decodeSpiderPage(from data: Data, page requestedPage: Int, operation: String) throws -> VodPage {
        do {
            // Guard Spider（糯米等）常把 page/pagecount/total 编成字符串，
            // 而 CatVod 则常用数字。先解成 JSONValue，再逐项宽容转换，避免
            // page="1" 令整个 VodPage/合成 envelope 解码失败。
            let value = try JSONDecoder().decode(JSONValue.self, from: data)
            guard case .object(let root) = value else {
                throw ManagedAndroidSpiderError.invalidResponse("响应根节点不是 JSON 对象")
            }
            let rawList = LenientJSON.valueArray(root["list"])
            let list = try rawList.map { item -> Vod in
                let itemData = try JSONEncoder().encode(item)
                return try JSONDecoder().decode(Vod.self, from: itemData)
            }
            let resolvedPage = LenientJSON.int(root["page"]) ?? requestedPage
            let pageCount = LenientJSON.int(root["pagecount"])
                ?? (list.isEmpty ? resolvedPage : resolvedPage + 1)
            return VodPage(
                page: resolvedPage,
                pagecount: pageCount,
                limit: LenientJSON.int(root["limit"]) ?? 20,
                total: LenientJSON.int(root["total"]) ?? list.count,
                list: list
            )
        } catch {
            let preview = String(data: data.prefix(800), encoding: .utf8) ?? "<binary>"
            throw ManagedAndroidSpiderError.invalidResponse(
                "Spider \(operation) 响应无法映射为列表（bytes=\(data.count)）：\(error.localizedDescription)；响应前缀=\(preview)"
            )
        }
    }

    private func jsonValue<Value: Encodable>(_ value: Value) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
        } catch {
            throw ManagedAndroidSpiderError.invalidResponse("请求参数编码失败")
        }
    }

    private static func jsonValue(from value: Any) -> JSONValue {
        if value is NSNull { return .null }
        if let value = value as? String { return .string(value) }
        if let value = value as? NSNumber {
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return .bool(value.boolValue) }
            return .number(value.doubleValue)
        }
        if let value = value as? [Any] { return .array(value.map(jsonValue(from:))) }
        if let value = value as? [String: Any] {
            return .object(value.mapValues(jsonValue(from:)))
        }
        return .null
    }

    private func decodeCategoryResponse(from data: Data) throws -> CategoryResponse {
            let object = try JSONSerialization.jsonObject(with: data)
            if let root = object as? [String: Any],
               let categories = root["categories"] as? [String] {
                return CategoryResponse(categories.map { ($0, $0) })
            }
            let root = object as? [String: Any] ?? [:]
            let rawClasses = (root["class"] as? [[String: Any]])
                ?? (root["classes"] as? [[String: Any]])
                ?? []
            let pairs = rawClasses.compactMap { item -> (String, String)? in
                let name = (item["type_name"] as? String) ?? (item["name"] as? String)
                let id: String?
                if let value = item["type_id"] as? NSNumber { id = value.stringValue }
                else { id = item["type_id"] as? String }
                guard let name, !name.isEmpty, let id, !id.isEmpty else { return nil }
                return (name, id)
            }
            guard !pairs.isEmpty else {
                // class 键在但数组为空 = spider 跑通、源站没给数据（实测 dm84 宕机返回 {"class":[],"list":[]}）
                if rawClasses.isEmpty && (root["class"] != nil || root["classes"] != nil) {
                    throw ManagedAndroidSpiderError.invalidResponse(
                        "源站当前无响应或已失效（spider 返回空分类），请稍后重试或换源")
                }
                throw ManagedAndroidSpiderError.invalidResponse("分类响应缺少 class/type_id/type_name")
            }
        return CategoryResponse(pairs)
    }
}

private struct CategoryResponse {
    private(set) var names: [String] = []
    private(set) var ids: [String: String] = [:]

    /// (分类名, type_id)。界面按名字区分分类，源返回重名时只保留第一个
    init(_ pairs: [(String, String)]) {
        for (name, id) in pairs where ids[name] == nil {
            names.append(name)
            ids[name] = id
        }
    }
}

private struct BridgePlayResponse: Decodable {
    let url: JSONValue?
    // 没有地址时源给的说明
    let msg: JSONValue?
    let format: String?
    // 弹幕地址（9979 /proxy?do=danmu&url=...），里面带着原站播放列表地址
    let danmaku: String?
    // parse=1 → 返回的是 jx 解析页（网页 URL），需要 webview 解析真流
    let parse: JSONValue?
    // 源内置字幕（CatVod/FongMi playerContent 的 subtitle 字段），常见 srt/vtt
    let subtitle: JSONValue?
    // 播放公网直链必须带的请求头（经 Bridge 代理的地址没有这个字段，头由会话保管）
    let header: JSONValue?

    /// header 实测是 JSON 字符串，TVBox 约定里也可以直接是对象
    var requestHeaders: [String: String] {
        if case .object(let fields)? = header { return fields.compactMapValues(\.stringValue) }
        return HeaderParser.parse(header?.stringValue)
    }

    /// 兼容两种形态：普通字符串 url，或 [画质名, 地址, 画质名, 地址...] 数组
    var bestURL: String? {
        switch url {
        case .string(let value):
            return value.isEmpty ? nil : value
        case .array(let items):
            return items.compactMap(\.stringValue)
                .first { $0.lowercased().hasPrefix("http") }
        default:
            return nil
        }
    }

    var bestSubtitle: String? {
        switch subtitle {
        case .string(let value):
            return value.isEmpty ? nil : value
        case .array(let items):
            return items.compactMap(\.stringValue)
                .first { $0.lowercased().hasPrefix("http") }
        default:
            return nil
        }
    }

    var isDASH: Bool {
        (format ?? "").lowercased().contains("dash")
    }
}
