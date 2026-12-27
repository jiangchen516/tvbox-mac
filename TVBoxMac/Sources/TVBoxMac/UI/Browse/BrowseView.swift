// BrowseView.swift — 分类浏览 / 搜索结果
import SwiftUI
import TVBoxMacCore

struct BrowseView: View {
    @EnvironmentObject var appState: AppState
    let site: Site

    @State private var categories: [String] = []
    @State private var currentCategory: String = ""
    @State private var vods: [Vod] = []
    @State private var page: Int = 1
    @State private var pagecount: Int = 0
    @State private var loading: Bool = true
    // 是否已完成过一次列表请求（区分「还没加载」与「加载了但没数据」，后者给空态提示）
    @State private var hasLoadedList = false
    @State private var errorMessage: String?
    @State private var searchKeyword: String = ""
    @State private var selectedVod: Vod?
    @State private var isSearching: Bool = false
    @State private var loadingNextPage: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            if !isSearching {
                categoryTabs
            }
            content
        }
        .navigationTitle(site.name)
        .task(id: currentCategory) {
            if !isSearching { await loadPage(1) }
        }
        .sheet(item: $selectedVod) { vod in
            DetailView(site: site, vod: vod)
        }
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索「\(site.name)」…", text: $searchKeyword)
                .onSubmit {
                    isSearching = true
                    vods = []
                    hasLoadedList = false
                    loading = true
                    Task { await loadPage(1) }
                }
            if !searchKeyword.isEmpty {
                Button("清除") {
                    searchKeyword = ""
                    isSearching = false
                    vods = []
                    hasLoadedList = false
                    // 清除搜索要回到分类列表，否则 currentCategory 没变、task 不重触发，留空白屏
                    Task { await loadPage(1) }
                }
                    .buttonStyle(.borderless)
            }
        }
        .padding(8)
        .background(.thinMaterial)
    }

    private var categoryTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categories, id: \.self) { c in
                    Button(c) {
                        guard c != currentCategory else { return }   // 重点当前分类：task 不会重触发，别清空列表留空白
                        currentCategory = c
                        vods = []
                        hasLoadedList = false
                        loading = true
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(
                        Capsule().fill(c == currentCategory ? Color.accentColor.opacity(0.2) : Color.clear)
                    )
                    .overlay(Capsule().strokeBorder(c == currentCategory ? Color.accentColor : .clear))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(height: 40)
    }

    @ViewBuilder
    private var content: some View {
        if loading && vods.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if errorMessage != nil && vods.isEmpty {
            // 加载失败的唯一反馈渠道（模态弹窗已移除，双重通知打扰）：原因 + 重试
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text(errorMessage ?? "")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Button("重试") { Task { await loadPage(1) } }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vods.isEmpty && hasLoadedList {
            // 请求成功但没有数据：给明确提示而不是空白网格
            VStack(spacing: 10) {
                Image(systemName: isSearching ? "magnifyingglass" : "tray")
                    .font(.largeTitle).foregroundStyle(.secondary)
                if isSearching {
                    Text("没有找到「\(searchKeyword)」的结果")
                        .font(.headline)
                    Text("该源可能不支持搜索、关键词无匹配，或源已失效。可清除搜索回分类浏览，或换一个源。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    Text("此分类没有数据")
                        .font(.headline)
                    Text("源在该分类下没有返回内容（可能分类与站点接口不匹配，或源已失效）。可换个分类或源试试。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 40)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 150), spacing: 16)], spacing: 20) {
                    ForEach(vods) { vod in
                        VodCard(vod: vod)
                            .onTapGesture { selectedVod = vod }
                    }
                }
                .padding(16)
                if page < pagecount {
                    ProgressView()
                        .padding(.bottom, 30)
                        .onAppear { Task { await loadNextPage() } }
                }
                if let errorMessage, !vods.isEmpty {
                    // 翻页失败（列表已有内容）：网格底部低调提示，不打断浏览
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                        .padding(.bottom, 12)
                }
            }
            .refreshable {
                await appState.client.invalidateBrowseCache(
                    site: site,
                    category: currentCategory.isEmpty ? nil : currentCategory
                )
                await loadPage(1)
            }
        }
    }

    private func loadPage(_ p: Int) async {
        loading = true
        errorMessage = nil
        defer {
            // 旧 task 被切换取消时，不要把新 task 的 loading 状态清掉。
            if !Task.isCancelled { loading = false }
        }
        do {
            // 首次加载先取分类（CatVod 的 t= 需要 type_id，分类名需经 API 的 class 映射）
            if categories.isEmpty {
                categories = try await appState.client.categories(site: site)
                if currentCategory.isEmpty, let first = categories.first, !first.isEmpty {
                    currentCategory = first
                    return   // 分类选择已触发 task 重载，跳过本次空分类查询（避免全量列表闪一下又清空）
                }
            }
            let result: VodPage
            if isSearching && !searchKeyword.isEmpty {
                result = try await appState.client.search(site: site, keyword: searchKeyword, page: p)
            } else {
                result = try await appState.client.browse(site: site, category: currentCategory.isEmpty ? nil : currentCategory, page: p)
            }
            vods = p == 1 ? result.list : vods + result.list
            hasLoadedList = true
            page = p
            pagecount = result.pagecount
            PlayerLog.append("📄 浏览 \(site.name) 分类=\(currentCategory.isEmpty ? "-" : currentCategory) 页=\(p) → \(result.list.count) 条（pagecount=\(result.pagecount)）")
        } catch is CancellationError {
            // 快速切站/切分类会正常取消旧请求，不应显示“加载失败”。
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled else { return }
            // 不弹模态窗：错误显示在内容区；vods 非空（翻页失败）时显示在网格底部
            errorMessage = "加载失败: \(error.localizedDescription)"
        }
    }

    private func loadNextPage() async {
        guard page < pagecount, !loadingNextPage else { return }
        loadingNextPage = true
        defer { loadingNextPage = false }
        await loadPage(page + 1)
    }
}

struct VodCard: View {
    let vod: Vod

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // vod_pic 可能携带 @Referer/@User-Agent，必须走 RemoteImage 解析请求头和缓存。
            RemoteImage(rawPic: vod.vod_pic)
                .frame(width: 140, height: 210)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(vod.vod_name)
                .font(.callout).lineLimit(2)
            if let remarks = vod.vod_remarks, !remarks.isEmpty {
                Text(remarks)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
