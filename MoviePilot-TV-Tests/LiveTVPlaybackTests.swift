import Combine
import Foundation
import UIKit
import XCTest
import os

@testable import MoviePilot_TV

@MainActor
private final class FakeLivePlayback: LiveTVPlayback {
  nonisolated deinit {}
  var onEvent: ((LiveTVPlaybackEvent) -> Void)?
  var isPlayingWithoutPicture = false
  private(set) var loads: [String] = []
  private(set) var audioLoads: [Int?] = []
  var switchesAudioInPlace = false
  private(set) var audioSwitches: [Int] = []
  private(set) var isStopped = false
  private(set) var isPaused = false
  private(set) var seeks: [Int] = []

  func clear() { isStopped = true }
  func load(_ lease: LiveTVLease, audioTrackID: Int?) {
    loads.append(lease.url.lastPathComponent)
    audioLoads.append(audioTrackID)
    isStopped = false
  }
  func switchAudio(to id: Int) -> Bool {
    if switchesAudioInPlace { audioSwitches.append(id) }
    return switchesAudioInPlace
  }
  func play() { isPaused = false; onEvent?(.paused(false)) }
  func pause() { isPaused = true; onEvent?(.paused(true)) }
  func seek(behindLive seconds: TimeInterval) async {
    seeks.append(Int(seconds.rounded()))
    onEvent?(.timeshift(LiveTVTimeshift(behind: seconds.rounded(), depth: 600)))
  }
  func stop() { isStopped = true }
}

/// 像 Emby 一样要打开、归还的来源，频道跟着账号走。
@MainActor
private final class FakeLeasedProvider: LiveTVProvider {
  nonisolated deinit {}
  let isAccountBound = true
  let lineup: [LiveTVChannel]
  var openDelay: Duration = .zero
  private(set) var events: [String] = []

  init(lineup: [LiveTVChannel]) { self.lineup = lineup }

  func channels() async throws -> LiveTVPlaylist { LiveTVPlaylist(channels: lineup, guideURLs: []) }
  func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]? { nil }
  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
    events.append("开\(channel.name)")
    // 取消了也要等到服务器打开。
    let delay = openDelay
    await Task { try? await Task.sleep(for: delay) }.value
    return LiveTVLease(url: channel.streams[index].url!, onClose: { await self.close(channel.name) })
  }
  private func close(_ name: String) async {
    // 请求在已经取消的任务里发不出去。
    if Task.isCancelled { return }
    try? await Task.sleep(for: .milliseconds(20))
    events.append("还\(name)")
  }
}

/// 直播源的保存和更新、「直播」页什么时候出现，以及播放时换台、换线路、重连。
@MainActor
final class LiveTVPlaybackTests: XCTestCase {
  nonisolated deinit {}

  private var defaults: UserDefaults!
  private var suiteName = ""
  private var keychainService = ""
  private var cacheURL: URL!
  private var manager: SessionManager!

  override func setUp() async throws {
    suiteName = "LiveTVPlaybackTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
    cacheURL = FileManager.default.temporaryDirectory.appending(path: "\(suiteName)/snapshot.plist")
    manager = APIService.isolatedManager()
    keychainService = suiteName
  }

  override func tearDown() async throws {
    defaults.removePersistentDomain(forName: suiteName)
    _ = KeychainHelper.shared.delete(service: keychainService, account: "dispatcharrAPIKey")
    try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent())
    manager = nil
  }

  private nonisolated static func channel(_ name: String, group: String = "央视", streams: Int = 1) -> LiveTVChannel {
    LiveTVChannel(
      id: "\(group)\u{1F}\(name)", name: name, groups: [group], logo: nil, guideID: nil, guideName: nil,
      streams: (0..<streams).map {
        LiveTVStream(url: URL(string: "http://live.test/\(name)-\($0 + 1)")!, label: nil, headers: [:])
      })
  }

  private nonisolated static let lineup = [
    channel("甲"), channel("乙", streams: 3), channel("丙"), channel("丁", group: "地方"),
  ]

  private func store(
    playlist: @escaping @Sendable (URL) async throws -> LiveTVPlaylist = { _ in
      LiveTVPlaylist(channels: lineup, guideURLs: [URL(string: "http://epg.test/own.xml")!])
    },
    guide: @escaping @Sendable ([URL], [LiveTVChannel], Date) async throws -> [String: [LiveTVProgram]] = {
      _, channels, now in
      [channels[0].id: [LiveTVProgram(
        title: "新闻", subtitle: nil, overview: nil, category: nil, start: now.addingTimeInterval(-60),
        end: now.addingTimeInterval(600))]]
    }
  ) -> LiveTVStore {
    self.store { source in
      guard case .playlist(let address) = source else { return FakeLeasedProvider(lineup: Self.lineup) }
      return M3ULiveTVProvider(address: address, loader: LiveTVLoader(playlist: playlist, guide: guide))
    }
  }

  private func store(provider: @escaping @MainActor (LiveTVSource) -> any LiveTVProvider) -> LiveTVStore {
    LiveTVStore(defaults: defaults, keychainService: keychainService, cacheURL: cacheURL, makeProvider: provider)
  }

  private let source = LiveTVSource.playlist(LiveTVPlaylistAddress(playlist: "list.test/tv.m3u"))

  private func wait(_ reason: String, _ condition: () -> Bool) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), reason)
  }

  // MARK: 直播源

  func testConnectSavesSourceAndLoadsGuideOfPlaylist() async throws {
    let store = store()
    let count = try await store.connect(source)
    XCTAssertEqual(count, 4)
    XCTAssertEqual(store.groups, ["央视", "地方"])
    await store.refresh()
    XCTAssertEqual(store.program(on: Self.lineup[0].id)?.title, "新闻")

    let restored = self.store(playlist: { _ in throw LiveTVSourceError.unreachable })
    XCTAssertTrue(restored.isConfigured)
    await restored.refreshIfNeeded()
    XCTAssertEqual(restored.channels, Self.lineup, "没过期时用本地保存的，不重新下载")
    XCTAssertNil(restored.playlistError)
  }

  func testFailedGuideDoesNotBlockChannelsOrDelayRecovery() async throws {
    let downloads = OSAllocatedUnfairLock(initialState: 0)
    let first = store(guide: { _, _, _ in
      downloads.withLock { $0 += 1 }
      throw LiveTVSourceError.unreachable
    })
    _ = try await first.connect(source)
    await first.refresh()
    XCTAssertNotNil(first.guideError)
    XCTAssertNil(first.updatedAt)
    XCTAssertEqual(first.channels.count, 4)
    let tried = downloads.withLock { $0 }
    await first.refreshIfNeeded()
    XCTAssertEqual(downloads.withLock { $0 }, tried, "看完一个频道回来，不能马上又下载一遍")
    await first.refreshIfNeeded(now: Date().addingTimeInterval(31 * 60))
    XCTAssertEqual(downloads.withLock { $0 }, tried + 1)
    let reopened = store()
    await reopened.refreshIfNeeded()
    XCTAssertEqual(reopened.program(on: Self.lineup[0].id)?.title, "新闻")
    XCTAssertNil(reopened.guideError)
  }

  func testMissingGuideIsRetriedUntilItArrivesThenLeftAlone() async throws {
    let start = Date().addingTimeInterval(-60)
    let program = LiveTVProgram(
      title: "新闻", subtitle: nil, overview: nil, category: nil, start: start, end: start.addingTimeInterval(6 * 3600))
    let state = OSAllocatedUnfairLock(initialState: (downloads: 0, covered: 1))
    let store = store(guide: { _, channels, _ in
      let covered = state.withLock { $0.downloads += 1; return $0.covered }
      return Dictionary(uniqueKeysWithValues: channels.prefix(covered).map { ($0.id, [program]) })
    })
    func downloads() -> Int { state.withLock { $0.downloads } }
    func later(_ minutes: Double) -> Date { Date().addingTimeInterval(minutes * 60) }
    _ = try await store.connect(source)
    await store.refresh()
    let first = downloads()

    await store.refreshIfNeeded(isEntering: false, now: later(2))
    XCTAssertEqual(downloads(), first, "停在页面上时不用每分钟都下载")
    await store.refreshIfNeeded(now: later(2))
    XCTAssertEqual(downloads(), first + 1, "大多数频道没有节目，再进来就重新取")
    state.withLock { $0.covered = 4 }
    await store.refreshIfNeeded(isEntering: false, now: later(6))
    XCTAssertEqual(store.programs.count, 4, "停在页面上也会自己补上")

    let filled = downloads()
    await store.refreshIfNeeded(now: later(10))
    XCTAssertEqual(downloads(), filled, "节目单齐了就不用总是下载")
    nonisolated(unsafe) var redraws = 0
    withObservationTracking { _ = store.programs } onChange: { redraws += 1 }
    await store.refreshIfNeeded(now: later(31))
    XCTAssertEqual(downloads(), filled + 1)
    XCTAssertEqual(redraws, 0, "取回来的没有变化，页面不重画")
    await store.refreshIfNeeded(now: later(7 * 60))
    XCTAssertEqual(downloads(), filled + 2, "手上的节目都播完了")
  }

  func testSourceWithoutGuideIsNotRetried() async throws {
    let downloads = OSAllocatedUnfairLock(initialState: 0)
    let store = store(playlist: { _ in
      downloads.withLock { $0 += 1 }
      return LiveTVPlaylist(channels: Self.lineup, guideURLs: [])
    })
    _ = try await store.connect(source)
    await store.refresh()
    let first = downloads.withLock { $0 }
    await store.refreshIfNeeded(now: Date().addingTimeInterval(10 * 60))
    XCTAssertEqual(downloads.withLock { $0 }, first)
  }

  func testGuideArrivingKeepsFocusedChannelInPlace() async throws {
    let channels = (1...40).map { Self.channel("频道\($0)") }
    let hasGuide = OSAllocatedUnfairLock(initialState: false)
    let start = Date().addingTimeInterval(-60)
    let store = store(
      playlist: { _ in LiveTVPlaylist(channels: channels, guideURLs: [URL(string: "http://epg.test/own.xml")!]) },
      guide: { _, channels, _ in
        guard hasGuide.withLock({ $0 }) else { return [:] }
        return Dictionary(uniqueKeysWithValues: channels.map { channel in
          (channel.id, (0..<40).map { index in
            LiveTVProgram(
              title: "\(channel.name)-\(index)", subtitle: nil, overview: nil, category: nil,
              start: start.addingTimeInterval(Double(index) * 3600), end: start.addingTimeInterval(Double(index + 1) * 3600))
          })
        })
      })
    _ = try await store.connect(source)
    await store.refresh()

    let model = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    let controller = LiveGuideViewController(
      model: model, actions: .init(play: { _ in }, showDetails: { _, _ in }, showReplay: { _ in }, confirmStop: { _ in }))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      previous?.makeKeyAndVisible()
    }
    controller.runsClock = true
    await wait("节目单拿到焦点") { controller.holdsFocus }
    func focusedRow() -> Int? {
      (UIFocusSystem.focusSystem(for: window)?.focusedItem as? UICollectionViewCell)
        .flatMap { controller.gridView.indexPath(for: $0)?.section }
    }
    model.anchorChannelID = channels[20].id
    controller.gridView.scrollToItem(at: IndexPath(item: 0, section: 20), at: .centeredVertically, animated: false)
    controller.gridView.layoutIfNeeded()
    controller.redirectFocus(to: IndexPath(item: try XCTUnwrap(controller.anchoredItem(in: 20)), section: 20))
    await wait("焦点停在第 21 个频道") { focusedRow() == 20 }
    try await Task.sleep(for: .milliseconds(500))
    let offset = controller.gridView.contentOffset

    hasGuide.withLock { $0 = true }
    await store.refresh()
    await wait("节目自己出现") { controller.gridView.numberOfItems(inSection: 20) > 30 }
    await wait("焦点还在原来的频道") { focusedRow() == 20 }
    await wait("信息条换成正在播的节目") { model.heroProgram?.title == "频道21-0" }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(controller.gridView.contentOffset, offset, "画面没有跳")
    XCTAssertEqual(focusedRow(), 20)
  }

  func testUnusableAddressIsNotSaved() async {
    let store = store(playlist: { _ in throw LiveTVSourceError.notPlaylist })
    for (source, expected) in [
      (source, LiveTVSourceError.notPlaylist),
      (.playlist(LiveTVPlaylistAddress(playlist: "ftp://x")), .invalidAddress),
      (.playlist(LiveTVPlaylistAddress(playlist: "a.test", guide: "ftp://x")), .invalidAddress),
    ] {
      do {
        _ = try await store.connect(source)
        XCTFail("不该保存")
      } catch { XCTAssertEqual(error as? LiveTVSourceError, expected) }
    }
    XCTAssertFalse(store.isConfigured)
    XCTAssertFalse(self.store().isConfigured)
  }

  func testFailedRefreshKeepsChannelsAndRemovalClearsEverything() async throws {
    let fails = OSAllocatedUnfairLock(initialState: false)
    let store = store(playlist: { _ in
      if fails.withLock({ $0 }) { throw LiveTVSourceError.unreachable }
      return LiveTVPlaylist(channels: Self.lineup, guideURLs: [])
    })
    _ = try await store.connect(source)
    await store.refresh()
    fails.withLock { $0 = true }
    await store.refresh()
    XCTAssertEqual(store.channels.count, 4)
    XCTAssertEqual(store.playlistError, LiveTVSourceError.unreachable.message)

    store.removeSource()
    XCTAssertFalse(store.isConfigured)
    XCTAssertTrue(store.channels.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path(percentEncoded: false)))
  }

  func testSavedKeyCanOnlyBeReusedAtOriginalBaseURL() {
    let saved = LiveTVSource.dispatcharr(.init(address: "https://home.test/dvr", apiKey: "secret"))
    XCTAssertEqual(DispatcharrServer(address: "https://home.test/dvr/").resolved(using: saved).apiKey, "secret")
    for address in ["https://other.test/dvr", "http://home.test/dvr", "https://home.test/new"] {
      XCTAssertTrue(DispatcharrServer(address: address).resolved(using: saved).apiKey.isEmpty)
    }
  }

  func testAPIKeyStaysOutOfDefaultsAndCache() async throws {
    let source = LiveTVSource.dispatcharr(DispatcharrServer(address: "192.168.1.2:9191", apiKey: "secret-key"))
    let makeProvider: @MainActor (LiveTVSource) -> any LiveTVProvider = { _ in
      M3ULiveTVProvider(
        address: LiveTVPlaylistAddress(playlist: "list.test"),
        loader: LiveTVLoader(
          playlist: { _ in LiveTVPlaylist(channels: Self.lineup, guideURLs: []) }, guide: { _, _, _ in [:] }))
    }
    let store = self.store(provider: makeProvider)
    _ = try await store.connect(source)
    await store.refresh()
    let saved = try [XCTUnwrap(defaults.data(forKey: "liveTV.source")), Data(contentsOf: cacheURL)]
    for data in saved { XCTAssertNil(data.range(of: Data("secret-key".utf8))) }

    let restored = self.store(provider: makeProvider)
    XCTAssertEqual(restored.source, source, "重新打开后密钥还在")
    await restored.refreshIfNeeded()
    XCTAssertEqual(restored.updatedAt, store.updatedAt, "本地保存的仍然能用")
    restored.removeSource()
    XCTAssertNil(KeychainHelper.shared.read(service: keychainService, account: "dispatcharrAPIKey"))
  }

  func testAccountBoundChannelsAreNotKeptForNextAccount() async throws {
    let store = store()
    _ = try await store.connect(.emby(server: "家里"))
    await store.refresh()
    XCTAssertEqual(store.channels.count, 4)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path(percentEncoded: false)))
    store.accountDidChange()
    XCTAssertTrue(store.channels.isEmpty)
    XCTAssertTrue(store.isConfigured)
    await store.refreshIfNeeded()
    XCTAssertEqual(store.channels.count, 4, "换账号后重新读")

    _ = try await store.connect(source)
    store.accountDidChange()
    XCTAssertEqual(store.channels.count, 4, "自己填的播放列表和账号无关")
  }

  func testPageShowsWithoutSourceUntilTurnedOffPerAccount() {
    let service = manager.current
    func signIn(_ id: Int) {
      service.currentUserForTesting = Token(
        access_token: "token", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil, user_id: id,
        user_name: "user\(id)", avatar: nil)
    }
    service.baseURLForTesting = "https://live-page.local"
    service.tokenForTesting = "token"
    signIn(1)
    defer {
      signIn(1)
      service.accountData.setData(nil, for: .showsLiveTVPage)
    }
    let content = ContentViewModel(
      manager: manager, liveTV: store(), compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    XCTAssertTrue(content.visibleTabs.contains(.liveTV), "没有直播源也在")

    let settings = SystemViewModel(apiService: service)
    var updates = 0
    let subscription = content.objectWillChange.sink { updates += 1 }
    settings.showsLiveTVPage = false
    XCTAssertFalse(content.visibleTabs.contains(.liveTV))
    XCTAssertEqual(updates, 1, "导航栏要跟着更新")
    subscription.cancel()

    signIn(2)
    XCTAssertTrue(content.visibleTabs.contains(.liveTV), "一个人关掉不影响别的账号")
  }

  func testFavoritesBecomeFirstCategory() async throws {
    let store = store()
    _ = try await store.connect(source)
    let guide = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    XCTAssertEqual(guide.categories, [.all, .group("央视"), .group("地方")])
    guide.favorites.toggle(Self.lineup[2])
    XCTAssertEqual(guide.category, .favorites)
    XCTAssertEqual(guide.channels.map(\.name), ["丙"])
    guide.favorites.toggle(Self.lineup[2])
    XCTAssertEqual(guide.category, .all, "取消最后一个收藏后回到全部")
  }

  /// 让焦点引擎实际进到节目格，再从远处的未来时段返回另一个频道。
  func testGuideReturnsToCurrentProgramAfterChangingChannel() async throws {
    let lineup = (0..<40).map { Self.channel("频道 \($0)", group: $0 < 20 ? "央视" : "地方") }
    let (signal, gate) = AsyncStream<Void>.makeStream()
    defer { gate.finish() }
    let store = store(
      playlist: { _ in LiveTVPlaylist(channels: lineup, guideURLs: [URL(string: "https://guide.test/epg")!]) },
      guide: { _, channels, now in
        var iterator = signal.makeAsyncIterator()
        _ = await iterator.next()
        let start = LiveGuideAxis.floorToSlot(now)
        let programs = (0..<32).map { index in
          LiveTVProgram(
            title: "节目 \(index)", subtitle: nil, overview: nil, category: nil,
            start: start.addingTimeInterval(Double(index) * 1800),
            end: start.addingTimeInterval(Double(index + 1) * 1800))
        }
        return Dictionary(uniqueKeysWithValues: channels.map { ($0.id, programs) })
      })
    _ = try await store.connect(source)
    let model = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    let controller = LiveGuideViewController(
      model: model, actions: .init(
        play: { _ in }, showDetails: { _, _ in }, showReplay: { _ in }, confirmStop: { _ in }))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    defer {
      window.isHidden = true
      previous?.makeKeyAndVisible()
    }
    window.rootViewController = controller
    controller.runsClock = true
    window.makeKeyAndVisible()
    let grid = controller.gridView
    func focused() -> IndexPath? {
      guard let cell = UIFocusSystem.focusSystem(for: window)?.focusedItem as? LiveGuideProgramCell else { return nil }
      return grid.indexPath(for: cell)
    }
    await wait("焦点进入节目单") { focused() != nil }
    XCTAssertEqual(focused()?.section, 0)
    // 频道先出现，随后更长的节目单替换空格，同一时间的节目序号会变化。
    model.anchor = .at(model.axis.start.addingTimeInterval(3900))
    gate.yield()
    await wait("载入节目单后仍在所选时段") {
      focused()?.item == controller.anchoredItem(in: 0) && model.heroProgram?.title == "节目 2"
    }
    // 开头滚出屏幕的节目，往左先翻回开头，再按才离开。
    controller.scrollGrid(to: model.axis.start.addingTimeInterval(3600))
    XCTAssertFalse(controller.revealStart(of: IndexPath(item: 2, section: 0)))
    XCTAssertTrue(controller.revealStart(of: IndexPath(item: 0, section: 0)))
    XCTAssertEqual(controller.gridTargetX, 0)
    XCTAssertTrue(controller.revealStart(of: IndexPath(item: 0, section: 0)), "翻完之前不放行")
    await wait("翻回开头") { grid.contentOffset.x < 1 }
    XCTAssertFalse(controller.revealStart(of: IndexPath(item: 0, section: 0)))
    grid.setContentOffset(CGPoint(x: LiveGuideMetrics.slotWidth * 12, y: 0), animated: false)
    grid.layoutIfNeeded()
    XCTAssertGreaterThan(grid.contentOffset.x, grid.bounds.width)
    model.anchor(to: lineup[35].id, in: .all)
    model.anchor = .live
    controller.prepareForReturnFromPlayer()
    let target = try XCTUnwrap(controller.anchoredItem(in: 35))
    let desired = IndexPath(item: target, section: 35)
    await wait("焦点落到换台后的当前节目") { focused() == desired }
    XCTAssertEqual(focused(), desired)
    XCTAssertEqual(controller.focusedChannelRow, 35)
    controller.runsClock = false
    XCTAssertNil(controller.focusedChannelRow, "详情盖住节目单后，底层不再响应播放键")
    XCTAssertNotNil(grid.cellForItem(at: desired))
    XCTAssertLessThan(grid.contentOffset.x, LiveGuideMetrics.slotWidth)
    XCTAssertEqual(model.heroProgram, store.program(on: lineup[35].id))
    XCTAssertEqual(model.heroChannel?.id, lineup[35].id)
    XCTAssertEqual(controller.channelView.contentOffset.y, grid.contentOffset.y, accuracy: 1)

    // 整页覆盖后换分类，从另一个频道返回。
    let cover = UIViewController()
    cover.modalPresentationStyle = .fullScreen
    await withCheckedContinuation { done in
      controller.present(cover, animated: false) { done.resume() }
    }
    model.anchor(to: lineup[27].id, in: .group("地方"))
    controller.prepareForReturnFromPlayer()
    controller.runsClock = true
    await withCheckedContinuation { done in
      cover.dismiss(animated: false) { done.resume() }
    }
    await wait("返回新分类中对应的频道") {
      focused()?.section == 7 && controller.focusedChannelRow == 7 && model.heroChannel?.id == lineup[27].id
    }
    XCTAssertEqual(controller.focusedChannelRow, 7)
    XCTAssertEqual(model.category, .group("地方"))

    controller.prepareForReturnFromPlayer()
    await Task.yield()
    XCTAssertNil(controller.restoreDeadline, "同一格返回后不要再校正下一次方向键")
    let sideIndex = try XCTUnwrap(controller.categories.firstIndex(of: .all))
    controller.collectionView(controller.categoryView, didSelectItemAt: IndexPath(item: sideIndex, section: 0))
    controller.cancelCategoryChange()
    XCTAssertEqual(model.category, .all, "点选分类立即生效，不受随后焦点离开的影响")
  }

  func testGuideOpensOnLastWatchedChannel() async throws {
    let store = store()
    _ = try await store.connect(source)
    let service = manager.current
    service.baseURLForTesting = "https://live-tests.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil, user_id: 1,
      user_name: "user", avatar: nil)
    let keys: [AccountPreferenceID] = [.liveTVFavorites, .liveTVLastChannel]
    for key in keys { service.accountData.setData(nil, for: key) }
    defer { for key in keys { service.accountData.setData(nil, for: key) } }
    func guide() -> LiveGuideModel {
      LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    }
    let first = guide()
    first.anchorToLastWatched()
    XCTAssertNil(first.anchorChannelID, "没看过就从第一个开始")
    first.favorites.toggle(Self.lineup[0])
    first.favorites.recordWatched(Self.lineup[2])

    let other = LiveTVFavorites(apiService: manager.current, source: .emby(server: "B"))
    XCTAssertFalse(other.contains(Self.lineup[0]))
    XCTAssertNil(other.lastWatchedID)
    other.toggle(Self.lineup[2])
    other.recordWatched(Self.lineup[0])

    func playlist(_ address: String) -> LiveTVFavorites {
      LiveTVFavorites(apiService: manager.current, source: .playlist(LiveTVPlaylistAddress(playlist: address)))
    }
    playlist("http://a.test/1.m3u").toggle(Self.lineup[1])
    XCTAssertTrue(playlist("http://b.test/2.m3u").contains(Self.lineup[1]), "换了列表地址，收藏还在")

    let reopened = guide()
    XCTAssertEqual(reopened.category, .favorites)
    reopened.anchorToLastWatched()
    XCTAssertEqual(reopened.anchorChannelID, Self.lineup[2].id)
    XCTAssertEqual(reopened.category, .all, "收藏里没有它，改看全部")

    reopened.favorites.recordWatched(Self.channel("已经没有的频道"))
    let changed = guide()
    changed.anchorToLastWatched()
    XCTAssertNil(changed.anchorChannelID)
    XCTAssertEqual(changed.category, .favorites)

    let unreadable = Data("corrupt".utf8)
    for key in keys { XCTAssertTrue(service.accountData.setData(unreadable, for: key)) }
    let damaged = guide()
    damaged.favorites.toggle(Self.lineup[0])
    damaged.favorites.recordWatched(Self.lineup[0])
    for key in keys { XCTAssertEqual(try service.accountData.readData(for: key), unreadable) }
  }

  // MARK: 播放

  private struct Player {
    let model: LiveTVPlayerModel
    let playback: FakeLivePlayback
    let exits: () -> Int
  }

  private func player(
    channel index: Int = 0, category: LiveTVCategory = .all, controlsDuration: Duration = .milliseconds(80)
  ) async throws -> Player {
    let store = store()
    _ = try await store.connect(source)
    let guide = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    guide.category = category
    let playback = FakeLivePlayback()
    var timing = LiveTVPlayerModel.Timing()
    timing.zapSettle = .milliseconds(80)
    timing.bannerDuration = .milliseconds(80)
    timing.controlsDuration = controlsDuration
    timing.hintDuration = .milliseconds(80)
    timing.audioOnly = .milliseconds(80)
    timing.startup = .milliseconds(300)
    timing.reconnectDelay = .milliseconds(10)
    timing.seekSettle = .milliseconds(50)
    timing.holdDelay = .milliseconds(80)
    nonisolated(unsafe) var exits = 0
    let model = LiveTVPlayerModel(
      guide: guide, channel: Self.lineup[index], playback: playback, timing: timing, onExit: { exits += 1 })
    model.start()
    await wait("开始播放") { !playback.loads.isEmpty }
    return Player(model: model, playback: playback, exits: { exits })
  }

  func testLiveEngineHidesCredentialsUntilStopped() throws {
    let playback = LiveTVEnginePlayback()
    let url = try XCTUnwrap(URL(string: "https://source.test/live/customer_123/password_456/1?sign=secret_789"))
    playback.load(LiveTVLease(url: url, headers: ["Cookie": "key=livecookie_456"]), audioTrackID: nil)
    let line = "\(url) secret_789 livecookie_456"
    let message = PlaybackEngineLog.redacted(line)
    for value in ["source.test", "password_456", "secret_789", "livecookie_456"] {
      XCTAssertFalse(message.contains(value))
    }
    playback.clear()
    let between = PlaybackEngineLog.redacted(line)
    for value in ["source.test", "password_456", "secret_789", "livecookie_456"] {
      XCTAssertFalse(between.contains(value), "等待下一个频道时旧流仍可能写日志")
    }
    let next = try XCTUnwrap(URL(string: "https://source.test/live/next/path/2?sign=next_secret"))
    playback.load(LiveTVLease(url: next, headers: ["Cookie": "key=livecookie_456"]), audioTrackID: nil)
    let replacement = PlaybackEngineLog.redacted("\(next) livecookie_456")
    for value in ["source.test", "next_secret", "livecookie_456"] { XCTAssertFalse(replacement.contains(value)) }
    XCTAssertEqual(PlaybackEngineLog.redacted("secret_789"), "secret_789")
    playback.stop()
    XCTAssertEqual(PlaybackEngineLog.redacted("livecookie_456"), "livecookie_456")
    XCTAssertEqual(PlaybackEngineLog.redacted("next_secret"), "next_secret")
  }

  func testChannelPanelFocusFromVideoAndControls() async throws {
    for row in [3, 42] { try await checkPanelFocus(row: row) }
  }

  private struct PresentedPlayer {
    let model: LiveTVPlayerModel
    let playback: FakeLivePlayback
    let controller: LiveTVPlayerController
    let window: CardFocusWindow
    let focus: UIFocusSystem
    let close: () -> Void
  }

  /// 用真实焦点系统全屏打开播放器，已经在播第 `row` 个频道，没有显示任何界面。
  private func presentedPlayer(lineup: [LiveTVChannel], row: Int) async throws -> PresentedPlayer {
    let store = store(playlist: { _ in LiveTVPlaylist(channels: lineup, guideURLs: []) })
    _ = try await store.connect(source)
    let guide = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    let playback = FakeLivePlayback()
    let model = LiveTVPlayerModel(guide: guide, channel: lineup[row], playback: playback, onExit: {})
    model.start()
    await wait("开始播放") { !playback.loads.isEmpty }
    playback.onEvent?(.ready)
    model.show(.none)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = CardFocusWindow(windowScene: scene)
    let controller = LiveTVPlayerController(model: model, emphasizesFocus: true)
    let host = UIViewController()
    window.rootViewController = host
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(80))
    controller.modalPresentationStyle = .fullScreen
    await withCheckedContinuation { done in
      host.present(controller, animated: false) { done.resume() }
    }
    return PresentedPlayer(
      model: model, playback: playback, controller: controller, window: window,
      focus: try XCTUnwrap(UIFocusSystem.focusSystem(for: window)),
      close: {
        model.close()
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKeyAndVisible()
      })
  }

  private func checkPanelFocus(row: Int) async throws {
    let player = try await presentedPlayer(lineup: (0..<64).map { Self.channel("频道 \($0)") }, row: row)
    defer { player.close() }
    let (model, controller, window, focus) = (player.model, player.controller, player.window, player.focus)
    func list(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.contentSize.height > 3000 { return scroll }
      for child in view.subviews { if let result = list(in: child) { return result } }
      return nil
    }
    func channelRow(_ candidate: (any UIFocusItem)?) -> Int? {
      guard let scroll = list(in: window), let item = candidate,
        let frame = HorizontalFocusVisibility.frame(of: item, in: scroll),
        scroll.bounds.contains(CGPoint(x: frame.midX, y: frame.midY)), frame.width > 400 else { return nil }
      // 每行有 60pt 台标、上下各 12pt，行间 4pt，列表上下各 92pt。
      return Int(((frame.midY - 134) / 88).rounded())
    }
    for entry in ["画面", "信息条", "按钮"] {
      if entry == "按钮" {
        model.show(.controls)
        await wait("焦点进入控制条") { focus.focusedItem != nil && focus.focusedItem !== controller.view }
        model.show(.channels)
      } else {
        model.show(entry == "画面" ? .none : .banner)
        await wait("焦点交给播放器") { focus.focusedItem === controller.view }
        XCTAssertTrue(model.handle(.left))
      }
      await wait("从\(entry)打开列表，落在当前频道") { channelRow(focus.focusedItem) == row }
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(channelRow(focus.focusedItem), row, "从\(entry)转场后仍在当前频道")
      XCTAssertFalse(model.handle(.down), "交给列表移动焦点")
      let scroll = try XCTUnwrap(list(in: window))
      let next = try XCTUnwrap(CardFocusWindow.cards(in: scroll).first { $0.canBecomeFocused && channelRow($0) == row + 1 })
      window.focus(next)
      await wait("下一行可接收焦点") { channelRow(focus.focusedItem) == row + 1 }
      try await Task.sleep(for: .milliseconds(120))
      XCTAssertEqual(channelRow(focus.focusedItem), row + 1, "不把焦点拉回正在播放的频道")
      XCTAssertTrue(model.handle(.menu))
      await wait("列表关闭后重新接管按键") { focus.focusedItem === controller.view }
      try await Task.sleep(for: .milliseconds(300))
    }
    XCTAssertEqual(player.playback.loads.count, 1)
  }

  func testMovingFromCategoriesKeepsChannelListStill() async throws {
    let lineup = (0..<64).map { Self.channel("频道 \($0)", group: "组 \($0 % 14)") }
    let player = try await presentedPlayer(lineup: lineup, row: 30)
    defer { player.close() }
    let (model, window, focus) = (player.model, player.window, player.focus)
    func scrolls(in view: UIView) -> [UIScrollView] {
      (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls(in: $0) }
    }
    XCTAssertTrue(model.handle(.left))
    await wait("打开列表") { focus.focusedItem != nil && focus.focusedItem !== player.controller.view }
    try await Task.sleep(for: .milliseconds(300))
    let lists = scrolls(in: window)
    let categories = try XCTUnwrap(lists.first { $0.bounds.width < 400 })
    let channels = try XCTUnwrap(lists.first { $0.bounds.width > 400 })
    for list in lists {
      XCTAssertEqual(list.convert(list.bounds, to: nil).minY, 0, "滚动到屏幕上边缘")
      XCTAssertEqual(list.convert(list.bounds, to: nil).maxY, window.bounds.maxY, "滚动到屏幕下边缘")
    }
    func frame(_ item: any UIFocusItem) -> CGRect {
      HorizontalFocusVisibility.frame(of: item, in: channels) ?? .null
    }
    let start = channels.contentOffset.y
    let visible = CardFocusWindow.cards(in: channels).map(frame).filter { channels.bounds.contains($0) }
    for target in [try XCTUnwrap(visible.first), try XCTUnwrap(visible.last)] {
      window.focus(try XCTUnwrap(CardFocusWindow.cards(in: categories).first { $0.canBecomeFocused }))
      try await Task.sleep(for: .milliseconds(200))
      channels.contentOffset.y = start
      let row = try XCTUnwrap(CardFocusWindow.cards(in: channels).first { frame($0) == target })
      window.focus(row)
      try await Task.sleep(for: .milliseconds(450))
      XCTAssertEqual(focus.focusedItem.map(frame), target)
      XCTAssertEqual(channels.contentOffset.y, start, accuracy: 0.5, "从分类往右时不滚动")
    }
    // 进了频道列表以后，继续往下照常滚动。
    let last = try XCTUnwrap(visible.last)
    window.focus(try XCTUnwrap(CardFocusWindow.cards(in: channels).first { frame($0).minY > last.maxY }))
    await wait("继续往下时滚动") { channels.contentOffset.y > start + 50 }
  }

  func testPreviousStreamIsReturnedBeforeOpeningNext() async throws {
    let provider = FakeLeasedProvider(lineup: Self.lineup)
    let store = self.store(provider: { _ in provider })
    _ = try await store.connect(.emby(server: "家里"))
    let guide = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    let playback = FakeLivePlayback()
    let model = LiveTVPlayerModel(guide: guide, channel: Self.lineup[0], playback: playback, onExit: {})
    model.start()
    await wait("打开甲") { playback.loads == ["甲-1"] }

    // 乙还没打开就又换了台：乙打开后也要还掉，不能播出来。
    provider.openDelay = .milliseconds(60)
    model.tune(to: Self.lineup[1])
    XCTAssertTrue(playback.isStopped, "换台时马上停掉原来的画面和声音")
    await wait("正在打开乙") { provider.events.last == "开乙" }
    model.tune(to: Self.lineup[2])
    await wait("打开丙") { playback.loads.last == "丙-1" }
    XCTAssertEqual(provider.events, ["开甲", "还甲", "开乙", "还乙", "开丙"])
    XCTAssertEqual(playback.loads, ["甲-1", "丙-1"])

    // 进后台后马上回来，前一次归还不能被打断。
    model.suspend()
    model.resume()
    await wait("重新打开丙") { playback.loads.count == 3 }
    model.close()
    await wait("退出后还掉") { provider.events.count == 8 }
    XCTAssertEqual(provider.events.suffix(4), ["开丙", "还丙", "开丙", "还丙"])
  }

  func testOpeningFailureShowsServersReason() async throws {
    struct Failing: LiveTVProvider {
      func channels() async throws -> LiveTVPlaylist { LiveTVPlaylist(channels: LiveTVPlaybackTests.lineup, guideURLs: []) }
      func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]? { nil }
      func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
        throw LiveTVSourceError.server("没有空闲的调谐器")
      }
    }
    let store = self.store(provider: { _ in Failing() })
    _ = try await store.connect(source)
    let model = LiveTVPlayerModel(
      guide: LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current)),
      channel: Self.lineup[0], playback: FakeLivePlayback(), onExit: {})
    model.start()
    await wait("提示原因") { model.phase == .failed("没有空闲的调谐器") }
    model.close()
  }

  func testRepeatedPressesTuneOnlyToLastChannel() async throws {
    let player = try await player()
    player.playback.onEvent?(.ready)
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertEqual(player.model.displayedChannel.name, "丙")
    XCTAssertEqual(player.model.channel.name, "甲", "停下来之前还在看原来的频道")
    await wait("停下后换台") { player.model.channel.name == "丙" }
    await wait("载入新频道") { player.playback.loads == ["甲-1", "丙-1"] }
    XCTAssertEqual(player.model.guide.favorites.lastWatchedID, Self.lineup[0].id, "出了画面才算看过")
    XCTAssertTrue(player.model.handle(.down))
    XCTAssertTrue(player.model.handle(.down))
    XCTAssertTrue(player.model.handle(.down))
    XCTAssertEqual(player.model.displayedChannel.name, "丁", "到头后接着从另一头开始")
    player.model.close()
  }

  func testZapStaysInCategoryAndBackCancelsIt() async throws {
    let player = try await player(channel: 2, category: .group("央视"))
    player.playback.onEvent?(.ready)
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertEqual(player.model.displayedChannel.name, "甲")
    XCTAssertTrue(player.model.handle(.menu))
    XCTAssertEqual(player.exits(), 0, "先放弃换台，不退出")
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(player.playback.loads, ["丙-1"])
    XCTAssertTrue(player.model.handle(.menu))
    XCTAssertEqual(player.exits(), 1)
  }

  func testZapUsesAllChannelsWhenCategoryHasOnlyThisOne() async throws {
    let player = try await player(channel: 3, category: .group("地方"))
    player.playback.onEvent?(.ready)
    XCTAssertTrue(player.model.handle(.down))
    XCTAssertEqual(player.model.displayedChannel.name, "丙")
    player.model.close()
  }

  func testFailureMessagesTalkAboutLiveSource() {
    func message(_ kind: String?, code: Int? = nil) -> String {
      PlaybackFailureMessage.liveMessage(for: PlaybackFailure(kind: kind, underlyingCode: code, message: ""))
    }
    XCTAssertEqual(message("sourceRefused", code: 404), "这个频道的播放地址已失效")
    XCTAssertEqual(message("sourceRefused", code: 403), "直播源拒绝播放这个频道")
    XCTAssertEqual(message("sourceOpenFailed"), PlaybackFailureMessage.liveSourceUnavailable)
    XCTAssertEqual(message("还没见过的类别"), PlaybackFailureMessage.liveStreamFailed)
  }

  func testFirstPressAfterLongIdleOnlyShowsInfo() async throws {
    let player = try await player()
    defer { player.model.close() }
    player.playback.onEvent?(.ready)
    await wait("信息条自己收起") { player.model.overlay == .none }
    let later = Date().addingTimeInterval(600)
    XCTAssertTrue(player.model.handle(.up, now: later))
    XCTAssertNil(player.model.pendingChannel)
    XCTAssertEqual(player.model.overlay, .banner)
    XCTAssertTrue(player.model.handle(.up, now: later.addingTimeInterval(1)))
    XCTAssertEqual(player.model.pendingChannel?.name, "乙")
  }

  func testTriesEveryStreamThenExplains() async throws {
    let player = try await player(channel: 1)
    for next in 2...3 {
      player.playback.onEvent?(.stopped(PlaybackFailure(message: "x")))
      await wait("换到线路 \(next)") { player.playback.loads.count == next }
    }
    XCTAssertEqual(player.model.notice, "线路 2无法播放，正在尝试线路 3")
    player.playback.onEvent?(.stopped(PlaybackFailure(message: "x")))
    XCTAssertEqual(player.playback.loads, ["乙-1", "乙-2", "乙-3"])
    guard case .failed = player.model.phase else { return XCTFail("应当提示失败") }
    XCTAssertTrue(player.playback.isStopped)
    XCTAssertTrue(player.model.isInteractive)

    player.model.show(.channels)
    XCTAssertTrue(player.model.handle(.menu))
    XCTAssertEqual(player.model.overlay, .none, "回到说明")
    XCTAssertEqual(player.exits(), 0)
    XCTAssertTrue(player.model.handle(.up), "失败时上下键仍能换台")
    await wait("换到下一个频道") { player.model.channel.name == "丙" }
    XCTAssertEqual(player.model.phase, .loading)
    player.model.close()
  }

  func testLateEventsCannotCancelReconnect() async throws {
    let player = try await player()
    defer { player.model.close() }
    player.playback.onEvent?(.ready)
    player.playback.onEvent?(.stopped(nil))
    player.playback.onEvent?(.ready)
    player.playback.onEvent?(.stopped(nil))
    await wait("只重连当前频道一次") { player.playback.loads.count == 2 }
    XCTAssertEqual(player.model.phase, .loading)
    player.playback.onEvent?(.ready)
    XCTAssertEqual(player.model.phase, .playing)
  }

  func testSelectAndLeftTunePendingChannelAtOnce() async throws {
    let player = try await player()
    defer { player.model.close() }
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertTrue(player.model.handle(.select))
    XCTAssertEqual(player.model.channel.name, "乙")
    XCTAssertNil(player.model.pendingChannel)
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertTrue(player.model.handle(.left))
    XCTAssertEqual(player.model.channel.name, "丙", "打开频道列表时马上换过去")
    try await Task.sleep(for: .milliseconds(130))
    XCTAssertEqual(player.model.overlay, .channels, "换台不能把频道列表关掉")
  }

  func testReconnectsSameStreamAfterInterruption() async throws {
    let player = try await player(channel: 1)
    player.playback.onEvent?(.ready)
    player.playback.onEvent?(.stopped(nil))
    XCTAssertEqual(player.model.phase, .loading)
    await wait("重新连接同一条") { player.playback.loads == ["乙-1", "乙-1"] }
    player.playback.onEvent?(.ready)
    XCTAssertEqual(player.model.phase, .playing)
    XCTAssertNil(player.model.notice)
    player.model.close()
  }

  func testRetriesLastWorkingStreamAfterAllAlternativesFailed() async throws {
    let player = try await player(channel: 1)
    defer { player.model.close() }
    player.playback.onEvent?(.ready)
    for count in 2...5 {
      player.playback.onEvent?(.stopped(nil))
      await wait("第 \(count) 次开流") { player.playback.loads.count == count }
    }
    XCTAssertEqual(player.playback.loads, ["乙-1", "乙-1", "乙-2", "乙-3", "乙-1"])
  }

  func testSelectingCurrentChannelPreservesPauseAndLiveEdgeResumes() async throws {
    let player = try await player()
    defer { player.model.close() }
    player.playback.onEvent?(.ready)
    player.playback.onEvent?(.timeshift(.init(behind: 0, depth: 600)))
    XCTAssertTrue(player.model.handle(.playPause))
    player.model.show(.channels)
    player.model.selectChannel(Self.lineup[0], in: .group("央视"))
    XCTAssertEqual(player.model.category, .group("央视"))
    XCTAssertEqual(player.model.overlay, .none)
    XCTAssertTrue(player.model.isPaused)
    player.model.returnToLive()
    XCTAssertFalse(player.model.isPaused)
    XCTAssertEqual(player.playback.loads, ["甲-1"])
    XCTAssertTrue(player.playback.seeks.isEmpty)
  }

  func testLeavingTimelineOrHidingControlsStopsHold() async throws {
    for hide in [false, true] {
      let player = try await player(controlsDuration: .seconds(2))
      defer { player.model.close() }
      player.playback.onEvent?(.ready)
      player.playback.onEvent?(.timeshift(.init(behind: 0, depth: 600)))
      player.model.show(.controls)
      XCTAssertTrue(player.model.handle(.left))
      if hide { player.model.show(.none) }
      else { player.model.controlsFocusDidChange(isOnControls: true, isOnTimeline: false) }
      try await Task.sleep(for: .milliseconds(270))
      XCTAssertEqual(player.playback.seeks, [10])
    }
  }

  func testKeepsRetryingOnlyAfterPicture() async throws {
    let player = try await player()
    player.playback.onEvent?(.ready)
    player.model.show(.controls)
    for next in 2...4 {
      player.playback.onEvent?(.stopped(nil))
      await wait("第 \(next - 1) 次重连") { player.playback.loads.count == next }
    }
    XCTAssertEqual(player.model.phase, .loading)
    player.playback.onEvent?(.stopped(nil))
    guard case .failed = player.model.phase else { return XCTFail("三次都连不上才提示") }
    XCTAssertEqual(player.model.overlay, .none, "失败说明不能和按钮叠在一起")
    player.model.close()
  }

  func testStreamWithoutPictureTimesOut() async throws {
    let silent = try await player()
    await wait("一直没有画面") { if case .failed = silent.model.phase { true } else { false } }

    let radio = try await player()
    radio.playback.isPlayingWithoutPicture = true
    await wait("广播频道没有画面也算播出来了") { radio.model.phase == .playing }
    radio.model.close()
  }

  func testBackgroundStopsAndReturnReconnects() async throws {
    let player = try await player()
    player.playback.onEvent?(.ready)
    player.model.resume()
    XCTAssertEqual(player.playback.loads.count, 1, "没进过后台时不重连")
    player.model.suspend()
    XCTAssertTrue(player.playback.isStopped)
    player.model.resume()
    await wait("回来后重新连接") { player.playback.loads == ["甲-1", "甲-1"] }
    player.model.close()
  }

  func testKeysGoToButtonsWhileControlsAreShown() async throws {
    let player = try await player()
    let model = player.model
    defer { model.close() }
    player.playback.onEvent?(.ready)
    XCTAssertTrue(model.handle(.select))
    XCTAssertEqual(model.overlay, .controls)
    XCTAssertFalse(model.isPaused, "先弹出按钮，再按才暂停")
    model.controlsFocusDidChange(isOnControls: false)
    for key in [LiveTVPlayerModel.Key.left, .select] { XCTAssertFalse(model.handle(key), "\(key) 交给按钮") }
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(model.overlay, .controls, "菜单开着时不收起")
    model.controlsFocusDidChange(isOnControls: true)
    await wait("一会儿没动就收起") { model.overlay == .none }

    XCTAssertTrue(model.handle(.select))
    XCTAssertFalse(model.handle(.up), "上下键在按钮和进度条之间移动")
    XCTAssertTrue(model.handle(.pageUp), "翻页键仍然换台")
    XCTAssertEqual(model.pendingChannel?.name, "乙")
    XCTAssertTrue(model.handle(.menu))

    XCTAssertTrue(model.handle(.playPause))
    XCTAssertTrue(model.isPaused)
    XCTAssertEqual(model.overlay, .controls, "暂停时显示进度条")
    XCTAssertTrue(model.handle(.select), "焦点在进度条上，接着播放")
    XCTAssertFalse(model.isPaused)
    XCTAssertTrue(model.handle(.menu))
    XCTAssertTrue(model.handle(.left))
    XCTAssertEqual(model.overlay, .channels)
    XCTAssertTrue(model.handle(.menu))
    XCTAssertEqual(model.overlay, .none)
    XCTAssertEqual(player.exits(), 0)
    XCTAssertTrue(model.handle(.menu))
    XCTAssertEqual(player.exits(), 1)
  }

  func testRewindExplainsWhenItCannot() async throws {
    let player = try await player()
    let model = player.model
    defer { model.close() }
    player.playback.onEvent?(.ready)
    XCTAssertTrue(model.handle(.select))
    func press(_ key: LiveTVPlayerModel.Key) {
      model.controlsFocusDidChange(isOnControls: true, isOnTimeline: true)
      XCTAssertTrue(model.handle(key))
      model.keyDidEnd()
    }
    press(.left)
    XCTAssertEqual(model.hint, "刚开始看，还不能倒退")
    XCTAssertNil(model.seekTarget)

    player.playback.onEvent?(.timeshift(LiveTVTimeshift(behind: 0, depth: 15)))
    press(.left)
    press(.left)
    press(.left)
    XCTAssertEqual(model.hint, "已经退到最早的地方")
    await wait("跳到最早处") { player.playback.seeks == [15] }
    await wait("说明自己消失") { model.hint == nil }
  }

  func testRewindsOnTimelineAndReturnsToLive() async throws {
    // 长按重复间隔为 100ms，控制条须保持可见。
    let player = try await player(controlsDuration: .seconds(2))
    let model = player.model, playback = player.playback
    playback.onEvent?(.ready)
    XCTAssertTrue(model.handle(.select))
    model.controlsFocusDidChange(isOnControls: true, isOnTimeline: true)
    XCTAssertTrue(model.handle(.left))
    model.keyDidEnd()
    XCTAssertNil(model.seekTarget, "还没有留下内容，倒不回去")

    playback.onEvent?(.timeshift(LiveTVTimeshift(behind: 0, depth: 600)))
    XCTAssertTrue(model.handle(.right))
    model.keyDidEnd()
    XCTAssertNil(model.seekTarget, "已经在直播上")
    for _ in 0..<3 {
      XCTAssertTrue(model.handle(.left))
      model.keyDidEnd()
    }
    await wait("连按三下只跳一次") { playback.seeks == [30] && model.seekTarget == nil }
    XCTAssertTrue(model.isBehindLive)

    XCTAssertTrue(model.handle(.playPause))
    XCTAssertTrue(model.isPaused)
    model.returnToLive()
    await wait("回到直播并接着放") { playback.seeks == [30, 0] && !model.isPaused }
    XCTAssertFalse(model.isBehindLive)

    // 按住会一直倒，倒到留下的最早处为止。
    XCTAssertTrue(model.handle(.left))
    await wait("按住连续倒退") { model.position(at: Date()) < Date().addingTimeInterval(-25) }
    model.keyDidEnd()
    model.seek(to: .distantPast)
    await wait("停在最早处") { playback.seeks.last == 600 }

    model.tune(to: Self.lineup[1])
    XCTAssertNil(model.timeshift, "换台后倒不回去了")
    XCTAssertFalse(model.isBehindLive)
    model.close()
  }

  func testChangingAudioReloadsSameStream() async throws {
    let player = try await player(channel: 1)
    player.playback.onEvent?(.ready)
    let tracks = [LiveTVAudioTrack(id: 1, title: "一"), LiveTVAudioTrack(id: 2, title: "二")]
    player.playback.onEvent?(.audioTracks(tracks, selected: 1))
    player.model.selectAudio(2)
    await wait("换音轨要重新连接") { player.playback.loads == ["乙-1", "乙-1"] }
    XCTAssertEqual(player.playback.audioLoads, [nil, 2])
    player.playback.onEvent?(.audioTracks([], selected: nil))
    XCTAssertEqual(player.model.audioTracks, tracks)
    player.playback.onEvent?(.ready)
    player.playback.onEvent?(.stopped(nil))
    await wait("断线重连") { player.playback.loads.count == 3 }
    player.model.suspend()
    player.model.resume()
    await wait("回到前台") { player.playback.loads.count == 4 }
    XCTAssertEqual(player.playback.audioLoads, [nil, 2, 2, 2], "选过的音轨接着用")
    player.model.selectStream(1)
    await wait("换线路") { player.playback.loads.count == 5 }
    XCTAssertEqual(player.playback.audioLoads.last, .some(nil))
    player.model.close()
  }

  func testAudioSwitchedInPlaceKeepsConnection() async throws {
    let player = try await player(channel: 1)
    player.playback.switchesAudioInPlace = true
    player.playback.onEvent?(.ready)
    player.playback.onEvent?(
      .audioTracks([LiveTVAudioTrack(id: 1, title: "一"), LiveTVAudioTrack(id: 2, title: "二")], selected: 1))
    player.model.selectAudio(2)
    XCTAssertEqual(player.playback.audioSwitches, [2])
    XCTAssertEqual(player.model.phase, .playing)
    player.playback.onEvent?(.stopped(nil))
    await wait("断线重连") { player.playback.loads.count == 2 }
    XCTAssertEqual(player.playback.audioLoads, [nil, 2], "重连后还是选过的音轨")
    player.model.close()
  }
}
