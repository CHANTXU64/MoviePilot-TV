import XCTest

@testable import MoviePilot_TV

/// 单集对应模块：服务器文件 ↔ TMDB 单集。读取流程用替身数据源。
final class EpisodeMatchingTests: XCTestCase {
  // MARK: 替身

  /// 没有 TMDB 单集编号的文件（比如只用 TVDB 刮削的 Emby）。
  private func file(
    _ id: String, season: Int? = 1, episode: Int?, end: Int? = nil, tmdb: Int? = nil, path: String? = nil,
    premiere: String? = nil, name: String? = nil, seriesID: String? = nil
  ) -> ServerMediaItem {
    ServerMediaItem(
      id: id, kind: .episode, name: name, seasonNumber: season, episodeNumber: episode, episodeNumberEnd: end,
      externalIDs: tmdb.map { ["tmdb": String($0)] } ?? [:], path: path, premiereDate: premiere, seriesID: seriesID)
  }

  /// 默认顺序第 1 季：第 1–6 集是 TMDB 101–106，第 n 集 2025-01-0n 播出。
  private let defaultSeason1: [TmdbEpisode] = (1...6).map {
    TmdbEpisode(id: 100 + $0, episodeNumber: $0, seasonNumber: 1, airDate: "2025-01-0\($0)")
  }

  /// 剧集组 g1 第 1 季：组内第 1、2 集是默认顺序的第 4、5 集（104、105）。
  private let groupSeason1: [TmdbEpisode] = [
    TmdbEpisode(id: 104, episodeNumber: 1, seasonNumber: 1, airDate: "2025-01-04"),
    TmdbEpisode(id: 105, episodeNumber: 2, seasonNumber: 1, airDate: "2025-01-05"),
  ]

  private var lists: [EpisodeListKey: [TmdbEpisode]] {
    [
      EpisodeListKey(episodeGroup: nil, season: 1): defaultSeason1,
      EpisodeListKey(episodeGroup: "g1", season: 1): groupSeason1,
    ]
  }

  private func record(
    _ path: String, season: String = "S01", episodes: String, group: String? = nil, date: String? = nil
  ) -> EpisodeTransferRecord {
    EpisodeTransferRecord(
      mediaID: "100", seasons: season, episodes: episodes, episodeGroup: group, path: path, date: date)
  }

  func testRecoveryUsesDateAfterLookupFailureButNeverDuringLookupOrAfterAmbiguousResult() throws {
    let video = file("old", season: 4, episode: 1, path: "/show/old.mkv", premiere: "2025-01-04", seriesID: "s")
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
    let cases: [(EpisodeLookupOutcome, Bool, Bool)] = [
      (.unresolved, true, false), (.unresolved, false, true), (.ambiguous, false, false), (.notFound, false, true)
    ]
    for (outcome, checking, automatic) in cases {
      let evidence = EpisodeEvidence(
        independentFiles: ["old"], lookups: ["old": outcome], checkingFiles: checking ? ["old"] : [])
      let native = ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [video], evidence: evidence)
      let index = groups.applying(to: native, hints: .init())
      let candidate = try XCTUnwrap(index.uncertainEpisodes(tmdbEpisodeID: 104).first)
      XCTAssertEqual(candidate.match.acceptsCardPlayback, automatic)
      XCTAssertEqual(index.playableEpisode(tmdbEpisodeID: 104) != nil, automatic)
      XCTAssertEqual(candidate.match.requiresManualConfirmation, !automatic)
    }
    let undated = file("old", season: 4, episode: 1, seriesID: "s")
    let unknown = EpisodeEvidence(lookups: ["old": .unresolved])
    let native = ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [undated], evidence: unknown)
    XCTAssertNil(groups.applying(to: native, hints: .init()).playableEpisode(tmdbEpisodeID: 104))
  }

  func testRecoveryCanReplaceOnlyTheCopiesAndSeasonsActuallyChecked() {
    let files = ["a", "b"].flatMap { (copy: String) in
      [3, 4].map { (season: Int) in
        file("\(copy)-\(season)", season: season, episode: 1, seriesID: copy)
      }
    }
    let baseline = ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files)
    func covered(_ coverage: EpisodeCopyCoverage, failed: Set<Int> = []) -> Set<String> {
      var index = baseline
      index.copyCoverage = coverage
      let checked = EpisodeGroupRecovery.Scope(index).verifiedCopies(excluding: failed)
      return Set(checked.compactMap { copy -> String? in
        guard let id = copy.seriesID, let season = copy.season else { return nil }
        return "\(id)-\(season)"
      })
    }
    XCTAssertEqual(covered(.init()), ["a-3", "a-4", "b-3", "b-4"])
    XCTAssertEqual(covered(.init(searched: ["b"])), ["b-3", "b-4"])
    XCTAssertEqual(covered(.init(failed: ["b"])), ["a-3", "a-4"])
    let partial = EpisodeCopyCoverage(unreadSeasons: ["a": [.init(id: nil, number: 4)]])
    XCTAssertEqual(covered(partial), ["a-3", "b-3", "b-4"])
    XCTAssertEqual(covered(partial, failed: [3]), ["b-4"])
    XCTAssertTrue(covered(.init(), failed: [3, 4]).isEmpty)
  }

  func testRecoveryConflictSurvivesPartialHistoryOnlyForTheSameFile() throws {
    let path = "/mp/Show/File.mkv"
    let records = [record(path, season: "S04", episodes: "E01"), record(path, season: "S04", episodes: "E02")]
    let full = TransferRecordQuery.Batch(
      queries: ["A": .init(records: records, seenIDs: nil, total: 2)], order: ["A"])
    var partial = TransferRecordQuery.Batch(exhausted: true)
    partial.preserveConflicts(from: full)
    var retry = TransferRecordQuery.Batch(failed: true)
    retry.preserveConflicts(from: partial)
    let evidence = EpisodeTransferEvidence(batch: retry, prefixes: [])
    let direct = file("direct", season: 4, episode: 1, path: path, seriesID: "s")
    let moved = file("other", season: 4, episode: 1, path: "/tv/Show/File.mkv", seriesID: "t")
    let sibling = file("sibling", season: 4, episode: 1, path: "/tv/Show/File.mp4", seriesID: "t")
    let tied = file("tied", season: 4, episode: 1, path: "/tv2/Show/File.mkv", seriesID: "u")
    XCTAssertEqual(evidence.conflictingFiles(in: [direct, moved]), [path])
    XCTAssertEqual(evidence.conflictingFiles(in: [moved, sibling]), [try XCTUnwrap(moved.path)])
    XCTAssertTrue(evidence.conflictingFiles(in: [moved, tied]).isEmpty)
    XCTAssertTrue(evidence.conflictingFiles(in: [sibling]).isEmpty)
    XCTAssertTrue(EpisodeTransferEvidence().conflictingFiles(in: [direct]).isEmpty)
  }

  func testOnlyConflictingRecordsForOnePathRestrictGroupRecovery() throws {
    let path = "/emby/Show/s04.mkv"
    let video = file("old", season: 4, episode: 1, path: path, premiere: "2025-01-04", seriesID: "s")
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
    for (first, second, manual) in [
      (path, path, true), ("/mp/Show/s04.mkv", "/mp/Show/s04.mkv", true),
      ("/a/Show/s04.mkv", "/b/Show/s04.mkv", false), ("/a/A/s04.mkv", "/b/B/s04.mkv", false)
    ] {
      let records = [record(first, season: "S04", episodes: "E01"), record(second, season: "S04", episodes: "E02")]
      let native = ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [video], records: records)
      let index = groups.applying(to: native, hints: .init())
      let candidate = try XCTUnwrap(index.uncertainEpisodes(tmdbEpisodeID: 104).first)
      XCTAssertEqual(candidate.match.requiresManualConfirmation, manual, "\(first) / \(second)")
      XCTAssertEqual(candidate.match.acceptsCardPlayback, !manual)
      XCTAssertEqual(index.playableEpisode(tmdbEpisodeID: 104) == nil, manual)
    }
  }

  func testSharedRecoveryPathIsManualOnlyForCompetingPositions() throws {
    let first = file("one", season: 4, episode: 1, path: "/show/old.mkv", premiere: "2025-01-04", seriesID: "s")
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
    for number in [1, 2] {
      let second = file("two", season: 4, episode: number, path: "/show/old.mkv", premiere: "2025-01-05", seriesID: "s")
      let native = ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [first, second])
      let index = groups.applying(to: native, hints: .init())
      for id in Set([104, 103 + number]) {
        let files = index.uncertainEpisodes(tmdbEpisodeID: id)
        XCTAssertFalse(files.isEmpty)
        XCTAssertTrue(files.allSatisfy { $0.match.requiresManualConfirmation == (number == 2) })
        XCTAssertEqual(index.playableEpisode(tmdbEpisodeID: id) == nil, number == 2)
      }
    }
  }

  func testDirectRecoveryDoesNotReassignAnExistingPathOrInferACombinedFile() {
    let videos = [
      file("known", episode: 1, tmdb: 101, path: "/library/one.mkv", seriesID: "show"),
      file("numbered", episode: 2, path: "/library/two.mkv", seriesID: "show"),
      file("alias", season: 4, episode: 1, path: "/library/one.mkv", seriesID: "show"),
      file("alias2", season: 4, episode: 2, path: "/library/two.mkv", seriesID: "show"),
      file("pair", season: 4, episode: 1, end: 2, path: "/library/pair.mkv", seriesID: "show"),
      file("missing", season: 4, episode: 1, path: "/library/old.mkv", premiere: "2025-01-04")
    ]
    let native = ServerEpisodeIndex(
      serverName: "emby", hasSeries: true, episodes: videos, lists: lists, listedSeriesIDs: ["missing": "show"])
    XCTAssertEqual(native.unplacedFiles.map(\.id), ["missing"])
    var directory = EpisodeGroupRecovery()
    directory.include(group: "split", season: 4, list: groupSeason1, count: 2)
    let recovered = directory.applying(to: native, hints: .init())
    XCTAssertEqual(recovered.confirmedEpisodes(tmdbEpisodeID: 101), native.confirmedEpisodes(tmdbEpisodeID: 101))
    XCTAssertEqual(recovered.uncertainEpisodes(tmdbEpisodeID: 102), native.uncertainEpisodes(tmdbEpisodeID: 102))
    XCTAssertEqual(recovered.playableEpisode(tmdbEpisodeID: 104)?.id, "missing")
    XCTAssertNil(recovered.playableEpisode(tmdbEpisodeID: 105))
  }

  func testInvalidDefaultIdentityIsNotAMissingEpisodeNumber() {
    let video = file("one", episode: 1, premiere: "2025-01-04", seriesID: "show")
    let defaultKey = EpisodeListKey(episodeGroup: nil, season: 1)
    let second = TmdbEpisode(id: 104, episodeNumber: 2, airDate: "2025-01-04")
    for first in [[TmdbEpisode(id: nil, episodeNumber: 1)],
                  [TmdbEpisode(id: 101, episodeNumber: 1), TmdbEpisode(id: 102, episodeNumber: 1)]] {
      let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [video],
        lists: [defaultKey: first + [second]], permitsNumberPlayback: true)
      var groups = EpisodeGroupRecovery()
      groups.include(group: "other", season: 1, list: groupSeason1, count: 2)
      let checked = groups.applying(to: native, hints: .init())
      XCTAssertTrue(checked.unplacedFiles.isEmpty)
      XCTAssertTrue(checked.uncertainEpisodes(tmdbEpisodeID: 104).isEmpty)
      XCTAssertNil(checked.playableEpisode(tmdbEpisodeID: 104))
    }
  }

  func testRecoveredSeasonChecksKnownIDsOnlyInTheSameCopy() {
    let anchor = file("known", season: 4, episode: 1, tmdb: 201, seriesID: "a")
    let second = file("second", season: 4, episode: 2, premiere: "2025-01-05", seriesID: "a")
    let other = file("other", season: 4, episode: 2, premiere: "2025-01-05", seriesID: "b")
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
    for files in [[anchor, second], [anchor, second, other]] {
      let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: files, permitsNumberPlayback: true)
      let checked = groups.applying(to: native, hints: .init())
      let choices = checked.uncertainEpisodes(tmdbEpisodeID: 105)
      XCTAssertEqual(choices.first { $0.item.id == "second" }?.match.recovery, .conflict)
      XCTAssertNil(checked.numberMatches["second"])
      XCTAssertEqual(checked.playableEpisode(tmdbEpisodeID: 201)?.id, "known")
      XCTAssertEqual(checked.playableEpisode(tmdbEpisodeID: 105)?.id, files.count == 2 ? nil : "other")
    }
  }

  func testNativeDatesAllowSingleEmbyCardOnlyWithoutConflictingEvidence() {
    func allowed(
      _ date: String?, end: Int? = nil, records: [EpisodeTransferRecord] = [],
      lookup: EpisodeLookupOutcome? = nil, checking: Bool = false
    ) -> Bool {
      let path = "/tv/show/e1.mkv"
      let item = file("e1", episode: 1, end: end, path: path, premiere: date, seriesID: "s1")
      var evidence = EpisodeEvidence()
      evidence.lookups[item.id] = lookup
      if checking { evidence.checkingFiles.insert(item.id) }
      let index = ServerEpisodeIndex(
        serverName: "emby", hasSeries: true, episodes: [item], lists: lists, records: records, evidence: evidence)
      return index.uncertainEpisodes(tmdbEpisodeID: 101).first?.match.acceptsCardPlayback == true
    }
    XCTAssertTrue(allowed("2025-01-02"))
    XCTAssertFalse(allowed("2024-12-29"))
    XCTAssertFalse(allowed(nil))
    XCTAssertFalse(allowed("2025-01-01", end: 2))
    XCTAssertTrue(allowed("2025-01-01", lookup: .unresolved))
    XCTAssertFalse(allowed("2025-01-01", lookup: .unresolved, checking: true))
    for lookup in [EpisodeLookupOutcome.ambiguous, .conflicting] {
      XCTAssertFalse(allowed("2025-01-01", lookup: lookup))
    }
    XCTAssertFalse(allowed("2025-01-01", records: [
      record("/tv/show/e1.mkv", episodes: "E01"), record("/tv/show/e1.mkv", episodes: "E02")
    ]))
  }

  func testSeasonDatesBridgeAMissingDateOnlyWithIndependentEvidenceInTheSameCopy() {
    let dates = ["2026-04-01", "2026-04-08", "2026-04-15", "2026-04-22"]
    func resolve(
      _ days: [String], rival: String? = "2021-04-01", last: String? = nil, broken: Bool = false,
      calendar: [String]? = nil
    ) -> ServerEpisodeIndex {
      let items = days.enumerated().map {
        file("e\($0.offset)", season: 4, episode: $0.offset + 1, premiere: $0.element, seriesID: "s1")
      } + [file("missing", season: 4, episode: 4, premiere: last, seriesID: "s1"),
           file("other", season: 4, episode: 4, seriesID: "s2")]
      let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: items, permitsNumberPlayback: true)
      var groups = EpisodeGroupRecovery()
      let list = (calendar ?? dates).enumerated().map {
        TmdbEpisode(id: 401 + $0.offset, episodeNumber: $0.offset + 1, airDate: $0.element)
      }
      groups.include(group: "split", season: 4, list: list, count: 4)
      groups.include(group: "old", season: 4, list: (1...4).map {
        TmdbEpisode(id: 500 + $0, episodeNumber: $0, airDate: rival)
      }, count: broken ? 5 : 4)
      return groups.applying(to: native, hints: .init())
    }
    let days = Array(dates.prefix(3))
    let result = resolve(days)
    XCTAssertEqual(result.numberMatches["missing"]?[404]?.acceptsCardPlayback, true)
    XCTAssertEqual(result.numberMatches["missing"]?[404]?.airDate, .unknown)
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 404)?.id, "missing")
    XCTAssertNil(result.numberMatches["other"])
    XCTAssertFalse(result.uncertainEpisodes(tmdbEpisodeID: 504).contains { $0.item.id == "missing" })
    XCTAssertNil(resolve(Array(days.prefix(2))).numberMatches["missing"])
    XCTAssertNil(resolve(days, rival: nil).numberMatches["missing"])
    XCTAssertNil(resolve(days, last: "2023-04-22").numberMatches["missing"])
    XCTAssertNil(resolve(days, broken: true).numberMatches["missing"])
    XCTAssertEqual(resolve(days, last: "  ").numberMatches["missing"]?[404]?.recovery, .dated)
    let consecutive = ["2026-04-01", "2026-04-02", "2026-04-03", "2026-04-04"]
    XCTAssertNil(resolve(Array(repeating: "2026-04-02", count: 3), calendar: consecutive).numberMatches["missing"])
    XCTAssertNil(resolve(Array(consecutive.prefix(3)), calendar: Array(repeating: "2026-04-02", count: 4)).numberMatches["missing"])
  }

  func testMultipleOrdersRequireOnePositiveDateAndEveryCompetitorRuledOut() {
    let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [
      file("f", season: 4, episode: 1, premiere: "2025-01-04", seriesID: "show")
    ], permitsNumberPlayback: true)
    var groups = EpisodeGroupRecovery()
    groups.include(group: "old", season: 4, list: [TmdbEpisode(id: 201, episodeNumber: 1, airDate: "2021-01-04")], count: 1)
    groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
    let resolved = groups.applying(to: native, hints: .init())
    XCTAssertEqual(resolved.playableEpisode(tmdbEpisodeID: 104)?.id, "f")
    XCTAssertTrue(resolved.uncertainEpisodes(tmdbEpisodeID: 201).isEmpty)
    XCTAssertEqual(resolved.numberMatches["f"]?[104]?.recovery, .dated)

    func assertManual(_ index: ServerEpisodeIndex, line: UInt = #line) {
      XCTAssertNil(index.numberMatches["f"], line: line)
      for id in [104, 201] {
        XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: id).first?.match.recovery, .ambiguous, line: line)
      }
    }
    assertManual(groups.applying(to: native, hints: .init(), manual: true))
    assertManual(groups.applying(to: native, hints: .init(), unverified: [4]))
    for otherDate: String? in [nil, "bad", "2025-01-05"] {
      var competing = groups
      competing.include(group: "extra", season: 4, list: [TmdbEpisode(id: 201, episodeNumber: 1, airDate: otherDate)], count: 1)
      assertManual(competing.applying(to: native, hints: .init()))
    }
    var missing = groups
    missing.include(group: "empty", season: 4, list: [], count: 1)
    let partial = missing.applying(to: native, hints: .init())
    XCTAssertEqual(partial.numberMatches["f"]?[104]?.recovery, .dated)
    XCTAssertTrue(partial.uncertainEpisodes(tmdbEpisodeID: 201).isEmpty)
    XCTAssertTrue(partial.recoveryFailures.contains(4), "允许起播不代表能判定其他集缺失")
    assertManual(missing.applying(to: native, hints: .init(), unverified: [4]))
    var knownConflict = native
    knownConflict.previousRecoveryIDs["f"] = .init(first: [104, 201])
    assertManual(missing.applying(to: knownConflict, hints: .init()))
    var inconsistent = groups
    inconsistent.include(group: "extra", season: 4, list: [TmdbEpisode(id: 104, episodeNumber: 1, airDate: "2021-01-01")], count: 1)
    assertManual(inconsistent.applying(to: native, hints: .init()))
  }

  func testFailedGroupCannotWinOrHideAnotherPositiveDate() {
    let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [
      file("f", season: 4, episode: 1, premiere: "2025-01-04", seriesID: "show")
    ], permitsNumberPlayback: true)
    for rival: String? in [nil, "2021-01-01", "2025-01-04"] {
      var groups = EpisodeGroupRecovery()
      groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
      // 分集表与季表长度不符，仍可显示手选文件，但不能据此授予自动播放许可。
      groups.include(group: "other", season: 4, list: [TmdbEpisode(id: 201, episodeNumber: 1, airDate: rival)], count: 2)
      let row = groups.applying(to: native, hints: .init())
      XCTAssertEqual(row.numberMatches["f"]?[104]?.acceptsCardPlayback == true, rival != "2025-01-04")
      XCTAssertNil(row.playableEpisode(tmdbEpisodeID: 201))
    }
  }

  func testOnlyAnchorsInTheSameCopyCanEliminateACompetingOrder() {
    let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [
      file("known", season: 4, episode: 1, tmdb: 104, seriesID: "a"),
      file("a2", season: 4, episode: 2, premiere: "2025-01-05", seriesID: "a"),
      file("b2", season: 4, episode: 2, premiere: "2025-01-05", seriesID: "b")
    ], permitsNumberPlayback: true)
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: groupSeason1, count: 2)
    groups.include(group: "other", season: 4, list: [
      TmdbEpisode(id: 201, episodeNumber: 1), TmdbEpisode(id: 202, episodeNumber: 2, airDate: "2025-01-05")
    ], count: 2)
    let result = groups.applying(to: native, hints: .init())
    XCTAssertEqual(result.numberMatches["a2"]?[105]?.recovery, .dated)
    XCTAssertNil(result.numberMatches["b2"])
    XCTAssertEqual(result.uncertainEpisodes(tmdbEpisodeID: 202).map(\.item.id), ["b2"])
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 104)?.id, "known")
  }

  func testDifferentTranslationsDoNotEstablishOrDisproveARecoveredNumber() throws {
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: [
      TmdbEpisode(id: 401, episodeNumber: 1, name: "梦的延续", airDate: "2026-04-05")
    ], count: 1)
    let sources: [(String, String?, UncertainEpisodeMatch.Recovery)] = [
      ("夢の続き", "2026-04-05", .dated),
      ("梦的延续", "2026-03-01", .conflict), ("夢の続き", nil, .numbered),
    ]
    for (name, date, expected) in sources {
      let item = file("f", season: 4, episode: 1, premiere: date, name: name, seriesID: "show")
      let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [item], permitsNumberPlayback: true)
      let index = groups.applying(to: native, hints: .init())
      let match = try XCTUnwrap(index.uncertainEpisodes(tmdbEpisodeID: 401).first?.match)
      XCTAssertEqual(match.recovery, expected)
      XCTAssertEqual(match.acceptsCardPlayback, expected == .dated)
      XCTAssertTrue(index.confirmedEpisodes(tmdbEpisodeID: 401).isEmpty)
    }
  }

  func testVerifiedSingleFileLeavesOnlyItsChosenEpisodeAndPreservesOtherCopies() {
    let first = file("one", season: 4, episode: 1, seriesID: "a")
    let other = file("other", season: 4, episode: 1, seriesID: "b")
    let native = ServerEpisodeIndex(serverName: "mp", hasSeries: true, episodes: [first, other], permitsNumberPlayback: true)
    var groups = EpisodeGroupRecovery()
    groups.include(group: "split", season: 4, list: [TmdbEpisode(id: 401, episodeNumber: 1)], count: 1)
    var unique = groups.applying(to: native, hints: .init())
    unique.preferVerified(first, for: 401, order: 1)
    XCTAssertEqual(unique.unplacedFiles.map(\.id), ["other"])
    groups.include(group: "more", season: 4, list: [TmdbEpisode(id: 501, episodeNumber: 1)], count: 1)
    let again = groups.applying(to: unique, hints: .init())
    XCTAssertEqual(again.playableEpisode(tmdbEpisodeID: 401)?.id, "one")
    XCTAssertEqual(again.uncertainEpisodes(tmdbEpisodeID: 501).map(\.item.id), ["other"])

    // 分别覆盖只有候选、另有已核实副本的两个目标。单次手选本身不建立归属。
    var pending = groups.applying(to: native, hints: .init())
    XCTAssertEqual(pending.uncertainEpisodes(tmdbEpisodeID: 501).count, 2)
    pending.preferVerified(other, for: 501, order: 0)
    XCTAssertEqual(pending.uncertainEpisodes(tmdbEpisodeID: 401).map(\.item.id), ["one"])
    pending.preferVerified(first, for: 401, order: 1)
    XCTAssertFalse(pending.additionalCandidates[501]?.contains { $0.item.id == first.id } == true)
    XCTAssertEqual(pending.playableEpisode(tmdbEpisodeID: 501)?.id, "other")
    XCTAssertTrue(pending.unplacedFiles.isEmpty)
    XCTAssertTrue(pending.coverageByFile.isEmpty)
  }

  func testGroupHintsFilterSidecarsAndOnlyOrderEquivalentNewCandidates() throws {
    let index = ServerEpisodeIndex(serverName: "甲", hasSeries: true, episodes: [
      file("unrelated", season: 0, episode: 1, seriesID: "show"),
      file("first", season: 3, episode: 1, seriesID: "a"),
      file("second", season: 4, episode: 1, seriesID: "b")
    ], permitsNumberPlayback: true)
    XCTAssertEqual(index.unplacedFiles.map(\.id), ["first", "second"])
    var groups = EpisodeGroupRecovery()
    groups.include(group: "a", season: 3, list: groupSeason1, count: 2)
    groups.include(group: "b", season: 4, list: groupSeason1, count: 2)
    let video = record("/tv/show.MKV", season: "S04", episodes: "E01", group: "b")
    let alt = record("/tv/old.strm", season: "S04", episodes: "E01", group: "a")
    let subs = ["SRT", "ass", "SSA", "vtt", "sup", "nfo"].map {
      record("/tv/show.\($0)", season: "S04", episodes: "E01", group: "a")
    }
    func selected(_ records: [EpisodeTransferRecord], complete: Bool = true) -> String? {
      let result = groups.applying(to: index, hints: .init(records: records, complete: complete))
      XCTAssertTrue(result.confirmedEpisodes(tmdbEpisodeID: 104).isEmpty)
      return result.uncertainEpisodes(tmdbEpisodeID: 104).first?.item.id
    }
    XCTAssertEqual(selected([]), "first")
    XCTAssertEqual(selected([video] + subs), "second")
    XCTAssertEqual(selected([video, alt]), "first")
    XCTAssertEqual(selected([video], complete: false), "first")
  }

  func testRecoveredFileDoesNotPreemptOriginalOnAnotherServerOrStopLocalQueue() throws {
    let first = ServerEpisodeIndex(serverName: "甲", hasSeries: true, episodes: [
      file("f", season: 4, episode: 1, premiere: "2025-01-04", seriesID: "show")
    ], permitsNumberPlayback: true)
    let second = ServerEpisodeIndex(serverName: "乙", hasSeries: true, episodes: [
      file("existing", episode: 4, seriesID: "show")
    ], lists: lists, permitsNumberPlayback: true)
    let target = MoviePilotEpisode.list(defaultSeason1, season: 1)[3]
    var groups = EpisodeGroupRecovery()
    groups.include(group: "a", season: 4, list: groupSeason1, count: 2)
    groups.include(group: "b", season: 4, list: groupSeason1, count: 2)
    let recovered = groups.applying(to: first, hints: .init())
    let a = ServerEpisodeLookup.loaded(recovered.forDisplay(group: "all"))
    let b = ServerEpisodeLookup.loaded(second.forDisplay(group: "all"))
    for pair in [[a,b], [b,a]] {
      XCTAssertEqual(EpisodeAvailability.resolve(target, lookups: pair), b.availability(of: target))
      XCTAssertEqual(EpisodeAvailability.serverFile(target, lookups: pair)?.item.id, "existing")
    }
    guard case .playable(let local) = EpisodeQueueStatus.resolve(target, current: a, others: [b]) else {
      return XCTFail("甲服已有可接播文件")
    }
    XCTAssertEqual(local.id, "f")
    XCTAssertTrue(recovered.coverageByFile.isEmpty)
    XCTAssertEqual(recovered.numberMatches["f"]?.keys.sorted(), [104])
  }

  func testOnlyAlignedGroupSizesAllowAutomaticRecoveryAndDoNotChangeNativeMatches() throws {
    let existing = file("regular", episode: 1, tmdb: 101, seriesID: "show")
    let missing = file("extra", season: 4, episode: 2, premiere: "2025-01-05", seriesID: "show")
    let native = ServerEpisodeIndex(
      serverName: "甲", hasSeries: true, episodes: [existing, missing], permitsNumberPlayback: true)
    for count: Int? in [1, 2, 3, nil] {
      var group = EpisodeGroupRecovery()
      group.include(group: "split", season: 4, list: groupSeason1, count: count)
      let recovered = group.applying(to: native, hints: .init())
      let row = try XCTUnwrap(recovered.uncertainEpisodes(tmdbEpisodeID: 105).first)
      let aligned = count == nil || count == groupSeason1.count
      XCTAssertEqual(row.match.acceptsCardPlayback, aligned)
      XCTAssertEqual(row.match.requiresManualConfirmation, !aligned)
      XCTAssertEqual(recovered.playableEpisodes(tmdbEpisodeID: 105, forQueue: true).first?.id, aligned ? "extra" : nil)
      XCTAssertEqual(recovered.playableEpisode(tmdbEpisodeID: 101), native.playableEpisode(tmdbEpisodeID: 101))
    }
  }

  func testGroupRecoveryCannotEliminateAmbiguityUsingOccupiedEpisodeOrTruncatedList() {
    let original = ServerEpisodeIndex(serverName: "甲", hasSeries: true, episodes: [
      file("known", episode: 4, tmdb: 104, seriesID: "show"),
      file("f", season: 4, episode: 1, premiere: "2025-01-04", seriesID: "show")
    ], permitsNumberPlayback: true)
    for count in [1, 2] {
      var groups = EpisodeGroupRecovery()
      groups.include(group: "other", season: 4, list: [TmdbEpisode(id: 400, episodeNumber: 1, airDate: "2025-01-04")], count: count)
      if count == 1 { groups.include(group: "a", season: 4, list: groupSeason1, count: 2) }
      let index = groups.applying(to: original, hints: .init())
      XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 400).first?.match.recovery, .ambiguous)
      XCTAssertNil(index.playableEpisode(tmdbEpisodeID: 400))
      XCTAssertEqual(index.playableEpisode(tmdbEpisodeID: 104)?.id, "known")
      XCTAssertNil(index.numberMatches["f"])
      XCTAssertTrue(index.coverageByFile.isEmpty)
    }
  }

  private func index(_ files: [ServerMediaItem], records: [EpisodeTransferRecord] = []) -> ServerEpisodeIndex {
    ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files, lists: lists, records: records)
  }

  // MARK: 整理记录

  func testTransferRecordKeepsWhatMatchingNeedsAndToleratesBadFields() throws {
    let records = try JSONDecoder().decode(
      [EpisodeTransferRecord].self,
      from: Data(
        #"""
        [
          {"media_source":"themoviedb","media_id":"100","type":"电视剧","seasons":"S01","episodes":"E05-E06",
           "episode_group":"g1","dest":"/media/a.mkv","dest_fileitem":{"path":"/media/tv/a.mkv","size":"x"},
           "status":true,"date":"2026-01-01 10:00:00"},
          {"media_source":"tmdb","media_id":100,"seasons":"S01","episodes":"E07","dest":"/media/b.mkv","status":1,
           "dest_fileitem":"坏掉的文件项"},
          {"media_source":"themoviedb","media_id":"100","type":"电视剧","seasons":"S01","episodes":"E08","status":false},
          {"media_source":"douban","media_id":"100","type":"电视剧","seasons":"S01","episodes":"E09","status":true},
          {"media_source":"themoviedb","media_id":"100","type":"电影","status":true}
        ]
        """#.utf8))
    XCTAssertEqual(records.count, 5, "单个字段坏掉只丢它")
    XCTAssertEqual(records[0].path, "/media/tv/a.mkv", "整理后的文件项路径优先")
    XCTAssertEqual(
      records[0].placement,
      EpisodePlacement(list: EpisodeListKey(episodeGroup: "g1", season: 1), episodes: [5, 6]))
    XCTAssertEqual(records[1].path, "/media/b.mkv", "文件项坏掉时用 dest")
    XCTAssertEqual(records.map { $0.belongs(toSeries: 100) }, [true, true, false, false, false], "只要这部剧成功整理的电视剧记录")
    XCTAssertFalse(records[0].belongs(toSeries: 200))
  }

  func testRecordPlacementNeedsOneSeasonAndReadableEpisodes() {
    XCTAssertEqual(record("/a/b.mkv", episodes: "E01,E03").placement?.episodes, [1, 3])
    XCTAssertNil(record("/a/b.mkv", season: "S01-S02", episodes: "E01").placement, "一个文件不会跨季")
    XCTAssertNil(record("/a/b.mkv", episodes: "第一集").placement)
    XCTAssertNil(record("/a/b.mkv", episodes: "E1-E999").placement, "范围大得不像一个文件")
    XCTAssertEqual(
      record("/a/b.mkv", season: "S00", episodes: "E02").placement?.list, EpisodeListKey(episodeGroup: nil, season: 0),
      "特别篇是第 0 季")
  }

  func testTransferPathMatchingIgnoresMountPointsCaseAndExtension() {
    let record = record("/media/电视剧/长风渡 (2023)/Season 1/长风渡 - S01E05.mkv", episodes: "E05")
    for path in [
      "/data/tv/长风渡 (2023)/Season 1/长风渡 - S01E05.mkv",
      #"\\nas\video\season 1\长风渡 - s01e05.MKV"#,
      "/strm/长风渡/Season 1/长风渡 - S01E05.strm",
    ] {
      XCTAssertEqual(index([file("e5", episode: 5, path: path)], records: [record]).availability(of: 105), .playable(server: "emby"))
    }
    for path in ["/data/Season 2/长风渡 - S01E05.mkv", "长风渡 - S01E05.mkv", nil] {
      XCTAssertTrue(index([file("e5", episode: 5, path: path)], records: [record]).confirmedEpisodes(tmdbEpisodeID: 105).isEmpty)
    }
  }

  // MARK: 播出日期

  func testAirDatesWithinADayMatch() {
    XCTAssertEqual(AirDateCheck.compare(server: "2025-01-05T00:00:00.0000000Z", moviePilot: "2025-01-05"), .matches)
    XCTAssertEqual(
      AirDateCheck.compare(server: "2025-01-04T16:00:00Z", moviePilot: "2025-01-05"), .matches, "按 UTC 存会早一天")
    XCTAssertEqual(AirDateCheck.compare(server: "2025-02-28", moviePilot: "2025-03-01"), .matches, "跨月也按天算")
    XCTAssertEqual(
      AirDateCheck.compare(server: "2025-01-03T00:00:00Z", moviePilot: "2025-01-05"),
      .differs(server: "2025-01-03", moviePilot: "2025-01-05"))
    XCTAssertEqual(AirDateCheck.compare(server: nil, moviePilot: "2025-01-05"), .unknown)
    XCTAssertEqual(AirDateCheck.compare(server: "2025-13-01", moviePilot: "2025-01-05"), .unknown, "格式不对不比")
    XCTAssertEqual(AirDateCheck.compare(server: "2025-01-05", moviePilot: ""), .unknown)
  }

  // MARK: 三步对应

  func testFileMatchedByTransferRecordIsConfirmedEvenWithoutNumbers() {
    // Emby 没解析出季号集号；整理记录说它是剧集组 g1 的第 1 季第 2 集，也就是 TMDB 105。
    let unnumbered = file(
      "e1", season: nil, episode: nil, path: "/data/tv/长风渡/Season 1/长风渡 - S01E02.mkv")
    let index = index(
      [unnumbered], records: [record("/media/长风渡/Season 1/长风渡 - S01E02.mkv", episodes: "E02", group: "g1")])
    XCTAssertEqual(index.availability(of: 105), .playable(server: "emby"))
    XCTAssertEqual(index.confirmedEpisodes(tmdbEpisodeID: 105).map(\.id), ["e1"])
    XCTAssertEqual(index.summary.byTransferRecord, 1)
    XCTAssertEqual(
      ServerEpisodeIndex.listRequest(
        for: [unnumbered], records: [record("/media/长风渡/Season 1/长风渡 - S01E02.mkv", episodes: "E02", group: "g1")]).all,
      [EpisodeListKey(episodeGroup: "g1", season: 1)], "只读记录用的那份集列表")
  }

  func testConflictingRecordsForOneFileFallBackToNumbers() {
    // 同一个文件被整理过两次、记录说法不一：不知道哪条对，改按季号集号（不确定）。
    let path = "/data/Season 1/长风渡 - S01E02.mkv"
    let index = index(
      [file("e1", episode: 2, path: path)],
      records: [record(path, episodes: "E02"), record(path, episodes: "E03")])
    XCTAssertEqual(index.confirmedEpisodes(tmdbEpisodeID: 102), [])
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 102).map(\.item.id), ["e1"])
    XCTAssertEqual(index.playableEpisode(tmdbEpisodeID: 102)?.id, "e1")
    XCTAssertTrue(index.availability(of: 103).allowsTrial)
  }

  func testLongerPathSuffixSeparatesCopiesWithTheSameFilenameAndSeasonFolder() {
    let files = [
      file("a", episode: 1, path: "/emby/A剧/Season 1/E01.mkv"),
      file("b", episode: 1, path: "/emby/A剧第一季/Season 1/E01.mkv"),
    ]
    let records = [
      record("/mp/A剧/Season 1/E01.mkv", episodes: "E01"),
      record("/mp/A剧第一季/Season 1/E01.mkv", episodes: "E02"),
    ]
    let matched = index(files, records: records)
    XCTAssertEqual(matched.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["a"])
    XCTAssertEqual(matched.confirmedEpisodes(tmdbEpisodeID: 102).map(\.id), ["b"])
    let oneRecord = index(files, records: [records[0]])
    XCTAssertEqual(oneRecord.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["a"])
    XCTAssertEqual(oneRecord.summary.byTransferRecord, 1)
  }

  func testFullPathWinsButEquallyStrongCompetingCopiesNeedConfirmation() {
    let files = [
      file("a", episode: 1, path: "/a/Show/Season 1/E01.mkv"),
      file("b", episode: 1, path: "/b/Show/Season 1/E01.mkv"),
    ]
    let exact = record("/b/Show/Season 1/E01.mkv", episodes: "E02")
    let tied = record("/mp/Show/Season 1/E01.mkv", episodes: "E01")
    let matched = index(files, records: [tied, exact])
    XCTAssertEqual(matched.confirmedEpisodes(tmdbEpisodeID: 102).map(\.id), ["b"])
    XCTAssertEqual(matched.uncertainEpisodes(tmdbEpisodeID: 101).map(\.item.id), ["a"])
    let ambiguous = index(files, records: [tied])
    XCTAssertEqual(ambiguous.uncertainEpisodes(tmdbEpisodeID: 101).map(\.item.id), ["a", "b"])
  }

  func testNativeNumbersBeatAContradictorySuffixForCardAndQueueInEitherOrder() throws {
    let one = file("one", episode: 1, path: "/library/Show/one.mkv")
    let two = file("two", episode: 2, path: "/library/Show/two.mkv")
    let wrong = record("/mp/Show/two.mkv", episodes: "E01")
    let exact = record("/library/Show/one.mkv", episodes: "E01")
    let episodes = MoviePilotEpisode.list(defaultSeason1, season: 1)
    for files in [[one, two], [two, one]] {
      for records in [[wrong], [wrong, exact], [exact, wrong]] {
        for complete in [true, false] {
          let result = ServerEpisodeIndex(
            serverName: "emby", hasSeries: true, episodes: files, lists: lists,
            history: .init(records: records, complete: complete))
          for (target, expected) in zip(episodes, [one, two]) {
            let id = try XCTUnwrap(target.tmdbEpisodeID)
            XCTAssertEqual(result.playableEpisodes(tmdbEpisodeID: id).map(\.id), [expected.id])
            XCTAssertEqual(EpisodeAvailability.serverFile(target, lookups: [.loaded(result)])?.item.id, expected.id)
            guard case .playable(let queued) = EpisodeQueueStatus.resolve(target, current: .loaded(result), others: [])
            else { return XCTFail("原生编号一致的文件应该能连播") }
            XCTAssertEqual(queued.id, expected.id)
          }
        }
      }
    }
  }

  func testRecordConfidenceIsStableAcrossCopiesAndKeepsTheVerifiedPreferenceFirst() {
    let identified = file("tmdb", episode: 1, tmdb: 101)
    let exact = file("exact", episode: 3, path: "/library/Show/exact.mkv")
    let aligned = file("aligned", episode: 1, path: "/library/Show/aligned.mkv")
    let bare = file("bare", episode: nil, path: "/library/Show/bare.mkv")
    let records = [
      record("/library/Show/exact.mkv", episodes: "E01"),
      record("/mp/Show/aligned.mkv", episodes: "E01"),
      record("/mp/Show/bare.mkv", episodes: "E01"),
    ]
    for files in [[bare, aligned, exact, identified], [identified, exact, aligned, bare]] {
      var result = index(files, records: records)
      XCTAssertEqual(result.playableEpisodes(tmdbEpisodeID: 101).map(\.id), ["tmdb", "exact", "aligned", "bare"])
      result.preferVerified(aligned, for: 101, order: 0)
      XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 101)?.id, "aligned")
    }
  }

  func testWeakClaimCompetesByEpisodeIdentityAcrossDifferentNumberingOrders() {
    let grouped = file("grouped", episode: 1, path: "/library/Show/grouped.mkv")
    let other = file("other", episode: 2, path: "/library/Show/other.mkv")
    let native = file("four", episode: 4)
    // 剧集组 E01 是默认 E04。弱记录不能把 E02 抢给已存在的 E04。
    let weak = record("/mp/Show/other.mkv", episodes: "E01", group: "g1")
    let result = index([other, native], records: [weak])
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 104)?.id, "four")
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 102)?.id, "other")
    let agreed = record("/mp/Show/grouped.mkv", episodes: "E01", group: "g1")
    let mapped = index([native, grouped], records: [agreed])
    XCTAssertEqual(mapped.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["grouped"])
    XCTAssertNil(mapped.playableEpisode(tmdbEpisodeID: 101))
  }

  func testEachServerMatchesItsOwnNumberedFileWithoutTransferringAmbiguity() throws {
    let files = (1...2).map { (number: Int) in
      file("f\(number)", episode: number, path: "/emby/Show/Season 1/E0\(number).mkv", seriesID: "s")
    }
    func matched(_ records: [EpisodeTransferRecord]) -> ServerEpisodeIndex {
      ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files, lists: lists,
        records: records)
    }
    let records = (1...2).map { record("/mp/Show/Season 1/E0\($0).mkv", episodes: "E0\($0)") }
    let result = matched(records)
    for id in [101, 102] {
      let entry = EpisodeEntry(availability: result.availability(of: id))
      XCTAssertEqual(entry.primaryAction, .play)
      XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: id).map(\.id), ["f\(id - 100)"])
      XCTAssertNotNil(result.playableEpisode(tmdbEpisodeID: id))
      XCTAssertEqual(EpisodeEntry(availability: result.forDisplay(group: "g").availability(of: id)).primaryAction, .play)
    }
    let path = "/mp/Show/Season 1/E01.mkv"
    for conflict in [record(path, episodes: "E02"), record(path, episodes: "E01-E02"),
      record(path, episodes: "E01", group: "g1")] {
      let tied = matched(records + [conflict])
      XCTAssertEqual(EpisodeEntry(availability: tied.availability(of: 101)).primaryAction, .openPanel)
      XCTAssertNil(tied.coverageByFile["f1"])
    }
  }

  func testLocalGroupCanPlaceMissingNeighborButCannotShortenDeclaredCoverage() throws {
    let grouped = file("grouped", episode: 1, path: "/a/Show/E01.mkv", seriesID: "s")
    let plain = file("plain", episode: 2, path: "/a/Show/E02.mkv", seriesID: "s")
    let pair = file("pair", episode: 3, end: 4, path: "/a/Show/Pair.mkv", seriesID: "s")
    let history = EpisodeTransferEvidence(
      records: [record("/mp/Show/E01.mkv", episodes: "E01", group: "g1"), record("/mp/Show/Pair.mkv", episodes: "E03-E04")])
    func matched(_ files: [ServerMediaItem]) -> ServerEpisodeIndex {
      ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files, lists: lists, history: history)
    }
    let group = matched([grouped, plain])
    XCTAssertEqual(group.playableEpisode(tmdbEpisodeID: 104)?.id, "grouped")
    XCTAssertNil(group.playableEpisode(tmdbEpisodeID: 102))
    XCTAssertNil(group.playableEpisode(tmdbEpisodeID: 101))
    XCTAssertEqual(group.playableEpisode(tmdbEpisodeID: 105)?.id, "plain")
    XCTAssertTrue(group.confirmedEpisodes(tmdbEpisodeID: 105).isEmpty, "同目录推断只提供按号候选")
    for display in [nil, "g1"] {
      XCTAssertEqual(EpisodeEntry(availability: group.forDisplay(group: display).availability(of: 104)).primaryAction, .play)
    }
    XCTAssertEqual(EpisodeEntry(availability: group.forDisplay(group: "other").availability(of: 104)).primaryAction, .play)
    let combined = matched([pair])
    XCTAssertEqual(combined.coverageByFile["pair"], [103, 104])
    for id in [103, 104] {
      XCTAssertEqual(EpisodeEntry(availability: combined.availability(of: id)).primaryAction, .play)
      XCTAssertEqual(combined.playableEpisode(tmdbEpisodeID: id)?.id, "pair")
    }
    let other = file("other", episode: 1, path: "/c/Show/E01.mkv", seriesID: "other")
    XCTAssertNil(matched([grouped, other]).playableEpisode(tmdbEpisodeID: 104))
    let mismatch = file("pair", episode: 3, end: 5, path: "/a/Show/Pair.mkv", seriesID: "s")
    let native = matched([mismatch])
    XCTAssertEqual(EpisodeEntry(availability: native.availability(of: 103)).primaryAction, .openPanel)
    XCTAssertEqual(native.coverageByFile["pair"], [103, 104, 105])
    XCTAssertEqual(native.playableEpisode(tmdbEpisodeID: 105)?.id, "pair")
  }

  func testLocalRangeAndTiesTakePrecedenceOverContradictoryHistory() {
    func matched(_ files: [ServerMediaItem], episodes: String, season: String = "S01") -> ServerEpisodeIndex {
      let remote = "/mp/Show/Season 1/Pair.mkv"
      let hint = record(remote, season: season, episodes: episodes)
      return ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files, lists: lists,
        records: [hint])
    }
    let local = "/a/Show/Season 1/Pair.mkv"
    let declared = file("pair", episode: 3, end: 4, path: local, seriesID: "s")
    let pair = matched([declared], episodes: "E03-E04")
    XCTAssertEqual(pair.coverageByFile["pair"], [103, 104])
    for id in [103, 104] {
      XCTAssertEqual(pair.confirmedEpisodes(tmdbEpisodeID: id).map(\.id), ["pair"])
    }
    let single = file("single", episode: 3, path: local, seriesID: "s")
    XCTAssertEqual(matched([single], episodes: "E03-E04").coverageByFile["single"], [103, 104])
    XCTAssertEqual(matched([declared], episodes: "E03").coverageByFile["pair"], [103, 104])
    XCTAssertEqual(matched([declared], episodes: "E03-E05").coverageByFile["pair"], [103, 104])
    let gap = file("gap", episode: 3, end: 5, path: local, seriesID: "s")
    for index in [matched([gap], episodes: "E03,E05"), matched([declared], episodes: "E03-E04", season: "S02"),
      matched([declared], episodes: "E03"), matched([single, file("copy", episode: 3,
        path: "/b/Show/Season 1/Pair.mkv", seriesID: "t")], episodes: "E03")] {
      XCTAssertTrue(index.confirmedEpisodes(tmdbEpisodeID: 103).isEmpty)
    }
  }

  func testIncompleteCombinedSuffixSuggestsOnlyTheUnverifiedTailWithoutSkippingIt() throws {
    let pair = file("pair", episode: 3, path: "/a/Show/Pair.mkv", seriesID: "s")
    let record = record("/mp/Show/Pair.mkv", episodes: "E03-E04")
    func matched(_ files: [ServerMediaItem]) -> ServerEpisodeIndex {
      ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files, lists: lists,
        history: .init(records: [record], complete: false))
    }
    let result = matched([pair])
    XCTAssertEqual(EpisodeEntry(availability: result.availability(of: 103)).primaryAction, .play)
    let fourth = result.availability(of: 104)
    XCTAssertTrue(fourth.requiresManualConfirmation)
    XCTAssertFalse(fourth.allowsTrial)
    XCTAssertEqual(EpisodeEntry(availability: fourth).primaryAction, .openPanel)
    XCTAssertNil(result.coverageByFile["pair"])
    XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 104))
    let episode = MoviePilotEpisode.list(defaultSeason1, season: 1)[3]
    guard case .unknown(let message) = EpisodeQueueStatus.resolve(episode, current: .loaded(result), others: []) else {
      return XCTFail("未证实的后续集不能在队列中跳过或自动播放")
    }
    XCTAssertTrue(message.contains("可能包含"))
    let own = file("own", episode: 4, seriesID: "s")
    XCTAssertEqual(matched([pair, own]).playableEpisode(tmdbEpisodeID: 104)?.id, "own")
    let wrong = file("wrong", episode: 3, tmdb: 101, path: "/a/Show/Pair.mkv", seriesID: "s")
    XCTAssertTrue(matched([wrong]).uncertainEpisodes(tmdbEpisodeID: 104).isEmpty)
  }

  func testCombinedEpisodeUsesOnlyUniqueMatchingFilenameAcrossMounts() {
    let pair = file("pair", episode: 3, path: "/media/Show/E03.mkv")
    let record = record("/mp/Show/E03.mkv", episodes: "E03-E04")
    XCTAssertEqual(index([pair], records: [record]).coverageByFile["pair"], [103, 104])
    let copy = file("copy", episode: 3, path: "/other/Show/E03.mkv")
    let tied = index([pair, copy], records: [record])
    XCTAssertNil(tied.coverageByFile["pair"])
    XCTAssertNil(tied.coverageByFile["copy"])
    XCTAssertNotNil(tied.playableEpisode(tmdbEpisodeID: 103))
    XCTAssertTrue(tied.availability(of: 104).allowsTrial)
  }

  func testMergedFilenameExtensionCaseAndUnverifiedStrmTail() {
    let history = [record("/mp/Show/E03.mkv", episodes: "E03-E04")]
    let upper = file("upper", episode: 3, path: "/emby/Show/E03.MKV", seriesID: "s")
    XCTAssertEqual(index([upper], records: history).coverageByFile["upper"], [103, 104])
    let link = file("link", episode: 3, path: "/emby/Show/E03.strm", seriesID: "s")
    let mapped = index([link], records: history)
    XCTAssertNil(mapped.coverageByFile["link"])
    XCTAssertTrue(mapped.availability(of: 104).requiresManualConfirmation)
    XCTAssertFalse(mapped.availability(of: 104).allowsTrial)
    XCTAssertTrue(mapped.playableEpisodes(tmdbEpisodeID: 104, forQueue: true).isEmpty)
    let other = file("other", episode: 3, path: "/emby/Show/E03.mp4", seriesID: "s")
    XCTAssertEqual(index([other], records: history).availability(of: 104), .notOnServer)
  }

  func testStrmMustDeclareTheSameRangeAsTheVideoBeforeConfirmingBothEpisodes() {
    let record = record("/mp/Show/E03.mkv", episodes: "E03-E04")
    for root in ["/mp", "/emby"] {
      let path = root + "/Show/E03.strm"
      let pair = file("pair", episode: 3, end: 4, path: path, seriesID: "s")
      let verified = index([pair], records: [record])
      XCTAssertEqual(verified.coverageByFile["pair"], [103, 104])
      for id in [103, 104] {
        XCTAssertEqual(EpisodeEntry(availability: verified.availability(of: id)).primaryAction, .play)
      }
      let single = file("single", episode: 3, path: path, seriesID: "s")
      XCTAssertNil(index([single], records: [record]).playableEpisode(tmdbEpisodeID: 104))
      let different = file("other", episode: 3, end: 5, path: path, seriesID: "s")
      XCTAssertEqual(index([different], records: [record]).coverageByFile["other"], [103, 104, 105])
    }
  }

  func testMultipleEpisodeRecordDoesNotAuthorizeADifferentExtension() {
    let files = [
      file("single", episode: 3, path: "/Show/E03.mkv"),
      file("pair", episode: 3, path: "/Show/E03.mp4"),
    ]
    let result = index(files, records: [record("/Show/E03.mp4", episodes: "E03-E04")])
    XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["pair"])
    XCTAssertNil(result.coverageByFile["single"])
    XCTAssertEqual(result.coverageByFile["pair"], [103, 104])
  }

  func testExactCombinedRecordNeedsConsistentFirstEpisodeEvenWhenNumbered() {
    let pair = file("pair", episode: 3, tmdb: 103, path: "/Show/E03.mkv")
    let exact = record("/Show/E03.mkv", episodes: "E03-E04")
    let result = index([pair], records: [exact])
    XCTAssertEqual(result.coverageByFile["pair"], [103, 104])
    XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["pair"])
    let judgement = result.judgement(of: pair, as: 104)
    XCTAssertEqual(ServerEpisodeIndex.admit(pair, as: judgement), .same)
    let other = file("pair", episode: 3, tmdb: 104, path: "/Show/E03.mkv")
    XCTAssertNil(index([other], records: [exact]).coverageByFile["pair"])
    XCTAssertEqual(ServerEpisodeIndex.admit(other, as: judgement), .changed)
    let range = file("range", episode: 3, end: 4, tmdb: 103)
    let changed = file("range", episode: 3, end: 4, tmdb: 104)
    XCTAssertEqual(ServerEpisodeIndex.admit(changed, as: index([range]).judgement(of: range, as: 104)), .changed)
  }

  func testConfirmedCombinedTailIsClaimedBeforeResolvingConflictingSuffixes() {
    let following = file("next", episode: 5, path: "/library/Show/E05.mkv")
    let weak = record("/mp/Show/E05.mkv", episodes: "E04")
    let pairPath = "/library/Show/E03-E04.mkv"
    let exact = record(pairPath, episodes: "E03-E04")
    let episodes = MoviePilotEpisode.list(defaultSeason1, season: 1)
    for declared in [true, false] {
      let pair = file("pair", episode: 3, end: declared ? 4 : nil, tmdb: 103, path: pairPath)
      for files in [[pair, following], [following, pair]] {
        let result = index(files, records: declared ? [weak] : [weak, exact])
        XCTAssertEqual(result.coverage(of: pair).ids, [103, 104])
        XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["pair"])
        XCTAssertEqual(result.playableEpisodes(tmdbEpisodeID: 105).map(\.id), ["next"])
        XCTAssertFalse(result.availability(of: 105).allowsTrial)
        guard case .playable(let next) = EpisodeQueueStatus.resolve(episodes[4], current: .loaded(result), others: [])
        else { return XCTFail("合并文件之后的独立一集必须保留在连播队列") }
        XCTAssertEqual(next.id, "next")
      }
    }
  }

  func testPrefixCoverageChecksAllCopiesWithinEachServerUsingOneSharedBudget() async throws {
    let queries = ["Show*", "Original*", "Show", "Original"]
    func calls(server: String, needsRecord: Bool, path: String, exact: Bool = false) async throws -> [String] {
      let batch = try await TransferRecordQuery.readBatch(
        queries: queries, tmdbID: 100, previous: [:], pageSize: 100, budget: .init(10),
        targets: [
          .init(server: "a", itemID: "target", path: "/media/Show/E03.mkv"),
          .init(server: server, itemID: "other", path: path, needsRecord: needsRecord),
        ]
      ) { _, _ in ([self.record(exact ? "/media/Show/E03.mkv" : "/mp/Show/E03.mkv", episodes: "E03")], 1) }
      return batch.order
    }
    let same = "/other/Show/E03.mkv"
    for required in [false, true] {
      let localTie = try await calls(server: "a", needsRecord: required, path: same)
      XCTAssertEqual(localTie, queries, "已编号的同服副本也参与本服消歧")
      let weak = try await calls(server: "b", needsRecord: required, path: same)
      XCTAssertEqual(weak, queries, "只有后缀命中时继续查，但每个词只发一次")
      let independent = try await calls(server: "b", needsRecord: required, path: "/media/Show/E03.mkv", exact: true)
      XCTAssertEqual(independent, ["Show*"])
      let missing = try await calls(server: "b", needsRecord: required, path: "/other/Show/E04.mkv", exact: true)
      XCTAssertEqual(missing, required ? queries : ["Show*"])
    }
  }

  func testHistoryChangeDoesNotHideLaterExactEpisodeOrConflictingRecord() async throws {
    let path = "/tv/show/unknown.mkv"
    let other = "/tv/show/other.mkv"
    func row(_ id: Int, _ path: String? = nil, _ episode: String = "E01") -> EpisodeTransferRecord {
      EpisodeTransferRecord(id: id, mediaID: path == nil ? "200" : "100", seasons: "S01", episodes: episode, path: path)
    }
    for duplicate in [false, true] {
      let batch = try await TransferRecordQuery.readBatch(
        queries: ["Show"], tmdbID: 100, previous: [:], pageSize: 2, budget: .init(3)
      ) { _, page in
        switch page {
        case 1: return ([row(7, other), row(6)], duplicate ? 6 : 7)
        case 2: return ([row(duplicate ? 6 : 5), row(4)], 6)
        default: return ([row(3, path, "E03"), row(2, other, "E02")], 6)
        }
      }
      XCTAssertFalse(batch.complete)
      let result = ServerEpisodeIndex(
        serverName: "emby", hasSeries: true,
        episodes: [file("found", episode: nil, path: path), file("conflict", episode: nil, path: other)],
        lists: lists, history: .init(batch: batch, prefixes: []))
      XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 103)?.id, "found")
      XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 101), "后页同路径的集号冲突仍须否决首页的单集")
    }
  }

  func testWeakMultiEpisodePrefixStillSearchesForExactRecord() async throws {
    let batch = try await TransferRecordQuery.readBatch(
      queries: ["Show*", "Show"], tmdbID: 100,
      previous: [:], pageSize: 100, budget: .init(10),
      targets: [.init(server: "a", itemID: "pair", path: "/actual/Show/E03.mkv")]
    ) { query, _ in
      let path = query == "Show*" ? "/other/Show/E03.mkv" : "/actual/Show/E03.mkv"
      return ([self.record(path, episodes: "E03-E04")], 1)
    }
    XCTAssertEqual(batch.order, ["Show*", "Show"])
    let result = index([file("pair", episode: 3, path: "/actual/Show/E03.mkv")], records: batch.records)
    XCTAssertEqual(result.coverageByFile["pair"], [103, 104])
  }

  func testVersionSharingRespectsOwnRecordAndContradictoryEpisodeNumbers() {
    let mkv = "/media/Show/S01E01.mkv"
    let mp4 = "/media/Show/S01E01.mp4"
    let files = [file("one", episode: 1, path: mkv), file("two", episode: 2, path: mp4)]
    let first = record(mkv, episodes: "E01")
    let second = record(mp4, episodes: "E02")
    let single = index(files, records: [first])
    XCTAssertEqual(single.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["one"])
    XCTAssertEqual(single.playableEpisode(tmdbEpisodeID: 102)?.id, "two")
    let alias = file("alias", episode: 1, path: mp4)
    let duplicate = index(files + [alias], records: [first])
    XCTAssertEqual(duplicate.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["one", "alias"])
    XCTAssertNil(duplicate.playableEpisode(tmdbEpisodeID: 102))
    XCTAssertTrue(duplicate.availability(of: 102).requiresManualConfirmation)
    XCTAssertEqual(duplicate.playableEpisodes(tmdbEpisodeID: 102).map(\.id), ["two"])
    // 两个版本的清单都只报 E01。各自的精确记录应优先于同名版本共享的记录。
    let same = [files[0], file("two", episode: 1, path: mp4)]
    for order in [[first, second], [second, first]] {
      let both = index(same, records: order)
      XCTAssertEqual(both.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["one"])
      XCTAssertEqual(both.confirmedEpisodes(tmdbEpisodeID: 102).map(\.id), ["two"])
    }
  }

  func testCrossMountRecordsPreferTheFullFilenameOnlyAtEqualSuffixLength() {
    // 两个版本都报 E01。MP 有各自的记录，文件名相同但扩展名不同。
    let files = [
      file("one", episode: 1, path: "/emby/Show/S01E01.mkv"),
      file("two", episode: 1, path: "/emby/Show/S01E01.mp4"),
    ]
    let mkv = record("/mp/Show/S01E01.MKV", episodes: "E01")
    let mp4 = record("/mp/Show/S01E01.mp4", episodes: "E02")
    for records in [[mkv, mp4], [mp4, mkv]] {
      let result = index(files, records: records)
      XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["one"])
      XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 102).map(\.id), ["two"])
      XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 102)?.id, "two")
      let batch = TransferRecordQuery.Batch(
        queries: ["Show*": .init(records: records, seenIDs: nil, total: 2)], order: ["Show*"])
      XCTAssertTrue(batch.covers([
        .init(server: "emby", itemID: "one", path: "/emby/Show/S01E01.mkv"),
        .init(server: "emby", itemID: "two", path: "/emby/Show/S01E01.mp4"),
      ]))
    }

    // 更长的目录后缀仍优先。同一来源记录矛盾时，两个版本都不应据此确认。
    let nested = file("nested", episode: 1, path: "/emby/Series/Show/S01E01.mp4")
    let longer = record("/mp/Series/Show/S01E01.mkv", episodes: "E01")
    XCTAssertEqual(index([nested], records: [mp4, longer]).confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["nested"])
    let conflict = record("/mp/Show/S01E01.MKV", episodes: "E02")
    let ambiguous = index(files, records: [mkv, conflict])
    XCTAssertTrue(ambiguous.confirmedEpisodes(tmdbEpisodeID: 101).isEmpty)
    XCTAssertTrue(ambiguous.confirmedEpisodes(tmdbEpisodeID: 102).isEmpty)
  }

  func testConflictingSourceRecordsCannotBeResolvedByAnotherVersionsNumber() {
    let mkv = "/media/Show/E01.mkv"
    let one = record(mkv, episodes: "E01")
    let two = record(mkv, episodes: "E02")
    for number in [1, 2] {
      let files = [
        file("mkv", episode: 1, path: mkv),
        file("mp4", episode: number, path: "/media/Show/E01.mp4"),
      ]
      for order in [[one, two], [two, one]] {
        let result = index(files, records: order)
        XCTAssertTrue(result.confirmedEpisodes(tmdbEpisodeID: 101).isEmpty)
        XCTAssertTrue(result.confirmedEpisodes(tmdbEpisodeID: 102).isEmpty)
        XCTAssertTrue(result.uncertainEpisodes(tmdbEpisodeID: 100 + number).contains { $0.item.id == "mp4" })
      }
    }
  }

  func testCombinedHistoryIgnoresIneligibleCompetitorsAndFilenameCase() {
    let history = [record("/mp/Show/E03.mkv", episodes: "E03-E04")]
    let link = file("link", episode: 3, end: 4, path: "/a/Show/E03.strm")
    let other = file("other", episode: 3, path: "/b/Show/E03.mp4")
    let result = index([link, other], records: history)
    XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["link"])
    XCTAssertNil(result.coverageByFile["other"])
    let lower = file("lower", episode: 3, path: "/a/Show/e03.MKV")
    XCTAssertEqual(index([lower], records: history).coverageByFile["lower"], [103, 104])
  }

  func testExactPathConfirmsAliasesAndSameDirectoryVersionsButNotAnotherCopy() {
    let files = [
      file("a", episode: 1, path: "/emby/Show/Season 1/E01.mp4"),
      file("alias", episode: 1, path: "/emby/Show/Season 1/E01.mp4"),
      file("mkv", episode: 1, path: "/emby/Show/Season 1/E01.mkv"),
      file("other", episode: 1, path: "/other/Show/Season 1/E01.mp4"),
    ]
    let local = record("/emby/Show/Season 1/E01.mp4", episodes: "E01")
    let other = record("/other/Show/Season 1/E01.mp4", episodes: "E01")
    XCTAssertEqual(index(files, records: [local]).confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["a", "alias", "mkv"])
    for records in [[local, other], [other, local]] {
      XCTAssertEqual(
        index(files, records: records).confirmedEpisodes(tmdbEpisodeID: 101).map(\.id),
        ["a", "alias", "other", "mkv"], "各自精确命中的版本在前，同目录借用记录的版本仍可选")
    }
  }

  func testTitleNeedsTheSameEpisodeNumberAndUniquenessOnBothSides() {
    let key = EpisodeListKey(episodeGroup: nil, season: 1)
    func confirmed(_ files: [ServerMediaItem], _ titles: [String], independent: Bool = true) -> [String] {
      let season = titles.enumerated().map { TmdbEpisode(id: 101 + $0.offset, episodeNumber: 1 + $0.offset, name: $0.element) }
      // 经过 TVDB 刮削的条目带着 TVDB 单集编号。
      let files = files.map {
        ServerMediaItem(
          id: $0.id, kind: .episode, name: $0.name, seasonNumber: $0.seasonNumber, episodeNumber: $0.episodeNumber,
          externalIDs: ["tvdb": "9\($0.id)"])
      }
      // TVDB 编号在 TMDB 明确查空，才用标题核实。
      let evidence = EpisodeEvidence(
        independentFiles: independent ? Set(files.map(\.id)) : [],
        lookups: Dictionary(uniqueKeysWithValues: files.map { ($0.id, EpisodeLookupOutcome.notFound) }))
      return ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: files, lists: [key: season], evidence: evidence)
        .confirmedEpisodes(tmdbEpisodeID: 101).map(\.id)
    }
    let correct = file("a", episode: 1, name: "A Quiet  Town")
    XCTAssertEqual(confirmed([correct], ["a quiet town", "After the rain"]), ["a"])
    XCTAssertTrue(
      confirmed([correct], ["a quiet town", "After the rain"], independent: false).isEmpty,
      "服务器的单集资料可能来自 TMDB 时，标题一致证明不了什么")
    XCTAssertTrue(confirmed([correct], ["a quiet town", "A Quiet Town"]).isEmpty)
    XCTAssertTrue(confirmed([correct, file("b", episode: 2, name: "A Quiet Town")], ["a quiet town", "Other"]).isEmpty)
    XCTAssertTrue(confirmed([file("b", episode: 2, name: "A Quiet Town")], ["a quiet town", "Other"]).isEmpty)
    for generic in ["第 1 集", "第一集", "Episode 1", "S01E01", "TBA", "第１話", "1화"] {
      XCTAssertTrue(confirmed([file("a", episode: 1, name: generic)], [generic]).isEmpty, generic)
    }
  }

  func testConsistentSmallOffsetChangesOnlyThePanelWarning() throws {
    let season = ["2025-01-04", "2025-01-11", "2025-01-18", "2025-01-25"].enumerated().map {
      TmdbEpisode(id: 101 + $0.offset, episodeNumber: 1 + $0.offset, name: "这集的标题 \($0.offset)", airDate: $0.element)
    }
    let files = ["2025-01-02", "2025-01-09", "2025-01-16"].enumerated().map {
      file("e\($0.offset)", episode: 1 + $0.offset, premiere: $0.element, name: "English title \($0.offset)", seriesID: "s1")
    }
    func match(_ files: [ServerMediaItem], _ list: [TmdbEpisode] = season) throws -> UncertainEpisodeMatch {
      let index = ServerEpisodeIndex(
        serverName: "emby", hasSeries: true, episodes: files, lists: [EpisodeListKey(episodeGroup: nil, season: 1): list])
      return try XCTUnwrap(index.uncertainEpisodes(tmdbEpisodeID: 101).first?.match)
    }
    let matched = try match(files)
    XCTAssertTrue(matched.hasConsistentSeasonOffset)
    let playable = ServerEpisodeIndex(
      serverName: "emby", hasSeries: true, episodes: files, lists: [EpisodeListKey(episodeGroup: nil, season: 1): season])
    XCTAssertEqual([101, 102, 103].compactMap { playable.playableEpisode(tmdbEpisodeID: $0)?.id }, ["e0", "e1", "e2"])
    let availability = EpisodeAvailability.uncertain(server: "emby", match: matched)
    let entry = EpisodeEntry(availability: availability, allowsSeasonDateOffset: true)
    XCTAssertEqual(entry.primaryAction, .openPanel)
    XCTAssertFalse(try XCTUnwrap(entry.panel.message).contains("播出日期不同"))
    XCTAssertTrue(try XCTUnwrap(entry.panel.message).contains("整季日期差两三天"))
    XCTAssertTrue(try XCTUnwrap(EpisodeEntry(availability: availability).panel.message).contains("播出日期不同"))
    XCTAssertFalse(try match(Array(files.prefix(2)) + [files[0]]).hasConsistentSeasonOffset, "副本不能凑成三集")
    XCTAssertFalse(try match(files + [file("e4", episode: 4, premiere: "2025-01-25", seriesID: "s1")]).hasConsistentSeasonOffset)
    XCTAssertFalse(try match(files + [file("e4", episode: 4, name: "另一个标题", seriesID: "s1")]).hasConsistentSeasonOffset)
    let doubleRelease = season + [TmdbEpisode(id: 105, episodeNumber: 5, airDate: "2025-01-25")]
    XCTAssertFalse(try match(files, doubleRelease).hasConsistentSeasonOffset, "同日放出两集")
    let fourDayGap = season + [TmdbEpisode(id: 105, episodeNumber: 5, airDate: "2025-01-29")]
    XCTAssertFalse(try match(files, fourDayGap).hasConsistentSeasonOffset, "恰好半个间隔也不放行")
    let shiftedOneEpisode = ["2025-01-11", "2025-01-18", "2025-01-25"].enumerated().map {
      file("e\($0.offset)", episode: 1 + $0.offset, premiere: $0.element, seriesID: "s1")
    }
    XCTAssertFalse(try match(shiftedOneEpisode).hasConsistentSeasonOffset, "周播整季错一集")
  }

  func testNumberingGroupIsScopedToSeriesCopySeasonAndDirectory() {
    let result = index([
      file("anchor", episode: 2, path: "/a/show/E02.mkv", seriesID: "A"),
      file("neighbor", episode: 1, path: "/a/show/E01.mkv", seriesID: "A"),
      file("other", episode: 1, path: "/a/show/another.mkv", seriesID: "B"),
      file("elsewhere", episode: 1, path: "/b/show/another.mkv", seriesID: "A"),
    ], records: [
      record("/a/show/E02.mkv", episodes: "E02", group: "g1"),
      record("/unrelated/E08.mkv", episodes: "E08", date: "2026-01-01"),
    ])
    XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 105).map(\.id), ["anchor"])
    XCTAssertEqual(result.uncertainEpisodes(tmdbEpisodeID: 104).map(\.item.id), ["neighbor"])
    XCTAssertEqual(result.uncertainEpisodes(tmdbEpisodeID: 101).map(\.item.id), ["other", "elsewhere"])
    let unrelated = index([file("e1", episode: 1)], records: [record("/other/e.mkv", episodes: "E09", group: "g1")])
    XCTAssertEqual(unrelated.uncertainEpisodes(tmdbEpisodeID: 101).map(\.item.id), ["e1"])
  }

  @MainActor
  func testSeasonWithoutHistoryUsesItsOwnSeriesGroupAndQueuesTheNextFile() async throws {
    try await checkSeasonWithoutHistory(budget: 2)
  }

  @MainActor
  func testSeasonWithoutHistoryKeepsCompletePrefixGroupWhenBroaderSearchIsTruncated() async throws {
    try await checkSeasonWithoutHistory(budget: 1)
  }

  @MainActor
  private func checkSeasonWithoutHistory(budget: Int) async throws {
    let files = [
      file("anchor", episode: 1, path: "/show/S01/E01.mkv", seriesID: "A"),
      file("next", season: 2, episode: 1, path: "/show/S02/E01.mkv", seriesID: "A"),
      file("other", season: 2, episode: 1, path: "/other/S02/E01.mkv", seriesID: "B"),
    ]
    let record = record("/show/S01/E01.mkv", episodes: "E01", group: "g1")
    let group = [TmdbEpisode(id: 106, episodeNumber: 1, seasonNumber: 1)]
    let sources = EpisodeMatchingSources(
      seasonList: { key in
        if key.season == 2 {
          return key.episodeGroup == "g1" ? group : [TmdbEpisode(id: 201, episodeNumber: 1, seasonNumber: 2)]
        }
        return self.lists[key] ?? []
      }, seasons: { _ in [1, 2] }, transferRecords: { _ in
        let batch = try await TransferRecordQuery.readBatch(
          queries: ["show*", "show"], tmdbID: 100, previous: [:], pageSize: 50, budget: .init(budget)
        ) { query, _ in query == "show*" ? ([record], 1) : ([], 0) }
        XCTAssertEqual(batch.complete, budget == 2)
        return EpisodeTransferEvidence(batch: batch, prefixes: ["show*"])
      })
    let index = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil, sources: sources, describe: { _ in "失败" })
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 106).map(\.item.id), ["next"])
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 201).map(\.item.id), ["other"])
    XCTAssertFalse(index.availability(of: 106).allowsTrial)
    XCTAssertNil(index.incompleteReason)
    let target = MoviePilotEpisode.list(group, season: 2)[0]
    guard case .playable(let chosen) = EpisodeQueueStatus.resolve(target, current: .loaded(index), others: []) else {
      return XCTFail("跨季推断应能接播实际文件")
    }
    XCTAssertEqual(chosen.id, "next")
  }

  @MainActor
  func testComparisonLookupFailureKeepsNativeEpisodeAndDoesNotDisableTrial() async throws {
    let anchor = file("s1", episode: 1, path: "/show/S01/E01.mkv", seriesID: "A")
    let other = file("s2", season: 2, episode: 1, path: "/show/S02/E01.mkv", seriesID: "A")
    let record = record("/show/S01/E01.mkv", episodes: "E01", group: "g1")
    var checked = false
    let sources = EpisodeMatchingSources(
      seasonList: { key in
        if key.season == 2, key.episodeGroup == "g1" {
          checked = true
          throw APIError.httpStatus(statusCode: 502, message: nil)
        }
        if key.season == 2 { return [TmdbEpisode(id: 201, episodeNumber: 1)] }
        return self.lists[key] ?? []
      }, seasons: { _ in [1, 2] }, transferRecords: { _ in .init(records: [record]) })
    let index = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: [anchor, other], incompleteReason: nil, sources: sources, describe: { _ in "失败" })
    XCTAssertTrue(checked)
    XCTAssertEqual(index.playableEpisode(tmdbEpisodeID: 201)?.id, "s2")
    XCTAssertNil(index.incompleteReason)
    XCTAssertTrue(index.availability(of: 202).allowsTrial)
  }

  @MainActor
  func testMissingAnchorListKeepsNativeNumberAndExplainsWhyTheAlternativeNeedsChecking() async throws {
    let anchor = file("s1", episode: 1, tmdb: 104, path: "/show/S01/E01.mkv", seriesID: "A")
    let other = file("s2", season: 2, episode: 1, path: "/show/S02/E01.mkv", seriesID: "A")
    let row = record("/show/S01/E01.mkv", episodes: "E01", group: "g1")
    for empty in [true, false] {
      let sources = EpisodeMatchingSources(
        seasonList: { key in
          if key.season == 1, key.episodeGroup == "g1" {
            if empty { return [] }
            throw APIError.httpStatus(statusCode: 502, message: nil)
          }
          if key.season == 2 { return [TmdbEpisode(id: key.episodeGroup == "g1" ? 106 : 201, episodeNumber: 1)] }
          return self.lists[key] ?? []
        }, seasons: { _ in [1, 2] }, transferRecords: { _ in .init(records: [row]) })
      let result = try await EpisodeMatchLoader.index(
        serverName: "emby", hasSeries: true, episodes: [anchor, other],
        incompleteReason: nil, sources: sources, describe: { _ in "失败" })
      XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 201)?.id, "s2")
      XCTAssertEqual(result.availability(of: 106), .failed("暂时无法核实剧集组的编号顺序，请重新核对这一集是否已入库"))
      XCTAssertFalse(result.availability(of: 106).allowsTrial)
      XCTAssertTrue(result.availability(of: 202).allowsTrial)
    }
  }

  func testMixedSeasonOrdersAndContraryEpisodeIDDoNotOverrideNativeNumbers() {
    let first = file("first", episode: 1, path: "/show/S01/E01.mkv", seriesID: "A")
    let second = file("second", season: 2, episode: 1, path: "/show/S02/E01.mkv", seriesID: "A")
    let third = file("third", season: 3, episode: 1, path: "/show/S03/E01.mkv", seriesID: "A")
    let anchor = record("/show/S01/E01.mkv", episodes: "E01", group: "g1")
    let native = record("/show/S03/E01.mkv", season: "S03", episodes: "E01")
    var lists = self.lists
    lists[.init(episodeGroup: nil, season: 2)] = [TmdbEpisode(id: 201, episodeNumber: 1), TmdbEpisode(id: 202, episodeNumber: 2)]
    lists[.init(episodeGroup: "g1", season: 2)] = [TmdbEpisode(id: 106, episodeNumber: 1), TmdbEpisode(id: 107, episodeNumber: 2)]
    lists[.init(episodeGroup: nil, season: 3)] = [TmdbEpisode(id: 301, episodeNumber: 1)]
    let numbered = file("numbered", season: 2, episode: 2, tmdb: 202, seriesID: "A")
    for result in [
      ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [first, second, third], lists: lists, records: [anchor, native]),
      ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [first, second, numbered], lists: lists, records: [anchor]),
    ] {
      XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 201)?.id, "second")
      XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 106))
      XCTAssertFalse(result.availability(of: 106).allowsTrial, "同一文件仍有其他合理的编号解释")
      XCTAssertTrue(result.availability(of: 108).allowsTrial, "歧义不能连坐无关集")
    }
    let partial = ServerEpisodeIndex(serverName: "emby", hasSeries: true, episodes: [first, second],
      lists: lists, history: .init(records: [anchor], complete: false))
    XCTAssertEqual(partial.playableEpisode(tmdbEpisodeID: 201)?.id, "second")
    XCTAssertNil(partial.playableEpisode(tmdbEpisodeID: 106))
  }

  @MainActor
  func testSparseNeighborLoadsNativeListWhenAnIdentifiedFileContradictsTheGroup() async throws {
    let files = [
      file("anchor", episode: 1, tmdb: 101, path: "/a/show/E01.mkv", seriesID: "A"),
      file("neighbor", episode: 2, path: "/a/show/E02.mkv"),
    ]
    let history = record("/a/show/E01.mkv", episodes: "E01", group: "g1")
    let result = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil,
      listedSeriesIDs: ["neighbor": "A", "anchor": "A"],
      sources: .init(
        seasonList: { self.lists[$0] ?? [] }, seasons: { _ in [1] }, permitsNumberPlayback: false,
        transferRecords: { _ in EpisodeTransferEvidence(records: [history]) }),
      describe: { _ in "lookup" })
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 102)?.id, "neighbor")
    XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 102)?.seriesID)
    XCTAssertFalse(result.availability(of: 102).allowsTrial)
    XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 105))
  }

  func testMergedSummaryRetainsCoverageAndValidatesSeasonAndExistingIDs() {
    func pair(_ tvdb: String, tmdb: String? = nil, season: String = "s1") -> ServerMediaItem {
      var ids = ["tvdb": tvdb]
      ids["tmdb"] = tmdb
      var item = ServerMediaItem(
        id: "pair", kind: .episode, seasonNumber: 1, episodeNumber: 3, episodeNumberEnd: 4,
        externalIDs: ids, seriesID: "A")
      item.episodeSeasonID = season
      return item
    }
    let listed = pair("700")
    var summary = listed
    summary.isEpisodeSummary = true
    summary.episodeListingReadAt = Date()
    let judgement = index([summary]).judgement(of: summary, as: 104)
    XCTAssertEqual(judgement.coverage.firstID, 103)
    let first = pair("700", tmdb: "103")
    XCTAssertEqual(ServerEpisodeIndex.admit(first, as: judgement), .same)
    let playing = first.admitted(as: judgement)
    XCTAssertTrue(playing.admitsDetail(first))
    XCTAssertFalse(playing.admitsDetail(pair("700", tmdb: "104")))
    XCTAssertEqual(ServerEpisodeIndex.admit(pair("700", tmdb: "103", season: "other"), as: judgement), .changed)
    let changed = pair("701", tmdb: "103")
    XCTAssertEqual(ServerEpisodeIndex.admit(changed, as: judgement), .changed)
    XCTAssertEqual(ServerEpisodeIndex.admit(changed, as: index([listed]).judgement(of: listed, as: 104)), .changed)
  }

  func testMergedHistoryVerifiesTheFirstEpisodeInListOrderWhenDetailsFillInTheID() {
    let path = "/a/Show/E03.mkv"
    let before = file("pair", episode: 3, end: 4, path: path, seriesID: "A")
    let group = EpisodeListKey(episodeGroup: "g1", season: 1)
    let result = ServerEpisodeIndex(
      serverName: "emby", hasSeries: true, episodes: [before],
      lists: [group: [TmdbEpisode(id: 204, episodeNumber: 3), TmdbEpisode(id: 101, episodeNumber: 4)]],
      records: [record(path, episodes: "E03-E04", group: "g1")])
    for id in [204, 101] {
      let judgement = result.judgement(of: before, as: id)
      XCTAssertEqual(judgement.coverage.ids, [204, 101])
      for actual in [204, 101, 999] {
        let after = file("pair", episode: 3, end: 4, tmdb: actual, path: path, seriesID: "A")
        XCTAssertEqual(ServerEpisodeIndex.admit(after, as: judgement), actual == 204 ? .same : .changed)
      }
    }
  }

  func testContradictedGroupKeepsItsNeighborsNativeNumberAndProgress() throws {
    let result = index([
      file("anchor", episode: 1, tmdb: 101, path: "/a/show/E01.mkv", seriesID: "A"),
      file("neighbor", episode: 2, path: "/a/show/E02.mkv", seriesID: "A"),
    ], records: [record("/a/show/E01.mkv", episodes: "E01", group: "g1")])
    XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 101).map(\.id), ["anchor"])
    XCTAssertTrue(result.uncertainEpisodes(tmdbEpisodeID: 105).isEmpty)
    XCTAssertFalse(try XCTUnwrap(result.uncertainEpisodes(tmdbEpisodeID: 102).first).match.numberingConflict)
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 102)?.id, "neighbor")
    XCTAssertNil(result.incompleteReason)
    let target = MoviePilotEpisode.list(defaultSeason1, season: 1)[1]
    XCTAssertEqual(EpisodeAvailability.serverFile(target, lookups: [.loaded(result)])?.item.id, "neighbor")
    XCTAssertTrue(result.availability(of: 103).allowsTrial)
  }

  @MainActor
  func testHistoryFailureKeepsNumberMatchAndTrialWhenTheLibraryIsComplete() async throws {
    let files = [file("a", episode: 1, path: "/show/E01.mkv", seriesID: "a")]
    let result = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil,
      sources: .init(
        seasonList: { self.lists[$0] ?? [] }, seasons: { _ in [1] }, permitsNumberPlayback: true,
        transferRecords: { _ in throw APIError.httpStatus(statusCode: 502, message: nil) }),
      describe: { _ in "502" })
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 101)?.id, "a")
    XCTAssertTrue(try XCTUnwrap(result.uncertainEpisodes(tmdbEpisodeID: 101).first).match.acceptsCardPlayback)
    XCTAssertEqual(result.availability(of: 104), .notOnServer)
    XCTAssertTrue(result.availability(of: 104).allowsTrial)
  }

  @MainActor
  func testFailedSupplementPreservesExactMatchButDoesNotConfirmNeighbors() async throws {
    let anchor = "/a/show/E01.mkv"
    let other = "/a/show/E02.mkv"
    let files = [file("a", episode: 1, path: anchor, seriesID: "A"), file("b", episode: 2, path: other, seriesID: "A")]
    let sources = EpisodeMatchingSources(
      seasonList: { self.lists[$0] ?? [] }, seasons: { _ in [1] }, permitsNumberPlayback: true,
      transferRecords: { _ in
        let batch = try await TransferRecordQuery.readBatch(
          queries: ["展示名*", "原名*"], tmdbID: 100,
          previous: [:], pageSize: 100, budget: .init(10)
        ) { query, _ in
          guard query == "展示名*" else { throw APIError.httpStatus(statusCode: 502, message: nil) }
          return ([self.record(anchor, episodes: "E01", group: "g1")], 1)
        }
        return .init(records: batch.records, complete: batch.complete)
      })
    let result = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil, sources: sources, describe: { _ in "502" })
    XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["a"])
    XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 101))
    XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 102), "同一文件不能同时分配给两套顺序的不同单集")
    XCTAssertTrue(result.confirmedEpisodes(tmdbEpisodeID: 105).isEmpty)
    XCTAssertEqual(result.uncertainEpisodes(tmdbEpisodeID: 105).map(\.item.id), ["b"])
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 105)?.id, "b")
    XCTAssertFalse(result.availability(of: 105).allowsTrial)
  }

  @MainActor
  func testBroadTitleHistoryExhaustionDoesNotBlockQueueOrTrial() async throws {
    let files = (1...50).map { (number: Int) in
      file("f\(number)", episode: number, path: "/emby/剧/\(number).mkv", seriesID: "s")
    }
    let season = (1...51).map { TmdbEpisode(id: 100 + $0, episodeNumber: $0, seasonNumber: 1) }
    let rows = (1...1050).map { number in
      EpisodeTransferRecord(
        id: number, mediaID: number <= 50 ? "100" : "200", seasons: "S01", episodes: "E\(number)",
        path: "/mp/剧/\(number).mkv")
    }
    let sources = EpisodeMatchingSources(
      seasonList: { _ in season }, seasons: { _ in [1] },
      transferRecords: { _ in
        let batch = try await TransferRecordQuery.readBatch(
          queries: ["剧*", "剧"], tmdbID: 100, previous: [:], pageSize: 100, budget: .init(10)
        ) { query, page in
          if query == "剧*" { return (Array(rows.prefix(50)), 50) }
          return (Array(rows.dropFirst((page - 1) * 100).prefix(100)), rows.count)
        }
        XCTAssertTrue(batch.exhausted)
        XCTAssertEqual(batch.records.count, 50)
        return .init(records: batch.records, complete: batch.complete)
      })
    let complete = ServerEpisodeIndex(
      serverName: "emby", hasSeries: true, episodes: files,
      lists: [EpisodeListKey(episodeGroup: nil, season: 1): season], records: Array(rows.prefix(50)))
    XCTAssertEqual(complete.confirmedEpisodes(tmdbEpisodeID: 102).first?.id, "f2", "同一后缀在记录完整时可以确认")
    for gap in [nil, "季列表不完整"] {
      let result = try await EpisodeMatchLoader.index(
        serverName: "emby", hasSeries: true, episodes: files, incompleteReason: gap,
        sources: sources, describe: { _ in "读取失败" })
      XCTAssertEqual(result.confirmedEpisodes(tmdbEpisodeID: 102).first?.id, "f2", "未读全不丢失已有的单集匹配")
      XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 102)?.id, "f2")
      XCTAssertEqual(result.availability(of: 151).allowsTrial, gap == nil)
    }
  }

  @MainActor
  func testPartialHistoryUsesConsistentDirectoryNumberingWithoutClaimingTheFile() async throws {
    let files = (1...3).map { (number: Int) in
      file("part\(number)", season: 2, episode: number, path: "/show/S02/E0\(number).mkv", seriesID: "show")
    }
    let records = (1...2).map {
      record("/show/S02/E0\($0).mkv", season: "S02", episodes: "E0\($0)", group: "g1")
    }
    let group = (1...3).map { TmdbEpisode(id: 103 + $0, episodeNumber: $0, seasonNumber: 1) }
    let result = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil,
      sources: .init(
        seasonList: { key in key == EpisodeListKey(episodeGroup: "g1", season: 2) ? group : [] },
        seasons: { _ in [1] }, transferRecords: { _ in .init(records: records, complete: false) }),
      describe: { _ in "失败" })
    let target = MoviePilotEpisode.list(group, season: 2)[2]
    XCTAssertEqual(result.uncertainEpisodes(tmdbEpisodeID: 106).map(\.item.id), ["part3"])
    XCTAssertFalse(result.availability(of: 106).allowsTrial)
    guard case .playable(let next) = EpisodeQueueStatus.resolve(target, current: .loaded(result), others: []) else {
      return XCTFail("同目录有一致的编号依据，应能接着播")
    }
    XCTAssertEqual(next.id, "part3")
    XCTAssertEqual(EpisodeEntry(availability: result.availability(of: 106)).primaryAction, .openPanel)
  }

  func testPartialHistoryContradictionsFallBackToNativeNumbers() throws {
    let path = "/show/1.mkv"
    let result = ServerEpisodeIndex(
      serverName: "emby", hasSeries: true, episodes: [file("a", episode: 1, path: path, seriesID: "show")],
      lists: lists, history: .init(records: [record(path, episodes: "E01"), record(path, episodes: "E02")], complete: false))
    let match = try XCTUnwrap(result.uncertainEpisodes(tmdbEpisodeID: 101).first?.match)
    XCTAssertTrue(match.numberingConflict)
    XCTAssertEqual(result.playableEpisode(tmdbEpisodeID: 101)?.id, "a")
    XCTAssertTrue(result.availability(of: 102).allowsTrial)
  }

  func testDisplayOrderOnlyChangesTheCardPermission() throws {
    let files = [file("f", episode: 1, seriesID: "series")]
    let index = ServerEpisodeIndex(
      serverName: "mp", hasSeries: true, episodes: files, lists: lists, permitsNumberPlayback: true)
    let grouped = index.forDisplay(group: "g")
    XCTAssertFalse(try XCTUnwrap(grouped.uncertainEpisodes(tmdbEpisodeID: 101).first).match.acceptsCardPlayback)
    XCTAssertTrue(try XCTUnwrap(index.uncertainEpisodes(tmdbEpisodeID: 101).first).match.acceptsCardPlayback)
    XCTAssertEqual(grouped.playableEpisode(tmdbEpisodeID: 101), index.playableEpisode(tmdbEpisodeID: 101))
  }

  func testDateDifferenceAllowsQueueButPrefersAMatchingCopy() {
    let conflict = file("wrong-day", episode: 1, premiere: "2025-05-01")
    let only = index([conflict])
    let target = MoviePilotEpisode.list(defaultSeason1, season: 1)[0]
    XCTAssertEqual(only.playableEpisode(tmdbEpisodeID: 101)?.id, "wrong-day")
    XCTAssertEqual(EpisodeAvailability.serverFile(target, lookups: [.loaded(only)])?.item.id, "wrong-day")
    guard case .playable(let fileInQueue) = EpisodeQueueStatus.resolve(target, current: .loaded(only), others: []) else {
      return XCTFail("单独的日期偏差不能中断连播")
    }
    XCTAssertEqual(fileInQueue.id, "wrong-day")
    XCTAssertTrue(only.availability(of: 101).message?.contains("播出日期不同") == true)
    XCTAssertEqual(index([conflict, file("other", episode: 1)]).playableEpisode(tmdbEpisodeID: 101)?.id, "other")
    XCTAssertEqual(index([file("id", episode: 1, tmdb: 101, premiere: "2025-05-01")])
      .playableEpisode(tmdbEpisodeID: 101)?.id, "id")
  }

  func testNumberMatchIsCheckedAgainstTheAirDate() {
    let index = index([
      file("same-day", episode: 1, premiere: "2025-01-01T00:00:00Z"),
      file("wrong-day", episode: 2, premiere: "2025-03-01T00:00:00Z"),
      file("no-date", episode: 3),
    ])
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 101).first?.match.airDate, .matches)
    XCTAssertEqual(
      index.uncertainEpisodes(tmdbEpisodeID: 102).first?.match.airDate,
      .differs(server: "2025-03-01", moviePilot: "2025-01-02"))
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 103).first?.match.airDate, .unknown)
    XCTAssertEqual(index.summary.airDateMatches, 1)
    XCTAssertEqual(index.summary.airDateDiffers, 1)
    XCTAssertEqual(
      index.availability(of: 102).message,
      "很可能不是这一集。按第 1 季第 2 集找到，播出日期不同")
    XCTAssertEqual(
      index.summary.logText,
      "按 TMDB 单集编号对上 0 个文件，按整理记录对上 0 个，按季号集号对上 3 个（播出日期对上 1 个、对不上 1 个），"
        + "有季号集号但集列表里没有那一集 0 个，认不出是哪一集 0 个")
  }

  func testExactTransferRecordWithSeparateEpisodeNumbersDoesNotFillTheGap() {
    let path = "/tv/show/S01E01E03.mkv"
    let result = index([file("merged", episode: 1, path: path)], records: [record(path, episodes: "E01,E03")])
    XCTAssertEqual(result.coverageByFile["merged"], [101, 103])
    XCTAssertNil(result.playableEpisode(tmdbEpisodeID: 102))
    let episodes = MoviePilotEpisode.list(defaultSeason1, season: 1)
    let lookups = [ServerEpisodeLookup.loaded(result)]
    let labels = EpisodePlaybackLookup.combinedLabels(
      episodes: episodes, files: episodes.map { EpisodeAvailability.serverFile($0, lookups: lookups) }, lookups: lookups)
    XCTAssertEqual(labels[episodes[0].id], "第 1、3 集合并")
    XCTAssertNil(labels[episodes[1].id])
  }

  func testMultiEpisodeFileWithoutIDsCoversItsRange() {
    let index = index([file("e3-4", episode: 3, end: 4)])
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 103).map(\.item.id), ["e3-4"])
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 104).first?.match.episode, 4)
  }

  func testEpisodeIDWinsOverNumbers() {
    // 第 2 集有带编号的文件，另一个没编号的文件季号集号也是第 2 集：只用带编号的。
    // 带编号的文件只按编号对应：编号 999 不在列表里，它的 S01E05 不拿来算第 5 集。
    let index = index([
      file("with-id", episode: 2, tmdb: 102),
      file("numbered", episode: 2),
      file("other-id", episode: 5, tmdb: 999),
    ])
    XCTAssertEqual(index.availability(of: 102), .playable(server: "emby"))
    XCTAssertEqual(index.playableEpisodes(tmdbEpisodeID: 102).map(\.id), ["with-id"])
    XCTAssertEqual(index.uncertainEpisodes(tmdbEpisodeID: 102), [])
    XCTAssertEqual(index.availability(of: 105), .notOnServer)
  }

  func testFileWithoutSeasonOrEpisodeNumberMayBeAnyMissingEpisode() {
    // 没有季号或集号、也对不上整理记录：不知道是哪一集，没找到的集可能就是它。
    for bare in [
      file("bare", season: nil, episode: nil), file("no-episode", season: 1, episode: nil),
      file("no-season", season: nil, episode: 3), file("huge-range", episode: 1, end: 999),
    ] {
      let index = index([file("e1", episode: 1), bare])
      XCTAssertEqual(index.unidentifiedFileCount, 1, bare.id)
      XCTAssertEqual(index.availability(of: 102), .unmatched(server: "emby"), bare.id)
      XCTAssertEqual(index.summary.unidentified, 1, bare.id)
    }
  }

  func testNumberedFileThatIsNotInTheListDoesNotHideOtherEpisodes() {
    // S01E09 不在集列表里（只有 6 集）、S02E01 那一季的列表没有：它们按自己的编号不会是第 2 集，第 2 集照常是没有。
    let index = index([
      file("e1", episode: 1), file("e9", episode: 9), file("s2e1", season: 2, episode: 1),
      file("recorded", season: nil, episode: nil, path: "/data/Season 1/a - S01E40.mkv"),
    ], records: [record("/media/Season 1/a - S01E40.mkv", episodes: "E40")])
    XCTAssertEqual(index.unidentifiedFileCount, 0)
    XCTAssertEqual(index.summary.unplaced, 3, "整理记录给了位置、集列表里没有那一集的也算有编号")
    XCTAssertEqual(index.availability(of: 102), .notOnServer)
    let episode = MoviePilotEpisode(TmdbEpisode(id: 102, episodeNumber: 2), season: 1, index: 1)
    XCTAssertEqual(
      EpisodeQueueStatus.resolve(episode, current: .loaded(index), others: []), .absent, "队列照常当作没有、跳过")
  }

  func testAFileMovedToAnotherSeriesNoLongerPassesTheLaunchRecheck() {
    // 同一个条目（季号集号、路径、外部编号都没变）被服务器归到了另一部剧：之前按季号集号或「对不到集列表、照常续播」的判断
    // 都不算数。两次都读到所属剧时才比，读不到的不当成变了。
    let recorded = file("e1", episode: 2, path: "/data/Season 1/a.mkv", seriesID: "s1")
    let moved = file("e1", episode: 2, path: "/data/Season 1/a.mkv", seriesID: "s2")
    XCTAssertEqual(ServerEpisodeIndex.recheck(moved, recorded: recorded, tmdbEpisodeID: 102), .changed)
    XCTAssertEqual(
      ServerEpisodeIndex.admit(moved, as: EpisodeFileJudgement(file: recorded, tmdbEpisodeID: 102)), .changed)
    XCTAssertEqual(ServerEpisodeIndex.admit(moved, as: EpisodeFileJudgement(file: recorded, tmdbEpisodeID: nil)), .changed)
    let numbered = file("e1", episode: 2, tmdb: 999, seriesID: "s1")
    let numberedMoved = file("e1", episode: 2, tmdb: 999, seriesID: "s2")
    XCTAssertEqual(
      ServerEpisodeIndex.admit(numberedMoved, as: EpisodeFileJudgement(file: numbered, tmdbEpisodeID: nil)), .changed)
    let unknownSeries = file("e1", episode: 2, path: "/data/Season 1/a.mkv")
    XCTAssertEqual(
      ServerEpisodeIndex.admit(unknownSeries, as: EpisodeFileJudgement(file: recorded, tmdbEpisodeID: nil)), .same)
    // 按 TMDB 单集编号确认的：编号全局唯一，不看所属剧。
    XCTAssertEqual(ServerEpisodeIndex.recheck(file("e1", episode: 2, tmdb: 102, seriesID: "s2"), recorded: recorded, tmdbEpisodeID: 102), .same)
  }

  func testRecheckOfAFileMatchedWithoutAnID() {
    let recorded = file("e1", episode: 2, path: "/data/Season 1/a.mkv")
    XCTAssertEqual(ServerEpisodeIndex.recheck(recorded, recorded: recorded, tmdbEpisodeID: 102), .same)
    XCTAssertEqual(
      ServerEpisodeIndex.recheck(file("e1", episode: 2, path: "/data/Season 1/b.mkv"), recorded: recorded, tmdbEpisodeID: 102),
      .changed, "换了文件")
    XCTAssertEqual(
      ServerEpisodeIndex.recheck(file("e1", episode: 3, path: "/data/Season 1/a.mkv"), recorded: recorded, tmdbEpisodeID: 102),
      .changed, "季号集号变了")
    XCTAssertEqual(
      ServerEpisodeIndex.recheck(file("e1", episode: 2, tmdb: 107), recorded: recorded, tmdbEpisodeID: 102), .changed,
      "刷新元数据后成了另一集")
    XCTAssertEqual(
      ServerEpisodeIndex.recheck(file("e1", episode: 2, tmdb: 102), recorded: recorded, tmdbEpisodeID: 102), .same,
      "刷新元数据后有了这一集的编号")
    XCTAssertEqual(ServerEpisodeIndex.recheck(recorded, recorded: nil, tmdbEpisodeID: 102), .needsIndex)
  }

  // MARK: 多台服务器

  func testConfirmedServerWinsOverAnEarlierUncertainOne() {
    let uncertain = ServerEpisodeLookup.loaded(index([file("a1", episode: 1)]))
    let confirmed = ServerEpisodeLookup.loaded(
      ServerEpisodeIndex(serverName: "emby2", hasSeries: true, episodes: [file("b1", episode: 1, tmdb: 101)]))
    let failed = ServerEpisodeLookup.failed(server: "emby3", message: "连不上“emby3”")
    let episode = MoviePilotEpisode(TmdbEpisode(id: 101, episodeNumber: 1), season: 1, index: 0)
    XCTAssertEqual(EpisodeAvailability.resolve(episode, lookups: [uncertain, confirmed]), .playable(server: "emby2"))
    guard case .uncertain(let server, _) = EpisodeAvailability.resolve(episode, lookups: [failed, uncertain]) else {
      return XCTFail("只有按季号集号对上的，也比读取失败更有用")
    }
    XCTAssertEqual(server, "emby")
    XCTAssertEqual(
      EpisodeQueueStatus.resolve(episode, current: failed, others: [uncertain]), .unknown("连不上“emby3”"),
      "当前服务器读取失败时不说“在别处”")
  }

  // MARK: 读取

  @MainActor
  func testLoaderReadsRecordsAndListsOnlyWhenNeeded() async throws {
    var recordReads = 0
    var listReads: [EpisodeListKey] = []
    var seasonReads: [String?] = []
    let sources = EpisodeMatchingSources(
      seasonList: { key in
        listReads.append(key)
        return key.season == 1 ? self.defaultSeason1 : []
      },
      seasons: { group in
        seasonReads.append(group)
        return [1, 2]
      },
      transferRecords: { ids in
        XCTAssertEqual(ids.map(\.id), ["e1"])
        recordReads += 1
        throw URLError(.timedOut)
      })
    let identified = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: [file("e1", episode: 1, tmdb: 101)], incompleteReason: nil,
      sources: sources, describe: { _ in "超时" })
    XCTAssertEqual(identified.availability(of: 101), .playable(server: "emby"))
    XCTAssertEqual(recordReads, 0, "文件都带编号时不读整理记录")
    XCTAssertEqual(listReads, [])
    XCTAssertEqual(seasonReads, [], "没遇到空集列表时不读季列表")

    let unidentified = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true,
      episodes: [file("e1", episode: 1, path: "/series/S01/e1.mkv"), file("s2", season: 2, episode: 1)],
      incompleteReason: nil, sources: sources, describe: { _ in "超时" })
    XCTAssertEqual(recordReads, 1)
    XCTAssertEqual(
      Set(listReads), [EpisodeListKey(episodeGroup: nil, season: 1), EpisodeListKey(episodeGroup: nil, season: 2)])
    XCTAssertEqual(listReads.count, 2)
    guard case .uncertain = unidentified.availability(of: 101) else {
      return XCTFail("整理记录读不到也照常按季号集号对应")
    }
    XCTAssertEqual(
      unidentified.availability(of: 102), .failed("MoviePilot 返回的第 2 季集列表是空的，无法对应这一季的文件"),
      "第 2 季的列表是空的、季列表里却有第 2 季：多半是没读到，那一季的文件无法对应，不能说没有")
    XCTAssertEqual(seasonReads, [nil], "遇到空集列表才读默认顺序的季列表")
  }

  @MainActor
  func testLoaderReadsListsConcurrentlyWithALimitAndReportsTheEarliestFailure() async throws {
    // 服务器上 10 季、都没有单集编号：集列表同时读，最多 `concurrentListReads` 份。第 1、2 季读失败，第 1 季最后才失败：
    // 说明仍写排在最前的第 1 季，不按哪个先失败。
    var running = 0
    var peak = 0
    let files = (1...10).map { file("e\($0)", season: $0, episode: 1) }
    let index = try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil,
      sources: EpisodeMatchingSources(
        seasonList: { key in
          running += 1
          peak = max(peak, running)
          defer { running -= 1 }
          try await Task.sleep(for: .milliseconds(key.season == 1 ? 150 : 10))
          if key.season <= 2 { throw URLError(.timedOut) }
          return [TmdbEpisode(id: key.season * 100 + 1, episodeNumber: 1, seasonNumber: key.season, airDate: nil)]
        },
        seasons: { _ in Array(1...10) }, transferRecords: { _ in .init() }),
      describe: { _ in "超时" })
    XCTAssertEqual(peak, EpisodeMatchLoader.concurrentListReads)
    XCTAssertEqual(index.incompleteReason, "没能从 MoviePilot 读取第 1 季的集列表，无法对应这一季的文件：超时")
    guard case .uncertain = index.availability(of: 1001) else {
      return XCTFail("别的季照常按季号集号对应：\(index.availability(of: 1001))")
    }
  }

  // MARK: 集列表是空的

  /// 没有 TMDB 单集编号的文件：第 1 季第 1 集，和第 0 季（特别篇）第 1 集。
  private var specialsAndSeason1: [ServerMediaItem] {
    [file("e1", episode: 1), file("sp1", season: 0, episode: 1)]
  }

  @MainActor
  private func loadIndex(
    _ files: [ServerMediaItem], seasons: @escaping (String?) async throws -> [Int],
    records: [EpisodeTransferRecord] = [], lists extra: [EpisodeListKey: [TmdbEpisode]] = [:]
  ) async throws -> ServerEpisodeIndex {
    let available = lists.merging(extra) { _, new in new }
    return try await EpisodeMatchLoader.index(
      serverName: "emby", hasSeries: true, episodes: files, incompleteReason: nil,
      sources: EpisodeMatchingSources(
        seasonList: { available[$0] ?? [] }, seasons: seasons, transferRecords: { _ in .init(records: records) }),
      describe: { _ in "超时" })
  }

  @MainActor
  func testSeasonThatTheNumberingDoesNotHaveDoesNotBlockOtherEpisodes() async throws {
    // TMDB 没有第 0 季，服务器上有特别篇：第 0 季的集列表是空的，季列表里也没有第 0 季。
    // 这些文件按自己的编号不会是正片的哪一集，第 2 集照常是没有（可以试看），不是“没读全”。
    let index = try await loadIndex(specialsAndSeason1, seasons: { _ in [1, 2] })
    XCTAssertNil(index.incompleteReason)
    XCTAssertEqual(index.availability(of: 102), .notOnServer)
    XCTAssertEqual(index.summary.unplaced, 1)
    guard case .uncertain = index.availability(of: 101) else { return XCTFail("第 1 季的文件照常按季号集号对应") }
  }

  @MainActor
  func testEmptyListOfASeasonThatExistsIsStillAReadFailure() async throws {
    let cases: [(String, (String?) async throws -> [Int])] = [
      ("季列表里有这一季", { _ in [0, 1, 2] }),
      ("季列表也是空的", { _ in [] }),
      ("季列表读不到", { _ in throw URLError(.timedOut) }),
    ]
    for (name, seasons) in cases {
      let index = try await loadIndex(specialsAndSeason1, seasons: seasons)
      XCTAssertEqual(
        index.availability(of: 102), .failed("MoviePilot 返回的第 0 季集列表是空的，无法对应这一季的文件"), name)
    }
  }

  @MainActor
  func testSeasonListIsReadOncePerNumberingAndFromTheEpisodeGroup() async throws {
    // 两个文件都有 g1 的直接记录，共用同一次组内季目录读取。
    var reads: [String?] = []
    let index = try await loadIndex(
      [file("g3", season: 3, episode: 1, path: "/series/S03/e1.mkv"), file("g4", season: 4, episode: 1, path: "/series/S04/e1.mkv")],
      seasons: { group in
        reads.append(group)
        return [1, 2]
      },
      records: [
        record("/series/S03/e1.mkv", season: "S03", episodes: "E01", group: "g1"),
        record("/series/S04/e1.mkv", season: "S04", episodes: "E01", group: "g1"),
      ])
    XCTAssertEqual(reads, ["g1"])
    XCTAssertNil(index.incompleteReason)
    XCTAssertEqual(index.availability(of: 104), .notOnServer)
  }
}

extension EpisodeMatchingTests {
  @MainActor
  func testMPNumberPlaybackRequiresANonconflictingFileOfTheSeries() async throws {
    let files = [
      file("e1", episode: 1, premiere: "2025-01-01", seriesID: "s"),
      file("e2", episode: 2, premiere: "2025-03-12", seriesID: "s"),
      file("two", episode: 3, end: 4, seriesID: "s"),
      file("unknown", episode: 5),
    ]
    let index = ServerEpisodeIndex(
      serverName: "mp", hasSeries: true, episodes: files, lists: lists, permitsNumberPlayback: true)
    for id in [101, 102, 103, 104, 105] {
      let result = index.availability(of: id)
      guard case .uncertain(_, var match) = result else { return XCTFail("季集号不升级为确定") }
      XCTAssertEqual(EpisodeEntry(availability: result).primaryAction, id <= 104 ? .play : .openPanel)
      XCTAssertEqual(EpisodeResolver.accepts(match, .confirmedOnly), id <= 104)
      match.identityConflict = true
      XCTAssertFalse(match.acceptsCardPlayback)
      XCTAssertFalse(EpisodeResolver.accepts(match, .confirmedOnly))
    }
  }

  func testMPSummaryAllowsSupplementalIDsOnlyOnSameEpisode() {
    func episode(
      _ id: String = "e1", series: String = "s1", number: Int = 1, end: Int? = nil, ids: [String: String] = [:]
    ) -> ServerMediaItem {
      ServerMediaItem(id: id, kind: .episode, seasonNumber: 1, episodeNumber: number, episodeNumberEnd: end,
        externalIDs: ids, seriesID: series)
    }
    var list = episode(ids: ["tvdb": "10"])
    list.isEpisodeSummary = true
    let sparse = episode(series: "", ids: ["tvdb": "10"])
    XCTAssertFalse(ServerEpisodeIndex.matchesSummary(list, sparse))
    list.episodeListingReadAt = Date()
    list.episodeSeasonID = "season1"
    XCTAssertEqual(sparse.usingListing(list).seriesID, "s1")
    var moved = sparse
    moved.episodeSeasonID = "season2"
    XCTAssertFalse(ServerEpisodeIndex.matchesSummary(list, moved))
    XCTAssertNil(moved.usingListing(list).seriesID)
    let judgement = EpisodeFileJudgement(file: list, tmdbEpisodeID: 101)
    let added = ["tvdb":"10", "imdb":"tt11", "tmdb":"101"]
    let byFile = EpisodeFileJudgement(file: list, tmdbEpisodeID: nil)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(ids: added), as: byFile), .same)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(number: 2, ids: added), as: byFile), .changed)
    var verified = list
    verified.supplementEpisode(from: episode(ids: added))
    let known = EpisodeFileJudgement(file: verified, tmdbEpisodeID: nil)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(ids: added), as: known), .same)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(ids: ["tvdb":"10", "imdb":"tt11", "tmdb":"102"]), as: known), .changed)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(ids: ["tvdb":"10", "imdb":"tt11"]), as: known), .changed)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(ids: added), as: judgement), .same)
    XCTAssertEqual(ServerEpisodeIndex.admit(episode(ids: ["tvdb":"10", "imdb":"tt11"]), as: judgement), .same)
    for conflict in [
      episode("e2", ids: added), episode(series: "s2", ids: added), episode(number: 2, ids: added),
      episode(end: 2, ids: added), episode(ids: ["tmdb":"101", "tvdb":"99"]), episode(ids: ["tvdb":"10", "tmdb":"102"]),
    ] {
      XCTAssertEqual(ServerEpisodeIndex.admit(conflict, as: judgement), .changed)
    }
  }
}
