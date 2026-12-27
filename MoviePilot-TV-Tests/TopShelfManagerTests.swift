import UIKit
import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfManagerTests: XCTestCase {
  func testPublishesAtMostSixFullyPreparedCards() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 820, defaults: fixture.defaults)
    let mediaItems = (1...12).map {
      media(id: $0, title: "卡片\($0)", poster: "https://images.local/\($0).jpg")
    }
    var preparedIDs: [Int] = []
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] }, fetchRecommendations: { _ in mediaItems },
      fetchDetail: { item in
        preparedIDs.append(item.tmdb_id!)
        return item
      },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )
    await manager.refreshNow()
    let snapshot = try XCTUnwrap(try fixture.store.loadState()?.snapshot)
    XCTAssertEqual(snapshot.items.count, 6)
    XCTAssertEqual(preparedIDs, Array(1...6))
    // 账号标识只用来判断这一批该不该显示，不写进卡片链接。
    XCTAssertEqual(snapshot.refreshConfiguration?.accountKey, try XCTUnwrap(service.session.account?.shelfKey))
    for item in snapshot.items {
      let payload = try XCTUnwrap(TopShelfDeepLink.payload(from: item.displayURL))
      XCTAssertEqual(payload.title, item.title)
      XCTAssertNotNil(fixture.store.cardImageURL(for: payload))
    }
    XCTAssertEqual(fixture.store.presentation(at: Date())?.items.count, 6)
  }

  /// 打不开的卡片触发的重建不能把当前会话的有效批次清掉：清掉之后刷新若被延后或失败，
  /// 首页就只剩空货架。已发布的批次属于当前会话时，只让系统重读一次。
  func testDeniedLinkReloadKeepsCurrentPublishedBatch() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 861, defaults: fixture.defaults)
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 1, title: "卡片", poster: "https://images.local/1.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in
        TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: { notifications += 1 }
    )
    await manager.refreshNow()
    let published = try XCTUnwrap(try fixture.store.loadState()?.snapshot)
    XCTAssertEqual(published.sessionID, service.session.imageNamespace)
    let notificationsAfterPublish = notifications

    manager.reloadShelfAfterDeniedLink()

    let after = try XCTUnwrap(try fixture.store.loadState()?.snapshot)
    XCTAssertEqual(after.items.count, published.items.count)
    XCTAssertGreaterThan(notifications, notificationsAfterPublish, "仍要让系统重读一次货架")
  }

  /// 主屏被关掉后，磁盘上仍残留着上一次的批次（例如关屏时清除失败、或扩展又把状态写了回去）。
  /// 这时不能走「让系统重读」的快速分支：那会把一份已经不该发布的批次继续暴露给系统，
  /// 用户点到的还是旧卡片。必须真正作废。
  ///
  /// 注意不能让同一个 manager 先 `select(nil)` 再回写快照：`select(nil)` 自己就会走
  /// `stronglyInvalidate` 清空磁盘，之后的回写会让用例在修复前也通过（假回归）。
  func testDeniedLinkInvalidatesPublishedBatchWhenDisplayIsNoLongerPermitted() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 862, defaults: fixture.defaults)
    var notifications = 0

    // 先正常发布一版批次，拿到真实的快照和来源。
    let publishing = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 1, title: "卡片", poster: "https://images.local/1.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in
        TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: { notifications += 1 }
    )
    await publishing.refreshNow()
    let published = try XCTUnwrap(try fixture.store.loadState()?.snapshot)
    let selection = try XCTUnwrap(publishing.selection)
    let sessionID = service.session.imageNamespace

    // 主屏是关闭状态，但磁盘上还留着这份属于当前会话的旧批次。
    service.accountData.setBool(true, for: .topShelfDisabled)
    try fixture.store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: sessionID,
        selection: selection,
        snapshot: published
      ))
    XCTAssertNotNil(try fixture.store.loadState()?.snapshot)

    let closedManager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in [] },
      fetchDetail: { $0 },
      fetchImage: { _ in
        TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: { notifications += 1 }
    )
    XCTAssertNil(closedManager.selection, "主屏关闭时 manager 不该选出展示来源")
    let notificationsBeforeInvalidate = notifications

    closedManager.reloadShelfAfterDeniedLink()

    XCTAssertNil(
      try fixture.store.loadState()?.snapshot,
      "主屏关闭后旧批次必须真正撤下，不能继续让系统重读")
    XCTAssertGreaterThan(
      notifications, notificationsBeforeInvalidate, "撤下旧批次仍要让系统重读一次")
  }

  /// 撤权后同样不能走快速分支：`isSelectionPermitted` 为 false 时系统继续读旧快照，
  /// 会把无权显示的卡片留在主屏上。
  func testDeniedLinkInvalidatesPublishedBatchAfterPermissionRevoked() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 863, defaults: fixture.defaults)
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 1, title: "卡片", poster: "https://images.local/1.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in
        TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: { notifications += 1 }
    )
    manager.start(refreshImmediately: false)
    await manager.refreshNow()
    let published = try XCTUnwrap(try fixture.store.loadState()?.snapshot)
    let selection = manager.selection

    // 保留推荐，只撤掉详情权限：会话身份变化（权限指纹）但不换账号。
    service.replaceSessionForTesting(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: Token(
        access_token: service.token ?? "", token_type: "bearer",
        super_user: FlexibleBool(false), permissions: ["discovery": true],
        features: ["discovery.explore": false],
        user_id: 863, user_name: "user-863", avatar: nil))
    XCTAssertNil(try fixture.store.loadState()?.snapshot)
    // 模拟系统仍持有旧快照，点击时也须撤下。
    try fixture.store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: service.session.imageNamespace,
        selection: selection,
        snapshot: published
      ))
    let notificationsBeforeInvalidate = notifications

    manager.reloadShelfAfterDeniedLink()

    XCTAssertNil(
      try fixture.store.loadState()?.snapshot,
      "撤权后旧批次必须真正撤下")
    XCTAssertGreaterThan(notifications, notificationsBeforeInvalidate)
  }

  func testCancelledPreparationPreservesCurrentAndPreviousBytesAndReclaimsEachFailedBatch()
    async throws
  {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 850, defaults: fixture.defaults)
    let original = TopShelfTestArtwork.landscapeData()
    var round = 0
    var failList = false
    var time = Date()
    var gate = AsyncRecommendationGate()
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        if failList { throw TestManagerError.imageFailed }
        // 每一轮都是新片，才会重新取图。
        return (1...2).map { index in
          let id = round * 10 + index
          return self.media(id: id, title: "卡片\(id)", poster: "https://images.local/\(id).jpg")
        }
      },
      fetchDetail: { item in
        if round > 1 && item.tmdb_id == round * 10 + 2 {
          _ = await gate.wait()
          try Task.checkCancellation()
        }
        return item
      },
      fetchImage: { _ in
        try TopShelfImageLoader.originalImage(
          from: round == 0 ? original : TopShelfTestArtwork.data)
      }, storeToken: { _, _ in true }, notifyChange: {}, now: { time })
    await manager.refreshNow()
    round = 1
    time += TopShelfSnapshot.freshness
    await manager.refreshNow()
    let published = try XCTUnwrap(fixture.store.loadState())
    XCTAssertNotNil(published.previousSnapshot)
    let files = try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL)
    XCTAssertEqual(files.count, 4)
    try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
    time += TopShelfSnapshot.freshness
    for value in 2...4 {
      round = value
      gate = AsyncRecommendationGate()
      let task = Task { await manager.refreshNow() }
      await gate.waitUntilStarted()
      task.cancel()
      await gate.release([])
      await task.value
      XCTAssertEqual(try fixture.store.loadState(), published)
      let remaining = try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL)
      for (path, data) in files {
        XCTAssertTrue(remaining[path] == data, "取消不能改写或回收已发布资源：\(path)")
      }
      try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
      failList = true
      await manager.refreshNow()
      failList = false
      XCTAssertEqual(
        Set(try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL).keys), Set(files.keys))
    }
  }

  func testRecommendationAndExploreCardsFreezeTheirOwnEntryOrigin() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 839, defaults: fixture.defaults)
    let item = media(id: 42, title: "中文电视剧", poster: "https://images.local/42.jpg")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] }, fetchRecommendations: { _ in [item] }, fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      notifyChange: {})
    await manager.refreshNow()
    let recommendation = try XCTUnwrap(fixture.store.loadState()?.snapshot?.items.first)
    var exploration = ExploreConfiguration()
    exploration.selectedType = .tvs
    exploration.tmdbLanguage = "zh"
    manager.select(TopShelfSelection(exploration: exploration), from: service)
    await manager.refreshNow()
    let explore = try XCTUnwrap(fixture.store.loadState()?.snapshot?.items.first)
    XCTAssertEqual(TopShelfDeepLink.payload(from: recommendation.displayURL)?.entryOrigin, .recommend)
    XCTAssertEqual(TopShelfDeepLink.payload(from: explore.displayURL)?.entryOrigin, .explore)
    XCTAssertEqual(recommendation.identifier, explore.identifier, "归属与媒体身份分开")
    XCTAssertNotEqual(recommendation.displayURL, explore.displayURL)
  }

  func testCardUsesDetailBackdropDownsampledToCardSize() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 830, defaults: fixture.defaults)
    let image = TopShelfTestArtwork.landscapeData()
    var requested: [URL] = []
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 830, title: "横图", poster: "https://images.local/poster.jpg")]
      },
      fetchDetail: { item in
        MediaInfo(
          tmdb_id: item.tmdb_id, source: item.source, title: item.title, type: item.type,
          backdrop_path: "https://images.local/original/backdrop.jpg")
      },
      fetchImage: { url in
        requested.append(url)
        return try TopShelfImageLoader.originalImage(from: image)
      }, notifyChange: {})
    await manager.refreshNow()
    let item = try XCTUnwrap(fixture.store.loadState()?.snapshot?.items.first)
    XCTAssertEqual(requested.map(\.absoluteString), ["https://images.local/original/backdrop.jpg"])
    XCTAssertNil(item.needsImageRetry)
    let files = try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL)
    XCTAssertEqual(Array(files.keys), [item.imageRelativePath], "只保存一张横卡")
    XCTAssertNotEqual(files[item.imageRelativePath], image, "不保存下载的原图")
    let card = try XCTUnwrap(
      UIImage(
        contentsOfFile: XCTUnwrap(fixture.store.imageURL(relativePath: item.imageRelativePath)).path
      )?.cgImage)
    XCTAssertLessThanOrEqual(card.width, Int(ceil(TopShelfImageLoader.cardSize.width * 2)))
    XCTAssertGreaterThan(card.width, card.height)
  }

  /// 详情或横图没取到时先出卡片，半小时后只补缺图的那几张。
  func testMissingDetailOrBackdropShowsPosterAndRetriesOnlyThoseCards() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 821, defaults: fixture.defaults)
    var time = Date()
    var broken = true
    var details: [Int] = []
    var images: [String] = []
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        (1...6).map { self.media(id: $0, title: "卡片\($0)", poster: "https://images.local/poster\($0).jpg") }
      },
      fetchDetail: { item in
        let id = item.tmdb_id!
        details.append(id)
        if broken, id == 1 { throw TestManagerError.imageFailed }
        return MediaInfo(
          tmdb_id: id, source: item.source, title: item.title, type: item.type,
          poster_path: item.poster_path, backdrop_path: "https://images.local/backdrop\(id).jpg")
      },
      fetchImage: { url in
        images.append(url.lastPathComponent)
        if broken, url.lastPathComponent == "backdrop2.jpg" { throw TestManagerError.imageFailed }
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      storeToken: { _, _ in true }, notifyChange: { notifications += 1 }, now: { time })
    await manager.refreshNow()
    let published = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(published.items.map { $0.needsImageRetry == true }, [true, true, false, false, false, false])
    XCTAssertEqual(images.prefix(3), ["poster1.jpg", "backdrop2.jpg", "poster2.jpg"])
    XCTAssertEqual(manager.status, .ready)

    broken = false
    details = []
    images = []
    time += TopShelfSnapshot.incompleteFreshness - 1
    await manager.refreshNow()
    XCTAssertEqual(details, [])
    time += 1
    await manager.refreshNow()
    XCTAssertEqual(details, [1, 2])
    XCTAssertEqual(images, ["backdrop1.jpg", "backdrop2.jpg"])
    let repaired = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertTrue(repaired.items.allSatisfy { $0.needsImageRetry == nil })
    XCTAssertEqual(
      repaired.items.dropFirst(2).map(\.imageRelativePath), published.items.dropFirst(2).map(\.imageRelativePath))
    XCTAssertEqual(notifications, 2)
  }

  func testDistinctListBackdropPrecedesPosterAndMixedRetryKeepsEachDeadline() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 825, defaults: fixture.defaults)
    var time = Date()
    var details: [Int] = []
    var images: [String] = []
    var recovered = false
    let listBackdrops = [1: "list.jpg", 2: "2.jpg", 4: "list4.jpg"]
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        (1...6).map { (id: Int) in
          MediaInfo(tmdb_id: id, source: "themoviedb", title: "电影\(id)", type: "电影",
            poster_path: "https://images.local/p\(id).jpg",
            backdrop_path: listBackdrops[id].map { "https://images.local/\($0)" })
        }
      },
      fetchDetail: { item in
        let id = item.tmdb_id!
        details.append(id)
        if id == 4 && !recovered { throw TestManagerError.imageFailed }
        return MediaInfo(tmdb_id: id, source: item.source, title: item.title, type: item.type,
          poster_path: item.poster_path,
          backdrop_path: id == 3 && !recovered ? nil : "https://images.local/\(id).jpg")
      },
      fetchImage: { url in
        let name = url.lastPathComponent
        images.append(name)
        if !recovered && ["1.jpg", "2.jpg"].contains(name) { throw TestManagerError.imageFailed }
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      }, storeToken: { _, _ in true }, notifyChange: {}, now: { time })

    await manager.refreshNow()
    XCTAssertEqual(images, ["1.jpg", "list.jpg", "2.jpg", "p2.jpg", "p3.jpg", "list4.jpg", "5.jpg", "6.jpg"])
    let initial = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(initial.items.map { $0.needsImageRetry == true }, [false, true, false, false, false, false])
    details = []
    images = []
    recovered = true
    time += TopShelfSnapshot.incompleteFreshness
    await manager.refreshNow()
    XCTAssertEqual(details, [2], "有可用列表横图的片和正常无横图的片不跟着重试")
    XCTAssertEqual(images, ["2.jpg"])
    time = initial.generatedAt.addingTimeInterval(TopShelfSnapshot.freshness - 1)
    await manager.refreshNow()
    XCTAssertEqual(details, [2])
    time += 1
    await manager.refreshNow()
    XCTAssertEqual(details, [2, 3], "其他卡片的补图不能推迟这张海报的六小时复查")
    XCTAssertEqual(images, ["2.jpg", "3.jpg"])
  }

  func testRepeatedBackdropFailuresKeepThePosterUntilRecovery() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 826, defaults: fixture.defaults)
    var time = Date()
    let firstCheck = time.addingTimeInterval(TopShelfSnapshot.freshness)
    let imageOutage = firstCheck..<firstCheck.addingTimeInterval(2 * TopShelfSnapshot.incompleteFreshness)
    var images: [String] = []
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store, fetchSources: { [] },
      fetchRecommendations: { _ in
        (1...6).map { self.media(id: $0, title: "卡片\($0)", poster: "https://images.local/p\($0).jpg") }
      },
      fetchDetail: { item in
        if item.tmdb_id == 1 && time < firstCheck { return item }
        return MediaInfo(tmdb_id: item.tmdb_id, source: item.source, title: item.title, type: item.type,
          backdrop_path: "https://images.local/b\(item.tmdb_id!).jpg")
      },
      fetchImage: { url in
        images.append(url.lastPathComponent)
        if imageOutage.contains(time) { throw TestManagerError.imageFailed }
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      }, storeToken: { _, _ in true }, notifyChange: { notifications += 1 }, now: { time })
    await manager.refreshNow()
    let original = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    let presentation = try XCTUnwrap(fixture.store.presentation(at: time))
    XCTAssertEqual(presentation.items.count, 6)
    XCTAssertEqual(images.first, "p1.jpg")
    XCTAssertEqual(original.items.first?.nextBackdropCheck, firstCheck)
    time += TopShelfSnapshot.freshness
    for _ in 0..<2 {
      images = []
      await manager.refreshNow()
      let retry = try XCTUnwrap(fixture.store.loadState()?.snapshot)
      XCTAssertEqual(retry.generatedAt, time)
      XCTAssertEqual(retry.items.first?.needsImageRetry, true)
      XCTAssertEqual(images, ["b1.jpg"], "只补横图，不重新下载已有的海报")
      XCTAssertEqual(fixture.store.presentation(at: time), presentation)
      XCTAssertEqual(notifications, 1)
      time += TopShelfSnapshot.incompleteFreshness
    }
    images = []
    await manager.refreshNow()
    let recovered = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(images, ["b1.jpg"])
    XCTAssertEqual(recovered.items.count, 6)
    XCTAssertNil(recovered.items.first?.needsImageRetry)
    XCTAssertNotEqual(recovered.items.first?.imageRelativePath, original.items.first?.imageRelativePath)
    XCTAssertEqual(notifications, 2)
  }

  func testRestoringMissingImagesAtSamePathsNotifiesOnce() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 827, defaults: fixture.defaults)
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store, fetchSources: { [] },
      fetchRecommendations: { _ in
        (1...6).map { self.media(id: $0, title: "卡片\($0)", poster: "https://images.local/\($0).jpg") }
      }, fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true }, notifyChange: { notifications += 1 })
    await manager.refreshNow()
    let original = try XCTUnwrap(fixture.store.presentation(at: Date()))
    XCTAssertEqual(original.items.count, 6)
    for missing in [1, 6] {
      for card in original.items.prefix(missing) {
        try FileManager.default.removeItem(at: card.imageURL)
      }
      XCTAssertEqual(fixture.store.presentation(at: Date())?.items.count ?? 0, 6 - missing)
      notifications = 0
      await manager.refreshNow()
      XCTAssertEqual(fixture.store.presentation(at: Date()), original)
      XCTAssertEqual(notifications, 1, "补回同名图片后也要通知系统重新读卡片")
      await manager.refreshNow()
      XCTAssertEqual(notifications, 1)
    }
  }

  func testRepairDuringRecommendationRequestNotifiesAfterPublication() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 828, defaults: fixture.defaults)
    let movies = (1...6).map { self.media(id: $0, title: "卡片\($0)", poster: "https://images.local/\($0).jpg") }
    let gate = AsyncRecommendationGate()
    let start = Date()
    var time = start
    var notifications: [Date?] = []
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store, fetchSources: { [] },
      fetchRecommendations: { _ in time == start ? movies : await gate.wait() },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true },
      notifyChange: { notifications.append(try? fixture.store.loadState()?.snapshot?.generatedAt) },
      now: { time })
    await manager.refreshNow()
    let original = try XCTUnwrap(fixture.store.presentation(at: time))
    let image = try XCTUnwrap(original.items.first?.imageURL)
    time += TopShelfSnapshot.freshness
    let refresh = Task { await manager.refreshNow() }
    await gate.waitUntilStarted()
    try FileManager.default.removeItem(at: image)
    XCTAssertEqual(fixture.store.presentation(at: time)?.items.count, 5)
    XCTAssertEqual(notifications, [start])
    await gate.release(movies)
    await refresh.value
    XCTAssertEqual(fixture.store.presentation(at: time), original)
    XCTAssertEqual(notifications, [start, time], "补回同名图片后，系统应读到新发布的快照")
  }

  func testShelfIsLeftAloneForSixHoursAndUnchangedListDoesNotReloadSystem() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 823, defaults: fixture.defaults)
    var time = Date()
    var first = 1
    var lists = 0
    var details: [Int] = []
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        lists += 1
        return (first..<(first + 6)).map {
          self.media(id: $0, title: "卡片\($0)", poster: "https://images.local/\($0).jpg")
        }
      },
      fetchDetail: { item in
        details.append(item.tmdb_id!)
        return MediaInfo(
          tmdb_id: item.tmdb_id, source: item.source, title: item.title, type: item.type,
          backdrop_path: "https://images.local/backdrop-\(item.tmdb_id!).jpg")
      },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true }, notifyChange: { notifications += 1 }, now: { time })
    await manager.refreshNow()
    let published = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(details, Array(1...6))

    time += TopShelfSnapshot.freshness - 1
    await manager.refreshNow()
    XCTAssertEqual(lists, 1, "6 小时内不重新取")
    XCTAssertEqual(manager.status, .ready)

    time += 1
    await manager.refreshNow()
    XCTAssertEqual(lists, 2)
    XCTAssertEqual(details, Array(1...6), "还在榜的片沿用旧图")
    XCTAssertEqual(notifications, 1, "内容没变不让系统重读")
    let renewed = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(renewed.items, published.items)
    XCTAssertEqual(renewed.generatedAt, time)

    first = 3
    time += TopShelfSnapshot.freshness
    await manager.refreshNow()
    XCTAssertEqual(details, Array(1...8), "只为新上榜的两部取图")
    XCTAssertEqual(notifications, 2)
  }

  func testSessionChangeDuringImagePreparationCannotPublish() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 822, defaults: fixture.defaults)
    let gate = AsyncRecommendationGate()
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 1, title: "第一会话", poster: "https://images.local/p.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in
        _ = await gate.wait()
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      }, notifyChange: {}
    )
    let sync = Task { await manager.refreshNow() }
    await gate.waitUntilStarted()
    service.fixtureManager.logout()
    await gate.release([])
    await sync.value
    XCTAssertNil(try fixture.store.loadState()?.snapshot)
  }

  func testFixtureRestoresPersistentSessionAfterIsolatedLogout() throws {
    let previous = APIServicePersistenceSnapshot.capture()
    defer { previous.restore() }
    let savedServerURL = "https://user-server.local/mp"
    let savedMarker = Data(#"{"revision":23,"storage":"tombstone"}"#.utf8)
    UserDefaults.standard.set(savedServerURL, forKey: "serverURL")
    UserDefaults.standard.set(savedMarker, forKey: "sessionMarker.v2")

    let fixture = try ManagerFixture()
    let service = makeService(userID: 822, defaults: fixture.defaults)
    service.fixtureManager.logout()
    fixture.cleanup()

    XCTAssertEqual(UserDefaults.standard.string(forKey: "serverURL"), savedServerURL)
    XCTAssertEqual(UserDefaults.standard.data(forKey: "sessionMarker.v2"), savedMarker)
  }

  func testResourceRejectionAfterOnePreparedCardKeepsExistingBatch() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 801, defaults: fixture.defaults)
    var time = Date()
    var firstID = 1
    var downloads = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] }, fetchRecommendations: { _ in
        [firstID, firstID + 1].map {
          self.media(id: $0, title: "第\($0)部", poster: "https://images.local/\($0).jpg")
        }
      }, fetchDetail: { $0 },
      fetchImage: { _ in
        downloads += 1
        if downloads == 4 { throw TopShelfImageError.authenticationRejected(401) }
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      }, notifyChange: {}, now: { time })
    await manager.refreshNow()
    let published = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(published.items.count, 2)
    firstID = 3
    time += TopShelfSnapshot.freshness
    await manager.refreshNow()
    XCTAssertEqual(downloads, 4)
    XCTAssertEqual(manager.status, .failed("顶层推荐更新失败"))
    XCTAssertEqual(try fixture.store.loadState()?.snapshot, published)
  }

  /// 单条 403 不能证明账号已撤权，但本批不完整，保留上次发布的整批。
  func testForbiddenDetailAfterOnePreparedCardKeepsExistingBatch() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 801, defaults: fixture.defaults)
    var time = Date()
    var firstID = 1
    var details = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] }, fetchRecommendations: { _ in
        [firstID, firstID + 1].map {
          self.media(id: $0, title: "第\($0)部", poster: "https://images.local/\($0).jpg")
        }
      },
      fetchDetail: { media in
        details += 1
        if details == 4 { throw APIError.confirmedForbidden(statusCode: 403, message: "用户权限不足") }
        return media
      },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      notifyChange: {}, now: { time })
    await manager.refreshNow()
    let published = try XCTUnwrap(fixture.store.loadState()?.snapshot)
    XCTAssertEqual(published.items.count, 2)
    firstID = 3
    time += TopShelfSnapshot.freshness
    await manager.refreshNow()
    XCTAssertEqual(details, 4)
    XCTAssertEqual(manager.status, .failed("顶层推荐更新失败"))
    XCTAssertEqual(try fixture.store.loadState()?.snapshot, published)
  }

  func testPartialImageFailurePublishesOnlyDisplayableItems() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 801, defaults: fixture.defaults)
    let first = media(id: 1, title: "第一部", poster: "https://images.local/1.jpg")
    let second = media(id: 2, title: "第二部", poster: "https://images.local/2.jpg")
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager,
      store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in [first, second] },
      fetchDetail: { $0 },
      fetchImage: { url in
        if url.absoluteString.contains("/2.jpg") { throw TestManagerError.imageFailed }
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: { notifications += 1 }
    )

    await manager.refreshNow()

    let state = try XCTUnwrap(try fixture.store.loadState())
    XCTAssertEqual(state.activeSessionID, service.session.imageNamespace)
    XCTAssertEqual(state.snapshot?.items.map(\.title), ["第一部"])
    XCTAssertEqual(notifications, 1)
    XCTAssertEqual(manager.status, .ready)
  }

  func testSessionChangeWhileFetchIsPendingDoesNotPublishOldOwner() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 802, defaults: fixture.defaults)
    let gate = AsyncRecommendationGate()
    let manager = TopShelfManager(
      manager: service.fixtureManager,
      store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in await gate.wait() },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )

    let task = Task { await manager.refreshNow() }
    await gate.waitUntilStarted()
    let replacement = token(userID: 803, token: "token-b")
    service.replaceSessionForTesting(
      baseURL: "https://manager-b.local",
      token: replacement.access_token,
      currentUser: replacement
    )
    await gate.release([media(id: 3, title: "旧账号", poster: "https://images.local/3.jpg")])
    await task.value

    XCTAssertNil(try fixture.store.loadState()?.snapshot)
  }

  func testAllImageFailuresKeepSameOwnerSameShelfPreviousSnapshot() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 804, defaults: fixture.defaults)
    let selection = TopShelfSelection(
      shelfID: "recommend/tmdb_trending",
      title: "流行趋势"
    )
    let oldItem = TopShelfSnapshotItem(
      identifier: "old",
      title: "旧快照",
      imageRelativePath: "images/old.jpg",
      displayURL: try TopShelfDeepLink.url(
        for: TopShelfRoutePayload(
          entryOrigin: .recommend,
          source: "themoviedb",
          mediaID: "9",
          mediaIDPrefix: nil,
          tmdbID: 9,
          doubanID: nil,
          bangumiID: nil,
          anilistID: nil,
          imdbID: nil,
          tvdbID: nil,
          title: "旧快照",
          type: "电影",
          year: nil,
          season: nil,
          posterPath: nil,
          collectionID: nil
        ))
    )
    let oldSnapshot = TopShelfSnapshot(
      sessionID: service.session.imageNamespace,
      selection: selection,
      generatedAt: Date(),
      items: [oldItem]
    )
    try fixture.store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: service.session.imageNamespace,
        selection: selection,
        snapshot: oldSnapshot
      ))

    let manager = TopShelfManager(
      manager: service.fixtureManager,
      store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 10, title: "新快照", poster: "https://images.local/10.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in throw TestManagerError.imageFailed },
      notifyChange: {}
    )

    await manager.refreshNow()

    XCTAssertEqual(try fixture.store.loadState()?.snapshot, oldSnapshot)
    guard case .failed = manager.status else {
      return XCTFail("所有图片失败应发布失败状态")
    }
  }

  func testMissingIdentityAndPosterAreFilteredBeforeSnapshotPublication() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 805, defaults: fixture.defaults)
    let missingIdentity = MediaInfo(
      title: "没有身份",
      type: "电影",
      poster_path: "https://images.local/no-id.jpg"
    )
    let missingPoster = media(id: 12, title: "没有海报", poster: nil)
    let valid = media(id: 13, title: "可展示", poster: "https://images.local/13.jpg")
    let manager = TopShelfManager(
      manager: service.fixtureManager,
      store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in [missingIdentity, missingPoster, valid] },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )

    await manager.refreshNow()

    XCTAssertEqual(try fixture.store.loadState()?.snapshot?.items.map(\.title), ["可展示"])
  }

  func testExplicitDisablePersistsAcrossManagerRecreationAndRefresh() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 806, defaults: fixture.defaults)
    let manager = makeIdleManager(service: service, fixture: fixture)

    manager.select(nil, from: service)

    let restored = makeIdleManager(service: service, fixture: fixture)
    XCTAssertNil(restored.selection)
    XCTAssertEqual(restored.status, .disabled)

    await restored.refreshNow()
    XCTAssertNil(restored.selection)
    XCTAssertTrue(service.accountData.bool(for: .topShelfDisabled, default: false))
  }

  func testDisablingEveryInAppShelfDoesNotDisableOrChangeTopShelf() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let selected = TopShelfSelection(shelfID: "recommend/tmdb_movies", title: "TMDB热门电影")
    let service = makeService(userID: 807, defaults: fixture.defaults)
    service.accountData.save(selected, for: .topShelfSelection)
    let disabled = Dictionary(uniqueKeysWithValues: RecommendViewModel.allShelves.map { ($0.id, false) })
    service.accountData.save(disabled, for: .recommendVisibility)
    var requested: [String] = []
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { path in
        requested.append(path)
        return []
      },
      notifyChange: {}
    )
    await manager.refreshNow()
    XCTAssertEqual(requested, [selected.requestPath])
    XCTAssertEqual(manager.selection, selected)
    XCTAssertEqual(service.accountData.decoded(TopShelfSelection.self, for: .topShelfSelection), selected)
  }

  func testCatalogRefreshCannotRenameSelectionWhileRenewedSessionIsPending() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 807, defaults: fixture.defaults)
    let old = TopShelfSelection(shelfID: "plugin/latest", title: "原名称")
    let updated = TopShelfSelection(shelfID: old.shelfID, title: "新名称")
    service.accountData.save(old, for: .topShelfSelection)
    let session = service.fixtureManager
    var requests = 0
    let manager = TopShelfManager(
      manager: session, store: fixture.store,
      fetchSources: {
        requests += 1
        if requests == 1 {
          session.replaceSession(
            baseURL: service.baseURL, token: "renewed", currentUser: service.currentUser,
            username: nil, password: nil, persist: false, source: .renewal)
        }
        return [RecommendSourceDescriptor(name: updated.title, api_path: updated.shelfID, type: "榜单")]
      },
      fetchRecommendations: { _ in [] }, notifyChange: {}
    )

    await manager.refreshNow()
    XCTAssertTrue(service.session.ownership.pending)
    XCTAssertEqual(manager.selection, old)
    XCTAssertEqual(service.accountData.decoded(TopShelfSelection.self, for: .topShelfSelection), old)

    session.replaceSession(
      baseURL: service.baseURL, token: service.token, currentUser: service.currentUser,
      username: nil, password: nil, persist: false, source: .probe,
      check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    await manager.refreshNow()
    XCTAssertEqual(requests, 2)
    XCTAssertEqual(manager.selection, updated)
    XCTAssertEqual(service.accountData.decoded(TopShelfSelection.self, for: .topShelfSelection), updated)
  }

  func testStartPreservesSameSessionSameShelfSnapshotBeforeRefresh() throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 808, defaults: fixture.defaults)
    let selection = TopShelfSelection(
      shelfID: TopShelfSelectionPolicy.defaultShelfID,
      title: "流行趋势"
    )
    let snapshot = TopShelfSnapshot(
      sessionID: service.session.imageNamespace,
      selection: selection,
      generatedAt: Date(),
      items: [
        TopShelfSnapshotItem(
          identifier: "themoviedb:808",
          title: "已有快照",
          imageRelativePath: "images/existing.jpg",
          displayURL: try TopShelfDeepLink.url(
            for: TopShelfRoutePayload(
              entryOrigin: .recommend,
              source: "themoviedb",
              mediaID: "808",
              mediaIDPrefix: nil,
              tmdbID: 808,
              doubanID: nil,
              bangumiID: nil,
              anilistID: nil,
              imdbID: nil,
              tvdbID: nil,
              title: "已有快照",
              type: "电影",
              year: nil,
              season: nil,
              posterPath: nil,
              collectionID: nil
            )
          )
        )
      ],
      refreshConfiguration: TopShelfRefreshConfiguration(
        sessionID: service.session.imageNamespace, accountKey: service.session.account?.shelfKey,
        baseURL: service.baseURL, useImageCache: false, bangumiProxyEnabled: false, bangumiImageDomain: nil)
    )
    try fixture.store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: service.session.imageNamespace,
        selection: selection,
        snapshot: snapshot
      )
    )
    let manager = makeIdleManager(service: service, fixture: fixture)

    manager.start(refreshImmediately: false)

    XCTAssertEqual(try fixture.store.loadState()?.snapshot, snapshot)
  }

  func testLateFailureCannotRestoreSnapshotAfterSelectionIsDisabled() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 809, defaults: fixture.defaults)
    let gate = AsyncRecommendationGate()
    let manager = TopShelfManager(
      manager: service.fixtureManager,
      store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        _ = await gate.wait()
        throw TestManagerError.imageFailed
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )
    // Seed a valid prior snapshot without coupling the regression to image decoding.
    let selection = try XCTUnwrap(manager.selection)
    let previous = TopShelfSnapshot(
      sessionID: service.session.imageNamespace,
      selection: selection,
      generatedAt: Date(),
      items: []
    )
    try fixture.store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: service.session.imageNamespace,
        selection: selection,
        snapshot: previous
      )
    )

    let task = Task { await manager.refreshNow() }
    await gate.waitUntilStarted()
    manager.select(nil, from: service)
    await gate.release([])
    await task.value

    let state = try XCTUnwrap(try fixture.store.loadState())
    XCTAssertNil(state.activeSessionID)
    XCTAssertNil(state.snapshot)
    XCTAssertEqual(manager.status, .disabled)
  }

  func testStrongInvalidationWriteFailureNotifiesAndKeepsFailureStatus() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 810, defaults: fixture.defaults)
    let selection = TopShelfSelection(
      shelfID: TopShelfSelectionPolicy.defaultShelfID,
      title: "流行趋势"
    )
    try fixture.store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: service.session.imageNamespace,
        selection: selection,
        snapshot: nil
      )
    )
    let failingStore = TopShelfSharedStore(
      containerURL: fixture.containerURL,
      writeData: { _, _ in throw TestManagerError.imageFailed }
    )
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager,
      store: failingStore,
      fetchSources: { [] },
      fetchRecommendations: { _ in [] },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: { notifications += 1 }
    )
    manager.start(refreshImmediately: false)

    manager.select(nil, from: service)
    await Task.yield()

    XCTAssertNil(try fixture.store.loadState())
    XCTAssertEqual(notifications, 1)
    XCTAssertEqual(manager.status, .failed("无法清除旧的顶层推荐"))

    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    await Task.yield()
    await Task.yield()

    XCTAssertEqual(notifications, 2, "配置重新加载后应重试强失效并再次通知系统")
    XCTAssertEqual(manager.status, .failed("无法清除旧的顶层推荐"))
  }

  func testLegacyTitleKeyConfigSelectsTrendingOnFirstManagerInitialization() throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 811, defaults: fixture.defaults)
    service.accountData.save(["流行趋势": true, "TMDB热门电影": false], for: .recommendVisibility)
    let manager = makeIdleManager(service: service, fixture: fixture)

    XCTAssertEqual(manager.selection?.shelfID, TopShelfSelectionPolicy.defaultShelfID)
  }

  func testWaitsForImageConfigurationAndThenPublishesAfterSettingsArrive() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 812, defaults: fixture.defaults)
    service.settingsForTesting = nil
    var requests = 0
    let published = expectation(description: "配置就绪后发布")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        requests += 1
        return [self.media(id: 12, title: "配置后同步", poster: "https://images.local/12.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { url in
        XCTAssertEqual(url.host, "manager-812.local")
        XCTAssertEqual(url.path, "/api/v1/system/cache/image")
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {
        if (try? fixture.store.loadState()?.snapshot) != nil { published.fulfill() }
      }
    )
    manager.start(refreshImmediately: false)
    await manager.refreshNow()
    XCTAssertEqual(requests, 0)
    XCTAssertEqual(manager.status, .waitingForConfiguration)
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self, from: Data("{\"GLOBAL_IMAGE_CACHE\":true}".utf8)
    )
    await fulfillment(of: [published], timeout: 3)
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(manager.status, .ready)
  }

  func testAuthoritativeSourceRemovalPreservesSelectionWithoutOpeningSettings() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let selection = TopShelfSelection(shelfID: "plugin/removed", title: "旧榜单")
    let service = makeService(userID: 813, defaults: fixture.defaults)
    service.accountData.save(selection, for: .topShelfSelection)
    var requestedPaths: [String] = []
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { path in
        requestedPaths.append(path)
        return [self.media(id: 13, title: "新榜单", poster: "https://images.local/13.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )
    XCTAssertEqual(manager.selection, selection)
    await manager.refreshNow()
    XCTAssertEqual(requestedPaths, [selection.shelfID])
    XCTAssertEqual(manager.selection, selection)
    XCTAssertEqual(try fixture.store.loadState()?.snapshot?.selection, manager.selection)
    XCTAssertEqual(manager.status, .ready)
  }

  func testSourceFailurePreservesDynamicSelectionAndCanRecoverAfterImageFailure() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let selection = TopShelfSelection(shelfID: "plugin/custom", title: "自选")
    let service = makeService(userID: 814, defaults: fixture.defaults)
    service.accountData.save(selection, for: .topShelfSelection)
    var failsImage = true
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { throw TestManagerError.imageFailed },
      fetchRecommendations: { path in
        XCTAssertEqual(path, selection.shelfID)
        return [self.media(id: 14, title: "仍可使用", poster: "https://images.local/14.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in
        if failsImage { throw TestManagerError.imageFailed }
        return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )
    await manager.refreshNow()
    XCTAssertEqual(manager.selection, selection)
    failsImage = false
    await manager.refreshNow()
    XCTAssertEqual(manager.status, .ready)
  }

  func testDirectNavigationDefersSynchronizationUntilReleased() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 815, defaults: fixture.defaults)
    var requests = 0
    let published = expectation(description: "直达完成后恢复同步")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        requests += 1
        return [self.media(id: 15, title: "延后同步", poster: "https://images.local/15.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {
        if (try? fixture.store.loadState()?.snapshot) != nil { published.fulfill() }
      }
    )
    manager.setSynchronizationDeferred(true)
    manager.start()
    await manager.refreshNow()
    XCTAssertEqual(requests, 0)
    manager.setSynchronizationDeferred(false)
    await fulfillment(of: [published], timeout: 3)
    XCTAssertEqual(requests, 1)
  }

  func testDisabledTopShelfStillLoadsCatalogWithoutFetchingPosters() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 816, defaults: fixture.defaults)
    service.accountData.setBool(true, for: .topShelfDisabled)
    let source = RecommendSourceDescriptor(name: "新来源", api_path: "plugin/new", type: "榜单")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [source] },
      fetchRecommendations: { _ in
        XCTFail("关闭时不能请求海报列表")
        return []
      },
      fetchDetail: { $0 },
      fetchImage: { _ in throw TestManagerError.imageFailed },
      notifyChange: {}
    )
    await manager.refreshNow()
    XCTAssertTrue(manager.shelves.contains(where: { $0.id == source.api_path }))
    XCTAssertNil(manager.selection)
    XCTAssertEqual(manager.status, .disabled)
  }

  func testFirstSettingsPublicationEnablesExtensionRefreshAndLogoutDoesNotResaveOldToken()
    async throws
  {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 820, defaults: fixture.defaults)
    service.settingsForTesting = nil
    var storedTokens: [String] = []
    let prepared = expectation(description: "首次配置加载后发布")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [self.media(id: 20, title: "已准备", poster: "http://images.local/20.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      storeToken: { token, _ in
        storedTokens.append(token)
        return true
      },
      notifyChange: { if (try? fixture.store.loadState()?.snapshot) != nil { prepared.fulfill() } })
    manager.start(refreshImmediately: false)
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self, from: Data(#"{"GLOBAL_IMAGE_CACHE":true}"#.utf8))
    await fulfillment(of: [prepared], timeout: 2)
    let configuration = try XCTUnwrap(fixture.store.loadState()?.refreshConfiguration)
    XCTAssertEqual(configuration.sessionID, service.session.imageNamespace)
    XCTAssertTrue(configuration.useImageCache)
    storedTokens.removeAll()
    service.fixtureManager.logout()
    XCTAssertTrue(storedTokens.isEmpty, "session 的 willSet 通知不能把旧 token 再保存回来")
    XCTAssertNil(try fixture.store.loadState()?.refreshConfiguration)
  }

  func testServerSwitchDoesNotPublishNewTokenWithPreviousServerSettings() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 821, defaults: fixture.defaults)
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self,
      from: Data(
        #"{"GLOBAL_IMAGE_CACHE":true,"BANGUMI_IMAGE_DOMAIN":"https://old-images.local"}"#.utf8))
    var storedTokens: [String] = []
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] }, fetchRecommendations: { _ in [] },
      storeToken: { token, _ in
        storedTokens.append(token)
        return true
      }, notifyChange: {})
    manager.start(refreshImmediately: false)
    await manager.refreshNow()
    XCTAssertNotNil(try fixture.store.loadState()?.refreshConfiguration)
    storedTokens.removeAll()
    let replacement = token(userID: 822, token: "new-token")
    service.replaceSessionForTesting(
      baseURL: "https://new-server.local", token: replacement.access_token, currentUser: replacement
    )
    await manager.refreshNow()
    XCTAssertNil(service.settings)
    XCTAssertTrue(storedTokens.isEmpty)
    XCTAssertNil(try fixture.store.loadState()?.refreshConfiguration)
  }

  func testChangingSourceKeepsOldBatchUntilNewBatchIsReadyAndDisableClearsImmediately() async throws
  {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 840, defaults: fixture.defaults)
    let next = TopShelfSelection(shelfID: "recommend/custom", title: "新来源")
    var failNext = true
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { path in
        if path == next.shelfID && failNext { throw TestManagerError.imageFailed }
        return [
          self.media(
            id: path == next.shelfID ? 2 : 1, title: path, poster: "http://image.local/a.jpg")
        ]
      }, fetchDetail: { $0 },
      fetchImage: { _ in try TopShelfImageLoader.originalImage(from: TopShelfTestArtwork.data) },
      storeToken: { _, _ in true }, notifyChange: {})
    await manager.refreshNow()
    let old = try XCTUnwrap(fixture.store.presentation(at: Date()))
    manager.select(next, from: service)
    XCTAssertEqual(try fixture.store.loadState()?.selection, next)
    XCTAssertEqual(fixture.store.presentation(at: Date()), old)
    await manager.refreshNow()
    XCTAssertEqual(fixture.store.presentation(at: Date()), old)
    failNext = false
    await manager.refreshNow()
    XCTAssertEqual(fixture.store.presentation(at: Date())?.title, next.title)
    XCTAssertEqual(fixture.store.presentation(at: Date())?.items.count, 1, "新来源不需要凑齐六张")
    manager.select(nil, from: service)
    XCTAssertNil(fixture.store.presentation(at: Date()))
  }

  func testIdenticalSettingsDoNotCancelPreparationOrReloadReadyBatchAndMissingImageRetries()
    async throws
  {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 841, defaults: fixture.defaults)
    let gate = AsyncRecommendationGate()
    let ready = expectation(description: "首批准备完成")
    let duplicate = expectation(description: "无变化不能再请求")
    duplicate.isInverted = true
    var requests = 0
    var expectRepair = false
    let item = media(id: 1, title: "准备完成", poster: "http://image.local/a.jpg")
    let second = media(id: 2, title: "另一张", poster: "http://image.local/b.jpg")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        requests += 1
        if requests == 1 { return await gate.wait() }
        if !expectRepair { duplicate.fulfill() }
        return [item, second]
      }, fetchDetail: { $0 },
      fetchImage: { _ in try TopShelfImageLoader.originalImage(from: TopShelfTestArtwork.data) },
      storeToken: { _, _ in true },
      notifyChange: {
        guard (try? fixture.store.loadState()?.snapshot) != nil else { return }
        if !expectRepair { ready.fulfill() }
      })
    manager.start()
    await gate.waitUntilStarted()
    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    await gate.release([item, second])
    await fulfillment(of: [ready], timeout: 3)
    let previous = try fixture.store.loadState()
    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    manager.setSynchronizationDeferred(true)
    manager.setSynchronizationDeferred(false)
    await fulfillment(of: [duplicate], timeout: 0.15)
    XCTAssertEqual(try fixture.store.loadState(), previous)
    expectRepair = true
    let entry = try XCTUnwrap(previous?.snapshot?.items.first)
    let repaired = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        MainActor.assumeIsolated {
          guard let state = try? fixture.store.loadState(), let snapshot = state.snapshot else { return false }
          return fixture.store.hasPreparedResources(for: snapshot)
        }
      }, object: nil)
    try FileManager.default.removeItem(at: XCTUnwrap(fixture.store.imageURL(relativePath: entry.imageRelativePath)))
    XCTAssertNotNil(fixture.store.presentation(at: Date()), "仍有可展示卡片也必须补上缺失的图片")
    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    await fulfillment(of: [repaired], timeout: 3)
    XCTAssertEqual(requests, 2)
    XCTAssertEqual(fixture.store.presentation(at: Date())?.items.count, 2)
  }

  func testFailedNewImageConfigurationRetriesAfterManagerRecreation() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 842, defaults: fixture.defaults)
    var fail = false
    func makeManager() -> TopShelfManager {
      TopShelfManager(
        manager: service.fixtureManager, store: fixture.store,
        fetchSources: { [] },
        fetchRecommendations: { _ in
          if fail { throw TestManagerError.imageFailed }
          return [self.media(id: 1, title: "配置", poster: "http://image.local/a.jpg")]
        }, fetchDetail: { $0 },
        fetchImage: { _ in try TopShelfImageLoader.originalImage(from: TopShelfTestArtwork.data) },
        storeToken: { _, _ in true }, notifyChange: {})
    }
    var manager: TopShelfManager? = makeManager()
    await manager?.refreshNow()
    fail = true
    let settings = try JSONDecoder().decode(
      GlobalSettings.self, from: Data(#"{"GLOBAL_IMAGE_CACHE":true}"#.utf8))
    service.settingsForTesting = settings
    await manager?.refreshNow()
    XCTAssertEqual(try fixture.store.loadState()?.refreshConfiguration?.useImageCache, true)
    XCTAssertEqual(
      try fixture.store.loadState()?.snapshot?.refreshConfiguration?.useImageCache, false)
    manager = nil
    fail = false
    manager = makeManager()
    manager?.start(refreshImmediately: false)
    service.settingsForTesting = settings
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        (try? fixture.store.loadState()?.snapshot?.refreshConfiguration?.useImageCache) == true
      }, object: nil)
    await fulfillment(of: [ready], timeout: 3)
  }

  func testLegacyBackendDisablesTopShelfAndSkipsRefresh() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 860, defaults: fixture.defaults)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        XCTFail("v2 后端不应请求主屏推荐")
        return []
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )

    manager.start(refreshImmediately: false)
    XCTAssertFalse(manager.isAvailableForCurrentBackend)
    await manager.refreshNow()

    XCTAssertEqual(manager.status, .unavailable)
    XCTAssertNil(try fixture.store.loadState()?.snapshot)
  }

  func testBackendVersionSwitchUpdatesAvailabilityImmediately() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 861, defaults: fixture.defaults)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        XCTFail("本次只验证可用性切换，不应请求主屏推荐")
        return []
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )

    manager.start(refreshImmediately: false)
    XCTAssertFalse(manager.isAvailableForCurrentBackend)

    // APIService 的版本变化流必须先更新入口状态，不能等其他设置变更后才重算。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    XCTAssertTrue(manager.isAvailableForCurrentBackend)

    // 反向切换同样要立即生效，并清掉旧货架的可用状态。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    XCTAssertFalse(manager.isAvailableForCurrentBackend)
    XCTAssertEqual(manager.status, .unavailable)
  }

  func testDowngradeWithdrawsPublishedShelfOnlyOnceAcrossVersionAndSettingsChanges() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.respond("/widget/context", status: 404)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.1.9"}"#)
    await stub.respond("/system/global/user", json: "{}")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    let keychain = TestKeychain()
    keychain.canWrite = true
    let session = SessionManager(
      store: SessionStore(defaults: fixture.defaults, keychain: keychain), sessionConfiguration: configuration)
    _ = try await session.login(username: "test-user", password: "password", serverURL: "https://session-refresh-tests.local")

    var notifications = 0
    let manager = TopShelfManager(
      manager: session, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in [self.media(id: 1, title: "已发布", poster: "https://images.local/1.jpg")] },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true }, notifyChange: { notifications += 1 })
    manager.start(refreshImmediately: false)
    await manager.refreshNow()
    XCTAssertNotNil(try fixture.store.loadState()?.snapshot)
    let before = notifications

    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v2.15.6"}"#)
    _ = try await session.current.fetchSettings()
    XCTAssertFalse(manager.isAvailableForCurrentBackend)
    XCTAssertEqual(manager.status, .unavailable)
    XCTAssertEqual(try fixture.store.loadState(), .disabled(selection: manager.selection))
    XCTAssertEqual(notifications, before + 1)

    _ = try await session.current.fetchSettings()
    XCTAssertEqual(notifications, before + 1, "仍是 v2 时不重复撤下同一批内容")
  }

  func testLegacyShelfRetriesFailedWithdrawalOnSettingsRefresh() throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 862, defaults: fixture.defaults)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let blocked = fixture.containerURL.appendingPathComponent("blocked")
    try Data().write(to: blocked)
    let store = TopShelfSharedStore(containerURL: fixture.containerURL, persistentDefaults: fixture.defaults) { data, url in
      if FileManager.default.fileExists(atPath: blocked.path) { throw TestManagerError.imageFailed }
      try data.write(to: url, options: .atomic)
    }
    var notifications = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: store,
      notifyChange: { notifications += 1 })
    manager.start(refreshImmediately: false)
    XCTAssertEqual(manager.status, .failed("无法清除旧的顶层推荐"))
    XCTAssertNil(try fixture.store.loadState())
    XCTAssertEqual(notifications, 1)

    try FileManager.default.removeItem(at: blocked)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    XCTAssertEqual(manager.status, .unavailable)
    XCTAssertEqual(try fixture.store.loadState(), .disabled(selection: manager.selection))
    XCTAssertEqual(notifications, 2)
  }

  func testSessionSwitchIgnoresPreviousBackendSettings() async throws {
    let fixture = try ManagerFixture()
    defer { fixture.cleanup() }
    let service = makeService(userID: 863, defaults: fixture.defaults)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in [] },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )

    manager.start(refreshImmediately: false)
    XCTAssertFalse(manager.isAvailableForCurrentBackend)

    // 切服时 session 先发布、settings 随后才清空；旧会话的 v2 版本不能继续
    // 把新会话的货架判成不可用，等新设置到达后再收紧。
    let nextUser = token(userID: 863, token: "token-next")
    service.replaceSessionForTesting(
      baseURL: "https://manager-863-next.local", token: nextUser.access_token,
      currentUser: nextUser)
    XCTAssertTrue(manager.isAvailableForCurrentBackend)
  }

  private func makeService(userID: Int, defaults: UserDefaults) -> APIService {
    let service = APIService.testingInstance(defaults: defaults)
    let user = token(userID: userID, token: "token-\(userID)")
    service.replaceSessionForTesting(
      baseURL: "https://manager-\(userID).local",
      token: user.access_token,
      currentUser: user
    )
    service.settingsForTesting = try! JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    return service
  }

  private func makeIdleManager(
    service: APIService,
    fixture: ManagerFixture
  ) -> TopShelfManager {
    TopShelfManager(
      manager: service.fixtureManager,
      store: fixture.store,
      fetchSources: { [] },
      fetchRecommendations: { _ in [] },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {}
    )
  }

  private func token(userID: Int, token: String) -> Token {
    Token(
      access_token: token,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: userID,
      user_name: "user-\(userID)",
      avatar: nil
    )
  }

  private func media(id: Int, title: String, poster: String?) -> MediaInfo {
    MediaInfo(
      tmdb_id: id,
      source: "themoviedb",
      title: title,
      type: "电影",
      poster_path: poster
    )
  }
}

private enum TestManagerError: Error {
  case imageFailed
}

private actor AsyncRecommendationGate {
  private var started = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var resultWaiter: CheckedContinuation<[MediaInfo], Never>?
  private var bufferedResult: [MediaInfo]?

  func wait() async -> [MediaInfo] {
    started = true
    startWaiters.forEach { $0.resume() }
    startWaiters.removeAll()
    if let bufferedResult { return bufferedResult }
    return await withCheckedContinuation { resultWaiter = $0 }
  }

  func waitUntilStarted() async {
    if started { return }
    await withCheckedContinuation { startWaiters.append($0) }
  }

  func release(_ result: [MediaInfo]) {
    if let resultWaiter {
      self.resultWaiter = nil
      resultWaiter.resume(returning: result)
    } else {
      bufferedResult = result
    }
  }
}

@MainActor
private struct ManagerFixture {
  let containerURL: URL
  let store: TopShelfSharedStore
  let defaults: UserDefaults
  private let persistence: APIServicePersistenceSnapshot
  private let suiteName: String

  init() throws {
    persistence = APIServicePersistenceSnapshot.capture()
    containerURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("TopShelfManagerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
    store = TopShelfSharedStore(containerURL: containerURL)
    suiteName = "TopShelfManagerTests-\(UUID().uuidString)"
    defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: containerURL)
    defaults.removePersistentDomain(forName: suiteName)
    persistence.restore()
  }
}
