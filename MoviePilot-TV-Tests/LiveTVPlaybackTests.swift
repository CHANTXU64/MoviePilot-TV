import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
private final class FakeLivePlayback: LiveTVPlayback {
  nonisolated deinit {}
  var onEvent: ((LiveTVPlaybackEvent) -> Void)?
  var isPlayingWithoutPicture = false
  private(set) var loads: [String] = []
  private(set) var audioLoads: [Int?] = []
  private(set) var isStopped = false
  private(set) var isPaused = false

  func load(_ stream: LiveTVStream, audioTrackID: Int?) {
    loads.append(stream.url.lastPathComponent)
    audioLoads.append(audioTrackID)
    isStopped = false
  }
  func play() { isPaused = false; onEvent?(.paused(false)) }
  func pause() { isPaused = true; onEvent?(.paused(true)) }
  func stop() { isStopped = true }
}

/// 直播源的保存和更新、「直播」页什么时候出现，以及播放时换台、换线路、重连。
@MainActor
final class LiveTVPlaybackTests: XCTestCase {
  nonisolated deinit {}

  private var defaults: UserDefaults!
  private var suiteName = ""
  private var cacheURL: URL!
  private var manager: SessionManager!

  override func setUp() async throws {
    suiteName = "LiveTVPlaybackTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
    cacheURL = FileManager.default.temporaryDirectory.appending(path: "\(suiteName)/snapshot.plist")
    manager = APIService.isolatedManager()
  }

  override func tearDown() async throws {
    defaults.removePersistentDomain(forName: suiteName)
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
    LiveTVStore(defaults: defaults, loader: LiveTVLoader(playlist: playlist, guide: guide), cacheURL: cacheURL)
  }

  private let source = LiveTVSource(playlist: "list.test/tv.m3u", guide: "")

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

  func testUnusableAddressIsNotSaved() async {
    let store = store(playlist: { _ in throw LiveTVSourceError.notPlaylist })
    for (source, expected) in [
      (source, LiveTVSourceError.notPlaylist), (LiveTVSource(playlist: "ftp://x", guide: ""), .invalidAddress),
      (LiveTVSource(playlist: "a.test", guide: "ftp://x"), .invalidAddress),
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
    nonisolated(unsafe) var fails = false
    let store = store(playlist: { _ in
      if fails { throw LiveTVSourceError.unreachable }
      return LiveTVPlaylist(channels: Self.lineup, guideURLs: [])
    })
    _ = try await store.connect(source)
    await store.refresh()
    fails = true
    await store.refresh()
    XCTAssertEqual(store.channels.count, 4)
    XCTAssertEqual(store.playlistError, LiveTVSourceError.unreachable.message)

    store.removeSource()
    XCTAssertFalse(store.isConfigured)
    XCTAssertTrue(store.channels.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path(percentEncoded: false)))
  }

  func testTabAppearsOnlyWithSource() async throws {
    let store = store()
    let content = ContentViewModel(
      manager: manager, liveTV: store, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    XCTAssertFalse(content.visibleTabs.contains(.liveTV))
    _ = try await store.connect(source)
    XCTAssertEqual(Array(content.visibleTabs.prefix(2)), [.home, .liveTV])
    store.removeSource()
    XCTAssertFalse(content.visibleTabs.contains(.liveTV))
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

  // MARK: 播放

  private struct Player {
    let model: LiveTVPlayerModel
    let playback: FakeLivePlayback
    let exits: () -> Int
  }

  private func player(channel index: Int = 0, category: LiveTVCategory = .all) async throws -> Player {
    let store = store()
    _ = try await store.connect(source)
    let guide = LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: manager.current))
    guide.category = category
    let playback = FakeLivePlayback()
    var timing = LiveTVPlayerModel.Timing()
    timing.zapSettle = .milliseconds(80)
    timing.bannerDuration = .milliseconds(80)
    timing.controlsDuration = .milliseconds(80)
    timing.audioOnly = .milliseconds(80)
    timing.startup = .milliseconds(300)
    timing.reconnectDelay = .milliseconds(10)
    nonisolated(unsafe) var exits = 0
    let model = LiveTVPlayerModel(
      guide: guide, channel: Self.lineup[index], playback: playback, timing: timing, onExit: { exits += 1 })
    model.start()
    return Player(model: model, playback: playback, exits: { exits })
  }

  func testRepeatedPressesTuneOnlyToLastChannel() async throws {
    let player = try await player()
    player.playback.onEvent?(.ready)
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertTrue(player.model.handle(.up))
    XCTAssertEqual(player.model.displayedChannel.name, "丙")
    XCTAssertEqual(player.model.channel.name, "甲", "停下来之前还在看原来的频道")
    await wait("停下后换台") { player.model.channel.name == "丙" }
    XCTAssertEqual(player.playback.loads, ["甲-1", "丙-1"])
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
    XCTAssertEqual(
      message(PlaybackFailureMessage.initializationKind), PlaybackFailureMessage.playerInitializationFailed)
  }

  func testFirstPressAfterLongIdleOnlyShowsInfo() async throws {
    let player = try await player()
    player.playback.onEvent?(.ready)
    await wait("信息条自己收起") { player.model.overlay == .none }
    let later = Date().addingTimeInterval(600)
    XCTAssertTrue(player.model.handle(.up, now: later))
    XCTAssertNil(player.model.pendingChannel)
    XCTAssertEqual(player.model.overlay, .banner)
    XCTAssertTrue(player.model.handle(.up, now: later.addingTimeInterval(1)))
    XCTAssertEqual(player.model.pendingChannel?.name, "乙")
    player.model.close()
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

    // 失败时上下键仍能换台。
    XCTAssertTrue(player.model.handle(.up))
    await wait("换到下一个频道") { player.model.channel.name == "丙" }
    XCTAssertEqual(player.model.phase, .loading)
    player.model.close()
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
    XCTAssertEqual(player.playback.loads, ["甲-1", "甲-1"])
    player.model.close()
  }

  func testKeysGoToButtonsWhileControlsAreShown() async throws {
    let player = try await player()
    player.playback.onEvent?(.ready)
    XCTAssertTrue(player.model.handle(.select))
    XCTAssertEqual(player.model.overlay, .controls)
    for key in [LiveTVPlayerModel.Key.left, .select] {
      XCTAssertFalse(player.model.handle(key), "\(key) 交给按钮")
    }
    player.model.controlsFocusDidChange(isOnControls: false)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(player.model.overlay, .controls, "菜单开着时不收起")
    player.model.controlsFocusDidChange(isOnControls: true)
    await wait("一会儿没动就收起") { player.model.overlay == .none }

    XCTAssertTrue(player.model.handle(.select))
    XCTAssertTrue(player.model.handle(.up), "按钮显示时上下键仍然换台")
    XCTAssertEqual(player.model.pendingChannel?.name, "乙")
    XCTAssertTrue(player.model.handle(.menu))

    XCTAssertTrue(player.model.handle(.playPause))
    XCTAssertTrue(player.model.isPaused)
    XCTAssertTrue(player.model.handle(.playPause))
    XCTAssertFalse(player.model.isPaused)
    XCTAssertTrue(player.model.handle(.left))
    XCTAssertEqual(player.model.overlay, .channels)
    XCTAssertTrue(player.model.handle(.menu))
    XCTAssertEqual(player.model.overlay, .none)
    XCTAssertEqual(player.exits(), 0)
    player.model.close()
  }

  func testChangingAudioReloadsSameStream() async throws {
    let player = try await player(channel: 1)
    player.playback.onEvent?(.ready)
    let tracks = [LiveTVAudioTrack(id: 1, title: "一"), LiveTVAudioTrack(id: 2, title: "二")]
    player.playback.onEvent?(.audioTracks(tracks, selected: 1))
    player.model.selectAudio(2)
    XCTAssertEqual(player.playback.loads, ["乙-1", "乙-1"])
    XCTAssertEqual(player.playback.audioLoads, [nil, 2])
    player.playback.onEvent?(.audioTracks([], selected: nil))
    XCTAssertEqual(player.model.audioTracks, tracks)
    player.model.close()
  }
}
