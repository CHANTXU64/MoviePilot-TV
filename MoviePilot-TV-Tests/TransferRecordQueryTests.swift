import XCTest

@testable import MoviePilot_TV

final class TransferRecordQueryTests: XCTestCase {
  private func record(_ id: Int?, show: String = "100", episode: Int = 1) -> EpisodeTransferRecord {
    EpisodeTransferRecord(
      id: id, mediaID: show, seasons: "S01", episodes: String(format: "E%02d", episode),
      path: "/tv/show/S01E\(episode).mkv")
  }

  /// 按页回记录：第 n 页是 `pages[n-1]`，超出的是空页。记下读了哪些页。
  private final class Pages {
    var pages: [[EpisodeTransferRecord]]
    var total: Int?
    var reads: [Int] = []

    init(_ pages: [[EpisodeTransferRecord]], total: Int?) {
      self.pages = pages
      self.total = total
    }

    func fetch(_ query: String, _ page: Int) -> TransferRecordQuery.Page {
      reads.append(page)
      return (page <= pages.count ? pages[page - 1] : [], total)
    }
  }

  private func read(_ pages: Pages, after previous: TransferRecordQuery?, pageSize: Int = 2, pageLimit: Int = 5)
    async throws -> TransferRecordQuery
  {
    try await TransferRecordQuery.read(
      query: "show*", tmdbID: 100, previous: previous, pageSize: pageSize, pageLimit: pageLimit,
      fetch: { pages.fetch($0, $1) })
  }

  func testIncrementalReadContinuesUntilRemainingSeriesRecordsAreVerified() async throws {
    let first = Pages([[record(3, episode: 3), record(2, show: "200")], [record(1, episode: 1)]], total: 3)
    let initial = try await read(first, after: nil)
    XCTAssertEqual(first.reads, [1, 2])
    XCTAssertEqual(initial.records.map(\.id), [3, 1], "只留这部剧的，从新到旧")

    let second = Pages(
      [[record(5, episode: 5), record(4, episode: 4)], [record(3, episode: 3), record(2, show: "200")],
       [record(1, episode: 6)]], total: 5)
    let updated = try await read(second, after: initial)
    XCTAssertEqual(second.reads, [1, 2, 3], "第 2 页有旧编号，但第 3 页另有本剧记录")
    XCTAssertEqual(updated.records.map(\.id), [5, 4, 3, 1])
    XCTAssertEqual(updated.records.last?.episodes, "E06")
    XCTAssertEqual(updated.total, 5)
  }

  func testInsertionWhilePagingRechecksTheHeadAndIncludesEachRecordOnce() async throws {
    let pages = Pages([[record(4), record(3)], [record(3), record(2)], [record(1)]], total: 4)
    let batch = try await TransferRecordQuery.readBatch(
      queries: ["show*"], tmdbID: 100, previous: [:], pageSize: 2, budget: .init(5)
    ) { query, page in
      if page == 2 {
        pages.pages[0] = [self.record(5), self.record(4)]
        pages.total = 5
      }
      return pages.fetch(query, page)
    }
    XCTAssertTrue(batch.complete)
    XCTAssertEqual(batch.records.map(\.id), [5, 4, 3, 2, 1])
    XCTAssertEqual(batch.queries["show*"]?.total, 5)
  }

  func testRecheckedHeadReplacesReorganizedRecordsAndDropsReassignedOnes() async throws {
    for changed in [record(4, episode: 2), record(4, show: "200")] {
      let pages = Pages([[record(4), record(3)], [record(3), record(2)], [record(1)]], total: 4)
      let batch = try await TransferRecordQuery.readBatch(
        queries: ["show*"], tmdbID: 100, previous: [:], pageSize: 2, budget: .init(4)
      ) { query, page in
        if page == 2 {
          pages.pages[0] = [self.record(5), changed]
          pages.total = 5
        }
        return pages.fetch(query, page)
      }
      XCTAssertTrue(batch.complete)
      XCTAssertEqual(batch.queries["show*"]?.seenIDs, [1, 2, 3, 4, 5])
      let head = changed.mediaID == "100" ? [record(5), changed] : [record(5)]
      XCTAssertEqual(batch.records, head + [record(3), record(2), record(1)])
    }
  }

  func testInconsistentPageStillRetiresEveryReassignedIDFromSnapshot() async throws {
    let prior = TransferRecordQuery.Batch(
      queries: ["Show": .init(records: [record(1), record(2, episode: 2)], seenIDs: [1, 2], total: 2)],
      order: ["Show"])
    for duplicate in [true, false] {
      let fresh = try await TransferRecordQuery.readBatch(
        queries: ["Show"], tmdbID: 100, previous: [:], pageSize: 2, budget: .init(2)
      ) { _, page in
        if page == 1 { return ([self.record(5, show: "200"), self.record(4, show: "200")], 5) }
        return ([self.record(duplicate ? 4 : 3, show: "200"), self.record(1, show: "200")], duplicate ? 5 : 4)
      }
      XCTAssertFalse(fresh.complete)
      XCTAssertEqual(fresh.retainingUncheckedRecords(from: prior).records, [record(2, episode: 2)])
    }
  }

  func testGrowthWithoutMatchingOverlapOrVerifiedHeadIsIncomplete() async throws {
    for (boundary, limit) in [(2, 5), (3, 3), (3, 5)] {
      let pages = Pages([[record(4), record(3)], [record(boundary), record(2)], [record(1)]], total: 4)
      let batch = try await TransferRecordQuery.readBatch(
        queries: ["show*"], tmdbID: 100, previous: [:], pageSize: 2, budget: .init(limit)
      ) { query, page in
        if page == 2 {
          pages.pages[0] = [self.record(5), self.record(6)]
          pages.total = 5
        }
        return pages.fetch(query, page)
      }
      XCTAssertFalse(batch.complete)
      XCTAssertEqual(batch.exhausted, limit == 3)
    }
  }

  func testIncrementalReadDoesNotFetchUnrelatedPagesOrConfirmAnUnreadFile() async throws {
    let old = try await read(Pages([[record(3, episode: 3), record(2, show: "200")], [record(1)]], total: 3), after: nil)
    let first = [record(3, episode: 3), record(2, show: "200")]
    let current = TransferRecordQuery.Target(server: "emby", itemID: "e3", path: try XCTUnwrap(first[0].path))
    let other = TransferRecordQuery.Target(server: "emby", itemID: "e1", path: "/media/show/S01E1.mkv")
    for targets: Set<TransferRecordQuery.Target> in [[current], [current, other]] {
      let pages = Pages([first], total: 3)
      let batch = try await TransferRecordQuery.readBatch(
        queries: ["show*"], tmdbID: 100, previous: ["show*": old], pageSize: 2,
        budget: .init(targets.count == 1 ? 10 : 1), targets: targets, fetch: { pages.fetch($0, $1) })
      XCTAssertEqual(pages.reads, [1])
      XCTAssertEqual(batch.exhausted, targets.contains(other))
      XCTAssertFalse(batch.complete)
      XCTAssertEqual(batch.records, [first[0]])
      let cached = batch.retainingUncheckedRecords(from: .init(queries: ["show*": old], order: ["show*"]))
      XCTAssertEqual(cached.records, [first[0], record(1)])
      XCTAssertFalse(cached.complete)
    }
  }

  func testNumberedFirstEpisodeStillNeedsCompleteHistoryForTheCombinedTail() async throws {
    let single = record(1)
    let pair = EpisodeTransferRecord(id: 2, mediaID: "100", seasons: "S01", episodes: "E03-E04", path: "/mp/show/pair.mkv")
    let pages = Pages([[single, pair], [record(3, episode: 5)]], total: 3)
    let old = try await read(pages, after: nil)
    pages.reads = []
    let batch = try await TransferRecordQuery.readBatch(
      queries: ["show*"], tmdbID: 100, previous: ["show*": old], pageSize: 2, budget: .init(2),
      targets: [
        .init(server: "emby", itemID: "single", path: try XCTUnwrap(single.path)),
        .init(server: "emby", itemID: "pair", path: "/emby/show/pair.mkv", needsRecord: false, season: 1, episode: 3),
      ], fetch: { pages.fetch($0, $1) })
    XCTAssertEqual(pages.reads, [1, 2])
    XCTAssertTrue(batch.complete)
    XCTAssertEqual(batch.records, old.records)
  }

  func testRecordReorganizedInPlaceIsReplacedByTheNewerVersion() async throws {
    // 重新整理过的记录（同一编号）排到最前面，集号改了：用新读到的，不留旧的。
    let initial = try await read(Pages([[record(1, episode: 1)]], total: 1), after: nil)
    let updated = try await read(Pages([[record(1, episode: 2)]], total: 1), after: initial)
    XCTAssertEqual(updated.records, [record(1, episode: 2)])
  }

  func testPrefixHitRenewsOnlyTheFileCheckedByThisRead() async throws {
    let names = ["A*", "B*"]
    let single = record(1), added = record(2, episode: 2)
    let target = TransferRecordQuery.Target(server: "a", itemID: "one", path: try XCTUnwrap(single.path))
    let existing = TransferRecordQuery.Target(
      server: "a", itemID: "pair", path: "/tv/show/pair.mkv", needsRecord: false, coverageKey: "pair")
    let incoming = TransferRecordQuery.Target(
      server: "a", itemID: "two", path: try XCTUnwrap(added.path), needsRecord: false, coverageKey: "two")
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let first = try await TransferRecordQuery.readBatch(
      queries: names, tmdbID: 100, previous: [:], pageSize: 100, budget: .init(10), targets: [target, existing]
    ) { name, _ in name == "A*" ? ([single], 1) : ([], 0) }
    let prior = TransferRecordFiles.Snapshot.refreshed(
      first, previous: nil, queries: names, files: [target, existing], previousChecks: [:], at: start)
    let later = start.addingTimeInterval(14 * 86400)
    let checks = prior.currentCoverage(at: later)
    let files: Set<TransferRecordQuery.Target> = [target, existing, incoming]
    let second = try await TransferRecordQuery.readBatch(
      queries: names, tmdbID: 100, previous: first.queries, pageSize: 100, budget: .init(10),
      targets: files, checkedCoverage: Set(checks.keys)
    ) { _, _ in ([added, single], 2) }
    XCTAssertEqual(second.order, ["A*"])
    let snapshot = TransferRecordFiles.Snapshot.refreshed(
      second, previous: prior, queries: names, files: files, previousChecks: checks, at: later)
    let restored = try JSONDecoder().decode(TransferRecordFiles.Snapshot.self, from: JSONEncoder().encode(snapshot))
    XCTAssertEqual(restored.checkedCoverage, ["pair": start, "two": later])
    let expiry = start.addingTimeInterval(TransferRecordFiles.lifetime)
    XCTAssertTrue(restored.valid(at: expiry))
    XCTAssertFalse(restored.reusable(at: expiry))
    XCTAssertEqual(restored.currentCoverage(at: expiry), ["two": later])
  }

  func testOldCoverageWithoutDatesKeepsRecordsButCannotSkipVerification() throws {
    struct LegacySnapshot: Encodable {
      let checkedAt: Date
      let batch: TransferRecordQuery.Batch
      let checkedCoverage: Set<String>
    }
    let row = record(1)
    let old = LegacySnapshot(checkedAt: Date(), batch: .init(
      queries: ["A*": .init(records: [row], seenIDs: [1], total: 1)], order: ["A*"]), checkedCoverage: ["pair"])
    let restored = try JSONDecoder().decode(TransferRecordFiles.Snapshot.self, from: JSONEncoder().encode(old))
    XCTAssertEqual(restored.batch.records, [row])
    XCTAssertTrue(restored.currentCoverage(at: old.checkedAt).isEmpty)
    let first = TransferRecordQuery.Target(server: "a", itemID: "one", path: try XCTUnwrap(row.path))
    let pair = TransferRecordQuery.Target(
      server: "a", itemID: "pair", path: "/tv/show/pair.mkv", needsRecord: false, coverageKey: "pair")
    XCTAssertFalse(restored.covers([first, pair]))
  }

  func testOnlyPreviouslyCheckedFilesMaySkipTheOriginalName() async throws {
    let single = record(1)
    let pair = EpisodeTransferRecord(id: 2, mediaID: "100", seasons: "S01", episodes: "E03-E04", path: "/mp/show/pair.mkv")
    let target = TransferRecordQuery.Target(server: "a", itemID: "one", path: try XCTUnwrap(single.path))
    let file = TransferRecordQuery.Target(
      server: "a", itemID: "pair", path: "/library/show/pair.mkv", needsRecord: false, season: 1, episode: 3, coverageKey: "pair")
    let names = ["A*", "B*"]
    let first = try await TransferRecordQuery.readBatch(
      queries: names, tmdbID: 100, previous: [:], pageSize: 100, budget: .init(10), targets: [target, file]
    ) { name, _ in ([name == "A*" ? single : pair], 1) }
    XCTAssertEqual(first.records, [single, pair])
    XCTAssertTrue(first.complete)
    let other = TransferRecordQuery.Target(
      server: "a", itemID: "unrelated", path: "/library/show/other.mkv", needsRecord: false, season: 1, episode: 5,
      coverageKey: "other")
    let added = try await TransferRecordQuery.readBatch(
      queries: names, tmdbID: 100, previous: first.queries, pageSize: 100, budget: .init(10), targets: [target, other],
      checkedCoverage: ["pair"]
    ) { name, _ in (name == "A*" ? [single] : [], name == "A*" ? 1 : 0) }
    XCTAssertEqual(added.order, names, "旧文件的核对结果不属于新文件")
    XCTAssertEqual(added.records, [single])
    let again = try await TransferRecordQuery.readBatch(
      queries: names, tmdbID: 100, previous: added.queries, pageSize: 100, budget: .init(10), targets: [target, other],
      checkedCoverage: ["other"]
    ) { _, _ in ([single], 1) }
    XCTAssertEqual(again.order, ["A*"], "同一份文件已经排除合并范围，不必重复扩查")
    XCTAssertEqual(again.records, [single])
  }

  func testFinishesEachPrefixBeforeWideningAndDoesNotUseTruncatedIDs() async throws {
    let terms = ["A*", "B*", "A", "B"]
    var reads: [String] = []
    let result = try await TransferRecordQuery.readBatch(
      queries: terms + ["A"], tmdbID: 100, previous: [:], pageSize: 1, budget: .init(10)
    ) { query, page in
      reads.append(query)
      return ([self.record(page)], 4)
    }
    XCTAssertEqual(reads, ["A*", "A*", "A*", "A*", "B*", "B*", "B*", "B*", "A", "A"])
    let partial = try XCTUnwrap(result.queries["A"])
    XCTAssertFalse(partial.complete)
    let pages = Pages([[record(1)], [record(2)], [record(3)], [record(4)]], total: 4)
    let complete = try await read(pages, after: partial, pageSize: 1)
    XCTAssertEqual(pages.reads, [1, 2, 3, 4])
    XCTAssertTrue(complete.complete)
    let changed = Pages([[record(1)], [record(4)]], total: 2)
    let limited = try await read(changed, after: complete, pageSize: 1, pageLimit: 1)
    XCTAssertEqual(changed.reads, [1])
    XCTAssertFalse(limited.complete)
  }

  func testSuffixRequiresContainingQueryAndExactPathChecksOtherTitle() async throws {
    let path = "/movie/show/E01.mkv"
    let suffix = EpisodeTransferRecord(id: 1, mediaID: "100", seasons: "S01", episodes: "E01", path: "/tv/show/E01.mkv")
    let exact = EpisodeTransferRecord(id: 2, mediaID: "100", seasons: "S01", episodes: "E02", path: path)
    let other = EpisodeTransferRecord(id: 3, mediaID: "100", seasons: "S01", episodes: "E03", path: path)
    let file = try XCTUnwrap(EpisodeFilePath(path: path))
    for (queries, needsExact) in [(["A*", "A"], true), (["A*", "B*"], false), (["A*", "A"], false)] {
      let previous: [String: TransferRecordQuery] = needsExact ? [:] : [
        queries[0]: .init(records: [exact], seenIDs: [2], total: 1),
        queries[1]: .init(records: [other], seenIDs: [3], total: 1),
      ]
      let batch = try await TransferRecordQuery.readBatch(
        queries: queries, tmdbID: 100, previous: previous, pageSize: 100, budget: .init(10),
        targets: [.init(server: "emby", itemID: "e", path: path)]
      ) { query, _ in
        if needsExact { return ([query == "A*" ? suffix : exact], 1) }
        return ([query == "A*" ? exact : other], 1)
      }
      XCTAssertEqual(batch.order, queries)
      let result = try XCTUnwrap(EpisodeFilePath.matches(batch.records, paths: [file])[file.fullPath])
      XCTAssertEqual(result.placement?.episodes, needsExact ? [2] : nil)
    }
  }

  func testUnresolvedHistoryConflictDoesNotBlockAnotherFileOrRenewOldCoverage() async throws {
    let first = record(1)
    let other = record(2, episode: 2)
    let conflict = EpisodeTransferRecord(
      id: 3, mediaID: "100", seasons: "S01", episodes: "E01", episodeGroup: "alt", path: first.path)
    let old = TransferRecordQuery.Batch(
      queries: ["A*": .init(records: [first, other], seenIDs: [1, 2], total: 2),
                "B*": .init(records: [conflict], seenIDs: [3], total: 1)], order: ["A*", "B*"])
    let targets: Set<TransferRecordQuery.Target> = [
      .init(server: "emby", itemID: "1", path: try XCTUnwrap(first.path)),
      .init(server: "emby", itemID: "2", path: try XCTUnwrap(other.path)),
    ]
    var limited = try await TransferRecordQuery.readBatch(
      queries: old.order, tmdbID: 100, previous: old.queries, pageSize: 2, budget: .init(1), targets: targets
    ) { _, _ in ([first, other], 2) }
    XCTAssertTrue(limited.exhausted)
    limited.preserveConflicts(from: old)
    let restored = try JSONDecoder().decode(TransferRecordQuery.Batch.self, from: JSONEncoder().encode(limited))
    let paths = targets.compactMap(\.filePath)
    let evidence = EpisodeTransferEvidence(batch: restored, prefixes: Set(old.order))
    let matches = EpisodeFilePath.matches(evidence.records, paths: paths, unresolvedPaths: evidence.unresolvedPaths)
    XCTAssertNil(matches[try XCTUnwrap(first.path)]?.placement)
    XCTAssertEqual(matches[try XCTUnwrap(other.path)]?.placement, other.placement)
  }

  func testTwoCopiesWithDifferentGroupRecordsUseTheirOwnExactPaths() async throws {
    let a = "/a/show/S01/E01.mkv"
    let b = "/b/show/S01/E01.mkv"
    var reads = [String]()
    let batch = try await TransferRecordQuery.readBatch(
      queries: ["A*", "B*", "A", "B"], tmdbID: 100, previous: [:], pageSize: 100, budget: .init(10)
    ) { query, _ in
      reads.append(query)
      let first = query == "A*"
      return ([EpisodeTransferRecord(
        id: first ? 1 : 2, mediaID: "100", seasons: "S01", episodes: "E01",
        episodeGroup: first ? "g1" : "g2", path: first ? a : b)], 1)
    }
    XCTAssertEqual(reads, ["A*", "B*", "A", "B"])
    XCTAssertEqual(batch.records.map(\.episodeGroup), ["g1", "g2"])
    let files = [a, b].enumerated().map {
      ServerMediaItem(id: "e\($0.offset)", kind: .episode, seasonNumber: 1, episodeNumber: 1, path: $0.element)
    }
    let index = ServerEpisodeIndex(serverName: "local", hasSeries: true, episodes: files,
      lists: [
        EpisodeListKey(episodeGroup: "g1", season: 1): [TmdbEpisode(id: 104, episodeNumber: 1)],
        EpisodeListKey(episodeGroup: "g2", season: 1): [TmdbEpisode(id: 105, episodeNumber: 1)],
      ], records: batch.records)
    XCTAssertEqual(index.confirmedEpisodes(tmdbEpisodeID: 104).map(\.id), ["e0"])
    XCTAssertEqual(index.confirmedEpisodes(tmdbEpisodeID: 105).map(\.id), ["e1"])
    XCTAssertNil(index.incompleteReason)
  }

  func testExhaustionAndPartialFailureDoNotEraseEarlierPagesOrResurrectReplacements() async throws {
    let previous = TransferRecordQuery.Batch(
      queries: ["A*": .init(records: [record(1), record(2)], seenIDs: [1, 2], total: 2)], order: ["A*"])
    for limit in [0, 1, 2] {
      let batch = try await TransferRecordQuery.readBatch(
        queries: ["A*"], tmdbID: 100, previous: [:], pageSize: 1, budget: .init(limit)
      ) { _, page in
        if page == 2 { throw APIError.httpStatus(statusCode: 502, message: nil) }
        return ([self.record(1, episode: 3)], 3)
      }
      let result = batch.retainingUncheckedRecords(from: previous)
      XCTAssertFalse(result.complete)
      XCTAssertEqual(result.records, limit == 0 ? previous.records : [record(1, episode: 3), record(2)])
    }
  }

  func testMixedIDsInvalidateMovedAndReassignedRecordsBeforeFilteringTheSeries() async throws {
    let old = [record(1), record(2, episode: 2), record(3, episode: 3), record(4, episode: 4)]
    let previous = TransferRecordQuery.Batch(
      queries: ["Show*": .init(records: old, seenIDs: [1, 2, 3, 4], total: 4)], order: ["Show*"])
    let moved = record(1, episode: 5)
    let missingPath = EpisodeTransferRecord(id: 3, mediaID: "100", seasons: "S01", episodes: "E03", path: nil)
    let rows = [moved, record(2, show: "200"), missingPath, record(nil, show: "200")]
    for limit in [1, 2] {
      let fresh = try await TransferRecordQuery.readBatch(
        queries: ["Show*"], tmdbID: 100, previous: [:], pageSize: 4, budget: .init(limit)
      ) { _, page in
        if page == 2 { throw APIError.httpStatus(statusCode: 502, message: nil) }
        return (rows, 8)
      }
      XCTAssertNil(fresh.queries["Show*"]?.seenIDs)
      let result = fresh.retainingUncheckedRecords(from: previous)
      XCTAssertFalse(result.complete)
      XCTAssertEqual(result.queries["Show*"]?.records, [moved, missingPath, old[3]])
      XCTAssertEqual(result.records, [moved, missingPath, old[3]])
      XCTAssertNil(result.queries["Show*"]?.seenIDs)
    }
  }

  func testMixedIDsInCompletedPrefixRetireReassignedFilesFromAnUnreadKeyword() async throws {
    let old = TransferRecordQuery.Batch(
      queries: ["Show": .init(records: [record(1), record(2, episode: 2)], seenIDs: [1, 2], total: 2)],
      order: ["Show"])
    let fresh = try await TransferRecordQuery.readBatch(
      queries: ["Show*", "Show"], tmdbID: 100, previous: [:], pageSize: 2, budget: .init(1)
    ) { _, _ in ([self.record(1, show: "200"), self.record(nil, show: "200")], 2) }
    XCTAssertTrue(fresh.exhausted)
    XCTAssertNil(fresh.queries["Show*"]?.seenIDs)
    let retained = fresh.retainingUncheckedRecords(from: old)
    XCTAssertEqual(retained.records, [record(2, episode: 2)])
    let saved = try JSONEncoder().encode(retained)
    let restored = try JSONDecoder().decode(TransferRecordQuery.Batch.self, from: saved)
    XCTAssertNil(restored.queries["Show*"]?.seenIDs)
    XCTAssertEqual(restored.records, retained.records)
  }

  func testCompletedPrefixRemovalAlsoRetiresTheDuplicateFromAnUnavailableQuery() {
    let old = TransferRecordQuery(records: [record(1)], seenIDs: [1], total: 1)
    let oldBroad = TransferRecordQuery(records: [record(1), record(2, episode: 2)], seenIDs: [1, 2], total: 2)
    let prior = TransferRecordQuery.Batch(queries: ["a*": old, "a": oldBroad], order: ["a*", "a"])
    let partial = TransferRecordQuery.Batch(
      queries: ["a*": .init(records: [], seenIDs: [], total: 0)], order: ["a*"], failed: true)
    let current = partial.retainingUncheckedRecords(from: prior)
    XCTAssertEqual(current.records, [record(2, episode: 2)])
    XCTAssertFalse(current.complete)
    XCTAssertNil(current.queries["a"]?.seenIDs)
  }

  func testSeveralServersShareTheRemainingBudget() async throws {
    let budget = TransferRecordQuery.Budget(3)
    let pages = Pages([[record(1)], [record(2)]], total: 2)
    for call in 1...2 {
      let batch = try await TransferRecordQuery.readBatch(
        queries: ["A"], tmdbID: 100, previous: [:], pageSize: 1, budget: budget,
        fetch: { pages.fetch($0, $1) })
      XCTAssertEqual(batch.exhausted, call == 2)
      XCTAssertEqual(batch.queries["A"]?.complete, call == 1)
    }
    XCTAssertEqual(pages.reads, [1, 2, 1])
  }

  func testRecordsWithoutIDsAreAlwaysReadFromTheStart() async throws {
    let pages = Pages([[record(nil), record(nil, episode: 2)], [record(nil, episode: 3)]], total: 3)
    let initial = try await read(pages, after: nil)
    XCTAssertNil(initial.seenIDs)
    pages.reads = []
    let again = try await read(pages, after: initial)
    XCTAssertEqual(pages.reads, [1, 2], "认不出读过的记录，只能从头读")
    XCTAssertEqual(again.records.count, 3)
  }

  func testMissingTotalMeansStartingOver() async throws {
    let pages = Pages([[record(2, episode: 2), record(1, episode: 1)]], total: nil)
    let initial = try await read(pages, after: nil, pageSize: 10)
    pages.pages = [[record(3, episode: 3), record(2, episode: 2), record(1, episode: 1)]]
    pages.reads = []
    let again = try await read(pages, after: initial, pageSize: 10)
    XCTAssertEqual(pages.reads, [1])
    XCTAssertEqual(again.records.map(\.id), [3, 2, 1], "没有总数没法核对，按从头读的结果")
  }

  func testRemovedRecordIsDroppedWhenTheTotalDoesNotAddUp() async throws {
    let initial = try await read(Pages([[record(2, episode: 2), record(1, episode: 1)]], total: 2), after: nil)
    // 第 2 条被删、新整理了第 3 条：总数还是 2。
    let pages = Pages([[record(3, episode: 3), record(1, episode: 1)]], total: 2)
    let again = try await read(pages, after: initial)
    XCTAssertEqual(pages.reads, [1, 1], "增量读一页，对不上，从头再读")
    XCTAssertEqual(again.records.map(\.id), [3, 1])
  }
}
