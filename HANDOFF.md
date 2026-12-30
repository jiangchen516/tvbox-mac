# TVBoxMac 交接文档（当前状态）

> 更新时间：2026-12-30 ｜ 分支：`main` ｜ 版本：0.5.1（2026-12-30 发布） ｜ 测试：282/282
> 仓库已公开：https://github.com/jiangchen516/tvbox-mac
> 本文件是给“新会话/新接手者”的入口；依赖细节以 `README.md` 为准。

---

## 1. 一句话现状

macOS 原生 TVBox 已可用：豆瓣推荐首页、配置导入、CatVod/JS/托管 Android Dex（jar）源、
浏览/搜索/详情/选集、AVPlayer 播放（断点续播、全屏 Space、置顶、暂停提示、断流重连）、
观看历史、我的收藏、电视直播（配置 `lives` 的在线 m3u/txt 频道列表）。`feature/managed-android-runtime`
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
bash scripts/setup.sh --test     # 额外跑 282 个单测
bash scripts/setup.sh --run      # 构建后直接运行
bash scripts/setup.sh --no-android  # 不用 jar 源时，只构建 App
```

本机环境（已验证）：

- 完整 Xcode 27（只装 CLT 时 SwiftUI 应用层编不过、`swift test` 跑不了）；
  非默认路径：`export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
- 无第三方 Swift 包；全部系统框架（SwiftUI/AVKit/AVFoundation/JavaScriptCore/AppKit/CryptoKit）
- 本机已具备 Android 运行时：SDK `~/Library/Android/sdk`、AVD `TVBoxMac_Light`（安卓 11 精简版，2026-12-29 换上；以前的 `TVBoxMac_Runtime` 还在，不再使用）
  （`~/Library/Application Support/TVBoxMac/managed-android-runtime/avd`）、
  Bridge `.build/AndroidDexBridge-release.apk`

验证命令：

```bash
swift build -c release
swift test                                   # 282 tests
bash scripts/make-app-bundle.sh              # TVBoxMac.app + dist/TVBoxMac.app.zip
```

改了搜索、播放或运行时相关代码，再跑一次冷启动重放（约 2 分钟，会联网）：

```bash
bash scripts/replay-check.sh [片名]          # 返回 0 通过，1 有问题，2 没跑起来
```

- 用 App 自己的代码和界面：启动并刷新配置 → 点首页海报全站搜索（同时冷启动模拟器） → 打开几个源 → 播放（屏幕外、静音）。
- 模拟器（console 5560、ADB 5039、转发 29978/29979）、数据和设置都另有一套，在 `.build/replay/`，不碰正在用的 App；
  只有第一次要复制模拟器，需先退出 App。
- 会报：安卓还在启动就报超时、搜索大面积超时（超过五分之一）、窗口卡住超过 1 秒（自带一个 3 秒不应答的视频服务器）、
  模拟器上不了网、能播的不到 2 部、程序崩溃。这些都故意弄坏验证过，能报出来。
- 个别源失效、网盘源没登录播不了属正常。日志在 `.build/replay/player.log`。

---

## 3. 架构与关键文件

```text
TVBoxMac/App/                 AppState（导航/配置/运行时）、TVBoxMacApp（窗口/播放窗口）
TVBoxMac/UI/
  Discover/DiscoverView      豆瓣首页
  Home/HomeView              侧栏：搜索、推荐首页、观看历史、我的收藏、站点列表
  Browse/BrowseView          分类/搜索/分页/海报
  Detail/DetailView          详情 + 线路/选集
  Player/PlayerView          AVPlayer + 自定义控制条/全屏/置顶/暂停提示
  Live/LiveView              电视直播：频道列表/搜索/换台/全屏/置顶
  Common/VideoSurface        共享 AVPlayerView 封装（点播/直播共用）
  History/HistoryView        历史列表 + 单条删除 + 信息页
  Favorites/FavoritesView    我的收藏：海报列表，点开看详情；源已停用时用片名全站搜索
  Search/SearchAllView       全站搜索页
  Search/AllSitesSearchSheet 首页海报点开后的全站搜索弹层
  Common/RemoteImage         海报（@Referer/@User-Agent、dnsPic 代理解包、NSCache）
TVBoxMacCore/
  Douban/DoubanClient        豆瓣集合（缺字段宽容解码、cover 支持）
  Spider/ManagedAndroidSpiderClient   Bridge 调用、搜索重载回退、B 站 DASH→mp4
  Spider/ManagedAndroidRuntimeController  模拟器/Bridge/专用 ADB(5038)
  Live/LiveParser           txt/m3u 直播频道解析（分组/多线路/GB18030/base64）
  Live/LiveClient           直播列表抓取 + TTL 缓存
  Networking/PictureAddress  海报地址：拆出请求头、解开安卓里的代理。源给的地址什么字符都有，不能直接赋给
                             URLComponents 的 percentEncoded… 属性：不合规时系统会终止整个程序（2026-12-29 真的发生过）
  Player/PlayerController    AVPlayer、断点、停滞重连、睡眠恢复
  Player/LineCheck           同时检查几条线路，找出真的能播的（界面侧：UI/Common/LineSearch）
  Player/BridgePlaylist      Bridge 代理 HLS：改写模拟器内部地址 + 代 AVPlayer 加载播放列表
  Player/TransportStream     整个 TS 文件的直链：在本机切成 HLS 给 AVPlayer，链接过期自动换新
  Config / CatVod / Parser / AdFilter / History  协议层
scripts/
  setup.sh                   一键安装+构建（默认含 Android 运行时）
  install-android-runtime.sh SDK 组件 + AVD（+ 可选 Bridge）
  build-android-bridge.sh    从 OKVideoMac（GPL）构建 Bridge APK
  make-app-bundle.sh         打 .app/zip（ad-hoc 签名）
  replay-check.sh            冷启动重放：真实界面 + 独立模拟器（程序在 replay/main.swift）
docs/managed-android-runtime.md  模拟器方案与踩坑记录
```

---

## 4. 已实现，不要重复做

- 启动默认进「推荐首页」，不再恢复上次站点；侧栏有「推荐首页/观看历史/我的收藏」入口与高亮。
- 首页豆瓣五排：正在热映（`cover.url`）、热门剧集、综艺、动漫、Top250；点海报全站搜索。
- 详情页「收藏」旁的「全站搜索」用影片原名打开同一个弹层（`AllSitesSearchSheet`）；弹层顶部的搜索框可以改词、回车重搜。
  片名不做清洗，由用户自己改。换词时旧任务被取消，之后不能再写界面状态，否则旧结果会混进来。
- 全站搜索：只搜 `searchable=1`、并发 6、单站 12s、流式追加、按标题相关性过滤（过滤荐影等无关源）。
  计时前先 `TVBoxClient.prepare(for:)` 等安卓运行时就绪，否则刚启动时前几个 jar 源必然被误报超时。
- 发给 Bridge 的 `configurationID` 必须所有源共用一个（2026-12-27 修复）：Bridge 把它的变化当作「切换配置」，
  要等所有进行中的调用结束才继续。此前每个源一个 ID，等于全部串行：一个慢源会拖住其他源的搜索、浏览和播放。
  实测 32 个源的全站搜索：69 秒、5 个源有结果、27 个超时 → 20 秒、10 个源有结果、1 个超时。
  spider 实例按 jar 地址 + siteKey 缓存，与这个 ID 无关。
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
  （细节在 PlayerLog `Bridge← … 空数据` 行）。这里的「模拟器网络异常」只是按错误文字猜的，模拟器是否真的断网由自检判断（见下）。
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
  - 源有时把原站播放列表原样交出来，分片只是相对文件名，Bridge 上没有这些文件（HTTP 410）。预检发现第一个条目是
    相对地址时改播原站列表：地址取自 play 响应的 `danmaku`（`PlayResolution.original`），这样播的列表没有去广告；
  - 有的线路直接给整个 TS 文件（没有扩展名，`Content-Type` 还写成 video/mp4），AVPlayer 报 Cannot Open（-11828/-11829）。
    这时 `PlayerController` 改用 `TransportStreamServer`：在 127.0.0.1 上按文件自带的时钟（PCR）切成每段 8 秒的 HLS。
    直链会过期（实测 15 分钟），取不到就用 `play(renew:)` 重新解析，播放不中断。只接 H.264：TS 里的 HEVC AVPlayer 播不了。
    试过更简单的办法，都不行：`AVURLAssetOverrideMIMETypeKey` 能播，但起播和拖动要等 10–19 秒；自定义 scheme 再 302 到
    原地址时，AVPlayer 不理会 loader 改写的 `Range`，拖到哪里都从片头播。日志里看不出来，改这里时要对比画面；
  - 时长只能读 `AVPlayerItem.duration`，不能读 `asset.duration`：后者同步等服务器响应，在周期回调里会把主线程
    （整个窗口，连同 12s 换线路兜底）卡住，实测最长 40 秒；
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
  - 直播列表落盘缓存（`Application Support/TVBoxMac/LiveCache`，网络失败、或服务器有应答但列表是空的时，兜底 7 天）；
  - B 站：设置里填 SESSDATA 后 playurl 先试 qn=80（1080P），失败回退 360P；播放时带 Cookie/Referer/UA；
  - 点播下载：播放器控制条「下载」→ `~/Downloads/TVBoxMac`；mp4 直下（内容是整个 TS 文件时存成 `.ts`，存成 `.mp4` 会打不开），未加密 HLS 存为本地播放列表（加密/fMP4 明确拒绝）。
    是不是播放列表看内容，不看地址：安卓代理的地址里没有 `.m3u8`；这种列表和播放时一样，要先经 `BridgePlaylist.rewrite`；
  - EPG 频道名兜底：原名单查不到有效节目时，自动尝试去空格/去 HD 后缀/CCTV 连字符等别名；占位节目过滤；
  - 直播 EPG：按 `lives[].epg` 的 JSON 模板（`{NAME}` + `date`）按频道查今天/明天，顶栏显示当前节目、点击弹出未来 12 小时节目单；6 小时缓存，失败静默；
  - 非 B 站 DASH 只给明确提示（AVPlayer 不支持 MPD，无通用回退）。
  - 双击全屏、Esc 退出、原生全屏 Space；图钉置顶；
  - 全屏的陷阱（2026-12-30，macOS 27）：窗口置顶着关掉、再打开时，SwiftUI 会给它加上 `.fullScreenNone`。这时光加 `.fullScreenPrimary` 没用，
    `toggleFullScreen` 什么也不做、也不报错，取消置顶也不会恢复。所以每次刷新和请求全屏前都用 `NSWindow.allowFullScreen()` 把它去掉。
    请求和结果都记日志（`⛶`）。单元测试测不到真窗口，改窗口相关的代码后要照「置顶 → 关掉 → 打开另一部 → 全屏」手动走一遍；
  - 暂停恢复不误重连；播放停滞 10s 自动重取流并续播（≤3 次）；
  - 续播位置按集记、不按线路记：记在第一条线路的同一集名下（`Vod.sameEpisodeOnFirstLine`：先按集名，再在集数相同时按位置），
    换线路、隔天打开别的线路都接着看；认不出是同一集的线路，在播放器里换过去时把位置抄给它。以前每条线路各记的位置打开时自动搬过来。
    离结尾不到 10 秒算看完，下次从头放。已知的例外：个别源用「线路」来分季，不同季的同名集会共用一个位置；
  - 打开看过一部分的一集时，先问「从头播放」还是「从 24:17 继续播放」（2026-12-30，`PlayerView.startOrAsk`），选了才开始放。
    只在用户打开一集时问：详情、历史、播放器里的「上一集/下一集」（`PlayerPayload.asksWhereToStart`，默认要问）；自动接下一集、换线路、断流重连、
    睡眠唤醒、进出全屏都不问。问的时候先把地址取好（超过 1 分钟就重取），选完不用再等。选从头放会删掉记下的位置，否则换线路又会跳回去；
  - 放完自动播放下一集（`PlayerController.finishCount` → `playFollowingEpisode`，选集规则在 `Episode.following`）。不接着放的情况：最后一集；
    不到 30 秒的（多半是提示短片，否则会一路跳到最后一集）；只有几项又都没有编号的（同一部片的不同版本）。实测 872 份真实列表没有倒序的；
  - 换集、换线路会重建 `PlayerView`：音量、倍速、置顶经 `PlayerPayload` 传给新的播放器，全屏状态从窗口读。以后加这类状态也要一起传；
  - 自动找能播的线路（2026-12-29，`LineCheck` + `PlayerView.watchForDeadLine`）。以前一条一条试，每条死线路白等 12 秒，实测最长 83 秒才有画面：
    - 起播 3 秒没有画面、或者现在这条直接失败，就同时检查其他线路。最多 4 条一起：Bridge 里的 `play` 是排队做的，塞多了用户接着要的东西得等；
    - 死线路靠 `LineCheck.confirmVideo`（照播放器的走法取到视频数据为止）几秒筛掉，同时由真的播放器在后台加载（`PlayerController.loaded`）；
      加载好的播放器直接交给新的 `PlayerView`（`PlayerSession.loadedLine`），换过去马上有画面；
    - 不能只靠自己查：开头 64 KB 取得到的 10 条里，播放器 12 秒内放得出来的只有 5 条。服务器快慢能差一百倍，整个文件的线路要先取好几 MB。
      几条一起加载不会互相拖慢（实测）；
    - 什么时候换：现在这条确认取不到视频就马上换，还没有结论的等到 7 秒，取得到、只是慢的等到 12 秒。没有别的可换时，慢的线路最多等 30 秒，
      不再 12 秒就判死。按超时处理过的线路后来又放出来时，错误提示和失败标记会自动消失；
    - 换过去放的必须是同一集（`Vod.sameEpisode`，2026-12-30）：先按集名找，叫法不同才按位置，那条线路没有这一集就跳过。以前只按位置：
      酷狗的榜单 MP3 有 200 首、MV 只有其中 111 首，MP3 放不了时换到的 MV 没有一首是对的；
    - 直播频道也一样（`LiveView.watchForDeadLine`，后台找线路的部分和播放器共用 `LineSearch`）。不同的地方：自动选的线路 3 秒没有画面，
      就换到先加载好的那条，不再等它（看直播要紧的是马上有画面；能播的地址 2–4 秒就有画面）；用户用 ‹ › 自己选的给足时间，播不了才换。
      最多 6 条一起查：再多，能播的几路直播会互相抢带宽，都起不来（实测同时起几十路时，能播的从 40 条降到 27 条）。有的频道有一百多个地址，30 秒查不完就算没有。
      直播换线路时连播放器一起换（`LivePlayer`），音量和静音照旧；
    - 陷阱：macOS 27 新的播放控制条遇到真实的直播流会崩溃（AVKit 自己的问题，一个只有 `AVPlayerView` 的小程序也会），但只影响标记为 SDK 26 及以上的程序。
      SwiftPM 构建出来的 App 标记是 13.0（`otool -l` 看 `LC_BUILD_VERSION`），不受影响；以后换构建方式要先查这个标记，单独编译的测试程序也要加
      `-Xlinker -platform_version -Xlinker macos -Xlinker 13.0 -Xlinker 13.0`；
    - 几条都能播时用源里排在前面的：第一条加载好以后，再给排在它前面的 1 秒。失败的标记换集时清掉；
    - 网页解析（`WebViewParser`）每次用新的实例，几条线路一起解析不会互相打断。关窗口、换集会取消没做完的解析：以前地址晚到时会在后台放出声音；
  - 播放失败同一时间只有一条提示：正在检查其他线路（橙色），或播不了的原因加「重试」（红色，`PlayerView.failure`）。「重试」会清掉失败标记、
    重新解析，并从断开处或上次的位置继续；
  - Mac 睡眠唤醒后重取流并定位，但保持暂停，绝不自动播放。
- B 站 DASH（哔哔合集）：识别 `application/dash+xml` + 数组 url，改用
  `api.bilibili.com/x/player/playurl?avid=&cid=&fnval=1` 取 mp4；播放时注入
  B 站 UA + Referer。匿名上限 360P。
- 用着用着断网（`ManagedAndroidSpiderClient.restartedAfterLosingInternet`，2026-12-28）：源报错、没有应答或列表为空时，让模拟器自检
  （`EmulatorNetworkCheck`，0.3–2 秒，每分钟最多一次），确实上不了网才重启运行时（10 分钟内不重复），然后把这次请求、以及这期间失败的
  其他请求重发一次。设置页有手动「重启 Android 运行时」。
  - 不能看应答猜：断网时多数源只返回空列表、不报错；而源的服务器回空内容时，jar 报的 `End of input at character 0` 又和断网时一模一样。
    以前按这类错误连续 3 次就重启：真断网时常常凑不够，某个源出问题时反而会凑够，在搜索途中白白重启。
  - 也不能靠「有别的源正常」来排除：断网可能只断一半，个别源还通。12-27 晚上「多数源同时瞬间失败」基本可以确定就是 IPv4 断了，
    当时光影一直正常；在测试模拟器里只断 IPv4，糯米、文采、荐片报的错与当晚相同，自检也判定为断网。
  - 首页只有分类、没有影片不算空（2026-12-30）：酷狗音乐这类源本来就这样，为它自检会让用户多等一两秒。分类写在 jar 里的源断网时也这样回，
    但接着的浏览会是空的，到那时照样自检、重启。
  - 只有域名解析失效时会晚一分钟左右才发现：安卓还记得那三个网站的地址，第一次自检会通过。
- jar 更新（`ManagedAndroidSpiderClient.jarAddress`）：Bridge 按地址缓存 jar，而作者更新 jar 时往往只换配置里的
  `;md5;校验值`。所以把校验值接在地址的 `#` 后面当版本号（不会发给服务器，旧文件也不动）；新版本先用
  `地址#校验值;md5;校验值` 让 Bridge 下载并核对，通过才换过去，否则继续用手头的、下次启动再试。
  正在用的版本记在 UserDefaults `tvboxmac.jarsInUse`，日志关键字 `📦`。
  不要把校验值直接交给 Bridge 去核对正在用的那份：不符时它会先删掉旧文件，源就全坏了。
  没写校验值的 jar 没有更新信号，仍然只下载一次。
- 停止模拟器前必须先 `adb shell sync`（2026-12-28 修复）：安卓约 30 秒才把新文件写进磁盘，直接终止会让刚下载的 jar 变成
  0 字节的只读文件，Bridge 从此每次都报 `open failed: EACCES`、不会重新下载，这份配置的源全部打不开，重启也没用。
  首次启用一份配置后很快退出就会遇到。已经坏掉的由 `replaceEmptyJar` 换一个地址重新下载，并把这次请求重发一次；
  日志 `📦 模拟器里的 jar 是空文件`。
- Bridge 崩溃自动恢复（`ManagedAndroidSpiderRuntime.send` → `reviveBridge`）：某个源的 jar 在后台线程抛异常会带走整个
  Bridge 进程，Android 只把进程拉起来、服务不恢复，此前所有 jar 源会一直断到重启 App。现在连接断开时重新 `am start`
  并重发一次请求，日志 `♻️ Bridge 没有应答`。实测触发者：「网盘应用」（`csp_PanMarket`）。
- 个别源的兼容处理（2026-12-27 逐源排查）：`ext` 前后的空格要去掉（源拿它拼网址，否则分类全空）；`parse=1` 但地址
  已是音频/视频文件时直接播放；源给的 `msg`（如「比赛尚未开始」）原样显示；分类回空文本与回空列表一样重试一次。
- B 站类源（`csp_Bili`）没有登录 Cookie 时，B 站回 412 网页、jar 随即崩溃：详情改走公开接口（`bilibiliVod`，线路名
  「B站直连」），播放走已有的 mp4 方式。视频服务器域名不固定，没有 B 站 Referer 会回 403，所以请求头跟着地址一起给。
- 模拟器启动后自检联网（`EmulatorNetworkCheck`）：经 Bridge 的 `/v1/media` 打开三个常见网站，多数失败而本机正常就
  重启一次；结果每次都记日志 `🌐 模拟器联网自检`。
- 运行时退出清理：终止模拟器 + 关闭专用 ADB server（不影响 5037）。
- 模拟器省内存、快启动（2026-12-29，`ManagedAndroidRuntimeController` + `ManagedAndroidSpiderRuntime`）：
  - 每次正常停止时存下状态（`adb emu avd snapshot save ready`，1 秒多），下次用 `-snapshot ready` 接着用，约 1.5 秒就绪；完整启动要 45 秒左右，
    因为精简版没有桌面，安卓要等满 30 秒的开机时限才让应用启动；
  - 状态存在 `<AVD>.avd/snapshots/ready`，能不能用看 `<AVD>.avd/saved-state.txt`：正常存好才写，启动时先删掉。所以崩溃、存到一半、
    Bridge 或模拟器换了版本，都会自动改成完整启动。唤醒 10 秒没有应答也一样；
  - 唤醒会把安卓的磁盘也退回到存的那一刻，所以必须每次停止都存，不能只存一次「干净」的状态，否则登录信息和下载的 jar 每次都会丢；
  - 唤醒后要拨时钟（`su 0 date @…`）：安卓的时钟停在存的那一刻；
  - 安卓连不上的服务器 7 秒就放弃（`tcp_syn_retries` 设为 2，两种启动都设，2026-12-30）：默认由源自己决定等多久，常是 15–30 秒，期间别的
    `play` 请求全在 Bridge 里排队，一首放不了的歌会让后面能放的也等着。不能再短：实测能用的服务器有 3.3 秒、4.3 秒才接通的；
  - 唤醒后还要关掉存之前的网络连接（`ss -K -t`）：对方早就没有了，用到它们的请求要干等十来秒。没关之前，联网自检会误判断网而重启；
  - 断网后的重启必须 `stop(saving: false)`，否则存下的还是断网的状态；
  - Bridge 传视频的 12 个线程等服务器没有时限（`BridgeServer` 的 `readTimeout(0)`）：碰到一直不应答的服务器就永远占着，占满以后
    经模拟器的视频和联网自检全都卡住，看上去像断网。关掉连接就能放出来（0.07 秒，`closeConnections`）：自检认为断网时先关掉再查一次，
    仍然不通才重启；经模拟器放过视频以后也清一次。根治要给 Bridge 加上时限并重新构建，还没做；
  - 接着用时不做启动后的联网自检（省 1 秒）；真的断网了，源一失败就会查；
  - App 崩溃或被强制退出会留下模拟器：下次启动先按设备名和端口找到它、停掉（`terminateLeftover`，日志 `🧹`），再完整启动；
  - 模拟器停的时候会另开一个看门进程（`emulator -kill <pid> -sleep 20`），比 App 晚退半秒，macOS 就会提示「TVBoxMac 在后台运行」，
    所以停掉模拟器以后连它一起结束。App 崩溃时没人管它，模拟器会再活二十来秒才自己退，那时仍会有这个提示；
  - 5 分钟没有请求就停（`stopWhenIdle`）。视频经模拟器传输时不停：播放器和下载任务在 `EmulatorStreams` 里登记自己用的地址；
  - 内存只有 `-lowram -qemu -m 1024` 才压得下去，`-memory` 会被模拟器自己规定的最小值盖掉。实测 Mac 多用 1.3–1.6 GB（安卓 15 是 3 GB）；
    768 MB 也能用但快满了，512 MB 起不来。活动监视器显示的数字把安卓的内存算了两遍。
- 启动时后台刷新已启用的远程配置一次，之后每次启用配置也刷新刚启用的那份（停用期间不刷新，保存的版本可能很旧），失败保留缓存；
  写回时只替换内容（`ConfigStore.updateContent`）：刷新期间被停用、删除的配置不会被重新启用或加回来；
  刷新完成只换数据、停在当前页面
  （`bootstrap(resetNavigation: false)`；正在浏览的站点换成新定义，站点已被移除才回首页）。
- JS Spider 运行时（2026-12-27 修复，此前完全不可用）：宿主方法必须声明在 `SpiderBridgeExports`（`JSExport`）里，
  单写 `@objc` 脚本看不到；入口返回值是 `JSValue`，用 `toString()` 取，不能 `as? String`。每个脚本地址一个独立运行时
  （全站搜索并发，共用会串站）；`play_video` 传所选集在 `vod_play_url` 里的原文。
- parse=1 网页解析：`WebViewParser` 是单例，每次解析开始要清 `captured`，否则一次启动只能成功一次；上一个还没解析完时，
  新的直接接手（用户换了一部），不能拒绝。
- 普通源（type=1）播放：视频直链原样播放；其他地址才用解析规则，而且用的是源自己那份配置里的（`CatVodClient.setConfigs`，按 site.id），
  只认 type 0/1 且是网址的规则。真实配置的第一条规则多半是「Demo」「Parallel」这类聚合类型，这里用不了。
- JSON 里超过 16 位的整数存成字符串（`LenientJSON.number`）：`JSONValue.number` 是 Double，放进去会丢掉末尾几位，影片 id 就对不上了。
- 影片身份一律用 `Vod.displayId`，不要用 `vod_id`（复合字符串 id 的源 `vod_id` 全是 0）：续播位置、收藏、
  「正在播放」高亮都按它区分；从历史续播时用记录补上详情缺失的 id/片名（`DetailView.merged`）。
- 源的身份用 `Site.id`。不同配置常用同一个 key（用户的 30 份配置里有 378 个重复），内容却可能完全不同，例如「瓜子」在一份里是
  体育，在另一份里是影视。同时启用时，后启用的那份 id 带后缀（`ConfigStore.separatingDuplicates`），先启用的不变，已有的历史
  和收藏才对得上。所以按记下的 id 找源要用 `enabledSites.site(withID:)`；缓存要以整个 `Site` 为键，只用 id 的话，切换配置后会
  拿到上一份的内容。
- 源返回的数字可能超出整数范围：转整数用 `Int(exactly:)`，直接 `Int(n)` 会闪退。
- 观看历史：点击记录打开信息页，播放按钮直接播放；支持单条删除/清空；旧记录可补图。
- 电视直播：配置 `lives` → 在线 m3u/txt 频道列表或内联 `channels` 数组；支持 `,#genre#` 分组、`#` 多线路合并、
  UTF-8/GB18030/base64 容错、频道搜索、播放器内线路切换、播不了时同时检查其他线路、全屏时频道栏隐藏（左边缘滑出）/置顶；
  判断 m3u 只看行首的 `#EXTINF`：txt 列表的网址里会混进这个词，曾让一份 6642 个频道的列表全部丢失；
  `LiveClient` 5 分钟缓存 + 手动刷新；无 URL / 非 http(s) 的条目会提示不支持；
  m3u 的逐频道 `#EXTVLCOPT` UA/Referer 会被继承；m3u 的 `#EXTGRP` 分组会被识别。
- 文档已删除所有具体第三方源地址。

---

## 5. 已知问题 / 限制（下一步候选）

1. **部分源自身失效/返回空**（源侧问题，非 App 崩溃）：糯米四种搜索重载都返回空（浏览正常）、
   玩偶哥哥/厂长站点接口与当前配置不匹配等。UI 已给出「源不可用」提示与换源建议（2026-12-27），
   无需再改 UI；源恢复后自动恢复正常。
2. **DASH 通用性**：目前只对 B 站做了 mp4 回退；其他 DASH 源仍会提示不支持。
3. **第一次启动安卓慢**：约 45 秒，以后一两秒；设置里可开「启动时预热」。App 更新带了新的 Bridge 时，也要这样启动一次。
4. **直播限制**：只支持 `lives` 的在线 m3u/txt 列表或内联 `channels`；spider 动态直播、EPG 回看未做
   （EPG 当前节目/节目单与频道台标已实现）；指向 `127.0.0.1` 的直播源由安卓里的源程序提供，连不上时说明不支持；非 http(s) 地址（如 `proxy://`）只提示不支持。
5. **未做**：小程序框架、网盘/登录类源、正式签名与 Release 分发。
6. **JS Spider 范围**：只认全局的 `search_video` / `home_video` / `detail_video` / `play_video`；
   ES module 脚本（`export default`，如 drpy 类）未实现。
7. **怎么发布**：版本号在 `make-app-bundle.sh`、`SettingsView.swift`、`README.md`、`AGENTS.md`；把 CHANGELOG 里的「未发布」换成日期，提交后推送带说明的 tag
   （`git tag -a v0.5.0 -m "TVBoxMac 0.5.0"`）。GitHub 会自己构建、测试并公开发布（`.github/workflows/build-macos.yml`），任何一步失败就不发布；
   发布页的说明由 `scripts/release-notes.sh` 从 CHANGELOG 生成。不要上传本机打的 zip：里面有 Bridge（GPL-3.0），要一起提供源码才行。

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
| 所有 jar 源同时打不开 | 看日志 `🌐 模拟器联网自检`；断网会自动重启运行时（约 45 秒），没有的话在设置里手动重启；或运行 `install-android-runtime.sh` 检查组件 |
| 某个源空数据/详情空 | UI 会提示「源不可用」；该源失效或接口与配置不匹配，换源；看日志 `Bridge←` 行 |
| jar 更新了，源还是旧的 | 看日志 `📦`：新版本下载失败或与校验值不符会继续用旧的；配置没写校验值的 jar 不会自动更新 |
| 荐片打不开 | 2026-12-27 实测其服务器对首页、分类、详情都回 HTTP 500（搜索正常），两份配置里的都一样，只能等它恢复（2026-12-30 已恢复） |
| 刚启用的配置，源全都打不开 | 看日志有没有 `open failed: EACCES`：jar 成了空文件，应当紧跟着 `📦 …重新下载`；没有的话说明重新下载也失败了 |
| 搜索结果少 | 该源搜索重载/超时；看 `🔎 …失败` 与 `⚠️ 海报搜索 …不可用/超时` 日志；UI 结果区有不可用源汇总 |
| 播放黑屏 | 换线路；看 `▶ play`、`item.status`、`accessLog` |
| jar 源播放报 -1004 | 播放列表里还有模拟器内部地址没被改写：抓一份列表，看 `BridgePlaylist.rewrite` 是否认得那种写法 |
| 直播没有频道/加载失败 | 确认配置 `lives` 的 url 是 http(s) 在线 txt/m3u；看日志 `📺 直播源`、`❌ 直播源加载失败` |
| 某个直播频道播不了 | 会同时检查该频道的其他线路；都不行→换台或刷新列表（源自身失效常见） |
| 广告/失效配置 | 重新导入配置；启动刷新失败会保留旧缓存 |
