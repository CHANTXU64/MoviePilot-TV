import XCTest

@testable import MoviePilot_TV

/// 详情、季列表、集列表和识别的会话缓存：空列表不覆盖、详情不重复请求、换账号清空。
@MainActor
final class MediaCacheTests: XCTestCase {
  private var service: APIService!

  override func setUp() async throws {
    try await super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaCacheURLProtocol.self))
    MediaCacheURLProtocol.stub = MediaCacheURLProtocolStub()
    service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "cache-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true], user_id: 601,
      user_name: "cache-user", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "http://media-cache-tests.local", token: user.access_token, currentUser: user)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
  }

  override func tearDown() async throws {
    service = nil
    APIService.removeURLProtocolForTesting(MediaCacheURLProtocol.self)
    try await super.tearDown()
  }

  private var stub: MediaCacheURLProtocolStub { MediaCacheURLProtocol.stub }

  private func stubResponse(_ path: String, _ json: String, statusCode: Int = 200) {
    stub.set(path, Data(json.utf8), statusCode: statusCode)
  }

  func testReorganizeRereadsDirectoryAndStopsWhenDefaultOrStorageChanges() async throws {
    let user = Token(access_token: "cache-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 601, user_name: "cache-user", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "http://media-cache-tests.local", token: user.access_token, currentUser: user)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    let directories = "/api/v1/storage/directories"
    let storages = "/api/v1/system/setting/public/Storages"
    func update(_ action: String, _ instance: String) {
      stubResponse(directories,
        #"[{"library_path":"/media","library_storage":"nas","transfer_type":"\#(action)"}]"#)
      stubResponse(storages, #"{"value":[{"name":"盘","id":"\#(instance)","type":"nas"}]}"#)
    }
    func editor() async -> ReorganizeViewModel {
      let model = ReorganizeViewModel(logIds: [10], fileItem: nil, apiService: service)
      await model.loadConfig()
      XCTAssertNil(model.loadErrorMessage)
      model.selectTargetPath("/media")
      return model
    }
    update("move", "one")
    let first = await editor()
    XCTAssertEqual(first.form.transfer_type, "move")
    update("copy", "one")
    let submitted = await first.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertTrue(first.errorMessage?.contains("已变化") == true)
    let second = await editor()
    XCTAssertEqual(second.form.transfer_type, "copy")
    XCTAssertEqual(second.form.target_storage, "one")
    update("copy", "two")
    let moved = await second.submit(background: true)
    XCTAssertFalse(moved)
    XCTAssertTrue(second.errorMessage?.contains("已变化") == true)
    let third = await editor()
    XCTAssertEqual(third.form.target_storage, "two")
    XCTAssertEqual(stub.requestCount("/api/v1/transfer/manual"), 0)
    stubResponse("/api/v1/transfer/manual", #"{"success":true,"data":{"items":[{"state":"accepted"}]}}"#)
    let accepted = await third.submit(background: true)
    XCTAssertTrue(accepted, third.errorMessage ?? "")
    XCTAssertEqual(stub.requestCount("/api/v1/transfer/manual"), 1)
    XCTAssertEqual(stub.requestCount(directories), 6)
    XCTAssertEqual(stub.requestCount(storages), 6)

    // 即使目录仍写着实例 ID，存储配置里删掉了该实例也不能按原字符串继续提交。
    stubResponse(directories, #"[{"library_path":"/media","library_storage":"two","transfer_type":"copy"}]"#)
    let removed = await editor()
    XCTAssertEqual(removed.form.target_storage, "two")
    stubResponse(storages, #"{"value":[]}"#)
    let stale = await removed.submit(background: true)
    XCTAssertFalse(stale)
    XCTAssertTrue(removed.errorMessage?.contains("已变化") == true)
    XCTAssertEqual(stub.requestCount("/api/v1/transfer/manual"), 1)
  }

  func testFirstPageUsesSourceAndPageAndRetriesEmptyResponses() async throws {
    let tmdb = "/api/v1/tmdb/person/credits/30"
    let douban = "/api/v1/douban/person/credits/30"
    stubResponse(tmdb, "[]")
    _ = try await service.fetchPersonCredits(personId: "30", source: "themoviedb")
    for path in [tmdb, douban] { stubResponse(path, #"[{"title":"作品","tmdb_id":15}]"#) }
    for _ in 0..<2 {
      _ = try await service.fetchPersonCredits(personId: "30", source: "themoviedb")
      _ = try await service.fetchPersonCredits(personId: "30", source: "douban")
      _ = try await service.fetchPersonCredits(personId: "30", source: "douban", page: 2)
    }
    XCTAssertEqual(stub.requestCount(tmdb), 2)
    XCTAssertEqual(stub.requestCount(douban), 3)
  }

  func testRecommendationRefreshFailureAndEmptyResultCannotReviveOldPage() async throws {
    for path in [
      "recommend/tmdb_trending", "bangumi/recommend/15", "anilist/recommend/15",
      "tmdb/recommend/15/movie", "tmdb/similar/15/movie", "douban/recommend/15/movie",
    ] {
      let endpoint = "/api/v1/" + path
      stubResponse(endpoint, #"[{"title":"旧推荐"}]"#)
      for _ in 0..<2 {
        let cached = try await service.fetchRecommend(path: path)
        XCTAssertEqual(cached.first?.title, "旧推荐")
      }
      XCTAssertEqual(stub.requestCount(endpoint), 1)
      stubResponse(endpoint, "{}", statusCode: 500)
      do {
        _ = try await service.fetchRecommend(path: path, forceRefresh: true)
        XCTFail("强刷失败应返回错误")
      } catch APIError.httpStatus(500, _, _) {}
      stubResponse(endpoint, #"[{"title":"恢复"}]"#)
      let recovered = try await service.fetchRecommend(path: path)
      XCTAssertEqual(recovered.first?.title, "恢复")
      XCTAssertEqual(stub.requestCount(endpoint), 3)
      stubResponse(endpoint, "[]")
      let empty = try await service.fetchRecommend(path: path, forceRefresh: true)
      XCTAssertTrue(empty.isEmpty)
      stubResponse(endpoint, #"[{"title":"新推荐"}]"#)
      for _ in 0..<2 {
        let fresh = try await service.fetchRecommend(path: path)
        XCTAssertEqual(fresh.first?.title, "新推荐")
      }
      XCTAssertEqual(stub.requestCount(endpoint), 5)
    }
  }

  func testCustomRecommendationAndLaterPagesRemainLive() async throws {
    for (path, page) in [("tmdb/recommend/15/movie/custom", 1), ("anilist/recommend/15", 2)] {
      let endpoint = "/api/v1/" + path
      for name in ["原列表", "新列表"] {
        stubResponse(endpoint, #"[{"title":"\#(name)"}]"#)
        let items = try await service.fetchRecommend(path: path, page: page)
        XCTAssertEqual(items.first?.title, name)
      }
      XCTAssertEqual(stub.requestCount(endpoint), 2)
    }
  }

  func testPeopleCollectionsRecommendationsAndFormOptionsAreShared() async throws {
    let person = "/api/v1/tmdb/person/30"
    let collection = "/api/v1/tmdb/collection/20"
    let related = "/api/v1/bangumi/recommend/15"
    let directories = "/api/v1/download/paths"
    stubResponse(person, #"{"name":"演员","id":30}"#)
    stubResponse(collection, #"[{"title":"作品"}]"#)
    stubResponse(related, #"[{"title":"推荐"}]"#)
    stubResponse(directories, #"[{"name":"默认"}]"#)
    for _ in 0..<2 {
      _ = try await service.fetchPersonDetail(personId: "30", source: "themoviedb")
      _ = try await service.fetchCollection(collectionId: 20, page: 1, title: "合集")
      _ = try await service.fetchSourceRecommendations(source: "bangumi", mediaID: "15")
      _ = try await service.fetchDownloadDirectoriesOptions()
    }
    for path in [person, collection, related, directories] {
      XCTAssertEqual(stub.requestCount(path), 1, path)
    }
    _ = try await service.fetchDownloadDirectories()
    XCTAssertEqual(stub.requestCount(directories), 2)
  }

  func testSeasonIdentityIgnoresTitleHintsButSeparatesSeasonZero() async throws {
    let path = "/api/v1/media/seasons"
    stubResponse(path, #"[{"season_number":1}]"#)
    for title in ["全名", "别名"] {
      let media = MediaInfo(tmdb_id: 110, title: title, type: "电视剧", year: title == "全名" ? "2024" : nil)
      _ = try await service.getMediaSeasons(media: media)
    }
    XCTAssertEqual(stub.requestCount(path), 1)
    let special = MediaInfo(tmdb_id: 110, type: "电视剧", season: 0)
    _ = try await service.getMediaSeasons(media: special)
    XCTAssertEqual(stub.requestCount(path), 2)
  }

  func testArtworkMissDoesNotBlockRepairAndFullDetailUpdatesPaths() async throws {
    let path = "/api/v1/media/218"
    stubResponse(path, "{}")
    let missing = try await service.cachedTmdbPosterPath(tmdbID: 218, type: "电影")
    XCTAssertNil(missing)
    stubResponse(path, #"{"tmdb_id":218,"title":"电影","poster_path":"/a.jpg"}"#)
    let first = try await service.cachedTmdbPosterPath(tmdbID: 218, type: "电影")
    XCTAssertEqual(first, "/a.jpg")
    stubResponse(path, #"{"tmdb_id":218,"title":"电影","poster_path":"/b.jpg"}"#)
    _ = try await service.fetchMediaDetail(media: .init(tmdb_id: 218, type: "电影"))
    let latest = try await service.cachedTmdbPosterPath(tmdbID: 218, type: "电影")
    XCTAssertEqual(latest, "/b.jpg")
    XCTAssertEqual(stub.requestCount(path), 3)
  }

  func testArtworkCanRecoverWhileTheFullDetailStillHasNoImage() async throws {
    let media = MediaInfo(tmdb_id: 219, type: "电影")
    let path = "/api/v1/media/219"
    stubResponse(path, #"{"tmdb_id":219,"title":"电影"}"#)
    _ = try await service.fetchMediaDetail(media: media, forceRefresh: true)
    let empty = try await service.cachedTmdbPosterPath(tmdbID: 219, type: "电影")
    XCTAssertNil(empty)
    XCTAssertEqual(stub.requestCount(path), 1)
    service.sessionScope.tmdbArtworkCache.invalidateAll()
    stubResponse(path, #"{"tmdb_id":219,"title":"电影","poster_path":"/added.jpg"}"#)
    let repaired = try await service.cachedTmdbPosterPath(tmdbID: 219, type: "电影")
    XCTAssertEqual(repaired, "/added.jpg")
    XCTAssertEqual(stub.requestCount(path), 2)
  }

  func testDoubanCapacityEvictsOneShortLivedMiss() async {
    let cache = DoubanDirectCache(capacity: 2)
    await cache.store(.found("11"), for: "a")
    await cache.store(.missing, for: "b")
    await cache.store(.found("33"), for: "c")
    let removed = await cache.entry(for: "b")
    let kept = await cache.entry(for: "a")
    let added = await cache.entry(for: "c")
    XCTAssertNil(removed)
    XCTAssertNotNil(kept)
    XCTAssertNotNil(added)
  }

  func testEmptyEpisodeListRefreshDoesNotReplaceCachedList() async throws {
    stubResponse(
      "/api/v1/tmdb/110/1",
      #"{"success":true,"data":[{"id":11,"episode_number":1,"name":"第一集","air_date":"2020-01-01"}]}"#
    )
    let first = try await service.fetchTmdbEpisodes(tmdbID: 110, season: 1, episodeGroup: nil)
    XCTAssertEqual(first.map(\.name), ["第一集"])

    stubResponse("/api/v1/tmdb/110/1", #"{"success":true,"data":[]}"#)
    let forced = try await service.fetchTmdbEpisodes(
      tmdbID: 110, season: 1, episodeGroup: nil, forceRefresh: true)
    XCTAssertTrue(forced.isEmpty, "强刷拿到的空列表照常返回给发起方")

    let cached = try await service.fetchTmdbEpisodes(tmdbID: 110, season: 1, episodeGroup: nil)
    XCTAssertEqual(cached.map(\.name), ["第一集"], "空列表不覆盖已有的非空列表")
    XCTAssertEqual(stub.requestCount("/api/v1/tmdb/110/1"), 2)
  }

  func testEmptySeasonCatalogRefreshDoesNotReplaceCachedSeasons() async throws {
    let media = MediaInfo(tmdb_id: 110, source: "themoviedb", title: "测试剧", type: "电视剧")
    stubResponse("/api/v1/media/seasons", #"{"success":true,"data":[{"season_number":1}]}"#)
    let first = try await service.getMediaSeasons(media: media)
    XCTAssertEqual(first.compactMap(\.season_number), [1])

    stubResponse("/api/v1/media/seasons", #"{"success":true,"data":[]}"#)
    let forced = try await service.getMediaSeasons(media: media, forceRefresh: true)
    XCTAssertTrue(forced.isEmpty)

    let cached = try await service.getMediaSeasons(media: media)
    XCTAssertEqual(cached.compactMap(\.season_number), [1])
    XCTAssertEqual(stub.requestCount("/api/v1/media/seasons"), 2)
  }

  func testGroupRecoverySeparatesStaleEpisodeListsFromStaleSeasonCatalogs() async throws {
    let group = "split"
    let catalog = "/api/v1/media/group/seasons/split"
    let seasons = #"[{"season_number":3},{"season_number":4}]"#
    stubResponse("/api/v1/media/groups/110", #"[{"id":"split","name":"季","group_count":2,"episode_count":2}]"#)
    stubResponse(catalog, seasons)
    _ = try await service.fetchEpisodeGroups(tmdbId: 110)
    _ = try await service.getGroupSeasons(groupId: group)
    for season in [3, 4] {
      stubResponse("/api/v1/tmdb/110/\(season)", #"[{"id":\#(season),"episode_number":1}]"#)
      _ = try await service.fetchTmdbEpisodes(tmdbID: 110, season: season, episodeGroup: group)
    }
    let fresh = service.groupListCacheStatus(tmdbID: 110, seasons: [3, 4])
    XCTAssertTrue(fresh.loaded)
    XCTAssertTrue(fresh.unverified.isEmpty)
    stubResponse("/api/v1/tmdb/110/4", "[]")
    _ = try await service.fetchTmdbEpisodes(tmdbID: 110, season: 4, episodeGroup: group, forceRefresh: true)
    XCTAssertEqual(service.groupListCacheStatus(tmdbID: 110, seasons: [3, 4]).unverified, [4])
    let visible = try await service.fetchTmdbEpisodes(tmdbID: 110, season: 4, episodeGroup: group)
    XCTAssertEqual(visible.first?.id, 4)
    stubResponse(catalog, "[]")
    _ = try await service.getGroupSeasons(groupId: group, forceRefresh: true)
    XCTAssertEqual(service.groupListCacheStatus(tmdbID: 110, seasons: [3, 4]).unverified, [3, 4])
    stubResponse(catalog, seasons)
    _ = try await service.getGroupSeasons(groupId: group, forceRefresh: true)
    XCTAssertEqual(service.groupListCacheStatus(tmdbID: 110, seasons: [3, 4]).unverified, [4])
  }

  func testEmptyGroupSeasonsRefreshDoesNotReplaceCachedSeasons() async throws {
    stubResponse("/api/v1/media/group/seasons/group-1", #"{"success":true,"data":[{"season_number":2}]}"#)
    let first = try await service.getGroupSeasons(groupId: "group-1")
    XCTAssertEqual(first.compactMap(\.season_number), [2])

    stubResponse("/api/v1/media/group/seasons/group-1", #"{"success":true,"data":[]}"#)
    let forced = try await service.getGroupSeasons(groupId: "group-1", forceRefresh: true)
    XCTAssertTrue(forced.isEmpty)

    let cached = try await service.getGroupSeasons(groupId: "group-1")
    XCTAssertEqual(cached.compactMap(\.season_number), [2])
    XCTAssertEqual(stub.requestCount("/api/v1/media/group/seasons/group-1"), 2)
  }

  /// 多数剧本来就没有剧集组：空列表要记住，短时间内不重复请求。
  func testEmptyEpisodeGroupsAreCached() async throws {
    stubResponse("/api/v1/media/groups/110", #"{"success":true,"data":[]}"#)
    let first = try await service.fetchEpisodeGroups(tmdbId: 110)
    let second = try await service.fetchEpisodeGroups(tmdbId: 110)
    XCTAssertTrue(first.isEmpty)
    XCTAssertTrue(second.isEmpty)
    XCTAssertEqual(stub.requestCount("/api/v1/media/groups/110"), 1)
  }

  func testDetailIsSharedAndUnusableDetailIsNotCached() async throws {
    let media = MediaInfo(
      tmdb_id: 210, source: "themoviedb", media_id: "210", title: "测试电影", type: "电影")
    stubResponse("/api/v1/media/210", #"{"success":true,"data":{"title":"测试电影","tmdb_id":210,"type":"电影"}}"#)
    _ = try await service.fetchMediaDetail(media: media)
    _ = try await service.fetchMediaDetail(media: media)
    XCTAssertEqual(stub.requestCount("/api/v1/media/210"), 1)

    _ = try await service.fetchMediaDetail(media: media, forceRefresh: true)
    XCTAssertEqual(stub.requestCount("/api/v1/media/210"), 2)

    let emptyMedia = MediaInfo(
      tmdb_id: 211, source: "themoviedb", media_id: "211", title: "空详情", type: "电影")
    stubResponse("/api/v1/media/211", #"{"success":true,"data":{}}"#)
    let firstEmpty = try await service.fetchMediaDetail(media: emptyMedia)
    XCTAssertFalse(firstEmpty.hasDisplayableDetail)
    _ = try await service.fetchMediaDetail(media: emptyMedia)
    XCTAssertEqual(stub.requestCount("/api/v1/media/211"), 2, "不能显示的详情不缓存")
  }

  /// 补海报只要图片路径：整份详情不进详情缓存，之后同一地址的详情请求照常重新读取；图片路径仍由自己的缓存复用。
  func testArtworkLookupDoesNotFillTheDetailCache() async throws {
    stubResponse(
      "/api/v1/media/214",
      #"{"success":true,"data":{"title":"补图电影","tmdb_id":214,"type":"电影","poster_path":"/p.jpg","backdrop_path":"/b.jpg"}}"#
    )
    let poster = try await service.cachedTmdbPosterPath(tmdbID: 214, type: "电影")
    let backdrop = try await service.cachedTmdbBackdropPath(tmdbID: 214, type: "电影")
    XCTAssertEqual(poster, "/p.jpg")
    XCTAssertEqual(backdrop, "/b.jpg")
    XCTAssertEqual(stub.requestCount("/api/v1/media/214"), 1, "海报和背景图共用一次请求")

    let media = MediaInfo(tmdb_id: 214, source: "themoviedb", media_id: "214", type: "电影")
    _ = try await service.fetchMediaDetail(media: media)
    XCTAssertEqual(stub.requestCount("/api/v1/media/214"), 2, "补图读过的详情不留在详情缓存里")
  }

  /// v3 的详情请求不带片名：详情页读过的详情，补海报直接从详情缓存取，不再发请求。
  func testArtworkLookupReusesAnExistingDetail() async throws {
    stubResponse(
      "/api/v1/media/215",
      #"{"success":true,"data":{"title":"已读电影","tmdb_id":215,"type":"电影","poster_path":"/p215.jpg"}}"#
    )
    let media = MediaInfo(
      tmdb_id: 215, source: "themoviedb", media_id: "215", title: "已读电影", type: "电影")
    _ = try await service.fetchMediaDetail(media: media)
    let poster = try await service.cachedTmdbPosterPath(tmdbID: 215, type: "电影")
    XCTAssertEqual(poster, "/p215.jpg")
    XCTAssertEqual(stub.requestCount("/api/v1/media/215"), 1, "补图复用详情页已读的详情")
  }

  func testTopShelfRechecksPostersBeforeTheSharedDetailCacheExpires() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = TopShelfSharedStore(containerURL: directory)
    let movies = (1...6).map { (id: Int) in
      MediaInfo(tmdb_id: id, source: "themoviedb", title: "电影\(id)", type: "电影",
        poster_path: "https://images.local/poster\(id).jpg")
    }
    for id in 1...6 {
      stubResponse("/api/v1/media/\(id)", #"{"tmdb_id":\#(id),"title":"电影","type":"电影"}"#)
    }
    var time = Date()
    var images: [String] = []
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: store, fetchSources: { [] },
      fetchRecommendations: { _ in movies },
      fetchImage: { url in
        images.append(url.lastPathComponent)
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      storeToken: { _, _ in true }, notifyChange: { notifications += 1 }, now: { time })

    await manager.refreshNow()
    let original = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(original.items.count, 6)
    XCTAssertTrue(original.items.allSatisfy { $0.needsImageRetry == nil })
    XCTAssertEqual(images.count, 6)
    images = []
    time += TopShelfSnapshot.freshness - 1
    await manager.refreshNow()
    XCTAssertEqual(stub.requestCount("/api/v1/media/1"), 1)
    XCTAssertEqual(try store.loadState()?.snapshot, original)

    time += 1
    await manager.refreshNow()
    XCTAssertEqual(stub.requestCount("/api/v1/media/1"), 2, "重新确认有没有横图")
    XCTAssertEqual(images, [], "仍然只有海报时不重下同一张图")
    XCTAssertEqual(notifications, 1, "只更新复查时间不打扰主屏")

    stubResponse("/api/v1/media/1",
      #"{"tmdb_id":1,"title":"电影","type":"电影","backdrop_path":"https://images.local/new.jpg"}"#)
    time += TopShelfSnapshot.freshness
    await manager.refreshNow()
    let updated = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(images, ["new.jpg"])
    XCTAssertNotEqual(original.items.first?.imageRelativePath, updated.items.first?.imageRelativePath)
    XCTAssertEqual(notifications, 2)
    time += TopShelfSnapshot.freshness
    await manager.refreshNow()
    XCTAssertEqual(stub.requestCount("/api/v1/media/1"), 3, "已经换成横图就不再重查")
    XCTAssertEqual(stub.requestCount("/api/v1/media/2"), 4)
    XCTAssertEqual(notifications, 2)
  }

  func testDetailCacheIsClearedWhenTheAccountChanges() async throws {
    let media = MediaInfo(
      tmdb_id: 212, source: "themoviedb", media_id: "212", title: "测试电影", type: "电影")
    stubResponse("/api/v1/media/212", #"{"success":true,"data":{"title":"测试电影","tmdb_id":212,"type":"电影"}}"#)
    _ = try await service.fetchMediaDetail(media: media)
    XCTAssertEqual(stub.requestCount("/api/v1/media/212"), 1)

    let other = Token(
      access_token: "other-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true], user_id: 602,
      user_name: "other-user", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "http://media-cache-tests.local", token: other.access_token, currentUser: other)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    _ = try await service.fetchMediaDetail(media: media)
    XCTAssertEqual(stub.requestCount("/api/v1/media/212"), 2, "换账号后不复用旧会话的详情")
  }

  func testNameRecognitionIsCachedWithNormalizedType() async throws {
    stubResponse(
      "/api/v1/media/search",
      #"{"success":true,"data":[{"tmdb_id":300,"title":"测试剧","original_title":"测试剧","type":"电视剧","year":"2020","media_source":"themoviedb","media_id":"300"}]}"#
    )
    let first = try await service.cachedRecognizedTmdbId(title: "测试剧", year: "2020", type: "电视剧")
    let second = try await service.cachedRecognizedTmdbId(title: "测试剧", year: "2020", type: "tv")
    XCTAssertEqual(first, 300)
    XCTAssertEqual(second, 300)
    XCTAssertEqual(stub.requestCount("/api/v1/media/search"), 1, "归一化后的类型共用同一结论")
  }

  /// 空白年份按“没给年份”识别并共用同一条结论：首页卡片的年份可能是空串，不能因此认不出、
  /// 也不能留一条“没认出”挡住其他入口。
  func testNameRecognitionTreatsBlankYearAsMissing() async throws {
    stubResponse(
      "/api/v1/media/search",
      #"{"success":true,"data":[{"tmdb_id":301,"title":"无年份剧","original_title":"无年份剧","type":"电视剧","year":"2019","media_source":"themoviedb","media_id":"301"}]}"#
    )
    let blank = try await service.cachedRecognizedTmdbId(title: " 无年份剧 ", year: " ", type: "电视剧")
    let missing = try await service.cachedRecognizedTmdbId(title: "无年份剧", year: nil, type: "电视剧")
    XCTAssertEqual(blank, 301)
    XCTAssertEqual(missing, 301)
    XCTAssertEqual(stub.requestCount("/api/v1/media/search"), 1)
  }

  func testNameRecognitionFailureIsNotCached() async throws {
    stubResponse("/api/v1/media/search", #"{"success":false,"message":"search failed"}"#, statusCode: 500)
    stubResponse("/api/v1/media/recognize", #"{"success":false,"message":"recognize failed"}"#, statusCode: 500)
    for _ in 0..<2 {
      _ = try? await service.cachedRecognizedTmdbId(title: "失败电影", year: "2021", type: "电影")
    }
    XCTAssertEqual(stub.requestCount("/api/v1/media/search"), 2, "请求失败不写缓存，下次重新识别")
  }

  /// 类型归一化和首尾空白共用同一结论；别名顺序另算（见 `testDoubanRecognitionCacheRespectsAliasOrder`）。
  func testDoubanRecognitionIsCachedByNormalizedQuery() async throws {
    stubResponse(
      "/api/v1/media/search",
      #"{"success":true,"data":[{"douban_id":"1292052","title":"测试电影","type":"电影","year":"2020","media_source":"douban","media_id":"1292052"}]}"#
    )
    let first = try await service.recognizeDoubanID(
      title: "测试电影", aliases: ["别名B", "别名A"], year: "2020", type: "电影")
    let second = try await service.recognizeDoubanID(
      title: " 测试电影 ", aliases: ["别名B", "别名A"], year: "2020", type: "movie")
    XCTAssertEqual(first, "1292052")
    XCTAssertEqual(second, first)
    XCTAssertEqual(stub.requestCount("/api/v1/media/search"), 1)
  }

  /// 搜索按别名原顺序取查询：交换顺序可能命中不同条目，不能共用同一缓存键。
  func testDoubanRecognitionCacheRespectsAliasOrder() async throws {
    stubResponse("/api/v1/media/search", #"{"success":true,"data":[]}"#)
    stub.setSearchTitleResponse(
      "别名A",
      Data(
        #"{"success":true,"data":[{"douban_id":"111","title":"别名A","type":"电影","year":"2020","media_source":"douban","media_id":"111"}]}"#
          .utf8))
    let first = try await service.recognizeDoubanID(
      title: "测试电影", aliases: ["别名A", "别名B"], year: "2020", type: "电影")
    let second = try await service.recognizeDoubanID(
      title: "测试电影", aliases: ["别名B", "别名A"], year: "2020", type: "电影")
    XCTAssertEqual(first, "111")
    XCTAssertEqual(second, "111")
    XCTAssertEqual(
      stub.requestCount("/api/v1/media/search"), 5, "交换别名顺序后按新的查询顺序重新搜索")
  }

  func testDoubanRecognitionMissIsCachedButFailureIsNot() async throws {
    stubResponse("/api/v1/media/search", #"{"success":true,"data":[]}"#)
    let missFirst = try await service.recognizeDoubanID(title: "没有的电影", year: "2020", type: "电影")
    let missSecond = try await service.recognizeDoubanID(title: "没有的电影", year: "2020", type: "电影")
    XCTAssertNil(missFirst)
    XCTAssertNil(missSecond)
    XCTAssertEqual(stub.requestCount("/api/v1/media/search"), 1, "没查到也短暂记住")

    stubResponse("/api/v1/media/search", #"{"success":false,"message":"search failed"}"#, statusCode: 500)
    for _ in 0..<2 {
      _ = try? await service.recognizeDoubanID(title: "失败的电影", year: "2021", type: "电影")
    }
    XCTAssertEqual(stub.requestCount("/api/v1/media/search"), 3, "请求失败不写缓存")
  }
}

private final class MediaCacheURLProtocolStub: @unchecked Sendable {
  private let lock = NSLock()
  private var responses: [String: (statusCode: Int, data: Data)] = [:]
  private var searchTitleResponses: [String: (statusCode: Int, data: Data)] = [:]
  private var requests: [String] = []

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    responses.removeAll()
    searchTitleResponses.removeAll()
    requests.removeAll()
  }

  func set(_ path: String, _ data: Data, statusCode: Int) {
    lock.lock()
    defer { lock.unlock() }
    responses[path] = (statusCode, data)
  }

  func setSearchTitleResponse(_ title: String, _ data: Data, statusCode: Int = 200) {
    lock.lock()
    defer { lock.unlock() }
    searchTitleResponses[title] = (statusCode, data)
  }

  func response(for request: URLRequest) -> (statusCode: Int, data: Data) {
    lock.lock()
    defer { lock.unlock() }
    let path = request.url?.path ?? ""
    requests.append(path)
    if path == "/api/v1/media/search", let url = request.url,
      let title = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == "title" })?.value,
      let stubbed = searchTitleResponses[title]
    {
      return stubbed
    }
    return responses[path] ?? (200, Data(#"{"success":true,"data":null}"#.utf8))
  }

  func requestCount(_ path: String) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return requests.count(where: { $0 == path })
  }
}

private final class MediaCacheURLProtocol: URLProtocol {
  nonisolated(unsafe) static var stub = MediaCacheURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "media-cache-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = MediaCacheURLProtocolContext(
      request: request,
      clientBox: MediaCacheURLProtocolClientBox(protocolInstance: self, client: client))
    loadingTask = Task {
      let (statusCode, data) = Self.stub.response(for: context.request)
      guard !Task.isCancelled, let url = context.request.url else { return }
      let response = HTTPURLResponse(
        url: url, statusCode: statusCode, httpVersion: nil,
        headerFields: ["Content-Type": "application/json"])!
      context.clientBox.succeed(response: response, data: data)
    }
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class MediaCacheURLProtocolContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: MediaCacheURLProtocolClientBox

  init(request: URLRequest, clientBox: MediaCacheURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class MediaCacheURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(response: HTTPURLResponse, data: Data) {
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }
}
