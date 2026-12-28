// AllSitesSearchSheet.swift — 全站搜索弹层（首页海报、详情页的「全站搜索」）
// 与全站搜索页同一策略：流式出结果、限制并发、单站超时、可取消。
import SwiftUI
import TVBoxMacCore

struct AllSitesSearchSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var text: String      // 搜索框：默认是影片原名，可以改
    @State private var keyword = ""      // 当前结果对应的搜索词
    @State private var groups: [SiteSearchGroup] = []
    @State private var failures: [SiteSearchFailure] = []
    @State private var searched: Int = 0
    @State private var total: Int = 0
    @State private var running: Bool = true
    @State private var task: Task<Void, Never>?
    @State private var hit: SearchHit?

    private struct SearchHit: Identifiable {
        let site: Site
        let vod: Vod
        var id: String { "\(site.id)#\(vod.id)" }
    }

    init(keyword: String) { _text = State(initialValue: keyword) }

    private let perSiteTimeout: TimeInterval = 12
    private let maxConcurrent = 6

    private var foundCount: Int { groups.reduce(0) { $0 + $1.vods.count } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            results
        }
        .frame(width: 900, height: 640)
        .task { start() }
        .onDisappear { task?.cancel() }
        .sheet(item: $hit) { h in
            DetailView(site: h.site, vod: h.vod)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("影片名，可修改后回车重新搜索", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3)
                    .onSubmit { start() }
                Button("搜索") { start() }
                if running {
                    Button("停止") {
                        task?.cancel()
                        running = false
                    }
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 6) {
                if running { ProgressView().controlSize(.small) }
                Text(running
                     ? "正在全站搜索「\(keyword)」：\(searched)/\(total) 站 · 已找到 \(foundCount) 条（结果陆续出现）"
                     : "「\(keyword)」共 \(groups.count) 个源 · \(foundCount) 条结果"
                       + (failures.isEmpty ? "" : " · \(failures.count) 个源不可用/超时"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if running {
                ProgressView(value: Double(searched), total: Double(max(total, 1)))
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var results: some View {
        if groups.isEmpty {
            VStack(spacing: 10) {
                if running { ProgressView() } else {
                    Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(.secondary)
                }
                Text(running ? "正在各站点搜索…" : "没有找到「\(keyword)」")
                    .foregroundStyle(.secondary)
                if !failures.isEmpty {
                    SiteFailureSummary(failures: failures)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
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
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    if !failures.isEmpty {
                        SiteFailureSummary(failures: failures)
                    }
                }
                .padding(.vertical, 16)
            }
        }
    }

    private func start() {
        let kw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else {
            if task == nil { running = false }   // 片名为空：等用户输入，别一直转圈
            return
        }
        task?.cancel()
        keyword = kw
        groups = []
        failures = []
        searched = 0
        running = true
        // 只搜索声明支持搜索的站点（searchable=0 多是文件浏览/设置类入口），与全站搜索页一致
        let sites = appState.enabledSites.filter { $0.searchable == 1 }
        total = sites.count
        PlayerLog.append("🔎 首页海报搜索「\(kw)」：\(sites.count) 个启用站点")
        task = Task {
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
                        PlayerLog.append("⚠️ 海报搜索 \(outcome.site.name) 不可用/超时: \(failure)")
                    } else {
                        let relevant = outcome.vods.filter { SearchRelevance.matches($0.vod_name, kw) }
                        if !relevant.isEmpty {
                            groups.append(SiteSearchGroup(site: outcome.site, vods: relevant))
                            PlayerLog.append("✅ 搜索命中 \(outcome.site.name) → \(relevant.count) 条")
                        } else if !outcome.vods.isEmpty {
                            PlayerLog.append("⏭ 搜索 \(outcome.site.name) 返回 \(outcome.vods.count) 条但与「\(kw)」无关，已过滤")
                        }
                    }
                    searched += 1
                    addNext()
                }
            }
            guard !Task.isCancelled else { return }
            running = false
            PlayerLog.append("🔎 首页海报搜索「\(kw)」完成：\(groups.count) 源 / \(foundCount) 条 / \(failures.count) 个不可用")
        }
    }

    private func searchOne(site: Site, keyword kw: String) async -> SiteSearchOutcome {
        do {
            try await appState.client.prepare(for: site)   // 安卓运行时的启动时间不算进单站超时
            let vods = try await withTimeout(seconds: perSiteTimeout) {
                let page = try await appState.client.search(site: site, keyword: kw, page: 1)
                return page.list
            }
            return SiteSearchOutcome(site: site, vods: vods, failure: nil)
        } catch is CancellationError {
            // 停止/关闭弹层是正常行为，不计为源不可用
            return SiteSearchOutcome(site: site, vods: [], failure: nil)
        } catch {
            let reason = error is TimeoutError
                ? "请求超时（\(Int(perSiteTimeout)) 秒）"
                : String(error.localizedDescription.prefix(60))
            PlayerLog.append("🔎 搜索 \(site.name) 失败: \(error.localizedDescription.prefix(80))")
            return SiteSearchOutcome(site: site, vods: [], failure: reason)
        }
    }
}
