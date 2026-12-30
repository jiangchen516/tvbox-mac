// ModelsTests.swift — 类型契约 + Vod 选集解析
import XCTest
@testable import TVBoxMacCore

final class ModelsTests: XCTestCase {

    // MARK: - Vod 选集解析

    func testPlayGroups() {
        let vod = Vod(vod_id: 1, vod_name: "t", vod_play_from: "线路1#线路2#线路3")
        XCTAssertEqual(vod.playGroups, ["线路1", "线路2", "线路3"])
    }

    // 真实源实测（虎牙资源站）：play_from 用 $$$ 分组、组内集用 title$url（单美元符）
    func testPlayGroupsAndEpisodesDollarConvention() {
        let vod = Vod(vod_id: 1, vod_name: "t",
                      vod_play_from: "hyyun$$$hym3u8",
                      vod_play_url: "第1集$https://hd/play/a#第2集$https://hd/play/b$$$第1集$https://hd/play/a/index.m3u8#第2集$https://hd/play/b/index.m3u8")
        XCTAssertEqual(vod.playGroups, ["hyyun", "hym3u8"], "play_from 应按 $$$ 拆组")
        let direct = vod.episodes(group: "hym3u8")
        XCTAssertEqual(direct.map(\.url), ["https://hd/play/a/index.m3u8", "https://hd/play/b/index.m3u8"])
        XCTAssertEqual(direct[0].title, "第1集")
        XCTAssertTrue(direct[0].isDirectMedia)
        let web = vod.episodes(group: "hyyun")
        XCTAssertEqual(web[0].url, "https://hd/play/a")
        XCTAssertFalse(web[0].isDirectMedia, "网页播放页不是直连媒体")
    }

    func testEpisodesSingleGroup() {
        let vod = Vod(vod_id: 1, vod_name: "t",
                      vod_play_from: "直连",
                      vod_play_url: "第1集|https://cdn/a1.mp4#第2集|https://cdn/a2.mp4")
        let eps = vod.episodes(group: "直连")
        XCTAssertEqual(eps.count, 2)
        XCTAssertEqual(eps[0].title, "第1集")
        XCTAssertEqual(eps[0].url, "https://cdn/a1.mp4")
        XCTAssertEqual(eps[1].group, "直连")
    }

    func testEpisodesMultiGroup() {
        let vod = Vod(vod_id: 1, vod_name: "t",
                      vod_play_from: "线路A#线路B",
                      vod_play_url: "1|https://a/1.mp4#2|https://a/2.mp4$$$1|https://b/1.mp4#2|https://b/2.mp4")
        let a = vod.episodes(group: "线路A")
        let b = vod.episodes(group: "线路B")
        XCTAssertEqual(a.map(\.url), ["https://a/1.mp4", "https://a/2.mp4"])
        XCTAssertEqual(b.map(\.url), ["https://b/1.mp4", "https://b/2.mp4"])
        XCTAssertEqual(a[0].group, "线路A")
        XCTAssertEqual(b[0].group, "线路B")
    }

    func testEpisodesEmptyTitleFallsBack() {
        let vod = Vod(vod_id: 1, vod_name: "t",
                      vod_play_from: "直连",
                      vod_play_url: "|https://cdn/a1.mp4#|https://cdn/a2.mp4")
        let eps = vod.episodes(group: "直连")
        XCTAssertEqual(eps.count, 2)
        XCTAssertEqual(eps[0].title, "第1集")
        XCTAssertEqual(eps[1].title, "第2集")
    }

    func testEpisodesSkipsEmptyUrl() {
        let vod = Vod(vod_id: 1, vod_name: "t",
                      vod_play_from: "直连",
                      vod_play_url: "第1集||第2集|https://cdn/a2.mp4")
        let eps = vod.episodes(group: "直连")
        XCTAssertEqual(eps.count, 1)
        XCTAssertEqual(eps[0].url, "https://cdn/a2.mp4")
    }

    /// "标题$id" 里 $ 之后整段都是集 id，可能带 |（实测有 jar 源如此）；截断后 play 拿不到地址
    func testEpisodeIDMayContainBars() {
        let vod = Vod(vod_id: 1, vod_name: "t",
                      vod_play_from: "官方",
                      vod_play_url: "第1集$https://v.example/a.html|name|official#第2集$abc|2")
        let eps = vod.episodes(group: "官方")
        XCTAssertEqual(eps.map(\.title), ["第1集", "第2集"])
        XCTAssertEqual(eps.map(\.url), ["https://v.example/a.html|name|official", "abc|2"])
    }

    func testEpisodesEmptyPlayUrl() {
        let vod = Vod(vod_id: 1, vod_name: "t")
        XCTAssertTrue(vod.episodes(group: "x").isEmpty)
        XCTAssertTrue(vod.playGroups.isEmpty)
    }

    // MARK: - HeaderParser

    func testHeaderParserSemicolon() {
        let h = HeaderParser.parse("User-Agent: okhttp/3.10.0;Referer: https://x.com/a b")
        XCTAssertEqual(h["User-Agent"], "okhttp/3.10.0")
        XCTAssertEqual(h["Referer"], "https://x.com/a b")
    }

    func testHeaderParserJSON() {
        let h = HeaderParser.parse("{\"User-Agent\": \"tv\", \"X-Token\": \"abc\"}")
        XCTAssertEqual(h["User-Agent"], "tv")
        XCTAssertEqual(h["X-Token"], "abc")
    }

    func testHeaderParserEmpty() {
        XCTAssertTrue(HeaderParser.parse(nil).isEmpty)
        XCTAssertTrue(HeaderParser.parse("  ").isEmpty)
    }

    // MARK: - 宽容解码

    func testTVBoxConfigLenientDecode() throws {
        let json = """
        {"sites": [{"name": "甲", "api": "https://a.com/api.php/provide/vod/", "type": 1}],
         "parses": [{"name": "p", "url": "https://p.com/x", "type": 1}]}
        """
        let cfg = try JSONDecoder().decode(TVBoxConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.sites.count, 1)
        XCTAssertEqual(cfg.sites[0].name, "甲")
        XCTAssertEqual(cfg.sites[0].type, 1)
        XCTAssertEqual(cfg.sites[0].searchable, 1)   // 缺省默认 1
        XCTAssertEqual(cfg.parses.count, 1)
        XCTAssertEqual(cfg.timeout, 15)               // 缺省默认 15
    }

    func testTVBoxConfigMissingSites() throws {
        let json = #"{"parses": []}"#
        let cfg = try JSONDecoder().decode(TVBoxConfig.self, from: Data(json.utf8))
        XCTAssertTrue(cfg.sites.isEmpty)
    }

    func testSiteKeyAndId() {
        let s1 = Site(key: "fty", name: "饭太硬", api: "https://a.com/")
        XCTAssertEqual(s1.id, "fty")
        let s2 = Site(name: "无key", api: "https://b.com/")
        XCTAssertEqual(s2.id, "无key|https://b.com/")
    }

    /// 源返回超出整数范围的数字时不能闪退
    func testHugeNumbersDoNotCrash() throws {
        let vod = try JSONDecoder().decode(Vod.self, from: Data(#"{"vod_id": 1e300, "vod_name": "片"}"#.utf8))
        XCTAssertEqual(vod.vod_id, 0)
        XCTAssertNil(LenientJSON.int(.number(-1e19)))
        XCTAssertEqual(LenientJSON.int(.number(2.9)), 2)
        XCTAssertEqual(JSONValue.number(1e19).stringValue, "10000000000000000000")
        XCTAssertEqual(JSONValue.number(42).stringValue, "42")
        XCTAssertEqual(JSONValue.number(2.5).stringValue, "2.5")
    }

    /// 续播位置记在第一条线路的同一集名下，所有线路共用，换线路才能接着看
    func testSameEpisodeOnAnotherLineSharesItsPosition() {
        func shared(_ lines: [[String]], line: Int, episode: Int) -> String {
            let vod = vod(lines), match = vod.sameEpisodeOnFirstLine(vod.episodes(group: "线路\(line)")[episode])
            return "\(match.group) \(match.title)"
        }
        XCTAssertEqual(shared([["第1集", "第2集"], ["第1集", "第2集"]], line: 2, episode: 1), "线路1 第2集")
        XCTAssertEqual(shared([["第1集", "第2集"], ["第1集", "第2集"]], line: 1, episode: 1), "线路1 第2集")
        // 倒序排列、又少一集的线路：位置对不上，要按集名
        XCTAssertEqual(shared([["第3集", "第2集", "第1集"], ["第2集", "第1集"]], line: 2, episode: 0), "线路1 第2集")
        // 电影各线路的叫法不同，但都只有一集
        XCTAssertEqual(shared([["正片"], ["HD中字"]], line: 2, episode: 0), "线路1 正片")
        // 认不出来就各记各的，不能接到别的集
        XCTAssertEqual(shared([["第3集", "第2集", "第1集"], ["02", "01"]], line: 2, episode: 0), "线路2 02")
    }

    private func vod(_ lines: [[String]]) -> Vod {
        Vod(vod_id: 1, vod_name: "片", vod_play_from: lines.indices.map { "线路\($0 + 1)" }.joined(separator: "$$$"),
            vod_play_url: lines.map { $0.map { "\($0)$http://x.example/\($0)" }.joined(separator: "#") }.joined(separator: "$$$"))
    }

    /// 换线路要放同一集。实测酷狗的榜单 MP3 有 200 首、MV 只有其中 111 首，按位置找没有一首是对的
    func testAnotherLinePlaysTheSameEpisode() {
        func same(_ line1: [String], _ line2: [String], episode: Int) -> String? {
            let vod = vod([line1, line2])
            return vod.sameEpisode(as: vod.episodes(group: "线路1")[episode], onLine: "线路2").map { "\($0.index) \($0.title)" }
        }
        XCTAssertEqual(same(["晴天", "夜曲", "稻香"], ["夜曲", "稻香"], episode: 1), "0 夜曲")
        XCTAssertNil(same(["晴天", "夜曲", "稻香"], ["夜曲", "稻香"], episode: 0), "那条线路没有这首歌，不能放成别的")
        XCTAssertEqual(same(["第1集", "第2集", "第3集"], ["第3集", "第2集", "第1集"], episode: 0), "2 第1集")
        XCTAssertNil(same(["第1集", "第2集", "第3集"], ["第1集", "第2集"], episode: 2), "还没更新到这一集")
        // 叫法不同时按位置
        XCTAssertEqual(same(["第1集", "第2集"], ["01", "02"], episode: 1), "1 02")
        XCTAssertEqual(same(["正片"], ["HD国语", "HD粤语"], episode: 0), "0 HD国语")
        XCTAssertEqual(same(["第1集", "第2集"], ["第1集", "大结局"], episode: 1), "1 大结局")
        // 两季连在一起，集名重复
        XCTAssertEqual(same(["第1集", "第2集", "第1集", "第2集"], ["第1集", "第2集", "第1集", "第2集"], episode: 2), "2 第1集")
    }

    /// 超过 16 位的数字 id 放进 Double 会丢掉末尾几位，详情就找不到了
    func testLongNumericIdKeepsAllDigits() throws {
        let vod = try JSONDecoder().decode(Vod.self, from: Data(#"{"vod_id": 1234567890123456789, "vod_name": "片"}"#.utf8))
        XCTAssertEqual(vod.displayId, "1234567890123456789")
        XCTAssertEqual(vod.vod_id, 1234567890123456789)

        let text = JSONValue(#"{"id": 1234567890123456789, "page": 1, "score": 8.5, "ok": true}"#)
        XCTAssertEqual(text.value(at: "id")?.stringValue, "1234567890123456789")
        XCTAssertEqual(text.value(at: "page"), .number(1))
        XCTAssertEqual(text.value(at: "score"), .number(8.5))
        XCTAssertEqual(text.value(at: "ok"), .bool(true))
    }

    /// 放完自动接着放哪一集。实测 872 份真实列表没有一份是倒序的，就按列表顺序
    func testEpisodeThatFollowsAutomatically() {
        func next(_ titles: [String], after index: Int) -> String? {
            Episode.following(index, in: titles.enumerated().map { Episode(title: $1, url: "u\($0)", group: "线路", index: $0) })?.title
        }
        XCTAssertEqual(next(["第1集", "第2集", "大结局"], after: 0), "第2集")
        XCTAssertEqual(next(["第1集", "第2集", "大结局"], after: 1), "大结局")
        XCTAssertNil(next(["第1集", "第2集", "大结局"], after: 2))
        XCTAssertNil(next(["正片"], after: 0))
        // 同一部片的不同版本，放完就停
        XCTAssertNil(next(["普通话", "粤语"], after: 0))
        // 很多项但没有编号的是专辑、花絮，接着放
        XCTAssertEqual(next(["晴天", "七里香", "夜曲", "稻香", "青花瓷", "彩虹"], after: 0), "七里香")
    }
}
