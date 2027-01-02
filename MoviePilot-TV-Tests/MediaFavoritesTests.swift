import Combine
import os
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaFavoritesTests: XCTestCase {
  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(FavoritesURLProtocol.self))
    FavoritesURLProtocol.backend.reset()
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(FavoritesURLProtocol.self)
    FavoritesURLProtocol.backend.reset()
    super.tearDown()
  }

  private var backend: FavoritesBackend { FavoritesURLProtocol.backend }

  private func makeService(
    admin: Bool = false, version: String? = "v3.4.0", edition: String? = nil, playback: Bool? = nil,
    defaults: UserDefaults? = nil, userID: Int = 31, subscribe: Bool = true
  ) -> APIService {
    let service = defaults.map { APIService.testingInstance(defaults: $0) } ?? APIService.isolatedTestingInstance()
    if let playback {
      service.makePlaybackCoordinatorForTesting = {
        PlaybackCoordinator(apiService: $0, isEnabledInSettings: { playback }, lookupRoundBudget: .zero)
      }
    }
    service.baseURLForTesting = "https://favorites-tests.local"
    service.tokenForTesting = "favorites-token"
    service.currentUserForTesting = Token(
      access_token: "favorites-token", token_type: "bearer", super_user: FlexibleBool(admin),
      permissions: ["discovery": true, "subscribe": subscribe], user_id: userID, user_name: "favorites", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version, APP_EDITION: edition)
    // 只有传入独立存储的用例会跨实例验证这台 TV 的选择。
    if defaults == nil, service.accountData.mediaServerSelection != .all {
      _ = service.accountData.setMediaServerSelection(.all)
    }
    for id in [AccountPreferenceID.mediaLibraryVisibility, .mediaLibraryOrder] {
      service.accountData.setData(nil, for: id)
    }
    return service
  }

  private func local(_ id: String) -> FavoriteTarget {
    FavoriteTarget(server: PlaybackServer.localName, itemID: id)!
  }

  private func episodeChild(_ series: FavoriteTarget, season: Int = 2) -> FavoriteChild {
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 203, episodeNumber: 3)], season: season)
    return FavoriteChild(series: series, season: season, episode: .init(seriesID: 10, id: 203, listing: list))
  }

  private func makeModel(_ service: APIService) async throws -> MediaFavoritesViewModel {
    _ = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    return MediaFavoritesViewModel(apiService: service)
  }

  private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
    for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), line: line)
  }

  // MARK: - 手动观看状态

  /// 等按钮实际更新后再触发当前配置，避免把请求发出当成已完成加载。
  @MainActor private final class WatchButtonProbe {
    var label: String? { labels.last ?? nil }
    var labels: [String?] = []
    let presses = PassthroughSubject<Void, Never>()

    func observe(_ button: some View) -> some View {
      button.buttonStyle(SheetPress(presses: presses))
        .onPreferenceChange(WatchMarkLabelKey.self) { self.labels.append($0) }
    }
  }

  func testWatchButtonObservesCatalogArrivalAndLiteCancelsPendingWrite() async throws {
    let api = makeService()
    let marks = api.sessionScope.watchMarks
    let target = WatchMarkTarget(item: local("s1"), kind: .series)
    backend.detailOverride = #"{"item_id":"s1","item_type":"Series","title":"剧名","played":false}"#
    let probe = WatchButtonProbe()
    let button = probe.observe(WatchMarkButton(marks: marks, target: target, compact: true))
      .environment(\.scenePhase, .active)
    let host = UIHostingController(rootView: button)
    let window = try show(host)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertNil(marks.bound(target))
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    try await waitUntil { probe.label == "整剧，标为已看" }
    let bound = try XCTUnwrap(marks.bound(target))
    // 这个测试窗口起初没有任何控件，目录返回后显式请求焦点，验证新按钮可达。
    window.focus.requestFocusUpdate(to: host)
    window.focus.updateFocusIfNeeded()
    try await waitUntil { window.focus.focusedItem != nil }
    let gate = backend.holdNext("/detail")
    probe.presses.send()
    try await waitUntil { marks.isSaving(bound) && self.backend.requests("/detail").count == 2 }
    XCTAssertNil(host.presentedViewController)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    try await waitUntil { window.focus.focusedItem == nil }
    gate.signal()
    try await waitUntil { !marks.isSaving(bound) }
    probe.presses.send()
    XCTAssertNil(marks.bound(target))
    XCTAssertTrue(backend.requests("/played").isEmpty)
    XCTAssertNil(host.presentedViewController)
  }

  func testWatchButtonObservesVersionConfirmationAndSkipsDisabledOrUnrelatedReads() async throws {
    let api = makeService()
    var state = api.session
    state.backendVersion = state.backendVersion.pending
    api.configureFixture(state, cookies: [])
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let item = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "m1"))
    let target = WatchMarkTarget(item: item, kind: .movie)
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    // 独立 UIHostingController 不继承应用窗口的 scenePhase，在此实际切换前后台。
    let probe = WatchButtonProbe()
    func button(_ disabled: Bool, phase: ScenePhase = .active) -> some View {
      probe.observe(WatchMarkButton(marks: marks, target: target, compact: true, disabled: disabled, waitingForDetail: disabled))
        .environment(\.scenePhase, phase)
    }
    let host = UIHostingController(rootView: button(true))
    let window = try show(host)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertNil(marks.bound(target))
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    try await waitUntil { probe.label == "正在读取观看状态" }
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    host.rootView = button(false)
    try await waitUntil { probe.label == "标为已看" }
    let updates = api.sessionScope.playbackCoordinator.watchStateUpdates
    updates.send(.init(tmdbID: nil, itemIDs: ["unrelated"], serverName: "家里"))
    updates.send(.init(tmdbID: nil, itemIDs: ["m1"], serverName: "别处"))
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(backend.requests("/detail").count, 1)
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":true}"#
    updates.send(.init(tmdbID: nil, itemIDs: ["m1"], serverName: "家里"))
    try await waitUntil { probe.label == "标为未看" }
    host.rootView = button(true)
    try await Task.sleep(for: .milliseconds(80))
    updates.send(.unknown)
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(backend.requests("/detail").count, 2)
    XCTAssertEqual(probe.label, "标为未看")
    host.rootView = button(false, phase: .background)
    try await Task.sleep(for: .milliseconds(80))
    updates.send(.unknown)
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(backend.requests("/detail").count, 2)
    XCTAssertEqual(probe.label, "标为未看")
    host.rootView = button(false)
    try await waitUntil { self.backend.requests("/detail").count == 3 }
    api.invalidate()
    try await waitUntil { window.focus.focusedItem == nil }
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testWatchReadCannotResumeAfterLeavingOrReselectingTheSameItem() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let a = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie, fromCard: true)))
    let b = try XCTUnwrap(marks.bound(.init(item: local("m2"), kind: .movie, fromCard: true)))
    let state = WatchMarkInteraction()
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    state.select(a)
    let first = backend.holdNext("/detail")
    state.action(for: a, using: marks) { { _ in XCTFail("旧操作不能关掉新面板") } }.perform()
    try await waitUntil { self.backend.requests("/detail").count == 1 }
    state.select(b)
    state.select(a)
    let second = backend.holdNext("/detail")
    state.action(for: a, using: marks) { { _ in XCTFail("已切换选择") } }.perform()
    try await waitUntil { self.backend.requests("/detail").count == 2 }
    first.signal()
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertTrue(state.busy)
    XCTAssertNil(state.problem)
    state.select(nil)
    second.signal()
    XCTAssertFalse(state.busy)
    state.select(a)
    let leaving = backend.holdNext("/detail")
    state.action(for: a, using: marks) { { _ in XCTFail("已离页") } }.perform()
    try await waitUntil { self.backend.requests("/detail").count == 3 }
    state.select(nil)
    leaving.signal()
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertFalse(state.busy)
    XCTAssertNil(state.problem)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testWatchMarkRefreshDuringVerificationCancelsOnlyTheUnsentWrite() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
    let state = WatchMarkInteraction()
    let updates = api.sessionScope.playbackCoordinator.watchStateUpdates
    let token = updates.sink { state.changed($0) }
    defer { token.cancel() }
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    let check = backend.holdNext("/detail")
    state.action(for: target, using: marks) { { _ in XCTFail("过期操作不能关闭面板") } }.perform()
    try await waitUntil { marks.isSaving(target) && self.backend.requests("/detail").count == 2 }

    // 外部刷新先完成，写入前的核对后返回。两次详情完全相同也要撤销旧操作。
    updates.send(.init(tmdbID: nil, itemIDs: ["m1"], serverName: target.item.server))
    XCTAssertNil(state.loaded)
    await state.load(target, using: marks, revision: state.refresh)
    check.signal()
    try await waitUntil { !marks.isSaving(target) && !state.busy }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    XCTAssertNil(state.problem)
    var saved = false
    let fresh = state.action(for: target, using: marks) { { _ in saved = true } }
    XCTAssertEqual(fresh.title, "标为已看")
    fresh.perform()
    try await waitUntil { saved }
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertEqual(backend.requests("/played").first?.body?["played"] as? Bool, true)
    XCTAssertNil(state.problem)
  }

  func testWatchDismissCancelsVerificationButKeepsSubmittedWriteAndIgnoresItsUI() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    let state = WatchMarkInteraction()
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    let check = backend.holdNext("/detail")
    state.action(for: target, using: marks) { { _ in XCTFail("核对期间已离页") } }.perform()
    try await waitUntil { self.backend.requests("/detail").count == 2 }
    state.select(nil)
    check.signal()
    try await waitUntil { !marks.isSaving(target) }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    var changes = [WatchStateChange]()
    let token = api.sessionScope.playbackCoordinator.watchStateUpdates.sink { changes.append($0) }
    defer { token.cancel() }
    let post = backend.holdNext("/played")
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    state.action(for: target, using: marks) { { _ in XCTFail("旧回执不能关闭重开的面板") } }.perform()
    try await waitUntil { self.backend.requests("/played").count == 1 }
    state.select(nil)
    state.select(target)
    let reopening = state.action(for: target, using: marks)
    XCTAssertTrue(reopening.busy)
    XCTAssertEqual(reopening.title, "正在保存观看状态")
    reopening.perform()
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertTrue(marks.isSaving(target))
    XCTAssertEqual(state.action(for: target, using: marks).title, "正在保存观看状态")
    post.signal()
    try await waitUntil { !marks.isSaving(target) }
    XCTAssertEqual(changes.count, 1)
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertTrue(try XCTUnwrap(changes.first).isManualMark)
    XCTAssertNil(state.problem)
    XCTAssertFalse(state.busy)
  }

  func testInitialWatchMarkReadIgnoresPressEvenWhenTheResultJustArrived() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("s1"), kind: .series)))
    let state = WatchMarkInteraction()
    for (index, played) in ["true", "false", "null"].enumerated() {
      let initial = state.action(for: target, using: marks)
      XCTAssertTrue(initial.busy)
      state.select(target)
      backend.detailOverride = """
        {"item_id":"s1","item_type":"Series","title":"剧名","played":\(played)}
        """
      let gate = backend.holdNext("/detail")
      let read = Task { await state.load(target, using: marks, revision: state.refresh) }
      try await waitUntil { self.backend.requests("/detail").count == index + 1 }
      let loading = state.action(for: target, using: marks)
      XCTAssertTrue(loading.busy)
      XCTAssertEqual(loading.title, "正在读取观看状态")
      loading.perform()
      gate.signal()
      await read.value
      initial.perform()
      loading.perform()
      let ready = state.action(for: target, using: marks)
      XCTAssertFalse(ready.busy)
      XCTAssertEqual(ready.title, played == "true" ? "标为未看" : "标为已看")
      XCTAssertNil(state.problem)
      XCTAssertEqual(backend.requests("/detail").count, index + 1)
      XCTAssertTrue(backend.requests("/played").isEmpty)
      if played == "null" {
        ready.perform()
        try await waitUntil { !state.busy }
        XCTAssertEqual(backend.requests("/played").first?.body?["played"] as? Bool, true)
      }
      state.select(nil)
    }
  }

  func testWatchMarkSheetRetryReadsOnceWithoutWritingOrBroadcasting() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = WatchMarkTarget(item: local("s1"), kind: .series)
    var changes = [WatchStateChange]()
    let token = api.sessionScope.playbackCoordinator.watchStateUpdates.sink { changes.append($0) }
    defer { token.cancel() }
    for (index, played) in [true, false].enumerated() {
      backend.failingPaths = ["/detail"]
      let probe = WatchButtonProbe()
      let button = probe.observe(WatchMarkButton(marks: marks, target: target))
        .environment(\.scenePhase, .active)
      let host = UIHostingController(rootView: button)
      let window = try show(host)
      defer { window.close() }
      try await waitUntil { window.focus.focusedItem != nil && probe.label == "整剧，重新读取观看状态" }
      let focused = try XCTUnwrap(window.focus.focusedItem)
      XCTAssertNil(host.presentedViewController)
      backend.failingPaths = []
      backend.detailOverride = """
        {"item_id":"s1","item_type":"Series","title":"剧名","played":\(played)}
        """
      let gate = backend.holdNext("/detail")
      probe.presses.send()
      try await waitUntil { probe.label == "整剧，正在读取观看状态" }
      probe.presses.send()
      gate.signal()
      try await waitUntil { probe.label == (played ? "整剧，标为未看" : "整剧，标为已看") }
      XCTAssertTrue(window.focus.focusedItem === focused)
      XCTAssertEqual(backend.requests("/detail").count, 2 * (index + 1))
      XCTAssertTrue(backend.requests("/played").isEmpty)
      XCTAssertTrue(changes.isEmpty)
      XCTAssertNil(host.presentedViewController)
    }
  }

  func testWatchMarkUnboundAccountOffersRetryAndExplainsOnPress() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let item = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "m1"))
    let target = try XCTUnwrap(marks.bound(.init(item: item, kind: .movie)))
    backend.markBindings = "[]"
    let state = WatchMarkInteraction()
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertNil(state.problem)
    let retry = state.action(for: target, using: marks)
    XCTAssertFalse(retry.busy)
    XCTAssertEqual(retry.title, "重新读取观看状态")
    retry.perform()
    try await waitUntil { !state.busy }
    XCTAssertTrue(try XCTUnwrap(state.problem).contains("绑定"))
    XCTAssertEqual(backend.requests("/account-bindings").count, 2)
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testWatchCompactButtonDoesNotReuseTheOldPreviewWhileRefreshing() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
    let state = WatchMarkInteraction()
    state.select(target)
    let token = api.sessionScope.playbackCoordinator.watchStateUpdates.sink { state.changed($0) }
    defer { token.cancel() }
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    await state.load(target, using: marks, revision: state.refresh)
    var saves = 0
    let old = state.action(for: target, using: marks) { { _ in saves += 1 } }
    old.perform()
    try await waitUntil { saves == 1 }
    XCTAssertNil(state.loaded)
    XCTAssertTrue(state.busy)
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":true}"#
    let gate = backend.holdNext("/detail")
    let read = Task { await state.load(target, using: marks, revision: state.refresh) }
    try await waitUntil { self.backend.requests("/detail").count == 3 }
    old.perform()
    state.action(for: target, using: marks) { { _ in XCTFail("等待刷新") } }.perform()
    gate.signal()
    await read.value
    XCTAssertEqual(try XCTUnwrap(state.loaded).detail.played, true)
    XCTAssertFalse(state.busy)
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertNil(state.problem)
    old.perform()
    state.action(for: target, using: marks) { { _ in saves += 1 } }.perform()
    try await waitUntil { saves == 2 }
    XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["played"] as? Bool }, [true, false])
  }

  private func watchMarkProblem(_ target: WatchMarkTarget, using marks: ManualWatchMarks) async throws -> String {
    let bound = try XCTUnwrap(marks.bound(target))
    let state = WatchMarkInteraction()
    state.select(bound)
    if !bound.fromCard { await state.load(bound, using: marks, revision: state.refresh) }
    state.action(for: bound, using: marks) { { _ in XCTFail("核对失败不能写入") } }.perform()
    try await waitUntil { !state.busy }
    return try XCTUnwrap(state.problem)
  }

  func testWatchReadFailureUsesNetworkFeedbackAndNeverClaimsAnUnknownWrite() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
    let state = WatchMarkInteraction()
    state.select(target)
    backend.failingPaths = ["/detail"]
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertNil(state.problem)
    state.action(for: target, using: marks) { { _ in XCTFail("读取失败不能写入") } }.perform()
    try await waitUntil { !state.busy }
    let text = try XCTUnwrap(state.problem)
    XCTAssertTrue(text.contains("服务器暂时不可用"), text)
    XCTAssertNotEqual(text, APIError.unconfirmedWriteText)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testManualWatchMarkVersionAndLibraryBoundaries() async throws {
    for version in [nil, "dev", "v3.2.15", "v3.2.16", "v3.3.0", "v3.4.0"] {
      let api = makeService(admin: true, version: version)
      let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
      let server = try XCTUnwrap(catalog.server(named: "家里"))
      let marks = api.sessionScope.watchMarks
      let item = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "a-31_2", destination: server.destination))
      let target = WatchMarkTarget(item: item, kind: .movie)
      XCTAssertEqual(marks.bound(target) != nil, ["v3.2.16", "v3.3.0", "v3.4.0"].contains(version ?? ""))
      XCTAssertNil(marks.bound(.init(item: try XCTUnwrap(item.child("a/31")), kind: .movie)))
      XCTAssertEqual(marks.bound(.init(item: local("m1"), kind: .movie)) != nil, version == "v3.4.0")
    }
    let lite = makeService(edition: "lite")
    _ = try await makeModel(lite)
    XCTAssertNil(lite.sessionScope.watchMarks.bound(.init(item: local("m1"), kind: .movie)))
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testOnlyContinueWatchingNeedsTheBoundPlayingEndpoint() async throws {
    for version in ["v3.2.16", "v3.2.17", "v3.2.18", "v3.3.0", "v3.3.2", "v3.4.0"] {
      let api = makeService(admin: true, version: version)
      let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
      let server = try XCTUnwrap(catalog.server(named: "家里"))
      let card = LibraryCardFocus(item: .init(id: "m", title: "电影", type: "电影", server_type: .emby, item_id: "m"),
        server: server.name, origin: server.destination)
      let marks = api.sessionScope.watchMarks
      XCTAssertNotNil(marks.bound(.card(card, continuing: false)), version)
      let continuing = try XCTUnwrap(WatchMarkTarget.card(card, continuing: true))
      XCTAssertEqual(marks.bound(continuing) != nil, !version.hasPrefix("v3.2."), version)
      if version.hasPrefix("v3.2.") {
        do { _ = try await marks.read(continuing); XCTFail("旧版续播不应进入标记核对") } catch is CancellationError {}
      }
    }
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testFavoriteEpisodeAndCardsRecheckTheSameLibraryRangeBeforeSaving() async throws {
    backend.serverType = "jellyfin"
    let api = makeService(edition: "lite", playback: false)
    let coordinator = api.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let item = try XCTUnwrap(FavoriteTarget(server: server.name, itemID: "both")?.bound(to: server))
    backend.markBindings = #"[{"server":"家里","server_type":"jellyfin","status":"bound","remote_username":"viewer"}]"#
    backend.detailOverride = """
      {"item_id":"both","item_type":"Episode","title":"单集","series_id":"s1","played":true,
       "season_number":2,"episode_number":2,"tmdb_id":"202"}
      """
    let detail = try await api.sessionScope.favorites.detail(of: item)
    let favorite = try XCTUnwrap(WatchMarkTarget.libraryEpisode(item, file: XCTUnwrap(detail.item())))
    let card = LibraryCardFocus(item: .init(id: "both", title: "单集", type: "电视剧", server_type: .jellyfin,
      item_id: "both"), server: server.name, origin: server.destination)
    let marks = api.sessionScope.watchMarks
    for target in [favorite, try XCTUnwrap(WatchMarkTarget.card(card, continuing: true)),
      try XCTUnwrap(WatchMarkTarget.card(card, continuing: false))] {
      for map in [#"{"2":"both","3":"both"}"#, "{}", #"{"2":"different"}"#, #"{"4":"both"}"#] {
        backend.episodeMap = map
        let reason = try await watchMarkProblem(target, using: marks)
        if map.contains(#""3":"both""#) {
          XCTAssertTrue(reason.contains("包含多集"), reason)
        } else {
          XCTAssertTrue(reason.contains("无法核实"), reason)
          XCTAssertFalse(reason.contains("多集"), reason)
        }
      }
    }
    backend.episodeMap = #"{"2":"both"}"#
    let preview = try await marks.read(favorite)
    backend.episodeMap = #"{"2":"both","3":"both"}"#
    do { try await marks.save(preview, played: false); XCTFail("写入前范围扩大") }
    catch APIError.requestRejected {}
    let cache = coordinator.serverPoolForTesting.scope.items
    cache.setCombined(["both": 2...3], of: ["both"], on: server)
    let reads = backend.requests("/episodes/s1/2").count
    backend.episodeMap = #"{"2":"both"}"#
    do { _ = try await marks.read(favorite); XCTFail("已知合并范围不可丢失") }
    catch APIError.requestRejected {}
    XCTAssertEqual(backend.requests("/episodes/s1/2").count, reads)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testCachedFavoriteEpisodeCannotProveTheFileIsStillSingle() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let child = episodeChild(try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1")))
    func resolve(_ api: APIService) async throws -> FavoriteChild.Resolved {
      _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
      let result = await api.sessionScope.favorites.resolve(child)
      return try XCTUnwrap(result)
    }
    _ = try await resolve(makeService(playback: false, defaults: defaults))
    let api = makeService(playback: false, defaults: defaults)
    let resolved = try await resolve(api)
    XCTAssertEqual(backend.requests("/season-episodes").count, 1, "第二次使用持久化的收藏映射")
    let target = try XCTUnwrap(WatchMarkTarget.child(child, resolved: resolved))
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    backend.detailOverride = """
      {"item_id":"s1-2-3","item_type":"Episode","title":"第三集","series_id":"s1","played":true,
       "season_number":2,"episode_number":3,"tmdb_id":"203"}
      """
    backend.episodeMap = #"{"3":"s1-2-3","4":"s1-2-3"}"#
    do { _ = try await api.sessionScope.watchMarks.read(target); XCTFail("收藏映射不证明单集范围") }
    catch APIError.requestRejected {}
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testManualSeasonMarkWithoutFavoritesUsesOnlyConfirmedServerSeason() async throws {
    let api = makeService(admin: true, version: "v3.2.16")
    let coordinator = api.sessionScope.playbackCoordinator
    _ = try await coordinator.playbackServerCatalog(waitForConnections: false)
    let card = LibraryJumpSnapshot(server: "家里", serverType: .emby, itemID: "s1", appLink: nil, isConfirmedByNavigation: true)
    let model = MediaDetailViewModel(detail: MediaInfo(tmdb_id: 10, title: "测试", type: "电视剧"),
      apiService: api, libraryJumpSnapshot: card)
    XCTAssertNil(model.favoriteTarget)
    let source = try XCTUnwrap(model.favoriteSeriesSource.target)
    let marks = api.sessionScope.watchMarks
    let child = FavoriteChild(series: source, season: 2)
    let result = await marks.seasonWithoutFavorites(child)
    XCTAssertEqual(result?.target.itemID, "s1-2")
    XCTAssertTrue(backend.requests("/favorites/status").isEmpty)
    backend.seasonsOverride = #"[{"item_id":"other","season_number":2,"series_id":"s2"}]"#
    let wrongParent = await marks.seasonWithoutFavorites(child)
    XCTAssertNil(wrongParent)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testManualEpisodeOnOlderMemberServerWithoutPlaybackOrFavorites() async throws {
    let api = makeService(version: "v3.3.2", playback: false)
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1", destination: server.destination))
    let marks = api.sessionScope.watchMarks
    let child = episodeChild(series)
    let matched = await marks.resolveWithoutFavorites(child)
    let target = try XCTUnwrap(WatchMarkTarget.child(child, resolved: try XCTUnwrap(matched)))
    XCTAssertEqual(target.item.itemID, "s1-2-3")
    XCTAssertEqual(target.tmdbID, 203)
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    backend.detailOverride = """
      {"item_id":"s1-2-3","item_type":"Episode","title":"第三集","series_id":"s1","played":false,
       "season_number":2,"episode_number":3,"tmdb_id":"203"}
      """
    let preview = try await marks.read(target)
    try await marks.save(preview, played: true)
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertEqual(backend.requests("/season-episodes").count, 1)
    XCTAssertTrue(backend.requests("/favorites/status").isEmpty)
  }

  func testManualMarkUsesSelectedEpisodeAndVersionItemAndRejectsChangedOwner() async throws {
    let api = makeService(admin: true)
    let coordinator = api.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog(waitForConnections: false)
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let marks = api.sessionScope.watchMarks
    let file = ServerMediaItem(id: "E03", kind: .episode, seasonNumber: 2, episodeNumber: 3,
      externalIDs: ["tmdb": "203"], seriesID: "s1")
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: [file])
    let selected = try XCTUnwrap(index.candidates(for: 203, series: 10, on: server).first)
    let target = try XCTUnwrap(WatchMarkTarget.episode(selected, versionItemID: "E03-alt"))
    backend.episodeMap = #"{"3":"E03-alt"}"#
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    backend.detailOverride = """
      {"item_id":"E03-alt","item_type":"Episode","title":"第三集","played":false,
       "series_id":"s1","season_number":2,"episode_number":3,"tmdb_id":"203"}
      """
    let preview = try await marks.read(target)
    XCTAssertEqual(preview.change.itemIDs, ["E03", "E03-alt", "s1"])
    try await marks.save(preview, played: true)
    XCTAssertEqual(backend.requests("/played").first?.body?["item_id"] as? String, "E03-alt")
    XCTAssertEqual(backend.requests("/played").first?.body?["server"] as? String, "家里")
    backend.host = "changed.invalid"
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    do { try await marks.save(preview, played: true); XCTFail("旧确认不能写入新服务器") } catch {}
    XCTAssertEqual(backend.requests("/played").count, 1)
  }

  func testManualEpisodeWithoutPlaybackRejectsReusedIDBeforeFirstPreview() async throws {
    let api = makeService(playback: false)
    _ = try await makeModel(api)
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    for series in [local("s1"), try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))] {
      backend.detailOverride = nil
      let child = episodeChild(series)
      let resolved = await api.sessionScope.favorites.resolve(child)
      let target = try XCTUnwrap(WatchMarkTarget.child(child, resolved: try XCTUnwrap(resolved)))
      XCTAssertEqual(target.tmdbID, 203)
      XCTAssertEqual(target.season, 2)
      XCTAssertEqual(target.episode, 3)
      for (season, number, tmdb) in [(2, 3, 999), (2, 4, 203), (1, 3, 203)] {
        backend.detailOverride = """
          {"item_id":"s1-2-3","item_type":"Episode","title":"条目被替换","series_id":"s1","played":false,
           "season_number":\(season),"episode_number":\(number),"tmdb_id":"\(tmdb)"}
          """
        do { _ = try await api.sessionScope.watchMarks.read(target); XCTFail("初始目标已变") }
        catch APIError.requestRejected {}
      }
    }
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testManualNumberMatchChecksSeriesNumbersAndAnyReturnedEpisodeID() async throws {
    let api = makeService()
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let file = ServerMediaItem(id: "e3", kind: .episode, seasonNumber: 2, episodeNumber: 3, seriesID: "s1")
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: [file],
      lists: [.init(episodeGroup: nil, season: 2): [TmdbEpisode(id: 203, episodeNumber: 3, seasonNumber: 2)]],
      permitsNumberPlayback: true)
    let selected = try XCTUnwrap(index.candidates(for: 203, series: 10, on: server).first)
    XCTAssertFalse(selected.confirmed)
    let target = try XCTUnwrap(WatchMarkTarget.episode(selected, versionItemID: nil))
    let marks = api.sessionScope.watchMarks
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    let good = """
      {"item_id":"e3","item_type":"Episode","title":"第三集","played":false,"series_id":"s1",
       "season_number":2,"episode_number":3,"tmdb_id":null}
      """
    for wrong in [good.replacingOccurrences(of: "null", with: #""999""#),
      good.replacingOccurrences(of: "s1", with: "s2"), good.replacingOccurrences(of: ":3,", with: ":4,")] {
      backend.detailOverride = wrong
      do { _ = try await marks.read(target); XCTFail("应拒绝矛盾证据") } catch APIError.requestRejected {}
    }
    backend.detailOverride = good
    backend.episodeMap = #"{"3":"e3"}"#
    let preview = try await marks.read(target)
    try await marks.save(preview, played: true)
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertEqual(backend.requests("/played").first?.body?["item_id"] as? String, "e3")
  }

  func testManualWriteHoldsPlaybackAndWatchReadersThroughReceiptOrFailure() async throws {
    let api = makeService(playback: true)
    _ = try await makeModel(api)
    let coordinator = api.sessionScope.playbackCoordinator
    let marks = api.sessionScope.watchMarks
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"测试","played":false}"#
    let preview = try await marks.read(.init(item: local("m1"), kind: .movie))
    var updates = 0
    let token = coordinator.watchStateUpdates.sink { if $0.isManualMark { updates += 1 } }
    defer { token.cancel() }
    for attempt in 1...2 {
      if attempt == 2 { backend.writeOverride = #"{"success":true,"data":false}"# }
      let hold = backend.holdNext("/played")
      let saving = Task { try await marks.save(preview, played: true) }
      try await waitUntil { self.backend.requests("/played").count == attempt }
      var playbackUpdate: Int?
      var readerUpdate: Int?
      coordinator.play(media: nil) {
        playbackUpdate = updates
        return nil
      }
      let reader = Task {
        await coordinator.waitForPendingWatchState()
        readerUpdate = updates
      }
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertNil(playbackUpdate)
      XCTAssertNil(readerUpdate)
      hold.signal()
      do { try await saving.value; XCTAssertEqual(attempt, 1) }
      catch { XCTAssertEqual(attempt, 2) }
      await reader.value
      try await waitUntil { playbackUpdate != nil }
      XCTAssertEqual(playbackUpdate, attempt)
      XCTAssertEqual(readerUpdate, attempt)
    }
  }

  func testManualParentAndChildWritesCannotOverlapOnOneServer() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    backend.detailOverride = """
      {"item_id":"s2","item_type":"Season","title":"第二季","played":false,"season_number":2,"series_id":"s1"}
      """
    let season = try await marks.read(.init(item: local("s2"), kind: .season, parent: "s1", season: 2))
    backend.detailOverride = #"{"item_id":"s1","item_type":"Series","title":"整剧","played":false}"#
    let show = try await marks.read(.init(item: local("s1"), kind: .series))
    let hold = backend.holdNext("/played")
    let saving = Task { try await marks.save(show, played: true) }
    try await waitUntil { self.backend.requests("/played").count == 1 }
    let reads = backend.requests("/detail").count
    do { try await marks.save(season, played: false); XCTFail("整剧尚未写完") } catch APIError.requestRejected {}
    XCTAssertEqual(backend.requests("/detail").count, reads)
    hold.signal()
    try await saving.value
    XCTAssertEqual(backend.requests("/played").count, 1)
  }

  func testManualCardsRejectReusedMovieAndEpisodeIDs() async throws {
    let api = makeService()
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    let server = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    let marks = api.sessionScope.watchMarks
    func target(_ row: MediaServerPlayItem, continuing: Bool) throws -> WatchMarkTarget {
      let card = LibraryCardFocus(item: row, server: server.name, origin: server.destination)
      return try XCTUnwrap(WatchMarkTarget.card(card, continuing: continuing))
    }
    let movie = try target(.init(id: "m1", title: "旧片", subtitle: "2025", type: "电影",
      server_type: .local, item_id: "m1"), continuing: false)
    for (title, year) in [("其他片", 2025), ("旧片", 2020)] {
      backend.detailOverride = """
        {"item_id":"m1","item_type":"Movie","title":"\(title)","year":\(year),"played":false}
        """
      do { _ = try await marks.read(movie); XCTFail("不能按旧卡片改写新条目") } catch APIError.requestRejected {}
    }
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"旧片","played":false}"#
    let uncertain = try await marks.read(movie)
    XCTAssertEqual(uncertain.itemID, "m1")
    for subtitle in ["S2:3 - 集名", "S2:E3 - 集名", "剧名 · S02E03"] {
      let episode = try target(.init(id: "e1", title: "剧名", subtitle: subtitle, type: "电视剧",
        server_type: .local, item_id: "e1"), continuing: true)
      XCTAssertEqual(episode.season, 2)
      XCTAssertEqual(episode.episode, 3)
      backend.detailOverride = """
        {"item_id":"e1","item_type":"Episode","title":"第四集","series_name":"剧名",
         "season_number":2,"episode_number":4,"played":false}
        """
      do { _ = try await marks.read(episode); XCTFail("集号不一致") } catch APIError.requestRejected {}
    }
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testManualMovieRejectsConflictingIDsAndMarksOriginalWhenIDsAreMissing() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let media = MediaInfo(tmdb_id: 31, douban_id: "1234", imdb_id: "tt1234567", source: "themoviedb", title: "原片", type: "电影")
    let card = LibraryJumpSnapshot(server: PlaybackServer.localName, serverType: .local, itemID: "m1",
      appLink: nil, isConfirmedByNavigation: true)
    let model = MediaDetailViewModel(detail: media, apiService: api, libraryJumpSnapshot: card)
    let target = try XCTUnwrap(model.watchMarkTarget)
    let marks = api.sessionScope.watchMarks
    for field in [#""douban_id":"9999""#, #""imdb_id":"tt9999999""#] {
      backend.detailOverride = """
        {"item_id":"m1","item_type":"Movie","title":"另一部","played":false,\(field)}
        """
      do { _ = try await marks.read(target); XCTFail("不能忽略其他来源反证") } catch APIError.requestRejected {}
    }
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"无编号","year":2025,"played":false}"#
    XCTAssertTrue(backend.requests("/played").isEmpty)
    let bound = try XCTUnwrap(marks.bound(target))
    let state = WatchMarkInteraction()
    state.select(bound)
    await state.load(bound, using: marks, revision: state.refresh)
    state.action(for: bound, using: marks).perform()
    try await waitUntil { !state.busy }
    XCTAssertNil(state.problem)
    XCTAssertEqual(backend.requests("/played").first?.body?["item_id"] as? String, "m1")
  }

  func testManualPlexLatestDisplaySuffixIsCheckedAsSeasonAndEpisode() async throws {
    backend.serverType = "plex"
    let api = makeService()
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    backend.markBindings = #"[{"server":"家里","server_type":"plex","status":"bound","remote_username":"viewer"}]"#
    for (type, suffix, season, episode) in [("Series", "共3季", nil, nil), ("Season", "第2季", 2, nil),
      ("Episode", "第2季 第3集", 2, 3)] as [(String, String, Int?, Int?)] {
      let row = MediaServerPlayItem(id: "/library/metadata/51", title: "剧名 " + suffix, type: "电视剧",
        server_type: .plex, item_type: type)
      let card = LibraryCardFocus(item: row, server: server.name, origin: server.destination)
      let target = try XCTUnwrap(WatchMarkTarget.card(card, continuing: false))
      XCTAssertEqual(target.cardTitle, "剧名")
      XCTAssertEqual(target.season, season)
      XCTAssertEqual(target.episode, episode)
      backend.detailOverride = """
        {"item_id":"51","item_type":"\(type)","title":"剧名","series_name":"剧名",
         "season_number":2,"episode_number":3,"played":false}
        """
      let preview = try await api.sessionScope.watchMarks.read(target)
      XCTAssertEqual(preview.itemID, "51")
    }
  }

  func testWatchMarkCardActionUsesListedDirectionForEveryScopeAndMissingFlags() async throws {
    let api = makeService()
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    let marks = api.sessionScope.watchMarks
    let cases: [(String, Bool, Bool?, String, Bool)] = [
      ("Movie", false, false, "false", true),
      ("Movie", true, true, "true", false),
      ("Episode", true, nil, "false", true),
      ("Episode", false, true, "true", false),
      ("Season", false, true, "true", false),
      ("Season", false, false, "false", true),
      ("Series", false, nil, "null", true),
      ("Series", false, true, "true", false)
    ]
    for (index, example) in cases.enumerated() {
      let (kind, continuing, played, actual, desired) = example
      let id = "item-\(index)"
      var row = MediaServerPlayItem(id: "display", title: "测试", type: kind == "Movie" ? "电影" : "电视剧",
        server_type: .local, item_id: FlexibleString(id), item_type: kind)
      row.played = played
      let card = LibraryCardFocus(item: row, server: server.name, origin: server.destination)
      let target = try XCTUnwrap(marks.bound(.card(card, continuing: continuing)))
      let state = WatchMarkInteraction()
      state.select(target)
      backend.detailOverride = """
        {"item_id":"\(id)","item_type":"\(kind)","title":"测试","played":\(actual),"resume_position_ms":30000}
        """
      let action = state.action(for: target, listed: card.item.played, using: marks)
      XCTAssertEqual(action.title, desired ? "标为已看" : "标为未看")
      action.perform()
      try await waitUntil { !state.busy }
      XCTAssertNil(state.problem)
      let writes = backend.requests("/played")
      XCTAssertEqual(writes.count, index + 1)
      XCTAssertEqual(writes.last?.body?["item_id"] as? String, id)
      XCTAssertEqual(writes.last?.body?["played"] as? Bool, desired)
    }
  }

  func testStaleWatchMarkMenuRefreshesWithoutInvertingOrRewritingTheAction() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("s1"), kind: .series, fromCard: true)))
    let state = WatchMarkInteraction()
    state.select(target)
    var changes = [WatchStateChange]()
    let token = api.sessionScope.playbackCoordinator.watchStateUpdates.sink { changes.append($0) }
    defer { token.cancel() }
    for listed in [true, false] {
      let action = state.action(for: target, listed: listed, using: marks)
      backend.detailOverride = """
        {"item_id":"s1","item_type":"Series","title":"测试","played":\(!listed)}
        """
      action.perform()
      try await waitUntil { !state.busy }
      XCTAssertNil(state.problem)
    }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    XCTAssertEqual(changes.count, 2)
    XCTAssertTrue(changes.allSatisfy { $0.isManualMark && $0.itemIDs == ["s1"] && $0.serverName == PlaybackServer.localName })
  }

  func testResumableMovieAndEpisodeSheetMarkWatchedOnFirstPress() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    for kind in [WatchMarkTarget.Kind.movie, .episode] {
      let type = kind == .movie ? "Movie" : "Episode"
      let target = WatchMarkTarget(item: local(type), kind: kind)
      backend.detailOverride = """
        {"item_id":"\(type)","item_type":"\(type)","title":"测试","played":false,"resume_position_ms":30000}
        """
      let probe = WatchButtonProbe()
      let button = probe.observe(WatchMarkButton(marks: marks, target: target))
        .environment(\.scenePhase, .active)
      let host = UIHostingController(rootView: button)
      let window = try show(host)
      defer { window.close() }
      try await waitUntil { window.focus.focusedItem != nil && probe.label == "标为已看" }
      probe.presses.send()
      try await waitUntil { self.backend.requests("/played").last?.body?["item_id"] as? String == type }
      XCTAssertEqual(backend.requests("/played").last?.body?["played"] as? Bool, true)
      XCTAssertNil(host.presentedViewController)
    }
    XCTAssertEqual(backend.requests("/played").count, 2)
  }

  func testManualSeasonControlWithoutSubscriptionMarksSeasonInOnePress() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    XCTAssertFalse(api.accessPolicy.canSubscribe)
    let marks = api.sessionScope.watchMarks
    let media = MediaInfo(tmdb_id: 10, title: "测试", type: "电视剧")
    let card = LibraryJumpSnapshot(server: PlaybackServer.localName, serverType: .local, itemID: "s1",
      appLink: nil, isConfirmedByNavigation: true)
    let model = MediaDetailViewModel(detail: media, apiService: api, libraryJumpSnapshot: card)
    let season = try JSONDecoder().decode(TmdbSeason.self, from: Data(#"{"season_number":2}"#.utf8))
    let child = try XCTUnwrap(FavoriteChild.season(season, series: model.favoriteSeriesSource.target,
      media: media, group: nil, seasons: [season]))
    let resolved = await marks.resolveSeason(child)
    let target = try XCTUnwrap(resolved)
    XCTAssertEqual(target.item.itemID, "s1-2")
    XCTAssertEqual(target.season, 2)
    backend.detailOverride = """
      {"item_id":"s1-2","title":"第二季","series_id":"s1","item_type":"Season","season_number":2,"played":false}
      """
    let probe = WatchButtonProbe()
    let button = probe.observe(SeasonWatchMarkButton(marks: marks, target: target, active: true))
      .environment(\.scenePhase, .active)
    let host = UIHostingController(rootView: button)
    let window = try show(host)
    defer { window.close() }
    try await waitUntil { window.focus.focusedItem != nil && probe.label == "本季，标为已看" }
    probe.presses.send()
    try await waitUntil { self.backend.requests("/played").count == 1 }
    let body = try XCTUnwrap(backend.requests("/played").first?.body)
    XCTAssertEqual(body["item_id"] as? String, "s1-2")
    XCTAssertEqual(body["played"] as? Bool, true)
    XCTAssertNil(host.presentedViewController)
  }

  func testSeasonWatchMarkCancelsVerificationWhenReturningToHero() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let target = WatchMarkTarget(item: local("s1-2"), kind: .season, parent: "s1", season: 2)
    backend.detailOverride = """
      {"item_id":"s1-2","title":"第二季","series_id":"s1","item_type":"Season","season_number":2,"played":false}
      """
    let probe = WatchButtonProbe()
    func button(visible: Bool) -> some View {
      probe.observe(SeasonWatchMarkButton(marks: api.sessionScope.watchMarks, target: target, active: visible))
        .environment(\.scenePhase, .active)
    }
    let host = UIHostingController(rootView: button(visible: true))
    let window = try show(host)
    defer { window.close() }
    try await waitUntil { window.focus.focusedItem != nil && probe.label == "本季，标为已看" }
    let held = backend.holdNext("/detail")
    probe.presses.send()
    try await waitUntil { self.backend.requests("/detail").count == 2 && probe.label == "本季，正在保存观看状态" }
    // 按 Menu 翻回首屏，剧集行仍挂在视图树里。
    host.rootView = button(visible: false)
    try await waitUntil { probe.label == "本季，标为已看" }
    held.signal()
    let marks = api.sessionScope.watchMarks
    let bound = try XCTUnwrap(marks.bound(target))
    try await waitUntil { !marks.isSaving(bound) }
    XCTAssertEqual(probe.label, "本季，标为已看")
    XCTAssertNil(host.presentedViewController)
    XCTAssertTrue(backend.requests("/played").isEmpty)
    backend.detailOverride = """
      {"item_id":"s1-2","title":"第二季","series_id":"s1","item_type":"Season","season_number":2,"played":true}
      """
    host.rootView = button(visible: true)
    try await waitUntil { probe.label == "本季，标为未看" }
    XCTAssertNil(host.presentedViewController)
    probe.presses.send()
    try await waitUntil { self.backend.requests("/played").count == 1 }
    XCTAssertEqual(backend.requests("/played").first?.body?["played"] as? Bool, false)
    XCTAssertNil(host.presentedViewController)
  }

  func testCompactWatchMarkKeepsFocusButPausesDuringInactiveScene() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let target = WatchMarkTarget(item: local("m1"), kind: .movie)
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    let probe = WatchButtonProbe()
    func button(_ phase: ScenePhase) -> some View {
      probe.observe(WatchMarkButton(marks: api.sessionScope.watchMarks, target: target, compact: true))
        .environment(\.scenePhase, phase)
    }
    let host = UIHostingController(rootView: button(.active))
    let window = try show(host)
    defer { window.close() }
    try await waitUntil { window.focus.focusedItem != nil && probe.label == "标为已看" }
    let focused = try XCTUnwrap(window.focus.focusedItem)
    host.rootView = button(.inactive)
    try await Task.sleep(for: .milliseconds(80))
    probe.presses.send()
    api.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertTrue(window.focus.focusedItem === focused)
    XCTAssertEqual(probe.label, "标为已看")
    XCTAssertEqual(backend.requests("/detail").count, 1)
    XCTAssertTrue(backend.requests("/played").isEmpty)
    let returning = backend.holdNext("/detail")
    probe.labels = []
    host.rootView = button(.active)
    try await waitUntil { self.backend.requests("/detail").count == 2 }
    api.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { self.backend.requests("/detail").count == 3 }
    returning.signal()
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(probe.labels, [], "重新进入后状态没变，按钮不能闪")
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":true}"#
    api.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { probe.label == "标为未看" }
    XCTAssertEqual(probe.labels, ["标为未看"], "在别处看完后直接换成新状态")
    XCTAssertTrue(backend.requests("/played").isEmpty)
    XCTAssertTrue(window.focus.focusedItem === focused)
    XCTAssertNil(host.presentedViewController)
  }

  func testWatchMarkPressedBeforeRecheckFinishesDoesNotWriteFromStaleState() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
    let state = WatchMarkInteraction()
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    state.select(target, active: false)
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":true}"#
    state.select(target)
    state.changed(.unknown)
    let action = state.action(for: target, using: marks) { { _ in XCTFail("状态已变，不能按旧状态保存") } }
    XCTAssertFalse(action.busy)
    XCTAssertEqual(action.title, "标为已看")
    action.perform()
    try await waitUntil { state.problem != nil }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertEqual(state.action(for: target, using: marks).title, "标为未看")
  }

  func testWatchMarkKeepsItsStateWhenRecheckFails() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
    let state = WatchMarkInteraction()
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":true}"#
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    backend.failingPaths = ["/detail"]
    state.changed(.unknown)
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertEqual(state.action(for: target, using: marks).title, "标为未看")
    // 明确知道改过时不沿用旧状态，读不出来就让用户重试。
    state.changed(.init(tmdbID: nil, itemIDs: ["m1"], serverName: target.item.server))
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertEqual(state.action(for: target, using: marks).title, "重新读取观看状态")
  }

  func testWatchMarkNoticeNamesTheScope() {
    XCTAssertEqual(WatchMarkInteraction.savedMessage(.series, played: true), "整剧已标为已看")
    XCTAssertEqual(WatchMarkInteraction.savedMessage(.season, played: true), "本季已标为已看")
    XCTAssertEqual(WatchMarkInteraction.savedMessage(.season, played: false), "本季已标为未看")
    XCTAssertEqual(WatchMarkInteraction.savedMessage(.movie, played: false), "已标为未看")
  }

  private func seriesDetail(_ seasons: [Int], count: Int) throws -> MediaInfo {
    let list = seasons.map { #"{"season_number":\#($0)}"# }.joined(separator: ",")
    return try JSONDecoder().decode(MediaInfo.self, from: Data("""
      {"tmdb_id":10,"source":"themoviedb","title":"测试","type":"电视剧",
       "number_of_seasons":\(count),"season_info":[\(list)]}
      """.utf8))
  }

  /// 真实详情页。所有按钮都响应 `presses`。
  @MainActor private final class DetailPage {
    let navigation: ImageNavigationCoordinator
    let notifications: NotificationManager
    let presses = PassthroughSubject<Void, Never>()
    private(set) var labels: [String?] = []
    private var host: UIViewController!
    private let task: MediaPreloadTask

    init(_ api: APIService, _ media: MediaInfo, itemID: String) {
      task = MediaPreloadTask(partialMedia: media, apiService: api)
      task.fullDetail = media
      task.isDetailReady = true
      let entry = ImageNavigationEntry(route: .media(media))
      navigation = ImageNavigationCoordinator(apiService: api, initialEntry: entry, startsInitialMediaLoad: false)
      navigation.setStackForeground(true)
      notifications = NotificationManager(manager: api.fixtureManager)
      let card = LibraryJumpSnapshot(server: PlaybackServer.localName, serverType: .local, itemID: itemID,
        appLink: nil, isConfirmedByNavigation: true)
      host = UIHostingController(rootView: MediaDetailView(
        apiService: api, detail: media, libraryJumpSnapshot: card, preloadTask: task, isContentReady: .constant(true),
        routeID: entry.id, pageMediaID: media.id, imageLifecycle: navigation.lifecycle(for: entry))
        .buttonStyle(SheetPress(presses: presses))
        .onPreferenceChange(WatchMarkLabelKey.self) { [weak self] in self?.labels.append($0) }
        .environmentObject(navigation)
        .environmentObject(notifications)
        .environmentObject(MediaActionHandler(apiService: api))
        .environmentObject(api)
        .environment(\.scenePhase, .active))
    }

    var controller: UIViewController { host }

    func close() {
      task.cancel()
      navigation.retire()
    }
  }

  private static let seasonOne = #"{"item_id":"s1-1","item_type":"Season","season_number":1,"series_id":"s1"}"#
  private static let seasonDetail = #"{"item_id":"s1-1","item_type":"Season","title":"第一季","series_id":"s1","season_number":1,"tmdb_id":"101","played":false}"#
  private static let seriesInfo = #"{"item_id":"s1","item_type":"Series","title":"测试","tmdb_id":"10","played":false}"#

  func testDetailHeroWaitsForMissingTMDBSeasonsBeforeOfferingAWatchMark() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    backend.tmdbSeasons = #"[{"season_number":1}]"#
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    let gate = backend.holdNext("/api/v1/media/seasons")
    defer { gate.signal() }
    let page = DetailPage(api, try seriesDetail([], count: 1), itemID: "s1")
    let window = try show(page.controller)
    defer {
      page.close()
      window.close()
    }
    try await waitUntil { !self.backend.requests("/api/v1/media/seasons").isEmpty && page.labels.last != nil }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(page.labels.last, "正在读取观看状态")
    page.presses.send()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    XCTAssertTrue(backend.requests("/played").isEmpty)
    gate.signal()
    try await waitUntil { page.labels.last == "本季，标为已看" }
    XCTAssertFalse(page.labels.contains("整剧，标为已看"))
    XCTAssertEqual(backend.requests("/api/v1/media/seasons").count, 1)
  }

  func testDetailHeroRetriesWhenOnlySpecialsArriveForARegularSeason() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    backend.tmdbSeasons = #"[{"season_number":0}]"#
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    // 详情和补查都只有特别篇，不能把缺失的常规季当成整剧。单独按首屏按钮重试。
    let target = try heroSeriesTarget(api, seasons: [0])
    let probe = WatchButtonProbe()
    let button = probe.observe(WatchMarkButton(marks: api.sessionScope.watchMarks, target: target, compact: true))
      .environment(\.scenePhase, .active)
    let window = try show(UIHostingController(rootView: button))
    defer { window.close() }
    try await waitUntil { probe.label == "重新读取观看状态" }
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    backend.tmdbSeasons = #"[{"season_number":1}]"#
    let retry = backend.holdNext("/api/v1/media/seasons")
    defer { retry.signal() }
    probe.presses.send()
    try await waitUntil { probe.label == "正在读取观看状态" && self.backend.requests("/api/v1/media/seasons").count == 2 }
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    retry.signal()
    try await waitUntil { probe.label == "本季，标为已看" }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    XCTAssertEqual(backend.requests("/detail").last?.query["itemid"], "s1-1")
  }

  private func heroSeriesTarget(_ api: APIService, seasons: [Int] = [1]) throws -> WatchMarkTarget {
    let card = LibraryJumpSnapshot(server: PlaybackServer.localName, serverType: .local, itemID: "s1",
      appLink: nil, isConfirmedByNavigation: true)
    let model = MediaDetailViewModel(detail: try seriesDetail(seasons, count: 1), apiService: api, libraryJumpSnapshot: card)
    defer { model.cancelForPop() }
    return try XCTUnwrap(api.sessionScope.watchMarks.bound(model.heroWatchMarkTarget))
  }

  func testHeroRejectsReplacedParentOnEntryAndRetryUntilTheOriginalReturns() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    let target = try heroSeriesTarget(api)
    let marks = api.sessionScope.watchMarks
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailByID = ["s1": #"{"item_id":"s1","item_type":"Series","title":"另一部","tmdb_id":"20"}"#,
      "s1-1": Self.seasonDetail]
    let state = WatchMarkInteraction()
    state.select(target)
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertEqual(state.action(for: target, using: marks).title, "重新读取观看状态")
    state.action(for: target, using: marks).perform()
    try await waitUntil { !state.busy }
    XCTAssertNil(state.loaded)
    XCTAssertEqual(state.problem, "媒体库条目已变化，请重新选择")
    state.select(target, active: false)
    let paused = state.action(for: target, active: false, using: marks)
    XCTAssertFalse(paused.busy)
    XCTAssertEqual(paused.icon, AppSymbol.retry)
    state.select(target)
    backend.detailByID["s1"] = Self.seriesInfo
    await state.load(target, using: marks, revision: state.refresh)
    XCTAssertEqual(state.action(for: target, using: marks).accessibilityLabel, "本季，标为已看")
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testHeroSeasonChecksTheParentWorkAndDoesNotRedirectAnOldPress() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    let target = try heroSeriesTarget(api)
    let marks = api.sessionScope.watchMarks
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    let preview = try await marks.read(target)
    XCTAssertEqual(preview.itemID, "s1-1")
    // 父剧编号不变，但已经是另一部剧。季自己的 TMDB 编号与整剧无关。
    backend.detailByID["s1"] = #"{"item_id":"s1","item_type":"Series","title":"另一部","tmdb_id":"20"}"#
    do { try await marks.save(preview, played: true); XCTFail("父剧换了作品") }
    catch APIError.requestRejected {}
    XCTAssertEqual(backend.requests("/detail").last?.query["itemid"], "s1")
    backend.detailByID["s1"] = Self.seriesInfo
    // 原来的范围是第一季，核对时变为整剧，即使原季详情保持不变也不能写。
    backend.seasonsOverride = "[]"
    do { try await marks.save(preview, played: true); XCTFail("不能把标记本季改成标记整剧") }
    catch APIError.requestRejected {}
    let whole = try await marks.read(target)
    XCTAssertEqual(whole.itemID, "s1")
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    do { try await marks.save(whole, played: true); XCTFail("不能按旧范围标记整剧") }
    catch APIError.requestRejected {}
    XCTAssertTrue(backend.requests("/played").isEmpty)
    let fresh = try await marks.read(target)
    try await marks.save(fresh, played: true)
    XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["item_id"] as? String }, ["s1-1"])
  }

  func testHeroSeasonRejectsAnAmbiguousOrPartialLibraryCatalog() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    let target = try heroSeriesTarget(api)
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    let special = #"{"item_id":"special","season_number":0,"series_id":"s1"}"#
    for invalid in [
      #"{"item_id":"other","season_number":1,"series_id":"s1"}"#,
      #"{"item_id":"s1-1","season_number":2,"series_id":"s1"}"#,
      #"{"item_id":"other","season_number":2,"series_id":"s2"}"#,
      #"{"item_id":"other","season_number":null}"#,
    ] {
      backend.seasonsOverride = "[\(special),\(Self.seasonOne),\(invalid)]"
      do { _ = try await api.sessionScope.watchMarks.read(target); XCTFail(invalid) }
      catch APIError.requestRejected {}
    }
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testDetailHeroRefreshesReplacedSeasonAndRetriesFromTheCatalog() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    let page = DetailPage(api, try seriesDetail([1], count: 1), itemID: "s1")
    let window = try show(page.controller)
    defer {
      page.close()
      window.close()
    }
    try await waitUntil { page.labels.last == "本季，标为已看" }
    let updates = api.sessionScope.playbackCoordinator.watchStateUpdates
    backend.seasonsOverride = #"[{"item_id":"new","season_number":1,"series_id":"s1"}]"#
    backend.detailByID = ["s1": Self.seriesInfo,
      "new": #"{"item_id":"new","item_type":"Season","title":"第一季","series_id":"s1","season_number":1,"played":true}"#]
    updates.send(.unknown)
    try await waitUntil { page.labels.last == "本季，标为未看" }
    XCTAssertEqual(backend.requests("/detail").last?.query["itemid"], "new")
    backend.seasonsOverride = "[]"
    updates.send(.unknown)
    try await waitUntil { page.labels.last == "整剧，标为已看" }
    backend.failingPaths = ["/seasons"]
    updates.send(.unknown)
    try await waitUntil { page.labels.last == "重新读取观看状态" }
    backend.failingPaths = []
    backend.seasonsOverride = #"[{"item_id":"new","season_number":1,"series_id":"s1"}]"#
    page.presses.send()
    try await waitUntil { page.labels.last == "本季，标为未看" }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    page.presses.send()
    try await waitUntil { page.notifications.stack.notices.contains { $0.message == "本季已标为未看" } }
    XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["item_id"] as? String }, ["new"])
  }

  func testDetailHeroMarksTheOnlySeasonAndFallsBackToTheSeries() async throws {
    let one = Self.seasonOne
    let special = #"{"item_id":"s1-0","item_type":"Season","season_number":0,"series_id":"s1"}"#
    let two = #"{"item_id":"s1-2","item_type":"Season","season_number":2,"series_id":"s1"}"#
    // TMDB 列出的季、总季数、媒体库的季，以及按钮应该标记哪里。
    let cases: [(seasons: [Int], count: Int, library: [String], label: String)] = [
      ([1], 1, [one], "本季，标为已看"),
      ([1], 1, [special, one], "本季，标为已看"),
      ([1, 2], 2, [one], "整剧，标为已看"),
      ([1], 2, [one], "整剧，标为已看"),
      ([1], 1, [], "整剧，标为已看"),
      // 媒体库把 TMDB 的一季分成了两季，只标第一季会漏掉后半部。
      ([1], 1, [one, two], "整剧，标为已看"),
    ]
    for item in cases {
      backend.reset()
      backend.seasonsOverride = "[\(item.library.joined(separator: ","))]"
      backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
      let api = makeService(playback: false, subscribe: false)
      _ = try await makeModel(api)
      let page = DetailPage(api, try seriesDetail(item.seasons, count: item.count), itemID: "s1")
      let window = try show(page.controller)
      defer {
        page.close()
        window.close()
      }
      try await waitUntil { page.labels.last == item.label }
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(page.labels.last, item.label, "\(item)")
    }
  }

  func testDetailHeroReadsTheSeasonAgainAfterItWasReplacedInTheLibrary() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    let old = await api.sessionScope.favorites.resolve(FavoriteChild(series: local("s1"), season: 1))
    XCTAssertEqual(old?.target.itemID, "s1-1", "季编号已存盘")
    backend.seasonsOverride = #"[{"item_id":"new","item_type":"Season","season_number":1,"series_id":"s1"}]"#
    backend.detailByID = ["s1": Self.seriesInfo,
      "new": #"{"item_id":"new","item_type":"Season","title":"第一季","series_id":"s1","season_number":1,"played":false}"#]
    let page = DetailPage(api, try seriesDetail([1], count: 1), itemID: "s1")
    let window = try show(page.controller)
    defer {
      page.close()
      window.close()
    }
    try await waitUntil { page.labels.last == "本季，标为已看" }
    XCTAssertEqual(backend.requests("/detail").last?.query["itemid"], "new")
  }

  func testDetailHeroOffersRetryInsteadOfMarkingTheSeriesWhenSeasonsCannotBeRead() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    backend.failingPaths = ["/seasons"]
    let page = DetailPage(api, try seriesDetail([1], count: 1), itemID: "s1")
    let window = try show(page.controller)
    defer {
      page.close()
      window.close()
    }
    try await waitUntil { page.labels.last == "重新读取观看状态" }
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    backend.failingPaths = []
    page.presses.send()
    try await waitUntil { page.labels.last == "本季，标为已看" }
    XCTAssertTrue(backend.requests("/played").isEmpty)
  }

  func testWatchMarkNoticeCapturesNavigationAtPressAndIgnoresLaterResets() async throws {
    for resetAfterPress in [false, true] {
      backend.reset()
      let api = makeService(playback: false, subscribe: false)
      _ = try await makeModel(api)
      backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
      let page = DetailPage(api, MediaInfo(tmdb_id: 11, title: "电影", type: "电影"), itemID: "m1")
      defer { page.close() }
      let route = try XCTUnwrap(page.navigation.topEntryID)
      let marks = api.sessionScope.watchMarks
      let item = try XCTUnwrap(marks.bound(.init(item: local("m1"), kind: .movie)))
      let state = WatchMarkInteraction()
      state.select(item)
      await state.load(item, using: marks, revision: state.refresh)
      let button = state.action(for: item, using: marks) {
        page.notifications.detailSuccess(on: page.navigation, routeID: route)
      }
      NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: api)
      let gate = backend.holdNext("/played")
      button.perform()
      try await waitUntil { self.backend.requests("/played").count == 1 }
      if resetAfterPress { NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: api) }
      gate.signal()
      try await waitUntil { !state.busy }
      XCTAssertNil(state.problem)
      XCTAssertEqual(page.notifications.stack.notices.contains { $0.message == "已标为已看" }, !resetAfterPress)
    }
  }

  func testDetailFavoriteNoticeStaysOnThePageThatWasLeft() async throws {
    enum Exit { case stay, push, pop, pushAndReturn }
    for exit in [Exit.stay, .push, .pop, .pushAndReturn] {
      backend.reset()
      let api = makeService(playback: false, subscribe: false)
      _ = try await makeModel(api)
      backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"电影","played":false}"#
      let media = MediaInfo(tmdb_id: 11, source: "themoviedb", title: "电影", type: "电影")
      let page = DetailPage(api, media, itemID: "m1")
      let window = try show(page.controller)
      defer {
        page.close()
        window.close()
      }
      let favorites = api.sessionScope.favorites
      try await waitUntil { favorites.status(of: self.local("m1")) == .known(false) && page.labels.last == "标为已看" }
      // 状态读到后，等按钮从转圈换成可以按。
      try await Task.sleep(for: .milliseconds(100))
      let gate = backend.holdNext("/favorite")
      page.presses.send()
      try await waitUntil { self.backend.requests("/favorite").count == 1 }
      if exit == .push || exit == .pushAndReturn {
        page.navigation.push(MediaInfo(tmdb_id: 12, source: "themoviedb", title: "另一部", type: "电影"))
      }
      if exit == .pop || exit == .pushAndReturn { page.navigation.path.removeLast() }
      gate.signal()
      try await waitUntil { favorites.status(of: self.local("m1")) == .known(true) }
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertEqual(page.notifications.stack.notices.contains { $0.message == "已收藏" }, exit == .stay, "\(exit)")
    }
  }

  private struct SplitSeasonPage: View {
    let marks: ManualWatchMarks
    let target: WatchMarkTarget
    let hero: WatchMarkInteraction
    let media: MediaInfo
    let probe: WatchButtonProbe

    var body: some View {
      VStack {
        WatchMarkButton(marks: marks, target: target, compact: true, sharedInteraction: hero)
        probe.observe(MediaDetailEpisodesView(
          media: media, tmdbID: 10, subscriptionSeasons: nil, playback: nil, initialSeason: 1,
          seriesSource: .known(target.item), separateSeason: hero.separateSeason(for: target),
          allowsRequests: true, isContentVisible: true, showsHeader: true, onExpand: { _ in }))
      }
    }
  }

  func testSplitLibraryKeepsSeasonActionOnAShortSingleSeasonShelf() async throws {
    let api = makeService(playback: false, subscribe: false)
    _ = try await makeModel(api)
    let second = #"{"item_id":"s1-2","item_type":"Season","season_number":2,"series_id":"s1"}"#
    backend.seasonsOverride = "[\(Self.seasonOne),\(second)]"
    backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
    let marks = api.sessionScope.watchMarks
    let target = try heroSeriesTarget(api)
    let hero = WatchMarkInteraction()
    let media = try seriesDetail([1], count: 1)
    XCTAssertFalse(MediaDetailEpisodeSeasons.canExpand(seasons: media.season_info ?? [], loadedEpisodeCount: 8))
    let probe = WatchButtonProbe()
    let page = SplitSeasonPage(marks: marks, target: target, hero: hero, media: media, probe: probe)
    let host = UIHostingController(rootView: page
      .environmentObject(api)
      .environmentObject(NotificationManager(manager: api.fixtureManager))
      .environmentObject(ImageNavigationCoordinator(apiService: api))
      .environment(\.scenePhase, .active))
    let window = try show(host)
    defer { window.close() }
    try await waitUntil { probe.label == "本季，标为已看" }
    XCTAssertEqual(hero.loaded?.detail.kind, .series)
    let season = try XCTUnwrap(hero.separateSeason(for: target))
    XCTAssertEqual(backend.requests("/seasons").count, 1)
    probe.labels.removeAll()
    let gate = backend.holdNext("/played")
    defer { gate.signal() }
    probe.presses.send()
    try await waitUntil { !self.backend.requests("/played").isEmpty }
    XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["item_id"] as? String }, ["s1-1"])
    // 保存后首屏和剧集栏一起刷新。目录暂不可读时，剧集栏原位保留重试入口。
    backend.failingPaths = ["/seasons"]
    gate.signal()
    try await waitUntil { hero.refresh > 0 && !hero.busy }
    XCTAssertNil(hero.loaded)
    XCTAssertEqual(hero.separateSeason(for: target), season)
    try await waitUntil { probe.label == "重新读取观看状态" }
    XCTAssertFalse(probe.labels.contains(nil))
    backend.failingPaths = []
    backend.detailByID["s1-1"] = Self.seasonDetail.replacingOccurrences(of: "false", with: "true")
    probe.presses.send()
    try await waitUntil { probe.label == "本季，标为未看" }
    XCTAssertEqual(backend.requests("/played").count, 1)
    let old = try await marks.read(season)
    backend.seasonsOverride = "[\(second)]"
    do { try await marks.save(old, played: true); XCTFail("季已移除，不能改写整剧") }
    catch APIError.requestRejected {}
    XCTAssertEqual(backend.requests("/played").count, 1)
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    api.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { hero.loaded?.detail.kind == .season }
    XCTAssertNil(hero.separateSeason(for: target))
    try await waitUntil { probe.label == nil }
  }

  func testSplitSeasonRecoversAfterReimportWithoutRedirectingTheOldPress() async throws {
    let second = #"{"item_id":"s1-2","item_type":"Season","season_number":2,"series_id":"s1"}"#
    let replacement = #"{"item_id":"new","item_type":"Season","season_number":1,"series_id":"s1"}"#
    for oldStillReadable in [true, false] {
      backend.reset()
      let api = makeService(playback: false, subscribe: false)
      _ = try await makeModel(api)
      let marks = api.sessionScope.watchMarks
      backend.seasonsOverride = "[\(Self.seasonOne),\(second)]"
      backend.detailByID = ["s1": Self.seriesInfo, "s1-1": Self.seasonDetail]
      let hero = try await marks.read(heroSeriesTarget(api))
      let season = try XCTUnwrap(hero.separateSeason)
      let state = WatchMarkInteraction()
      state.select(season)
      await state.load(season, using: marks, revision: state.refresh)
      let old = state.action(for: season, using: marks)
      XCTAssertEqual(old.accessibilityLabel, "本季，标为已看")

      backend.seasonsOverride = "[\(replacement),\(second)]"
      backend.detailByID["new"] =
        #"{"item_id":"new","item_type":"Season","title":"第一季","series_id":"s1","season_number":1,"played":true}"#
      if !oldStillReadable {
        backend.detailByID["s1-1"] = nil
        backend.missing = ["s1-1"]
      }
      old.perform()
      try await waitUntil { state.problem != nil }
      XCTAssertTrue(backend.requests("/played").isEmpty)
      state.problem = nil
      // 重入库期间可能暂时缺季。保留原按钮，不能扩大到整剧。
      if !oldStillReadable { backend.seasonsOverride = "[\(second)]" }
      await state.load(season, using: marks, revision: state.refresh)
      if !oldStillReadable {
        let retry = state.action(for: season, using: marks)
        XCTAssertEqual(retry.icon, AppSymbol.retry)
        backend.seasonsOverride = "[\(replacement),\(second)]"
        retry.perform()
        try await waitUntil { !state.busy }
      }
      XCTAssertEqual(state.loaded?.itemID, "new")
      let fresh = state.action(for: season, using: marks)
      XCTAssertEqual(fresh.accessibilityLabel, "本季，标为未看")
      guard state.loaded?.itemID == "new" else { continue }
      old.perform()
      XCTAssertFalse(state.busy)
      XCTAssertTrue(backend.requests("/played").isEmpty)
      fresh.perform()
      try await waitUntil { !state.busy || state.problem != nil }
      let writes = backend.requests("/played")
      XCTAssertEqual(writes.count, 1)
      XCTAssertEqual(writes.first?.body?["item_id"] as? String, "new")
      XCTAssertEqual(writes.first?.body?["played"] as? Bool, false)
    }
  }

  func testOnlySeasonIsMarkedFromTheHeroButStaysInTheExpandedPage() async throws {
    backend.seasonsOverride = "[\(Self.seasonOne)]"
    backend.detailOverride =
      #"{"item_id":"s1-1","item_type":"Season","title":"第一季","series_id":"s1","season_number":1,"played":false}"#
    for (seasons, expanded, shows) in [([1], false, false), ([1, 2], false, true), ([1], true, true)] {
      let api = makeService(playback: false, subscribe: false)
      _ = try await makeModel(api)
      let media = try seriesDetail(seasons, count: seasons.count)
      let source = SubscribeSeasonRequest.FavoriteSeries.known(local("s1"))
      let probe = WatchButtonProbe()
      let content: AnyView = expanded
        ? AnyView(MediaEpisodeGridView(
          request: .init(mediaInfo: media, tmdbID: 10, initialSeason: 1, initialEpisodeGroup: nil,
            initialEpisodeOffset: nil, seriesSource: source),
          imageLifecycle: PageImageLifecycle(), allowsRequests: true))
        : AnyView(MediaDetailEpisodesView(
          media: media, tmdbID: 10, subscriptionSeasons: nil, playback: nil, initialSeason: 1, seriesSource: source,
          allowsRequests: true, isContentVisible: true, showsHeader: true, onExpand: { _ in }))
      let host = UIHostingController(rootView: probe.observe(content)
        .environmentObject(api)
        .environmentObject(NotificationManager(manager: api.fixtureManager))
        .environmentObject(ImageNavigationCoordinator(apiService: api))
        .environment(\.scenePhase, .active))
      let window = try show(host)
      defer { window.close() }
      if shows {
        try await waitUntil { probe.label == "本季，标为已看" }
      } else {
        try await waitUntil { !self.backend.requests("/api/v1/tmdb/10/1").isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(probe.label)
      }
    }
  }

  func testPartialSeriesButtonMarksWatchedThenUnwatchedWithoutPresentingAnAlert() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    backend.detailOverride = """
      {"item_id":"s1","item_type":"Series","title":"分季剧","played":false,"episode_count":12,"unplayed_count":4}
      """
    let item = WatchMarkTarget(item: local("s1"), kind: .series)
    let marks = api.sessionScope.watchMarks
    let probe = WatchButtonProbe()
    var notices: [String] = []
    let button = probe.observe(WatchMarkButton(marks: marks, target: item, compact: true, prepareSave: { { notices.append($0) } }))
      .environment(\.scenePhase, .active)
    let host = UIHostingController(rootView: button)
    let window = try show(host)
    defer { window.close() }
    try await waitUntil { window.focus.focusedItem != nil && probe.label == "整剧，标为已看" }
    let hold = backend.holdNext("/played")
    probe.presses.send()
    probe.presses.send()
    try await waitUntil { self.backend.requests("/played").count == 1 && probe.label == "整剧，正在保存观看状态" }
    XCTAssertNil(host.presentedViewController)
    XCTAssertEqual(backend.requests("/played").first?.body?["played"] as? Bool, true)
    backend.detailOverride = """
      {"item_id":"s1","item_type":"Series","title":"分季剧","played":true,"episode_count":12,"unplayed_count":0}
      """
    let refresh = backend.holdNext("/detail")
    hold.signal()
    try await waitUntil { self.backend.requests("/detail").count == 3 && probe.label == "整剧，正在读取观看状态" }
    probe.presses.send()
    refresh.signal()
    try await waitUntil { probe.label == "整剧，标为未看" }
    XCTAssertEqual(backend.requests("/played").count, 1)
    probe.presses.send()
    try await waitUntil { self.backend.requests("/played").count == 2 }
    XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["item_id"] as? String }, ["s1", "s1"])
    XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["played"] as? Bool }, [true, false])
    XCTAssertNil(host.presentedViewController)
    try await waitUntil { notices == ["整剧已标为已看", "整剧已标为未看"] }
  }

  func testManualCardKindAndMovieHeaderUseLibraryIdentity() async throws {
    let api = makeService()
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    let server = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    let media = MediaServerPlayItem(id: "rendering", title: "追剧", type: "电视剧", server_type: .local,
      item_id: FlexibleString("e21"))
    let card = LibraryCardFocus(item: media, server: server.name, origin: server.destination)
    XCTAssertEqual(WatchMarkTarget.card(card, continuing: true)?.kind, .episode)
    XCTAssertEqual(WatchMarkTarget.card(card, continuing: true)?.item.itemID, "e21")
    XCTAssertEqual(WatchMarkTarget.card(card, continuing: false)?.kind, .unspecifiedTV)
    let jump = LibraryJumpSnapshot(server: server.name, serverType: .local, itemID: "m1", appLink: nil,
      isConfirmedByNavigation: true)
    let model = MediaDetailViewModel(detail: MediaInfo(tmdb_id: 31, title: "测试", type: "电影"),
      apiService: api, libraryJumpSnapshot: jump)
    let target = try XCTUnwrap(model.watchMarkTarget)
    XCTAssertEqual(target.item.itemID, "m1")
    XCTAssertEqual(target.kind, .movie)
    let probe = WatchButtonProbe()
    backend.detailOverride = #"{"item_id":"m1","item_type":"Movie","title":"测试","played":true,"tmdb_id":"31"}"#
    let button = probe.observe(WatchMarkButton(marks: api.sessionScope.watchMarks, target: target, compact: true))
      .environment(\.scenePhase, .active)
    let window = try show(UIHostingController(rootView: button))
    defer { window.close() }
    try await waitUntil { window.focus.focusedItem != nil && probe.label == "标为未看" }
    probe.presses.send()
    probe.presses.send()
    try await waitUntil { !self.backend.requests("/played").isEmpty }
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertEqual(backend.requests("/played").first?.body?["played"] as? Bool, false)
    XCTAssertEqual(backend.requests("/played").first?.body?["item_id"] as? String, "m1")
  }

  func testIndependentVideoUsesOriginalFavoriteAndWatchMarkID() async throws {
    let api = makeService(playback: false)
    _ = try await makeModel(api)
    let coordinator = api.sessionScope.playbackCoordinator
    let server = try XCTUnwrap(coordinator.favoriteCatalog?.server(named: "家里"))
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    backend.listOverride = #"[{"server":"家里","server_type":"emby","item_id":"v1","item_type":"Video","title":"短片","type":"电影"}]"#
    backend.detailOverride = #"{"item_id":"v1","item_type":"Video","title":"短片","played":false}"#
    let page = try await api.fetchFavorites(count: 48)
    let card = MediaServerPlayItem(try XCTUnwrap(page.items.first))
    let focus = LibraryCardFocus(item: card, server: server.name, origin: server.destination)
    let item = try XCTUnwrap(focus.favoriteTarget(using: api))
    XCTAssertEqual(card.playbackKind, .video)
    XCTAssertEqual(item.itemID, "v1")
    try await api.setFavorite(true, for: item, card: card) {}
    let body = try XCTUnwrap(backend.requests("/favorite").last?.body)
    XCTAssertEqual(body["item_type"] as? String, "Video")
    XCTAssertEqual(body["item_id"] as? String, "v1")
    XCTAssertNil(body["media_type"])

    let marks = api.sessionScope.watchMarks
    let target = try XCTUnwrap(WatchMarkTarget.card(focus, continuing: false))
    let preview = try await marks.read(target)
    XCTAssertNil(preview.change.tmdbID)
    try await marks.save(preview, played: true)
    XCTAssertEqual(backend.requests("/played").last?.body?["item_id"] as? String, "v1")
    backend.detailOverride = #"{"item_id":"v1","item_type":"Movie","title":"短片","played":false}"#
    do {
      try await marks.save(preview, played: true)
      XCTFail("已变为电影的同号条目不能继续标记")
    } catch {}
    XCTAssertEqual(backend.requests("/played").count, 1)
  }

  func testManualMarksUseSingleParentIDAndAcceptUnwatchedReceipt() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = WatchMarkTarget(item: local("season2"), kind: .season, parent: "s1", season: 2)
    var changes = [WatchStateChange]()
    let token = api.sessionScope.playbackCoordinator.watchStateUpdates.sink { changes.append($0) }
    defer { token.cancel() }
    for value in [true, false] {
      backend.detailOverride = """
        {"success":true,"data":{"item_id":"season2","title":"第二季","series_id":"s1","item_type":"Season",
        "season_number":2,"episode_count":12,"played":\(!value)}}
        """
      let preview = try await marks.read(target)
      try await marks.save(preview, played: value)
      let body = try XCTUnwrap(backend.requests("/played").last?.body)
      XCTAssertEqual(Set(body.keys), ["server", "item_id", "played"])
      XCTAssertEqual(body["server"] as? String, PlaybackServer.localName)
      XCTAssertEqual(body["item_id"] as? String, "season2")
      XCTAssertEqual(body["played"] as? Bool, value)
      XCTAssertEqual(changes.last?.itemIDs, ["season2", "s1"])
      XCTAssertEqual(changes.last?.serverName, PlaybackServer.localName)
    }
    XCTAssertEqual(backend.requests("/played").count, 2)
    XCTAssertEqual(changes.count, 2)
    XCTAssertTrue(backend.requests("/season-episodes").isEmpty)
    XCTAssertTrue(backend.requests("/account-bindings").isEmpty)
  }

  func testManualMarkRefusesChangedScopeAndUnknownResults() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = WatchMarkTarget(item: local("s1"), kind: .series)
    let show = #"{"item_id":"s1","title":"剧","item_type":"Series","episode_count":10,"played":false}"#
    backend.detailOverride = show
    let preview = try await marks.read(target)
    for changed in [show.replacingOccurrences(of: "10", with: "12"),
      show.replacingOccurrences(of: "false", with: "true"),
      show.replacingOccurrences(of: "false", with: "null"),
      show.replacingOccurrences(of: "Series", with: "Season")] {
      backend.detailOverride = changed
      do { try await marks.save(preview, played: true); XCTFail("不应接受过期确认") } catch {}
    }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    backend.detailOverride = show
    for receipt in [#"{"success":true,"data":false}"#, #"{"success":false,"data":true}"#, #"{"success":true}"#, "{}"] {
      backend.writeOverride = receipt
      do { try await marks.save(preview, played: true); XCTFail(receipt) } catch {}
    }
    XCTAssertEqual(backend.requests("/played").count, 4)
  }

  func testManualMarkPlexBindingAndReentry() async throws {
    backend.serverType = "plex"
    let api = makeService(edition: "lite")
    _ = try await makeModel(api)
    let marks = api.sessionScope.watchMarks
    let target = WatchMarkTarget(item: try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "/library/metadata/51")), kind: .episode)
    backend.detailOverride = #"{"item_id":"51","item_type":"Episode","title":"第 1 集","series_id":"31","played":false}"#
    let binding = #"[{"server":"家里","server_type":"plex","status":"bound","remote_username":"viewer","updated_at":1}]"#
    backend.markBindings = binding
    let preview = try await marks.read(target)
    for changed in ["[]", binding.replacingOccurrences(of: "viewer", with: "another"),
      binding.replacingOccurrences(of: "bound", with: "invalid"), binding.replacingOccurrences(of: ":1", with: ":2")] {
      backend.markBindings = changed
      do { try await marks.save(preview, played: true); XCTFail(changed) } catch {}
    }
    XCTAssertTrue(backend.requests("/played").isEmpty)
    backend.markBindings = binding
    let hold = backend.holdNext("/played")
    let saving = Task { try await marks.save(preview, played: true) }
    try await waitUntil { !self.backend.requests("/played").isEmpty }
    do { try await marks.save(preview, played: true); XCTFail("不应重复写入") } catch {}
    hold.signal()
    try await saving.value
    XCTAssertEqual(backend.requests("/played").count, 1)
    XCTAssertEqual(backend.requests("/played").first?.body?["item_id"] as? String, "51")
  }

  // MARK: - 接口

  func testFavoritesFromV340AreAvailableOnBothEditions() {
    XCTAssertTrue(makeService().canUseFavorites)
    XCTAssertTrue(makeService(version: "v3.4.0-1").canUseFavorites)
    XCTAssertFalse(makeService(version: "v3.3.10").canUseFavorites, "v3.3.10 已有收藏接口，但还没有本地媒体库")
    XCTAssertTrue(makeService(edition: "lite").canUseFavorites)
    XCTAssertFalse(makeService(version: nil).canUseFavorites)
  }

  func testListKeepsUsableItemsAndReadsEachLevel() async throws {
    let service = makeService()
    backend.listOverride = """
      [{"server":"MoviePilot Local","item_id":"m1","item_type":"Movie","type":"电影","title":"电影","year":2024,"played":true},
       {"server":"MoviePilot Local","item_id":"s1","item_type":"Series","type":"电视剧","title":"剧","unplayed_count":3},
       {"server":"MoviePilot Local","item_id":"q1","item_type":"Season","title":"第 2 季"},{"title":"没有编号"},
       {"server":"MoviePilot Local","item_id":"e1","item_type":"Episode","title":"集名","subtitle":"剧 · S01E02"},
       {"server":"MoviePilot Local","item_id":"a1","item_type":"MusicAlbum","title":"专辑"}]
      """
    _ = try await makeModel(service)
    let page = try await service.fetchFavorites(count: 48)
    XCTAssertEqual(page.items.map(\.kind), [.movie, .series, .season, .episode, .other])
    XCTAssertEqual(page.items.map(\.target.itemID), ["m1", "s1", "q1", "e1", "a1"])
    XCTAssertEqual(page.items[0].year, "2024")
    XCTAssertEqual(page.items[0].watchText, "已看")
    XCTAssertEqual(page.items[3].subtitle, "剧 · S01E02")
    XCTAssertFalse(page.isFull)
    XCTAssertNil(backend.requests("/favorites").first?.query["server"])
  }

  func testTVServerSelectionIsSharedAcrossAccountsAndScopesFavorites() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let api = makeService(defaults: defaults)
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["家里"])))
    let restored = makeService(defaults: defaults)
    let other = makeService(defaults: defaults, userID: 32)
    XCTAssertEqual(other.accountData.mediaServerSelection, .only(["家里"]))
    XCTAssertEqual(restored.accountData.mediaServerSelection, .only(["家里"]))
    let model = try await makeModel(restored)
    backend.listOverride = """
      [{"server":"家里","server_type":"emby","item_id":"42","item_type":"Series","title":"同名剧"},
       {"server":"MoviePilot Local","server_type":"local","item_id":"42","item_type":"Series","title":"同名剧"}]
      """
    model.loadInitialData()
    try await waitUntil { !model.paginator.isFirstLoading }
    XCTAssertEqual(model.paginator.items.map(\.target.server), ["家里"])
    XCTAssertEqual(backend.requests("/favorites").map { $0.query["server"] }, ["家里"])
    XCTAssertFalse(restored.canFavorite(local("42")))
    XCTAssertTrue(restored.accountData.setMediaServerSelection(.only(["家里", PlaybackServer.localName])))
    try await waitUntil { model.paginator.items.map(\.target.server) == ["家里", PlaybackServer.localName] }
    XCTAssertEqual(backend.requests("/clients").count, 1, "收藏页复用完整名单，不等首页先刷新")
    let first = try await restored.fetchFavorites(count: 2)
    let result = try await restored.fetchFavorites(cursor: first.next, count: 2)
    XCTAssertEqual(result.items.map(\.target.server), ["家里", PlaybackServer.localName])
    let reads = backend.requests("/favorites").filter { $0.query["page"] == "2" }
    XCTAssertEqual(Set(reads.compactMap { $0.query["server"] }), ["家里", PlaybackServer.localName])
    XCTAssertTrue(restored.accountData.setMediaServerSelection(.disabled))
    XCTAssertFalse(restored.canFavorite(try XCTUnwrap(result.items.first?.target)))
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertEqual(makeService(defaults: defaults, userID: 32).accountData.mediaServerSelection, .disabled)
    XCTAssertTrue(other.accountData.setMediaServerSelection(.all))
    XCTAssertEqual(restored.accountData.mediaServerSelection, .all)
  }

  func testSelectionWaitsForCompleteAdminListBeforeDisablingAnExternalServer() async throws {
    let api = makeService(admin: true)
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    let model = SystemViewModel(apiService: api)
    backend.failingPaths = ["/clients"]
    await model.loadMediaServerOptions()
    guard case .failed = model.mediaServerState else { return XCTFail("名单不完整时需要允许重试") }
    XCTAssertFalse(model.setMediaServer("家里", enabled: false))
    XCTAssertEqual(model.mediaServerSelection, .all)
    backend.failingPaths = []
    await model.loadMediaServerOptions()
    XCTAssertTrue(model.setMediaServer("家里", enabled: false))
    XCTAssertEqual(model.mediaServerSelection, .excluding(["家里"]))
  }

  func testRemovingAcrossServersKeepsIndependentFavoritePagePositions() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    let servers = (1...12).map { "服\($0)" }
    backend.serverNames = servers
    backend.favorites = servers.flatMap { name in
      (1...(name == "服1" ? 17 : 4)).map { "\(name)-\($0)" }
    }
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(Set(servers))))
    let model = try await makeModel(api)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.count, 52)
    for item in model.paginator.items.filter({ ["服2", "服3"].contains($0.target.server) }).prefix(5) {
      let problem = await model.removeFavorite(item)
      XCTAssertNil(problem)
    }
    for _ in 0..<5 where model.paginator.hasMore { await model.paginator.loadMore() }
    XCTAssertFalse(model.paginator.hasMore)
    XCTAssertEqual(Set(model.paginator.items.map(\.target.itemID)), Set(backend.favorites))
    XCTAssertEqual(model.paginator.items.count, backend.favorites.count)
    let pages = backend.requests("/favorites").filter { $0.query["server"] == "服1" }
    XCTAssertEqual(pages.compactMap { $0.query["page"] }, ["1", "2", "3", "4", "5"])
  }

  func testEmptyFavoriteServersAreReadOnlyOncePerRound() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.serverNames = (1...12).map { "服\($0)" }
    backend.favorites = (1...48).map { "服1-\($0)" }
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(Set(backend.serverNames))))
    let model = try await makeModel(api)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 4 }
    for _ in 0..<13 where model.paginator.hasMore { await model.paginator.loadMore() }
    XCTAssertFalse(model.paginator.hasMore)
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
    XCTAssertEqual(backend.requests("/favorites").count, 24)
    backend.favorites.append("服2-new")
    model.refresh()
    try await waitUntil { model.paginator.items.count == 49 }
    XCTAssertEqual(backend.requests("/favorites").count, 48)
  }

  func testRemovingAServerReloadsFavoritesOnceAndHiddenChangesWaitForReturn() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.favorites = ["external", "local"]
    let home = HomeViewModel(apiService: api)
    await home.loadData()
    let model = try await makeModel(api)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 2 }
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["家里"])))
    try await waitUntil { model.paginator.items.map(\.target.itemID) == ["external"] }
    await model.waitForRefreshForTesting()
    XCTAssertEqual(backend.requests("/favorites").count, 2)
    model.setPageActive(false)
    XCTAssertTrue(api.accountData.setMediaServerSelection(.disabled))
    _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only([PlaybackServer.localName])))
    XCTAssertTrue(api.accountData.setMediaServerSelection(.all))
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertEqual(backend.requests("/favorites").count, 2)
    model.setPageActive(true)
    try await waitUntil { model.paginator.items.count == 2 }
    XCTAssertEqual(backend.requests("/favorites").count, 3)
    XCTAssertEqual(home.mediaLibraryServers, api.sessionScope.playbackCoordinator.favoriteServers)
    XCTAssertTrue(home.mediaLibraryServers.allSatisfy { api.canBrowseLibrary(on: $0) })
  }

  func testEmptySelectionSurvivesVersionAndEditionChangesUntilFavoritesReturn() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.favorites = ["external", "local"]
    let model = try await makeModel(api)
    model.setPageActive(true)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.count, 2)
    for unavailable: Set<String> in [[], ["暂不可用"]] {
      model.setPageActive(false)
      XCTAssertTrue(api.accountData.setMediaServerSelection(.only(unavailable)))
      _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
      api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.1", APP_EDITION: "lite")
      api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
      XCTAssertFalse(model.paginator.isRetired)
      XCTAssertTrue(model.paginator.items.isEmpty)
      XCTAssertTrue(api.accountData.setMediaServerSelection(.all))
      model.setPageActive(true)
      await model.waitForRefreshForTesting()
      XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
    }
    XCTAssertEqual(backend.requests("/favorites").count, 3)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.9")
    XCTAssertTrue(model.paginator.isRetired)
  }

  func testFavoritesIncludeRecoveredServerWhenAnotherWasAlwaysAvailable() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.serverNames = ["A"]
    backend.favorites = ["A-1", "B-2", "C-3"]
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["A", "B"])))
    let model = try await makeModel(api)
    model.setPageActive(true)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["A-1"])
    XCTAssertFalse(model.paginator.hasMore)
    let coordinator = api.sessionScope.playbackCoordinator
    backend.serverNames = ["A", "C"]
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(backend.requests("/favorites").count, 1)
    backend.serverNames = ["A", "B", "C"]
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["A-1", "B-2"])
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(backend.requests("/favorites").compactMap { $0.query["server"] }.sorted(), ["A", "A", "B"])
  }

  func testExcludingOneServerUsesNewerSettingsListForFavoritesAndPaging() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.serverNames = ["A"]
    let home = HomeViewModel(apiService: api)
    await home.loadData()
    XCTAssertEqual(home.mediaLibraryServers.map(\.name), ["A"])
    backend.serverNames = ["A", "B", "C"]
    backend.favorites = ["A-old", "C-1"] + (1...25).map { "B-\($0)" }
    let settings = SystemViewModel(apiService: api)
    await settings.loadMediaServerOptions()
    XCTAssertTrue(settings.setMediaServer("A", enabled: false))
    XCTAssertEqual(home.mediaLibraryServers.map(\.name), ["B", "C"])
    let model = MediaFavoritesViewModel(apiService: api)
    model.loadInitialData()
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.count, 25)
    XCTAssertTrue(model.paginator.hasMore)
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.count, 26)
    XCTAssertFalse(model.paginator.hasMore)
    let requests = backend.requests("/favorites")
    XCTAssertEqual(requests.compactMap { $0.query["server"] }.sorted(), ["B", "B", "C"])
    XCTAssertTrue(requests.allSatisfy { $0.query["count"] == "24" })
    XCTAssertEqual(backend.requests("/clients").count, 2, "改选后复用设置页刚核实的名单")
  }

  func testRecoveredFavoriteOpensLibraryDetailWithoutHomeRowPolling() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let api = makeService(defaults: defaults)
    let preferences = LibraryMoviePreferences.shared
    let oldPreference = preferences.opensLibraryDetail
    preferences.opensLibraryDetail = true
    defer { preferences.opensLibraryDetail = oldPreference }
    XCTAssertTrue(api.accountData.setBool(false, for: .showContinueWatching))
    XCTAssertTrue(api.accountData.setBool(false, for: .showLatestMedia))
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["A", "B"])))
    backend.serverNames = ["A"]
    backend.favorites = ["A-1", "B-2"]
    let home = HomeViewModel(apiService: api)
    await home.loadData()
    XCTAssertEqual(home.mediaLibraryServers.map(\.name), ["A"])
    let coordinator = api.sessionScope.playbackCoordinator
    XCTAssertEqual(coordinator.favoriteCatalog?.hasExcludedServers, false)
    let model = MediaFavoritesViewModel(apiService: api)
    model.setPageActive(true)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["A-1"])
    backend.serverNames = ["A", "B"]
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    await model.waitForRefreshForTesting()
    let item = try XCTUnwrap(model.paginator.items.first { $0.target.server == "B" })
    let source = try XCTUnwrap(home.favoriteSource(for: item))
    XCTAssertEqual(source.destination, item.target.destination)
    let navigation = ImageNavigationCoordinator(apiService: api)
    defer { navigation.retire() }
    navigation.setStackPresentation(isSelected: true, scenePhase: .active)
    let library = MediaLibrary(server: source, info: .favorites)
    navigation.push(MediaLibraryBrowseRequest(library: library))
    let token = navigation.sourceToken()
    let action = MediaActionSource(coordinator: navigation, token: token)
    let route = await home.cardDestination(for: MediaServerPlayItem(item), server: source.name,
      origin: source.destination, using: MediaActionHandler(apiService: api), source: action, library: library)
    guard case .libraryMovie(let movie) = route else { return XCTFail("恢复的收藏应能进入媒体库详情") }
    XCTAssertTrue(navigation.isCurrent(token))
    let entry = navigation.push(movie)
    XCTAssertEqual(navigation.topEntryID, entry.id)
    XCTAssertEqual(movie.server, source)
    XCTAssertEqual(movie.itemID, "B-2")
    XCTAssertTrue(backend.requests("/latest").isEmpty)
    XCTAssertTrue(backend.requests("/playing").isEmpty)
    backend.serverNames = ["A"]
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    XCTAssertNil(home.favoriteSource(for: item))
    backend.serverNames = ["A", "B"]
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    await model.waitForRefreshForTesting()
    XCTAssertNil(home.favoriteSource(for: item), "同名服务器不能接管旧卡片")
    let replacement = try XCTUnwrap(model.paginator.items.first { $0.target.server == "B" })
    XCTAssertNotNil(home.favoriteSource(for: replacement))
  }

  func testServerRecoveryDuringFirstFavoritesRequestDoesNotEndPaginationEarly() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.serverNames = ["A"]
    backend.favorites = ["A-1", "B-2"]
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["A", "B"])))
    let model = try await makeModel(api)
    let gate = backend.holdNext("/favorites")
    defer { gate.signal() }
    model.loadInitialData()
    try await waitUntil { self.backend.requests("/favorites").count == 1 }
    backend.serverNames = ["A", "B"]
    _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    gate.signal()
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["A-1", "B-2"])
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testSelectedServerCanReturnWhileFavoritesStayOpen() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.favorites = ["local"]
    backend.hasLocalAccess = false
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only([PlaybackServer.localName])))
    let model = try await makeModel(api)
    model.setPageActive(true)
    await model.waitForRefreshForTesting()
    XCTAssertFalse(model.paginator.isRetired)
    XCTAssertTrue(backend.requests("/favorites").isEmpty)
    backend.hasLocalAccess = true
    _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["local"])
    XCTAssertEqual(backend.requests("/favorites").count, 1)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    await model.waitForRefreshForTesting()
    XCTAssertTrue(model.paginator.items.isEmpty)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    await model.waitForRefreshForTesting()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["local"])
    XCTAssertEqual(backend.requests("/favorites").count, 2)
  }

  func testRestoringSelectionRebindsLocalSeriesAndSeasonWithoutHomeRefresh() async throws {
    let api = makeService(playback: false)
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    let coordinator = api.sessionScope.playbackCoordinator
    let favorites = api.sessionScope.favorites
    let catalog = try await coordinator.playbackServerCatalog()
    let original = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    let external = try XCTUnwrap(catalog.server(named: "家里"))
    let media = MediaInfo(tmdb_id: 10, source: "themoviedb", title: "测试", type: "电视剧")
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["家里"])))
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only([PlaybackServer.localName, "家里"])))
    let current = try XCTUnwrap(coordinator.selectedServerCatalog?.server(named: PlaybackServer.localName))
    XCTAssertNotEqual(original.destination, current.destination)
    XCTAssertEqual(coordinator.selectedServerCatalog?.server(named: "家里")?.destination, external.destination)
    XCTAssertEqual(backend.requests("/clients").count, 1)
    let invalid = await favorites.resolve(FavoriteChild(series: try XCTUnwrap(local("s1").bound(to: original)), season: 2))
    XCTAssertNil(invalid)
    XCTAssertTrue(api.accountData.setMediaServerSelection(.disabled))
    api.mediaServerConfigCache.invalidateAll()
    XCTAssertTrue(api.accountData.setMediaServerSelection(.all))
    let parent = await favorites.favoriteSeries(for: media)
    XCTAssertEqual(parent?.destination, coordinator.favoriteCatalog?.server(named: PlaybackServer.localName)?.destination)
    XCTAssertNotNil(parent?.destination)
    XCTAssertEqual(parent?.serverType, .local)
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["家里"])))
    api.mediaServerConfigCache.invalidateAll()
    XCTAssertTrue(api.accountData.setMediaServerSelection(.all))
    let child = await favorites.resolve(FavoriteChild(series: local("s1"), season: 2))
    XCTAssertEqual(child?.target, local("s1-2"))
    XCTAssertEqual(backend.requests("/clients").count, 3)
  }

  func testFinishedServerReconcilesRemovedFavoriteWhileOtherHasMore() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    backend.serverNames = ["A", "B"]
    backend.favorites = (1...30).map { "A-\($0)" } + ["B-old"]
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["A", "B"])))
    let model = try await makeModel(api)
    model.loadInitialData()
    await model.waitForRefreshForTesting()
    let item = try XCTUnwrap(model.paginator.items.last?.target)
    XCTAssertEqual(item.server, "B")
    backend.favorites.removeLast()
    model.refresh()
    await model.waitForRefreshForTesting()
    XCTAssertTrue(model.paginator.hasMore)
    XCTAssertEqual(model.paginator.items.count, 24)
    XCTAssertEqual(api.sessionScope.favorites.status(of: item), .known(false))
  }

  func testMixedFavoritesPreserveServerWhenRemovingANameCollision() async throws {
    let service = makeService()
    let model = try await makeModel(service)
    backend.listOverride = """
      [{"server":"家里","server_type":"emby","item_id":"42","item_type":"Series","title":"同名剧"},
       {"server":"MoviePilot Local","server_type":"local","item_id":"42","item_type":"Series","title":"同名剧"},
       {"server":"家里","server_type":"emby","item_id":"42","item_type":"Series","title":"同名剧"}]
      """
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 2 }
    let emby = try XCTUnwrap(model.paginator.items.first)
    let target = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "42"))
    XCTAssertEqual(emby.target, target)
    XCTAssertNotEqual(emby.id, local("42").gridID)
    XCTAssertEqual(MediaServerPlayItem(emby).serverType, .emby)
    XCTAssertEqual(MediaServerPlayItem(emby).playbackKind, .series)
    XCTAssertEqual(MediaServerPlayItem(emby).playbackItemID, "42")
    let problem = await model.removeFavorite(emby)
    XCTAssertNil(problem)
    XCTAssertEqual(model.paginator.items.map(\.target), [local("42")])
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("42")), .known(true))
    XCTAssertEqual(service.sessionScope.favorites.status(of: target), .known(false))
    let body = try XCTUnwrap(backend.requests("/favorite").last?.body)
    XCTAssertEqual(body["server"] as? String, "家里")
    XCTAssertEqual(body["item_id"] as? String, "42")
    XCTAssertEqual(body["favorite"] as? Bool, false)
    XCTAssertNil(backend.requests("/favorites").first?.query["server"])
  }

  func testEmbyCardMenuAndEpisodeUseServerItemIDsOnLite() async throws {
    let service = makeService(edition: "lite")
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let emby = try XCTUnwrap(catalog.browsableServers.first { $0.name == "家里" })
    let card = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data("""
      {"id":"display","item_id":"e2","server":"家里","type":"电视剧","item_type":"Episode",
       "server_type":"emby","title":"第二集","year":2026,"favorite":false}
      """.utf8))
    let focus = LibraryCardFocus(item: card, server: "家里", origin: emby.destination)
    let target = try XCTUnwrap(focus.favoriteTarget(using: service))
    XCTAssertEqual(target.itemID, "e2")
    XCTAssertEqual(focus.item.favorite, false)
    XCTAssertNil(card.favoriteTarget(on: "别的服务器"))
    await focus.prepareFavorite(using: service)
    XCTAssertTrue(backend.requests("/favorites/status").isEmpty)
    let favorites = service.sessionScope.favorites
    let action = try XCTUnwrap(favorites.presentation(of: target, listed: focus.item.favorite))
    XCTAssertEqual(action.target, true)
    let problem = await favorites.perform(action, on: target, card: card)
    XCTAssertNil(problem)
    let body = try XCTUnwrap(backend.requests("/favorite").last?.body)
    XCTAssertEqual(body["server"] as? String, "家里")
    XCTAssertEqual(body["item_id"] as? String, "e2")
    XCTAssertEqual(body["item_type"] as? String, "Episode")
    XCTAssertEqual(body["server_type"] as? String, "emby")
    XCTAssertEqual(body["title"] as? String, "第二集")
    XCTAssertEqual(body["year"] as? String, "2026")
    XCTAssertEqual(favorites.presentation(of: target, listed: false)?.target, false)
    await favorites.refresh(target)
    XCTAssertEqual(backend.requests("/favorites/status").last?.query["server"], "家里")
    XCTAssertEqual(favorites.status(of: target), .known(true))
    XCTAssertFalse(service.canFavorite(local("e2")))
  }

  func testContinueWatchingSavesAnEpisodeAndOnlyUsesYearSubtitlesForSnapshots() async throws {
    let service = makeService()
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let favorites = service.sessionScope.favorites
    for (id, type, subtitle) in [("e1", "电视剧", "S01E01"), ("m1", "电影", "2026")] {
      let card = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data("""
        {"item_id":"\(id)","type":"\(type)","server_type":"emby","title":"测试","subtitle":"\(subtitle)","favorite":false}
        """.utf8))
      let target = try XCTUnwrap(card.favoriteTarget(on: server.name)?.bound(to: server))
      let snapshot = card.favoriteSnapshot(continuing: true)
      let episode = snapshot.playbackKind == .episode
      XCTAssertNil(card.favoriteSnapshot(continuing: false).item_type)
      let action = try XCTUnwrap(favorites.presentation(of: target, target: episode ? "这一集" : "", listed: false))
      XCTAssertEqual(action.menuTitle(saving: false, episode: episode), id == "e1" ? "收藏这一集" : "收藏")
      let problem = await favorites.perform(action, on: target, card: snapshot)
      XCTAssertNil(problem)
      let body = try XCTUnwrap(backend.requests("/favorite").last?.body)
      XCTAssertEqual(body["year"] as? String, id == "e1" ? nil : "2026")
      if id == "e1" {
        XCTAssertEqual(body["item_type"] as? String, "Episode")
        XCTAssertEqual(favorites.presentation(of: target)?.menuTitle(saving: false, episode: true), "取消收藏这一集")
      }
    }
  }

  func testChildCardResolvesOnlyItsOwnParentEvenWhenPlaybackIsOff() async throws {
    let service = makeService(playback: false)
    backend.episodeLists = [2: [.init("e3", 3, 203)]]
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let owner = try XCTUnwrap(catalog.server(named: "家里"))
    for id in ["s1-2", "e3"] {
      var route = MediaInfo(tmdb_id: 10, source: "themoviedb", title: "分季剧", type: "电视剧")
      route.libraryCardServer = owner.name
      route.libraryCardDestination = owner.destination
      route.librarySeriesHint = .child(id)
      let model = MediaDetailViewModel(detail: route, apiService: service, allowsLibraryJump: false)
      defer { model.cancelForPop() }
      model.applyFullDetail(route)
      let pending = model.favoriteSeriesSource
      await model.waitForMediaServerCheckForTesting()
      let target = try XCTUnwrap(model.favoriteTarget)
      XCTAssertEqual(target.itemID, "s1")
      XCTAssertEqual(target.destination, owner.destination)
      XCTAssertEqual(model.favoriteSeriesSource, .known(target))
      XCTAssertNil(model.inAppPlaybackTarget)
      let other = MediaInfo(tmdb_id: 11, source: "themoviedb", title: "同名剧", type: "电视剧")
      let wrong = await service.sessionScope.favorites.favoriteSeries(for: other, source: pending)
      XCTAssertNil(wrong)
    }
    XCTAssertTrue(backend.requests("/detail").allSatisfy { $0.query["server"] == "家里" })
  }

  func testUnconfirmedParentIsNotReadAgainWhenExpandingTheShow() async throws {
    let service = makeService(playback: false)
    backend.episodeLists = [2: [.init("e3", 3, 203)]]
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let owner = try XCTUnwrap(catalog.server(named: "家里"))
    var route = MediaInfo(tmdb_id: 11, source: "themoviedb", title: "同名剧", type: "电视剧")
    route.libraryCardServer = owner.name
    route.libraryCardDestination = owner.destination
    route.librarySeriesHint = .child("e3")
    let model = MediaDetailViewModel(detail: route, apiService: service, allowsLibraryJump: false)
    defer { model.cancelForPop() }
    let gate = backend.holdNext("/detail")
    defer { gate.signal() }
    model.applyFullDetail(route)
    try await waitUntil { self.backend.requests("/detail").count == 1 }
    guard case .lookup(_, let child) = model.favoriteSeriesSource else { return XCTFail("反查中应允许展开页跟随") }
    XCTAssertEqual(child?.itemID, "e3")
    gate.signal()
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.favoriteSeriesSource, .known(nil))
    let result = await service.sessionScope.favorites.favoriteSeries(for: route, source: model.favoriteSeriesSource)
    XCTAssertNil(result)
    XCTAssertEqual(backend.requests("/detail").compactMap { $0.query["itemid"] }, ["e3", "s1"])
  }

  func testServerSpecificSeasonEpisodeAndDetailReads() async throws {
    let service = makeService()
    let model = try await makeModel(service)
    let favorites = service.sessionScope.favorites
    let show = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))
    let resolvedEpisode = await favorites.resolve(episodeChild(show))?.target
    let episode = try XCTUnwrap(resolvedEpisode)
    XCTAssertTrue(backend.requests("/seasons").isEmpty)
    XCTAssertEqual(backend.requests("/season-episodes").first?.query["server"], "家里")
    XCTAssertEqual(episode.itemID, "s1-2-3")
    try await favorites.set(true, for: episode)
    XCTAssertEqual(backend.requests("/favorite").last?.body?["server"] as? String, "家里")
    let resolvedSeason = await favorites.resolve(FavoriteChild(series: show, season: 2))?.target
    let season = try XCTUnwrap(resolvedSeason)
    XCTAssertEqual(backend.requests("/seasons").first?.query["server"], "家里")
    let item = try await model.detail(of: season)
    XCTAssertEqual(MediaServerPlayItem(seriesOf: item)?.serverType, .emby)
    let localItem = try await model.detail(of: local("s1-2"))
    XCTAssertEqual(MediaServerPlayItem(seriesOf: localItem)?.serverType, .local)
    let reads = backend.requests("/detail")
    XCTAssertEqual(reads.compactMap { $0.query["server"] }, ["家里", "家里", "家里", "MoviePilot Local"])
    XCTAssertEqual(reads.compactMap { $0.query["itemid"] }, ["s1-2-3", "s1-2-3", "s1-2", "s1-2"])
  }

  func testEpisodeUsesTheSelectedPlaybackMatchWhenServerOrderDiffers() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let show = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1")?.bound(to: server))
    let files = [
      ServerMediaItem(id: "E03", kind: .episode, seasonNumber: 2, episodeNumber: 3, externalIDs: ["tmdb": "201"], seriesID: "s1"),
      ServerMediaItem(id: "E01", kind: .episode, seasonNumber: 2, episodeNumber: 1, externalIDs: ["tmdb": "203"], seriesID: "s1"),
      ServerMediaItem(id: "other", kind: .episode, seasonNumber: 2, episodeNumber: 3, externalIDs: ["tmdb": "203"], seriesID: "s2"),
    ]
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: files)
    let choices = index.candidates(for: 203, series: 10, on: server)
    let child = FavoriteChild(series: show, season: 2, episode: .init(seriesID: 10, id: 203, listing: nil))
    let selected = try XCTUnwrap(choices.first { $0.id.itemID == "E01" })
    let target = await favorites.resolve(child.selecting(selected))?.target
    backend.episodeLists = [2: [.init("E01", 1, 203)]]
    try await favorites.set(true, for: XCTUnwrap(target))
    XCTAssertEqual(backend.requests("/favorite").last?.body?["item_id"] as? String, "E01")
    let noFile = await favorites.resolve(child)?.target
    let other = await favorites.resolve(child.selecting(try XCTUnwrap(choices.first { $0.id.itemID == "other" })))?.target
    let wrongEpisode = await favorites.resolve(child.selecting(index.candidates(for: 201, series: 10, on: server).first))?.target
    XCTAssertNil(noFile)
    XCTAssertNil(other)
    XCTAssertNil(wrongEpisode)
    XCTAssertTrue(backend.requests("/season-episodes").isEmpty, "面板没有选到合适的文件时不能改用同号集")
  }

  private func withDirectLibrary(_ body: (APIService, PlaybackServer) async throws -> Void) async throws {
    let key = PlaybackPreferences.moviePilotOnlyKey
    let saved = UserDefaults.standard.object(forKey: key)
    UserDefaults.standard.set(false, forKey: key)
    defer { UserDefaults.standard.set(saved, forKey: key) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FavoritesURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let api = makeService(admin: true, playback: true)
    let coordinator = api.sessionScope.playbackCoordinator
    let url = try XCTUnwrap(URL(string: "https://favorites-tests.local"))
    let client = EmbyClient(baseURL: url, apiKey: "key", deviceID: "device", session: session)
    coordinator.serverPoolForTesting.connectionOverrideForTesting = { _ in
      EmbyServerConnection(serverName: "家里", client: client, userID: "u1")
    }
    backend.directItems = []
    let catalog = try await coordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    XCTAssertEqual(server.access, .embyDirect)
    try await body(api, server)
  }

  private func directMovieHeader(_ api: APIService, server: PlaybackServer) -> MediaDetailViewModel {
    backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
    let card = LibraryJumpSnapshot(server: server.name, serverType: .emby, itemID: "movie",
      appLink: nil, isConfirmedByNavigation: true)
    return MediaDetailViewModel(detail: MediaInfo(tmdb_id: 31, title: "电影", type: "电影"),
      apiService: api, libraryJumpSnapshot: card)
  }

  func testDirectHeaderCanMarkOnlyAnIndependentlyVerifiedUnplayableMovie() async throws {
    try await withDirectLibrary { api, server in
      let marks = api.sessionScope.watchMarks
      let model = directMovieHeader(api, server: server)
      let target = try XCTUnwrap(model.watchMarkTarget)
      let version = #"{"Id":"disc","ItemId":"movie","Container":"iso"}"#
      let alternate = #"{"Id":"version","ItemId":"other","Container":"mkv"}"#
      func row(_ sources: String, count: Int = 1) -> String {
        """
        {"Id":"movie","Name":"电影","Type":"Movie","ProviderIds":{"Tmdb":"31"},
         "MediaSourceCount":\(count),"MediaSources":[\(sources)]}
        """
      }
      let empty = #"{"ErrorCode":"NoCompatibleStream","MediaSources":[]}"#
      backend.movieInfo = empty
      backend.detailOverride = #"{"item_id":"movie","item_type":"Movie","title":"电影","played":false,"tmdb_id":"31"}"#
      for invalid in [row(""), row(alternate), row(version, count: 2), row(version + "," + alternate),
        row(version + ",null"), row(#"{"Id":"disc"}"#)] {
        backend.directItems = [invalid]
        let reason = try await watchMarkProblem(target, using: marks)
        XCTAssertTrue(reason.contains("版本"), reason)
      }
      backend.directItems = [row(version)]
      for invalid in [#"{"ErrorCode":"NoCompatibleStream"}"#, #"{"ErrorCode":"NoCompatibleStream","MediaSources":null}"#,
        #"{"ErrorCode":"NoCompatibleStream","MediaSources":[{}]}"#, #"{"ErrorCode":"NotAllowed","MediaSources":[]}"#] {
        backend.movieInfo = invalid
        let reason = try await watchMarkProblem(target, using: marks)
        XCTAssertFalse(reason.contains("NotAllowed"), reason)
      }
      XCTAssertTrue(backend.requests("/detail").isEmpty)
      backend.movieInfo = empty
      let preview = try await marks.read(target)
      XCTAssertEqual(preview.itemID, "movie")
      XCTAssertTrue(backend.requests("/Users/u1/Items").last?.query["Fields"]?.contains("MediaSources") == true)
      backend.directItems = [row(version + "," + alternate, count: 2)]
      do { try await marks.save(preview, played: true); XCTFail("新增独立版本后必须拒绝写入") }
      catch APIError.requestRejected {}
      backend.directItems = [row(version)]
      let memory = api.sessionScope.playbackCoordinator.serverPoolForTesting.scope.versionStore
      let file = ServerFileRef(server: server.name, itemID: "movie")
      memory.remember("version", for: file)
      let conflict = try await watchMarkProblem(target, using: marks)
      XCTAssertTrue(conflict.contains("记忆"), conflict)
      XCTAssertTrue(backend.requests("/played").isEmpty)
      memory.remember("disc", for: file)
      let current = try await marks.read(target)
      try await marks.save(current, played: true)
      XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["item_id"] as? String }, ["movie"])
      XCTAssertEqual(backend.requests("/Items/movie/PlaybackInfo").last?.query["IsPlayback"], "false")
    }
  }

  func testDirectHeaderUsesRememberedMovieItemAndRejectsChangedVersion() async throws {
    try await withDirectLibrary { api, server in
      let marks = api.sessionScope.watchMarks
      let versions = api.sessionScope.playbackCoordinator.serverPoolForTesting.scope.versionStore
      let file = ServerFileRef(server: server.name, itemID: "movie")
      backend.directItems = [#"{"Id":"movie","Name":"电影","Type":"Movie","ProviderIds":{"Tmdb":"31"}}"#]
      let model = directMovieHeader(api, server: server)
      let target = try XCTUnwrap(model.watchMarkTarget)
      versions.remember("alternate", for: file)
      backend.detailOverride = #"{"item_id":"other","item_type":"Movie","title":"电影","played":false,"tmdb_id":"31"}"#
      let preview = try await marks.read(target)
      XCTAssertEqual(preview.itemID, "other")
      XCTAssertEqual(preview.change.itemIDs, ["movie", "other"])
      XCTAssertEqual(backend.requests("/detail").last?.query["itemid"], "other")
      versions.remember("main", for: file)
      backend.detailOverride = #"{"item_id":"movie","item_type":"Movie","title":"电影","played":false,"tmdb_id":"31"}"#
      do { try await marks.save(preview, played: true); XCTFail("不能在确认期间切换版本") }
      catch APIError.requestRejected {}
      XCTAssertTrue(backend.requests("/played").isEmpty)
      versions.remember("alternate", for: file)
      backend.failingPaths = ["/Items/movie/PlaybackInfo"]
      let failure = try await watchMarkProblem(target, using: marks)
      XCTAssertTrue(failure.contains("502"), failure)
      XCTAssertFalse(failure.contains("账号绑定"), failure)
      XCTAssertTrue(backend.requests("/played").isEmpty)
      backend.failingPaths = []
      backend.detailOverride = #"{"item_id":"other","item_type":"Movie","title":"电影","played":false,"tmdb_id":"31"}"#
      let current = try await marks.read(target)
      try await marks.save(current, played: true)
      XCTAssertEqual(backend.requests("/played").first?.body?["item_id"] as? String, "other")
      XCTAssertEqual(model.favoriteTarget?.itemID, "movie")
    }
  }

  func testLibraryEpisodeMarksOnlyTheSelectedVersionAndShowsTheChosenCopy() async throws {
    let key = PlaybackPreferences.inAppPlaybackKey
    let previous = UserDefaults.standard.object(forKey: key)
    UserDefaults.standard.set(true, forKey: key)
    defer { UserDefaults.standard.set(previous, forKey: key) }
    try await withDirectLibrary { api, server in
      let origin = MediaLibraryServer(name: server.name, destination: server.destination)
      let card = MediaServerPlayItem(id: "s1", title: "测试剧", type: "电视剧", server_type: .emby,
        item_id: FlexibleString("s1"), item_type: "Series")
      let model = LibraryMovieDetailModel(api: api, movie: .init(server: origin, itemID: "s1", card: card, library: nil))
      backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
      backend.detailOverride = #"{"item_id":"s1","item_type":"Series","title":"测试剧"}"#
      backend.directItems = [
        #"{"Id":"e1","Name":"原版","Overview":"原版简介","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#,
        #"{"Id":"copy","Name":"加长版","Overview":"加长版简介","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#
      ]
      await model.load()
      let row = try XCTUnwrap(model.directory?.row(containing: "e1"))
      let copy = try XCTUnwrap(model.directory?.file("copy"))
      let episode = MoviePilotEpisode(library: row, index: 0, selectedFile: copy)
      XCTAssertEqual(episode.name, "加长版")
      XCTAssertEqual(episode.overview, "加长版简介")
      let main = try XCTUnwrap(FavoriteTarget(server: server.name, itemID: "e1")?.bound(to: server))
      XCTAssertNotNil(model.episodeTarget("e1"))
      XCTAssertNil(model.episodeWatchMarkTarget(main, selection: nil))
      var selection = EpisodeFileSelection(.init(file: .init(server: server.name, itemID: "e1"),
        sources: [.init(id: "v1", itemID: "e1"), .init(id: "v2", itemID: "alt"), .init(id: "v3")],
        defaultChoice: .init(index: 1, role: .regular, reason: .serverOrder), settings: .init(), memory: .init()))
      let target = try XCTUnwrap(model.episodeWatchMarkTarget(main, selection: selection))
      XCTAssertEqual(target.item.itemID, "alt")
      XCTAssertEqual(target.primaryItem, "e1")
      XCTAssertNil(model.episodeWatchMarkTarget(try XCTUnwrap(main.child("copy")), selection: selection))
      selection.selectVersion("v1")
      XCTAssertEqual(model.episodeWatchMarkTarget(main, selection: selection)?.item.itemID, "e1")
      selection.selectVersion("v3")
      XCTAssertNil(model.episodeWatchMarkTarget(main, selection: selection))
      backend.directItems = [#"{"Id":"alt","Name":"原版","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#]
      backend.detailOverride = #"{"item_id":"alt","item_type":"Episode","title":"原版","played":false,"series_id":"s1","season_number":1,"episode_number":1}"#
      let marks = api.sessionScope.watchMarks
      let preview = try await marks.read(target)
      XCTAssertEqual(preview.change.itemIDs, ["s1", "e1", "alt"])
      try await marks.save(preview, played: true)
      XCTAssertEqual(backend.requests("/played").compactMap { $0.body?["item_id"] as? String }, ["alt"])
      UserDefaults.standard.set(false, forKey: key)
      XCTAssertEqual(model.episodeWatchMarkTarget(main, selection: nil)?.item.itemID, "e1")
    }
  }

  func testDirectMarkChecksEpisodeEndEvenWhenTheFavoriteHasOnlyTheFirstNumber() async throws {
    try await withDirectLibrary { api, server in
      let item = try XCTUnwrap(FavoriteTarget(server: server.name, itemID: "both")?.bound(to: server))
      backend.markBindings = #"[{"server":"家里","server_type":"emby","status":"bound","remote_username":"viewer"}]"#
      backend.detailOverride = """
        {"item_id":"both","item_type":"Episode","title":"合并集","series_id":"s1","played":true,
         "season_number":2,"episode_number":2,"tmdb_id":"202"}
        """
      let detail = try await api.sessionScope.favorites.detail(of: item)
      let target = try XCTUnwrap(WatchMarkTarget.libraryEpisode(item, file: XCTUnwrap(detail.item())))
      backend.directItems = ["""
        {"Id":"both","Name":"合并集","Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,
         "IndexNumber":2,"IndexNumberEnd":3,"ProviderIds":{"Tmdb":"202"}}
        """]
      let marks = api.sessionScope.watchMarks
      let merged = try await watchMarkProblem(target, using: marks)
      XCTAssertTrue(merged.contains("包含多集"), merged)
      backend.directItems = [#"{"Id":"both","Name":"单集","Type":"Episode","SeriesId":"s2","ParentIndexNumber":2,"IndexNumber":2}"#]
      let changed = try await watchMarkProblem(target, using: marks)
      XCTAssertTrue(changed.contains("变化"), changed)
      backend.directItems = []
      let missing = try await watchMarkProblem(target, using: marks)
      XCTAssertTrue(missing.contains("不可见"), missing)
      backend.failingPaths = ["/Users/u1/Items"]
      let network = try await watchMarkProblem(target, using: marks)
      XCTAssertTrue(network.contains("稍后重试"), network)
      XCTAssertFalse(network.contains("多集"), network)
      XCTAssertFalse(backend.requests("/Users/u1/Items").isEmpty)
      XCTAssertTrue(backend.requests("/played").isEmpty)
    }
  }

  func testCombinedEpisodeChecksDirectRangeBeforeResolvingAndSaving() async throws {
    try await withDirectLibrary { api, server in
      let favorites = api.sessionScope.favorites
      let show = try XCTUnwrap(FavoriteTarget(server: server.name, itemID: "s1")?.bound(to: server))
      let list = [TmdbEpisode(id: 202, episodeNumber: 2, seasonNumber: 2), TmdbEpisode(id: 203, episodeNumber: 3, seasonNumber: 2)]
      func row(_ id: String, numbered: Bool, last: Int = 3) -> String {
        let ids = numbered ? #"{"Tmdb":"202"}"# : "{}"
        return """
          {"Id":"\(id)","Name":"合并集","Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,
           "IndexNumber":2,"IndexNumberEnd":\(last),"ProviderIds":\(ids)}
          """
      }
      for (id, numbered) in [("by-number", false), ("by-id", true)] {
        let original = row(id, numbered: numbered)
        backend.directItems = [original]
        let item = try JSONDecoder().decode(EmbyItem.self, from: Data(original.utf8)).serverItem()
        let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: [item],
          lists: [.init(episodeGroup: nil, season: 2): list], permitsNumberPlayback: true)
        let selected = try XCTUnwrap(index.candidates(for: 203, series: 10, on: server).first)
        let child = episodeChild(show).selecting(selected)
        let resolved = await favorites.resolve(child)
        XCTAssertNil(WatchMarkTarget.episode(selected, versionItemID: nil))
        XCTAssertNil(WatchMarkTarget.child(child, resolved: try XCTUnwrap(resolved)))
        let target = try XCTUnwrap(resolved?.target)
        XCTAssertEqual(target.itemID, id)
        try await favorites.set(true, for: target)
        XCTAssertEqual(backend.favorites, [id])
        try await favorites.set(false, for: target)
        let add = try XCTUnwrap(favorites.presentation(of: target))
        backend.failingPaths = ["/Users/u1/Items"]
        let failure = await favorites.perform(add, on: target)
        XCTAssertNotNil(failure)
        XCTAssertEqual(favorites.status(of: target), .known(false))
        backend.failingPaths = []
        backend.directItems = [row(id, numbered: numbered, last: 2)]
        let changed = await favorites.perform(add, on: target)
        XCTAssertNotNil(changed)
        XCTAssertEqual(favorites.status(of: target), .missing)
        XCTAssertTrue(backend.favorites.isEmpty)
      }
      XCTAssertTrue(backend.requests("/detail").isEmpty, "MP 详情缺少合并文件的结束集号")
      XCTAssertEqual(backend.requests("/favorite").count, 4)
    }
  }

  func testCombinedEpisodeThroughMoviePilotKeepsBothEpisodesFavoritable() async throws {
    // 服务器存了单集编号时，MP 详情给出的是首集编号。
    for detailID in [nil, "202"] {
      for episode in [202, 203] {
        backend.reset()
        backend.serverType = "jellyfin"
        let service = makeService(edition: "lite")
        let coordinator = service.sessionScope.playbackCoordinator
        let catalog = try await coordinator.playbackServerCatalog()
        let server = try XCTUnwrap(catalog.server(named: "家里"))
        XCTAssertEqual(server.access, .moviePilot)
        let show = try XCTUnwrap(FavoriteTarget(server: server.name, itemID: "s1")?.bound(to: server))
        func detail(_ id: String?) -> String {
          """
          {"item_id":"both","item_type":"Episode","title":"合并集","series_id":"s1","server_type":"jellyfin",
           "season_number":2,"episode_number":2\(id.map { #","tmdb_id":"\#($0)""# } ?? "")}
          """
        }
        backend.detailOverride = detail(detailID)
        let items = coordinator.serverPoolForTesting.scope.items
        items.setCombined(["both": 2...3], of: ["both"], on: server)
        let list = [TmdbEpisode(id: 202, episodeNumber: 2, seasonNumber: 2), TmdbEpisode(id: 203, episodeNumber: 3, seasonNumber: 2)]
        var file = ServerMediaItem(id: "both", kind: .episode, seasonNumber: 2, episodeNumber: 2, episodeNumberEnd: 3, seriesID: "s1")
        file.isEpisodeSummary = true
        let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: [file],
          lists: [.init(episodeGroup: nil, season: 2): list], permitsNumberPlayback: true)
        let selected = try XCTUnwrap(index.candidates(for: episode, series: 10, on: server).first)
        let child = FavoriteChild(series: show, season: 2, episode: .init(
          seriesID: 10, id: episode, listing: MoviePilotEpisode.list(list, season: 2))).selecting(selected)
        let label = "详情编号 \(detailID ?? "无")，收藏 \(episode)"
        let favorites = service.sessionScope.favorites
        let resolved = await favorites.resolve(child)
        let target = try XCTUnwrap(resolved?.target, label)
        XCTAssertNil(WatchMarkTarget.episode(selected, versionItemID: nil), label)
        XCTAssertNil(WatchMarkTarget.child(child, resolved: try XCTUnwrap(resolved)), label)
        XCTAssertEqual(target.itemID, "both", label)
        try await favorites.set(true, for: target)
        XCTAssertEqual(backend.favorites, ["both"], label)
        try await favorites.set(false, for: target)
        let add = try XCTUnwrap(favorites.presentation(of: target))
        if detailID == nil {
          items.setCombined([:], of: ["both"], on: server)
        } else {
          backend.detailOverride = detail("999")
        }
        let changed = await favorites.perform(add, on: target)
        XCTAssertNotNil(changed, "\(label)：文件不再包含这一集时不能保存")
        XCTAssertTrue(backend.favorites.isEmpty, label)
      }
    }
  }

  func testPlexEpisodeUsesOneKeyForPanelListAndRemoval() async throws {
    backend.serverType = "plex"
    let service = makeService(edition: "lite")
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let series = try XCTUnwrap(FavoriteTarget(MediaServerItemRef(itemID: "/library/metadata/99", server: "家里"), in: catalog))
    XCTAssertEqual(series.itemID, "99")
    XCTAssertEqual(series.child("/library/metadata/88")?.itemID, "88")
    let file = ServerMediaItem(id: "/library/metadata/123", kind: .episode, seasonNumber: 2, episodeNumber: 3,
      externalIDs: ["tmdb": "203"], seriesID: "/library/metadata/99")
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: [file])
    let choice = try XCTUnwrap(index.candidates(for: 203, series: 10, on: server).first)
    let favorites = service.sessionScope.favorites
    let result = await favorites.resolve(episodeChild(series).selecting(choice))?.target
    let target = try XCTUnwrap(result)
    await favorites.refresh(target)
    XCTAssertEqual(backend.requests("/favorites/status").compactMap { $0.query["item_id"] }, ["123", "/library/metadata/123"])
    backend.detailOverride = """
      {"item_id":"/library/metadata/123","item_type":"Episode","title":"第三集","series_id":"/library/metadata/99",
       "server_type":"plex","season_number":2,"episode_number":3,"tmdb_id":"203"}
      """
    try await favorites.set(true, for: target)
    backend.listOverride = #"[{"server":"家里","server_type":"plex","item_type":"Episode","item_id":"123","title":"第三集"}]"#
    let page = try await service.fetchFavorites(count: 48)
    let listed = try XCTUnwrap(page.items.first)
    try await favorites.set(false, for: listed.target)
    XCTAssertEqual(backend.requests("/favorite").compactMap { $0.body?["item_id"] as? String }, ["123", "123"])
    backend.listOverride = nil
    let reloaded = try await service.fetchFavorites(count: 48)
    XCTAssertTrue(reloaded.items.isEmpty)
  }

  func testPlexPhoneFavoriteIsFoundAndRemovedFromEitherListRepresentation() async throws {
    let path = "/library/metadata/123"
    for listID in ["123", path] {
      backend.reset()
      backend.serverType = "plex"
      backend.favorites = [path]
      let service = makeService(edition: "lite")
      let model = try await makeModel(service)
      let owner = try XCTUnwrap(service.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: "家里"))
      let favorites = service.sessionScope.favorites
      let card = MediaServerPlayItem(id: "123", title: "电影", type: "电影", server_type: .plex, favorite: false)
      let focus = LibraryCardFocus(item: card, server: owner.name, origin: owner.destination)
      let target = try XCTUnwrap(focus.favoriteTarget(using: service))
      await focus.prepareFavorite(using: service)
      XCTAssertEqual(favorites.status(of: target), .known(true))
      favorites.reconcileCard(false, for: target, requestedAt: .now)
      XCTAssertEqual(favorites.presentation(of: target, listed: false)?.target, false)
      try await favorites.set(true, for: target)
      XCTAssertTrue(backend.requests("/favorite").isEmpty, "已存在路径收藏时不新增数字记录")
      backend.listOverride = #"[{"server":"家里","server_type":"plex","item_type":"Movie","item_id":"\#(listID)","title":"电影"}]"#
      model.loadInitialData()
      try await waitUntil { model.paginator.items.count == 1 }
      let problem = await model.removeFavorite(model.paginator.items[0])
      XCTAssertNil(problem)
      XCTAssertTrue(backend.favorites.isEmpty)
      XCTAssertEqual(backend.requests("/favorite").compactMap { $0.body?["item_id"] as? String }, [path])
      XCTAssertTrue(model.paginator.items.isEmpty)
      XCTAssertEqual(favorites.status(of: target), .known(false))
    }
  }

  func testPlexPathAddedAfterOpeningAStaleSeasonDoesNotBypassValidation() async throws {
    backend.serverType = "plex"
    backend.seasonsOverride = #"[{"item_id":"123","season_number":2}]"#
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "99", serverType: .plex))
    let resolved = await favorites.resolve(FavoriteChild(series: series, season: 2))
    let old = try XCTUnwrap(resolved?.target)
    await favorites.refresh(old)
    let action = try XCTUnwrap(favorites.presentation(of: old))
    XCTAssertEqual(action.target, true)
    backend.favorites = ["/library/metadata/123"]
    backend.seasonsOverride = #"[{"item_id":"456","season_number":2}]"#
    let problem = await favorites.perform(action, on: old)
    XCTAssertNotNil(problem)
    XCTAssertEqual(favorites.status(of: old), .missing)
    XCTAssertEqual(backend.requests("/seasons").count, 2)
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
    XCTAssertEqual(backend.favorites, ["/library/metadata/123"])
  }

  func testPlexRemovalClearsBothKeysButStopsOnPartialFailure() async throws {
    let path = "/library/metadata/123"
    let target = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: path, serverType: .plex))
    let api = makeService(edition: "lite")
    let favorites = api.sessionScope.favorites
    backend.favorites = ["123", path]
    await favorites.refresh(target)
    backend.failedWriteID = path
    do {
      try await favorites.set(false, for: target)
      XCTFail("其中一条记录未删除时不能提示成功")
    } catch {}
    XCTAssertEqual(backend.favorites, [path])
    XCTAssertEqual(favorites.status(of: target), .known(true))
    backend.failedWriteID = nil
    try await favorites.set(false, for: target)
    XCTAssertTrue(backend.favorites.isEmpty)
    XCTAssertEqual(backend.requests("/favorite").compactMap { $0.body?["item_id"] as? String }, ["123", path, path])
    XCTAssertEqual(favorites.status(of: target), .known(false))
  }

  func testReplacingAnEmbyWithTheSameNameRetiresOldDetailAndSeason() async throws {
    let service = makeService(admin: true)
    let coordinator = service.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog(waitForConnections: false)
    let owner = try XCTUnwrap(catalog.server(named: "家里"))
    let card = LibraryJumpSnapshot(server: "家里", serverType: .emby, itemID: "s1", appLink: nil, isConfirmedByNavigation: true)
    let info = MediaInfo(tmdb_id: 10, title: "测试剧", type: "电视剧")
    let model = MediaDetailViewModel(detail: info, apiService: service, libraryJumpSnapshot: card)
    let show = try XCTUnwrap(model.favoriteTarget)
    XCTAssertEqual(show.destination, owner.destination)
    let favorites = service.sessionScope.favorites
    await favorites.refresh(show)
    let second = FavoriteChild(series: show, season: 2)
    let season = await favorites.resolve(second)?.target
    let stale = try XCTUnwrap(season)
    XCTAssertNotNil(favorites.presentation(of: stale))
    backend.host = "two.invalid"
    let newCatalog = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    let next = try XCTUnwrap(newCatalog.server(named: "家里"))
    XCTAssertNotEqual(next.destination, owner.destination)
    XCTAssertNil(model.favoriteTarget)
    XCTAssertEqual(favorites.status(of: show), .unknown)
    XCTAssertNil(favorites.presentation(of: stale))
    let removed = await favorites.resolve(second)?.target
    XCTAssertNil(removed)
    for item in [stale, show] {
      do {
        try await favorites.set(true, for: item)
        XCTFail("旧编号不应写入新服务器")
      } catch is CancellationError {}
    }
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
    let updated = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1")?.bound(to: next))
    let result = await favorites.resolve(FavoriteChild(series: updated, season: 2))?.target
    XCTAssertEqual(result?.destination, next.destination)
    XCTAssertEqual(result?.key, stale.key)
    XCTAssertNotEqual(result?.requestID, stale.requestID)
    XCTAssertNotEqual(second, FavoriteChild(series: updated, season: 2))
    XCTAssertEqual(backend.requests("/seasons").count, 2)
  }

  func testReplacingOneServerPreservesOtherUnboundReadsAndPendingRemoval() async throws {
    let service = makeService(admin: true)
    let coordinator = service.sessionScope.playbackCoordinator
    let favorites = service.sessionScope.favorites
    let offline = try XCTUnwrap(FavoriteTarget(server: "离线 Plex", itemID: "42", serverType: .plex))
    let replaced = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "42"))
    backend.favorites = ["42"]
    await favorites.refresh(local("42"))
    await favorites.refresh(replaced)
    let catalog = try await coordinator.playbackServerCatalog(waitForConnections: false)
    let owner = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    await favorites.refresh(try XCTUnwrap(local("42").bound(to: owner)))
    let gate = backend.holdNext("/favorite")
    defer { gate.signal() }
    let save = Task { try await favorites.set(false, for: offline) }
    try await waitUntil { self.backend.requests("/favorite").count == 1 }
    backend.host = "two.invalid"
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    XCTAssertEqual(favorites.status(of: replaced), .unknown)
    XCTAssertEqual(favorites.status(of: local("42")), .known(true))
    XCTAssertTrue(favorites.isSaving(offline))
    gate.signal()
    try await save.value
    XCTAssertEqual(favorites.status(of: offline), .known(false))
  }

  func testJoinedStatusReadCannotUndoANewerCardEvenOn404() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let item = local("e2")
    for missing in [false, true] {
      backend.favorites = []
      backend.missing = missing ? ["e2"] : []
      let count = backend.requests("/favorites/status").count
      let gate = backend.holdNext("/favorites/status")
      defer { gate.signal() }
      let first = Task { await favorites.refresh(item) }
      try await waitUntil { self.backend.requests("/favorites/status").count == count + 1 }
      backend.favorites = ["e2"]
      _ = try await service.fetchMediaServerLatest(server: item.server)
      XCTAssertEqual(favorites.status(of: item), .known(true))
      // 第二个调用方进入共享读取、让出主线程后再放行第一份回包。
      Task { @MainActor in gate.signal() }
      await favorites.refresh(item)
      await first.value
      XCTAssertEqual(backend.requests("/favorites/status").count, count + 1)
      XCTAssertEqual(favorites.status(of: item), .known(true))
    }
  }

  func testLatestPollingKeepsUnchangedFavoriteMenuAndRejectsOlderFlags() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let target = local("e2")
    let other = local("e1")
    backend.favorites = ["e2"]
    await favorites.refresh(target)
    await favorites.refresh(other)
    let older = ContinuousClock.now
    let changed = OSAllocatedUnfairLock(initialState: false)
    let title = withObservationTracking {
      favorites.presentation(of: target)?.title
    } onChange: {
      changed.withLock { $0 = true }
    }
    XCTAssertEqual(title, "取消收藏")

    let same = try await service.fetchMediaServerLatest(server: target.server)
    XCTAssertEqual(same.first?.favorite, true)
    favorites.reconcileCard(false, for: target, requestedAt: older)
    XCTAssertEqual(favorites.presentation(of: target)?.title, "取消收藏")
    favorites.reconcileCard(true, for: other, requestedAt: .now)
    XCTAssertEqual(favorites.status(of: other), .known(true))
    XCTAssertFalse(changed.withLock { $0 })

    var removed: [FavoriteTarget] = []
    let observation = favorites.changes.sink { if !$0.isFavorite { removed.append($0.target) } }
    defer { observation.cancel() }
    backend.favorites = []
    _ = try await service.fetchMediaServerLatest(server: target.server)
    XCTAssertTrue(changed.withLock { $0 })
    XCTAssertEqual(favorites.presentation(of: target)?.title, "收藏")
    XCTAssertEqual(removed, [target])
  }

  func testFreshCardFlagsChangeTheMenuAndLateRowsCannotUndoAWrite() async throws {
    let service = makeService()
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.browsableServers.first { $0.name == "家里" })
    let target = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "e2", destination: server.destination))
    let favorites = service.sessionScope.favorites
    try await favorites.set(true, for: target)
    backend.favorites = []
    let latest = try await service.fetchMediaServerLatest(server: server.name)
    XCTAssertEqual(favorites.presentation(of: target, listed: latest.first?.favorite)?.title, "收藏")
    backend.favorites = ["e2"]
    _ = try await service.browseMediaServer(.init(server: server, libraryID: "7", limit: 48))
    XCTAssertEqual(favorites.presentation(of: target)?.title, "取消收藏")
    let gate = backend.holdNext("/playing")
    defer { gate.signal() }
    let slow = Task { try await service.fetchMediaServerPlaying(server: server.name, count: 10) }
    try await waitUntil { self.backend.requests("/playing").count == 1 }
    try await favorites.set(false, for: target)
    gate.signal()
    let stale = try await slow.value
    XCTAssertEqual(stale.first?.favorite, true)
    XCTAssertEqual(favorites.presentation(of: target, listed: stale.first?.favorite)?.title, "收藏")
    XCTAssertTrue(backend.requests("/favorites/status").isEmpty)
  }

  func testFavoriteCardTracksLiteVersionWithoutReopeningSettings() async throws {
    let service = makeService(version: "v3.3.10", edition: "lite")
    let list = MediaLibraryListModel(apiService: service)
    await list.loadForSettings()
    XCTAssertEqual(list.libraries.map(\.name), ["家里电影"])
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    XCTAssertEqual(list.libraries.map(\.name), ["家里电影", "我的收藏"])
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10", APP_EDITION: "lite")
    XCTAssertEqual(list.libraries.map(\.name), ["家里电影"])
    XCTAssertEqual(backend.requests("/library").count, 1)
  }

  func testDirectEntryLoadsLocalCatalogAndRejectsContradictoryDetail() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    XCTAssertNil(service.sessionScope.playbackCoordinator.favoriteCatalog)
    let child = episodeChild(local("s1"))
    let episode = await favorites.resolve(child)?.target
    XCTAssertEqual(episode, local("s1-2-3"))
    let season = await favorites.resolve(.init(series: local("s1"), season: 2))?.target
    XCTAssertEqual(season, local("s1-2"))
    XCTAssertEqual(backend.requests("/clients").count, 1)
    backend.detailEpisodeID = "301"
    let wrongID = await favorites.resolve(child)?.target
    XCTAssertNil(wrongID, "集号相同，详情给出的单集编号不符")
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
  }

  func testExternalEpisodeTitlesAndTrimemediaVideo() async throws {
    let service = makeService()
    backend.listOverride = """
      [{"server":"家里","server_type":"emby","item_id":"e1","item_type":"Episode","title":"重逢","subtitle":"S01E02"},
       {"server":"家里","server_type":"emby","item_id":"e2","item_type":"Episode","title":"起点","subtitle":"S01E02"},
       {"server":"飞牛","server_type":"trimemedia","item_id":"v1","item_type":"Video","title":"影片"},
       {"server":"家里","server_type":"emby","item_id":"v2","item_type":"Video","title":"分卷"}]
      """
    let page = try await service.fetchFavorites(count: 48)
    XCTAssertEqual(page.items.map(\.cardTitle), ["S01E02 · 重逢", "S01E02 · 起点", "影片", "分卷"])
    XCTAssertEqual(page.items.map(\.kind), [.episode, .episode, .movie, .video])
    XCTAssertEqual(MediaServerPlayItem(page.items[3]).playbackKind, .video)
    let video = try XCTUnwrap(page.items.first { $0.kind == .movie })
    let card = MediaServerPlayItem(video)
    XCTAssertEqual(card.playbackKind, .movie)
    XCTAssertEqual(card.item_type, "Movie")
    XCTAssertEqual(card.playbackItemID, "v1")
  }

  func testCardIdentityFallbackAndPlexNormalization() throws {
    let plex = MediaServerPlayItem(
      id: "raw", title: "影片", server_type: .plex, item_id: FlexibleString("/library/metadata/123"))
    XCTAssertEqual(plex.favoriteTarget(on: "家庭")?.itemID, "123")
    let video = MediaServerPlayItem(id: "456", title: "影片", server_type: .trimemedia)
    XCTAssertEqual(video.favoriteTarget(on: "影音")?.itemID, "456")
    XCTAssertNil(video.favoriteTarget(on: PlaybackServer.localName))
    XCTAssertNil(FavoriteTarget(server: "", itemID: "123"))
    XCTAssertNil(FavoriteTarget(server: "Emby", itemID: "  "))
    let row = try JSONDecoder().decode(MediaServerBrowseItem.self, from: Data(
      #"{"item_id":"5","item_type":"Movie","server_type":"emby","server":"家里","favorite":true}"#.utf8))
    let library = try JSONDecoder().decode(MediaServerLibrary.self, from: Data(#"{"id":"7","name":"电影"}"#.utf8))
    let card = try XCTUnwrap(MediaServerPlayItem(row, in: library))
    XCTAssertEqual(card.favorite, true)
    XCTAssertEqual(card.favoriteTarget(on: "家里")?.itemID, "5")
  }

  func testLiteSkipsAnEntirePageOfUnavailableLocalFavorites() async throws {
    let service = makeService(edition: "lite")
    let model = try await makeModel(service)
    backend.favorites = (0..<MediaFavoritesViewModel.pageSize).map { "m\($0)" } + ["external"]
    model.loadInitialData()
    try await waitUntil { !model.paginator.isFirstLoading }
    XCTAssertEqual(model.paginator.items.map(\.target.server), ["家里"])
    XCTAssertEqual(backend.requests("/favorites").compactMap { $0.query["page"] }, ["1", "2"])
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testFocusedCardRechecksAChangedFlagWithoutRestartingPlaybackFocus() async throws {
    for type in [MediaServerType.plex, .emby] {
      backend.reset()
      backend.serverType = type.rawValue
      let api = makeService(edition: "lite")
      let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
      let server = try XCTUnwrap(catalog.server(named: "家里"))
      let favorites = api.sessionScope.favorites
      func card(_ flag: Bool?) -> LibraryCardFocus {
        let item = MediaServerPlayItem(id: "123", title: "电影", type: "电影", server_type: type, favorite: flag)
        return LibraryCardFocus(item: item, server: server.name, origin: server.destination)
      }
      let first = card(true)
      let updated = card(type == .plex ? false : nil)
      let target = try XCTUnwrap(first.favoriteTarget(using: api))
      var prewarms = 0
      func content(_ focus: LibraryCardFocus) -> some View {
        Color.clear.prepareFocusedFavorite(focus, using: api)
          .task(id: focus) { prewarms += 1 }
      }
      let host = UIHostingController(rootView: content(first))
      let window = try show(host)
      defer { window.close() }
      try await waitUntil { prewarms == 1 }
      XCTAssertTrue(backend.requests("/favorites/status").isEmpty)
      XCTAssertEqual(favorites.presentation(of: target, listed: true)?.target, false)
      favorites.reconcileCard(updated.item.favorite, for: target, requestedAt: .now)
      host.rootView = content(updated)
      try await waitUntil { favorites.status(of: target) == .known(false) }
      let action = try XCTUnwrap(favorites.presentation(of: target, listed: updated.item.favorite))
      XCTAssertFalse(action.isLoading)
      XCTAssertEqual(action.target, true)
      XCTAssertEqual(backend.requests("/favorites/status").count, type == .plex ? 2 : 1)
      XCTAssertEqual(prewarms, 1)
    }
  }

  func testMissingFavoriteFlagChecksOnlyTheFocusedCardAndNeverWritesOnReadFailure() async throws {
    let service = makeService()
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.browsableServers.first { $0.name == "家里" })
    let item = MediaServerPlayItem(id: "raw", title: "测试", type: "电影", server_type: .emby, item_id: FlexibleString("42"))
    let focus = LibraryCardFocus(item: item, server: server.name, origin: server.destination)
    let target = try XCTUnwrap(focus.favoriteTarget(using: service))
    let favorites = service.sessionScope.favorites
    backend.failingPaths = ["/favorites/status"]
    await focus.prepareFavorite(using: service)
    XCTAssertEqual(favorites.status(of: target), .failed)
    let action = try XCTUnwrap(favorites.presentation(of: target, listed: focus.item.favorite))
    XCTAssertNil(action.target)
    backend.failingPaths = []
    _ = await favorites.perform(action, on: target, card: item)
    XCTAssertEqual(favorites.status(of: target), .known(false))
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
    XCTAssertEqual(backend.requests("/favorites/status").last?.query["item_id"], "42")
  }

  func testWriteSubmitsTargetStateOnceAndNeedsAMatchingReceipt() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    backend.favorites = []
    await favorites.refresh(local("m1"))
    XCTAssertEqual(favorites.status(of: local("m1")), .known(false))

    let receipts = [
      #"{"success":false,"message":"条目不存在"}"#, #"{"success":true,"data":false}"#, #"{"data":true}"#,
      #"{"success":true}"#, "{}",
    ]
    for receipt in receipts {
      backend.writeOverride = receipt
      let before = backend.requests("/favorite").count
      let problem = await favorites.perform(try XCTUnwrap(favorites.presentation(of: local("m1"))), on: local("m1"))
      XCTAssertNotNil(problem, receipt)
      XCTAssertEqual(favorites.status(of: local("m1")), .known(false), receipt)
      XCTAssertEqual(backend.requests("/favorite").count, before + 1, "写入不自动重发")
      try await waitUntil { !favorites.isSaving(local("m1")) }
    }

    backend.writeOverride = nil
    let presentation = try XCTUnwrap(favorites.presentation(of: local("m1")))
    XCTAssertEqual(presentation.target, true)
    let problem = await favorites.perform(presentation, on: local("m1"))
    XCTAssertNil(problem)
    XCTAssertEqual(favorites.status(of: local("m1")), .known(true))
    XCTAssertEqual(backend.favorites, ["m1"])
    let body = try XCTUnwrap(backend.requests("/favorite").last?.body)
    XCTAssertEqual(Set(body.keys), ["server", "item_id", "favorite"], "后端不接受多余的字段")
    XCTAssertEqual(body["server"] as? String, "MoviePilot Local")
    XCTAssertEqual(body["favorite"] as? Bool, true)
  }

  func testListRejectsAmbiguousOriginsAndDuplicateLocalAliases() async throws {
    let service = makeService()
    backend.favorites = ["m1"]
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 1 }
    backend.listOverride = """
      [{"item_id":"x","item_type":"Movie"},
       {"server":"MoviePilot Local","server_type":"emby","item_id":"y"},
       {"server":"MoviePilot Local","item_id":"m1","item_type":"Movie","played":true},
       {"server":"MoviePilot Local","item_id":"m1","item_type":"Movie"}]
      """
    model.refresh()
    try await waitUntil { model.paginator.items.contains(where: \.played) }
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["m1"])
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("x")), .unknown)
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("y")), .unknown)
  }

  func testLateWriteAfterSwitchToLiteCannotRepublishFavorite() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let gate = backend.holdNext("/favorite")
    defer { gate.signal() }
    let save = Task { try await favorites.set(true, for: local("m1")) }
    try await waitUntil { self.backend.requests("/favorite").count == 1 }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    gate.signal()
    _ = await save.result
    XCTAssertEqual(favorites.status(of: local("m1")), .unknown)
    XCTAssertFalse(favorites.isSaving(local("m1")))
  }

  func testUnreadableStatusIsNotShownAsNotFavorited() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    XCTAssertEqual(favorites.presentation(of: local("m1"))?.isLoading, true)
    backend.failingPaths = ["/favorites/status"]
    await favorites.refresh(local("m1"))
    XCTAssertEqual(favorites.status(of: local("m1")), .failed)
    let retry = try XCTUnwrap(favorites.presentation(of: local("m1")))
    XCTAssertNil(retry.target, "状态没读到时按下只能重新读取")

    backend.failingPaths = []
    backend.favorites = ["m1"]
    let problem = await favorites.perform(retry, on: local("m1"))
    XCTAssertNil(problem)
    XCTAssertEqual(favorites.status(of: local("m1")), .known(true))
    XCTAssertTrue(backend.requests("/favorite").isEmpty)

    backend.failingPaths = ["/favorites/status"]
    await favorites.refresh(local("m1"))
    XCTAssertEqual(favorites.status(of: local("m1")), .known(true), "重读失败保留已读到的状态")
    backend.failingPaths = []
    backend.missing = ["m1"]
    await favorites.refresh(local("m1"))
    XCTAssertNil(favorites.presentation(of: local("m1")), "条目已不在本地库")
  }

  func testSlowReadDoesNotOverwriteALaterWriteAndRepeatedPressIsIgnored() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    await favorites.refresh(local("m1"))
    XCTAssertEqual(favorites.status(of: local("m1")), .known(false))

    let readGate = backend.holdNext("/favorites/status")
    let writeGate = backend.holdNext("/favorite")
    defer {
      readGate.signal()
      writeGate.signal()
    }
    let read = Task { await favorites.refresh(local("m1")) }
    try await waitUntil { self.backend.requests("/favorites/status").count == 2 }
    let write = Task { try await favorites.set(true, for: local("m1")) }
    try await waitUntil { self.backend.requests("/favorite").count == 1 }
    XCTAssertTrue(favorites.isSaving(local("m1")))
    let menu = try XCTUnwrap(favorites.presentation(of: local("m1")))
    XCTAssertEqual(menu.menuTitle(saving: favorites.isSaving(local("m1"))), "正在保存")
    try await favorites.set(true, for: local("m1"))
    XCTAssertEqual(backend.requests("/favorite").count, 1, "写入期间再按不重复提交")
    writeGate.signal()
    try await write.value
    XCTAssertEqual(favorites.status(of: local("m1")), .known(true))
    // 写入之前发出的读取这时才带着「未收藏」返回。
    readGate.signal()
    await read.value
    XCTAssertEqual(favorites.status(of: local("m1")), .known(true))
  }

  func testFavoriteReportsSuccessOnlyAfterTheServerConfirms() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    await favorites.refresh(local("m1"))
    var notices: [String] = []
    let add = try XCTUnwrap(favorites.presentation(of: local("m1")))
    let gate = backend.holdNext("/favorite")
    defer { gate.signal() }
    let first = Task { await favorites.perform(add, on: local("m1")) { notices.append($0) } }
    try await waitUntil { self.backend.requests("/favorite").count == 1 }
    // 按钮还没换成「正在保存」时的第二下。
    let repeated = await favorites.perform(add, on: local("m1")) { _ in XCTFail("没有提交，不能提示成功") }
    XCTAssertNil(repeated)
    XCTAssertTrue(notices.isEmpty)
    gate.signal()
    let problem = await first.value
    XCTAssertNil(problem)
    XCTAssertEqual(notices, ["已收藏"])

    let remove = try XCTUnwrap(favorites.presentation(of: local("m1")))
    backend.writeOverride = #"{"success":false,"message":"媒体库已断开"}"#
    let failure = await favorites.perform(remove, on: local("m1")) { _ in XCTFail("失败不能提示成功") }
    XCTAssertNotNil(failure)
    XCTAssertEqual(notices, ["已收藏"])
    backend.writeOverride = nil
    let retried = await favorites.perform(remove, on: local("m1")) { notices.append($0) }
    XCTAssertNil(retried)
    XCTAssertEqual(notices, ["已收藏", "已取消收藏"])
  }

  func testGroupedSeasonCardsShareTheActualLibrarySeasonAndItsStatus() async throws {
    let service = makeService(playback: false)
    let show = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))
    let favorites = service.sessionScope.favorites
    let model = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 10, source: "themoviedb", title: "分季剧", type: "电视剧"),
      initialEpisodeGroup: "split", apiService: service)
    let seasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(
      #"[{"season_number":1,"episode_count":1},{"season_number":4,"episode_count":2}]"#.utf8))
    let cards = SubscribeSeasonContentView(viewModel: model).seasonCards(seasons[...])
    let first = try XCTUnwrap(cards.first?.favoriteChild(series: show, viewModel: model))
    let fourth = try XCTUnwrap(cards.last?.favoriteChild(series: show, viewModel: model))
    let mapped = await favorites.resolve(fourth)
    let result = try XCTUnwrap(mapped)
    XCTAssertEqual(result.target.itemID, "s1-1")
    XCTAssertEqual(result.librarySeason, 1)
    await favorites.refresh(result.target)
    let add = try XCTUnwrap(favorites.presentation(of: result.target, librarySeason: result.librarySeason))
    XCTAssertEqual(add.title, "收藏第 1 季")
    XCTAssertEqual(backend.requests("/seasons").count, 1)
    let problem = await favorites.perform(add, on: result.target)
    XCTAssertNil(problem)
    XCTAssertEqual(backend.requests("/seasons").count, 2, "按下收藏时核对实际的媒体库季")
    let firstResult = await favorites.resolve(first)
    let shared = try XCTUnwrap(firstResult)
    XCTAssertEqual(shared.target, result.target)
    let remove = try XCTUnwrap(favorites.presentation(of: shared.target, librarySeason: shared.librarySeason))
    XCTAssertEqual(remove.title, "取消收藏第 1 季")
    let removal = await favorites.perform(remove, on: shared.target)
    XCTAssertNil(removal)
    XCTAssertEqual(favorites.status(of: result.target), .known(false))
    XCTAssertEqual(backend.requests("/favorite").compactMap { $0.body?["item_id"] as? String }, ["s1-1", "s1-1"])
    XCTAssertEqual(backend.requests("/seasons").count, 2, "换分组和取消收藏不重复查季目录")
    XCTAssertTrue(backend.requests("/season-episodes").isEmpty)
    model.selectedGroupId = ""
    XCTAssertNil(cards.last?.favoriteChild(series: show, viewModel: model))
  }

  private func fourthSeason(in service: APIService) throws -> FavoriteChild {
    let model = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 10, source: "themoviedb", title: "分季剧", type: "电视剧"),
      initialEpisodeGroup: "split", apiService: service)
    let seasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(
      #"[{"season_number":4,"episode_count":2}]"#.utf8))
    let cards = SubscribeSeasonContentView(viewModel: model).seasonCards(seasons[...])
    return try XCTUnwrap(cards.first?.favoriteChild(series: local("s1"), viewModel: model))
  }

  private func fourthSeasonEpisode() -> FavoriteChild {
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 161, episodeNumber: 1)], season: 4)
    return FavoriteChild(series: local("s1"), season: 4,
      episode: .init(seriesID: 10, id: 161, listing: list, groupID: "split"))
  }

  private func readPlaybackDetails(_ ids: [String], in service: APIService) async throws {
    let coordinator = service.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    for id in ids {
      let item = await coordinator.libraryCardItem(server: server, itemID: id)
      XCTAssertNotNil(item?.tmdbEpisodeID)
    }
  }

  func testGroupedSeasonPrefersPlaybackFilesEvenWhenDisplayedSeasonDoesNotExist() async throws {
    let service = makeService(playback: true)
    backend.episodeLists = [1: [.init("first", 2, 102)], 2: [.init("second", 1, 161)]]
    try await readPlaybackDetails(["first", "second"], in: service)
    let favorites = service.sessionScope.favorites
    let result = await favorites.resolve(try fourthSeason(in: service))
    let season = try XCTUnwrap(result)
    XCTAssertEqual(season.librarySeason, 2)
    XCTAssertEqual(season.target, local("s1-2"))
    XCTAssertTrue(backend.requests("/season-episodes").contains { $0.query["season_id"] == "s1-2" })
    await favorites.refresh(season.target)
    let action = try XCTUnwrap(favorites.presentation(of: season.target, librarySeason: season.librarySeason))
    XCTAssertEqual(action.title, "收藏第 2 季")
    let error = await favorites.perform(action, on: season.target)
    XCTAssertNil(error)
    XCTAssertEqual(backend.favorites, ["s1-2"])
  }

  func testGroupedSeasonDoesNotFallBackWhenPlaybackFilesSpanSeasons() async throws {
    let service = makeService(playback: true)
    backend.episodeLists = [1: [.init("first", 61, 161)], 2: [.init("second", 1, 162)]]
    try await readPlaybackDetails(["first", "second"], in: service)
    let result = await service.sessionScope.favorites.resolve(try fourthSeason(in: service))
    XCTAssertNil(result)
  }

  func testGroupedSeasonKeepsDefaultWhenPlaybackCannotConfirmAFile() async throws {
    let service = makeService(playback: true)
    backend.episodeLists = [1: [], 4: []]
    let result = await service.sessionScope.favorites.resolve(try fourthSeason(in: service))
    XCTAssertEqual(result?.target, local("s1-1"))
  }

  func testGroupedSeasonAndEpisodeWithPlaybackOffUseTheLibraryGroup() async throws {
    let service = makeService(playback: false)
    backend.episodeLists = [1: [.init("another", 61, 999)], 4: [.init("group-1", 1, 161)]]
    let favorites = service.sessionScope.favorites
    let result = await favorites.resolve(try fourthSeason(in: service))
    XCTAssertEqual(result?.librarySeason, 4)
    let season = try XCTUnwrap(result?.target)
    let selected = await favorites.resolve(fourthSeasonEpisode())
    let episode = try XCTUnwrap(selected?.target)
    try await favorites.set(true, for: season)
    try await favorites.set(true, for: episode)
    XCTAssertEqual(backend.favorites, ["group-1", "s1-4"])
    XCTAssertEqual(backend.requests("/season-episodes").compactMap { $0.query["season"] }.sorted(), ["1", "4"])
    XCTAssertEqual(Set(backend.requests("/detail").compactMap { $0.query["itemid"] }), ["another", "group-1"])
  }

  func testGroupedSeasonChecksLaterFilesWhenTheFirstDetailDoesNotConfirmItsEpisode() async throws {
    let service = makeService(playback: false)
    backend.episodeLists = [1: [], 4: [.init("unconfirmed", 1, 0), .init("confirmed", 2, 162)]]
    let result = await service.sessionScope.favorites.resolve(try fourthSeason(in: service))
    XCTAssertEqual(result?.target, local("s1-4"))
    XCTAssertEqual(backend.requests("/detail").compactMap { $0.query["itemid"] }, ["unconfirmed", "confirmed"])
  }

  func testGroupedEpisodeWithPlaybackOffDoesNotRequireTheDefaultSeasonToBeAvailable() async throws {
    let service = makeService(playback: false)
    backend.episodeLists = [4: [.init("group-1", 1, 161)]]
    backend.failingPaths = ["/api/v1/tmdb/10/1"]
    let result = await service.sessionScope.favorites.resolve(fourthSeasonEpisode())
    XCTAssertEqual(result?.target, local("group-1"))
    XCTAssertEqual(backend.requests("/season-episodes").compactMap { $0.query["season"] }, ["4"])
  }

  func testGroupedSeasonWithPlaybackOffDistinguishesConflictFromMissingEvidence() async throws {
    let service = makeService(playback: false)
    backend.episodeLists = [1: [.init("first", 61, 161)], 4: [.init("fourth", 2, 162)]]
    let conflict = await service.sessionScope.favorites.resolve(try fourthSeason(in: service))
    XCTAssertNil(conflict)
    let other = makeService(playback: false)
    backend.failingPaths = ["/season-episodes"]
    let fallback = await other.sessionScope.favorites.resolve(try fourthSeason(in: other))
    XCTAssertEqual(fallback?.target, local("s1-1"))
  }

  func testGroupedSeasonRejectsMixedAndIncompleteSeasonMappings() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let show = local("s1")
    let media = MediaInfo(tmdb_id: 10, source: "themoviedb", title: "分季剧", type: "电视剧")
    for group in ["mixed", "missing", "short"] {
      let context = try XCTUnwrap(EpisodePlaybackContext(media: media, episodeGroup: group, seasons: [1], libraryItem: nil))
      let child = FavoriteChild(series: show, season: 1, groupSeason: .init(context: context, count: 2))
      let result = await favorites.resolve(child)
      XCTAssertNil(result, "组内第一季不能直接按媒体库第一季处理")
    }
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
  }

  func testGroupedSeasonWithTwoPossibleSeasonNumbersUsesOnlyConfirmedFilesOfThatCopy() async throws {
    let service = makeService()
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1")?.bound(to: server))
    let files = [
      ServerMediaItem(id: "season-4", kind: .episode, seasonNumber: 4, episodeNumber: 1,
        externalIDs: ["tmdb": "161"], seriesID: "s1"),
      ServerMediaItem(id: "season-1", kind: .episode, seasonNumber: 1, episodeNumber: 62,
        externalIDs: ["tmdb": "162"], seriesID: "s1"),
      ServerMediaItem(id: "other", kind: .episode, seasonNumber: 1, episodeNumber: 61,
        externalIDs: ["tmdb": "161"], seriesID: "other-show"),
    ]
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: files).forDisplay(group: "split")
    var lookup = EpisodePlaybackLookup(availability: [], serverRuntimeSeconds: [])
    let ids = [1: "s1-1", 4: "s1-4"]
    func matchedSeason() -> Int? {
      MediaFavorites.matchedSeason(lookup, ids: ids, series: series, seriesID: 10, server: server)
    }
    XCTAssertNil(matchedSeason())
    lookup.candidates[161] = index.candidates(for: 161, series: 10, on: server)
    XCTAssertEqual(matchedSeason(), 4)
    lookup.candidates[162] = index.candidates(for: 162, series: 10, on: server)
    XCTAssertNil(matchedSeason(), "同一组的文件分属两个媒体库季，不能猜其中一季")
    lookup.candidates[161] = nil
    XCTAssertEqual(matchedSeason(), 1)
  }

  func testGroupedEpisodeUsesThePlaybackFileEvenWhenItsSeasonAndNumberDiffer() async throws {
    let service = makeService()
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let show = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1")?.bound(to: server))
    let files = [
      ServerMediaItem(id: "native-61", kind: .episode, seasonNumber: 1, episodeNumber: 61, externalIDs: ["tmdb": "161"], seriesID: "s1"),
      ServerMediaItem(id: "other", kind: .episode, seasonNumber: 4, episodeNumber: 1, externalIDs: ["tmdb": "401"], seriesID: "s1"),
    ]
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: files).forDisplay(group: "split")
    let selection = try XCTUnwrap(index.candidates(for: 161, series: 10, on: server).first)
    let child = FavoriteChild(series: show, season: 4, episode: .init(seriesID: 10, id: 161, listing: nil, groupID: "split"))
    let favorites = service.sessionScope.favorites
    let resolved = await favorites.resolve(child.selecting(selection))
    let target = try XCTUnwrap(resolved?.target)
    XCTAssertEqual(target.itemID, "native-61")
    try await favorites.set(true, for: target)
    XCTAssertEqual(backend.requests("/favorite").last?.body?["item_id"] as? String, "native-61")
    XCTAssertTrue(backend.requests("/api/v1/tmdb/10/4").isEmpty)
    XCTAssertTrue(backend.requests("/season-episodes").isEmpty)
    XCTAssertTrue(backend.requests("/seasons").isEmpty)
  }

  func testGroupedNumberMatchUsesThePanelFileAfterDetailConfirmsIt() async throws {
    let service = makeService()
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: "家里"))
    let show = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1")?.bound(to: server))
    let file = ServerMediaItem(id: "s1-2-3", kind: .episode, seasonNumber: 2, episodeNumber: 3, seriesID: "s1")
    let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: [file],
      lists: [.init(episodeGroup: nil, season: 2): [TmdbEpisode(id: 203, episodeNumber: 3)]],
      permitsNumberPlayback: true).forDisplay(group: "split")
    let candidate = try XCTUnwrap(index.candidates(for: 203, series: 10, on: server).first)
    XCTAssertEqual(candidate.match?.acceptsCardPlayback, false)
    let child = FavoriteChild(series: show, season: 4,
      episode: .init(seriesID: 10, id: 203, listing: nil, groupID: "split")).selecting(candidate)
    let favorites = service.sessionScope.favorites
    let result = await favorites.resolve(child)
    XCTAssertEqual(result?.target.itemID, "s1-2-3")
    backend.detailEpisodeID = "333"
    let conflict = await favorites.resolve(child)
    XCTAssertNil(conflict)
    XCTAssertTrue(backend.requests("/season-episodes").isEmpty)
  }

  func testGroupedEpisodeWithoutPlaybackUsesNativeTMDBNumbering() async throws {
    let service = makeService(playback: false)
    let result = await service.sessionScope.favorites.resolve(fourthSeasonEpisode())
    XCTAssertEqual(result?.target.itemID, "native-61")
    XCTAssertEqual(backend.requests("/season-episodes").compactMap { $0.query["season"] }, ["1"])
    XCTAssertEqual(backend.requests("/api/v1/tmdb/10/4").first?.query["episode_group"], "split")
    XCTAssertNil(backend.requests("/api/v1/tmdb/10/1").first?.query["episode_group"])
    XCTAssertEqual(backend.requests("/detail").first?.query["itemid"], "native-61")
  }

  func testSeasonAndEpisodeIDsComeFromTheSeries() async throws {
    let service = makeService()
    _ = try await makeModel(service)
    let favorites = service.sessionScope.favorites
    let second = FavoriteChild(series: local("s1"), season: 2)
    let season = await favorites.resolve(second)?.target
    XCTAssertEqual(season, local("s1-2"))
    XCTAssertTrue(backend.requests("/season-episodes").isEmpty, "单季面板不读取整剧的所有单集")
    let episode = await favorites.resolve(episodeChild(local("s1")))?.target
    XCTAssertEqual(episode, local("s1-2-3"))
    let missing = await favorites.resolve(episodeChild(local("s1"), season: 3))?.target
    XCTAssertNil(missing)
    XCTAssertEqual(backend.requests("/season-episodes").compactMap { $0.query["season"] }, ["2", "3"])
    backend.missing = ["s1"]
    await favorites.refresh(local("s1"))
    let afterRemoval = await favorites.resolve(second)?.target
    XCTAssertNil(afterRemoval, "本地剧集已移除，旧季集编号不能继续用于收藏")
  }

  func testUnavailableEpisodeMapDoesNotBlockSeasonFavorites() async throws {
    let service = makeService()
    _ = try await makeModel(service)
    let favorites = service.sessionScope.favorites
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))
    backend.failingPaths = ["/season-episodes"]
    let episode = await favorites.resolve(episodeChild(series))?.target
    XCTAssertNil(episode)
    let season = await favorites.resolve(FavoriteChild(series: series, season: 2))?.target
    XCTAssertEqual(season, series.child("s1-2"))
  }

  // MARK: - 季集编号和清单缓存

  func testConfirmedMappingsSurviveRestartButNotAccountSwitchOrThirtyDays() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let season = FavoriteChild(series: local("s1"), season: 2)
    let episode = episodeChild(local("s1"))
    let start = Date()
    func openBoth(day: Int, user: Int = 31) async throws {
      let api = makeService(playback: false, defaults: defaults, userID: user)
      let favorites = MediaFavorites(apiService: api, now: { start.addingTimeInterval(Double(day) * 86400) })
      let first = await favorites.resolve(season)
      let second = await favorites.resolve(episode)
      XCTAssertEqual(first?.target, local("s1-2"))
      XCTAssertEqual(second?.target, local("s1-2-3"))
      XCTAssertNotNil(api.accountData.favoriteMappingFile)
    }
    try await openBoth(day: 0)
    try await openBoth(day: 29)
    XCTAssertEqual(backend.requests("/seasons").count, 1)
    XCTAssertEqual(backend.requests("/season-episodes").count, 1)
    XCTAssertEqual(backend.requests("/detail").count, 2, "重启后仍核对这一集")
    try await openBoth(day: 29, user: 32)
    XCTAssertEqual(backend.requests("/seasons").count, 2)
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
    try await openBoth(day: 31)
    XCTAssertEqual(backend.requests("/seasons").count, 3)
    XCTAssertEqual(backend.requests("/season-episodes").count, 3, "读取不能续期")
  }

  func testMissingNewEpisodeOrSeasonRefreshesOnlyTheRelevantDirectory() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = local("s1")
    backend.episodeLists = [2: [.init("episode-3", 3, 203)]]
    let second = await favorites.resolve(.init(series: series, season: 2))
    let third = await favorites.resolve(episodeChild(series))
    XCTAssertEqual(second?.target, local("s1-2"))
    XCTAssertEqual(third?.target, local("episode-3"))
    backend.episodeLists = [2: [.init("episode-3", 3, 203), .init("episode-4", 4, 204)], 3: []]
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 204, episodeNumber: 4)], season: 2)
    let fourth = await favorites.resolve(.init(series: series, season: 2,
      episode: .init(seriesID: 10, id: 204, listing: list)))
    XCTAssertEqual(fourth?.target, local("episode-4"))
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
    XCTAssertEqual(backend.requests("/seasons").count, 1)
    let newSeason = await favorites.resolve(.init(series: series, season: 3))
    XCTAssertEqual(newSeason?.target, local("s1-3"))
    XCTAssertEqual(backend.requests("/seasons").count, 2)
  }

  func testCachedEpisodeRescannedAfterReplacementOrReidentification() async throws {
    for missing in [false, true] {
      backend.reset()
      let api = makeService(playback: false)
      let first = api.sessionScope.favorites
      let child = episodeChild(local("s1"))
      backend.episodeLists = [2: [.init("old", 3, 203)]]
      let original = await first.resolve(child)
      XCTAssertEqual(original?.target, local("old"))
      if missing { backend.missing = ["old"] }
      backend.episodeLists = [2: [.init("new", 3, 203), .init("old", 5, 205)]]
      let next = MediaFavorites(apiService: api)
      let result = await next.resolve(child)
      XCTAssertEqual(result?.target, local("new"))
      XCTAssertEqual(backend.requests("/season-episodes").count, 2)
      let last = await MediaFavorites(apiService: api).resolve(child)
      XCTAssertEqual(last?.target, local("new"))
      XCTAssertEqual(backend.requests("/season-episodes").count, 2)
    }
  }

  func testFirstOpenOfReplacedSiblingRefreshesListingAndEvictsMissingDetail() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = local("s1")
    backend.episodeLists = [2: [.init("first", 3, 203), .init("old", 4, 204)]]
    let first = await favorites.resolve(episodeChild(series))
    XCTAssertEqual(first?.target, local("first"))
    _ = try await favorites.detail(of: local("old"))
    backend.episodeLists = [2: [.init("first", 3, 203), .init("new", 4, 204)]]
    backend.missing = ["old"]
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 204, episodeNumber: 4)], season: 2)
    let result = await favorites.resolve(.init(series: series, season: 2,
      episode: .init(seriesID: 10, id: 204, listing: list)))
    XCTAssertEqual(result?.target, local("new"))
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
    do {
      _ = try await favorites.detail(of: local("old"))
      XCTFail("核对文件时已经确认它不存在，不能再显示旧详情")
    } catch let error as APIError {
      XCTAssertTrue(error.isNotFound)
    }
  }

  func testUnconfirmedEpisode404RereadsOnceWithoutRetryingSameDeletedID() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let child = episodeChild(local("s1"))
    backend.detailEpisodeID = ""
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("s1-2-3"))
    backend.missing = ["s1-2-3"]
    let missing = await favorites.resolve(child)
    XCTAssertNil(missing)
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
    XCTAssertEqual(backend.requests("/detail").count, 2)
  }

  func testGroupedSeasonKeepsLibrarySeasonWhenFirstCandidateWasReplaced() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let child = try fourthSeason(in: api)
    backend.episodeLists = [1: [], 4: [.init("old", 1, 161)]]
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("s1-4"))
    backend.missing = ["old"]
    backend.episodeLists = [1: [], 4: [.init("new", 1, 161)]]
    let refreshed = await favorites.resolve(child)
    XCTAssertEqual(refreshed?.target, local("s1-4"))
    XCTAssertEqual(refreshed?.librarySeason, 4)
    XCTAssertEqual(backend.requests("/season-episodes").filter { $0.query["season"] == "4" }.count, 2)
  }

  func testMissingGroupSeasonDoesNotReuseAStaleCatalogFromAnotherSeason() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let child = try fourthSeason(in: api)
    backend.missing = ["s1-1"]
    await favorites.refresh(local("s1-1"))
    let other = await favorites.resolve(.init(series: local("s1"), season: 2))
    XCTAssertEqual(other?.target, local("s1-2"))
    backend.seasonsOverride = #"[{"item_id":"replacement","season_number":1}]"#
    let result = await favorites.resolve(child)
    XCTAssertEqual(result?.target, local("replacement"))
    XCTAssertEqual(backend.requests("/seasons").count, 2)
  }

  func testLateSeasonCatalogCannotReviveAMissingSeasonAfterRestart() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let child = try fourthSeason(in: api)
    backend.seasonsOverride = #"[{"item_id":"old","season_number":1}]"#
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("old"))
    let gate = backend.holdNext("/seasons")
    defer { gate.signal() }
    let load = Task { await favorites.resolve(.init(series: local("s1"), season: 2)) }
    try await waitUntil { self.backend.requests("/seasons").count == 2 }
    backend.seasonsOverride = #"[{"item_id":"new","season_number":1},{"item_id":"second","season_number":2}]"#
    backend.missing = ["old"]
    await favorites.refresh(local("old"))
    gate.signal()
    _ = await load.value
    let restarted = await MediaFavorites(apiService: api).resolve(child)
    XCTAssertEqual(restarted?.target, local("new"))
  }

  func testEmptySeasonResponseWithoutPreviousMappingDoesNotCreateAFile() async throws {
    let api = makeService(playback: false)
    let file = try XCTUnwrap(api.accountData.favoriteMappingFile)
    backend.seasonsOverride = "[]"
    let child = FavoriteChild(series: local("s1"), season: 2)
    let empty = await api.sessionScope.favorites.resolve(child)
    XCTAssertNil(empty)
    FavoriteMappingStore.finishWrites()
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    backend.seasonsOverride = nil
    let result = await api.sessionScope.favorites.resolve(child)
    XCTAssertEqual(result?.target, local("s1-2"))
    FavoriteMappingStore.finishWrites()
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
  }

  func testDistinctNumbersWithSameListedTMDBIDRetireSingleFileMapping() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = local("s1")
    let child = episodeChild(series)
    backend.episodeLists = [2: [.init("original", 3, 203)]]
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("original"))
    backend.episodeLists = [2: [.init("original", 3, 203, listsID: true), .init("copy", 5, 203, listsID: true),
      .init("next", 4, 204)]]
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 204, episodeNumber: 4)], season: 2)
    let next = await favorites.resolve(.init(series: series, season: 2,
      episode: .init(seriesID: 10, id: 204, listing: list)))
    XCTAssertEqual(next?.target, local("next"))
    let result = await MediaFavorites(apiService: api).resolve(child)
    XCTAssertNil(result, "新清单中的两个集号都对应同一 TMDB 单集，不应沿用旧编号")
    XCTAssertEqual(backend.requests("/season-episodes").count, 3)
  }

  func testEpisodeReplacementWhileSeasonListingIsStillCached() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let child = episodeChild(local("s1"))
    backend.episodeLists = [2: [.init("old", 3, 203)]]
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("old"))
    backend.episodeLists = [2: [.init("new", 3, 203)]]
    backend.missing = ["old"]
    let replacement = await favorites.resolve(child)
    XCTAssertEqual(replacement?.target, local("new"))
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
  }

  func testConflictingVersionsRetireTheOldEpisodeMappingAcrossRestarts() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = local("s1")
    let child = episodeChild(series)
    backend.episodeLists = [2: [.init("original", 3, 203)]]
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("original"))
    backend.episodeLists = [2: [.init("original", 3, 203), .init("copy", 3, 203), .init("new", 4, 204)]]
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 204, episodeNumber: 4)], season: 2)
    let next = await favorites.resolve(.init(series: series, season: 2,
      episode: .init(seriesID: 10, id: 204, listing: list)))
    XCTAssertEqual(next?.target, local("new"))
    let ambiguous = await favorites.resolve(child)
    XCTAssertNil(ambiguous)
    let restarted = await MediaFavorites(apiService: api).resolve(child)
    XCTAssertNil(restarted, "清单已确认同集多版本，不能重新采用旧的单文件对应关系")
  }

  func testContradictorySeasonOwnerCannotBeRemembered() async throws {
    let api = makeService()
    let child = FavoriteChild(series: local("s1"), season: 2)
    backend.seasonsOverride = #"[{"item_id":"wrong","season_number":2,"series_id":"s2"}]"#
    let wrong = await api.sessionScope.favorites.resolve(child)
    XCTAssertNil(wrong)
    backend.seasonsOverride = nil
    let fresh = await MediaFavorites(apiService: api).resolve(child)
    XCTAssertEqual(fresh?.target, local("s1-2"))
  }

  func testLateFileCheckCannotRestoreAReplacedListing() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = local("s1")
    let child = episodeChild(series)
    backend.episodeLists = [2: [.init("old", 3, 203)]]
    let gate = backend.holdNext("/detail")
    defer { gate.signal() }
    let slow = Task { await favorites.resolve(child) }
    try await waitUntil { self.backend.requests("/detail").count == 1 }
    backend.episodeLists = [2: [.init("new", 3, 203), .init("next", 4, 204)]]
    let list = MoviePilotEpisode.list([TmdbEpisode(id: 204, episodeNumber: 4)], season: 2)
    let next = await favorites.resolve(.init(series: series, season: 2,
      episode: .init(seriesID: 10, id: 204, listing: list)))
    XCTAssertEqual(next?.target, local("next"))
    gate.signal()
    let outdated = await slow.value
    XCTAssertNil(outdated)
    let fresh = await MediaFavorites(apiService: api).resolve(child)
    XCTAssertEqual(fresh?.target, local("new"))
    XCTAssertEqual(backend.requests("/detail").filter { $0.query["itemid"] == "old" }.count, 1)
  }

  private func show(_ controller: UIViewController) throws -> (focus: UIFocusSystem, close: () -> Void) {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    return (try XCTUnwrap(UIFocusSystem.focusSystem(for: window)), {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    })
  }

  /// 这个面板只有一个按钮，初次获焦时还在加载。每次按下都触发当时的配置。
  private struct SheetPress: PrimitiveButtonStyle {
    let presses: PassthroughSubject<Void, Never>
    func makeBody(configuration: Configuration) -> some View {
      Button { configuration.trigger() } label: { configuration.label }
        .buttonStyle(.automatic)
        .onReceive(presses) { configuration.trigger() }
    }
  }

  func testExternalSeasonReplacementUpdatesOpenSheetWithoutSubmittingANewTarget() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))
    let child = FavoriteChild(series: series, season: 2)
    let first = await favorites.resolve(child)
    let old = try XCTUnwrap(first?.target)
    backend.missing = [old.itemID]
    backend.seasonsOverride = #"[{"item_id":"replacement","season_number":2,"series_id":"s1"}]"#
    let presses = PassthroughSubject<Void, Never>()
    var height: CGFloat = 0
    let button = ChildFavoriteButton(favorites: favorites, child: child)
      .buttonStyle(SheetPress(presses: presses))
      .frame(width: 550)
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
    let window = try show(UIHostingController(rootView: button))
    defer { window.close() }
    try await waitUntil { favorites.status(of: old) == .known(false) && window.focus.focusedItem != nil && height > 0 }
    try await Task.sleep(for: .milliseconds(100))
    let previousFocus = try XCTUnwrap(window.focus.focusedItem)
    let buttonHeight = height
    XCTAssertEqual(backend.requests("/seasons").count, 1, "重开面板继续复用映射")
    let waiting = backend.holdNext("/favorites/status")
    defer { waiting.signal() }
    presses.send()
    let replacement = try XCTUnwrap(series.child("replacement"))
    try await waitUntil { self.backend.requests("/favorites/status").count == 2 }
    XCTAssertEqual(favorites.status(of: old), .missing)
    XCTAssertEqual(backend.requests("/favorites/status").last?.query["item_id"], replacement.itemID)
    try await waitUntil { height > buttonHeight }
    XCTAssertTrue(window.focus.focusedItem === previousFocus, "重新定位时按钮保留焦点")
    waiting.signal()
    try await waitUntil { favorites.status(of: replacement) == .known(false) }
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertTrue(window.focus.focusedItem === previousFocus, "切换到新编号时焦点不跳")
    XCTAssertGreaterThan(height, buttonHeight, "新按钮下方仍显示未收藏的提示")
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
    presses.send()
    try await waitUntil { favorites.status(of: replacement) == .known(true) && height == buttonHeight }
    XCTAssertEqual(backend.favorites, ["replacement"])
  }

  func testExternalEpisodeRechecksConfirmedFileDespiteCachedListingAndDetail() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))
    let child = episodeChild(series)
    backend.episodeLists = [2: [.init("old", 3, 203, listsID: true)]]
    let resolved = await favorites.resolve(child)
    let old = try XCTUnwrap(resolved?.target)
    _ = try await favorites.detail(of: old)
    backend.episodeLists = [2: [.init("new", 3, 203, listsID: true)]]
    backend.missing = [old.itemID]
    await favorites.refresh(old)
    XCTAssertEqual(favorites.status(of: old), .known(false))
    let problem = await favorites.perform(try XCTUnwrap(favorites.presentation(of: old)), on: old)
    XCTAssertNotNil(problem)
    XCTAssertEqual(favorites.status(of: old), .missing)
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
    let updated = await favorites.resolve(child)
    let file = try XCTUnwrap(updated?.target)
    XCTAssertEqual(file.itemID, "new")
    try await favorites.set(true, for: file)
    XCTAssertEqual(backend.favorites, ["new"])
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
  }

  func testExternalEpisodeReuseOfIDAndTransientFailureDoNotWriteOrPreventRemoval() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let series = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "s1"))
    backend.episodeLists = [2: [.init("file", 3, 203, listsID: true)]]
    let first = await favorites.resolve(episodeChild(series))
    let file = try XCTUnwrap(first?.target)
    await favorites.refresh(file)
    let add = try XCTUnwrap(favorites.presentation(of: file))
    backend.failingPaths = ["/detail"]
    let failure = await favorites.perform(add, on: file)
    XCTAssertNotNil(failure)
    XCTAssertEqual(favorites.status(of: file), .known(false))
    backend.failingPaths = []
    backend.episodeLists = [2: [.init("file", 3, 999, listsID: true)]]
    let changed = await favorites.perform(add, on: file)
    XCTAssertNotNil(changed)
    XCTAssertEqual(favorites.status(of: file), .missing)
    XCTAssertTrue(backend.requests("/favorite").isEmpty)
    backend.favorites = ["file"]
    backend.missing = ["file"]
    backend.failingPaths = ["/detail", "/seasons"]
    await favorites.refresh(file)
    XCTAssertEqual(favorites.status(of: file), .known(true))
    try await favorites.set(false, for: file)
    XCTAssertTrue(backend.favorites.isEmpty)
  }

  @MainActor @Observable final class ChildProbe {
    nonisolated deinit {}
    var child: FavoriteChild
    @ObservationIgnored var heights: [CGFloat] = []
    @ObservationIgnored let presses = PassthroughSubject<Void, Never>()
    init(_ child: FavoriteChild) { self.child = child }
  }

  private struct ChildProbeView: View {
    let favorites: MediaFavorites
    let probe: ChildProbe
    var expected = false
    var watchMarks: ManualWatchMarks?
    var body: some View {
      ChildFavoriteButton(favorites: favorites, child: probe.child, expected: expected, watchMarks: watchMarks)
        .buttonStyle(SheetPress(presses: probe.presses))
        .frame(width: 550).fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { probe.heights.append($0) }
        .environment(\.scenePhase, .active)
    }
  }

  private func selectedChild(
    _ series: FavoriteTarget, on server: PlaybackServer, file: String = "s1-2-3", readAt time: TimeInterval = 1,
    match: UncertainEpisodeMatch? = nil
  ) -> FavoriteChild {
    var item = ServerMediaItem(id: file, kind: .episode, seasonNumber: 2, episodeNumber: 3, seriesID: "s1")
    item.episodeListingReadAt = Date(timeIntervalSince1970: time)
    return episodeChild(series).selecting(EpisodeFileCandidate(
      id: .init(server: server.name, itemID: item.id), destination: server.destination, series: 10, episode: 203,
      item: item, coverage: [], match: match, remembered: false))
  }

  func testEpisodeFavoriteStaysWhenTheSameFileIsReadAgain() async throws {
    let api = makeService()
    let favorites = api.sessionScope.favorites
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    let series = try XCTUnwrap(local("s1").bound(to: server))
    var match = UncertainEpisodeMatch(season: 2, episode: 3, episodeGroup: nil, airDate: .matches)
    match.permitsNumberPlayback = true
    let first = selectedChild(series, on: server, match: match)
    XCTAssertTrue(favorites.expects(first))
    XCTAssertFalse(favorites.expects(episodeChild(series)), "没有选中的文件，要联网才知道有没有条目")
    let probe = ChildProbe(first)
    let window = try show(UIHostingController(rootView: ChildProbeView(favorites: favorites, probe: probe)))
    defer { window.close() }
    try await waitUntil { favorites.status(of: self.local("s1-2-3")) != .unknown && (probe.heights.last ?? 0) > 0 }
    try await Task.sleep(for: .milliseconds(200))
    let before = probe.heights.count
    probe.child = selectedChild(series, on: server, readAt: 2, match: match)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(probe.heights.count, before, "只重读清单时按钮不能撤下再出现")
    probe.child = selectedChild(series, on: server, readAt: 3)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(probe.heights.count, before, "核对后确认是这一集，按钮也留在原位")
  }

  func testExpectedButtonsHoldTheirPlaceUntilTheLibraryAnswers() async throws {
    let api = makeService()
    _ = try await makeModel(api)
    let favorites = api.sessionScope.favorites
    backend.detailOverride = Self.seasonDetail
      .replacingOccurrences(of: "s1-1", with: "s1-2").replacingOccurrences(of: #""season_number":1"#, with: #""season_number":2"#)
    let gate = backend.holdNext("/seasons")
    defer { gate.signal() }
    let probe = ChildProbe(FavoriteChild(series: local("s1"), season: 2))
    let window = try show(UIHostingController(rootView: ChildProbeView(
      favorites: favorites, probe: probe, expected: true, watchMarks: api.sessionScope.watchMarks)))
    defer { window.close() }
    try await waitUntil { self.backend.requests("/seasons").count == 1 && window.focus.focusedItem != nil }
    try await Task.sleep(for: .milliseconds(100))
    let focused = try XCTUnwrap(window.focus.focusedItem)
    XCTAssertEqual(probe.heights.count, 1)
    XCTAssertGreaterThan(probe.heights.last ?? 0, 100, "收藏和标为已看都要先占住位置")
    XCTAssertTrue(backend.requests("/detail").isEmpty, "占位按钮不能拿整剧去读观看状态")
    probe.presses.send()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(backend.requests("/favorite").isEmpty, "占位时按下不能有动作")
    XCTAssertTrue(backend.requests("/detail").isEmpty)
    gate.signal()
    try await waitUntil { favorites.status(of: self.local("s1-2")) == .known(false) && !self.backend.requests("/detail").isEmpty }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(probe.heights.count, 1, "读到结果后按钮不能移动")
    XCTAssertTrue(window.focus.focusedItem === focused, "读到结果后焦点不跳")
    XCTAssertTrue(backend.requests("/favorite").isEmpty, "占位时的按下不能留到读完再执行")
    XCTAssertTrue(backend.requests("/played").isEmpty)
    probe.presses.send()
    try await waitUntil { self.backend.favorites == ["s1-2"] && !self.backend.requests("/played").isEmpty }
  }

  func testFavoriteFailureDoesNotFollowTheSelectionToAnotherFile() async throws {
    let api = makeService()
    let favorites = api.sessionScope.favorites
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.server(named: PlaybackServer.localName))
    let series = try XCTUnwrap(local("s1").bound(to: server))
    let probe = ChildProbe(selectedChild(series, on: server))
    let window = try show(UIHostingController(rootView: ChildProbeView(favorites: favorites, probe: probe, expected: true)))
    defer { window.close() }
    try await waitUntil { favorites.status(of: self.local("s1-2-3")) == .known(false) && (probe.heights.last ?? 0) > 0 }
    try await Task.sleep(for: .milliseconds(200))
    let plain = try XCTUnwrap(probe.heights.last)
    backend.failingPaths = ["/favorite"]
    probe.presses.send()
    try await waitUntil { (probe.heights.last ?? 0) > plain }
    probe.child = selectedChild(series, on: server, file: "other")
    try await waitUntil { probe.heights.last == plain }
  }

  func testExpectedButtonsLeaveWhenTheLibraryHasNoSuchSeason() async throws {
    let api = makeService()
    let favorites = api.sessionScope.favorites
    backend.seasonsOverride = "[]"
    let probe = ChildProbe(FavoriteChild(series: local("s1"), season: 2))
    let window = try show(UIHostingController(rootView: ChildProbeView(favorites: favorites, probe: probe, expected: true)))
    defer { window.close() }
    try await waitUntil { probe.heights.contains { $0 > 0 } && probe.heights.last == 0 }
  }

  func testMissingSeasonIsResolvedAgainInTheOpenSheet() async throws {
    let api = makeService(playback: false)
    let favorites = api.sessionScope.favorites
    let child = FavoriteChild(series: local("s1"), season: 2)
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("s1-2"))
    backend.missing = ["s1-2"]
    backend.seasonsOverride = #"[{"item_id":"replacement","season_number":2}]"#
    let window = try show(UIHostingController(rootView: ChildFavoriteButton(favorites: favorites, child: child)))
    defer { window.close() }
    let updated = local("replacement")
    try await waitUntil { favorites.status(of: updated) == .known(false) }
    XCTAssertEqual(favorites.status(of: local("s1-2")), .missing)
    XCTAssertEqual(self.backend.requests("/favorites/status").compactMap { $0.query["item_id"] }, ["s1-2", "replacement"])
    let again = await MediaFavorites(apiService: api).resolve(child)
    XCTAssertEqual(again?.target, updated)
    XCTAssertEqual(backend.requests("/seasons").count, 2)
  }

  func testEpisodeListingExpiresInTenMinutesWithoutPersistingAnUnconfirmedMatch() async throws {
    let api = makeService(playback: false)
    var now = Date()
    let favorites = MediaFavorites(apiService: api, now: { now })
    let child = episodeChild(local("s1"))
    backend.detailEpisodeID = ""
    let first = await favorites.resolve(child)
    XCTAssertEqual(first?.target, local("s1-2-3"))
    now.addTimeInterval(599)
    let second = await favorites.resolve(child)
    XCTAssertEqual(second?.target, first?.target)
    XCTAssertEqual(backend.requests("/season-episodes").count, 1)
    backend.episodeLists = [2: [.init("new", 3, 203)]]
    now.addTimeInterval(2)
    let third = await favorites.resolve(child)
    XCTAssertEqual(third?.target, local("new"))
    XCTAssertEqual(backend.requests("/season-episodes").count, 2)
    XCTAssertEqual(backend.requests("/detail").compactMap { $0.query["itemid"] }, ["s1-2-3", "s1-2-3", "new"])
  }

  func testFavoriteDetailSurvivesPageReentryAndIsEvictedByMissingStatus() async throws {
    let service = makeService()
    let target = local("s1-2")
    let first = try await makeModel(service).detail(of: target)
    let second = try await makeModel(service).detail(of: target)
    XCTAssertEqual(second.series_id, first.series_id)
    XCTAssertEqual(backend.requests("/detail").count, 1)
    backend.missing = ["s1-2"]
    await service.sessionScope.favorites.refresh(target)
    do {
      _ = try await makeModel(service).detail(of: target)
      XCTFail("已删除条目不能继续使用旧详情")
    } catch let error as APIError {
      XCTAssertTrue(error.isNotFound)
    }
  }

  func testFavoriteDetailsLimitConcurrentRequestsAndGiveNavigationPriority() async throws {
    let service = makeService()
    let model = try await makeModel(service)
    let favorites = service.sessionScope.favorites
    backend.episodeLists = [1: (1...7).map { .init("e\($0)", $0, 100 + $0) }]
    var gates: [DispatchSemaphore] = []
    var jobs: [Task<MoviePilotMediaItem, Error>] = []
    defer {
      for gate in gates { gate.signal() }
      for job in jobs { job.cancel() }
    }
    for number in 1...7 {
      if number <= 4 { gates.append(backend.holdNext("/detail")) }
      let target = local("e\(number)")
      jobs.append(Task { try await model.detail(of: target, forNavigation: number == 7) })
      if number <= 4 {
        try await waitUntil { self.backend.requests("/detail").count == number }
      } else {
        try await waitUntil { favorites.queuedDetailReads == number - 4 }
      }
    }
    XCTAssertEqual(backend.requests("/detail").count, 4)
    // e6 已在后台排队，点击后应沿用同一次读取，并领先于仍在等待的请求。
    let release = gates[0]
    Task { @MainActor in release.signal() }
    let opened = try await model.detail(of: local("e6"), forNavigation: true)
    XCTAssertEqual(opened.item_id, "e6")
    try await waitUntil { self.backend.requests("/detail").count == 7 }
    XCTAssertEqual(backend.requests("/detail").suffix(3).compactMap { $0.query["itemid"] }, ["e6", "e7", "e5"])
    for gate in gates.dropFirst() { gate.signal() }
    for job in jobs { _ = try await job.value }
  }

  func testSeasonNavigationReusesCardDetailUntilItsParentGoesMissing() async throws {
    let service = makeService()
    let model = try await makeModel(service)
    let row = try JSONDecoder().decode(MediaFavorite.self, from: Data("""
      {"server":"MoviePilot Local","item_id":"s1-2","item_type":"Season","title":"测试剧 第 2 季"}
      """.utf8))
    let display = try await model.detail(of: row.target)
    XCTAssertEqual(row.seasonTitle(seriesName: display.series_name), "测试剧 第 2 季")
    backend.detailOverride = #"{"item_id":"s1-2","item_type":"Season","title":"第二季","series_id":"s2","series_name":"新剧名"}"#
    for _ in 0..<2 {
      let cached = try await model.detail(of: row.target, forNavigation: true)
      XCTAssertEqual(cached.series_id, "s1")
    }
    XCTAssertEqual(backend.requests("/detail").count, 1)
    backend.missing = ["s1"]
    await service.sessionScope.favorites.refresh(local("s1"))
    let current = try await model.detail(of: row.target, forNavigation: true)
    XCTAssertEqual(current.series_id, "s2")
    let next = try await model.detail(of: row.target, forNavigation: true)
    XCTAssertEqual(next.series_id, "s2")
    XCTAssertEqual(backend.requests("/detail").count, 2)
  }

  func testUnavailableFavoriteCannotStayInTheReadingState() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let target = local("s1-2")
    XCTAssertTrue(favorites.presentation(of: target)?.isLoading == true)
    await favorites.refresh(target)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    XCTAssertNil(favorites.presentation(of: target))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    await favorites.refresh(target)
    XCTAssertEqual(favorites.presentation(of: target)?.target, true)
  }

  func testFavoriteDetailDoesNotMaskStatusChangesAndExpiresAfterTwelveHours() async throws {
    let service = makeService()
    _ = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    var date = Date()
    let model = MediaFavorites(apiService: service, now: { date })
    let target = local("s1-2")
    let season = try await model.detail(of: target)
    XCTAssertEqual(season.series_name, "测试剧")
    backend.detailOverride = #"{"item_id":"s1-2","item_type":"Season","title":"第二季","series_id":"s1","series_name":"新剧名"}"#
    backend.favorites = ["s1-2"]
    date.addTimeInterval(11 * 3600)
    let cached = try await model.detail(of: target)
    XCTAssertEqual(cached.series_name, "测试剧")
    await service.sessionScope.favorites.refresh(target)
    XCTAssertEqual(service.sessionScope.favorites.status(of: target), .known(true))
    date.addTimeInterval(3601)
    let fresh = try await model.detail(of: target)
    XCTAssertEqual(fresh.series_name, "新剧名")
    XCTAssertEqual(backend.requests("/detail").count, 2)
  }

  // MARK: - 收藏页

  func testRemovingVisibleFavoriteDuringPaginationRechecksThePageBoundary() async throws {
    for beforeQuery in [true, false] {
      backend.reset()
      backend.favorites = (0..<120).map { "m\($0)" }
      let service = makeService()
      let model = try await makeModel(service)
      model.loadInitialData()
      try await waitUntil { model.paginator.items.count == 48 }
      let gate = backend.holdNext("/favorites", beforeQuery: beforeQuery)
      defer { gate.signal() }
      let second = Task { await model.paginator.loadMore() }
      try await waitUntil { self.backend.requests("/favorites").count == 2 }
      let removed = model.paginator.items[5]
      let problem = await model.removeFavorite(removed)
      XCTAssertNil(problem)
      gate.signal()
      await second.value
      for _ in 0..<4 where model.paginator.hasMore { await model.paginator.loadMore() }
      XCTAssertEqual(model.paginator.items.count, 119)
      XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
      XCTAssertEqual(model.paginator.items[47].target.itemID, "m48")
      XCTAssertFalse(model.paginator.hasMore)
    }
  }

  func testCancelledUnseenItemCannotReturnFromSlowSecondPage() async throws {
    let service = makeService()
    backend.favorites = (0..<112).map { "m\($0)" }
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let gate = backend.holdNext("/favorites")
    defer { gate.signal() }
    let second = Task { await model.paginator.loadMore() }
    try await waitUntil { self.backend.requests("/favorites").count == 2 }
    let target = local("m55")
    try await service.sessionScope.favorites.set(false, for: target)
    gate.signal()
    await second.value
    XCTAssertEqual(service.sessionScope.favorites.status(of: target), .known(false))
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), Array(backend.favorites.prefix(96)))
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
  }

  func testSlowReloadCannotInsertANewItemAlreadyRemovedElsewhere() async throws {
    let service = makeService()
    backend.favorites = ["m1"]
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 1 }
    backend.favorites = ["m2", "m1"]
    let gate = backend.holdNext("/favorites")
    defer { gate.signal() }
    model.refresh()
    try await waitUntil { self.backend.requests("/favorites").count == 2 }
    try await service.sessionScope.favorites.set(false, for: local("m2"))
    backend.played = ["m1"]
    gate.signal()
    try await waitUntil { model.paginator.items.first?.played == true }
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["m1"])
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("m2")), .known(false))
  }

  func testOldLastPageCannotRemoveANewerPositiveStatus() async throws {
    let service = makeService()
    backend.favorites = ["m1", "m2"]
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 2 }
    let gate = backend.holdNext("/favorites")
    defer { gate.signal() }
    backend.favorites = ["m1"]
    model.refresh()
    try await waitUntil { self.backend.requests("/favorites").count == 2 }
    backend.favorites = ["m2", "m1"]
    await service.sessionScope.favorites.refresh(local("m2"))
    gate.signal()
    try await waitUntil { model.paginator.items.first?.target.itemID == "m2" }
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("m2")), .known(true))
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
  }

  func testSecondPageOfReloadIsNewerThanStatusStartedDuringFirstPage() async throws {
    let service = makeService()
    let favorites = service.sessionScope.favorites
    let model = try await makeModel(service)
    let all = (0..<80).map { "m\($0)" }
    backend.favorites = all
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    await model.paginator.loadMore()
    let first = backend.holdNext("/favorites")
    let stale = backend.holdNext("/favorites/status")
    defer { first.signal(); stale.signal() }
    model.refresh()
    try await waitUntil { self.backend.requests("/favorites").count == 3 }
    backend.favorites = all.filter { $0 != "m61" }
    let status = Task { await favorites.refresh(local("m61")) }
    try await waitUntil { self.backend.requests("/favorites/status").count == 1 }
    backend.favorites = all
    backend.played = ["m61"]
    first.signal()
    try await waitUntil { model.paginator.items.contains { $0.target.itemID == "m61" && $0.played } }
    stale.signal()
    await status.value
    XCTAssertEqual(favorites.status(of: local("m61")), .known(true))
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), all)
  }

  func testMissingEpisodeMovesFocusWithoutReloadingSheet() async throws {
    let service = makeService(playback: true)
    let model = try await makeModel(service)
    backend.listOverride = #"[{"server":"MoviePilot Local","item_id":"e1","item_type":"Episode","title":"第一集"}]"#
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 1 }
    let item = try XCTUnwrap(model.paginator.items.first)
    let favorites = service.sessionScope.favorites
    XCTAssertEqual(favorites.status(of: item.target), .known(true))
    backend.episodeLists = [1: [.init("e1", 1, 101)]]
    let server = try XCTUnwrap(service.sessionScope.playbackCoordinator.favoriteServers.first {
      $0.name == item.target.server
    })
    let movie = LibraryMovie(server: server, itemID: item.target.itemID, card: MediaServerPlayItem(item),
      library: .init(server: server, info: .favorites))
    let detail = LibraryMovieDetailModel(api: service, movie: movie)
    await detail.load()
    XCTAssertNotNil(detail.episodeTarget("e1"))
    backend.missing = ["e1"]
    let gate = backend.holdNext("/favorites/status")
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: LibraryEpisodeOptions(
      model: detail, api: service, play: { _ in XCTFail("不能自动播放") }, fileID: item.target.itemID))
    window.makeKeyAndVisible()
    defer {
      gate.signal()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitUntil { system.focusedItem != nil && self.backend.requests("/favorites/status").count == 1 }
    let play = try XCTUnwrap(system.focusedItem)
    gate.signal()
    try await waitUntil {
      favorites.status(of: item.target) == .missing && system.focusedItem != nil && system.focusedItem !== play
    }
    let remove = try XCTUnwrap(system.focusedItem)
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertTrue(system.focusedItem === remove)
    XCTAssertEqual(backend.requests("/favorites/status").count, 1)
    // 条目没了就没有版本和轨道可选，底部不留空带，正文铺到面板底边。
    func scrollView(in view: UIView) -> UIScrollView? {
      (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }
    let scroll = try XCTUnwrap(scrollView(in: window))
    XCTAssertGreaterThanOrEqual(
      scroll.convert(scroll.bounds, to: window).maxY, window.safeAreaLayoutGuide.layoutFrame.maxY - 0.5)
  }

  func testMissingEpisodeCanOnlyBeRemovedFromFavoritesSheet() async throws {
    let service = makeService(playback: false)
    let model = try await makeModel(service)
    backend.favorites = ["e1"]
    backend.listOverride = #"[{"server":"MoviePilot Local","item_id":"e1","item_type":"Episode","title":"第一集"}]"#
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 1 }
    let item = try XCTUnwrap(model.paginator.items.first)
    let favorites = service.sessionScope.favorites
    backend.missing = ["e1"]
    await favorites.refresh(item.target)
    XCTAssertNil(favorites.presentation(of: item.target))
    let action = try XCTUnwrap(favorites.presentation(of: item.target, allowsRemovingMissing: true, allowsAdding: false))
    XCTAssertEqual(action.target, false)
    let problem = await favorites.perform(action, on: item.target)
    XCTAssertNil(problem)
    XCTAssertTrue(backend.favorites.isEmpty)
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertNil(favorites.presentation(of: item.target, allowsRemovingMissing: true, allowsAdding: false))
    XCTAssertEqual(favorites.presentation(of: item.target)?.target, true)
  }

  func testPlexDetailUsesCatalogTypeForBothIDsAndRejectsAnotherType() async throws {
    backend.serverType = "plex"
    let service = makeService()
    let model = try await makeModel(service)
    let target = try XCTUnwrap(FavoriteTarget(server: "家里", itemID: "123", serverType: .plex))
    backend.detailOverride = """
      {"item_id":"/library/metadata/123","item_type":"Season","title":"第一季","season_number":1,
       "series_id":"/library/metadata/42","series_name":"剧名"}
      """
    let season = try await model.detail(of: target)
    XCTAssertEqual(season.item_id, "123")
    let show = try XCTUnwrap(MediaServerPlayItem(seriesOf: season))
    XCTAssertEqual(show.serverType, .plex)
    XCTAssertEqual(show.item_id?.value, "42")
    backend.detailOverride = #"{"item_id":"123","server_type":"emby","item_type":"Episode","title":"集"}"#
    do {
      _ = try await service.fetchFavoriteDetail(target)
      XCTFail("数字编号相同也不能接受另一种服务器的条目")
    } catch APIError.invalidResponse {}
  }

  func testLocalAndEmbyVerifyMissingLibraryItemEvenWithoutStrictIDPolicy() async throws {
    let service = makeService(playback: true)
    let coordinator = service.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog()
    XCTAssertEqual(catalog.playable.count, 2)
    XCTAssertFalse(catalog.requiresStrictMatch)
    backend.missing = ["gone"]
    let ref = MediaServerItemRef(itemID: "gone", server: PlaybackServer.localName)
    let expected = LibraryItemExpectation(mediaType: "电视剧", externalIDs: ["douban": "42"])
    let result = try await coordinator.locateLibraryItem(ref, expected: expected, catalog: catalog)
    XCTAssertNil(result)
    XCTAssertEqual(backend.requests("/detail").first?.query["itemid"], "gone")
    XCTAssertEqual(backend.requests("/detail").first?.query["server"], PlaybackServer.localName)
  }

  func testChangeDuringFirstLoadIsReconciledAfterTheSlowResponse() async throws {
    let service = makeService()
    backend.favorites = ["m1", "m2"]
    let model = try await makeModel(service)
    let gate = backend.holdNext("/favorites")
    defer { gate.signal() }
    model.loadInitialData()
    try await waitUntil { self.backend.requests("/favorites").count == 1 }
    try await service.sessionScope.favorites.set(false, for: local("m1"))
    gate.signal()
    try await waitUntil { model.paginator.items.map(\.target.itemID) == ["m2"] }
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("m1")), .known(false))
  }

  func testRemovingWhileBrowsingDoesNotSkipLaterFavorites() async throws {
    let service = makeService()
    backend.favorites = (0..<120).map { "m\($0)" }
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("m0")), .known(true), "列表里的都已收藏，不逐条读状态")
    XCTAssertTrue(backend.requests("/favorites/status").isEmpty)

    model.lastFocusedItemID = local("m5").gridID
    for id in ["m5", "m9"] {
      let item = try XCTUnwrap(model.paginator.items.first { $0.target.itemID == id })
      let problem = await model.removeFavorite(item)
      XCTAssertNil(problem)
    }
    XCTAssertEqual(model.paginator.items.count, 46)
    XCTAssertEqual(model.focusAfterRemoval, local("m6").gridID)
    for _ in 0..<4 { await model.paginator.loadMore() }
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites, "后面的收藏前移后不能漏掉")
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testFailedRemovalKeepsTheCard() async throws {
    let service = makeService()
    backend.favorites = ["m1", "m2"]
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 2 }
    backend.failingPaths = ["/favorite"]
    let problem = await model.removeFavorite(model.paginator.items[0])
    XCTAssertNotNil(problem)
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["m1", "m2"])
  }

  func testChangesMadeElsewhereShowUpWithoutReopeningThePage() async throws {
    let service = makeService()
    backend.favorites = ["m1", "m2"]
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 2 }

    // 在详情页取消，再收藏另一部。
    try await service.sessionScope.favorites.set(false, for: local("m1"))
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), ["m2"])
    try await service.sessionScope.favorites.set(true, for: local("m3"))
    try await waitUntil { model.paginator.items.map(\.target.itemID) == ["m3", "m2"] }

    // 在网页上取消，回到这一页时核对。
    backend.favorites = ["m3"]
    model.setPageActive(true)
    try await waitUntil { model.paginator.items.map(\.target.itemID) == ["m3"] }
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("m2")), .known(false))
    try await service.sessionScope.favorites.set(false, for: local("m3"))
    XCTAssertTrue(model.paginator.items.isEmpty)
  }

  func testRefreshInALongListKeepsThePositionUnlessTheOrderChanged() async throws {
    let service = makeService()
    backend.favorites = (0..<100).map { "m\($0)" }
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.count, 96)
    model.lastFocusedItemID = local("m60").gridID
    let identity = model.paginator.listIdentity
    backend.played = ["m60"]
    model.refresh()
    try await waitUntil { model.paginator.items[60].played }
    XCTAssertEqual(model.paginator.items.count, 96)
    XCTAssertEqual(model.paginator.listIdentity, identity)

    backend.favorites.insert("new", at: 0)
    model.refresh()
    try await waitUntil { model.paginator.items.first?.target.itemID == "new" }
    await model.paginator.loadMore()
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
  }

  func testReturningAfterARemovalFillsTheFirstPageInPlace() async throws {
    let service = makeService()
    backend.favorites = (0..<100).map { "m\($0)" }
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let identity = model.paginator.listIdentity
    try await service.sessionScope.favorites.set(false, for: local("m5"))
    model.setPageActive(true)
    try await waitUntil { model.paginator.items.count == 48 }
    XCTAssertEqual(model.paginator.listIdentity, identity, "不能整页重载，焦点会跳回开头")
    for _ in 0..<3 { await model.paginator.loadMore() }
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
  }

  func testRefreshReconcilesDeletionOutsideFirstPageAndDoesNotSkipNextItem() async throws {
    let service = makeService()
    backend.favorites = (0..<111).map { "m\($0)" }
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    await model.paginator.loadMore()
    model.lastFocusedItemID = local("m60").gridID
    backend.favorites.remove(at: 60)
    backend.played = ["m61"]
    model.refresh()
    try await waitUntil { model.paginator.items.contains { $0.target.itemID == "m61" && $0.played } }
    XCTAssertFalse(model.paginator.items.contains { $0.target.itemID == "m60" })
    XCTAssertEqual(model.focusAfterRemoval, local("m61").gridID)
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
  }

  func testRefreshCanGrowPastAPreviousShortLastPage() async throws {
    let service = makeService()
    backend.favorites = (0..<42).map { "m\($0)" }
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 42 }
    XCTAssertFalse(model.paginator.hasMore)
    backend.favorites = (0..<55).map { "m\($0)" }
    model.refresh()
    try await waitUntil { model.paginator.items.count == 48 }
    XCTAssertTrue(model.paginator.hasMore)
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.target.itemID), backend.favorites)
  }

  func testLocalItemsDisappearWhenSwitchingToLite() async throws {
    let service = makeService()
    backend.favorites = ["m1"]
    let model = try await makeModel(service)
    model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 1 }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    XCTAssertFalse(model.paginator.isRetired, "外部媒体库仍可使用收藏")
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertEqual(service.sessionScope.favorites.status(of: local("m1")), .unknown)
  }

  func testSeasonOpensItsSeries() async throws {
    let service = makeService()
    let model = try await makeModel(service)
    let season = try await model.detail(of: local("s1-2"))
    XCTAssertEqual(season.season_number, 2)
    let series = try XCTUnwrap(MediaServerPlayItem(seriesOf: season))
    XCTAssertEqual(series.item_id?.value, "s1")
    XCTAssertEqual(series.title, "测试剧")
    XCTAssertEqual(series.item_type, "Series")
  }

  func testDetailChecksTheRequestedIDAndCannotOutliveLocalAccess() async throws {
    let service = makeService()
    let model = try await makeModel(service)
    do {
      _ = try await model.detail(of: local("s1-1"))
      XCTFail("接口返回第 2 季，不能用它代替点选的第 1 季")
    } catch APIError.invalidResponse {}
    _ = try await model.detail(of: local("s1-2"))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    do {
      _ = try await model.detail(of: local("s1-2"))
      XCTFail("已经没有本地库访问权限，不能沿用缓存的详情")
    } catch is CancellationError {}
    XCTAssertEqual(backend.requests("/detail").count, 2)
  }

  // MARK: - 首页

  func testHomeShowsOneFavoritesCardAfterTheLibrariesWithoutARow() async throws {
    let service = makeService()
    let list = MediaLibraryListModel(apiService: service)
    await list.loadForSettings()
    XCTAssertEqual(list.libraries.map(\.name), ["家里电影", "本地电影", "我的收藏"])
    let card = try XCTUnwrap(list.libraries.last)
    XCTAssertTrue(card.isFavorites)
    XCTAssertEqual(card.id, "MoviePilot Local|favorites")
    XCTAssertTrue(MediaLibraryRowsModel(apiService: service).isHidden(card), "不生成「最新收藏」")
    XCTAssertTrue(backend.requests("/favorites").isEmpty, "首页不为收藏多发请求")
    list.saveOrder(list.libraries.reversed().map(\.id))
    XCTAssertEqual(list.visibleLibraries.first?.id, card.id)
    list.setEnabled(false, for: card.id)
    XCTAssertFalse(list.visibleLibraries.contains(where: \.isFavorites))
    list.setEnabled(true, for: card.id)
    XCTAssertEqual(list.visibleLibraries.first?.id, card.id)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    await list.loadForSettings()
    XCTAssertEqual(list.libraries.map(\.name), ["家里电影", "我的收藏"])
    XCTAssertEqual(list.visibleLibraries.first?.id, card.id)
  }

  func testAdministratorGetsTheLocalLibraryFromClients() async throws {
    let service = makeService(admin: true)
    let coordinator = service.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog()
    XCTAssertEqual(catalog.browsableServers.map(\.name), ["家里", "MoviePilot Local"])
    XCTAssertFalse(catalog.requiresStrictMatch, "多出内置库不能让单台外部服务器改用严格核对")

    backend.failingPaths = ["/clients"]
    let kept = try await coordinator.playbackServerCatalog(forceRefresh: true)
    XCTAssertEqual(kept.browsableServers.map(\.name), ["家里", "MoviePilot Local"], "偶发失败沿用上一份")

    let other = makeService(admin: true)
    let partial = try await other.sessionScope.playbackCoordinator.playbackServerCatalog()
    XCTAssertEqual(partial.browsableServers.map(\.name), ["家里"], "读不到内置库不影响其他服务器")
  }

  func testLocalAccessRemovedFromClientsClearsOpenFavoritesAndItsPendingWrite() async throws {
    let service = makeService(admin: true)
    backend.favorites = ["m1"]
    let model = try await makeModel(service)
    model.setPageActive(true)
    try await waitUntil { model.paginator.items.count == 1 }
    let favorites = service.sessionScope.favorites
    let second = FavoriteChild(series: local("s1"), season: 2)
    _ = await favorites.resolve(second)
    let gate = backend.holdNext("/favorite")
    defer { gate.signal() }
    let save = Task { try await favorites.set(true, for: local("m2")) }
    try await waitUntil { self.backend.requests("/favorite").count == 1 }
    backend.hasLocalAccess = false
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog(forceRefresh: true)
    XCTAssertEqual(catalog.browsableServers.map(\.name), ["家里"])
    XCTAssertFalse(model.paginator.isRetired, "外部媒体库仍可使用收藏")
    XCTAssertTrue(model.paginator.items.isEmpty)
    let stale = await favorites.resolve(second)?.target
    XCTAssertNil(stale)
    XCTAssertEqual(favorites.status(of: local("m1")), .unknown)
    gate.signal()
    _ = await save.result
    XCTAssertEqual(favorites.status(of: local("m2")), .unknown)
  }
}

/// 有状态的 MoviePilot 收藏接口替身。
private final class FavoritesBackend: @unchecked Sendable {
  struct Episode {
    let id: String
    let number: Int
    let tmdbID: Int

    let listsID: Bool

    init(_ id: String, _ number: Int, _ tmdbID: Int, listsID: Bool = false) {
      self.id = id
      self.number = number
      self.tmdbID = tmdbID
      self.listsID = listsID
    }

    // MP 通常只在详情里返回单集编号，单独覆盖清单也带编号的情况。
    func json(in season: Int, detail: Bool = false) -> String {
      let extra = detail || listsID ? #","tmdb_id":"\#(tmdbID)""# : ""
      return """
        {"item_id":"\(id)","item_type":"Episode","title":"单集","series_id":"s1","season_id":"s1-\(season)",
         "season_number":\(season),"episode_number":\(number)\(extra)}
        """
    }
  }

  struct Recorded {
    let path: String
    let query: [String: String]
    let body: [String: Any]?
  }

  private struct State {
    var hasLocalAccess = true
    var host = "one.invalid"
    var directItems: [String]?
    var serverType = "emby"
    var detailEpisodeID = "203"
    var episodeLists: [Int: [Episode]]?
    var favorites: [String] = []
    var serverNames: [String] = []
    var played = Set<String>()
    var missing = Set<String>()
    var failingPaths = Set<String>()
    var listOverride: String?
    var detailOverride: String?
    var detailByID: [String: String] = [:]
    var tmdbSeasons: String?
    var seasonsOverride: String?
    var movieInfo: String?
    var episodeMap = #"{"3":"s1-2-3"}"#
    var markBindings: String?
    var writeOverride: String?
    var failedWriteID: String?
    var recorded: [Recorded] = []
    var gates: [String: Gate] = [:]
  }

  private let lock = NSLock()
  private var state = State()

  private subscript<Value>(_ path: WritableKeyPath<State, Value>) -> Value {
    get { lock.withLock { state[keyPath: path] } }
    set { lock.withLock { state[keyPath: path] = newValue } }
  }

  var serverNames: [String] { get { self[\.serverNames] } set { self[\.serverNames] = newValue } }
  /// 按收藏时间倒序。
  var favorites: [String] { get { self[\.favorites] } set { self[\.favorites] = newValue } }
  var host: String { get { self[\.host] } set { self[\.host] = newValue } }
  var directItems: [String]? { get { self[\.directItems] } set { self[\.directItems] = newValue } }
  var serverType: String { get { self[\.serverType] } set { self[\.serverType] = newValue } }
  var detailEpisodeID: String { get { self[\.detailEpisodeID] } set { self[\.detailEpisodeID] = newValue } }
  var episodeLists: [Int: [Episode]]? { get { self[\.episodeLists] } set { self[\.episodeLists] = newValue } }
  var hasLocalAccess: Bool { get { self[\.hasLocalAccess] } set { self[\.hasLocalAccess] = newValue } }
  var played: Set<String> { get { self[\.played] } set { self[\.played] = newValue } }
  var missing: Set<String> { get { self[\.missing] } set { self[\.missing] = newValue } }
  /// 这些路径回 502。
  var failingPaths: Set<String> { get { self[\.failingPaths] } set { self[\.failingPaths] = newValue } }
  var listOverride: String? { get { self[\.listOverride] } set { self[\.listOverride] = newValue } }
  var detailOverride: String? { get { self[\.detailOverride] } set { self[\.detailOverride] = newValue } }
  var detailByID: [String: String] { get { self[\.detailByID] } set { self[\.detailByID] = newValue } }
  var tmdbSeasons: String? { get { self[\.tmdbSeasons] } set { self[\.tmdbSeasons] = newValue } }
  var movieInfo: String? { get { self[\.movieInfo] } set { self[\.movieInfo] = newValue } }
  var episodeMap: String { get { self[\.episodeMap] } set { self[\.episodeMap] = newValue } }
  var seasonsOverride: String? { get { self[\.seasonsOverride] } set { self[\.seasonsOverride] = newValue } }
  var failedWriteID: String? { get { self[\.failedWriteID] } set { self[\.failedWriteID] = newValue } }
  var markBindings: String? { get { self[\.markBindings] } set { self[\.markBindings] = newValue } }
  var writeOverride: String? { get { self[\.writeOverride] } set { self[\.writeOverride] = newValue } }

  func requests(_ path: String) -> [Recorded] { self[\.recorded].filter { $0.path == path } }
  func reset() { lock.withLock { state = State() } }

  typealias Gate = (signal: DispatchSemaphore, beforeQuery: Bool)

  /// 默认只推迟回包。beforeQuery 同时推迟取数，用来模拟服务端尚未执行分页查询。
  func holdNext(_ path: String, beforeQuery: Bool = false) -> DispatchSemaphore {
    let gate = DispatchSemaphore(value: 0)
    lock.withLock { state.gates[path] = (gate, beforeQuery) }
    return gate
  }

  func receive(_ request: Recorded) -> Gate? {
    lock.withLock {
      state.recorded.append(request)
      return state.gates.removeValue(forKey: request.path)
    }
  }

  func reply(_ request: Recorded) -> (status: Int, body: String) {
    lock.withLock {
      guard !state.failingPaths.contains(request.path) else { return (502, #"{"message":"连接失败"}"#) }
      let query = request.query
      switch request.path {
      case "/api/v1/system/setting/MediaServers":
        if state.directItems != nil {
          return (200, #"{"value":[{"name":"家里","type":"emby","enabled":true,"config":{"host":"https://favorites-tests.local","apikey":"key"}}]}"#)
        }
        return (200, #"{"value":[{"name":"家里","type":"emby","enabled":true,"config":{"host":"\#(state.host)"}}]}"#)
      case "/episodes/s1/2":
        return (200, state.episodeMap)
      case "/Items/movie/PlaybackInfo":
        if let info = state.movieInfo { return (200, info) }
        return (200, #"{"MediaSources":[{"Id":"main","ItemId":"movie","Container":"mkv"},{"Id":"alternate","ItemId":"other","Container":"mp4"}]}"#)
      case "/Users/u1/Items", "/Shows/s1/Episodes":
        return (200, #"{"Items":[\#((state.directItems ?? []).joined(separator: ","))]}"#)
      case "/exists":
        return (200, #"{"success":true,"data":{"item":{"id":"localSeries","server":"MoviePilot Local"}}}"#)
      case "/clients":
        if !state.serverNames.isEmpty {
          let names = state.serverNames.map { #"{"name":"\#($0)","type":"emby"}"# }
          return (200, "[\(names.joined(separator: ","))]")
        }
        if !state.hasLocalAccess { return (200, #"[{"name":"家里","type":"emby"}]"#) }
        return (200, #"[{"name":"家里","type":"\#(state.serverType)"},{"name":"MoviePilot Local","type":"local"}]"#)
      case "/latest", "/playing", "/browse":
        let type = query["server"] == "MoviePilot Local" ? "local" : state.serverType
        let item = #"{"item_id":"e2","item_type":"Episode","type":"电视剧","title":"第二集","server_type":"\#(type)","favorite":\#(state.favorites.contains("e2"))}"#
        if request.path == "/browse" { return (200, #"{"items":[\#(item)],"has_more":false}"#) }
        return (200, "[\(item)]")
      case "/library":
        let name = query["server"] == "MoviePilot Local" ? "本地电影" : "家里电影"
        return (200, #"[{"id":"7","name":"\#(name)","type":"电影"}]"#)
      case "/favorites":
        if let list = state.listOverride { return (200, list) }
        let page = Int(query["page"] ?? "") ?? 1, count = Int(query["count"] ?? "") ?? 20
        func owner(_ id: String) -> String {
          if !state.serverNames.isEmpty { return String(id.prefix { $0 != "-" }) }
          return id == "external" ? "家里" : "MoviePilot Local"
        }
        let filtered = state.favorites.filter { id in query["server"].map { $0 == owner(id) } ?? true }
        let items = filtered.dropFirst((page - 1) * count).prefix(count).map {
          let server = owner($0)
          return #"{"server":"\#(server)","item_id":"\#($0)","item_type":"Movie","type":"电影","title":"\#($0)","played":\#(state.played.contains($0))}"#
        }
        return (200, "[\(items.joined(separator: ","))]")
      case "/favorites/status":
        let id = query["item_id"] ?? ""
        if query["server"] == "MoviePilot Local", state.missing.contains(id) { return (404, #"{"detail":"媒体条目不存在"}"#) }
        return (200, #"{"success":true,"data":\#(state.favorites.contains(id))}"#)
      case "/account-bindings" where state.markBindings != nil:
        return (200, state.markBindings ?? "[]")
      case "/played":
        if let receipt = state.writeOverride { return (200, receipt) }
        guard let target = request.body?["played"] as? Bool else { return (422, "{}") }
        return (200, #"{"success":true,"data":\#(target)}"#)
      case "/favorite":
        if let receipt = state.writeOverride { return (200, receipt) }
        guard let id = request.body?["item_id"] as? String, let target = request.body?["favorite"] as? Bool else {
          return (422, "{}")
        }
        if id == state.failedWriteID { return (500, "{}") }
        state.favorites.removeAll { $0 == id }
        if target { state.favorites.insert(id, at: 0) }
        return (200, #"{"success":true,"data":\#(target)}"#)
      case "/api/v1/tmdb/10/4":
        return (200, #"[{"id":161,"season_number":1,"episode_number":1},{"id":162,"season_number":1,"episode_number":2}]"#)
      case "/api/v1/tmdb/10/1":
        switch query["episode_group"] {
        case "split", "short": return (200, #"[{"id":102,"season_number":1,"episode_number":2}]"#)
        case "mixed": return (200, #"[{"id":102,"season_number":1},{"id":202,"season_number":2}]"#)
        case "missing": return (200, #"[{"id":102,"season_number":1},{"id":202}]"#)
        default: return (200, #"[{"id":101,"season_number":1,"episode_number":1},{"id":161,"season_number":1,"episode_number":61}]"#)
        }
      case "/api/v1/media/seasons" where state.tmdbSeasons != nil:
        return (200, state.tmdbSeasons ?? "[]")
      case "/seasons":
        if let override = state.seasonsOverride { return (200, override) }
        if let lists = state.episodeLists {
          let rows = lists.keys.sorted().map {
            #"{"item_id":"s1-\#($0)","item_type":"Season","season_number":\#($0),"title":"第 \#($0) 季"}"#
          }
          return (200, "[\(rows.joined(separator: ","))]")
        }
        return (200, """
          {"success":true,"data":[{"item_id":"s1-1","season_number":1,"title":"第 1 季"},
           {"item_id":"s1-2","season_number":2,"title":"第 2 季"}]}
          """)
      case "/season-episodes":
        if let lists = state.episodeLists {
          let number = query["season"] ?? query["season_id"].map { String($0.dropFirst(3)) }
          guard let season = number.flatMap(Int.init) else { return (422, "{}") }
          let rows = lists[season, default: []].map { $0.json(in: season) }
          return (200, "[\(rows.joined(separator: ","))]")
        }
        if query["season"] == "1" {
          return (200, """
            [{"item_id":"native-1","item_type":"Episode","title":"第一集","series_id":"s1","season_number":1,"episode_number":1},
             {"item_id":"native-61","item_type":"Episode","title":"第六十一集","series_id":"s1","season_number":1,"episode_number":61}]
            """)
        }
        guard query["season"] == "2" else { return (200, "[]") }
        return (200, """
          {"success":true,"data":[{"item_id":"s1-2-3","item_type":"Episode","title":"第三集","series_id":"s1",
            "season_number":2,"episode_number":3}]}
          """)
      case "/detail":
        if let detail = state.detailByID[query["itemid"] ?? ""] { return (200, detail) }
        if let detail = state.detailOverride { return (200, detail) }
        if let id = query["itemid"], state.missing.contains(id) { return (404, "{}") }
        if state.episodeLists != nil, query["itemid"] == "s1" {
          return (200, #"{"item_id":"s1","item_type":"Series","title":"分季剧","tmdb_id":"10"}"#)
        }
        for (season, list) in state.episodeLists ?? [:] {
          if let episode = list.first(where: { $0.id == query["itemid"] }) {
            return (200, episode.json(in: season, detail: true))
          }
        }
        if query["itemid"] == "native-61" {
          return (200, """
            {"item_id":"native-61","item_type":"Episode","title":"第六十一集","series_id":"s1",
             "season_number":1,"episode_number":61,"tmdb_id":"161"}
            """)
        }
        if query["itemid"] == "s1-2-3" {
          return (200, """
            {"success":true,"data":{"item_id":"s1-2-3","item_type":"Episode","title":"第三集","series_id":"s1",
              "season_number":2,"episode_number":3,"tmdb_id":"\(state.detailEpisodeID)"}}
            """)
        }
        if query["server"] == "家里" {
          return (200, """
            {"success":true,"data":{"item_id":"s1-2","series_id":"s1","server":"家里","server_type":"emby",
             "item_type":"Season","title":"第 2 季","series_name":"Emby 剧","season_number":2}}
            """)
        }
        return (200, """
          {"success":true,"data":{"item_id":"s1-2","series_id":"s1","server":"MoviePilot Local","server_type":"local",
           "item_type":"Season","title":"第 2 季","series_name":"测试剧","season_number":2}}
          """)
      default:
        return (404, "{}")
      }
    }
  }
}

private final class FavoritesURLProtocol: URLProtocol {
  static let backend = FavoritesBackend()

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "favorites-tests.local" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let path = url.path.replacingOccurrences(of: "/api/v1/mediaserver", with: "")
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    let body = request.readBodyForTesting().flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let record = FavoritesBackend.Recorded(path: path, query: query, body: body)
    guard let gate = Self.backend.receive(record) else { return send(url, Self.backend.reply(record)) }
    let reply = gate.beforeQuery ? nil : Self.backend.reply(record)
    DispatchQueue.global().async(execute: DispatchWorkItem {
      _ = gate.signal.wait(timeout: .now() + 8)
      self.send(url, reply ?? Self.backend.reply(record))
    })
  }

  private func send(_ url: URL, _ reply: (status: Int, body: String)) {
    let response = HTTPURLResponse(
      url: url, statusCode: reply.status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
