import Foundation
import XCTest

@testable import MoviePilot_TV

/// 播放列表、节目单和频道对应。样本取自常见的公开列表。
final class LiveTVSourceParsingTests: XCTestCase {
  nonisolated deinit {}

  private let base = URL(string: "http://example.test/list/tv.m3u")!

  private func channels(_ text: String) throws -> [LiveTVChannel] {
    try M3UPlaylistParser.parse(text, baseURL: base).channels
  }

  // MARK: 播放列表

  func testParsesAttributesAndMergesLinesOfSameChannel() throws {
    let playlist = try M3UPlaylistParser.parse(
      """
      #EXTM3U x-tvg-url="https://epg.test/e.xml,https://epg.test/b.xml.gz" catchup="append"
      #EXTINF:-1 tvg-name="CCTV1" tvg-logo="https://logo.test/1.png" group-title="央视频道",CCTV-1综合
      http://[2409:8087:8:21::18]:6610/1.m3u8?
      #EXTINF:-1 tvg-name="CCTV1" group-title="央视频道",CCTV-1 综合
      http://b.test/1.m3u8$备用
      #EXTINF:-1 group-title="地方",CCTV-1综合
      http://c.test/1.m3u8
      """, baseURL: base)

    XCTAssertEqual(playlist.guideURLs.map(\.absoluteString), ["https://epg.test/e.xml", "https://epg.test/b.xml.gz"])
    XCTAssertEqual(playlist.channels.map(\.groups), [["央视频道"], ["地方"]], "不同分组的同名频道分开")
    let channel = playlist.channels[0]
    XCTAssertEqual(channel.name, "CCTV-1综合")
    XCTAssertEqual(channel.logo?.absoluteString, "https://logo.test/1.png")
    XCTAssertEqual(channel.streams.map(\.url?.absoluteString), ["http://[2409:8087:8:21::18]:6610/1.m3u8?", "http://b.test/1.m3u8"])
    XCTAssertEqual([channel.streamTitle(at: 0), channel.streamTitle(at: 1)], ["线路 1", "备用"])
  }

  func testReadsRequestHeadersFromEveryPlace() throws {
    let channels = try channels(
      """
      #EXTM3U
      #EXTINF:-1 http-user-agent="Agent (KHTML, like Gecko)" group-title="Undefined",甲
      http://a.test/1.m3u8
      #EXTINF:-1,乙
      #EXTVLCOPT:http-referrer=http://ref.test/
      #EXTGRP:新闻
      http://a.test/2.m3u8|User-Agent=My%20TV&Origin=http://o.test
      """)
    XCTAssertEqual(channels[0].streams[0].headers, ["User-Agent": "Agent (KHTML, like Gecko)"])
    XCTAssertEqual(channels[0].groups, [], "没有分类的频道不显示 Undefined")
    XCTAssertEqual(
      channels[1].streams[0].headers,
      ["Referer": "http://ref.test/", "User-Agent": "My TV", "Origin": "http://o.test"])
    XCTAssertEqual(channels[1].streams[0].url?.absoluteString, "http://a.test/2.m3u8")
    XCTAssertEqual(channels[1].groups, ["新闻"])
  }

  func testHandlesRelativeAddressesCommasAndWindowsLineEndings() throws {
    let channels = try channels("#EXTM3U\r\n#EXTINF:-1 tvg-id=\"a\",体育, 高清\r\nlive/1.ts?a=1$2&b=3\r\n")
    XCTAssertEqual(channels[0].name, "体育, 高清")
    XCTAssertEqual(channels[0].streams[0].url?.absoluteString, "http://example.test/list/live/1.ts?a=1$2&b=3")
    XCTAssertNil(channels[0].streams[0].label, "参数里的 $ 不是线路名")
  }

  func testTimestampMarkerAndSignedURL() throws {
    let list = try channels("""
      #EXTM3U
      #EXTINF:-1 group-title="🕘️更新时间",2026-12-27 19:09:27
      https://a.test/1.m3u8
      #EXTINF:-1,央视
      https://a.test/1.m3u8?sign=abc$def&t=1
      #EXTINF:-1,卫视
      http://a.test/live.php?id=1$线路1
      #EXTINF:-1,损坏
      |
      #EXTINF:-1,无地址
      |User-Agent=TV
      #EXTINF:-1,本地
      file:///etc/test
      """)
    XCTAssertEqual(list.map(\.name), ["央视", "卫视"])
    XCTAssertEqual(list[0].streams.first?.url?.query, "sign=abc$def&t=1")
    XCTAssertEqual(list[1].streams.first?.url?.absoluteString, "http://a.test/live.php?id=1")
    XCTAssertEqual(list[1].streams.first?.label, "线路1", "带参数的地址后面也常写线路名")
  }

  func testRelativeResourcesAndSignedStreams() throws {
    let playlist = try M3UPlaylistParser.parse("""
      #EXTM3U x-tvg-url="/epg.xml,guide.xml.gz,file:///bad,epg.test/xml"
      #EXTINF:-1 tvg-logo="logos/one.png",台一
      stream$hd.m3u8
      #EXTINF:-1,台一
      stream$hd.m3u8|Cookie=session
      #EXTINF:-1 catchup="append" catchup-source="?start={utc}",台一
      stream$hd.m3u8
      #EXTINF:-1 tvg-logo="file:///bad",!!!
      /stream?sign=abc$123
      #EXTINF:-1,???
      /second.m3u8$HD
      """, baseURL: base)
    XCTAssertEqual(playlist.guideURLs.map(\.absoluteString), [
      "http://example.test/epg.xml", "http://example.test/list/guide.xml.gz", "http://epg.test/xml",
    ])
    XCTAssertEqual(playlist.channels.map(\.name), ["台一", "!!!", "???"])
    let first = try XCTUnwrap(playlist.channels.first)
    XCTAssertEqual(first.logo?.absoluteString, "http://example.test/list/logos/one.png")
    XCTAssertEqual(first.streams.count, 3)
    XCTAssertEqual(first.streams.first?.url?.lastPathComponent, "stream$hd.m3u8")
    XCTAssertNil(playlist.channels[1].logo)
    XCTAssertEqual(playlist.channels[2].streams.first?.label, "HD")
    XCTAssertEqual(playlist.channels[1].streams.first?.url?.query, "sign=abc$123")
  }

  @MainActor
  func testReplaySendsCookieOnlyToSameOrigin() async throws {
    let program = LiveTVProgram(
      title: "新闻", subtitle: nil, overview: nil, category: nil,
      start: Date().addingTimeInterval(-500), end: Date().addingTimeInterval(-30))
    func file(_ host: String) throws -> LiveTVFile {
      let channel = try channels("""
        #EXTM3U
        #EXTINF:-1 catchup="default" catchup-source="\(host)/archive/{utc}",央视频道
        https://live.test/live.m3u8|Cookie=session&User-Agent=TV
        """)[0]
      return try LiveTVFile.replay(of: program, on: channel, id: "test")
    }
    for host in ["https://live.test", "https://other.test", "http://live.test"] {
      let connection = try XCTUnwrap(try file(host).connection as? LiveTVFileConnection)
      let stream = try await connection.prepareStream(for: connection.file, version: .automatic)
      XCTAssertTrue(stream.primary.payload.isM3UReplay)
      XCTAssertFalse(stream.primary.payload.supportsNetworkReadAhead)
      XCTAssertEqual(stream.primary.payload.headers, connection.headers)
      XCTAssertEqual(connection.headers["User-Agent"], "TV")
      XCTAssertEqual(connection.headers["Cookie"], host == "https://live.test" ? "session" : nil)
    }
    XCTAssertThrowsError(try file("file://"))
  }

  func testDecodesGBKPlaylist() throws {
    let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    let data = try XCTUnwrap("#EXTM3U\n#EXTINF:-1,湖南卫视\nhttp://a.test/1".data(using: encoding))
    XCTAssertEqual(try M3UPlaylistParser.parse(data, baseURL: base).channels.map(\.name), ["湖南卫视"])
  }

  func testExplainsWhyAddressIsNotAPlaylist() {
    func error(_ text: String) -> LiveTVSourceError? {
      do { _ = try channels(text); return nil } catch { return error as? LiveTVSourceError }
    }
    XCTAssertEqual(error("<html></html>"), .notPlaylist)
    XCTAssertEqual(error("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n1.ts"), .singleStream)
    XCTAssertEqual(error("#EXTM3U\n"), .emptyPlaylist)
  }

  func testSourceAddressFillsInMissingScheme() {
    XCTAssertEqual(LiveTVPlaylistAddress.url(from: " 192.168.1.2:8080/tv.m3u ")?.absoluteString, "http://192.168.1.2:8080/tv.m3u")
    XCTAssertNil(LiveTVPlaylistAddress.url(from: "ftp://a.test/tv.m3u"))
    XCTAssertNil(LiveTVPlaylistAddress.url(from: "  "))
  }

  // MARK: 频道对应

  private func match(_ name: String, id: String? = nil, tvgName: String? = nil, guide: [(String, String)]) -> String? {
    let channel = LiveTVChannel(
      id: "x", name: name, groups: [], logo: nil, guideID: id, guideName: tvgName, streams: [])
    return LiveTVGuideMatcher(channels: [channel])
      .matches(in: guide.map { LiveTVGuideChannel(id: $0.0, names: [$0.1]) })["x"]
  }

  func testMatchesDifferentSpellingsOfSameChannel() {
    let guide = [("1", "CCTV1"), ("5", "CCTV5"), ("5p", "CCTV5+"), ("4k", "CCTV4K"), ("4", "CCTV4"), ("hn", "湖南卫视")]
    XCTAssertEqual(match("CCTV-1综合", guide: guide), "1")
    XCTAssertEqual(match("CCTV-01 HD", guide: guide), "1")
    XCTAssertEqual(match("CCTV-5 Plus", guide: guide), "5p")
    XCTAssertEqual(match("CCTV-4K", guide: guide), "4k")
    XCTAssertEqual(match("CCTV-4中文国际", guide: guide), "4")
    XCTAssertEqual(match("湖南衛視 (1080p)", guide: guide), "hn")
    XCTAssertEqual(match("湖南卫视高清", guide: guide), "hn")
    XCTAssertNil(match("湖南都市", guide: guide))
  }

  func testSearchIgnoresCaseSpacingAndTraditionalCharacters() {
    func finds(_ query: String, _ name: String) -> Bool {
      LiveTVNameMatching.searchKey(for: name).contains(LiveTVNameMatching.searchKey(for: query))
    }
    XCTAssertTrue(finds("cctv1", "CCTV-1 综合"))
    XCTAssertTrue(finds("CCTV 5+", "cctv5＋"))
    XCTAssertTrue(finds("凤凰", "鳳凰中文"))
    XCTAssertFalse(finds("湖南", "湖北卫视"))
  }

  func testChannelNumberBeatsWrongGuideName() {
    let guide = [("CCTV5", "CCTV5"), ("CCTV5+", "CCTV5+")]
    XCTAssertEqual(match("CCTV-5+体育赛事", tvgName: "CCTV5", guide: guide), "CCTV5+")
  }

  func testGuideUnderOtherChannelNames() {
    XCTAssertEqual(match("CETV-1", guide: [("73", "中国教育1台")]), "73")
    XCTAssertEqual(match("海南卫视", guide: [("37", "旅游卫视")]), "37")
  }

  func testGuideIDIgnoresQualitySuffix() {
    XCTAssertEqual(
      match("Ningxia TV", id: "NingxiaTV.cn@SD", guide: [("NingxiaTV.cn", "宁夏卫视")]), "NingxiaTV.cn")
  }

  // MARK: 节目单

  private func write(_ data: Data) throws -> URL {
    let file = FileManager.default.temporaryDirectory.appending(path: "livetv-test-\(UUID().uuidString)")
    try data.write(to: file)
    addTeardownBlock { try? FileManager.default.removeItem(at: file) }
    return file
  }

  private func date(_ text: String) throws -> Date { try XCTUnwrap(XMLTVGuideParser.date(text)) }

  func testDates() throws {
    XCTAssertEqual(try date("20261225190000 +0800"), try date("20261225110000"))
    XCTAssertEqual(try date("202612251100 -0330"), try date("20261225143000 +0000"))
    XCTAssertEqual(try date("20240229000000 +0000").timeIntervalSince1970, 1_709_164_800)
    XCTAssertEqual(try date("20261225190000 +08"), try date("20261225110000"))
    for invalid in ["2026-12-25", "20260229000000", "20261225240000", "20261225116000", "20261225110060",
      "20261225110000 +0860", "20261225110000 +24"] {
      XCTAssertNil(XMLTVGuideParser.date(invalid), invalid)
    }
  }

  func testMissingStopAcrossBothWindowEdges() throws {
    let file = try write(Data("""
      <tv>
      <programme channel="1" start="20261225200000"><title>晚间</title></programme>
      <programme channel="1" start="20261225080000"><title>长节目</title></programme>
      <programme channel="1" start="20261225190000"><title>新闻</title></programme>
      <programme channel="1" start="20261225070000"><title>更早</title></programme>
      <programme channel="2" start="20261225070000"><title>已过期</title></programme>
      <programme channel="2" start="20261225080000" stop="20261225090000"><title>已结束</title></programme>
      <programme channel="2" start="20261225190000"><title>下一个</title></programme>
      </tv>
      """.utf8))
    let window = try date("20261225120000")..<date("20261225193000")
    let guide = try XMLTVGuideParser.parse(contentsOf: file, window: window) { _ in true }
    XCTAssertEqual(guide.programs["1"]?.map(\.title), ["长节目", "新闻"])
    XCTAssertEqual(guide.programs["1"]?.last?.end, try date("20261225200000"))
    XCTAssertTrue(guide.programs["2", default: []].isEmpty)
  }

  func testGuideKeepsWantedProgramsAndPrefersChinese() throws {
    let file = try write(Data(
      """
      <tv>
      <channel id="1"><display-name>CCTV1</display-name></channel>
      <programme channel="1" start="20261225200000 +0800" stop="20261225210000 +0800">
        <title lang="en">Drama</title><title lang="zh">电视剧</title><desc>第 &amp; 集</desc><category>剧集</category>
      </programme>
      <programme channel="1" start="20261225190000 +0800"><title>新闻联播</title></programme>
      <programme channel="1" start="20261220190000 +0800" stop="20261220193000 +0800"><title>早就播完</title></programme>
      <channel id="2"><display-name>没有这个频道</display-name></channel>
      <programme channel="2" start="20261225190000 +0800" stop="20261225193000 +0800"><title>用不上</title></programme>
      </tv>
      """.utf8))
    let channel = LiveTVChannel(
      id: "x", name: "CCTV-1综合", groups: [], logo: nil, guideID: nil, guideName: nil, streams: [])
    let programs = try LiveTVLoader.programs(in: file, for: [channel], now: date("20261225191000 +0800"))

    XCTAssertEqual(Array(programs.keys), ["x"])
    XCTAssertEqual(programs["x"]?.map(\.title), ["新闻联播", "电视剧"])
    XCTAssertEqual(programs["x"]?.first?.end, try date("20261225200000 +0800"), "没写结束时间的到下一个节目为止")
    XCTAssertEqual(programs["x"]?.last?.overview, "第 & 集")
  }

  // MARK: 回看

  func testBuildsReplayAddresses() throws {
    let channels = try channels(
      """
      #EXTM3U catchup="append" catchup-days="3" catchup-source="?playseek=${(b)yyyyMMddHHmmss}-${(e)yyyyMMddHHmmss}"
      #EXTINF:-1,甲
      http://a.test/1.m3u8
      #EXTINF:-1,乙
      http://a.test/2.m3u8?token=x
      #EXTINF:-1 catchup="default" catchup-days="30" catchup-source="http://b.test/${start}/{utcend}/{duration}?b=${(b)yyyyMMddHHmmss|utc}",丙
      http://a.test/3.m3u8
      #EXTINF:-1 catchup="shift",丁
      http://a.test/4.m3u8
      #EXTINF:-1 catchup="disabled",戊
      http://a.test/5.m3u8
      #EXTINF:-1 catchup-source="?x={unknown}",己
      http://a.test/6.m3u8
      """)
    let program = LiveTVProgram(
      title: "新闻联播", subtitle: nil, overview: nil, category: nil,
      start: try date("20261225190000 +0800"), end: try date("20261225193000 +0800"))
    func address(_ index: Int, now: String) throws -> String? {
      try channels[index].replay.flatMap { try $0.rule.url(for: program, liveURL: $0.url, now: date(now)) }?.absoluteString
    }
    let later = "20261226190000 +0800"
    XCTAssertEqual(try address(0, now: later), "http://a.test/1.m3u8?playseek=20261225190000-20261225193000")
    XCTAssertEqual(try address(1, now: later), "http://a.test/2.m3u8?token=x&playseek=20261225190000-20261225193000")
    XCTAssertEqual(try address(2, now: later), "http://b.test/1798196400/1798198200/1800?b=20261225110000")
    XCTAssertEqual(try address(3, now: later), "http://a.test/4.m3u8?utc=1798196400&lutc=1798282800")
    XCTAssertNil(channels[4].replay)
    XCTAssertNil(channels[5].replay, "认不出的占位符不能原样发出去")

    XCTAssertEqual(
      try address(0, now: "20261225191000 +0800"), "http://a.test/1.m3u8?playseek=20261225190000-20261225191000",
      "正在播的节目只能看到现在")
    XCTAssertNil(try address(0, now: "20261225185900 +0800"), "还没开始")
    XCTAssertNil(try address(0, now: "20261229190000 +0800"), "过了保留的天数")
    XCTAssertEqual(channels[2].replay?.rule.days, 7, "节目单最多往前留 7 天")
  }

  func testGuideKeepsPastProgramsOnlyForReplayableChannels() throws {
    let channels = try channels(
      """
      #EXTM3U
      #EXTINF:-1 catchup="append" catchup-days="2" catchup-source="?s={utc}",甲
      http://a.test/1.m3u8
      #EXTINF:-1,乙
      http://a.test/2.m3u8
      """)
    let programs = ["甲", "乙"].flatMap { name in
      ["20261222190000", "20261224190000", "20261225190000"].map {
        "<programme channel=\"\(name)\" start=\"\($0) +0800\" stop=\"\($0.prefix(8))200000 +0800\"><title>\($0)</title></programme>"
      }
    }
    let file = try write(Data("<tv>\(programs.joined())</tv>".utf8))
    let guide = try LiveTVLoader.programs(in: file, for: channels, now: date("20261225193000 +0800"))
    XCTAssertEqual(guide[channels[0].id]?.map(\.title), ["20261224190000", "20261225190000"])
    XCTAssertEqual(guide[channels[1].id]?.map(\.title), ["20261225190000"])
  }

  func testDamagedGuideKeepsWhatWasRead() throws {
    let good = """
      <tv><programme channel="CCTV1" start="20261225190000 +0800" stop="20261225193000 +0800"><title>新闻联播</title></programme>
      """
    let window = try date("20261225000000 +0800")..<date("20261226000000 +0800")
    let guide = try XMLTVGuideParser.parse(contentsOf: write(Data((good + "<a> & </b>").utf8)), window: window) { _ in true }
    XCTAssertEqual(guide.programs["CCTV1"]?.count, 1)
    XCTAssertThrowsError(
      try XMLTVGuideParser.parse(contentsOf: write(Data("<html><p></html>".utf8)), window: window) { _ in true })
  }

  func testLargeGzipGuideAndTruncatedTrailer() throws {
    let packed = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAA/+3BAQ0AAADCoKzvX8IeDigAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAPgxX/JO9OCTBAA="))
    let file = try write(packed)
    let xml = try LiveTVDownload.unpackingIfNeeded(file)
    defer { try? FileManager.default.removeItem(at: xml) }
    XCTAssertEqual(try Data(contentsOf: xml), Data(repeating: 97, count: 300_000))
    let truncated = try write(packed.dropLast(6))
    XCTAssertThrowsError(try LiveTVDownload.unpackingIfNeeded(truncated))
  }

  func testUnpacksGzippedGuide() throws {
    let packed = try write(XCTUnwrap(Data(base64Encoded: "H4sICAAAAAAC/2UueG1sALOxr8jNUShLLSrOzM+zVTLUM1BSSM1Lzk/JzEu3VQoNcdO1ULK347IpKbOzSc5IzMtLzVHITAEqVLKzScksLshJrNTNS8xNtXN2DgkztNFHEbPRh2qxsykoyk8vSszNTVWACoGMUCguSSwqsVUyMjAyMzQyMjW0NAACBW0DCwMDkGR+AbKcMULOzqYksyQn1e7ZtA0vp+9+0Tjl2aS1NvoQMRt9uF1ANtDdACjWHEnjAAAA")))
    let unpacked = try LiveTVDownload.unpackingIfNeeded(packed)
    defer { try? FileManager.default.removeItem(at: unpacked) }
    XCTAssertNotEqual(unpacked, packed)
    XCTAssertTrue(try String(contentsOf: unpacked, encoding: .utf8).hasSuffix("</tv>"))
    let plain = try write(Data("<tv></tv>".utf8))
    XCTAssertEqual(try LiveTVDownload.unpackingIfNeeded(plain), plain)
  }
}
