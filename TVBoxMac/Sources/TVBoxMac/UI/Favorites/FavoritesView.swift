// FavoritesView.swift — 侧栏「我的收藏」
import SwiftUI
import TVBoxMacCore

/// 收藏的影片，新的在前。点开看详情；收藏所在的源已停用时，改用片名全站搜索。
struct FavoritesView: View {
    @EnvironmentObject private var appState: AppState

    @State private var favorites: [Favorite] = []
    @State private var loading = true
    @State private var opened: Opened?

    private enum Opened: Identifiable {
        case detail(Site, Vod)
        case search(String)

        var id: String {
            switch self {
            case .detail(let site, let vod): return "\(site.id)#\(vod.displayId)"
            case .search(let name): return name
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("我的收藏").font(.title2.bold())
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()

            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if favorites.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "heart")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("还没有收藏")
                        .font(.headline)
                    Text("在影片详情里点「收藏」，影片会显示在这里")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 160), spacing: 16)],
                              alignment: .leading, spacing: 20) {
                        ForEach(favorites) { card($0) }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("我的收藏")
        .task { await reload() }
        // 在详情里可能取消了收藏，关闭后重新读一次
        .sheet(item: $opened, onDismiss: { Task { await reload() } }) { target in
            switch target {
            case .detail(let site, let vod): DetailView(site: site, vod: vod)
            case .search(let name): AllSitesSearchSheet(keyword: name)
            }
        }
    }

    private func card(_ favorite: Favorite) -> some View {
        var vod = favorite.vod
        vod.vod_remarks = site(of: favorite)?.name ?? "源已停用，点开全站搜索"
        return Button {
            open(favorite)
        } label: {
            VodCard(vod: vod).contentShape(Rectangle())   // 整卡区域可点
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            Button {
                remove(favorite)
            } label: {
                Image(systemName: "heart.fill")
                    .foregroundStyle(.red)
                    .padding(6)
                    .background(.regularMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .padding(6)
            .help("取消收藏")
        }
    }

    private func site(of favorite: Favorite) -> Site? {
        appState.enabledSites.first { $0.id == favorite.site }
    }

    private func open(_ favorite: Favorite) {
        if let site = site(of: favorite) {
            opened = .detail(site, favorite.vod)
        } else {
            opened = .search(favorite.vodName)
        }
    }

    private func remove(_ favorite: Favorite) {
        favorites.removeAll { $0.id == favorite.id }
        Task { await appState.historyStore.removeFavorite(id: favorite.id) }
    }

    private func reload() async {
        favorites = await appState.historyStore.favorites()
        loading = false
    }
}
