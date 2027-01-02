import AetherEngine
import Foundation
import Network
import XCTest
import os

@testable import MoviePilot_TV

nonisolated final class BluRayPlaybackTests: XCTestCase {}

@MainActor
extension BluRayPlaybackTests {
  static func sampleDiscFiles() throws -> [String: DiscEntry] {
    // 复用项目的双节目合成盘。以下四段是该固定 UDF 样本的文件区间，不解析用户的光盘镜像。
    let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "disc-selection", withExtension: "deflate"))
    let image = try XCTUnwrap(NSData(contentsOf: url)).decompressed(using: .zlib) as Data
    XCTAssertEqual(image.count, 1_724_416)
    var files = [String: DiscEntry]()
    for (path, offset, count) in [
      ("bdmv/playlist/00001.mpls", 585728, 118), ("bdmv/playlist/00002.mpls", 587776, 118),
      ("bdmv/stream/00001.m2ts", 589824, 405504), ("bdmv/stream/00002.m2ts", 995328, 202752)
    ] {
      let file = DiscFileItem(storage: "local", path: "/sample/" + path, type: "file",
        name: (path as NSString).lastPathComponent, size: Int64(count))
      files[path] = DiscEntry(file: file, bytes: image.subdata(in: offset..<(offset + count)))
    }
    return files
  }

  func testDiscEpisodeOpensSecondPlaylistFromFolderWithAetherEngine() async throws {
    var files = try Self.sampleDiscFiles()
    let snapshot = DiscSnapshot(files: files, lifetime: DiscLifetime()) { _, _ in throw DiscError.interrupted }
    let directory = MoviePilotDiscDirectoryReader(snapshot)
    defer { directory.close() }
    let first = try AetherEngine.probe(source: .custom(directory))
    XCTAssertEqual(first.discTitles.count, 2)
    let range = try XCTUnwrap(DiscEpisodeRange.parse("S01E05-E06", season: 1))
    let selector = DiscEpisodeSelector(number: 6, range: range, runtime: 18)
    XCTAssertNil(selector.automatic(first.discTitles, complete: first.discPlaylistInventory?.isComplete == true))
    let picked = try XCTUnwrap(first.discTitles.first { $0.playlist?.lowercased() == "00002.mpls" })
    XCTAssertNotEqual(first.selectedDiscTitleID, picked.id)
    XCTAssertEqual(picked.playlist?.lowercased(), "00002.mpls")
    let fingerprint = await DiscMemory.fingerprint(snapshot)
    let resume = DiscHomeBookmark.Selection(partition: "account", key: "episode", playlist: try XCTUnwrap(picked.playlist),
      timeline: snapshot.timeline(fingerprint: fingerprint, playlist: picked.playlist), bookmark: Data())
    let restored = try snapshot.resumedTitle(resume, in: first.discTitles.reversed(), fingerprint: fingerprint)
    XCTAssertEqual(restored.id, picked.id)
    XCTAssertThrowsError(try snapshot.resumedTitle(resume, in: first.discTitles.filter { $0.id != picked.id },
      fingerprint: fingerprint))
    XCTAssertThrowsError(try snapshot.resumedTitle(resume, in: first.discTitles + [picked], fingerprint: fingerprint))
    XCTAssertThrowsError(try snapshot.resumedTitle(resume, in: first.discTitles, fingerprint: Data())) {
      XCTAssertEqual($0 as? DiscError, .changed)
    }
    let next = MoviePilotDiscDirectoryReader(snapshot)
    defer { next.close() }
    let second = try AetherEngine.probe(source: .custom(next), discTitleID: restored.id)
    XCTAssertEqual(second.selectedDiscTitleID, picked.id)
    XCTAssertEqual(picked.durationSeconds, 12, accuracy: 0.01)
    XCTAssertEqual(picked.clips.map(\.clipID), ["00002"])

    // 给同一份合成盘增加一条依次播放两个节目的 Play All，验证引擎输出可以闭合分集顺序。
    let a = try XCTUnwrap(files["bdmv/playlist/00001.mpls"]?.bytes)
    let b = try XCTUnwrap(files["bdmv/playlist/00002.mpls"]?.bytes)
    var all = Data(a.prefix(84))
    all.append(b[50..<84])
    all.append(a.dropFirst(84))
    all[15] = 118 // 章节区起点
    all[43] = 74  // 列表长度
    all[47] = 2   // PlayItem 数量
    let file = DiscFileItem(storage: "local", path: "/sample/bdmv/playlist/00800.mpls", type: "file",
      name: "00800.mpls", size: Int64(all.count))
    files["bdmv/playlist/00800.mpls"] = DiscEntry(file: file, bytes: all)
    let joined = MoviePilotDiscDirectoryReader(DiscSnapshot(files: files, lifetime: DiscLifetime()) { _, _ in
      throw DiscError.interrupted
    })
    defer { joined.close() }
    let scan = try AetherEngine.probe(source: .custom(joined))
    let automatic = try XCTUnwrap(selector.automatic(scan.discTitles, complete: scan.discPlaylistInventory?.isComplete == true))
    XCTAssertEqual(automatic.playlist, picked.playlist)
    XCTAssertEqual(automatic.clips, picked.clips)
  }

  func testDiscHintsIgnoreOrdinaryFilesAndKeepOnlyUnverifiedSeasonCandidates() throws {
    let first = try JSONDecoder().decode(DiscHistory.Page.self, from: Data(#"""
      {"total":2,"list":[{"id":1,"type":"电影","status":true,"dest_storage":"local","dest":"/films/foo.mkv"}]}
      """#.utf8))
    let next = try JSONDecoder().decode(DiscHistory.Page.self, from: Data(#"""
      {"total":2,"list":[{"id":2,"type":"电视剧","media_source":"themoviedb","media_id":"42","status":true,
      "seasons":"S04","episodes":"E16-E19","dest_storage":"local","dest":"/TV/Example/Season 04/S04E16-E19/"}]}
      """#.utf8))
    let records = (first.list + next.list).compactMap(DiscSearchStore.Record.init)
    XCTAssertEqual(records.count, 1)
    let media = MediaInfo(tmdb_id: 42, source: "themoviedb", media_id: "42", title: "Example", type: "电视剧")
    let record = try XCTUnwrap(records.first)
    let work = try XCTUnwrap(DiscWork(media, season: 4))
    let entry = try XCTUnwrap(record.entry(for: work))
    XCTAssertFalse(entry.verified)
    XCTAssertEqual(entry.range?.numbers, [16, 17, 18, 19])
    XCTAssertNil(record.entry(for: try XCTUnwrap(DiscWork(media, season: 3))))
    XCTAssertNil(record.entry(for: try XCTUnwrap(DiscWork(media, season: 4, group: "alternate"))))
    let inventory = DiscInventory(work: work, entries: [entry], partial: false)
    let episode = MoviePilotEpisode(TmdbEpisode(id: 433, episodeNumber: 17), season: 4, index: 16)
    XCTAssertEqual(inventory.candidates(for: episode), [entry])
    XCTAssertFalse(inventory.candidates(for: episode).contains(where: \.verified))
  }

  func testDiscNumberIsNotASeason() {
    for name in ["第2碟", "第2盘", "第2集", "第2", "第 2 碟"] {
      XCTAssertNil(DiscEpisodeRange.seasonNumber(name), name)
      XCTAssertEqual(DiscEpisodeRange.seasonNumber("Season 01/" + name), 1, name)
    }
    XCTAssertEqual(DiscEpisodeRange.seasonNumber("第 4 季/第2盘"), 4)
    XCTAssertEqual(DiscEpisodeRange.seasonNumber("S04E16-E19"), 4)
  }

  func testKodiPlayAllUsesClipRangesInsteadOfDurationOrPlaylistOrder() throws {
    func clip(_ id: String, _ offset: UInt64 = 0, condition: Int = 1) -> DiscClipInfo {
      DiscClipInfo(clipID: id, inTicks: offset, outTicks: offset + 100, stcID: 1, connectionCondition: condition)
    }
    func title(_ id: Int, _ name: String, _ duration: Double, _ clips: [DiscClipInfo]) -> TitleInfo {
      TitleInfo(id: id, name: name, durationSeconds: duration, chapterCount: 2, playlist: name, clips: clips)
    }
    let all = title(0, "00800.mpls", 5400, [clip("00002"), clip("00001", 100, condition: 5)])
    let second = title(1, "00001.mpls", 2800, [clip("00001", 100)])
    let first = title(2, "00009.mpls", 2600, [clip("00002")])
    let bonus = title(3, "00004.mpls", 300, [clip("00001")])
    let range = try XCTUnwrap(DiscEpisodeRange.parse("Show.S01E05-E06", season: 1))
    let selection = DiscEpisodeSelector(number: 6, range: range, runtime: 2700)
    let titles = [all, second, first, bonus]
    XCTAssertEqual(selection.ranked(titles).map(\.id), [second.id, first.id, bonus.id, all.id])
    XCTAssertEqual(selection.automatic(titles, complete: true), second)
    XCTAssertEqual(DiscEpisodeSelector(number: 5, range: range, runtime: nil).automatic(titles, complete: true), first)
    XCTAssertNil(selection.automatic(titles, complete: false))
    XCTAssertNil(selection.automatic([all], complete: true))
    XCTAssertNil(DiscEpisodeSelector(number: 6, range: nil, runtime: 2700).automatic(titles, complete: true))
    XCTAssertNil(selection.automatic(titles + [title(4, "00801.mpls", 5400, second.clips + first.clips)], complete: true))
    XCTAssertNil(selection.automatic([first, second], complete: true))
    XCTAssertNil(selection.automatic([second, title(5, "00002.mpls", 2650, first.clips)], complete: true),
      "仅有连续的播放列表编号不能证明分集顺序")
  }

  func testPlayAllRejectsOpeningAsEpisodeAndSingleFeatureDoesNotPickShorterBonus() throws {
    func title(_ id: Int, _ seconds: Double, _ clips: [String]) -> TitleInfo {
      TitleInfo(id: id, name: "program", durationSeconds: seconds, chapterCount: 1, playlist: "\(id).mpls",
        clips: clips.map { DiscClipInfo(clipID: $0, inTicks: 0, outTicks: 45000, stcID: 0, connectionCondition: 1) })
    }
    let pair = try XCTUnwrap(DiscEpisodeRange(season: 1, numbers: [1, 2]))
    let body = title(1, 1350, ["00002"])
    let misleading = [title(0, 90, ["00001"]), body, title(2, 1440, ["00001", "00002"])]
    var selector = DiscEpisodeSelector(number: 2, range: pair, runtime: 1440)
    XCTAssertNil(selector.automatic(misleading, complete: true))
    XCTAssertNil(DiscEpisodeSelector(number: 2, range: pair, runtime: nil).automatic(misleading, complete: true))
    XCTAssertNil(DiscEpisodeSelector(number: 1, range: pair, runtime: 90).automatic(misleading, complete: true))
    selector.runtimes = [1: 90, 2: 1350]
    XCTAssertEqual(selector.automatic(misleading, complete: true), body)
    let single = DiscEpisodeSelector(number: 1, range: DiscEpisodeRange(season: 1, numbers: [1]), runtime: 2700)
    XCTAssertNil(single.automatic([title(1, 3600, ["00001"]), title(2, 2400, ["00002"])], complete: true))
  }

  func testShortChineseTitlesAndNumberedCategoriesKeepDistinctMatches() async throws {
    let query = DiscNFOQuery(ids: [:], titles: ["三体", "沙丘", "庆余年", "It"], year: nil)
    let paths = ["三体4K", "沙丘蓝光原盘", "庆余年第一季", "三体人", "Items", "1080P", "4K", "3D", "2026"]
      .compactMap { DiscPath("/movies/" + $0) }
    let ranked = try await query.ranked(paths)
    XCTAssertEqual(Set(ranked.movies.map(\.name)), ["三体4K", "沙丘蓝光原盘", "庆余年第一季"])
    XCTAssertTrue(Set(["1080P", "4K", "3D"]).isSubset(of: Set(ranked.categories.map(\.name))))
    XCTAssertFalse(ranked.categories.contains { $0.name == "2026" })
  }

  func testCombinedDiscUsesMatchedEpisodeInFileOrderWithoutInventingNextEpisode() throws {
    let ids = [916, 317, 118, 219]
    let path = "/library/Show/Season 04/S04E16-E19"
    let file = ServerMediaItem(id: "combined", kind: .episode, seasonNumber: 4, episodeNumber: 16,
      episodeNumberEnd: 19, path: path, seriesID: "s1")
    let record = EpisodeTransferRecord(mediaID: "100", seasons: "S04", episodes: "E16-E19",
      episodeGroup: "split", path: path)
    let native = ids.enumerated().map { TmdbEpisode(id: $0.element, episodeNumber: 16 + $0.offset, seasonNumber: 1) }
    let index = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [file],
      lists: [.init(episodeGroup: "split", season: 4): native], records: [record])
    let coverage = index.coverage(of: file)
    XCTAssertEqual(coverage.ids, Set(ids))
    let titles = (0..<4).map { i in
      TitleInfo(id: i, name: "episode", durationSeconds: 1440, chapterCount: 1, playlist: "0000\(i).mpls",
        clips: [DiscClipInfo(clipID: "0000\(i)", inTicks: 0, outTicks: 1440 * 45000, stcID: 0, connectionCondition: 1)])
    }
    let all = TitleInfo(id: 4, name: "all", durationSeconds: 5760, chapterCount: 4, playlist: "00004.mpls",
      clips: titles.flatMap(\.clips))
    let media = MediaInfo(tmdb_id: 100, title: "Show", type: "电视剧")
    for group: String? in [nil, "split"] {
      let context = try XCTUnwrap(EpisodePlaybackContext(media: media, episodeGroup: group, seasons: [1, 4], libraryItem: nil))
      let list = group == nil
        ? MoviePilotEpisode.list(ids.enumerated().map { TmdbEpisode(id: $0.element, episodeNumber: 82 + $0.offset) }, season: 1)
        : MoviePilotEpisode.list(native, season: 4)
      let queued = QueuedEpisode(context: context, episode: list[2], seasonEpisodes: list, coverage: coverage)
      let position = try XCTUnwrap(DiscEpisodeSelector.server(file, name: nil, path: DiscPath(path),
        queued: queued, fromQueue: false))
      XCTAssertEqual(position.list, EpisodeListKey(episodeGroup: "split", season: 4))
      XCTAssertEqual(position.selector.number, 18)
      XCTAssertEqual(position.selector.automatic([all] + titles.reversed(), complete: true)?.id, 2)
      XCTAssertEqual(position.selector.queueRange != nil, group == "split")
      if group == nil {
        var unknown = queued
        unknown.coverage.numbering = nil
        let unresolved = try XCTUnwrap(DiscEpisodeSelector.server(file, name: nil, path: DiscPath(path),
          queued: unknown, fromQueue: false))
        XCTAssertNil(unresolved.selector.automatic([all] + titles, complete: true))
        XCTAssertNil(unresolved.selector.queueRange)
      }
    }
  }

  func testDiscDirectorySearchAndVerificationAgreeOnMoviePilotTags() async throws {
    let query = DiscNFOQuery(ids: ["tmdb": "42"], titles: [], year: nil)
    for tag in ["[tmdbid=42]", "{tmdbid-42}", "(TMDBID= 42 )", "[tmdb-42]", "{tmdb=42}", "(tmdb-42)", "{[tmdbid=42;s=1]}"] {
      let good = try XCTUnwrap(DiscPath("/movies/DISC1 " + tag))
      let bad = try XCTUnwrap(DiscPath("/movies/DISC1 " + tag.replacingOccurrences(of: "42", with: "99")))
      XCTAssertEqual(query.directoryID(good.name), true, tag)
      XCTAssertNil(query.directoryID(bad.name), tag)
      let ranked = try await query.ranked([bad, good])
      XCTAssertEqual(ranked.movies, [good])
    }
    XCTAssertNil(query.directoryID("Film {tmdb-42} [tmdbid=99]"))
    XCTAssertEqual(query.directoryID("Film [tmdbid=0]"), false)
    XCTAssertEqual(query.directoryID("Film tmdb42"), false)
    let series = DiscNFOQuery(ids: ["tmdb": "42"], titles: [], year: "2016", season: 4)
    XCTAssertNil(series.directoryID("Show (2026) [tmdbid=42]"))
    XCTAssertNil(series.directoryID("Season 04 (2026) [tmdbid=99]"))
    XCTAssertEqual(series.directoryID("S04E05-E06 (2026)"), false)
    XCTAssertEqual(series.directoryID("DISC1 (2026)"), false)
  }

  func testNFOIgnoresInvalidIDWithoutHidingOtherEvidence() async throws {
    for body in ["<imdbid>0</imdbid><tmdbid>99</tmdbid>", "<tmdbid>99</tmdbid><imdbid>bogus</imdbid>",
      "<tmdbid>0</tmdbid><tmdbid>99</tmdbid>"] {
      let movie = try XCTUnwrap(LocalNFO.parse(Data("<movie>\(body)</movie>".utf8)))
      XCTAssertEqual(movie.ids, ["tmdb": "99"])
    }
    let clash = Data("<movie><tmdbid>42</tmdbid><imdbid>0</imdbid><tmdbid>99</tmdbid></movie>".utf8)
    guard case .conflictingIDs = await LocalNFO.inspect(clash, kind: .movie) else { return XCTFail("不能忽略有效编号之间的冲突") }
  }

  func testFolderIDsSeasonsAndOptionalSeriesNFOAreIndependent() async throws {
    let query = DiscNFOQuery(ids: ["tmdb": "42"], titles: ["Show"], year: "2021")
    XCTAssertEqual(query.directoryID("Show (2021) {tmdb-42}"), true)
    XCTAssertEqual(query.directoryID("Show (2021)"), false)
    XCTAssertNil(query.directoryID("Show (2021) {tmdb-421}"))
    XCTAssertNil(query.directoryID("Show (2020)"))
    XCTAssertNil(DiscEpisodeRange.parse("DISC 2", season: 1))
    XCTAssertNil(DiscEpisodeRange.parse("S02E05-E06", season: 1))
    XCTAssertNil(DiscEpisodeRange.parse("S01E06-E05", season: 1))
    XCTAssertNil(DiscEpisodeRange.parse("S01E01-E9999", season: 1))
    XCTAssertEqual(DiscEpisodeRange.seasonNumber("第02季"), 2)
    XCTAssertEqual(DiscEpisodeRange.seasonNumber("Season 01"), 1)
    XCTAssertEqual(DiscEpisodeRange.parse("S01E09-E10", season: 1)?.numbers, [9, 10])
    let bytes = Data(#"<tvshow><title>Show</title><uniqueid type="tmdb">42</uniqueid><actor><tmdbid>5</tmdbid></actor></tvshow>"#.utf8)
    XCTAssertNil(LocalNFO.parse(bytes))
    XCTAssertTrue(query.matches(try XCTUnwrap(LocalNFO.parse(bytes, kind: .series))))
    for field in [#""/media/Shows""#, #"["/media/Shows",null,"../bad"]"#] {
      let data = Data(#"{"id":"1","name":"剧集","type":"电视剧","path":\#(field)}"#.utf8)
      let library = try JSONDecoder().decode(MediaServerLibrary.self, from: data)
      XCTAssertEqual(library.storageHints.map(\.value), ["/media/Shows"])
    }
  }

  func testDiscSearchAutomaticModeShowsCurrentResult() {
    let modes = PlaybackPreferences.DiscSearchMode.allCases
    XCTAssertEqual(modes.map { $0.title(automaticIsOn: true) }, ["开", "关", "自动（开）"])
    XCTAssertEqual(modes.map { $0.title(automaticIsOn: false) }, ["开", "关", "自动（关）"])
  }

  func testDiscQueueRequiresVerifiedEpisodeRange() throws {
    let series = MediaInfo(tmdb_id: 42, source: "themoviedb", media_id: "42", title: "Show", type: "电视剧")
    let work = try XCTUnwrap(DiscWork(series, season: 1))
    let episode = MoviePilotEpisode(TmdbEpisode(id: 500, episodeNumber: 5), season: 1, index: 4)
    let path = try XCTUnwrap(DiscPath("/library/Show/Season 01/Disc 2"))
    let range = try XCTUnwrap(DiscEpisodeRange(season: 1, numbers: [5, 6]))
    let inventory = DiscInventory(work: work, entries: [.init(root: path, range: range, verified: true)], partial: false)
    let hint = DiscInventory(work: work, entries: [.init(root: path, range: range, verified: false)], partial: false)
    if case .unknown = hint.queueStatus(episode) {} else { XCTFail("未核实的盘不能自动连播") }
    let unknown = DiscInventory(work: work, entries: [.init(root: path, range: nil, verified: true)], partial: false)
    if case .playable(let item) = inventory.queueStatus(episode) {
      XCTAssertEqual(item.id, work.item(for: episode).id)
    } else { XCTFail("有明确范围的单集应加入队列") }
    if case .unknown = unknown.queueStatus(episode) {} else { XCTFail("只有盘号时不能连播") }
    XCTAssertFalse(unknown.candidates(for: episode).isEmpty)
    let other = MoviePilotEpisode(TmdbEpisode(id: 501, episodeNumber: 7), season: 1, index: 6)
    XCTAssertTrue(inventory.candidates(for: other).isEmpty)
    XCTAssertNotEqual(DiscWatchProgress.identity(of: work.item(for: episode)), DiscWatchProgress.identity(of: work.item(for: other)))
  }

  func testOnlySelectedSourceSuppliesFolderEvidence() throws {
    let bytes = Data(#"""
      [
        {"Id":"1","Name":"DISC1","VideoType":"BluRay","Path":"/media/film/DISC1","Container":"mpegts"},
        {"Id":"2","Name":"DISC2/Bluray","Path":"/media/film/DISC2","Container":"mpegts"},
        {"Id":"3","Name":"BluRay REMUX","Container":"mkv"},
        {"Id":"4","Name":"Film/Bluray","Container":"bluray","Path":"/media/file.iso"},
        {"Id":"5","Name":"Movie/Bluray","Container":"strm"},
        {"Id":"6","Name":"Film/Bluray","Path":"https://server/video"},
        {"Id":"7","Container":"mpegts","Path":"/film/BDMV/STREAM/00001.m2ts"}
      ]
      """#.utf8)
    let list = try JSONDecoder().decode([EmbyMediaSource].self, from: bytes).map { $0.serverSource() }
    XCTAssertEqual(list.map(\.isBluRayFolder), [true, true, false, false, false, false, false])
    XCTAssertEqual(list[0].discHint.path, "/media/film/DISC1")
    XCTAssertEqual(list[1].discHint.path, "/media/film/DISC2")
    XCTAssertNil(list[5].discHint.path)
    XCTAssertTrue(DiscEdition("DISC 02 / Bluray").conflicts(with: DiscEdition("movie.DISC1")))
    XCTAssertTrue(DiscEdition("DISC 02").identifies(DiscEdition("movie DISC2 BD50")))
    XCTAssertFalse(DiscEdition("电影").identifies(DiscEdition("电影")))
  }

  func testDiscLabelsShowKnownWordsAndOnlyAddFoldersWhenNeeded() throws {
    func entry(_ path: String, _ numbers: [Int]? = nil) throws -> DiscInventory.Entry {
      .init(root: try XCTUnwrap(DiscPath(path)), range: numbers.flatMap { DiscEpisodeRange(season: 1, numbers: $0) }, verified: true)
    }
    let named = DiscLabel.list([try entry("/library/Film/隐私名称.SECRET.DISC2.UHD.HDR10.BD66", [1, 2, 3, 5])])
    XCTAssertEqual(named.first?.title, "DISC 2")
    XCTAssertEqual(named.first?.fileTitle, "蓝光原盘 · DISC 2")
    XCTAssertEqual(named.first?.detail, "4K · HDR10 · 第 1–3、5 集", "不写路径和发布组")
    let plain = DiscLabel.list([try entry("/library/Film")])
    XCTAssertEqual(plain.first?.title, "蓝光原盘")
    XCTAssertEqual(plain.first?.fileTitle, "蓝光原盘")
    XCTAssertNil(plain.first?.detail)
    let same = DiscLabel.list([try entry("/a/Film/BD"), try entry("/b/Film/BD"), try entry("/b/Film/DISC1")])
    XCTAssertEqual(same.map(\.detail), ["a/Film/BD", "b/Film/BD", nil], "写出来一样时才补目录名")
    XCTAssertEqual(DiscEdition.title(forSaved: "DISC 2 · director"), "蓝光原盘 · DISC 2 · 导演剪辑版")
    XCTAssertEqual(DiscEdition.title(forSaved: nil), "蓝光原盘")
  }

  func testAutomaticMountMatchRequiresFullComponentAndMovieDirectory() throws {
    let root = try XCTUnwrap(DiscPath("/data/media"))
    let direct = try XCTUnwrap(DiscPath("/mnt/media/Drama/Film/DISC2"))
    XCTAssertEqual(direct.remapped(under: [root]).map(\.value), ["/data/media/Drama/Film/DISC2"])
    XCTAssertEqual(DiscPath("/mnt/mymedia/Film/DISC1")?.remapped(under: [root]), [])
    XCTAssertEqual(DiscPath("/mnt/mymedia/Film/DISC1")?.possibleLocations(under: [root]).first?.value,
      "/data/media/Film/DISC1")
    XCTAssertEqual(DiscPath("/mnt/media/DISC1")?.remapped(under: [root]), [])
    XCTAssertEqual(DiscPath("/mnt/media/第一碟")?.remapped(under: [root]), [])
    XCTAssertEqual(DiscPath("/data/media/Film/DISC1")?.remapped(under: [root]), [])
  }

  func testServerProgressWinsForSynchronizedDiscAndRemoteShowsStayInOrder() throws {
    let remote = MediaServerPlayItem(id: "episode", title: "剧集", type: "电视剧", server_type: .emby,
      percent: 23, item_id: FlexibleString("episode"), item_type: "Episode")
    var verified = [ServerMediaItem]()
    var positions = [LocalWatchPositions.Position]()
    for id in 1...20 {
      let movie = ServerMediaItem(id: String(id), kind: .movie, name: "电影 \(id)", runtimeSeconds: 3600)
      verified.append(movie)
      let context = LocalWatchPositions.Context(itemID: movie.id,
        identity: try XCTUnwrap(DiscWatchProgress.identity(of: movie)), sourceID: "disc",
        label: "DISC 1", title: movie.name, partition: "A", independent: true)
      positions.append(.init(seconds: 360, duration: 3600, updatedAt: Date(), context: context))
    }
    let cards = DiscWatchProgress.cards(remote: [remote], verified: verified, positions: positions, server: "A", type: .emby)
    XCTAssertEqual(cards.first, remote)
    XCTAssertEqual(cards.count, 21)
    var synchronized = positions[0]
    synchronized.context?.independent = false
    let newer = ServerMediaItem(id: "1", kind: .movie, name: "电影 1", runtimeSeconds: 3600, resumePositionSeconds: 900)
    let completed = ServerMediaItem(id: "1", kind: .movie, name: "电影 1", runtimeSeconds: 3600, played: true)
    XCTAssertFalse(DiscWatchProgress.shouldDisplay(synchronized, for: newer))
    XCTAssertFalse(DiscWatchProgress.shouldDisplay(synchronized, for: completed))
    XCTAssertTrue(DiscWatchProgress.shouldDisplay(positions[0], for: completed))
    var mixed = completed
    mixed.discMetadata.hasOrdinarySource = true
    XCTAssertFalse(DiscWatchProgress.shouldDisplay(positions[0], for: mixed))
    XCTAssertTrue(DiscWatchProgress.cards(remote: [], verified: [mixed], positions: positions,
      server: "A", type: .emby).isEmpty)
    let pair = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(
      #"{"item_id":"1","server_id":"s","title":"电影 1","type":"电影","server_type":"emby"}"#.utf8))
    let combined = DiscWatchProgress.cards(remote: [pair], verified: verified, positions: [positions[0]],
      server: "A", type: .emby)
    XCTAssertEqual(combined.first?.id, pair.id)
    XCTAssertNil(combined.first?.raw_id)
    XCTAssertNotNil(combined.first?.localDisc)
    let recent = ServerMediaItem(id: "1", kind: .movie, name: "电影 1", runtimeSeconds: 3600,
      resumePositionSeconds: 1800, lastPlayedAt: Date().addingTimeInterval(10))
    let remoteMovie = MediaServerPlayItem(id: "1", title: "电影 1", type: "电影", server_type: .emby,
      percent: 50, item_id: FlexibleString("1"), item_type: "Movie")
    XCTAssertFalse(DiscWatchProgress.shouldDisplay(positions[0], for: recent))
    let updated = DiscWatchProgress.cards(remote: [remoteMovie], verified: [recent], positions: positions, server: "A", type: .emby)
    XCTAssertEqual(updated, [remoteMovie])
    XCTAssertNil(updated.first?.localDisc)
    XCTAssertTrue(DiscWatchProgress.cards(remote: [], verified: [newer], positions: [synchronized],
      server: "A", type: .emby).isEmpty)
  }

  func testDiscMappingFieldErrorsAndLocalDirectoryChoices() throws {
    for (path, message) in [("", "填写"), (" /nas", "空格"), ("/nas ", "空格"), ("C:\\nas", "反斜杠"),
      ("movies", "开头"), ("/nas//tv", "连续"), ("/nas/../tv", "路径段"), ("/", "根目录")] {
      let issue = try XCTUnwrap(DiscSettings.pathProblem(path, field: "MoviePilot 目录"))
      XCTAssertTrue(issue.contains("MoviePilot 目录") && issue.contains(message), issue)
    }
    XCTAssertNil(DiscSettings.pathProblem("/NAS 1/电影/", field: "MoviePilot 目录"))
    let paths = DiscSettings.directoryChoices([
      .init(library_path: "/tv", library_storage: "local"),
      .init(library_path: "/movies", library_storage: "local"),
      .init(library_path: "/movies/", library_storage: "local"),
      .init(library_path: "/cloud", library_storage: "other"),
      .init(library_path: "/bad/../path", library_storage: "local")
    ])
    XCTAssertEqual(paths.map(\.value), ["/movies", "/tv"])
  }

  func testDiscMappingEditKeepsOtherRulesAndRejectsDuplicateSource() throws {
    let original = DiscMapping(server: "Emby", source: "/data", destination: "/old")
    let second = DiscMapping(server: "Emby", source: "/tv", destination: "/series")
    let edited = DiscMapping(server: "Emby", source: "/data", destination: "/movies")
    let settings = DiscSettings(account: "a", mappings: [original, second])
    let saved = try XCTUnwrap(settings.saving(edited, replacing: original))
    XCTAssertEqual(saved.mappings, [edited, second])
    XCTAssertEqual(saved.account, "a")
    XCTAssertNil(saved.saving(edited, replacing: nil))
    XCTAssertNil(saved.saving(second, replacing: edited))
    XCTAssertNil(saved.saving(original, replacing: original))
    XCTAssertNotNil(saved.saving(.init(server: "Jellyfin", source: "/data", destination: "/movies"), replacing: nil))
  }

  func testDiscMappingsRequireTheSameVerifiedAccountOwner() {
    let profile = "https://mp.invalid|user:1"
    let a = AccountIdentity(profileKey: profile, owner: .verified(String(repeating: "a", count: 32)))
    let b = AccountIdentity(profileKey: profile, owner: .verified(String(repeating: "b", count: 32)))
    let original = LibraryRecognitionHistory.digest([a.key])
    let mapping = DiscMapping(server: "Living", source: "/media", destination: "/library")
    let config = DiscSettings(account: original, mappings: [mapping])
    XCTAssertTrue(config.verified(for: LibraryRecognitionHistory.digest([b.key])).mappings.isEmpty)
    XCTAssertTrue(config.verified(for: nil).mappings.isEmpty)
    XCTAssertEqual(config.verified(for: original).mappings, [mapping])
    let item = ServerMediaItem(id: "movie", kind: .movie)
    let first = ServerMediaSource(id: "a", name: "电影", container: "bluray")
    XCTAssertFalse(PlaybackVersion.separateDisc(item: item, sources: [first]))
    XCTAssertTrue(PlaybackVersion.separateDisc(item: item, sources: [first,
      ServerMediaSource(id: "b", name: "DISC2", container: "bluray")]))
  }

  func testSourcePairAndNestedDiscIdentity() throws {
    let item = try JSONDecoder().decode(MoviePilotMediaItem.self, from:
      Data(#"{"item_id":"m","title":"电影","media_source":"themoviedb","media_id":42}"#.utf8)).item()
    XCTAssertEqual(item?.externalIDs["tmdb"], "42")
    let nested = try XCTUnwrap(DiscPath("/library/电影 第1碟/Bluray"))
    XCTAssertTrue(DiscEdition("DISC2").conflicts(with: DiscEdition(nested.editionLabel)))
    XCTAssertTrue(DiscEdition("第一碟 UHD").conflicts(with: DiscEdition("DISC 1 1080p")))
    XCTAssertTrue(DiscEdition("DISC 01 导演剪辑").identifies(DiscEdition("第1碟 director")))
  }

  func testRememberedRootIsBoundToMemberReaderAndCurrentVersion() throws {
    let root = try XCTUnwrap(DiscPath("/private/电影/DISC2"))
    let secret = Data(repeating: 61, count: 32)
    var record = DiscMemory(key: .init(server: "S", type: "emby", item: "i", source: "s", instance: "A", owner: "U"),
      ids: ["tmdb": "42"], location: DiscMemory.digest([root.value]), fingerprint: Data([1]))
    try record.seal(root, secret: secret, profile: "member", edition: "disc2")
    let bytes = try JSONEncoder().encode(record)
    XCTAssertNil(bytes.range(of: Data("DISC2".utf8)))
    let decoded = try JSONDecoder().decode(DiscMemory.self, from: bytes)
    XCTAssertEqual(decoded.root(secret: secret, profile: "member", edition: "disc2", mapped: nil), root)
    XCTAssertNil(decoded.root(secret: secret, profile: "member", edition: "disc2", mapped: DiscPath("/other")))
    XCTAssertNil(decoded.root(secret: secret, profile: "member", edition: "disc1", mapped: nil))
    XCTAssertNil(decoded.root(secret: secret, profile: "other", edition: "disc2", mapped: nil))
    XCTAssertNil(decoded.root(secret: Data(repeating: 1, count: 32), profile: "member", edition: "disc2", mapped: nil))
    record.nfo = .history
    try record.seal(root, secret: secret, profile: "member", edition: "disc2")
    var saved = try JSONDecoder().decode(DiscMemory.self, from: JSONEncoder().encode(record))
    XCTAssertEqual(saved.root(secret: secret, profile: "member", edition: "disc2", mapped: nil), root)
    saved.nfo = .mount
    XCTAssertNil(saved.root(secret: secret, profile: "member", edition: "disc2", mapped: nil))
    let original = DiscPath("/emby/电影/DISC2")
    try record.seal(root, secret: secret, profile: "member", edition: "disc2", mapped: original)
    XCTAssertEqual(record.root(secret: secret, profile: "member", edition: "disc2", mapped: original), root)
    XCTAssertNil(record.root(secret: secret, profile: "member", edition: "disc2", mapped: DiscPath("/new")))
  }

  func testStorageReferencesCannotEscapeThroughPathsOrAmbiguousEntries() throws {
    let root = try XCTUnwrap(DiscPath("/library/电影"))
    for invalid in ["/", "remote:/library", "local:/library", "/a/../b", "/a/./b", "//host", "/a//b", "/a\\b"] {
      XCTAssertNil(DiscPath(invalid), invalid)
    }
    XCTAssertFalse(try XCTUnwrap(DiscPath("/library/电影2")).inside(root))
    XCTAssertNil(DiscPath.root("/library/film.mkv", directory: false))
    XCTAssertEqual(DiscPath.root("/media/BDMV/Concert DISC1", directory: true)?.value, "/media/BDMV/Concert DISC1")
    XCTAssertNil(DiscPath.root("/media/BDMV/Concert.mkv", directory: false))
    XCTAssertNil(DiscEdition("Directorate Unlimited").cut)
    XCTAssertEqual(DiscPath.root("/library/电影/BDMV/STREAM/00123.m2ts", directory: false), root)
    let folder = try XCTUnwrap(root.child("BDMV"))
    let child = DiscFileItem.directory(folder)
    XCTAssertEqual(try DiscAccess.children([child], in: root)["bdmv"], child)
    XCTAssertThrowsError(try DiscAccess.children([child, .directory(XCTUnwrap(root.child("bdmv")))], in: root))
    XCTAssertThrowsError(try DiscAccess.children([.directory(XCTUnwrap(folder.child("STREAM")))], in: root))
    let remote = DiscFileItem(storage: "remote", path: child.path, type: "dir", name: child.name)
    XCTAssertThrowsError(try DiscAccess.children([remote], in: root))
    var config = DiscSettings(mappings: [
      .init(server: "A", source: "/library", destination: "/mp"),
      .init(server: "A", source: root.value, destination: "/films"),
    ])
    XCTAssertEqual(try config.mapped(folder, server: "A").value, "/films/BDMV")
    XCTAssertEqual(try config.mapped(folder, server: "B"), folder)
    config.mappings.append(.init(server: "A", source: "/library/", destination: "/alt"))
    XCTAssertThrowsError(try config.mapped(folder, server: "A"))
  }

  func testEpisodeNFORequiresExactSiblingAndEpisodeIdentity() throws {
    let path = try XCTUnwrap(DiscPath("/library/Series/S01E03.mkv"))
    let video = DiscFileItem(storage: "local", path: path.value, type: "file", name: path.name, size: 12345)
    let sidecar = DiscFileItem(storage: "local", path: "/library/Series/S01E03.nfo", type: "file", name: "S01E03.nfo", size: 100)
    let other = DiscFileItem(storage: "local", path: "/library/Series/S01E03.mp4", type: "file", name: "S01E03.mp4", size: 56789)
    let folder = try XCTUnwrap(DiscPath("/library/Series"))
    let entries = try DiscAccess.children([video, sidecar], in: folder)
    XCTAssertEqual(EpisodeNFO.sidecar(for: path, in: entries), sidecar)
    XCTAssertNil(try EpisodeNFO.sidecar(for: path, in: DiscAccess.children([video, other, sidecar], in: folder)))
    for ext in ["rmvb", "3gp", "asf", "tp", "f4v", "MTS", "vob", "img", "udf"] {
      let name = "S01E03." + ext
      let sibling = DiscFileItem(storage: "local", path: folder.value + "/" + name, type: "file", name: name, size: 1)
      XCTAssertNil(try EpisodeNFO.sidecar(for: path, in: DiscAccess.children([video, sibling, sidecar], in: folder)), ext)
    }
    let file = ServerMediaItem(id: "file", kind: .episode, seasonNumber: 1, episodeNumber: 3, path: path.value, seriesID: "show")
    let episode = TmdbEpisode(id: 303, episodeNumber: 3, seasonNumber: 1)
    let target = MoviePilotEpisode(episode, season: 1, index: 2)
    func parsed(_ inner: String) -> LocalNFO? {
      LocalNFO.parse(Data("<episodedetails>\(inner)</episodedetails>".utf8), kind: .episode)
    }
    let nfo = try XCTUnwrap(parsed(#"<uniqueid type="tmdb">303</uniqueid><tmdbid>303</tmdbid><season>1</season><episode>3</episode>"#))
    XCTAssertTrue(EpisodeNFO.matches(nfo, file: file, series: 42, target: target))
    XCTAssertFalse(EpisodeNFO.matches(nfo, file: file, series: 303, target: target))
    XCTAssertNil(parsed("<tmdbid>303</tmdbid><tmdbid>304</tmdbid>"))
    XCTAssertNil(parsed("<episode>3</episode><episode>4</episode>"))
    for body in ["<tmdbid>42</tmdbid>", "<id>303</id>", "<actor><tmdbid>303</tmdbid></actor>",
      "<tmdbid>303</tmdbid><episode>4</episode>"] {
      XCTAssertFalse(try EpisodeNFO.matches(XCTUnwrap(parsed(body)), file: file, series: 42, target: target))
    }
    let combined = ServerMediaItem(id: "file", kind: .episode, seasonNumber: 1, episodeNumber: 3, episodeNumberEnd: 4,
      path: path.value, seriesID: "show")
    XCTAssertFalse(EpisodeNFO.matches(nfo, file: combined, series: 42, target: target))
    let index = ServerEpisodeIndex(serverName: "media", hasSeries: true, episodes: [file],
      lists: [.init(episodeGroup: nil, season: 1): [episode]])
    let match = try XCTUnwrap(index.uncertainEpisodes(tmdbEpisodeID: 303).first?.match)
    let candidate = EpisodeFileCandidate(id: .init(server: "media", itemID: file.id), destination: .init(),
      series: 42, episode: 303, item: file, coverage: [], match: match, remembered: false)
    XCTAssertTrue(EpisodeNFO.canCheck(candidate, in: index))
    XCTAssertTrue(EpisodeNFO.stillMatches(file, candidate: candidate))
    let missing = ServerMediaItem(id: "file", kind: .episode, seasonNumber: 1, episodeNumber: 3, seriesID: "show")
    XCTAssertFalse(EpisodeNFO.stillMatches(missing, candidate: candidate))
    let otherOwner = ServerMediaItem(id: "file", kind: .episode, seasonNumber: 1, episodeNumber: 3,
      path: path.value, seriesID: "different")
    XCTAssertFalse(EpisodeNFO.stillMatches(otherOwner, candidate: candidate))
  }

  func testNFOMovieIdentityExcludesActorsConflictingIDsAndUnsafeXML() throws {
    let xml = #"<movie><title><![CDATA[电影 A]]></title><year>2021</year><uniqueid type="tmdb">42</uniqueid><imdbid>tt123</imdbid><actor><tmdbid>43</tmdbid></actor></movie>"#
    let movie = try XCTUnwrap(LocalNFO.parse(Data(xml.utf8)))
    XCTAssertEqual(movie.ids, ["tmdb": "42", "imdb": "tt123"])
    for year in ["0", "2021-05-01", "0000"] {
      let alternate = try XCTUnwrap(LocalNFO.parse(Data("<movie><year>\(year)</year><tmdbid>42</tmdbid></movie>".utf8)))
      XCTAssertEqual(alternate.ids["tmdb"], "42")
      XCTAssertNil(alternate.year)
    }
    let titles: Set<String> = ["电影 A"]
    XCTAssertTrue(DiscNFOQuery(ids: ["tmdb": "42"], titles: [], year: "2021").matches(movie))
    XCTAssertFalse(DiscNFOQuery(ids: ["tmdb": "42", "imdb": "tt99"], titles: titles, year: nil).matches(movie))
    XCTAssertTrue(DiscNFOQuery(ids: [:], titles: titles, year: "2021").matches(movie))
    for invalid in [
      "<tvshow><tmdbid>42</tmdbid></tvshow>",
      "<movie><tmdbid>42</tmdbid><tmdbid>7</tmdbid></movie>",
      "<movie><title>",
      "<!DOCTYPE movie [<!ENTITY x SYSTEM 'file:///example'>]><movie><title>&x;</title></movie>",
    ] { XCTAssertNil(LocalNFO.parse(Data(invalid.utf8))) }
    XCTAssertNil(LocalNFO.parse(Data(repeating: 65, count: LocalNFO.limit + 1)))
  }

  func testNFOShortTitlesDoNotStarveLaterMoviesAndAllDeniedIsExplicit() async throws {
    let query = DiscNFOQuery(ids: ["tmdb": "42"], titles: ["It"], year: nil)
    let names = (1...100).map { "/library/City \($0)" } + ["/library/It.2017"]
    let ranked = try await query.ranked(names.compactMap(DiscPath.init))
    XCTAssertEqual(ranked.movies.map(\.name), ["It.2017"])
    let finder = DiscNFOFinder(query: query, children: { _ in throw DiscError.http(403) }, read: { _ in Data() })
    do {
      _ = try await finder.search(libraries: [XCTUnwrap(DiscPath("/denied"))], explicit: true)
      XCTFail("没有可用的库时应保留权限错误")
    } catch { XCTAssertEqual(error as? DiscError, .http(403)) }
    do {
      _ = try await finder.confirm(XCTUnwrap(DiscPath("/denied/It")), anchor: .root,
        libraries: [XCTUnwrap(DiscPath("/denied"))])
      XCTFail("已选盘被拒绝时不能当作 NFO 失效")
    } catch { XCTAssertEqual(error as? DiscError, .http(403)) }
  }

  func testSeriesMountRejectsExplicitConflictAndKeepsIndependentEvidenceDuringSidecarOutage() async throws {
    let library = try XCTUnwrap(DiscPath("/new/TV"))
    let series = try XCTUnwrap(library.child("Show {tmdb-42}"))
    let season = try XCTUnwrap(series.child("Season 01"))
    let root = try XCTUnwrap(season.child("S01E01-E02"))
    let different = Data("<tvshow><tmdbid>43</tmdbid></tvshow>".utf8)
    let file = DiscFileItem(storage: "local", path: series.value + "/tvshow.nfo", type: "file",
      name: "tvshow.nfo", size: Int64(different.count))
    for outage in [false, true] {
      let finder = DiscNFOFinder(query: .init(ids: ["tmdb": "42"], titles: ["Show"], year: nil, season: 1),
        children: { $0 == series ? ["tvshow.nfo": file] : [:] }, read: { _ in
          if outage { throw DiscError.http(503) }
          return different
        })
      let allowed = try await finder.permitsEpisode(root, season: 1, libraries: [library])
      XCTAssertEqual(allowed, outage)
      XCTAssertEqual(finder.partial, outage)
    }
  }

  func testSparseNFODoesNotVetoDirectoryIDButConflictsDo() async throws {
    let library = try XCTUnwrap(DiscPath("/library"))
    let root = try XCTUnwrap(library.child("Example {tmdb-42}"))
    let bdmv = try XCTUnwrap(root.child("BDMV"))
    for conflict in [false, true] {
      let query = DiscNFOQuery(ids: ["tmdb": "42"], titles: ["Example"], year: nil)
      let sparse = Data("<movie><title>Example</title></movie>".utf8)
      let other = Data("<movie><tmdbid>43</tmdbid></movie>".utf8)
      let finder = DiscNFOFinder(query: query, children: { path in
        if path == library { return ["example": .directory(root)] }
        guard path == root else { return [:] }
        var files: [String: DiscFileItem] = ["bdmv": .directory(bdmv)]
        files["movie.nfo"] = DiscFileItem(storage: "local", path: root.value + "/movie.nfo", type: "file",
          name: "movie.nfo", size: Int64(sparse.count))
        if conflict {
          files["index.nfo"] = DiscFileItem(storage: "local", path: root.value + "/index.nfo", type: "file",
            name: "index.nfo", size: Int64(other.count))
        }
        return files
      }, read: { $0.name == "movie.nfo" ? sparse : other })
      let hits = try await finder.search(libraries: [library], explicit: true)
      XCTAssertEqual(hits.map(\.anchor), conflict ? [] : [.tagged])
    }
  }

  func testNFOFindsTwoDiscsThroughMovieParentAndRechecksTheSharedRoot() async throws {
    let library = try XCTUnwrap(DiscPath("/authorized"))
    let film = try XCTUnwrap(library.child("A.Movie.2021"))
    let bytes = Data("<movie><tmdbid>42</tmdbid></movie>".utf8)
    let nfo = DiscFileItem(storage: "local", path: film.value + "/movie.nfo", type: "file", name: "movie.nfo",
      size: Int64(bytes.count))
    var tree = [DiscPath: [String: DiscFileItem]]()
    tree[library] = ["a.movie.2021": .directory(film)]
    tree[film] = ["movie.nfo": nfo]
    for number in 1...2 {
      let root = try XCTUnwrap(film.child("DISC\(number)"))
      let bdmv = try XCTUnwrap(root.child("BDMV"))
      tree[film]?["disc\(number)"] = .directory(root)
      tree[root] = ["bdmv": .directory(bdmv)]
      if number == 1 {
        tree[root]?["movie.nfo"] = DiscFileItem(storage: "local", path: root.value + "/movie.nfo", type: "file",
          name: "movie.nfo", size: Int64(bytes.count))
      }
      tree[bdmv] = [:]
    }
    for number in 0..<3000 {
      let other = try XCTUnwrap(library.child("Other\(number)"))
      tree[library]?["other\(number)"] = .directory(other)
    }
    let query = DiscNFOQuery(ids: ["tmdb": "42"], titles: ["A Movie"], year: nil)
    var opened = [DiscPath]()
    var reads = [DiscFileItem]()
    let finder = DiscNFOFinder(query: query, children: { path in
      opened.append(path)
      if path.value == "/bad" { throw DiscError.http(403) }
      return try XCTUnwrap(tree[path])
    }, read: { file in reads.append(file); return bytes })
    let hits = try await finder.search(libraries: [library, XCTUnwrap(DiscPath("/bad"))], explicit: true)
    XCTAssertTrue(finder.partial)
    XCTAssertEqual(hits.map(\.root.name), ["DISC1", "DISC2"])
    XCTAssertTrue(hits.allSatisfy { $0.anchor == .parent })
    XCTAssertEqual(reads.first, nfo)
    XCTAssertEqual(opened.count, 7)
    let hit = try XCTUnwrap(hits.first)
    let outside = try await finder.confirm(hit.root, anchor: hit.anchor, libraries: [])
    XCTAssertFalse(outside)
    XCTAssertEqual(reads.count, 2)
    let changed = DiscNFOFinder(query: query, children: { tree[$0] ?? [:] }, read: { file in
      file == nfo ? Data("<movie><tmdbid>43</tmdbid></movie>".utf8) : bytes
    })
    let stillMatches = try await changed.confirm(hit.root, anchor: hit.anchor, libraries: [library])
    XCTAssertFalse(stillMatches)
  }

  func testDiscChooserReusesInterruptionSheetAndKeepsDecisionsSeparate() async throws {
    let picker = DiscPicker()
    let option = DiscPicker.Option(title: "DISC 1")
    let lookup = Task { try await picker.choose([option], work: "电影", partial: false, host: .interruption) }
    defer { lookup.cancel() }
    for _ in 0..<100 where picker.request == nil { await Task.yield() }
    let pending = try XCTUnwrap(picker.request)
    XCTAssertEqual(pending.host, .interruption)
    picker.finish(UUID(), cancelled: true)
    XCTAssertEqual(picker.request?.id, pending.id)
    picker.pick(DiscPicker.Option(title: "别的盘"), for: pending.id)
    picker.pick(option, for: pending.id)
    picker.finish(pending.id)
    let decision = try await lookup.value
    XCTAssertEqual(decision.id, option.id)
    XCTAssertNil(picker.request)
  }

  func testMovieHistoryDoesNotAuthorizeRemoteOrWrongIdentity() throws {
    func record(_ fields: String) throws -> DiscHistory {
      let bytes = Data((#"{"status":true,"type":"电影","media_source":"themoviedb","media_id":42,"title":"Movie","year":2021,"# + fields + "}").utf8)
      return try JSONDecoder().decode(DiscHistory.self, from: bytes)
    }
    let good = try record(#""dest_storage":"local","dest":"/library/movie","dest_fileitem":{"type":"dir","path":"/library/movie/"}"#)
    XCTAssertTrue(good.matches(ids: ["tmdb": "42"], title: nil, year: nil, allowTitle: false))
    XCTAssertFalse(good.matches(ids: [:], title: "Movie", year: "2021", allowTitle: false, additionalIDs: ["tmdb": "42"]))
    XCTAssertFalse(good.matches(ids: [:], title: "Movie", year: "2021", allowTitle: true, additionalIDs: ["tmdb": "43"]))
    let source = ServerMediaSource(id: "movie", container: "mkv")
    XCTAssertNotEqual(DiscMemory.editionKey(for: source, additionalIDs: ["tmdb": "42"]),
      DiscMemory.editionKey(for: source, additionalIDs: ["tmdb": "43"]))
    XCTAssertEqual(try record(#""dest_storage":"local","dest":"/library/Old.Movie.2021""#).root?.value, "/library/Old.Movie.2021")
    XCTAssertNil(try record(#""dest_storage":"local","dest":"/library/Old.Movie.mkv""#).root)
    XCTAssertFalse(good.matches(ids: ["douban": "42"], title: "Movie", year: "2021", allowTitle: true))
    XCTAssertFalse(good.matches(ids: [:], title: "Movie", year: "2021", allowTitle: false))
    XCTAssertTrue(good.matches(ids: [:], title: "Movie", year: "2021", allowTitle: true))
    for input in [
      #""dest":"/movie/""#,
      #""dest_storage":"local","dest":"remote:/movie/""#,
      #""dest_storage":"local","dest":"/film/","dest_fileitem":{"storage":"cloud","path":"/film/"}"#,
      #""dest_storage":"local","dest":"/film/","dest_fileitem":{"type":"dir","path":"/other/"}"#,
      #""dest_storage":"local","dest_fileitem":{"type":"file","path":"/film/film.iso"}"#,
      #""dest_storage":"local","dest":"/film/","dest_fileitem":17"#,
    ] { XCTAssertNil(try record(input).root) }
  }

  static func clipInfo(start: Int = 0, end: Int = 45000) -> Data {
    // 单个 STC，主视频的四个访问点位于第 0、1、2、3 个包。
    var data = Data(repeating: 0, count: 120)
    func word(_ at: Int, _ value: Int) {
      for i in 0..<4 { data[at + i] = UInt8(truncatingIfNeeded: value >> (24 - 8 * i)) }
    }
    data.replaceSubrange(0..<8, with: "HDMV0200".utf8)
    word(8, 32)
    word(16, 64)
    word(32, 22)
    data[37] = 1
    data[42] = 1
    word(50, start)
    word(54, end)
    word(64, 52)
    data[71] = 1
    data[72] = 0x10
    data[73] = 0x11
    word(74, 4)
    let times = [0, 22500, 45000, 67500].map { $0 + start }.filter { $0 < end }
    data[79] = UInt8(times.count)
    word(80, 14)
    word(84, 12)
    for (index, time) in times.enumerated() {
      word(96 + index * 4, (time >> 8) << 17 | index)
    }
    return data
  }

  private func snapshot(ids: [String], omitInfo: String? = nil, revision: String = "1", end: Int = 45000) -> DiscSnapshot {
    var files = [String: DiscEntry]()
    for id in Set(ids) {
      let clip = "\(id).m2ts"
      let info = "\(id).clpi"
      files["bdmv/stream/\(clip)"] = .init(file: .init(storage: "local", path: "/movie/BDMV/STREAM/\(clip)",
        type: "file", name: clip, size: 192 * 4, fileid: revision))
      if id != omitInfo {
        let bytes = Self.clipInfo(end: end)
        files["bdmv/clipinf/\(info)"] = .init(file: .init(storage: "local", path: "/movie/BDMV/CLIPINF/\(info)",
          type: "file", name: info, size: Int64(bytes.count)), bytes: bytes, evidence: DiscClipEvidence(bytes, size: 192 * 4))
      }
    }
    return .init(files: files, lifetime: DiscLifetime()) { _, _ in throw DiscError.interrupted }
  }

  private func title(_ ids: [String]) -> TitleInfo {
    TitleInfo(id: 0, name: "Feature", durationSeconds: Double(ids.count), chapterCount: 0, clips:
      ids.map { DiscClipInfo(clipID: $0, inTicks: 0, outTicks: 45000, stcID: 0, connectionCondition: 1) })
  }

  func testOnlySelectedTitleMustBeCompleteAndEachReaderHasItsOwnCursor() async throws {
    let disc = snapshot(ids: ["00001", "00003"])
    XCTAssertThrowsError(try disc.validate(title(["00001", "00002", "00003"])))
    XCTAssertThrowsError(try disc.validate(title([])))
    XCTAssertNoThrow(try disc.validate(title(["00001", "00003", "00001"])))
    let repeated = TitleInfo(id: 0, name: "Feature", durationSeconds: 2, chapterCount: 0, clips: [
      DiscClipInfo(clipID: "00001", inTicks: 0, outTicks: 45000, stcID: 0, connectionCondition: 1),
      DiscClipInfo(clipID: "00001", inTicks: 45000, outTicks: 90000, stcID: 0, connectionCondition: 1),
    ])
    XCTAssertThrowsError(try disc.validate(repeated)) { XCTAssertEqual($0 as? DiscError, .cuts) }
    XCTAssertNoThrow(try snapshot(ids: ["00001"], end: 90000).validate(repeated))
    let tail = try XCTUnwrap(DiscClipEvidence(Self.clipInfo(end: 90000), size: 192 * 4))
    for start: UInt64 in [0, 69000] {
      let part = DiscClipInfo(clipID: "00001", inTicks: start, outTicks: 88125, stcID: 0, connectionCondition: 1)
      XCTAssertTrue(tail.covers(part, allowingCuts: true))
      XCTAssertEqual(tail.covers(part, allowingCuts: false), start == 0)
    }
    let short = TitleInfo(id: 2, name: "Short", durationSeconds: 0.49, chapterCount: 0, clips: [
      DiscClipInfo(clipID: "00001", inTicks: 23000, outTicks: 45000, stcID: 0, connectionCondition: 1)
    ])
    XCTAssertThrowsError(try snapshot(ids: ["00001"], end: 90000).validate(short)) {
      XCTAssertEqual($0 as? DiscError, .cuts)
    }
    XCTAssertNil(DiscClipEvidence(Data("HDMV".utf8), size: 24))
    let missing = snapshot(ids: ["00001"], omitInfo: "00001")
    XCTAssertThrowsError(try missing.validate(title(["00001"])))
    try missing.measurements.record("00001", start: 2000, seconds: 1)
    XCTAssertThrowsError(try missing.validate(title(["00001"])))
    try missing.measurements.record("00001", start: 0, seconds: 1)
    XCTAssertNoThrow(try missing.validate(title(["00001"])))
    XCTAssertThrowsError(try missing.validate(repeated))
    let ids = (1...257).map { String(format: "%05d", $0) }
    XCTAssertNoThrow(try snapshot(ids: ids).validate(title(ids)))
    let nearEnd = TitleInfo(id: 0, name: "Feature", durationSeconds: 503, chapterCount: 0, clips:
      ids.map { DiscClipInfo(clipID: $0, inTicks: 0, outTicks: 88125, stcID: 0, connectionCondition: 1) })
    XCTAssertNoThrow(try snapshot(ids: ids, end: 90000).validate(nearEnd))
    XCTAssertThrowsError(try snapshot(ids: ids, end: 92000).validate(nearEnd))
    XCTAssertThrowsError(try snapshot(ids: ids, end: 90000).validate(title(ids)))
    XCTAssertNoThrow(try snapshot(ids: Array(ids.prefix(256)), end: 90000).validate(title(Array(ids.prefix(256)))))
    XCTAssertNoThrow(try disc.validate(title(Array(repeating: "00001", count: 257))))
    let first = await DiscMemory.fingerprint(disc)
    let changed = await DiscMemory.fingerprint(snapshot(ids: ["00001", "00003"], revision: "2"))
    XCTAssertNotEqual(first, changed)
    let folder = MoviePilotDiscDirectoryReader(disc)
    let copy = try XCTUnwrap(folder.makeIndependentReader() as? DiscDirectoryReader)
    let a = try XCTUnwrap(folder.openDiscFile("BDMV/CLIPINF/00001.CLPI"))
    let b = try XCTUnwrap(copy.openDiscFile("bdmv/clipinf/00001.clpi"))
    XCTAssertEqual(a.seek(offset: 2, whence: SEEK_SET), 2)
    var byte: UInt8 = 0
    XCTAssertEqual(a.read(&byte, size: 1), 1)
    XCTAssertEqual(byte, 77)
    folder.close()
    XCTAssertEqual(b.read(&byte, size: 1), 1)
    XCTAssertEqual(byte, 72)
    XCTAssertNil(copy.openDiscFile("/movie/BDMV/STREAM/00001.m2ts"))
    disc.lifetime.revoke()
    XCTAssertNil(copy.openDiscFile("BDMV/STREAM/00001.m2ts"))
  }

  func testRangeRequiresExactRepresentationAndDoesNotAcceptWholeFile() throws {
    let url = try XCTUnwrap(URL(string: "https://mp.invalid/api/v1/storage/download"))
    func response(_ status: Int, _ range: String, _ tag: String = "\"a\"") throws -> HTTPURLResponse {
      try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [
        "Content-Range": range, "ETag": tag, "Content-Length": "6",
      ]))
    }
    let valid = try response(206, "bytes 4-9/10")
    let revision = DiscRevision()
    try revision.accept(valid)
    XCTAssertEqual(revision.strongETag, "\"a\"")
    let rejected = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json; charset=utf-8"]))
    XCTAssertThrowsError(try MPStorageTransfer.length(of: rejected, start: 4, size: 10, revision: revision)) {
      XCTAssertEqual($0 as? DiscError, .downloadRejected)
    }
    XCTAssertEqual(try MPStorageTransfer.length(of: valid, start: 4, size: 10), 6)
    let text = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "text/plain", "Content-Length": "10"]))
    XCTAssertEqual(try MPStorageTransfer.length(of: text, start: nil, size: 10), 10)
    XCTAssertThrowsError(try MPStorageTransfer.length(of: text, start: 4, size: 12, revision: revision)) {
      XCTAssertEqual($0 as? DiscError, .range)
    }
    let part = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
      headerFields: ["Content-Type": "text/plain", "Content-Range": "bytes 4-9/10", "Content-Length": "6"]))
    XCTAssertEqual(try MPStorageTransfer.length(of: part, start: 4, size: 10, revision: revision), 6)
    let forbidden = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil,
      headerFields: ["Content-Type": "text/html"]))
    XCTAssertThrowsError(try MPStorageTransfer.length(of: forbidden, start: 4, size: 10, revision: revision)) {
      XCTAssertEqual($0 as? DiscError, .http(403))
    }
    for status in [200, 401, 403, 416, 429, 500] {
      XCTAssertThrowsError(try MPStorageTransfer.length(of: response(status, "bytes 4-9/10"), start: 4, size: 10))
    }
    for range in ["bytes 0-5/10", "bytes 4-11/10", "bytes 4-7/10", "bytes */10"] {
      XCTAssertThrowsError(try MPStorageTransfer.length(of: response(206, range), start: 4, size: 10))
    }
    XCTAssertThrowsError(try MPStorageTransfer.length(of: response(206, "bytes 4-9/11"), start: 4, size: 10)) {
      XCTAssertEqual($0 as? DiscError, .range, "试看片段独立校验，沿用范围错误")
    }
    XCTAssertThrowsError(try MPStorageTransfer.length(of: response(416, "bytes */10"), start: 4, size: 10, revision: revision)) {
      XCTAssertEqual($0 as? DiscError, .http(416))
    }
    XCTAssertThrowsError(try revision.accept(response(206, "bytes 4-9/10", "\"b\"")))
  }

  func testDiscWholeResponseDistinguishesIgnoredRangeFromReplacement() throws {
    let url = try XCTUnwrap(URL(string: "https://mp.invalid/api/v1/storage/download"))
    let original = ["ETag": "\"a\"", "Last-Modified": "Sun, 06 Nov 1994 08:49:37 GMT", "Content-Length": "10"]
    func response(_ fields: [String: String], status: Int = 200) throws -> HTTPURLResponse {
      try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields))
    }
    let revision = DiscRevision()
    let whole = try response(original)
    XCTAssertThrowsError(try MPStorageTransfer.length(of: whole, start: 0, size: 10, revision: revision)) {
      XCTAssertEqual($0 as? DiscError, .range)
    }
    XCTAssertNil(revision.strongETag)
    var first = original
    first["Content-Range"] = "bytes 0-3/10"
    first["Content-Length"] = "4"
    try revision.accept(response(first, status: 206))
    XCTAssertEqual(try MPStorageTransfer.length(of: whole, start: nil, size: 10, revision: revision), 10)
    for ignored in [whole, try response([:])] {
      XCTAssertThrowsError(try MPStorageTransfer.length(of: ignored, start: 4, size: 10, revision: revision)) {
        XCTAssertEqual($0 as? DiscError, .range)
        XCTAssertTrue(DiscError.allowsServerFallback($0))
      }
    }
    for (key, value) in [("ETag", "\"b\""), ("Last-Modified", "Sun, 06 Nov 1994 08:50:00 GMT"), ("Content-Length", "12")] {
      var changed = original
      changed[key] = value
      XCTAssertThrowsError(try MPStorageTransfer.length(of: response(changed), start: 4, size: 10, revision: revision)) {
        XCTAssertEqual($0 as? DiscError, .changed, key)
        XCTAssertFalse(DiscError.allowsServerFallback($0))
      }
    }
    XCTAssertEqual(revision.strongETag, "\"a\"")
    try revision.accept(response(first, status: 206))
  }

  func testAsyncFailureStopsJoinedSegmentsBeforeNextSeekButNotPreview() async throws {
    let lifetime = DiscLifetime()
    let failure = DiscReadFailure()
    let other = MPStorageRangeReader(size: 32, revision: DiscRevision(), lifetime: lifetime, failure: failure) { _ in
      XCTFail("另一段不能继续取流")
    }
    let preview = try XCTUnwrap(other.makeIndependentReader())
    let (release, gate) = AsyncStream<Void>.makeStream()
    defer { gate.finish() }
    let reader = MPStorageRangeReader(size: 32, revision: DiscRevision(), lifetime: lifetime, failure: failure) { video in
      XCTAssertTrue(video.receive(Data([1, 2])))
      for await _ in release { break }
      throw DiscError.http(403)
    }
    let result = await Task.detached {
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }.value
    XCTAssertEqual(result, 1)
    gate.yield()
    for _ in 0..<100 where failure.error == nil { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(failure.error, .http(403))
    XCTAssertEqual(reader.seek(offset: 1, whence: SEEK_SET), -1)
    XCTAssertEqual(other.seek(offset: 0, whence: SEEK_SET), -1)
    XCTAssertEqual(preview.seek(offset: 0, whence: SEEK_SET), 0)
    lifetime.revoke()
  }

  func testDiscDirectoryPreviewFailureDoesNotInterruptMainStream() async throws {
    let file = DiscFileItem(storage: "local", path: "/film/BDMV/STREAM/00001.m2ts", type: "file", name: "00001.m2ts", size: 1)
    let path = "bdmv/stream/00001.m2ts"
    var reads = 0
    let snapshot = DiscSnapshot(files: [path: DiscEntry(file: file)], lifetime: DiscLifetime()) { _, video in
      reads += 1
      if reads == 1 { throw DiscError.http(403) }
      XCTAssertTrue(video.receive(Data([7])))
    }
    let main = MoviePilotDiscDirectoryReader(snapshot)
    let preview = try XCTUnwrap(main.makeIndependentReader() as? MoviePilotDiscDirectoryReader)
    defer { preview.close(); main.close() }
    let result = await Task.detached {
      var byte: UInt8 = 0
      let failed = preview.openDiscFile(path)?.read(&byte, size: 1)
      let count = main.openDiscFile(path)?.read(&byte, size: 1)
      return (failed, count, byte)
    }.value
    XCTAssertEqual(result.0, -1)
    XCTAssertEqual(result.1, 1)
    XCTAssertEqual(result.2, 7)
    XCTAssertEqual(preview.failure.error, .http(403))
    XCTAssertNil(main.failure.error)
    XCTAssertEqual(preview.sourceBytesFetched, 0)
    XCTAssertEqual(main.sourceBytesFetched, 1)
  }

  func testDiscDownloadCountsClipsButNotCachedReadsOrPreviews() async throws {
    let paths = ["bdmv/stream/00001.m2ts", "bdmv/stream/00002.m2ts"]
    let files = Dictionary(uniqueKeysWithValues: paths.map { path in
      (path, DiscEntry(file: DiscFileItem(storage: "local", path: "/film/" + path, type: "file",
        name: (path as NSString).lastPathComponent, size: 2)))
    })
    let snapshot = DiscSnapshot(files: files, lifetime: DiscLifetime()) { _, video in
      XCTAssertTrue(video.receive(Data([7, 8])))
    }
    let main = MoviePilotDiscDirectoryReader(snapshot)
    let preview = try XCTUnwrap(main.makeIndependentReader() as? MoviePilotDiscDirectoryReader)
    defer { preview.close(); main.close() }
    try await Task.detached {
      var byte: UInt8 = 0
      for path in paths {
        let file = try XCTUnwrap(main.openDiscFile(path))
        XCTAssertEqual(file.read(&byte, size: 1), 1)
        XCTAssertEqual(file.seek(offset: 0, whence: SEEK_SET), 0)
        XCTAssertEqual(file.read(&byte, size: 1), 1)
        file.close()
      }
      XCTAssertEqual(preview.openDiscFile(paths[0])?.read(&byte, size: 1), 1)
    }.value
    XCTAssertEqual(main.sourceBytesFetched, 4)
    XCTAssertEqual(preview.sourceBytesFetched, 2)
  }

  func testDiscReadHonorsAuthenticationRecoveryBudget() {
    let timeout = APIError.networkError(URLError(.timedOut))
    XCTAssertTrue(DiscError.canRetryRead(AuthenticationRecoveryFailure(underlying: timeout, canRetryRead: true)))
    XCTAssertFalse(DiscError.canRetryRead(AuthenticationRecoveryFailure(underlying: timeout, canRetryRead: false)))
    XCTAssertFalse(DiscError.canRetryRead(AuthenticationRecoveryFailure(underlying: APIError.credentialsRejected)))
  }

  func testDiscReadRetriesWrappedNetworkErrorsAndResumesAtLastByte() async throws {
    let failure = DiscReadFailure()
    var starts = [Int64]()
    let reader = MPStorageRangeReader(size: 4, revision: DiscRevision(), lifetime: DiscLifetime(), failure: failure) { video in
      starts.append(video.start)
      XCTAssertFalse(video.continuesWindow)
      switch starts.count {
      case 1:
        XCTAssertTrue(video.receive(Data([1, 2])))
        throw URLError(.networkConnectionLost)
      case 2: throw APIError.networkError(URLError(.notConnectedToInternet))
      case 3: throw APIError.networkError(URLError(.cannotFindHost))
      default: XCTAssertTrue(video.receive(Data([3, 4])))
      }
    }
    defer { reader.close() }
    let bytes = await Task.detached {
      var result = [UInt8]()
      var byte: UInt8 = 0
      while reader.read(&byte, size: 1) == 1 { result.append(byte) }
      return result
    }.value
    XCTAssertEqual(bytes, [1, 2, 3, 4])
    XCTAssertEqual(starts, [0, 2, 2, 2])
    XCTAssertNil(failure.error)
    for error: Error in [DiscError.changed, DiscError.http(403), URLError(.cancelled), CancellationError(), APIError.unauthorized] {
      XCTAssertFalse(DiscError.canRetryRead(error))
    }
  }

  func testDiscOpeningRetriesNetworkFailureWithoutLosingMetadataOrTreatingItAsChanged() async throws {
    var count = 0
    let bytes = try await DiscError.readingDisc {
      count += 1
      if count == 1 { throw URLError(.networkConnectionLost) }
      if count == 2 { throw DiscError.http(502) }
      return Data("HDMV".utf8)
    }
    XCTAssertEqual(count, 3)
    XCTAssertEqual(bytes, Data("HDMV".utf8))
    for reason in [DiscError.http(403), .scope, .changed, .http(404), .http(503)] {
      var reads = 0
      do {
        let _: Data = try await DiscError.readingDisc(window: .zero) {
          reads += 1
          throw reason
        }
        XCTFail("读取失败不能以空文件继续生成盘指纹")
      } catch let error as DiscError {
        XCTAssertEqual(error, reason == .http(503) ? .interrupted : reason)
      }
      XCTAssertEqual(reads, 1)
    }
  }

  func testDiscMetadataKeyRequiresTimestampAndSeparatesAccountsAndReplacements() throws {
    var file = DiscFileItem(storage: "local", path: "/library/BDMV/PLAYLIST/00001.mpls",
      type: "file", name: "00001.mpls", size: 512)
    let account = APIServiceSessionSnapshot(instanceID: UUID())
    XCTAssertNil(DiscMetadataKey(file, reader: account))
    file.modify_time = 123
    let first = try XCTUnwrap(DiscMetadataKey(file, reader: account))
    XCTAssertNotEqual(first, DiscMetadataKey(file, reader: .init(instanceID: UUID())))
    file.modify_time = 124
    XCTAssertNotEqual(first, DiscMetadataKey(file, reader: account))
  }

  func testDiscTransferAcceptsOnlyCompleteRangeOnLostConnection() throws {
    let url = try XCTUnwrap(URL(string: "https://mp.invalid/storage/download"))
    let session = URLSession.shared
    for count in [3, 2, 4] {
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      let redirect = RequestRedirectDelegate(template: request, semantics: .queryPost,
        boundary: .moviePilot(baseURL: "https://mp.invalid"), credentials: { _ in [:] })
      let video = MPStorageTransfer.Video(range: 0..<3, revision: DiscRevision()) { bytes in
        XCTAssertEqual(bytes.count, count)
        return true
      }
      let task = session.dataTask(with: request)
      defer { task.cancel() }
      let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
        headerFields: ["Content-Range": "bytes 0-2/3", "Content-Length": "3"]))
      let transfer = MPStorageTransfer(size: 3, video: video, redirect: redirect)
      transfer.urlSession(session, dataTask: task, didReceive: response) { XCTAssertEqual($0, .allow) }
      transfer.urlSession(session, dataTask: task, didReceive: Data(repeating: 7, count: count))
      let result = transfer.completionError(URLError(.networkConnectionLost))
      XCTAssertEqual(result == nil, count == 3)
      XCTAssertNotNil(transfer.completionError(URLError(.cancelled)))
      if count == 4 { XCTAssertEqual(result as? DiscError, .range) }
    }
  }

  func testDiscTransferRejectsDifferentRangeBeforeDeliveringBytes() throws {
    let url = try XCTUnwrap(URL(string: "https://mp.invalid/storage/download"))
    let request = URLRequest(url: url)
    let redirect = RequestRedirectDelegate(template: request, semantics: .queryPost,
      boundary: .moviePilot(baseURL: "https://mp.invalid"), credentials: { _ in [:] })
    let video = MPStorageTransfer.Video(range: 2..<5, revision: DiscRevision()) { _ in
      XCTFail("区间不符时不能向播放器交付数据")
      return false
    }
    for last in [3, 5, 9] {
      let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
        headerFields: ["Content-Range": "bytes 2-\(last)/10", "Content-Length": String(last - 1), "ETag": "\"invalid\""]))
      let transfer = MPStorageTransfer(size: 10, video: video, redirect: redirect)
      let task = URLSession.shared.dataTask(with: request)
      defer { task.cancel() }
      transfer.urlSession(.shared, dataTask: task, didReceive: response) { XCTAssertEqual($0, .cancel) }
      XCTAssertEqual(transfer.completionError(URLError(.cancelled)) as? DiscError, .range)
      XCTAssertNil(video.revision.strongETag, "不合规的响应不能建立文件版本")
    }
  }

  func testDiscSeekDropsInFlightBytesAndBoundsRangeAtLargeFileTail() async throws {
    let (hold, gate) = AsyncStream<Void>.makeStream()
    defer { gate.finish() }
    let failure = DiscReadFailure()
    var first: MPStorageTransfer.Video?
    let reader = MPStorageRangeReader(size: .max, revision: DiscRevision(), lifetime: DiscLifetime(), failure: failure) { video in
      XCTAssertFalse(video.continuesWindow)
      if video.start == 0 {
        first = video
        XCTAssertTrue(video.receive(Data([1])))
        for await _ in hold { break }
      } else {
        XCTAssertEqual(video.range, (Int64.max - 2)..<Int64.max)
        XCTAssertTrue(video.receive(Data([2, 3])))
      }
    }
    defer { reader.close() }
    let initial = await Task.detached {
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }.value
    XCTAssertEqual(initial, 1)
    let old = try XCTUnwrap(first)
    XCTAssertEqual(reader.seek(offset: -2, whence: SEEK_END), Int64.max - 2)
    XCTAssertFalse(old.receive(Data([99])))
    await Task.detached {
      var byte: UInt8 = 0
      for expected: UInt8 in [2, 3] {
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, expected)
      }
      XCTAssertEqual(reader.read(&byte, size: 1), 0)
    }.value
    XCTAssertNil(failure.error)
  }

  func testDiscTransferCompletesPreCancelledRequestWithoutSending() async throws {
    let url = try XCTUnwrap(URL(string: "https://mp.invalid/storage/download"))
    let request = URLRequest(url: url)
    let redirect = RequestRedirectDelegate(template: request, semantics: .queryPost,
      boundary: .moviePilot(baseURL: "https://mp.invalid"), credentials: { _ in [:] })
    let transfer = MPStorageTransfer(size: 3, video: nil, redirect: redirect)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await transfer.run(request, on: .shared)
    }
    do { _ = try await task.value; XCTFail("预先取消必须立即结束") }
    catch { XCTAssertTrue(error is CancellationError) }
  }

  func testWindowContinuationRequiresCurrentFileCredentialAndStrongValidator() throws {
    let file = DiscFileItem(storage: "local", path: "/library/00001.m2ts", type: "file",
      name: "00001.m2ts", size: 16, modify_time: 12)
    let owner = UUID(), reader = UUID()
    let start = ContinuousClock.now
    let url = try XCTUnwrap(URL(string: "https://mp.invalid/api/v1/storage/download"))
    for tag in [nil, "W/\"weak\"", "\"strong\""] {
      let revision = DiscRevision()
      var headers = ["Last-Modified": "Sun, 06 Nov 1994 08:49:37 GMT"]
      headers["ETag"] = tag
      try revision.accept(XCTUnwrap(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers)))
      let check = DiscAccess.VideoCheck(file: file, revision: revision, owner: owner, reader: reader, time: start)
      let video = MPStorageTransfer.Video(range: 8..<16, revision: revision, continuesWindow: true) { _ in true }
      XCTAssertEqual(check.permits(file, video: video, owner: owner, reader: reader, now: start + .seconds(9)), tag == "\"strong\"")
      XCTAssertFalse(check.permits(file, video: video, owner: owner, reader: reader, now: start + .seconds(10)))
      XCTAssertFalse(check.permits(file, video: video, owner: UUID(), reader: reader))
      XCTAssertFalse(check.permits(file, video: video, owner: owner, reader: UUID()))
      var changed = file
      changed.fileid = "replacement"
      XCTAssertFalse(check.permits(changed, video: video, owner: owner, reader: reader))
      let retry = MPStorageTransfer.Video(range: 8..<16, revision: revision) { _ in true }
      XCTAssertFalse(check.permits(file, video: retry, owner: owner, reader: reader))
    }
  }

  func testDiscRetriesResumeFromReceivedPrefixAndRecoverAfterRepeatedProgress() async throws {
    let unit = 1024 * 1024
    let failure = DiscReadFailure()
    let size = 11 * unit
    var starts = [Int64]()
    let received = OSAllocatedUnfairLock(initialState: 0)
    let reader = MPStorageRangeReader(size: Int64(size), revision: DiscRevision(), lifetime: DiscLifetime(),
      failure: failure, onReceive: { count in received.withLock { $0 += count } }) { video in
      starts.append(video.start)
      XCTAssertEqual(video.continuesWindow, video.start == Int64(4 * unit))
      if video.start == 0 {
        XCTAssertTrue(video.receive(Data(repeating: 0, count: 4 * unit)))
        return
      }
      XCTAssertTrue(video.receive(Data(repeating: UInt8(video.start / Int64(unit)), count: unit)))
      if video.start < Int64(size - unit) { throw URLError(.timedOut) }
    }
    defer { reader.close() }
    try await Task.detached {
      var bytes = [UInt8](repeating: 0, count: unit)
      for i in 0..<11 {
        let count = bytes.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32(unit)) }
        XCTAssertEqual(count, Int32(unit))
        guard count > 0 else { throw DiscError.interrupted }
        XCTAssertEqual(bytes.first, i < 4 ? 0 : UInt8(i))
      }
    }.value
    XCTAssertEqual(starts, [0, 4, 5, 6, 7, 8, 9, 10].map { Int64($0 * unit) })
    XCTAssertEqual(received.withLock { $0 }, size, "只从已收到的字节之后恢复")
    XCTAssertNil(failure.error)
  }

  private func discAPI(_ server: PlaybackHTTPFixture) throws -> APIService {
    let port = try XCTUnwrap(server.port)
    let api = APIService.isolatedTestingInstance()
    api.baseURLForTesting = "http://127.0.0.1:\(port.rawValue)/prefix"
    api.tokenForTesting = "disc-test"
    api.currentUserForTesting = Token(access_token: "disc-test", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "fixture", avatar: nil)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.9")
    return api
  }

  func testInvalidDiscRangesStopBeforeAuthorizationOrDownload() async throws {
    let server = try await PlaybackHTTPFixture.start { _ in
      XCTFail("无效区间不应发出请求")
      return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let api = try discAPI(server)
    defer { api.invalidate() }
    let size: Int64 = 8 << 20
    let file = DiscFileItem(storage: "local", path: "/film/00001.m2ts", type: "file", name: "00001.m2ts", size: size)
    let ranges: [Range<Int64>] = [-1..<1, 0..<0, size..<size, (size - 1)..<(size + 1), 0..<((4 << 20) + 1)]
    for range in ranges {
      let video = MPStorageTransfer.Video(range: range, revision: DiscRevision()) { _ in false }
      do {
        _ = try await api.readDiscFile(file, video: video) { _ in XCTFail("校验区间应先于目录复核") }
        XCTFail("不应接受 \(range)")
      } catch {
        XCTAssertEqual(error as? DiscError, .range, "\(range)")
      }
    }
  }

  func testDiscPrefetchWaitsForConsumptionAndStopsWhilePaused() async throws {
    let unit = 1 << 20
    let next = expectation(description: "剩余恰好 1 MiB 时预取第二段")
    let extra = expectation(description: "停止消费后不继续预取第三段")
    extra.isInverted = true
    var starts = [Int64]()
    let reader = MPStorageRangeReader(size: Int64(12 * unit), revision: DiscRevision(),
      lifetime: DiscLifetime(), failure: DiscReadFailure()) { video in
        starts.append(video.start)
        if starts.count == 2 { next.fulfill() }
        if starts.count > 2 { extra.fulfill() }
        XCTAssertTrue(video.receive(Data(repeating: UInt8(starts.count), count: video.range.count)))
      }
    defer { reader.close() }
    func read(_ count: Int) async {
      let actual = await Task.detached {
        var bytes = [UInt8](repeating: 0, count: count)
        return bytes.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32(count)) }
      }.value
      XCTAssertEqual(actual, Int32(count))
    }
    await read(1)
    await read(3 * unit - 2)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(starts, [0], "剩余 1 MiB 加 1 字节时不能预取第二段")
    await read(1)
    await fulfillment(of: [next], timeout: 2)
    await fulfillment(of: [extra], timeout: 0.1)
    XCTAssertEqual(starts, [0, Int64(4 * unit)])
  }

  func testDiscPOSTBoundsEachRangeAndContinuesThroughTailAndSeek() async throws {
    let chunk = 4 * 1024 * 1024
    let bytes = Data(repeating: 11, count: chunk) + Data(repeating: 57, count: chunk) + Data([23, 45, 67])
    let ranges = [0..<chunk, chunk..<(chunk * 2), (chunk * 2)..<bytes.count, 17..<(17 + chunk)]
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    let server = try await PlaybackHTTPFixture.start { request in
      let lines = request.lowercased().components(separatedBy: "\r\n")
      let header = lines.first { $0.hasPrefix("range:") } ?? ""
      let index = requests.withLock { values in values.append(header); return values.count - 1 }
      guard ranges.indices.contains(index), header == "range: bytes=\(ranges[index].lowerBound)-\(ranges[index].upperBound - 1)",
        !lines.contains(where: { $0.hasPrefix("if-range:") }) else {
        return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n".utf8)
      }
      let range = ranges[index]
      let contentRange = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(bytes.count)"
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: \(contentRange)\r\nContent-Length: \(range.count)\r\nETag: \"disc\"\r\nConnection: close\r\n\r\n".utf8)
        + bytes[range]
    }
    defer { server.cancel() }
    let api = try discAPI(server)
    defer { api.invalidate() }
    let file = DiscFileItem(storage: "local", path: "/film/00001.m2ts", type: "file", name: "00001.m2ts", size: Int64(bytes.count))
    var continuations = [Bool]()
    let failure = DiscReadFailure()
    let reader = MPStorageRangeReader(size: Int64(bytes.count), revision: DiscRevision(), lifetime: DiscLifetime(), failure: failure) { video in
      continuations.append(video.continuesWindow)
      _ = try await api.readDiscFile(file, video: video)
    }
    defer { reader.close() }
    let result = await Task.detached {
      var buffer = [UInt8](repeating: 0, count: 131_071)
      var data = Data()
      while true {
        let count = buffer.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
        if count <= 0 { XCTAssertEqual(count, 0); break }
        data.append(contentsOf: buffer.prefix(Int(count)))
      }
      XCTAssertEqual(reader.seek(offset: 17, whence: SEEK_SET), 17)
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 11)
      return data
    }.value
    XCTAssertEqual(result, bytes)
    XCTAssertEqual(requests.withLock { $0 }, ranges.map { "range: bytes=\($0.lowerBound)-\($0.upperBound - 1)" })
    XCTAssertEqual(continuations, [false, true, true, false])
    XCTAssertNil(failure.error)
  }

  func testDiscPOSTRejectsProxyErrorPagesWithoutReportingFileChanges() async throws {
    let file = DiscFileItem(storage: "local", path: "/film/00001.m2ts", type: "file", name: "00001.m2ts", size: 16)
    let server = try await PlaybackHTTPFixture.start { request in
      let lines = request.lowercased().components(separatedBy: "\r\n")
      if lines.contains("range: bytes=0-3") {
        return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-3/16\r\nContent-Length: 4\r\nETag: \"disc\"\r\nConnection: close\r\n\r\nabcd".utf8)
      }
      if lines.contains("range: bytes=4-7") {
        return Data("HTTP/1.1 200 OK\r\nContent-Type: Text/HTML; charset=utf-8\r\nContent-Length: 5\r\nConnection: close\r\n\r\nerror".utf8)
      }
      if lines.contains("range: bytes=8-11") {
        // 错误页与原文件等长，只有代理自己的 ETag 不同。
        return Data("HTTP/1.1 200 OK\r\nContent-Type: application/xhtml+xml\r\nETag: \"proxy\"\r\nContent-Length: 16\r\nConnection: close\r\n\r\n<html>err</html>".utf8)
      }
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Type: text/html\r\nContent-Range: bytes 12-15/16\r\nContent-Length: 4\r\nETag: \"disc\"\r\nConnection: close\r\n\r\noops".utf8)
    }
    defer { server.cancel() }
    let api = try discAPI(server)
    defer { api.invalidate() }
    let revision = DiscRevision()
    let starts: [Int64] = [4, 0, 4, 8, 12]
    for (index, start) in starts.enumerated() {
      let video = MPStorageTransfer.Video(range: start..<(start + 4), revision: revision) { _ in
        XCTAssertEqual(start, 0, "代理错误页不能交给播放器")
        return true
      }
      do {
        _ = try await api.readDiscFile(file, video: video)
        XCTAssertEqual(start, 0)
      } catch {
        XCTAssertNotEqual(start, 0)
        XCTAssertEqual(error as? DiscError, .range)
        XCTAssertTrue(DiscError.allowsServerFallback(error))
      }
      XCTAssertEqual(revision.strongETag, index == 0 ? nil : "\"disc\"")
    }
  }

  func testDiscPOSTStopsBeforeDeliveringReplacedOrResizedFile() async throws {
    let file = DiscFileItem(storage: "local", path: "/film/00001.m2ts", type: "file", name: "00001.m2ts", size: 8)
    let cases = [
      ("206 Partial Content", "bytes 4-7/8", "new", 4),
      ("206 Partial Content", "bytes 4-7/12", "old", 4),
      ("206 Partial Content", "bytes 4-5/6", "new", 2),
      ("416 Range Not Satisfiable", "bytes */3", "new", 0)
    ]
    for (status, range, tag, count) in cases {
      let server = try await PlaybackHTTPFixture.start { request in
        let lines = request.lowercased().components(separatedBy: "\r\n")
        if lines.contains("range: bytes=0-3") {
          return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-3/8\r\nContent-Length: 4\r\nETag: \"old\"\r\nConnection: close\r\n\r\nabcd".utf8)
        }
        XCTAssertTrue(lines.contains("range: bytes=4-7"))
        XCTAssertFalse(lines.contains { $0.hasPrefix("if-range:") })
        return Data("HTTP/1.1 \(status)\r\nContent-Range: \(range)\r\nContent-Length: \(count)\r\nETag: \"\(tag)\"\r\nConnection: close\r\n\r\n".utf8)
          + Data(repeating: 99, count: count)
      }
      defer { server.cancel() }
      let api = try discAPI(server)
      defer { api.invalidate() }
      let revision = DiscRevision()
      let first = MPStorageTransfer.Video(range: 0..<4, revision: revision) { _ in true }
      _ = try await api.readDiscFile(file, video: first)
      let next = MPStorageTransfer.Video(range: 4..<8, revision: revision, continuesWindow: true) { _ in
        XCTFail("不能交付新版本的字节")
        return false
      }
      do {
        _ = try await api.readDiscFile(file, video: next)
        XCTFail("原盘已经变化，必须停止读取")
      } catch {
        XCTAssertEqual(error as? DiscError, .changed, range)
        XCTAssertFalse(DiscError.allowsServerFallback(error), range)
        XCTAssertEqual(revision.strongETag, "\"old\"")
      }
    }
  }

  func testRealPOSTRangeConsecutiveClipSeeksDoNotRestartOrLeakCookies() async throws {
    let server = try await PlaybackHTTPFixture.start { request in
      let lower = request.lowercased()
      guard lower.hasPrefix("post /prefix/api/v1/storage/download "),
        lower.contains("authorization: bearer disc-test"), lower.contains("range: bytes=0-63\r\n"),
        lower.contains("accept-encoding: identity"), !lower.contains("cookie:") else {
        return Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8)
      }
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-63/64\r\nContent-Length: 64\r\nConnection: close\r\n\r\n".utf8)
        + Data(0..<64)
    }
    defer { server.cancel() }
    let api = try discAPI(server)
    defer { api.invalidate() }
    let file = DiscFileItem(storage: "local", path: "/library/BDMV/STREAM/00001.m2ts", type: "file", name: "00001.m2ts", size: 64)
    let lifetime = DiscLifetime()
    var starts = [Int64]()
    let failure = DiscReadFailure()
    let reader = MPStorageRangeReader(size: 64, revision: DiscRevision(), lifetime: lifetime, failure: failure) { video in
      starts.append(video.start)
      _ = try await api.readDiscFile(file, video: video)
    }
    await Task.detached {
      var byte: UInt8 = 0
      for i in 0..<64 {
        XCTAssertEqual(reader.seek(offset: Int64(i), whence: SEEK_SET), Int64(i))
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, UInt8(i))
      }
      XCTAssertEqual(reader.read(&byte, size: 1), 0)
      XCTAssertEqual(reader.seek(offset: 6, whence: SEEK_SET), 6)
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 6)
      XCTAssertEqual(reader.seek(offset: .max, whence: SEEK_CUR), -1)
    }.value
    XCTAssertEqual(starts, [0])
    XCTAssertNil(failure.error)
    lifetime.revoke()
    XCTAssertEqual(failure.error, .scope)
    XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), -1)
  }
}
