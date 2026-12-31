import XCTest

@testable import MoviePilot_TV

private final class UpgradeSizeDefaults: UserDefaults {
  var didWrite: (() -> Void)?

  override func set(_ value: Any?, forKey key: String) {
    super.set(value, forKey: key)
    didWrite?()
  }
}

@MainActor
final class PlaybackMemoryCodecTests: XCTestCase {
  private let suite = "PlaybackMemoryCodecTests.\(UUID())"
  private lazy var defaults: UserDefaults = {
    let name = suite
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
    return UserDefaults(suiteName: name)!
  }()
  private let audio = PlayerTrack(id: 2, title: "国语", language: "chi", codec: "dca", channels: 6)
  private let subtitle = PlayerTrack(id: 4, title: "简体中文", language: "chi", codec: "ass")

  func testMigrationMovesBothLegacyFormatsBeforeLoginAndKeepsSettingsInDefaults() throws {
    let files = PlaybackMemoryFiles(defaults: defaults)
    let tracks = TrackMemoryStore(profile: "viewer", defaults: defaults)
    let versions = PlaybackVersionStore(profile: "viewer", defaults: defaults)
    let key = TrackMemoryStore.Key.server(name: "Emby", type: "movie", id: "123")
    let file = ServerFileRef(server: "Emby", itemID: "123")
    let trackKey = AccountPreferenceID.trackMemory.storageKey(profileKey: "viewer")
    let versionKey = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: "viewer")
    tracks.remember(.audio(audio), for: key)
    versions.remember("v1", for: file)
    let trackURL = files.file(.trackMemory, profile: "viewer")
    let versionURL = files.file(.playbackVersionMemory, profile: "viewer")
    let trackJSON = try XCTUnwrap(PlaybackMemoryCodec.json(from: Data(contentsOf: trackURL)))
    let packed = try Data(contentsOf: versionURL)
    let versionJSON = try XCTUnwrap(PlaybackMemoryCodec.json(from: packed))
    let legacyItems = Data(#"[{"file":{"server":"Emby","itemID":"123"},"sourceID":"v1"}]"#.utf8)
    for old in [legacyItems, versionJSON, packed] {
      try files.clear(profile: "viewer")
      defaults.set(trackJSON, forKey: trackKey)
      defaults.set(old, forKey: versionKey)
      _ = AccountDataStore(defaults: defaults)
      XCTAssertNil(defaults.object(forKey: trackKey))
      XCTAssertNil(defaults.object(forKey: versionKey))
      XCTAssertTrue(try Data(contentsOf: trackURL).starts(with: PlaybackMemoryCodec.header))
      XCTAssertTrue(try Data(contentsOf: versionURL).starts(with: PlaybackMemoryCodec.header))
      if old == packed { XCTAssertEqual(try Data(contentsOf: versionURL), packed) }
      XCTAssertEqual(tracks.memory(for: key).audio, TrackFeatures(audio))
      XCTAssertEqual(versions.preference(for: file), .remembered("v1"))
      tracks.remember(.subtitle(subtitle), for: key)
      versions.remember("v2", for: file)
      XCTAssertNil(defaults.object(forKey: trackKey))
      XCTAssertNil(defaults.object(forKey: versionKey))
      XCTAssertEqual(tracks.memory(for: key).subtitle, .track(TrackFeatures(subtitle)))
      XCTAssertEqual(tracks.memory(for: key).audio, TrackFeatures(audio))
      XCTAssertEqual(versions.preference(for: file), .remembered("v2"))
    }
    tracks.settings = TrackSettings()
    let settingsKey = AccountPreferenceID.trackSettings.storageKey(profileKey: "viewer")
    XCTAssertNoThrow(try JSONDecoder().decode(TrackSettings.self, from: XCTUnwrap(defaults.data(forKey: settingsKey))))
    try FileManager.default.removeItem(at: files.directory)
    XCTAssertEqual(tracks.memory(for: key), TrackMemory())
    XCTAssertEqual(versions.preference(for: file), .automatic)
    XCTAssertNotNil(defaults.data(forKey: settingsKey))
    versions.remember("v3", for: file)
    XCTAssertEqual(versions.preference(for: file), .remembered("v3"))
  }

  func testEmptyLegacyFilesDoNotStartTrackingCacheLoss() throws {
    let profile = "empty"
    let track = AccountPreferenceID.trackMemory.storageKey(profileKey: profile)
    let version = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: profile)
    let preferred: [AccountPreferenceID] = [.episodeFileMemory, .movieFileMemory]
    for kind in preferred { defaults.set(Data("[]".utf8), forKey: kind.storageKey(profileKey: profile)) }
    defaults.set(Data("[]".utf8), forKey: track)
    defaults.set(try PlaybackMemoryCodec.packed(Data(#"{"items":[],"series":[]}"#.utf8)), forKey: version)
    let files = AccountDataStore(defaults: defaults).playbackMemory
    XCTAssertNil(defaults.object(forKey: track))
    XCTAssertNil(defaults.object(forKey: version))
    XCTAssertNil(try files.read(.trackMemory, profile: profile))
    XCTAssertNil(try files.read(.playbackVersionMemory, profile: profile))
    for kind in preferred {
      XCTAssertNil(defaults.object(forKey: kind.storageKey(profileKey: profile)))
      XCTAssertNil(try files.read(kind, profile: profile))
    }
    XCTAssertTrue(files.lossDates(profile: profile).isEmpty)
  }

  func testFailedCacheMigrationKeepsReadableOriginalAndRetriesOnLaunch() throws {
    let files = PlaybackMemoryFiles(defaults: defaults)
    let file = ServerFileRef(server: "Emby", itemID: "123")
    let key = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: "offline")
    let old = Data(#"[{"file":{"server":"Emby","itemID":"123"},"sourceID":"v1"}]"#.utf8)
    defaults.set(old, forKey: key)
    let preferredKey = AccountPreferenceID.movieFileMemory.storageKey(profileKey: "offline")
    let preferred = Data(#"[{"file":{"server":"Emby","itemID":"123"},"works":["tmdb=1"]}]"#.utf8)
    defaults.set(preferred, forKey: preferredKey)
    try Data([0]).write(to: files.directory)
    _ = AccountDataStore(defaults: defaults)
    let versions = PlaybackVersionStore(profile: "offline", defaults: defaults)
    XCTAssertEqual(defaults.data(forKey: key), old)
    XCTAssertEqual(versions.preference(for: file), .remembered("v1"))
    XCTAssertEqual(defaults.data(forKey: preferredKey), preferred)
    XCTAssertEqual(try files.read(.movieFileMemory, profile: "offline"), preferred)
    try FileManager.default.removeItem(at: files.directory)
    _ = AccountDataStore(defaults: defaults)
    XCTAssertNil(defaults.data(forKey: key))
    XCTAssertNil(defaults.data(forKey: preferredKey))
    XCTAssertEqual(try files.read(.movieFileMemory, profile: "offline"), preferred)
    XCTAssertEqual(versions.preference(for: file), .remembered("v1"))
  }

  func testCorruptionIsEmptyAndFailedCompressionKeepsOriginal() throws {
    let tracks = TrackMemoryStore(profile: "viewer", defaults: defaults)
    let versions = PlaybackVersionStore(profile: "viewer", defaults: defaults)
    let key = TrackMemoryStore.Key.server(name: "Emby", type: "movie", id: "123")
    let file = ServerFileRef(server: "Emby", itemID: "123")
    let files = PlaybackMemoryFiles(defaults: defaults)
    let versionURL = files.file(.playbackVersionMemory, profile: "viewer")
    for invalid in [Data([0]), PlaybackMemoryCodec.header + Data([1, 2, 3])] {
      XCTAssertTrue(files.save(invalid, for: .trackMemory, profile: "viewer"))
      XCTAssertTrue(files.save(invalid, for: .playbackVersionMemory, profile: "viewer"))
      XCTAssertEqual(tracks.memory(for: key), TrackMemory())
      XCTAssertEqual(versions.preference(for: file), .automatic)
      tracks.remember(.audio(audio), for: key)
      versions.remember("v2", for: file)
      let before = try Data(contentsOf: versionURL)
      let saved = PlaybackMemoryCodec.write(["new"], compress: { _ in throw CocoaError(.fileWriteUnknown) }) {
        files.save($0, for: .playbackVersionMemory, profile: "viewer")
      }
      XCTAssertFalse(saved)
      XCTAssertEqual(try Data(contentsOf: versionURL), before)
      XCTAssertEqual(tracks.memory(for: key).audio, TrackFeatures(audio))
      XCTAssertEqual(versions.preference(for: file), .remembered("v2"))
    }
  }

  private func size() throws -> Int {
    let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
    return try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0).count
  }

  /// 用真实存储路径写满三类记忆。样本含每账号 5 次搜索、10 项试看、明文登录和设置。
  func testCapacityAndEvictionAtFullLimits() throws {
    let manager = SessionManager(store: SessionStore(defaults: defaults, keychain: TestKeychain()), retainsAccounts: true)
    var old: [String: Data] = [:]
    var globals: [String: Any] = [:]
    var sizes: [Int] = []
    var fileBytes = 0
    for id in 1...3 {
      let token = Token(
        access_token: String(repeating: "t", count: 256), token_type: "bearer", super_user: FlexibleBool(true),
        permissions: nil, user_id: id, user_name: "viewer-\(id)", avatar: nil)
      manager.replaceSession(baseURL: "https://tv-tests.local/mp", token: token.access_token, currentUser: token,
        username: token.user_name, password: "test-password", persist: true, verifiedPermissions: true,
        check: AccountCheck(owner: .owner(String(repeating: "\(id)", count: 32)),
          settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
      manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
      XCTAssertEqual(manager.storageLocation, .userDefaults)
      let account = try XCTUnwrap(manager.session.account)
      let scope = manager.current.accountData
      let tracks = TrackMemoryStore(accountData: scope)
      let versions = PlaybackVersionStore(accountData: scope)
      for index in 1...5 { scope.recordSearch("测试电影 \(id)-\(index)") }
      let trials = (1...10).map { index in
        EpisodeTrialCredential(marker: "trial-\(index)", target: EpisodeTrialTarget(
          identity: MediaIdentity(source: "themoviedb", mediaId: "\(index)"), season: 1,
          episodeGroup: nil, seasonKey: "\(index)-1", episodeKey: "\(index)-1-1",
          episodeNumber: 1, title: "剧集"), owner: token.user_name)
      }
      try scope.writeTrialState(credentials: JSONEncoder().encode(trials), downloads: nil, for: account)
      let shelves = RecommendViewModel.allShelves.map(\.id)
      scope.save(shelves, for: .recommendOrder)
      scope.save(Dictionary(uniqueKeysWithValues: shelves.map { ($0, true) }), for: .recommendVisibility)
      scope.save(DiscoverSource.allCases.map(\.id), for: .exploreOrder)
      scope.save(["bangumi": false], for: .exploreVisibility)
      scope.save(ExploreConfiguration(), for: .exploreDefault)
      scope.saveTopShelf(TopShelfSelection(exploration: ExploreConfiguration()), disabled: false, policy: .userIntent)
      for key in [AccountPreferenceID.doubanComments, .doubanRecommendations, .focusEmphasis,
        .autoSearchNewSubscriptions] {
        scope.setBool(false, for: key)
      }
      tracks.settings = TrackSettings()
      let server = "Emby-\(id)"
      let sourceID = UUID().uuidString
      let sample = ServerMediaSource(id: sourceID, container: "mkv", versionLabel: "4K HDR")
      var series: [TrackMemoryStore.Identity] = []
      var files: [ServerFileRef] = []
      let keys = [AccountPreferenceID.trackMemory, .playbackVersionMemory].map {
        ($0.storageKey(profileKey: account.profileKey), manager.accountData.playbackMemory.file($0, profile: account.profileKey))
      }
      for index in 1...401 {
        let itemID = UUID().uuidString
        let item = ServerMediaItem(id: itemID, kind: .episode, externalIDs: [:], seriesID: UUID().uuidString)
        let identity = try XCTUnwrap(TrackMemoryStore.Identity(item: item, server: server, workTMDBID: id * 1000 + index))
        let file = ServerFileRef(server: server, itemID: itemID)
        series.append(identity)
        files.append(file)
        tracks.remember(.audio(audio), for: identity.key, serverKey: identity.serverKey)
        tracks.remember(.subtitle(subtitle), for: identity.key)
        tracks.rememberTextStyle(SubtitleStylePreference(profileID: "large", hasChosenSystemStyle: true), for: identity.key)
        let source = ServerMediaSource(id: UUID().uuidString, container: "mkv", versionLabel: "4K HDR")
        versions.remember(source.id, for: file, series: identity, in: [source])
        // 未压缩版本最多保存 200 条。升级样本沿用当时的上限。
        if index == 200 {
          for (key, url) in keys {
            old[key] = try XCTUnwrap(PlaybackMemoryCodec.json(from: Data(contentsOf: url)))
          }
        }
      }
      XCTAssertEqual(tracks.memory(for: series[0].key), TrackMemory())
      XCTAssertEqual(tracks.memory(for: series[1].key).audio, TrackFeatures(audio))
      XCTAssertEqual(versions.preference(for: files[0]), .automatic)
      XCTAssertNotEqual(versions.preference(for: files[1]), .automatic)
      XCTAssertEqual(versions.preference(for: files[0], series: series[0], in: [sample]), .automatic)
      XCTAssertEqual(versions.preference(for: files[0], series: series[1], in: [sample]), .remembered(sourceID))
      for (storage, url) in keys {
        XCTAssertNil(defaults.object(forKey: storage))
        let data = try Data(contentsOf: url)
        fileBytes += data.count
        let json = try XCTUnwrap(PlaybackMemoryCodec.json(from: data))
        XCTAssertLessThan(data.count, json.count)
      }
      if id == 1 {
        for (key, global) in AccountPreferenceID.globalKeys {
          globals[global] = try XCTUnwrap(defaults.object(forKey: key.storageKey(profileKey: account.profileKey)))
        }
      }
      sizes.append(try size())
    }
    XCTAssertLessThan(sizes[2], 512 * 1024)
    let upgrade = try measureUpgrade(from: manager, globals: globals, old: old)
    let report = XCTAttachment(string: """
      单账号 \(sizes[0])，双账号 \(sizes[1])，三账号 \(sizes[2])
      三账号播放记忆文件合计 \(fileBytes)
      升级前 \(upgrade.before)，升级峰值 \(upgrade.peak)，升级后 \(upgrade.after)
      """)
    report.name = "播放记忆满量样本的偏好库大小（字节）"
    report.lifetime = .keepAlways
    add(report)
  }

  /// 旧版只保存当前登录和一套全局设置，三个账号都可以有历史记忆、试看和最近搜索。
  private func measureUpgrade(from manager: SessionManager, globals: [String: Any], old: [String: Data]) throws
    -> (before: Int, peak: Int, after: Int) {
    let name = suite + ".upgrade"
    let legacy = try XCTUnwrap(UpgradeSizeDefaults(suiteName: name))
    defer { legacy.removePersistentDomain(forName: name) }
    let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
    let historical = domain.filter { key, _ in
      key.hasPrefix("playback.") || key.hasPrefix("episodeTrial.") || key == SearchHistoryStore.defaultsKey
    }
    var domainToMigrate = historical.merging(globals) { _, new in new }
    for (key, value) in old { domainToMigrate[key] = value }
    legacy.setPersistentDomain(domainToMigrate, forName: name)
    let profile = try XCTUnwrap(manager.session.profileKey)
    let key = SessionStore.recordKey(try XCTUnwrap(manager.recordID))
    let json = try XCTUnwrap(defaults.string(forKey: key))
    var record = try JSONDecoder().decode(StoredSessionRecord.self, from: Data(json.utf8))
    record.recordID = nil
    record.loginID = nil
    let store = SessionStore(defaults: legacy, keychain: TestKeychain())
    XCTAssertEqual(store.writeCredentials(record, allowPlaintext: true, declined: false), .userDefaults)
    legacy.set(Data(#"[{"account":{"_0":"\#(profile)"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)

    func bytes() throws -> Int {
      let domain = try XCTUnwrap(legacy.persistentDomain(forName: name))
      return try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0).count
    }
    let before = try bytes()
    var peak = before
    legacy.didWrite = {
      do { peak = max(peak, try bytes()) }
      catch { XCTFail("无法测量升级期间的偏好大小 \(error)") }
    }
    let restored = SessionManager(store: store)
    legacy.didWrite = nil
    XCTAssertEqual(restored.session.profileKey, profile)
    XCTAssertEqual(restored.storageLocation, .userDefaults)
    XCTAssertNil(legacy.object(forKey: SessionStore.recordKey(nil)))
    XCTAssertNotNil(legacy.object(forKey: SessionStore.indexKey))
    for key in globals.keys { XCTAssertNil(legacy.object(forKey: key)) }
    for id in 1...3 {
      let owner = "https://tv-tests.local/mp|user:\(id)"
      for kind in [AccountPreferenceID.trackMemory, .playbackVersionMemory] {
        let storage = kind.storageKey(profileKey: owner)
        XCTAssertNil(legacy.object(forKey: storage))
        let data = try Data(contentsOf: restored.accountData.playbackMemory.file(kind, profile: owner))
        XCTAssertEqual(PlaybackMemoryCodec.json(from: data), try XCTUnwrap(old[storage]))
      }
    }
    let after = try bytes()
    XCTAssertEqual(peak, before, "先迁移大块播放记忆，避免升级继续抬高偏好库峰值")
    XCTAssertLessThan(after, 512 * 1024)
    return (before, peak, after)
  }
}
