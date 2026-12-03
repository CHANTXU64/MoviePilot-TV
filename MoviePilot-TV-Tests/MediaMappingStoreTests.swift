import XCTest

@testable import MoviePilot_TV

private let mappingServerA = "https://mapping-server-a.example"
private let mappingServerB = "https://mapping-server-b.example"

/// 后端确认关系的磁盘缓存：按服务器隔离、30 天有效、反向索引只从正向记录重建。
final class MediaMappingStoreTests: XCTestCase {
  private var directoryURL: URL!
  private let clock = MappingTestClock(Date(timeIntervalSince1970: 1_700_000_000))

  override func setUpWithError() throws {
    try super.setUpWithError()
    directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("MediaMappingStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let directoryURL { try? FileManager.default.removeItem(at: directoryURL) }
    directoryURL = nil
    try super.tearDownWithError()
  }

  private var fileURL: URL { directoryURL.appendingPathComponent("MediaMapping.v1.json") }

  private func mapping(
    source: String = "douban",
    mediaID: String = "123",
    type: String = "tv",
    season: Int? = 2,
    tmdbID: Int = 456,
    tmdbType: String = "tv",
    tmdbSeason: Int? = 3
  ) -> MediaMapping {
    MediaMapping(
      media_source: source, media_id: mediaID, type: type, season: season,
      tmdb_id: tmdbID, tmdb_type: tmdbType, tmdb_season: tmdbSeason)
  }

  private func forwardKey(mediaID: String = "123", mediaType: String = "tv", season: Int? = 2)
    -> String
  {
    MediaMappingStore.forwardKey(
      source: "douban", mediaID: mediaID, mediaType: mediaType, season: season)
  }

  private func makeStore(capacityPerServer: Int = MediaMappingStore.capacityPerServer)
    -> MediaMappingStore
  {
    let clock = self.clock
    return MediaMappingStore(
      fileURL: fileURL, capacityPerServer: capacityPerServer, now: { clock.now })
  }

  private func record(
    _ store: MediaMappingStore,
    _ mapping: MediaMapping,
    mediaID: String = "123",
    mediaType: String = "tv",
    season: Int? = 2,
    serverKey: String = mappingServerA
  ) async {
    await store.record(
      mapping, source: "douban", mediaID: mediaID, mediaType: mediaType,
      requestedSeason: season, serverKey: serverKey)
  }

  func testRecordedRelationSurvivesNewInstance() async {
    let store = makeStore()
    await record(store, mapping())
    await store.flush()

    let reopened = makeStore()
    let confirmed = await reopened.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertEqual(confirmed, mapping())
  }

  func testServersDoNotShareRelations() async {
    let store = makeStore()
    await record(store, mapping())
    await store.flush()

    let reopened = makeStore()
    let onServerA = await reopened.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    let onServerB = await reopened.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerB)
    XCTAssertEqual(onServerA, mapping())
    XCTAssertNil(onServerB)
  }

  func testRelationExpiresAfterThirtyDays() async {
    let store = makeStore()
    await record(store, mapping())

    clock.now = clock.now.addingTimeInterval(30 * 24 * 3600 - 1)
    let beforeExpiry = await store.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertEqual(beforeExpiry, mapping())

    clock.now = clock.now.addingTimeInterval(2)
    let afterExpiry = await store.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertNil(afterExpiry)
    let reverseAfterExpiry = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertNil(reverseAfterExpiry)
  }

  func testCorruptedFileLoadsAsEmptyAndCanBeWrittenAgain() async throws {
    try Data("not json".utf8).write(to: fileURL)
    let store = makeStore()
    let confirmed = await store.confirmedMapping(forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertNil(confirmed)

    await record(store, mapping())
    await store.flush()
    let reopened = makeStore()
    let reloaded = await reopened.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertEqual(reloaded, mapping())
  }

  func testCapacityEvictsEarliestSavedRelation() async {
    let store = makeStore(capacityPerServer: 2)
    for mediaID in ["1", "2", "3"] {
      await record(store, mapping(mediaID: mediaID), mediaID: mediaID)
      clock.now = clock.now.addingTimeInterval(1)
    }

    let evicted = await store.confirmedMapping(
      forwardKey: forwardKey(mediaID: "1"), serverKey: mappingServerA)
    let keptSecond = await store.confirmedMapping(
      forwardKey: forwardKey(mediaID: "2"), serverKey: mappingServerA)
    let keptThird = await store.confirmedMapping(
      forwardKey: forwardKey(mediaID: "3"), serverKey: mappingServerA)
    XCTAssertNil(evicted)
    XCTAssertEqual(keptSecond?.media_id, Optional("2"))
    XCTAssertEqual(keptThird?.media_id, Optional("3"))
  }

  func testReverseLookupRequiresMatchingConfirmedTVSeason() async {
    let store = makeStore()
    await record(store, mapping())

    let hit = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    let otherSeason = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 2, serverKey: mappingServerA)
    let wholeShow = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: nil, serverKey: mappingServerA)
    XCTAssertEqual(hit, "123")
    XCTAssertNil(otherSeason)
    XCTAssertNil(wholeShow)
  }

  func testWholeShowRelationIsNotIndexedInReverse() async {
    let store = makeStore()
    let wholeShow = mapping(season: nil, tmdbSeason: nil)
    await record(store, wholeShow, season: nil)

    let forward = await store.confirmedMapping(
      forwardKey: forwardKey(season: nil), serverKey: mappingServerA)
    let reverse = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(forward, wholeShow)
    XCTAssertNil(reverse, "整剧关系不进反向索引，不能当成某一季的对应")
  }

  /// 请求明确某一季、回包却是整剧（season: null）时，`tmdb_season` 只能算提示，不能反查成该季的确认关系。
  func testWholeShowEchoDoesNotConfirmAReverseSeason() async {
    let store = makeStore()
    let mapping = mapping(season: nil, tmdbSeason: 3)
    await record(store, mapping, mediaID: "123", season: 2)

    let forward = await store.confirmedMapping(forwardKey: forwardKey(), serverKey: mappingServerA)
    let reverse = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(forward, mapping, "正查仍能拿到整剧关系")
    XCTAssertNil(reverse, "回显不是请求的那一季，不能当成分季确认")
  }

  /// 请求和回包都没有来源季时，`tmdb_season` 只是提示：反查不能拿它当某一季的确认关系。
  func testWholeShowRequestAloneDoesNotConfirmAReverseSeason() async {
    let store = makeStore()
    let mapping = mapping(season: nil, tmdbSeason: 3)
    await record(store, mapping, season: nil)

    let forward = await store.confirmedMapping(
      forwardKey: forwardKey(season: nil), serverKey: mappingServerA)
    let reverse = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(forward, mapping, "正向仍可用它做选季提示")
    XCTAssertNil(reverse, "没有分季证据，不能反查选定某一季的豆瓣条目")
  }

  /// 整剧请求但回包明确给了来源季，就是分季证据，反查可用。
  func testWholeShowRequestWithExplicitSourceSeasonCanConfirmAReverseSeason() async {
    let store = makeStore()
    let mapping = mapping(season: 2, tmdbSeason: 3)
    await record(store, mapping, season: nil)

    let reverse = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(reverse, "123")
  }

  /// 明确确认的第 0 季仍进反向索引。
  func testConfirmedSpecialSeasonIsIndexed() async {
    let store = makeStore()
    let mapping = mapping(season: 0, tmdbSeason: 0)
    await record(store, mapping, season: 0)

    let reverse = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 0, serverKey: mappingServerA)
    XCTAssertEqual(reverse, "123")
  }

  func testMovieRelationUsesUnseasonedReverseKey() async {
    let store = makeStore()
    let movie = mapping(type: "movie", season: nil, tmdbType: "movie", tmdbSeason: nil)
    await record(store, movie, mediaType: "movie", season: nil)

    let hit = await store.confirmedSourceID(
      source: "douban", tmdbType: "movie", tmdbID: 456, tmdbSeason: nil, serverKey: mappingServerA)
    XCTAssertEqual(hit, "123")
  }

  func testConflictingSourceIDsAreNotUsedInReverse() async {
    let store = makeStore()
    await record(store, mapping())
    await record(
      store, mapping(mediaID: "456", season: 3), mediaID: "456", season: 3)

    let conflicted = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertNil(conflicted, "同一反向键下有两个不同编号时不猜")
  }

  func testReplacingForwardKeyRebuildsReverseIndex() async {
    let store = makeStore()
    await record(store, mapping())
    await record(store, mapping(tmdbID: 789))

    let oldTarget = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    let newTarget = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 789, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertNil(oldTarget)
    XCTAssertEqual(newTarget, "123")
  }

  func testRelationsThatDoNotEchoTheRequestAreNotRecorded() async {
    let store = makeStore()
    await record(store, mapping(mediaID: "999"), mediaID: "123")
    await record(store, mapping(tmdbID: 0))
    await record(store, mapping(tmdbType: "person"))
    await record(store, mapping(season: 3), mediaID: "123", season: 2)

    let confirmed = await store.confirmedMapping(forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertNil(confirmed)
  }

  func testSameSourceIDFromTwoForwardKeysIsNotAConflict() async {
    let store = makeStore()
    await record(store, mapping())
    // 同一个豆瓣条目的另一季也确认到同一 TMDB 季：编号相同，仍可用。
    await record(store, mapping(mediaID: "123", season: 3), mediaID: "123", season: 3)

    let hit = await store.confirmedSourceID(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(hit, "123")
  }
}

private final class MappingTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Date

  init(_ date: Date) {
    stored = date
  }

  var now: Date {
    get {
      lock.lock()
      defer { lock.unlock() }
      return stored
    }
    set {
      lock.lock()
      stored = newValue
      lock.unlock()
    }
  }
}
