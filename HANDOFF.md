# TVBoxMac 交接文档（当前状态）

> 更新时间：2026-12-27 ｜ 分支：`main` ｜ 版本：0.4.0 ｜ 测试：174/174
> 仓库已公开：https://github.com/jiangchen516/tvbox-mac
> 本文件是给“新会话/新接手者”的入口；依赖细节以 `README.md` 为准。

---

## 1. 一句话现状

macOS 原生 TVBox 已可用：豆瓣推荐首页、配置导入、CatVod/JS/托管 Android Dex（jar）源、
浏览/搜索/详情/选集、AVPlayer 播放（断点续播、全屏 Space、置顶、暂停提示、断流重连）、
观看历史、电视直播（配置 `lives` 的在线 m3u/txt 频道列表）。`feature/managed-android-runtime`
与 `feature/live-tv` 均已合并进 `main`。

最近提交（新→旧）：

```text
aa096b8 feat(source): surface "source unavailable" instead of jar-missing on empty responses
c51ed0e feat: episode download and EPG channel alias fallback
c096003 feat(release): v0.4.0 with EPG, subtitles and live cache
9caee03 feat: ASS subtitles, live disk cache, bilibili cookie for higher quality
0d65ce7 docs(live): document EPG; stop showing loading after failure
90bf576 feat(live): EPG current program and 12h schedule popover
b27fe2a feat(subtitle): auto-load source-provided subtitles with VTT support
42d08af feat(player): external SRT subtitles, live channel logos, clearer DASH error
e4dda5d feat(release): v0.3.0 with changelog and tag-driven release workflow
808d5c8 feat(player): manual line switch, single-episode controls, isolated test logs
```

---

## 2. 构建与验证

```bash
bash scripts/setup.sh            # 默认：装齐 SDK/AVD/Bridge + 构建 + 打包
bash scripts/setup.sh --test     # 额外跑 174 个单测
bash scripts/setup.sh --run      # 构建后直接运行
bash scripts/setup.sh --no-android  # 不用 jar 源时，只构建 App
```

本机环境（已验证）：

- 完整 Xcode 27（只装 CLT 时 SwiftUI 应用层编不过、`swift test` 跑不了）；
  非默认路径：`export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
- 无第三方 Swift 包；全部系统框架（SwiftUI/AVKit/AVFoundation/JavaScriptCore/AppKit/CryptoKit）
- 本机已具备 Android 运行时：SDK `~/Library/Android/sdk`、AVD `TVBoxMac_Runtime`
  （`~/Library/Application Support/TVBoxMac/managed-android-runtime/avd`）、
  Bridge `.build/AndroidDexBridge-release.apk`

验证命令：

```bash
swift build -c release
swift test                                   # 174 tests
bash scripts/make-app-bundle.sh              # TVBoxMac.app + dist/TVBoxMac.app.zip
```

---

## 3. 架构与关键文件

```text
TVBoxMac/App/                 AppState（导航/配置/运行时）、TVBoxMacApp（窗口/播放窗口）
TVBoxMac/UI/
  Discover/DiscoverView      豆瓣首页
  Home/HomeView              侧栏：搜索、推荐首页、观看历史、站点列表
  Browse/BrowseView          分类/搜索/分页/海报
  Detail/DetailView          详情 + 线路/选集
  Player/PlayerView          AVPlayer + 自定义控制条/全屏/置顶/暂停提示
  Live/LiveView              电视直播：频道列表/搜索/换台/全屏/置顶
  Common/VideoSurface        共享 AVPlayerView 封装（点播/直播共用）
  History/HistoryView        历史列表 + 单条删除 + 信息页
  Search/SearchAllView       全站搜索页
  Search/AllSitesSearchSheet 首页海报点开后的全站搜索弹层
  Common/RemoteImage         海报（@Referer/@User-Agent、dnsPic 代理解包、NSCache）
TVBoxMacCore/
  Douban/DoubanClient        豆瓣集合（缺字段宽容解码、cover 支持）
  Spider/ManagedAndroidSpiderClient   Bridge 调用、搜索重载回退、B 站 DASH→mp4
  Spider/ManagedAndroidRuntimeController  模拟器/Bridge/专用 ADB(5038)
  Live/LiveParser           txt/m3u 直播频道解析（分组/多线路/GB18030/base64）
  Live/LiveClient           直播列表抓取 + TTL 缓存
  Player/PlayerController    AVPlayer、断点、停滞重连、睡眠恢复
  Player/BridgePlaylist      Bridge 代理 HLS：改写模拟器内部地址 + 代 AVPlayer 加载播放列表
  Config / CatVod / Parser / AdFilter / History  协议层
scripts/
  setup.sh                   一键安装+构建（默认含 Android 运行时）
  install-android-runtime.sh SDK 组件 + AVD（+ 可选 Bridge）
  build-android-bridge.sh    从 OKVideoMac（GPL）构建 Bridge APK
  make-app-bundle.sh         打 .app/zip（ad-hoc 签名）
docs/managed-android-runtime.md  模拟器方案与踩坑记录
```

---

## 4. 已实现，不要重复做

- 启动默认进「推荐首页」，不再恢复上次站点；侧栏有「推荐首页/观看历史」入口与高亮。
- 首页豆瓣五排：正在热映（`cover.url`）、热门剧集、综艺、动漫、Top250；点海报全站搜索。
- 全站搜索：只搜 `searchable=1`、并发 6、单站 12s、流式追加、按标题相关性过滤（过滤荐影等无关源）。
- Spider 搜索兼容：三参/两参 × quick 四种重载依次尝试；空结果按“没搜到”显示。
- 源不可用提示（2026-12-27）：`csp_` 源 categories/detail 返回空数据时提示「源不可用（源可能已失效、
  站点接口与当前配置不匹配或缺少 ext 配置）」——jar 真缺类时 Bridge 返回 ok=false "class not found"（走错误路径），
  ok=true + 空数据是源侧问题，不再误导用户查 jar；全站搜索/海报搜索的单站失败/超时在结果区汇总
  「N 个源不可用或超时」（悬停看每站原因，取消不计）；详情页接口失败透出原因 + 可重试；
  浏览页无数据给明确空态。另修复两个空白屏：重点当前分类、清除搜索后。
- Bridge 错误去技术化（2026-12-27）：`friendlyBridgeError` 把原始 Bridge 错误包装成可行动中文——
  class not found →「源的接口类缺失（jar 与站点配置不匹配）」；DNS/连接特征 →「模拟器网络异常」；
  泛化 Java 异常（Exception/Error:）→「源内部错误（spider 执行崩溃）」；其余原样。判定顺序：类缺失 →
  网络特征 → 泛化 Exception → 原样（UnknownHostException 含 "Exception" 但是网络问题，顺序不能反）。
  枚举 errorDescription 不再叠加「Android Dex Bridge 错误:」前缀；空数据消息去掉 operation/api/jar 调试后缀
  （细节在 PlayerLog `Bridge← … 空数据` 行）；noteNetworkFailure 仍拿原文识别 DNS 签名（连续 3 次自动重启运行时）。
  浏览页已移除「错误」模态弹窗：错误显示在内容区 +「重试」按钮，翻页失败在网格底部低调提示。
- 播放器：
  - 单击视频画面暂停/播放（激活点击、标题栏、控制条不触发）；
  - 暂停时显示 ⏸ 已暂停（仅用户暂停后）；
  - ←/→ 快退/快进 10 秒（Shift 30 秒），↑/↓ 不再误触发暂停；
  - Bridge 代理播放地址先预检（HLS 播放列表/上游直链），死链 1–3 秒内判定并换线，失败线路常驻提示、详情页置灰；
  - Bridge 代理的 HLS（2026-12-27 修复，此前 -1004 播不了）：spider 生成的列表把分片写成模拟器内部的
    `127.0.0.1:9979/proxy?…`，宿主机连不上，且 play 返回后该端口一律 410。`BridgePlaylistLoader` 用自定义 scheme
    代取列表，改写成 `19978/proxy?mediaSessionID=<会话 id>&…`；分片仍由 AVPlayer 直接请求。点播列表只取一次
    （AVPlayer 起播要三次，spider 每次生成要几秒，重复取会逼近 12s 超时）；
  - 集 id 要原样交给 spider：`标题$id` 里 `$` 之后整段都是 id，可能带 `|`；只有没有 `$` 的旧格式才按 `|` 拆；
  - 公网直链由播放器自己请求：play 响应的 `header`（JSON 字符串或对象）经 `PlayResolution.headers` 交给播放器，
    不带会被 CDN 回 403/404（实测有源如此）；经 Bridge 代理的地址没有这个字段，头由会话保管；
  - 自定义请求头的选项键是 `AVURLAssetHTTPHeaderFieldsKey`（Fields 有 s）。少了 s 会被静默忽略：
    2026-12-27 之前直播 UA、B 站 Referer 等从未真正发出；
  - jar 源可能返回重名分类：只保留第一个（`Dictionary(uniqueKeysWithValues:)` 遇到重名会直接闪退）；
  - `NSLog` 必须写成 `NSLog("%@", 内容)`：内容直接当格式串时，URL 里的 `%2520s` 会读野指针，播放中随机闪退；
  - 观看历史只在真正起播（>1 秒）后记录；行内显示「线路 X · 集名」，不显示相对时间；详情页线路胶囊可横向滚动并用「‹ ›」逐条切换。
  - 播放器控制条内有「‹ 线路 n/m ›」手动换线（失败线路标「已失败」，手动选择即重试）；单集影片隐藏上一集/下一集；
  - 直播失败原因常驻到真正出画；`swift test` 的日志重定向到临时目录，不再污染真实 player.log。
  - 播放器「字幕」菜单加载外挂 SRT（解析 cue 后按时间叠加；AVPlayer 不原生支持外挂字幕）；直播列表/顶栏显示 tvg-logo 台标；
  - 源内置字幕（spider 的 `subtitle` 字段）自动下载并加载，支持 SRT/VTT；guest 端口自动改写为宿主机端口；
  - 支持 ASS/SSA 字幕（只取 [Events] 的 Dialogue，剥 `{…}` 样式与 `\N` 换行）；
  - 直播列表落盘缓存（`Application Support/TVBoxMac/LiveCache`，网络失败时兜底 7 天）；
  - B 站：设置里填 SESSDATA 后 playurl 先试 qn=80（1080P），失败回退 360P；播放时带 Cookie/Referer/UA；
  - 点播下载：播放器控制条「下载」→ `~/Downloads/TVBoxMac`；mp4 直下，未加密 HLS 存为本地播放列表（加密/fMP4 明确拒绝）；
  - EPG 频道名兜底：原名单查不到有效节目时，自动尝试去空格/去 HD 后缀/CCTV 连字符等别名；占位节目过滤；
  - 直播 EPG：按 `lives[].epg` 的 JSON 模板（`{NAME}` + `date`）按频道查今天/明天，顶栏显示当前节目、点击弹出未来 12 小时节目单；6 小时缓存，失败静默；
  - 非 B 站 DASH 只给明确提示（AVPlayer 不支持 MPD，无通用回退）。
  - 双击全屏、Esc 退出、原生全屏 Space；图钉置顶；
  - 暂停恢复不误重连；播放停滞 10s 自动重取流并续播（≤3 次）；
  - Mac 睡眠唤醒后重取流并定位，但保持暂停，绝不自动播放。
- B 站 DASH（哔哔合集）：识别 `application/dash+xml` + 数组 url，改用
  `api.bilibili.com/x/player/playurl?avid=&cid=&fnval=1` 取 mp4；播放时注入
  B 站 UA + Referer。匿名上限 360P。
- 模拟器 DNS 失效：连续 3 次网络类错误自动重启运行时；设置页有手动「重启 Android 运行时」。
- 运行时退出清理：终止模拟器 + 关闭专用 ADB server（不影响 5037）。
- 启动时后台刷新已启用的远程配置一次，失败保留缓存；刷新完成只换数据、停在当前页面
  （`bootstrap(resetNavigation: false)`；正在浏览的站点换成新定义，站点已被移除才回首页）。
- JS Spider 运行时（2026-12-27 修复，此前完全不可用）：宿主方法必须声明在 `SpiderBridgeExports`（`JSExport`）里，
  单写 `@objc` 脚本看不到；入口返回值是 `JSValue`，用 `toString()` 取，不能 `as? String`。每个脚本地址一个独立运行时
  （全站搜索并发，共用会串站）；`play_video` 传所选集在 `vod_play_url` 里的原文。
- parse=1 网页解析：`WebViewParser` 是单例，每次解析开始要清 `captured`，否则一次启动只能成功一次。
- 影片身份一律用 `Vod.displayId`，不要用 `vod_id`（复合字符串 id 的源 `vod_id` 全是 0）：续播位置、收藏、
  「正在播放」高亮都按它区分；从历史续播时用记录补上详情缺失的 id/片名（`DetailView.merged`）。
- 观看历史：点击记录打开信息页，播放按钮直接续播；支持单条删除/清空；旧记录可补图。
- 电视直播：配置 `lives` → 在线 m3u/txt 频道列表或内联 `channels` 数组；支持 `,#genre#` 分组、`#` 多线路合并、
  UTF-8/GB18030/base64 容错、频道搜索、播放器内线路切换、线路失败自动回退、全屏时频道栏隐藏（左边缘滑出）/置顶；
  `LiveClient` 5 分钟缓存 + 手动刷新；无 URL / 非 http(s) 的条目会提示不支持；
  m3u 的逐频道 `#EXTVLCOPT` UA/Referer 会被继承；m3u 的 `#EXTGRP` 分组会被识别。
- 文档已删除所有具体第三方源地址。

---

## 5. 已知问题 / 限制（下一步候选）

1. **部分源自身失效/返回空**（源侧问题，非 App 崩溃）：糯米四种搜索重载都返回空（浏览正常）、
   玩偶哥哥/厂长站点接口与当前配置不匹配等。UI 已给出「源不可用」提示与换源建议（2026-12-27），
   无需再改 UI；源恢复后自动恢复正常。
2. **DASH 通用性**：目前只对 B 站做了 mp4 回退；其他 DASH 源仍会提示不支持。
3. **托管运行时冷启动慢**：首次 jar 源要等模拟器/Bridge；设置里可开「启动时预热」。
4. **直播限制**：只支持 `lives` 的在线 m3u/txt 列表或内联 `channels`；spider 动态直播、EPG 回看未做
   （EPG 当前节目/节目单与频道台标已实现）；非 http(s) 地址（如 `proxy://`）只提示不支持。
5. **未做**：小程序框架、网盘/登录类源、正式签名与 Release 分发。
6. **JS Spider 范围**：只认全局的 `search_video` / `home_video` / `detail_video` / `play_video`；
   ES module 脚本（`export default`，如 drpy 类）未实现。
7. **后台刷新会覆盖用户操作**（已复现，未修）：启动刷新进行中删除或停用的配置，会被
   `refreshEnabledRemoteConfigsOnStartup` 用刷新前的快照写回来。
8. **版本 0.4.0**：已 bump + 打 tag `v0.4.0`；CI 出包见 `.github/workflows/build-macos.yml`。

---

## 6. 协作约定（重要）

- 每次改完必须：`swift build -c release` + `swift test`，再 `make-app-bundle.sh`；提交信息用
  `fix(...)` / `feat(...)` / `docs(...)`。
- 提交到 `main`（已合并）；如需大改可开短分支。
- 日志：`~/Library/Application Support/TVBoxMac/player.log`（UTC 时间戳，注意 +1 小时换算）。
- 模拟器/ADB：ADB 专用端口 5038；Bridge 19978/19979；console 5556。
- 本机小模型（新会话可用）：
  `subagent(provider: "omlx", model: "Inkling-2-Mini-oQ4e-mtp", ...)`
  只给它单文件、机械性改动；必须由主代理 review diff、编译、测试后再提交。
  omlx 的“允许模型”策略在会话创建时固化，旧会话里不可用。
- 不要把具体影视源地址写进 README/文档；仓库不内置任何源。

---

## 7. 快速排障

| 现象 | 先看 |
|---|---|
| 所有 jar 源同时打不开 | 模拟器 DNS 失效：设置里重启运行时；或运行 `install-android-runtime.sh` 检查组件 |
| 某个源空数据/详情空 | UI 会提示「源不可用」；该源失效或接口与配置不匹配，换源；看日志 `Bridge←` 行 |
| 搜索结果少 | 该源搜索重载/超时；看 `🔎 …失败` 与 `⚠️ 海报搜索 …不可用/超时` 日志；UI 结果区有不可用源汇总 |
| 播放黑屏 | 换线路；看 `▶ play`、`item.status`、`accessLog` |
| jar 源播放报 -1004 | 播放列表里还有模拟器内部地址没被改写：抓一份列表，看 `BridgePlaylist.rewrite` 是否认得那种写法 |
| 直播没有频道/加载失败 | 确认配置 `lives` 的 url 是 http(s) 在线 txt/m3u；看日志 `📺 直播源`、`❌ 直播源加载失败` |
| 某个直播频道播不了 | 该频道多条线路会自动回退；全失败→换台或刷新列表（源自身失效常见） |
| 广告/失效配置 | 重新导入配置；启动刷新失败会保留旧缓存 |
