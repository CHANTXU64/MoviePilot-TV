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

  func testSubscriptionDownloadsFollowMappingReplacementAndExpiry() async throws {
    let store = makeStore()
    let download = try JSONDecoder().decode(SubscriptionDownloadTask.self, from: Data(
      #"{"media":{"type":"电视剧","title":"另一个译名","tmdbid":456,"season":"S03"}}"#.utf8))
    let subscribe = try JSONDecoder().decode(Subscribe.self, from: Data(
      #"{"type":"电视剧","name":"某剧","media_source":"douban","media_id":"123","season":2}"#.utf8))
    func matches(_ server: String) async -> Bool {
      let tasks = await store.matchingSubscriptionDownloads([download], serverKey: server)
      return tasks[0].belongs(to: subscribe)
    }
    await record(store, mapping())
    let first = await matches(mappingServerA)
    let otherServer = await matches(mappingServerB)
    XCTAssertTrue(first)
    XCTAssertFalse(otherServer)
    await record(store, mapping(tmdbID: 789))
    let replaced = await matches(mappingServerA)
    XCTAssertFalse(replaced)
    await record(store, mapping())
    let restored = await matches(mappingServerA)
    XCTAssertTrue(restored)
    clock.now = clock.now.addingTimeInterval(MediaMappingStore.lifetime + 1)
    let expired = await matches(mappingServerA)
    XCTAssertFalse(expired)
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
    let reverseAfterExpiry = await store.confirmedSource(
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

    let hit = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    let otherSeason = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 2, serverKey: mappingServerA)
    let wholeShow = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: nil, serverKey: mappingServerA)
    XCTAssertEqual(hit?.mediaID, "123")
    XCTAssertNil(otherSeason)
    XCTAssertNil(wholeShow)
  }

  func testWholeShowRelationIsNotIndexedInReverse() async {
    let store = makeStore()
    let wholeShow = mapping(season: nil, tmdbSeason: nil)
    await record(store, wholeShow, season: nil)

    let forward = await store.confirmedMapping(
      forwardKey: forwardKey(season: nil), serverKey: mappingServerA)
    let reverse = await store.confirmedSource(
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
    let reverse = await store.confirmedSource(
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
    let reverse = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(forward, mapping, "正向仍可用它做选季提示")
    XCTAssertNil(reverse, "没有分季证据，不能反查选定某一季的豆瓣条目")
  }

  /// 整剧请求但回包明确给了来源季，就是分季证据，反查可用。
  func testWholeShowRequestWithExplicitSourceSeasonCanConfirmAReverseSeason() async {
    let store = makeStore()
    let mapping = mapping(season: 2, tmdbSeason: 3)
    await record(store, mapping, season: nil)

    let reverse = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(reverse?.mediaID, "123")
  }

  /// 负值 `tmdb_season` 不是分季证据：对同一查询键要按整剧回退短存，
  /// 既不能登记成 30 天的分季确认，也不能被反查选中某一季。
  func testNegativeTmdbSeasonIsNotSeasonEvidence() async {
    let store = makeStore()
    let negative = mapping(season: 2, tmdbSeason: -1)
    await record(store, negative, season: 2)

    let reverse = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: -1,
      serverKey: mappingServerA)
    XCTAssertNil(reverse, "负值季号不能当成分季证据反查来源条目")

    // 正向仍能读到这条关系（它确实是后端给的那条），但按回退短存。
    let forward = await store.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertEqual(forward, negative)

    clock.now = clock.now.addingTimeInterval(3601)
    let expired = await store.confirmedMapping(
      forwardKey: forwardKey(), serverKey: mappingServerA)
    XCTAssertNil(expired, "负值季号按整剧回退短存 1 小时，过期后重新查找")
  }

  /// 明确确认的第 0 季仍进反向索引。
  func testConfirmedSpecialSeasonIsIndexed() async {
    let store = makeStore()
    let mapping = mapping(season: 0, tmdbSeason: 0)
    await record(store, mapping, season: 0)

    let reverse = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 0, serverKey: mappingServerA)
    XCTAssertEqual(reverse?.mediaID, "123")
  }

  func testMovieRelationUsesUnseasonedReverseKey() async {
    let store = makeStore()
    let movie = mapping(type: "movie", season: nil, tmdbType: "movie", tmdbSeason: nil)
    await record(store, movie, mediaType: "movie", season: nil)

    let hit = await store.confirmedSource(
      source: "douban", tmdbType: "movie", tmdbID: 456, tmdbSeason: nil, serverKey: mappingServerA)
    XCTAssertEqual(hit?.mediaID, "123")
  }

  func testConflictingSourceIDsAreNotUsedInReverse() async {
    let store = makeStore()
    await record(store, mapping())
    await record(
      store, mapping(mediaID: "456", season: 3), mediaID: "456", season: 3)

    let conflicted = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertNil(conflicted, "同一反向键下有两个不同编号时不猜")
  }

  func testReplacingForwardKeyRebuildsReverseIndex() async {
    let store = makeStore()
    await record(store, mapping())
    await record(store, mapping(tmdbID: 789))

    let oldTarget = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    let newTarget = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 789, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertNil(oldTarget)
    XCTAssertEqual(newTarget?.mediaID, "123")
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

    let hit = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(hit?.mediaID, "123")
  }

  /// 跨类型关系（豆瓣剧集 → TMDB 电影）：反查带回来源自己的类型，豆瓣接口按它拼地址。
  func testReverseLookupReturnsTheSourceType() async {
    let store = makeStore()
    let crossType = mapping(type: "tv", season: nil, tmdbType: "movie", tmdbSeason: nil)
    await record(store, crossType, season: nil)

    let hit = await store.confirmedSource(
      source: "douban", tmdbType: "movie", tmdbID: 456, tmdbSeason: nil, serverKey: mappingServerA)
    XCTAssertEqual(hit, MediaMappingStore.ConfirmedSource(mediaID: "123", type: "tv"))
  }

  /// 同一编号按两种类型确认到同一 TMDB 电影：分不清该用哪种类型，按冲突处理。
  func testSameSourceIDWithDifferentTypesIsAConflict() async {
    let store = makeStore()
    await record(
      store, mapping(type: "tv", season: nil, tmdbType: "movie", tmdbSeason: nil), season: nil)
    await record(
      store, mapping(type: "movie", season: nil, tmdbType: "movie", tmdbSeason: nil),
      mediaType: "movie", season: nil)

    let hit = await store.confirmedSource(
      source: "douban", tmdbType: "movie", tmdbID: 456, tmdbSeason: nil, serverKey: mappingServerA)
    XCTAssertNil(hit)
  }

  /// 超出容量时先清过期记录：保存得晚但已过期的分季回退，不能挤掉更早保存、仍有效的确认关系。
  func testCapacityDropsExpiredRecordsBeforeEvictingLiveOnes() async {
    let store = makeStore(capacityPerServer: 2)
    await record(store, mapping(mediaID: "1"), mediaID: "1")
    clock.now = clock.now.addingTimeInterval(10)
    await record(store, mapping(mediaID: "2", season: nil, tmdbSeason: nil), mediaID: "2")
    clock.now = clock.now.addingTimeInterval(2 * 3600)
    await record(store, mapping(mediaID: "3"), mediaID: "3")

    let first = await store.confirmedMapping(
      forwardKey: forwardKey(mediaID: "1"), serverKey: mappingServerA)
    let third = await store.confirmedMapping(
      forwardKey: forwardKey(mediaID: "3"), serverKey: mappingServerA)
    XCTAssertEqual(first, mapping(mediaID: "1"), "仍有效的确认关系保留")
    XCTAssertEqual(third, mapping(mediaID: "3"))
  }

  // MARK: - 分季回退

  /// 明确查某季只拿到整剧回退：按原请求键短存 1 小时，不写进无季入口，过期后再打开会重新查找。
  func testSeasonFallbackIsShortLivedAndStaysOnTheSeasonKey() async {
    let store = makeStore()
    let fallback = mapping(season: nil, tmdbSeason: 1)
    await record(store, fallback, season: 2)

    let seasonKey = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    let wholeShowKey = await store.confirmedMapping(
      forwardKey: forwardKey(season: nil), serverKey: mappingServerA)
    XCTAssertEqual(seasonKey, fallback)
    XCTAssertNil(wholeShowKey, "分季回退不能串进无季入口")

    clock.now = clock.now.addingTimeInterval(3601)
    let expired = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    XCTAssertNil(expired, "回退短存 1 小时后重新查找")
  }

  /// 同一个查询键已有分季确认时，晚到的整剧回退（例如同键 GET 慢于 POST）不覆盖它，并返回已确认的关系。
  func testLateSeasonFallbackDoesNotOverrideAConfirmedSeasonTarget() async {
    let store = makeStore()
    let confirmed = mapping(season: 2, tmdbSeason: 4)
    await record(store, confirmed, season: 2)
    let returned = await store.record(
      mapping(season: nil, tmdbSeason: 1), source: "douban", mediaID: "123",
      mediaType: "tv", requestedSeason: 2, serverKey: mappingServerA)

    let stored = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    let seasonFour = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 4, serverKey: mappingServerA)
    XCTAssertEqual(returned, confirmed)
    XCTAssertEqual(stored, confirmed)
    XCTAssertEqual(seasonFour?.mediaID, "123")

    clock.now = clock.now.addingTimeInterval(3601)
    let afterAnHour = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    XCTAssertEqual(afterAnHour, confirmed, "确认关系仍按 30 天保存")
  }

  /// 查某季回退到一条整剧关系、目标是 TMDB 电影：同样算回退，存 1 小时，也不能覆盖同键已确认的分季结果。
  func testSeasonFallbackToAMovieIsShortLivedAndDoesNotOverrideConfirmed() async {
    let store = makeStore()
    let movieFallback = mapping(season: nil, tmdbID: 789, tmdbType: "movie", tmdbSeason: nil)
    await record(store, movieFallback, season: 2)
    clock.now = clock.now.addingTimeInterval(3601)
    let expired = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    XCTAssertNil(expired, "整剧回退到电影也只短存 1 小时")

    let confirmed = mapping(season: 2, tmdbSeason: 4)
    await record(store, confirmed, season: 2)
    let returned = await store.record(
      movieFallback, source: "douban", mediaID: "123", mediaType: "tv",
      requestedSeason: 2, serverKey: mappingServerA)
    let stored = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    XCTAssertEqual(returned, confirmed)
    XCTAssertEqual(stored, confirmed)
  }

  /// 来源季对上、目标是 TMDB 电影：这一季明确对应到一部电影，按确认关系存 30 天。
  func testSeasonMappedToAMovieIsAConfirmedRelation() async {
    let store = makeStore()
    let seasonMovie = mapping(season: 2, tmdbID: 789, tmdbType: "movie", tmdbSeason: nil)
    await record(store, seasonMovie, season: 2)
    clock.now = clock.now.addingTimeInterval(3601)
    let stored = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    XCTAssertEqual(stored, seasonMovie)
  }

  /// 分季回退之后拿到分季确认：直接替换，并按 30 天保存。
  func testConfirmedSeasonReplacesAnEarlierFallback() async {
    let store = makeStore()
    await record(store, mapping(season: nil, tmdbSeason: 1), season: 2)
    let confirmed = mapping(season: 2, tmdbSeason: 4)
    await record(store, confirmed, season: 2)

    clock.now = clock.now.addingTimeInterval(3601)
    let stored = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    XCTAssertEqual(stored, confirmed)
  }

  /// 同一个查询键拿到不同的分季确认时，新结果覆盖旧结果；别的查询键不受影响。
  func testNewConfirmedResultReplacesOnlyItsOwnKey() async {
    let store = makeStore()
    let unseasoned = mapping(season: nil, tmdbSeason: 3)
    await record(store, unseasoned, season: nil)
    await record(store, mapping(season: 2, tmdbSeason: 3), season: 2)
    let corrected = mapping(season: 2, tmdbSeason: 4)
    await record(store, corrected, season: 2)

    let seasonKey = await store.confirmedMapping(
      forwardKey: forwardKey(season: 2), serverKey: mappingServerA)
    let wholeShowKey = await store.confirmedMapping(
      forwardKey: forwardKey(season: nil), serverKey: mappingServerA)
    let seasonThree = await store.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3, serverKey: mappingServerA)
    XCTAssertEqual(seasonKey, corrected)
    XCTAssertEqual(wholeShowKey, unseasoned, "只写原查询键")
    XCTAssertNil(seasonThree, "旧的分季确认被替换后不再反查")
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
