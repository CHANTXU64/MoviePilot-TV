import Combine
import Foundation
import XCTest

@testable import MoviePilot_TV

private final class RefusingAccountDefaults: UserDefaults {
  var refusedKey: String?
  var refusedRemoval: String?

  override func removeObject(forKey defaultName: String) {
    if defaultName == refusedRemoval { return }
    super.removeObject(forKey: defaultName)
  }

  override func set(_ value: Any?, forKey defaultName: String) {
    if defaultName == refusedKey { return }
    super.set(value, forKey: defaultName)
  }

  override func set(_ value: Bool, forKey defaultName: String) {
    if defaultName == refusedKey { return }
    super.set(value, forKey: defaultName)
  }
}

@MainActor
final class AccountDataStoreTests: XCTestCase {
  private let stub = SessionRefreshURLProtocol.stub
  private let keychain = TestKeychain()
  private let server = "https://session-refresh-tests.local"
  private let ownerA = String(repeating: "a", count: 32)
  private let ownerB = String(repeating: "b", count: 32)
  private lazy var defaults: RefusingAccountDefaults = {
    let suite = "AccountDataStoreTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return RefusingAccountDefaults(suiteName: suite)!
  }()

  private func launch(shelfStore: TopShelfSharedStore? = nil) -> SessionManager {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    return SessionManager(
      store: SessionStore(defaults: defaults, keychain: keychain),
      sessionConfiguration: configuration,
      shelfStore: { shelfStore }
    )
  }

  private func configureAdmin(owner: String? = nil) async {
    keychain.canWrite = true
    await stub.reset()
    if let owner {
      await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(owner)"}}"#)
    } else {
      await stub.respond("/widget/context", status: -1)
    }
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"admin-token","token_type":"bearer","user_id":1,"user_name":"admin","super_user":true}"#
    )
    await stub.respond(
      "/user/current",
      json: #"{"id":1,"name":"admin","is_superuser":true,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
    )
  }

  /// 构造“已打开归属分区但处于待核对”的管理员会话（同账号自动续期时归属接口超时）。
  private func makePendingVerifiedSession() async throws -> SessionManager {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(manager.session.account?.owner, .verified(ownerA))
    XCTAssertTrue(manager.session.canMaintainAccount)

    await stub.respond("/widget/context", status: -1)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"renewed-token","token_type":"bearer","user_id":1,"user_name":"admin","super_user":true}"#
    )
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertEqual(manager.session.account?.owner, .verified(ownerA))
    return manager
  }

  /// 构造“首次登录尚未核实归属”的管理员会话（`account == nil`）。
  private func makeFirstUnverifiedSession() async throws -> SessionManager {
    await configureAdmin(owner: nil)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertNil(manager.session.account)
    XCTAssertEqual(manager.current.profileKey, "\(server)|user:1")
    return manager
  }

  private func sampleCredential(subscriptionID: Int? = 55, season: Int = 1, episode: Int = 2) -> EpisodeTrialCredential {
    let target = EpisodeTrialTarget(
      identity: MediaIdentity(source: "themoviedb", mediaId: "101"),
      season: season, episodeGroup: nil, seasonKey: "101-\(season)", episodeKey: "101-\(season)-\(episode)",
      episodeNumber: episode, title: "剧集"
    )
    var credential = EpisodeTrialCredential(marker: "trial-marker-\(season)-\(episode)", target: target, owner: "admin")
    credential.subscriptionID = subscriptionID
    return credential
  }

  func testFailedOrCancelledLoginCannotClaimGlobalPreferences() async throws {
    await configureAdmin()
    defaults.set(false, forKey: "autoSearchNewSubscriptions")
    let manager = launch()
    await stub.respond("/login/access-token", status: 401, json: #"{"detail":"用户名或密码错误"}"#)
    do {
      _ = try await manager.login(username: "bad", password: "wrong", serverURL: server)
      XCTFail("无效登录不应成功")
    } catch {
      XCTAssertNil(defaults.object(forKey: AccountDataStore.migrationKey))
    }
    await configureAdmin()
    await stub.holdNext("/login/access-token")
    let cancelled = Task { try await manager.login(username: "cancelled", password: "test", serverURL: server) }
    await stub.waitForRequest(path: "/api/v1/login/access-token")
    cancelled.cancel()
    await stub.resumeHeld()
    do { _ = try await cancelled.value; XCTFail("已取消登录不应提交") } catch is CancellationError {}
    XCTAssertNil(defaults.object(forKey: AccountDataStore.migrationKey))
    XCTAssertEqual(defaults.object(forKey: "autoSearchNewSubscriptions") as? Bool, false)
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertNil(manager.session.account)
    XCTAssertFalse(SystemViewModel(apiService: manager.current).autoSearchNewSubscriptions)
    XCTAssertNil(defaults.object(forKey: "autoSearchNewSubscriptions"))
  }

  // MARK: - 待核对期间（已打开上次归属分区）

  func testPendingAccountProtectsSiteTrimmingAndTrackMergeAndVersionForgetWhileSavingUserRuleAndCleaningMissingRules()
    async throws
  {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let profile = try XCTUnwrap(api.profileKey)
    let account = try XCTUnwrap(api.session.account)

    // 1. 站点自动裁剪在待核对期间不写入磁盘，但用户主动改站点仍可保存。
    let sitesKey = AccountPreferenceID.defaultSearchSites.storageKey(profileKey: profile)
    defaults.set([1, 9], forKey: sitesKey)
    await stub.respond("/site", json: #"[{"id":1,"name":"站点1","domain":"s1.local","is_active":true}]"#)
    let system = SystemViewModel(apiService: api)
    await system.loadSites()
    XCTAssertEqual(system.defaultSearchSites, [1, 9], "待核对期间完整站点返回也不能裁剪默认站点")
    XCTAssertEqual(defaults.array(forKey: sitesKey) as? [Int], [1, 9])
    XCTAssertFalse(api.accountData.setIntSet([1], for: .defaultSearchSites, policy: .maintenance))
    XCTAssertEqual(defaults.array(forKey: sitesKey) as? [Int], [1, 9])
    system.defaultSearchSites = [1, 5]
    XCTAssertEqual(defaults.array(forKey: sitesKey) as? [Int], [1, 5], "用户主动修改默认站点应保存")

    // 2. 读选轨记忆触发 serverKey -> tmdb 合并：内存返回合并结果，但不改写磁盘；核实后再读才写回。
    let trackStore = TrackMemoryStore(accountData: api.accountData)
    let nativeKey = TrackMemoryStore.Key.server(name: "emby", type: "tv", id: "show-1")
    let workKey = TrackMemoryStore.Key.tmdb(TMDBRef(type: "tv", id: 100))
    let audio = PlayerTrack(id: 1, language: "chi", codec: "dca", channels: 6)
    trackStore.remember(.audio(audio), for: nativeKey, tracks: [audio])
    let trackURL = manager.accountData.playbackMemory.file(.trackMemory, profile: profile)
    let rawBeforeMergeRead = try Data(contentsOf: trackURL)

    let mergedWhilePending = trackStore.memory(for: workKey, serverKey: nativeKey)
    XCTAssertEqual(mergedWhilePending.audio, TrackFeatures(audio), "待核对期间读选轨记忆应照常返回合并结果")
    XCTAssertEqual(try Data(contentsOf: trackURL), rawBeforeMergeRead, "待核对期间读时合并不得写回磁盘")

    // 3. 选版记忆：待核对期间自动 forget 不改写磁盘，但在当前实例内存里跳过该坏源；手动重选会解除跳过。
    let versionStore = PlaybackVersionStore(accountData: api.accountData)
    let versionURL = manager.accountData.playbackMemory.file(.playbackVersionMemory, profile: profile)
    let file = ServerFileRef(server: "emby", itemID: "item-1")
    versionStore.remember("source-a", for: file)
    let versionDataBeforeForget = try Data(contentsOf: versionURL)
    XCTAssertEqual(versionStore.preference(for: file), .remembered("source-a"))
    XCTAssertTrue(versionStore.forget("source-a", for: file), "待核对期间应在本实例内临时跳过坏源")
    XCTAssertEqual(try Data(contentsOf: versionURL), versionDataBeforeForget, "待核对期间 forget 不得改写磁盘")
    XCTAssertEqual(versionStore.preference(for: file), .automatic, "当前实例应跳过该坏源以允许换版重试")
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: file), .remembered("source-a"),
      "磁盘中仍保留原账号的选版记忆")
    versionStore.remember("source-a", for: file)
    XCTAssertEqual(versionStore.preference(for: file), .remembered("source-a"), "手动重选后解除临时跳过")

    // 4. 缺失过滤规则按显式例外（reconcileActiveFilter）照常清理，仍存在的规则保留。
    system.selectedHardFilterRuleId = "deleted-hard"
    system.selectedSoftFilterRuleId = "kept-soft"
    await stub.respond(
      "/system/setting/CustomFilterRules",
      json: #"{"success":true,"data":{"value":[{"id":"kept-soft","name":"保留规则","rules":[]}]}}"#
    )
    await system.loadCustomFilterRules()
    XCTAssertNil(system.selectedHardFilterRuleId, "服务器上已删除的硬过滤规则在待核对期间仍应清除")
    XCTAssertEqual(system.selectedSoftFilterRuleId, "kept-soft")

    // 5. 试看规则属于用户意图：待核对期间分区已打开，通过设置表单可正常保存，但不会触发后台写服务器补齐规则组。
    let trial = api.sessionScope.episodeTrial
    let ruleVM = EpisodeTrialRuleViewModel(service: trial, apiService: api)
    ruleVM.draft.include = "2160p"
    ruleVM.draft.downloader = "qb"
    ruleVM.draft.filter_groups = [EpisodeTrialFilterProvisioning.groupName]
    XCTAssertTrue(ruleVM.save(), "待核对期间已打开试看分区时，保存试看规则应成功")
    XCTAssertNil(ruleVM.saveErrorMessage)
    XCTAssertEqual(trial.rule.include, "2160p")
    XCTAssertEqual(trial.rule.downloader, "qb")
    let savedRuleData = try XCTUnwrap(defaults.data(forKey: EpisodeTrialStorage.key(for: account, slot: .rule)))
    let decodedRule = try JSONDecoder().decode(EpisodeTrialRule.self, from: savedRuleData)
    XCTAssertEqual(decodedRule.include, "2160p")
    trial.noteFilterGroupPresent()
    XCTAssertFalse(defaults.bool(forKey: EpisodeTrialStorage.key(for: account, slot: .filterGroupSeen)))
    let ruleRequests = await stub.requestPaths().filter { $0.contains("UserFilterRuleGroups") }
    XCTAssertTrue(ruleRequests.isEmpty, "待核对期间保存规则不得触发后台修改服务器规则组")

    // 核实归属后，选轨读时合并与坏选版 forget 恢复落盘。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)

    _ = trackStore.memory(for: workKey, serverKey: nativeKey)
    XCTAssertNotEqual(try Data(contentsOf: trackURL), rawBeforeMergeRead, "核实后读时合并应写回磁盘")
    XCTAssertTrue(versionStore.forget("source-a", for: file))
    XCTAssertEqual(versionStore.preference(for: file), .automatic)
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: file), .automatic,
      "核实后 forget 应真正写入磁盘")
  }

  func testPendingAccountDoesNotAdoptLegacyTextStyleUntilVerified() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let legacyKey = "swiftfin.captionProfileID"
    defaults.set("large", forKey: legacyKey)
    let store = TrackMemoryStore(accountData: api.accountData)

    XCTAssertNil(store.settings.subtitleStyle.profileID, "待核对期间不套用设备级旧样式")
    var updated = store.settings
    updated.audio = .english
    XCTAssertTrue(store.saveSettings(updated), "用户主动修改选轨设置在待核对期间仍应保存")
    XCTAssertNil(store.settings.subtitleStyle.profileID, "保存别的选轨设置不能把旧样式顺带写进未核实的账号")
    XCTAssertEqual(defaults.string(forKey: legacyKey), "large", "旧样式留给核实后的账号")

    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertEqual(store.settings.subtitleStyle.profileID, "large", "核实后迁入旧样式")
    XCTAssertEqual(store.settings.audio, .english, "迁移不能覆盖待核对期间保存的设置")
    XCTAssertNil(defaults.string(forKey: legacyKey), "迁移落盘后删除旧键")
  }

  func testPendingAccountFollowSystemChoiceSurvivesVerification() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let legacyKey = "swiftfin.captionProfileID"
    defaults.set("large", forKey: legacyKey)
    let model = SystemViewModel(apiService: api)
    let store = TrackMemoryStore(accountData: api.accountData)

    model.selectDefaultTextStyle(.embedded)
    XCTAssertEqual(store.settings.defaultTextStyle, .embedded, "待核对期间也要能改成自带样式")
    model.selectDefaultTextStyle(.system(nil))
    XCTAssertEqual(store.settings.defaultTextStyle, .system(nil))

    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertEqual(store.settings.defaultTextStyle, .system(nil), "核实后不能被设备级旧样式覆盖")
    XCTAssertNil(defaults.string(forKey: legacyKey), "旧键仍要消费掉，不能留给下一个账号")
  }

  func testPendingAccountSelectingEmbeddedKeepsLegacySystemStyle() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let legacyKey = "swiftfin.captionProfileID"
    defaults.set("large", forKey: legacyKey)
    let model = SystemViewModel(apiService: api)
    let store = TrackMemoryStore(accountData: api.accountData)

    model.selectDefaultTextStyle(.embedded)
    XCTAssertEqual(store.settings.defaultTextStyle, .embedded)

    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertEqual(
      model.trackSettings.subtitleStyle, .init(prefersEmbedded: true, profileID: "large"),
      "核实完成后要主动迁移并通知已经打开的设置页，不能等谁来读一次 store")
    XCTAssertEqual(
      store.settings.subtitleStyle, .init(prefersEmbedded: true, profileID: "large"),
      "选自带样式不算选过系统样式，核实后仍要补上设备级旧样式")
    XCTAssertNil(defaults.string(forKey: legacyKey), "迁移落盘后删旧键")
  }

  func testPendingAudioSkipSurvivesPlayerRecreationAndFlushesOnlyUnchangedAudio() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let profile = try XCTUnwrap(api.profileKey)
    let disk = TrackMemoryStore(profile: profile, defaults: defaults)
    let old = PlayerTrack(id: 1, language: "en", codec: "aac")
    let new = PlayerTrack(id: 2, language: "ja", codec: "eac3")
    let server = TrackMemoryStore.Key.server(name: "emby", type: "tv", id: "1")
    let series = TrackMemoryStore.Key.tmdb(.init(type: "tv", id: 123))
    let changed = TrackMemoryStore.Key.tmdb(.init(type: "tv", id: 456))
    let reselected = TrackMemoryStore.Key.tmdb(.init(type: "tv", id: 789))
    let store = TrackMemoryStore(accountData: api.accountData)
    for key in [server, changed, reselected] {
      store.remember(.audio(old), for: key)
      store.remember(.subtitle(nil), for: key)
    }
    XCTAssertTrue(store.forgetAudio(for: series, serverKey: server))
    XCTAssertTrue(store.forgetAudio(for: changed))
    XCTAssertTrue(store.forgetAudio(for: reselected))
    let reopened = TrackMemoryStore(accountData: api.accountData)
    XCTAssertNil(reopened.memory(for: server).audio)
    XCTAssertNil(reopened.memory(for: series, serverKey: server).audio)
    XCTAssertEqual(disk.memory(for: server).audio, TrackFeatures(old))
    reopened.remember(.audio(old), for: reselected)
    XCTAssertEqual(reopened.memory(for: reselected).audio, TrackFeatures(old))
    disk.remember(.audio(new), for: changed)
    XCTAssertEqual(reopened.memory(for: changed).audio, TrackFeatures(new))
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertNil(disk.memory(for: server).audio)
    XCTAssertEqual(disk.memory(for: server).subtitle, .off)
    XCTAssertEqual(disk.memory(for: changed).audio, TrackFeatures(new))
    XCTAssertEqual(disk.memory(for: reselected).audio, TrackFeatures(old))
  }

  func testSkippedAudioFollowsSubtitleAndStyleMergeUntilVerification() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let disk = TrackMemoryStore(profile: try XCTUnwrap(api.profileKey), defaults: defaults)
    let store = TrackMemoryStore(accountData: api.accountData)
    let track = PlayerTrack(id: 1, language: "en", codec: "aac")
    let first = TrackMemoryStore.Key.server(name: "A", type: "tv", id: "one")
    let second = TrackMemoryStore.Key.server(name: "A", type: "tv", id: "two")
    let show = TrackMemoryStore.Key.tmdb(.init(type: "tv", id: 123))
    let other = TrackMemoryStore.Key.tmdb(.init(type: "tv", id: 456))
    for (local, work) in [(first, show), (second, other)] {
      store.remember(.audio(track), for: local)
      XCTAssertTrue(store.forgetAudio(for: work, serverKey: local))
    }
    store.remember(.subtitle(nil), for: show, serverKey: first)
    store.rememberTextStyle(.init(prefersEmbedded: true, profileID: "large"), for: other, serverKey: second)
    let reopened = TrackMemoryStore(accountData: api.accountData)
    for key in [show, first, other, second] {
      XCTAssertNil(reopened.memory(for: key).audio)
      XCTAssertEqual(disk.memory(for: key).audio, TrackFeatures(track), "待核对时不持久化自动淘汰")
    }
    // 同一作品在另一台服务器上再次手选相同音轨，原来的淘汰决定也要撤销。
    reopened.remember(.audio(track), for: other, serverKey: .server(name: "B", type: "tv", id: "two"))
    XCTAssertEqual(reopened.memory(for: second).audio, TrackFeatures(track))
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertNil(disk.memory(for: show).audio)
    XCTAssertEqual(disk.memory(for: show).subtitle, .off)
    XCTAssertEqual(disk.memory(for: other).audio, TrackFeatures(track))
    XCTAssertEqual(disk.memory(for: other).subtitleStyle, .init(prefersEmbedded: true, profileID: "large"))
  }

  func testAudioSkipDoesNotFlushAfterOwnerChangeOrFirstVerification() async throws {
    for first in [false, true] {
      let manager = try await (first ? makeFirstUnverifiedSession() : makePendingVerifiedSession())
      let api = manager.current
      let profile = try XCTUnwrap(api.profileKey)
      let key = TrackMemoryStore.Key.server(name: "emby", type: "tv", id: "private")
      let track = PlayerTrack(id: 1, language: "en", codec: "aac")
      let store = TrackMemoryStore(accountData: api.accountData)
      store.remember(.audio(track), for: key)
      XCTAssertTrue(store.forgetAudio(for: key))
      XCTAssertNil(TrackMemoryStore(accountData: api.accountData).memory(for: key).audio)
      await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerB)"}}"#)
      await api.verifyAccount()
      XCTAssertEqual(api.isValid, first)
      XCTAssertEqual(TrackMemoryStore(profile: profile, defaults: defaults).memory(for: key).audio, TrackFeatures(track))
      manager.logout()
    }
  }

  func testPendingSkippedPlaybackVersionFlushesToDiskOnSameOwnerVerificationAndDoesNotTouchDiskOnOwnerSwitch()
    async throws
  {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let profile = try XCTUnwrap(api.profileKey)
    let versionStore = PlaybackVersionStore(accountData: api.accountData)
    let fileA = ServerFileRef(server: "emby", itemID: "item-flush-a")
    versionStore.remember("source-a", for: fileA)

    XCTAssertTrue(versionStore.forget("source-a", for: fileA))
    XCTAssertEqual(versionStore.preference(for: fileA), .automatic)
    XCTAssertTrue(api.accountData.isPlaybackVersionSkipped("source-a", for: fileA))
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: fileA), .remembered("source-a"),
      "待核对期间不得改写磁盘上的选版记忆")

    // 同一账号归属核实后，无需再次触发 forget，待核对期间跳过的坏版本应自动补写落盘。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.isValid)
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertFalse(api.accountData.isPlaybackVersionSkipped("source-a", for: fileA))
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: fileA), .automatic,
      "同账号核实后应自动把待核对期间跳过的坏版本从磁盘清除")

    // 再次进入待核对并跳过另一坏版本，但核实结果变为不同 owner：旧实例失效，不得改动原账号磁盘记忆。
    let fileB = ServerFileRef(server: "emby", itemID: "item-flush-b")
    versionStore.remember("source-b", for: fileB)
    await stub.respond("/widget/context", status: -1)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"renewed-token-2","token_type":"bearer","user_id":1,"user_name":"admin","super_user":true}"#
    )
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(api.isValid)
    XCTAssertTrue(api.session.ownership.pending)
    XCTAssertTrue(versionStore.forget("source-b", for: fileB))
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: fileB), .remembered("source-b"))

    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerB)"}}"#)
    await api.verifyAccount()
    XCTAssertFalse(api.isValid)
    XCTAssertEqual(manager.session.account?.owner, .verified(ownerB))
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: fileB), .remembered("source-b"),
      "核实结果切换为另一 owner 时，旧实例不得把待核对跳过项落盘覆盖原记录")
  }

  func testSeriesSkipCanRemoveLastChoiceWhileOwnershipIsPending() async throws {
    for first in [false, true] {
      let manager = try await (first ? makeFirstUnverifiedSession() : makePendingVerifiedSession())
      XCTAssertFalse(manager.session.canMaintainAccount)
      let scope = manager.current.accountData
      let store = SeriesSkipStore(accountData: scope)
      let series = try XCTUnwrap(TrackMemoryStore.Identity(
        item: ServerMediaItem(id: "1", kind: .episode, seriesID: "s"), server: "emby", workTMDBID: nil))
      XCTAssertTrue(store.setMode(.manual, for: series))
      XCTAssertNotNil(try scope.readData(for: .seriesSkipMemory))
      XCTAssertTrue(store.setMode(nil, for: series))
      XCTAssertNil(try scope.readData(for: .seriesSkipMemory))
      XCTAssertNil(scope.playbackMemoryLossDates()[.seriesSkipMemory])
      manager.logout()
    }
  }

  private func episodeRecord(_ id: String) throws -> EpisodeFileMemory.Record {
    let item = ServerMediaItem(id: id, kind: .episode, seasonNumber: 1, episodeNumber: 1, seriesID: "s1")
    let candidate = EpisodeFileCandidate(
      id: ServerFileRef(server: "mp", itemID: id), destination: .init(), series: 100, episode: 101,
      item: item, coverage: [], match: nil, remembered: false)
    return try XCTUnwrap(EpisodeFileMemory.Record(candidate, owner: .init(key: "owner", instance: nil), fresh: item))
  }

  func testPreferredFilesMoveFromDefaultsOnLaunchAndKeepWorking() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let profile = try XCTUnwrap(manager.current.profileKey)
    let movie = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "222"])
    let movieFile = MovieFilePreference(
      file: .init(server: "mp", itemID: "m1"), owner: .init(key: "owner", instance: nil))
    let record = try episodeRecord("e1")
    XCTAssertTrue(EpisodeFileMemory(data: manager.current.accountData).remember(record))
    XCTAssertTrue(MovieFileMemory(data: manager.current.accountData).setPreferred(movieFile, for: movie))
    // 还原成旧版：同样的内容只在偏好库里。
    let files = manager.accountData.playbackMemory
    let kinds: [AccountPreferenceID] = [.episodeFileMemory, .movieFileMemory]
    let old = try kinds.map { ($0, try XCTUnwrap(try files.read($0, profile: profile))) }
    try files.clear(profile: profile)
    for (kind, data) in old { defaults.set(data, forKey: kind.storageKey(profileKey: profile)) }

    let restarted = launch()
    for (kind, data) in old {
      XCTAssertNil(defaults.object(forKey: kind.storageKey(profileKey: profile)))
      XCTAssertEqual(try Data(contentsOf: files.file(kind, profile: profile)), data)
    }
    let account = restarted.current.accountData
    XCTAssertEqual(EpisodeFileMemory(data: account).records(for: 100), [record])
    XCTAssertEqual(MovieFileMemory(data: account).preferredFile(for: movie), movieFile)
    let settings = SystemViewModel(apiService: restarted.current)
    settings.reloadPlaybackSettings()
    XCTAssertNil(settings.playbackMemoryStatusLine)

    // 搬过来后没再改过的首选，被系统清理时两类都要能发现。
    try FileManager.default.removeItem(at: files.directory)
    settings.reloadPlaybackSettings()
    XCTAssertEqual(Set(account.playbackMemoryLossDates().keys), Set(kinds))
    XCTAssertTrue(try XCTUnwrap(settings.playbackMemoryStatusLine).hasSuffix("部分影片的文件选择已丢失，需要重新选"))
  }

  func testLostPreferredFilesAreReportedButCancellingTheLastOneIsNot() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    let settings = SystemViewModel(apiService: api)
    let episodes = EpisodeFileMemory(data: api.accountData)
    let movies = MovieFileMemory(data: api.accountData)
    let movie = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "222"])
    let movieFile = MovieFilePreference(
      file: .init(server: "mp", itemID: "m1"), owner: .init(key: "owner", instance: nil))
    let record = try episodeRecord("e1")
    let directory = manager.accountData.playbackMemory.directory

    XCTAssertTrue(episodes.remember(record))
    XCTAssertTrue(movies.setPreferred(movieFile, for: movie))
    XCTAssertTrue(episodes.remove(record, policy: .userIntent))
    XCTAssertTrue(movies.setPreferred(nil, for: movie))
    XCTAssertNil(try api.accountData.readData(for: .episodeFileMemory))
    XCTAssertNil(try api.accountData.readData(for: .movieFileMemory))
    try FileManager.default.removeItem(at: directory)
    settings.reloadPlaybackSettings()
    XCTAssertNil(settings.playbackMemoryStatusLine)

    XCTAssertTrue(episodes.remember(record))
    XCTAssertTrue(movies.setPreferred(movieFile, for: movie))
    try FileManager.default.removeItem(at: directory)
    settings.reloadPlaybackSettings()
    XCTAssertTrue(try XCTUnwrap(settings.playbackMemoryStatusLine).hasSuffix("部分影片的文件选择已丢失，需要重新选"))
    XCTAssertTrue(episodes.records(for: 100).isEmpty)
    XCTAssertNil(movies.preferredFile(for: movie))

    settings.clearPlaybackMemory(for: api.sessionSnapshot())
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertTrue(api.accountData.playbackMemoryLossDates().isEmpty)
  }

  func testUnreadablePlaybackFilesPreserveChoicesAndPendingEvictionsUntilRetry() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let scope = api.accountData
    let profile = try XCTUnwrap(api.profileKey)
    let tracks = TrackMemoryStore(accountData: scope)
    let versions = PlaybackVersionStore(accountData: scope)
    let audio = PlayerTrack(id: 1, language: "en", codec: "aac")
    let key = TrackMemoryStore.Key.server(name: "emby", type: "movie", id: "1")
    let other = TrackMemoryStore.Key.server(name: "emby", type: "movie", id: "2")
    let file = ServerFileRef(server: "emby", itemID: "1")
    let otherFile = ServerFileRef(server: "emby", itemID: "2")
    tracks.remember(.audio(audio), for: key)
    tracks.remember(.subtitle(nil), for: other)
    versions.remember("gone", for: file)
    versions.remember("keep", for: otherFile)
    XCTAssertTrue(tracks.forgetAudio(for: key))
    XCTAssertTrue(versions.forget("gone", for: file))
    let skips = SeriesSkipStore(accountData: scope)
    let series = try XCTUnwrap(TrackMemoryStore.Identity(
      item: ServerMediaItem(id: "1", kind: .episode, seriesID: "s"), server: "emby", workTMDBID: nil))
    XCTAssertTrue(skips.setMode(.manual, for: series))
    let episodes = EpisodeFileMemory(data: scope)
    let movies = MovieFileMemory(data: scope)
    let movie = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "222"])
    let movieFile = MovieFilePreference(file: file, owner: .init(key: "owner", instance: nil))
    let episode = try episodeRecord("e1")
    XCTAssertTrue(episodes.remember(episode))
    XCTAssertTrue(movies.setPreferred(movieFile, for: movie))
    let saved = try PlaybackMemoryFiles.kinds.map { kind in
      let url = scope.store.playbackMemory.file(kind, profile: profile)
      return (url, try Data(contentsOf: url))
    }
    do {
      // 目录仍能写入，读失败后错误地从空表保存会覆盖原文件。
      defer {
        for (url, _) in saved { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
      }
      for (url, _) in saved {
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertThrowsError(try Data(contentsOf: url))
      }
      await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
      await api.verifyAccount()
      XCTAssertTrue(api.session.canMaintainAccount)
      XCTAssertTrue(scope.isPlaybackVersionSkipped("gone", for: file))
      XCTAssertEqual(versions.preference(for: otherFile), .automatic)
      XCTAssertEqual(tracks.memory(for: other), TrackMemory())
      versions.remember("replacement", for: otherFile)
      tracks.remember(.audio(audio), for: other)
      tracks.remember(.subtitle(nil), for: .tmdb(.init(type: "movie", id: 2)), serverKey: other)
      XCTAssertThrowsError(try skips.selection(for: series).mode)
      XCTAssertFalse(skips.setMode(.off, for: series))
      XCTAssertFalse(episodes.remember(try episodeRecord("e2")))
      XCTAssertFalse(movies.setPreferred(.init(file: otherFile, owner: movieFile.owner), for: movie))
      XCTAssertFalse(movies.setPreferred(nil, for: movie))
      XCTAssertTrue(scope.playbackMemoryLossDates().isEmpty)
    }
    for (url, original) in saved { XCTAssertEqual(try Data(contentsOf: url), original) }
    XCTAssertEqual(try skips.selection(for: series).mode, .manual)
    XCTAssertEqual(episodes.records(for: 100), [episode])
    XCTAssertEqual(movies.preferredFile(for: movie), movieFile)
    let diskTracks = TrackMemoryStore(profile: profile, defaults: defaults)
    let diskVersions = PlaybackVersionStore(profile: profile, defaults: defaults)
    XCTAssertEqual(diskTracks.memory(for: key).audio, TrackFeatures(audio))
    XCTAssertNil(tracks.memory(for: key).audio)
    XCTAssertEqual(diskVersions.preference(for: file), .remembered("gone"))
    XCTAssertEqual(versions.preference(for: file), .automatic)
    api.resumeAccountWork()
    XCTAssertNil(diskTracks.memory(for: key).audio)
    XCTAssertEqual(diskVersions.preference(for: file), .automatic)
    XCTAssertFalse(scope.isPlaybackVersionSkipped("gone", for: file))
    XCTAssertEqual(tracks.memory(for: other).subtitle, .off)
    XCTAssertEqual(versions.preference(for: otherFile), .remembered("keep"))
  }

  func testFailedVersionFlushKeepsSkippingUntilRemovalSucceeds() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let profile = try XCTUnwrap(api.profileKey)
    let legacy = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: profile)
    let file = ServerFileRef(server: "emby", itemID: "1")
    defaults.set(Data(#"[{"file":{"server":"emby","itemID":"1"},"sourceID":"gone"}]"#.utf8), forKey: legacy)
    defaults.refusedRemoval = legacy
    let versions = PlaybackVersionStore(accountData: api.accountData)
    XCTAssertTrue(versions.forget("gone", for: file))
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertEqual(versions.preference(for: file), .automatic)
    XCTAssertTrue(api.accountData.isPlaybackVersionSkipped("gone", for: file))
    let disk = PlaybackVersionStore(profile: profile, defaults: defaults)
    XCTAssertEqual(disk.preference(for: file), .remembered("gone"))
    defaults.refusedRemoval = nil
    api.resumeAccountWork()
    XCTAssertFalse(api.accountData.isPlaybackVersionSkipped("gone", for: file))
    XCTAssertEqual(disk.preference(for: file), .automatic)
  }

  func testFirstUnverifiedSkippedPlaybackVersionStaysInMemoryAndDoesNotFlushDiskOnVerification() async throws {
    // 先由 ownerA 在共享 profileKey 上记住选版后退出登录。
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let profile = try XCTUnwrap(manager.current.profileKey)
    let file = ServerFileRef(server: "emby", itemID: "item-first-unverified")
    PlaybackVersionStore(accountData: manager.current.accountData).remember("source-a", for: file)
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: file), .remembered("source-a"))
    manager.logout()

    // ownerB 登录时首次归属接口超时（account == nil），在首次未核实态跳过坏版本。
    await configureAdmin(owner: nil)
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    XCTAssertNil(api.session.account)
    XCTAssertTrue(api.session.ownership.pending)
    let versionStore = PlaybackVersionStore(accountData: api.accountData)
    XCTAssertEqual(versionStore.preference(for: file), .remembered("source-a"))
    XCTAssertTrue(versionStore.forget("source-a", for: file))
    XCTAssertEqual(versionStore.preference(for: file), .automatic)
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: file), .remembered("source-a"))

    // 首次核实为 ownerB（沿用同一 APIService 实例）：跳过项继续在内存生效，不得自动回写删掉原磁盘记录。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerB)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.isValid)
    XCTAssertEqual(api.session.account?.owner, .verified(ownerB))
    XCTAssertEqual(versionStore.preference(for: file), .automatic, "首次未核实记下的跳过项在当前实例内存继续生效")
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile, defaults: defaults).preference(for: file), .remembered("source-a"),
      "首次核实归属时不得把无原归属可比对的跳过项补写落盘")
  }

  func testPendingTrialCancelIntentAndSentReceiptPersistThroughRepositoryAndRejectAfterInvalidation() async throws {
    let manager = try await makePendingVerifiedSession()
    let api = manager.current
    let account = try XCTUnwrap(api.session.account)
    let credential = sampleCredential(subscriptionID: 55)
    let credentialsKey = EpisodeTrialStorage.key(for: account, slot: .credentials)
    defaults.set(try JSONEncoder().encode([credential]), forKey: credentialsKey)

    let trial = api.sessionScope.episodeTrial
    XCTAssertEqual(trial.credentials, [credential])
    XCTAssertTrue(trial.canCancelTrial)

    // 待核对期间用户取消试看：取消意图经仓库 .userIntent 落盘，随后因归属未核实返回 pending。
    let outcome = await trial.cancelTrial(subscriptionID: 55)
    XCTAssertEqual(outcome, .pending)
    let persistedAfterCancel = try JSONDecoder().decode(
      [EpisodeTrialCredential].self,
      from: XCTUnwrap(defaults.data(forKey: credentialsKey))
    )
    XCTAssertEqual(persistedAfterCancel.first?.cancelRequested, true, "待核对期间取消意图应通过仓库落盘")

    // 已发写入的回执经仓库 .sentReceipt 在待核对期间也允许落盘。
    var withBatch = persistedAfterCancel
    withBatch[0].batchID = "batch-42"
    try api.accountData.writeTrialData(
      try JSONEncoder().encode(withBatch), to: .credentials, for: account, policy: .sentReceipt)
    let persistedAfterReceipt = try JSONDecoder().decode(
      [EpisodeTrialCredential].self,
      from: XCTUnwrap(defaults.data(forKey: credentialsKey))
    )
    XCTAssertEqual(persistedAfterReceipt.first?.batchID, "batch-42")

    // 实例失效后，取消意图与回执写入均必须被仓库拒绝。
    manager.logout()
    XCTAssertThrowsError(
      try api.accountData.writeTrialData(
        try JSONEncoder().encode([credential]), to: .credentials, for: account, policy: .sentReceipt)
    )
    XCTAssertThrowsError(
      try api.accountData.writeTrialData(
        try JSONEncoder().encode([credential]), to: .credentials, for: account, policy: .userIntent)
    )
  }

  // MARK: - 首次未核实（isValid && account == nil）

  func testFirstUnverifiedSessionAllowsProfilePreferencesBlocksMigrationAndKeepsTrialClosed() async throws {
    let legacyHomeKey = "home.latestMedia.selectedServer.v1"
    let legacySitesKey = "defaultSearchSites_\(server)_admin"
    defaults.set("旧首页服务器", forKey: legacyHomeKey)
    defaults.set([7, 8], forKey: legacySitesKey)

    let manager = try await makeFirstUnverifiedSession()
    let api = manager.current
    let profile = try XCTUnwrap(api.profileKey)
    let newHomeKey = AccountPreferenceID.homeLatestMediaServer.storageKey(profileKey: profile)
    let newSitesKey = AccountPreferenceID.defaultSearchSites.storageKey(profileKey: profile)

    let home = HomeViewModel(apiService: api)
    let system = SystemViewModel(apiService: api)
    XCTAssertEqual(home.selectedLatestMediaServer, "")
    XCTAssertEqual(system.defaultSearchSites, [])
    XCTAssertEqual(defaults.string(forKey: legacyHomeKey), "旧首页服务器", "首次未核实时不得迁移旧首页选择")
    XCTAssertEqual(defaults.array(forKey: legacySitesKey) as? [Int], [7, 8], "首次未核实时不得迁移旧用户名站点键")
    XCTAssertNil(defaults.object(forKey: newHomeKey))
    XCTAssertNil(defaults.object(forKey: newSitesKey))

    system.defaultSubtitleSearchSites = [3]
    XCTAssertEqual(system.defaultSubtitleSearchSites, [3], "首次未核实时用户主动修改偏好应生效")

    let ruleVM = EpisodeTrialRuleViewModel(service: api.sessionScope.episodeTrial, apiService: api)
    ruleVM.draft.include = "HDR"
    XCTAssertFalse(ruleVM.save(), "首次未核实时试看分区未打开，不能保存试看规则")
    XCTAssertNotNil(ruleVM.saveErrorMessage)

    // 核实之后：首页旧选择和设置页旧用户名键各迁移一次并移除旧键。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)

    let verifiedHome = HomeViewModel(apiService: api)
    XCTAssertEqual(verifiedHome.selectedLatestMediaServer, "旧首页服务器")
    XCTAssertEqual(defaults.string(forKey: newHomeKey), "旧首页服务器")
    XCTAssertNil(defaults.object(forKey: legacyHomeKey), "迁移完成后应移除旧版首页键")

    XCTAssertEqual(system.defaultSearchSites, [7, 8])
    XCTAssertEqual(defaults.array(forKey: newSitesKey) as? [Int], [7, 8])
    XCTAssertNil(defaults.object(forKey: legacySitesKey), "迁移完成后应移除旧版用户名键")

    defaults.set("更早的旧值", forKey: legacyHomeKey)
    defaults.set([99], forKey: legacySitesKey)
    XCTAssertEqual(HomeViewModel(apiService: api).selectedLatestMediaServer, "旧首页服务器")
    XCTAssertEqual(system.defaultSearchSites, [7, 8])
  }

  func testTrialRuleDraftOpenedBeforeFirstVerificationCannotOverwriteSavedRuleAfterVerification() async throws {
    let profile = "\(server)|user:1"
    let account = AccountIdentity(profileKey: profile, owner: .verified(ownerA))
    let originalRule = EpisodeTrialRule(
      sites: [3], include: "旧包含", filterGroups: ["自定义组"], downloader: "qb"
    )
    let ruleKey = EpisodeTrialStorage.key(for: account, slot: .rule)
    defaults.set(try JSONEncoder().encode(originalRule), forKey: ruleKey)

    let manager = try await makeFirstUnverifiedSession()
    let api = manager.current
    let trial = api.sessionScope.episodeTrial
    XCTAssertFalse(trial.isPartitionOpen)

    // 首次核实前打开编辑器，草稿基于默认规则初始化。
    let staleEditor = EpisodeTrialRuleViewModel(service: trial, apiService: api)
    XCTAssertNil(staleEditor.draft.downloader)

    // 随后原地核实成功，试看服务打开分区并加载原有规则。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(trial.isPartitionOpen)
    XCTAssertEqual(trial.rule, originalRule)

    // 旧草稿只改关键词再点保存：必须拒绝，不能把原下载器、站点和规则组覆盖掉。
    staleEditor.draft.include = "仅改关键词"
    XCTAssertFalse(staleEditor.save(), "分区打开前创建的默认草稿不得在原地核实后覆盖原规则")
    XCTAssertNotNil(staleEditor.saveErrorMessage)
    XCTAssertEqual(trial.rule, originalRule)
    let persisted = try JSONDecoder().decode(EpisodeTrialRule.self, from: XCTUnwrap(defaults.data(forKey: ruleKey)))
    XCTAssertEqual(persisted, originalRule)

    // 关闭后重新打开编辑器，草稿带有原规则，再保存才能成功。
    let freshEditor = EpisodeTrialRuleViewModel(service: trial, apiService: api)
    XCTAssertEqual(freshEditor.draft.downloader, "qb")
    freshEditor.draft.include = "新包含"
    XCTAssertTrue(freshEditor.save())
    XCTAssertEqual(trial.rule.downloader, "qb")
    XCTAssertEqual(trial.rule.sites, [3])
    XCTAssertEqual(trial.rule.filterGroups, ["自定义组"])
    XCTAssertEqual(trial.rule.include, "新包含")
  }

  // MARK: - 迁入/迁出日志保护与重登续迁

  func testInterruptedMigrationIncomingJournalBlocksHalfMigratedOpenOnReloginAndResumesWhenDiskRecovers()
    async throws
  {
    let profile = "\(server)|user:1"
    let legacy = EpisodeTrialStorage.legacyPrefix + profile
    let targetA = AccountIdentity(profileKey: profile, owner: .verified(ownerA))
    let credential = sampleCredential(subscriptionID: 77)

    // 预置旧版试看记录与待升级的会话记录，在写入 filterGroupSeen 时中断迁移，留下指向 targetA 的 .outgoing 日志。
    await configureAdmin(owner: ownerA)
    defaults.set(try JSONEncoder().encode([credential]), forKey: legacy + ".credentials")
    defaults.set(true, forKey: legacy + ".filterGroupSeen")
    let legacyRecord = StoredSessionRecord(
      formatVersion: StoredSessionRecord.featurePermissionsVersion,
      revision: 1,
      baseURL: server,
      token: "old-token",
      currentUser: Token(
        access_token: "", token_type: "bearer", super_user: FlexibleBool(true),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 1, user_name: "admin", avatar: nil),
      username: "admin",
      password: "secret",
      imageNamespace: UUID().uuidString,
      ownership: nil,
      lastConfirmedBackendVersion: "v3.3.5"
    )
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(legacyRecord))

    defaults.refusedKey = EpisodeTrialStorage.key(for: targetA, slot: .filterGroupSeen)
    let first = launch()
    await first.current.refreshCurrentUserForStartup()
    XCTAssertEqual(first.session.pendingTrialMigration, legacy)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNotNil(defaults.data(forKey: EpisodeTrialStorage.key(for: targetA, slot: .credentials)))

    // 退出登录清掉会话里的 trialMigration 绑定，再手动重新登录同一账号；磁盘仍拒绝写入时不得打开半迁移分区。
    first.logout()
    _ = try await first.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(first.session.account, targetA)
    XCTAssertTrue(first.current.sessionScope.episodeTrial.credentials.isEmpty, "存在未完成迁入日志时不得打开半迁移分区")
    XCTAssertFalse(first.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertNil(first.current.accountData.openTrialPartition())
    let blockedRuleVM = EpisodeTrialRuleViewModel(
      service: first.current.sessionScope.episodeTrial, apiService: first.current)
    blockedRuleVM.draft.include = "半迁移写入"
    XCTAssertFalse(blockedRuleVM.save(), "半迁移分区不得写入新规则")

    // 另一账号 ownerB 登录不受 targetA 的迁入日志影响，也不能认领它。
    await configureAdmin(owner: ownerB)
    _ = try await first.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(first.session.account?.owner, .verified(ownerB))
    XCTAssertTrue(first.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertTrue(first.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))

    // 磁盘恢复后重新登录同一目标账号 targetA：自动续迁完成并正常打开完整分区，不会永久锁死。
    defaults.refusedKey = nil
    await configureAdmin(owner: ownerA)
    _ = try await first.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(first.session.account, targetA)
    XCTAssertNil(first.session.pendingTrialMigration)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
    XCTAssertTrue(first.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertEqual(first.current.sessionScope.episodeTrial.credentials, [credential])
    XCTAssertTrue(first.current.sessionScope.episodeTrial.hasSeenFilterGroup)
  }

  func testUnsupportedInterruptedMigrationDoesNotAutoResumeAcrossLogoutAndKeepsPartitionBlocked() async throws {
    let profile = "\(server)|user:1"
    let legacy = EpisodeTrialStorage.legacyPrefix + profile
    let unsupportedTarget = AccountIdentity(profileKey: profile, owner: .unsupported)
    let credential = sampleCredential(subscriptionID: 78)

    await configureAdmin(owner: nil)
    await stub.respond("/widget/context", status: 403, json: #"{"detail":"forbidden"}"#)
    defaults.set(try JSONEncoder().encode([credential]), forKey: legacy + ".credentials")
    defaults.set(true, forKey: legacy + ".filterGroupSeen")
    let legacyRecord = StoredSessionRecord(
      formatVersion: StoredSessionRecord.featurePermissionsVersion,
      revision: 1,
      baseURL: server,
      token: "old-token",
      currentUser: Token(
        access_token: "", token_type: "bearer", super_user: FlexibleBool(true),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 1, user_name: "admin", avatar: nil),
      username: "admin",
      password: "secret",
      imageNamespace: UUID().uuidString,
      ownership: nil,
      lastConfirmedBackendVersion: "v3.3.5"
    )
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(legacyRecord))

    defaults.refusedKey = EpisodeTrialStorage.key(for: unsupportedTarget, slot: .filterGroupSeen)
    let first = launch()
    await first.current.refreshCurrentUserForStartup()
    XCTAssertEqual(first.session.account, unsupportedTarget)
    XCTAssertEqual(first.session.pendingTrialMigration, legacy)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))

    // 登出后磁盘恢复并重新以 .unsupported 登录：不能跨登出自动续迁，也不能打开半迁移分区或绑定反向迁移来源。
    first.logout()
    defaults.refusedKey = nil
    _ = try await first.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(first.session.account, unsupportedTarget)
    XCTAssertNil(first.session.pendingTrialMigration, ".unsupported 无法跨登出证明同一账号，不得自动续迁")
    XCTAssertNil(first.session.ownership.migrationSource)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(first.current.accountData.openTrialPartition(), "存在未完成迁入日志时不得打开半迁移分区")
    XCTAssertFalse(first.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertTrue(first.current.sessionScope.episodeTrial.credentials.isEmpty)
  }

  private func seedLegacyJournalAndUnsupportedSeason2() async throws -> (
    manager: SessionManager, legacy: String, targetA: AccountIdentity, unsupportedTarget: AccountIdentity
  ) {
    let profile = "\(server)|user:1"
    let legacy = EpisodeTrialStorage.legacyPrefix + profile
    let targetA = AccountIdentity(profileKey: profile, owner: .verified(ownerA))
    let unsupportedTarget = AccountIdentity(profileKey: profile, owner: .unsupported)
    let season1 = sampleCredential(subscriptionID: 77, season: 1, episode: 2)
    let season2 = sampleCredential(subscriptionID: 88, season: 2, episode: 1)

    // 1. 旧版第一季迁往 ownerA 时日志已落盘，但目标凭据写入失败，留下指向 targetA 的 legacy.outgoing。
    await configureAdmin(owner: ownerA)
    defaults.set(try JSONEncoder().encode([season1]), forKey: legacy + ".credentials")
    let legacyRecord = StoredSessionRecord(
      formatVersion: StoredSessionRecord.featurePermissionsVersion,
      revision: 1,
      baseURL: server,
      token: "old-token",
      currentUser: Token(
        access_token: "", token_type: "bearer", super_user: FlexibleBool(true),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 1, user_name: "admin", avatar: nil),
      username: "admin",
      password: "secret",
      imageNamespace: UUID().uuidString,
      ownership: nil,
      lastConfirmedBackendVersion: "v3.3.5"
    )
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(legacyRecord))

    defaults.refusedKey = EpisodeTrialStorage.key(for: targetA, slot: .credentials)
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.account, targetA)
    XCTAssertEqual(manager.session.pendingTrialMigration, legacy)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: EpisodeTrialStorage.key(for: targetA, slot: .credentials)))

    // 2. 登出后 owner 接口被拦截，在全新的 .unsupported 分区建立第二季试看（记录 migrationSource = unsupported）。
    manager.logout()
    defaults.refusedKey = nil
    await configureAdmin(owner: nil)
    await stub.respond("/widget/context", status: 403, json: #"{"detail":"forbidden"}"#)
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(manager.session.account, unsupportedTarget)
    XCTAssertEqual(manager.session.ownership.migrationSource, unsupportedTarget.trialKey)
    try manager.current.accountData.writeTrialData(
      try JSONEncoder().encode([season2]), to: .credentials, for: unsupportedTarget, policy: .maintenance)
    return (manager, legacy, targetA, unsupportedTarget)
  }

  func testMultipleMigrationSourcesDirectRecoveryMergesBothSeasonsWithoutLosingLegacyCredential() async throws {
    let (manager, legacy, targetA, unsupportedTarget) = try await seedLegacyJournalAndUnsupportedSeason2()

    // 接口恢复后直接核实 ownerA：先跑完 legacy.outgoing 迁入第一季，再合并 unsupported 第二季，一次核实即完整打开。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await manager.current.verifyAccount(.foreground)
    XCTAssertEqual(manager.session.account, targetA)
    XCTAssertNil(manager.session.pendingTrialMigration)
    XCTAssertNil(manager.session.ownership.migrationSource)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
    XCTAssertFalse(manager.accountData.hasTrialData(for: unsupportedTarget))
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.isPartitionOpen)
    let mergedIDs = Set(manager.current.sessionScope.episodeTrial.credentials.compactMap(\.subscriptionID))
    XCTAssertEqual(mergedIDs, [77, 88], "双迁移来源同时存在时应保留两季试看凭据")
  }

  func testMultipleMigrationSourcesDrainIncomingJournalBeforeMergingUnsupportedFallback() async throws {
    let (manager, legacy, targetA, unsupportedTarget) = try await seedLegacyJournalAndUnsupportedSeason2()

    // 3a. 若磁盘仍拒绝写入 targetA：恢复 ownerA 时立即把 unsupported 绑定到 targetA（清空 migrationSource），
    //     但执行阶段先被 legacy.outgoing 挡住，不提前改写 targetA，也不让第二来源悬空。
    defaults.refusedKey = EpisodeTrialStorage.key(for: targetA, slot: .credentials)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await manager.current.verifyAccount(.startup)
    XCTAssertEqual(manager.session.account, targetA)
    XCTAssertEqual(
      manager.session.ownership.trialMigration,
      AccountOwnership.TrialMigration(source: unsupportedTarget.trialKey, destination: targetA.trialKey))
    XCTAssertNil(manager.session.ownership.migrationSource, "确认目标为 ownerA 后第二来源必须立即绑定，不得留在未绑定状态")
    XCTAssertFalse(manager.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNotNil(defaults.data(forKey: EpisodeTrialStorage.key(for: unsupportedTarget, slot: .credentials)))

    // 3b. 磁盘恢复后冷启动仍核实为 ownerA：先完成 legacy.outgoing 迁入第一季，再合并 unsupported 第二季，两季均保留且分区打开。
    defaults.refusedKey = nil
    let restarted = launch()
    await restarted.current.refreshCurrentUserForStartup()
    XCTAssertEqual(restarted.session.account, targetA)
    XCTAssertNil(restarted.session.pendingTrialMigration)
    XCTAssertNil(restarted.session.ownership.migrationSource)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
    XCTAssertFalse(restarted.accountData.hasTrialData(for: unsupportedTarget))
    XCTAssertTrue(restarted.current.sessionScope.episodeTrial.isPartitionOpen)
    let mergedIDs = Set(restarted.current.sessionScope.episodeTrial.credentials.compactMap(\.subscriptionID))
    XCTAssertEqual(mergedIDs, [77, 88], "冷启动仍核实为 ownerA 时应先清历史迁入日志再合并新来源，保留两季凭据")
  }

  func testMultipleMigrationSourcesInterruptedRecoveryPreventsOtherOwnerFromClaimingSecondSource() async throws {
    let (manager, legacy, targetA, unsupportedTarget) = try await seedLegacyJournalAndUnsupportedSeason2()

    defaults.refusedKey = EpisodeTrialStorage.key(for: targetA, slot: .credentials)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await manager.current.verifyAccount(.startup)
    XCTAssertEqual(
      manager.session.ownership.trialMigration,
      AccountOwnership.TrialMigration(source: unsupportedTarget.trialKey, destination: targetA.trialKey))
    XCTAssertNil(manager.session.ownership.migrationSource)

    // 磁盘恢复后冷启动核实为 ownerB：已绑定给 targetA 的第二来源必须放弃绑定，严禁被 ownerB 认领。
    defaults.refusedKey = nil
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerB)"}}"#)
    let restarted = launch()
    await restarted.current.refreshCurrentUserForStartup()
    XCTAssertEqual(restarted.session.account?.owner, .verified(ownerB))
    XCTAssertNil(restarted.session.pendingTrialMigration)
    XCTAssertNil(restarted.session.ownership.migrationSource)
    XCTAssertTrue(restarted.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertTrue(restarted.current.sessionScope.episodeTrial.credentials.isEmpty, "冷启动切换为 ownerB 时不得认领 ownerA 的第二季试看")
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNotNil(defaults.data(forKey: EpisodeTrialStorage.key(for: unsupportedTarget, slot: .credentials)))
  }

  func testMultipleMigrationSourcesInterruptedRecoveryPreservesSecondSourceAcrossRenewal() async throws {
    let (manager, legacy, targetA, unsupportedTarget) = try await seedLegacyJournalAndUnsupportedSeason2()

    defaults.refusedKey = EpisodeTrialStorage.key(for: targetA, slot: .credentials)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await manager.current.verifyAccount(.startup)
    XCTAssertEqual(
      manager.session.ownership.trialMigration,
      AccountOwnership.TrialMigration(source: unsupportedTarget.trialKey, destination: targetA.trialKey))
    XCTAssertNil(manager.session.ownership.migrationSource)

    // ownerA 自动续期时归属接口暂时超时，但已绑定的 trialMigration 随续期保留。
    await stub.respond("/widget/context", status: -1)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"renewed-ownerA-token","token_type":"bearer","user_id":1,"user_name":"admin","super_user":true}"#
    )
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertEqual(
      manager.session.ownership.trialMigration,
      AccountOwnership.TrialMigration(source: unsupportedTarget.trialKey, destination: targetA.trialKey))

    // 磁盘与归属接口恢复后再次核实 ownerA：两季凭据均应完整恢复。
    defaults.refusedKey = nil
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await manager.current.verifyAccount(.startup)
    XCTAssertEqual(manager.session.account, targetA)
    XCTAssertNil(manager.session.pendingTrialMigration)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertFalse(manager.accountData.hasTrialData(for: unsupportedTarget))
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.isPartitionOpen)
    let mergedIDs = Set(manager.current.sessionScope.episodeTrial.credentials.compactMap(\.subscriptionID))
    XCTAssertEqual(mergedIDs, [77, 88], "ownerA 自动续期后恢复核实不得丢失第二季试看凭据")
  }

  func testRemovingFallbackAccountKeepsUnfinishedJournalOfVerifiedOwner() async throws {
    let (manager, legacy, targetA, unsupportedTarget) = try await seedLegacyJournalAndUnsupportedSeason2()
    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    XCTAssertEqual(row.cleanupPartitions.map(\.owner), [.unsupported])

    XCTAssertTrue(manager.removeAccount(row))
    manager.accountData.retryTrialDeletions()
    XCTAssertFalse(manager.accountData.hasTrialData(for: unsupportedTarget))
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"), "移除未核实的登录不能删掉 ownerA 的迁入日志")

    await configureAdmin(owner: ownerA)
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    XCTAssertEqual(manager.session.account, targetA)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.isPartitionOpen)
    XCTAssertEqual(manager.current.sessionScope.episodeTrial.credentials.compactMap(\.subscriptionID), [77])
  }

  func testOutgoingTrialJournalBlocksOpeningTrialPartition() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    let account = try XCTUnwrap(api.session.account)

    defaults.set(Data("{}".utf8), forKey: account.trialKey + ".outgoing")
    XCTAssertNil(api.accountData.openTrialPartition(), "存在 .outgoing 迁移日志时不得打开试看分区")
    XCTAssertFalse(api.accountData.canRecordTrialIntent(for: account))
    XCTAssertFalse(api.accountData.canMaintainTrial(for: account))
  }

  // MARK: - 未登录合法实例（isValid && token == nil）

  func testLoggedOutValidSessionReturnsDefaultsAndRejectsWrites() {
    let manager = launch()
    let api = manager.current
    XCTAssertTrue(api.isValid)
    XCTAssertNil(api.token)
    XCTAssertFalse(api.accountData.hasPreferenceAccount)
    XCTAssertEqual(api.accountData.intSet(for: .defaultSearchSites), [])
    XCTAssertFalse(api.accountData.setIntSet([1], for: .defaultSearchSites, policy: .userIntent))
    XCTAssertNil(api.accountData.openTrialPartition())
  }

  // MARK: - 实例失效后（!isValid）

  func testInvalidatedInstanceRejectsAllReadsAndWritesAcrossPreferencesFilterCleanupAndTrial() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let oldAPI = manager.current
    let oldProfile = try XCTUnwrap(oldAPI.profileKey)
    let oldAccount = try XCTUnwrap(oldAPI.session.account)

    let oldHome = HomeViewModel(apiService: oldAPI)
    let oldSystem = SystemViewModel(apiService: oldAPI)
    let oldTrackStore = TrackMemoryStore(accountData: oldAPI.accountData)
    let oldVersionStore = PlaybackVersionStore(accountData: oldAPI.accountData)
    let oldTrial = oldAPI.sessionScope.episodeTrial
    let oldRuleVM = EpisodeTrialRuleViewModel(service: oldTrial, apiService: oldAPI)

    oldHome.selectedLatestMediaServer = "emby-a"
    oldSystem.defaultSearchSites = [2]
    oldSystem.selectedHardFilterRuleId = "rule-a"
    oldSystem.setTrackSetting(\.audio, to: .japanese)
    let workKey = TrackMemoryStore.Key.tmdb(TMDBRef(type: "movie", id: 42))
    let audio = PlayerTrack(id: 1, language: "jpn", codec: "aac", channels: 2)
    oldTrackStore.remember(.audio(audio), for: workKey, tracks: [audio])
    let file = ServerFileRef(server: "emby", itemID: "m-1")
    oldVersionStore.remember("ver-a", for: file)
    oldRuleVM.draft.include = "rule-a"
    XCTAssertTrue(oldRuleVM.save())

    let sitesKey = AccountPreferenceID.defaultSearchSites.storageKey(profileKey: oldProfile)
    let homeKey = AccountPreferenceID.homeLatestMediaServer.storageKey(profileKey: oldProfile)
    let hardKey = AccountPreferenceID.hardFilterRuleID.storageKey(profileKey: oldProfile)
    let trackSettingsKey = AccountPreferenceID.trackSettings.storageKey(profileKey: oldProfile)
    let trackURL = manager.accountData.playbackMemory.file(.trackMemory, profile: oldProfile)
    let versionURL = manager.accountData.playbackMemory.file(.playbackVersionMemory, profile: oldProfile)
    let trialRuleKey = EpisodeTrialStorage.key(for: oldAccount, slot: .rule)

    let savedTrackSettings = defaults.data(forKey: trackSettingsKey)
    let savedTrackMemory = try Data(contentsOf: trackURL)
    let savedVersionMemory = try Data(contentsOf: versionURL)
    let savedTrialRule = defaults.data(forKey: trialRuleKey)

    var changeCountAfterInvalidation = 0
    let sub = oldAPI.accountData.preferenceChanges.sink { _ in changeCountAfterInvalidation += 1 }
    defer { sub.cancel() }

    manager.logout()
    XCTAssertFalse(oldAPI.isValid)

    XCTAssertFalse(oldAPI.accountData.hasPreferenceAccount)
    XCTAssertEqual(oldSystem.defaultSearchSites, [])
    XCTAssertNil(oldSystem.selectedHardFilterRuleId)
    XCTAssertEqual(oldTrackStore.settings, TrackSettings())
    XCTAssertEqual(oldTrackStore.memory(for: workKey), TrackMemory())
    XCTAssertEqual(oldVersionStore.preference(for: file), .automatic)
    XCTAssertNil(oldAPI.accountData.openTrialPartition())

    oldHome.selectedLatestMediaServer = "emby-b"
    oldSystem.defaultSearchSites = [99]
    oldSystem.selectedHardFilterRuleId = "rule-b"
    oldSystem.setTrackSetting(\.audio, to: .english)
    oldTrackStore.remember(.audio(PlayerTrack(id: 2, language: "eng", codec: "aac", channels: 2)), for: workKey)
    oldTrackStore.clear()
    oldVersionStore.remember("ver-b", for: file)
    XCTAssertFalse(oldVersionStore.forget("ver-a", for: file))
    oldVersionStore.clear()
    XCTAssertFalse(oldAPI.accountData.setString(nil, for: .hardFilterRuleID, policy: .reconcileActiveFilter))
    oldRuleVM.draft.include = "rule-b"
    XCTAssertFalse(oldRuleVM.save())
    XCTAssertThrowsError(
      try oldAPI.accountData.writeTrialData(Data("x".utf8), to: .rule, for: oldAccount, policy: .userIntent)
    )
    XCTAssertThrowsError(
      try oldAPI.accountData.writeTrialData(Data("x".utf8), to: .credentials, for: oldAccount, policy: .sentReceipt)
    )

    XCTAssertEqual(changeCountAfterInvalidation, 0, "失效实例不得再发布偏好变更")
    XCTAssertEqual(defaults.string(forKey: homeKey), "emby-a")
    XCTAssertEqual(defaults.array(forKey: sitesKey) as? [Int], [2])
    XCTAssertEqual(defaults.string(forKey: hardKey), "rule-a")
    XCTAssertEqual(defaults.data(forKey: trackSettingsKey), savedTrackSettings)
    XCTAssertEqual(try Data(contentsOf: trackURL), savedTrackMemory)
    XCTAssertEqual(try Data(contentsOf: versionURL), savedVersionMemory)
    XCTAssertEqual(defaults.data(forKey: trialRuleKey), savedTrialRule)
  }

  // MARK: - 移除账号（试看 + 主屏）与变更流

  func testRemovingAccountClearsTrialAndTopShelfWhileLeavingOtherOwnerIntact() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "AccountDataStoreShelf-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    let shelfStore = TopShelfSharedStore(containerURL: dir)

    await configureAdmin(owner: ownerA)
    let manager = launch(shelfStore: shelfStore)
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let targetA = try XCTUnwrap(manager.session.account)
    let targetB = AccountIdentity(profileKey: targetA.profileKey, owner: .verified(ownerB))

    let credential = sampleCredential(subscriptionID: 88)
    defaults.set(try JSONEncoder().encode([credential]), forKey: EpisodeTrialStorage.key(for: targetA, slot: .credentials))
    defaults.set(true, forKey: EpisodeTrialStorage.key(for: targetB, slot: .filterGroupSeen))
    let selection = TopShelfSelection(shelfID: "tmdb_trending", title: "流行趋势")
    let refreshConfig = TopShelfRefreshConfiguration(
      sessionID: manager.session.imageNamespace,
      accountKey: targetA.shelfKey,
      baseURL: server,
      useImageCache: false,
      bangumiProxyEnabled: false,
      bangumiImageDomain: nil
    )
    let snapshotA = TopShelfSnapshot(
      sessionID: manager.session.imageNamespace,
      selection: selection,
      generatedAt: Date(),
      items: [],
      refreshConfiguration: refreshConfig
    )
    try shelfStore.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: manager.session.imageNamespace,
        selection: selection,
        snapshot: snapshotA,
        refreshConfiguration: refreshConfig
      ))
    XCTAssertNotNil(try shelfStore.loadState()?.snapshot)

    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    XCTAssertTrue(manager.removeAccount(row))
    manager.accountData.retryTrialDeletions()

    XCTAssertFalse(manager.accountData.hasTrialData(for: targetA))
    XCTAssertTrue(manager.accountData.hasTrialData(for: targetB), "移除账号 A 不得影响同编号账号 B 的试看数据")
    XCTAssertNil(try shelfStore.loadState()?.snapshot, "移除账号 A 应同步清除其主屏货架快照")
  }

  func testRecognitionHistoryWaitsForPreferenceAccountAndLoadsBeforeForgetting() async throws {
    let manager = launch()
    let reader = LibraryRecognitionHistory()
    XCTAssertFalse(manager.current.accountData.hasPreferenceAccount)
    XCTAssertNil(reader.match("existing", account: manager.current.accountData))
    await configureAdmin(owner: ownerA)
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let account = manager.current.accountData
    manager.current.sessionScope.libraryRecognition.record(123, key: "existing", account: account)
    reader.record(456, key: "new", account: account)
    XCTAssertEqual(reader.match("existing", account: account), 123)
    LibraryRecognitionHistory().forgetMatch("existing", account: account)
    let reloaded = LibraryRecognitionHistory()
    XCTAssertNil(reloaded.match("existing", account: account))
    XCTAssertEqual(reloaded.match("new", account: account), 456)
  }

  func testClearPlaybackMemoryReportsMoviePreferenceRemovalFailure() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    let settings = SystemViewModel(apiService: api)
    settings.reloadPlaybackSettings()
    let memory = MovieFileMemory(data: api.accountData)
    let movie = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "222"])
    let file = MovieFilePreference(file: .init(server: "mp", itemID: "m1"), owner: .init(key: "owner", instance: nil))
    XCTAssertTrue(memory.setPreferred(file, for: movie))
    memory.recordPlayback(file, for: movie)
    XCTAssertEqual(memory.lastPlayed(for: movie), file)
    let profile = try XCTUnwrap(api.profileKey)
    let historyURL = manager.accountData.playbackMemory.file(.lastPlayedMovieFiles, profile: profile)
    XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))
    XCTAssertNil(defaults.data(forKey: AccountPreferenceID.lastPlayedMovieFiles.storageKey(profileKey: profile)))
    let snapshot = api.sessionSnapshot()
    defaults.refusedRemoval = "saved." + AccountPreferenceID.movieFileMemory.storageKey(profileKey: profile)
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertEqual(settings.playbackMemoryStatusLine, "清除首选文件记忆未完成，请重试")
    XCTAssertEqual(memory.preferredFile(for: movie), file)
    XCTAssertNil(memory.lastPlayed(for: movie), "首选删除失败也要清除上次播放的文件")
    XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))
    defaults.refusedRemoval = nil
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertNil(memory.preferredFile(for: movie))
  }

  func testClearPlaybackMemoryRefreshesHistoryWhenEpisodePreferenceRemovalFails() async throws {
    try await checkPartialSeriesMemoryClear(failing: .episodeFileMemory)
  }

  func testClearPlaybackMemoryRefreshesEpisodePreferenceWhenHistoryRemovalFails() async throws {
    try await checkPartialSeriesMemoryClear(failing: .lastPlayedSeriesServers)
  }

  private func checkPartialSeriesMemoryClear(failing: AccountPreferenceID) async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    let settings = SystemViewModel(apiService: api)
    settings.reloadPlaybackSettings()
    let memory = EpisodeFileMemory(data: api.accountData)
    let item = ServerMediaItem(id: "e1", kind: .episode, seasonNumber: 1, episodeNumber: 1, seriesID: "s1")
    let candidate = EpisodeFileCandidate(
      id: ServerFileRef(server: "mp", itemID: item.id), destination: .init(), series: 100, episode: 101,
      item: item, coverage: [], match: nil, remembered: false)
    let owner = FileMemoryOwner(key: "owner", instance: nil)
    XCTAssertTrue(memory.remember(try XCTUnwrap(EpisodeFileMemory.Record(candidate, owner: owner, fresh: item))))
    memory.recordPlayback(series: 200, server: "mp", owner: owner)
    XCTAssertEqual(memory.lastServer(for: 200)?.server, "mp")
    var key = failing.storageKey(profileKey: try XCTUnwrap(api.profileKey))
    let historyFails = failing == .lastPlayedSeriesServers
    if historyFails {
      // 文件存储先清除同名旧值，旧值删不掉时应保留文件并报告失败。
      defaults.set(try XCTUnwrap(try api.accountData.readData(for: failing)), forKey: key)
    } else {
      key = "saved." + key
    }
    defaults.refusedRemoval = key
    var changed: [Int] = []
    let observer = api.sessionScope.playbackCoordinator.continuationInvalidations.sink { changed.append($0.series) }
    defer { observer.cancel(); defaults.refusedRemoval = nil }
    let snapshot = api.sessionSnapshot()
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertEqual(settings.playbackMemoryStatusLine, "清除首选文件记忆未完成，请重试")
    XCTAssertEqual(memory.records(for: 100).isEmpty, historyFails)
    XCTAssertEqual(memory.lastServer(for: 200) != nil, historyFails)
    XCTAssertEqual(changed, [historyFails ? 100 : 200])

    changed.removeAll()
    defaults.refusedRemoval = nil
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertEqual(changed, [historyFails ? 200 : 100])
    XCTAssertTrue(memory.records(for: 100).isEmpty)
    XCTAssertNil(memory.lastServer(for: 200))
  }

  func testClearPlaybackMemoryRemovesEpisodePreferencesButKeepsTransferHistory() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    let account = api.accountData
    let settings = SystemViewModel(apiService: api)
    settings.reloadPlaybackSettings()
    let memory = EpisodeFileMemory(data: account)
    let file = try XCTUnwrap(account.transferRecords(for: "100|show"))
    let record = EpisodeTransferRecord(id: 1, mediaID: "100", seasons: "S01", episodes: "E01", path: "/tv/Show/1.mkv")
    let query = TransferRecordQuery(records: [record], seenIDs: [1], total: 1)
    file.store(.init(checkedAt: Date(), batch: .init(queries: ["show*": query], order: ["show*"])))
    let item = ServerMediaItem(id: "e1", kind: .episode, seasonNumber: 1, episodeNumber: 1, seriesID: "s1")
    let candidate = EpisodeFileCandidate(
      id: ServerFileRef(server: "mp", itemID: "e1"), destination: .init(), series: 100, episode: 101,
      item: item, coverage: [], match: nil, remembered: false)
    let choice = try XCTUnwrap(EpisodeFileMemory.Record(candidate, owner: .init(key: "owner", instance: nil), fresh: item))
    XCTAssertTrue(memory.remember(choice))
    XCTAssertEqual(memory.records(for: 100), [choice])
    let movies = MovieFileMemory(data: account)
    let movie = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "222"])
    let preferred = MovieFilePreference(file: .init(server: "mp", itemID: "m1"), owner: .init(key: "owner", instance: nil))
    XCTAssertTrue(movies.setPreferred(preferred, for: movie))
    var changed: [Int] = []
    let observer = api.sessionScope.playbackCoordinator.continuationInvalidations.sink { changed.append($0.series) }
    defer { observer.cancel() }

    let snapshot = api.sessionSnapshot()
    defaults.refusedRemoval = "saved."
      + AccountPreferenceID.episodeFileMemory.storageKey(profileKey: try XCTUnwrap(api.profileKey))
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertEqual(settings.playbackMemoryStatusLine, "清除首选文件记忆未完成，请重试")
    XCTAssertEqual(memory.records(for: 100), [choice])
    XCTAssertTrue(changed.isEmpty)

    let profile = try XCTUnwrap(api.profileKey)
    memory.recordPlayback(series: 100, server: "mp", owner: choice.memoryOwner)
    XCTAssertEqual(memory.lastServer(for: 100)?.server, "mp")
    let url = manager.accountData.playbackMemory.file(.lastPlayedSeriesServers, profile: profile)
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    XCTAssertNil(defaults.data(forKey: AccountPreferenceID.lastPlayedSeriesServers.storageKey(profileKey: profile)))
    defaults.refusedRemoval = nil
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertNil(try account.readData(for: .episodeFileMemory))
    XCTAssertNil(memory.lastServer(for: 100))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertTrue(memory.records(for: 100).isEmpty)
    XCTAssertNil(movies.preferredFile(for: movie))
    XCTAssertEqual(changed, [100])
    let cached = await file.read(series: 100, now: Date())
    XCTAssertEqual(cached?.batch.queries["show*"], query)
  }

  func testTransferFilesRequireVerifiedAccessAndFollowAccountRemoval() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    let scope = manager.current.accountData
    let file = try XCTUnwrap(scope.transferRecords(for: "100|show"))
    XCTAssertNotEqual(file.url, scope.transferRecords(for: "101|show")?.url)
    let record = EpisodeTransferRecord(id: 1, mediaID: "100", seasons: "S01", episodes: "E01", path: "/tv/Show/1.mkv")
    let query = TransferRecordQuery(records: [record], seenIDs: [1], total: 1)
    let batch = TransferRecordQuery.Batch(queries: ["show*": query], order: ["show*"])
    file.store(.init(checkedAt: Date(), batch: batch))
    let read = await file.read(series: 100, now: Date())
    XCTAssertEqual(read?.batch.queries["show*"], query)
    file.store(.init(checkedAt: Date(), batch: batch))
    XCTAssertTrue(manager.removeAccount(row))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    XCTAssertNil(scope.transferRecords(for: "100|show"))
  }

  func testEpisodeFileMemoryUsesAccountPreferencePolicyAndIsRemovedWithTheOwner() async throws {
    let manager = try await makePendingVerifiedSession()
    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    let scope = manager.current.accountData
    XCTAssertNil(scope.transferRecords(for: "100|show"), "换票待核实时不使用历史文件")
    let key = AccountPreferenceID.episodeFileMemory.storageKey(profileKey: row.profileKey)
    let file = manager.accountData.playbackMemory.file(.episodeFileMemory, profile: row.profileKey)
    XCTAssertTrue(scope.save(["chosen"], for: .episodeFileMemory, policy: .userIntent))
    let stored = try Data(contentsOf: file)
    XCTAssertNil(defaults.object(forKey: key))
    XCTAssertFalse(scope.save(["other"], for: .episodeFileMemory, policy: .maintenance))
    XCTAssertEqual(try Data(contentsOf: file), stored)
    XCTAssertTrue(manager.removeAccount(row))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertNil(defaults.object(forKey: "saved." + key))
    XCTAssertFalse(scope.save(["stale"], for: .episodeFileMemory, policy: .userIntent))
    XCTAssertNil(scope.data(for: .episodeFileMemory))
  }

  func testLibraryRecognitionSettingsAndHistoryAreRemovedWithTheirAccount() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    let account = manager.current.accountData
    account.setBool(false, for: .autoRecognizeLibraryItems)
    let history = manager.current.sessionScope.libraryRecognition
    history.record(123, key: "test", account: account)
    let file = manager.accountData.playbackMemory.file(.libraryRecognitionHistory, profile: row.profileKey)
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    let historyKey = AccountPreferenceID.libraryRecognitionHistory.storageKey(profileKey: row.profileKey)
    XCTAssertNil(defaults.object(forKey: "saved." + historyKey))
    try FileManager.default.removeItem(at: file)
    history.record(456, key: "second", account: account)
    XCTAssertNil(defaults.object(forKey: "missing." + historyKey))
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    let key = AccountPreferenceID.autoRecognizeLibraryItems.storageKey(profileKey: row.profileKey)
    XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
    XCTAssertTrue(manager.removeAccount(row))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertNil(defaults.object(forKey: key))
  }

  func testPreferenceChangesPublishOnlyMatchingKeysAndTriggerSystemViewModelRefresh() async throws {
    await configureAdmin(owner: ownerA)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    let system = SystemViewModel(apiService: api)
    let home = HomeViewModel(apiService: api)

    var siteEvents: [AccountPreferenceID] = []
    var systemChanges = 0
    var cancellables = Set<AnyCancellable>()
    api.accountData.changes(for: [.defaultSearchSites]).sink { siteEvents.append(contentsOf: $0) }.store(in: &cancellables)
    system.objectWillChange.sink { systemChanges += 1 }.store(in: &cancellables)

    home.selectedLatestMediaServer = "emby"
    XCTAssertTrue(siteEvents.isEmpty, "修改首页服务器不得触发搜索站点订阅者")
    XCTAssertEqual(systemChanges, 0, "修改无关偏好不得触发设置页刷新")

    system.defaultSearchSites = [1, 2]
    XCTAssertEqual(siteEvents, [.defaultSearchSites])
    XCTAssertEqual(systemChanges, 1)
  }
}
