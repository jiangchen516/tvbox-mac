// SearchAllView.swift — 全站搜索
// 在所有启用站点里搜索资源：流式渐进（每站完成立即出结果）、限制并发
// （桥要过模拟器且 spider 实例共享）、每站超时、可取消
import SwiftUI
import TVBoxMacCore

/// 一个站点的搜索结果组
struct SiteSearchGroup: Identifiable {
    let site: Site
    let vods: [Vod]
    var id: String { site.id }
}

/// 单站搜索结果：failure 非 nil 表示该源不可用/超时（结果未计入，进汇总提示）
struct SiteSearchOutcome {
    let site: Site
    let vods: [Vod]
    let failure: String?
}

/// 全站搜索中失败/超时的一个源
struct SiteSearchFailure: Identifiable {
    let site: Site
    let reason: String
    var id: String { site.id }
}

/// 不可用/超时源汇总：避免用户把「部分源没返回」误当成「这片真的没有资源」
struct SiteFailureSummary: View {
    let failures: [SiteSearchFailure]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("\(failures.count) 个源不可用或超时，其结果未计入", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
            ForEach(failures.prefix(5)) { f in
                Text("· \(f.site.name)：\(f.reason)")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if failures.count > 5 {
                Text("· 其余 \(failures.count - 5) 个源（悬停查看全部）")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .help(failures.map { "\($0.site.name)：\($0.reason)" }.joined(separator: "\n"))
    }
}

struct SearchAllView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var playerSession: PlayerSession

    @State private var groups: [SiteSearchGroup] = []
    @State private var failures: [SiteSearchFailure] = []
    @State private var searchedCount: Int = 0
    @State private var totalCount: Int = 0
    @State private var running: Bool = false
    @State private var searchTask: Task<Void, Never>?
    // 点击的条目（site+vod 绑定在一起，sheet 用 item: 呈现）
    private struct SearchHit: Identifiable {
        let site: Site
        let vod: Vod
        var id: String { site.id + "#" + vod.id }
    }
    @State private var hit: SearchHit?

    private let perSiteTimeout: TimeInterval = 12
    private let maxConcurrent = 6

    private var foundCount: Int { groups.reduce(0) { $0 + $1.vods.count } }

    var body: some View {
        VStack(spacing: 0) {
            if running {
                ProgressView(value: Double(searchedCount), total: Double(max(totalCount, 1))) {
                    Text("已搜索 \(searchedCount)/\(totalCount) 站 · 找到 \(foundCount) 条")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.top, 8)
            }
            results
        }
        .navigationTitle("全站搜索：\(appState.allSearchKeyword)")
        .task(id: appState.allSearchKeyword) {
            // 侧栏搜索框回车后关键词变化 → 重新扫全部站点
            startSearch()
        }
        .onDisappear { searchTask?.cancel() }
        .sheet(item: $hit) { h in
            DetailView(site: h.site, vod: h.vod)
        }
    }

    private var results: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(groups) { group in
                    Text("\(group.site.name) · \(group.vods.count) 条")
                        .font(.headline).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 150), spacing: 16)], spacing: 20) {
                        ForEach(group.vods) { vod in
                            Button {
                                hit = SearchHit(site: group.site, vod: vod)
                            } label: {
                                VodCard(vod: vod)
                                    .contentShape(Rectangle())   // 整卡区域可点
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                if !failures.isEmpty {
                    SiteFailureSummary(failures: failures)
                }
                if !running, groups.isEmpty, failures.isEmpty, !appState.allSearchKeyword.isEmpty {
                    Text("没有找到「\(appState.allSearchKeyword)」的结果")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
            }
            .padding(.vertical, 16)
        }
    }

    private func startSearch() {
        let kw = appState.allSearchKeyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searchTask?.cancel()
        groups = []
        failures = []
        searchedCount = 0
        // 只搜索声明支持搜索的站点（searchable=0 多是文件浏览/设置类入口）
        let sites = appState.enabledSites.filter { $0.searchable == 1 }
        totalCount = sites.count
        running = true
        searchTask = Task {
            // 限制并发（桥过模拟器且 spider 实例共享），结果流式追加
            await withTaskGroup(of: SiteSearchOutcome.self) { tg in
                var index = 0
                var inFlight = 0
                func addNext() {
                    while inFlight < maxConcurrent, index < sites.count, !Task.isCancelled {
                        let site = sites[index]
                        index += 1
                        inFlight += 1
                        tg.addTask {
                            await searchOne(site: site, keyword: kw)
                        }
                    }
                }
                addNext()
                for await outcome in tg {
                    guard !Task.isCancelled else { return }   // 已改搜别的词，旧结果不能混进来
                    inFlight -= 1
                    if let failure = outcome.failure {
                        failures.append(SiteSearchFailure(site: outcome.site, reason: failure))
                    } else {
                        let relevant = outcome.vods.filter { SearchRelevance.matches($0.vod_name, kw) }
                        if !relevant.isEmpty {
                            groups.append(SiteSearchGroup(site: outcome.site, vods: relevant))
                        }
                    }
                    searchedCount += 1
                    addNext()
                }
            }
            guard !Task.isCancelled else { return }
            running = false
        }
    }

    /// 单站搜索（带超时；失败/超时不拖累全局，返回原因供「不可用源」汇总）
    private func searchOne(site: Site, keyword kw: String) async -> SiteSearchOutcome {
        do {
            try await appState.client.prepare(for: site)   // 安卓运行时的启动时间不算进单站超时
            let vods = try await withTimeout(seconds: perSiteTimeout) {
                let page = try await appState.client.search(site: site, keyword: kw, page: 1)
                return page.list
            }
            return SiteSearchOutcome(site: site, vods: vods, failure: nil)
        } catch is CancellationError {
            // 页面切换/停止是正常导航行为，不计为源不可用
            return SiteSearchOutcome(site: site, vods: [], failure: nil)
        } catch {
            let reason = error is TimeoutError
                ? "请求超时（\(Int(perSiteTimeout)) 秒）"
                : String(error.localizedDescription.prefix(60))
            PlayerLog.append("🔎 全站搜索 \(site.name) 失败: \(error.localizedDescription.prefix(80))")
            return SiteSearchOutcome(site: site, vods: [], failure: reason)
        }
    }
}

/// 搜索结果相关性过滤：部分源（如荐影预告片）忽略了关键词，直接返回首页列表。
enum SearchRelevance {
    static func matches(_ title: String, _ keyword: String) -> Bool {
        func normalize(_ s: String) -> String {
            s.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let k = normalize(keyword)
        let t = normalize(title)
        guard !k.isEmpty, !t.isEmpty else { return false }
        return t.contains(k) || k.contains(t)
    }
}

/// 简单超时包装（超时抛错）
func withTimeout<T: Sendable>(seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { tg in
        tg.addTask { try await work() }
        tg.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError()
        }
        let result = try await tg.next()!
        tg.cancelAll()
        return result
    }
}

struct TimeoutError: Error {}
