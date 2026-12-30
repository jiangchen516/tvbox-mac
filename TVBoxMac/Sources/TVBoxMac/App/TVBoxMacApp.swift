// TVBoxMacApp.swift — 应用入口
import SwiftUI
import TVBoxMacCore

@main
struct TVBoxMacApp: App {
    // 点窗口 x（关闭最后一个窗口）时直接退出 app
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()
    @StateObject private var playerSession = PlayerSession()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .environmentObject(playerSession)
                .frame(minWidth: 900, minHeight: 560)
                // 窗口出现时把 appState 交给 AppDelegate（退出时清理模拟器）
                .onAppear { appDelegate.appState = appState }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        // 独立播放器窗口：单实例（普通 Window 场景，无 for 载荷）——
        // 内容读共享 PlayerSession，选新的一集时更新 session 即切集，openWindow 只聚焦
        Window("播放", id: "player") {
            PlayerWindowView()
                .environmentObject(appState)      // PlayerView 用 appState.client/historyStore（漏注入会 EnvironmentObject.error() 闪退）
                .environmentObject(playerSession)
        }
        .windowResizability(.contentSize)
    }
}

/// 播放器窗口的共享状态（Site/Vod/Episode 均可 Codable+Hashable）
@MainActor
final class PlayerSession: ObservableObject {
    @Published var payload: PlayerPayload?
    @Published var isPreparing: Bool = false
    /// 自动换线路时要换过去的那条，已经加载好了
    var loadedLine: LoadedLine?
}

struct LoadedLine: Sendable {
    let episode: Episode
    let episodes: [Episode]
    let resolution: PlayResolution
    let url: URL   // 预检之后的
    let player: PlayerController
}

/// 播放器窗口的载荷
struct PlayerPayload: Codable, Hashable {
    let site: Site
    let vod: Vod
    var episode: Episode     // 切集时更新（同窗口换集）
    var episodes: [Episode]  // 换线路时同步更新（每组线路的集数列表不同）
    // 换集、换线路会重建播放器，这些要接着用
    var volume: Float = 1
    var isMuted = false
    var rate: Float = 1
    var alwaysOnTop = false
    var failedGroups: [String] = []  // 已失败的线路（换线路跨重建持久，防无限循环）
    var asksWhereToStart = true      // 看过一部分的先问从哪里开始；只在用户打开一集时问，换线路、自动接下一集不问
}

struct PlayerWindowView: View {
    @EnvironmentObject private var session: PlayerSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let p = session.payload {
                let idx = p.episodes.firstIndex(where: { $0.id == p.episode.id }) ?? 0
                PlayerView(site: p.site, vod: p.vod, episode: p.episode,
                           episodes: p.episodes,
                           currentIndex: idx,
                           onSwitchEpisode: { newEp in
                               session.payload?.episode = newEp
                           },
                           loaded: session.loadedLine?.episode.id == p.episode.id ? session.loadedLine?.player : nil)
                    .id(p.episode.id)   // 切集重建播放器（重新解析地址）
            } else if session.isPreparing {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在准备播放…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 系统状态恢复出来的空播放窗口（崩溃/异常退出后残留）→ 自动关掉，
                // 不留下空白播放窗口
                Color.clear
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { dismiss() }
                    }
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        .navigationTitle(session.payload?.vod.vod_name ?? "播放")
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            // 窗口 X 关闭时 onDisappear 不可靠（实测：窗口关了 AVPlayer 还在放声音），
            // 用 willCloseNotification 强制停掉播放器
            if (note.object as? NSWindow)?.identifier?.rawValue == "player"
                || (note.object as? NSWindow)?.title == session.payload?.vod.vod_name {
                NotificationCenter.default.post(name: .stopPlayerPlayback, object: nil)
            }
        }
    }
}

extension Notification.Name {
    static let stopPlayerPlayback = Notification.Name("stopPlayerPlayback")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 启动标记：日志第一行记录二进制路径/构建时间，便于确认跑的是哪份包
        PlayerLog.logAppLaunch()
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.shutdownManagedRuntime()
    }
}

struct ContentView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        NavigationSplitView {
            HomeView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if appState.hasConfig {
                if appState.showHome {
                    DiscoverView()
                } else if appState.showHistory {
                    HistoryView()
                } else if appState.showFavorites {
                    FavoritesView()
                } else if appState.showLive {
                    LiveView()
                } else if appState.showAllSearch {
                    SearchAllView()
                } else if let site = appState.selectedSite {
                    BrowseView(site: site)
                        .id(site.id)   // 站点切换时重建视图，重置 @State（否则显示旧站点内容）
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "play.rectangle.on.rectangle")
                            .font(.system(size: 48))
                            .foregroundStyle(.secondary)
                        Text("从左侧选择一个站点").font(.headline)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "tv")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                    Text("欢迎使用 TVBox for macOS").font(.title2)
                    Text("先在「设置」里导入配置（iyouhun 聚合列表或单个配置 JSON）")
                        .foregroundStyle(.secondary)
                    Button("导入配置") { appState.showSettings = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $appState.showSettings) {
            SettingsView()
        }
        // 站点切换时记录，重启后自动回到该站点
        .onChange(of: appState.selectedSite?.id) { _ in
            appState.rememberSelectedSite()
            if let s = appState.selectedSite {
                PlayerLog.append("🖱 选择站点: \(s.name) api=\(s.api) jar=\(s.jar ?? "-")")
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    appState.showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("设置")
            }
        }
    }
}
