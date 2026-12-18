import Combine
import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
final class AccountDataStoreTests: XCTestCase {
  private let stub = SessionRefreshURLProtocol.stub
  private let keychain = TestKeychain()
  private let server = "https://session-refresh-tests.local"
  private let ownerA = String(repeating: "a", count: 32)
  private let ownerB = String(repeating: "b", count: 32)
  private lazy var defaults: UserDefaults = {
    let suite = "AccountDataStoreTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return UserDefaults(suiteName: suite)!
  }()

  private func launch() -> SessionManager {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    return SessionManager(
      store: SessionStore(defaults: defaults, keychain: keychain),
      sessionConfiguration: configuration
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
    // 即使绕开 SearchSiteScope.limited 直接走维护写入，仓库也必须拒绝。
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
    let trackMemoryKey = AccountPreferenceID.trackMemory.storageKey(profileKey: profile)
    let rawBeforeMergeRead = try XCTUnwrap(defaults.data(forKey: trackMemoryKey))

    let mergedWhilePending = trackStore.memory(for: workKey, serverKey: nativeKey)
    XCTAssertEqual(mergedWhilePending.audio, TrackFeatures(audio), "待核对期间读选轨记忆应照常返回合并结果")
    XCTAssertEqual(defaults.data(forKey: trackMemoryKey), rawBeforeMergeRead, "待核对期间读时合并不得写回磁盘")

    // 3. 选版记忆：待核对期间手动记住允许写入，自动 forget 不删除磁盘记录。
    let versionStore = PlaybackVersionStore(accountData: api.accountData)
    let file = ServerFileRef(server: "emby", itemID: "item-1")
    versionStore.remember("source-a", for: file)
    XCTAssertEqual(versionStore.preference(for: file), .remembered("source-a"))
    versionStore.forget("source-a", for: file)
    XCTAssertEqual(versionStore.preference(for: file), .remembered("source-a"), "待核对期间自动 forget 不得删除已记版本")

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
    // 待核对期间试看维护写入（例如过滤组见过标记）不会写盘。
    trial.noteFilterGroupPresent()
    XCTAssertFalse(defaults.bool(forKey: EpisodeTrialStorage.key(for: account, slot: .filterGroupSeen)))
    let ruleRequests = await stub.requestPaths().filter { $0.contains("UserFilterRuleGroups") }
    XCTAssertTrue(ruleRequests.isEmpty, "待核对期间保存规则不得触发后台修改服务器规则组")

    // 核实归属后，选轨读时合并与坏选版 forget 恢复落盘。
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(ownerA)"}}"#)
    await api.verifyAccount()
    XCTAssertTrue(api.session.canMaintainAccount)

    _ = trackStore.memory(for: workKey, serverKey: nativeKey)
    XCTAssertNotEqual(defaults.data(forKey: trackMemoryKey), rawBeforeMergeRead, "核实后读时合并应写回磁盘")
    versionStore.forget("source-a", for: file)
    XCTAssertEqual(versionStore.preference(for: file), .automatic, "核实后自动 forget 应生效")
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

    // 首次未核实：不迁移旧键，偏好经 profileKey 可读可写。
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

    // 首次未核实：试看分区未打开，保存试看规则必须拒绝。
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

    // 再次写入旧键也不会覆盖已迁移的新值（只迁移一次）。
    defaults.set("更早的旧值", forKey: legacyHomeKey)
    defaults.set([99], forKey: legacySitesKey)
    XCTAssertEqual(HomeViewModel(apiService: api).selectedLatestMediaServer, "旧首页服务器")
    XCTAssertEqual(system.defaultSearchSites, [7, 8])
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

    // 先写入一组合法基线。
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
    let trackMemoryKey = AccountPreferenceID.trackMemory.storageKey(profileKey: oldProfile)
    let versionKey = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: oldProfile)
    let trialRuleKey = EpisodeTrialStorage.key(for: oldAccount, slot: .rule)

    let savedTrackSettings = defaults.data(forKey: trackSettingsKey)
    let savedTrackMemory = defaults.data(forKey: trackMemoryKey)
    let savedVersionMemory = defaults.data(forKey: versionKey)
    let savedTrialRule = defaults.data(forKey: trialRuleKey)

    // 退出登录使旧实例失效。
    var changeCountAfterInvalidation = 0
    let sub = oldAPI.accountData.preferenceChanges.sink { _ in changeCountAfterInvalidation += 1 }
    defer { sub.cancel() }

    manager.logout()
    XCTAssertFalse(oldAPI.isValid)

    // 实例失效后：读取一律返回空/默认。
    XCTAssertFalse(oldAPI.accountData.hasPreferenceAccount)
    XCTAssertEqual(oldSystem.defaultSearchSites, [])
    XCTAssertNil(oldSystem.selectedHardFilterRuleId)
    XCTAssertEqual(oldTrackStore.settings, TrackSettings())
    XCTAssertEqual(oldTrackStore.memory(for: workKey), TrackMemory())
    XCTAssertEqual(oldVersionStore.preference(for: file), .automatic)
    XCTAssertNil(oldAPI.accountData.openTrialPartition())

    // 实例失效后：所有写入（含用户意图、维护写入、缺失过滤规则例外与试看规则）一律拒绝，磁盘原值保持不变。
    oldHome.selectedLatestMediaServer = "emby-b"
    oldSystem.defaultSearchSites = [99]
    oldSystem.selectedHardFilterRuleId = "rule-b"
    oldSystem.setTrackSetting(\.audio, to: .english)
    oldTrackStore.remember(.audio(PlayerTrack(id: 2, language: "eng", codec: "aac", channels: 2)), for: workKey)
    oldTrackStore.clear()
    oldVersionStore.remember("ver-b", for: file)
    oldVersionStore.clear()
    XCTAssertFalse(oldAPI.accountData.setString(nil, for: .hardFilterRuleID, policy: .reconcileActiveFilter))
    oldRuleVM.draft.include = "rule-b"
    XCTAssertFalse(oldRuleVM.save())
    XCTAssertThrowsError(
      try oldAPI.accountData.writeTrialData(Data("x".utf8), to: .rule, for: oldAccount, policy: .userIntent)
    )

    XCTAssertEqual(changeCountAfterInvalidation, 0, "失效实例不得再发布偏好变更")
    XCTAssertEqual(defaults.string(forKey: homeKey), "emby-a")
    XCTAssertEqual(defaults.array(forKey: sitesKey) as? [Int], [2])
    XCTAssertEqual(defaults.string(forKey: hardKey), "rule-a")
    XCTAssertEqual(defaults.data(forKey: trackSettingsKey), savedTrackSettings)
    XCTAssertEqual(defaults.data(forKey: trackMemoryKey), savedTrackMemory)
    XCTAssertEqual(defaults.data(forKey: versionKey), savedVersionMemory)
    XCTAssertEqual(defaults.data(forKey: trialRuleKey), savedTrialRule)
  }

  // MARK: - 按偏好键发布变更 & 迁移日志保护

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
    api.accountData.changes(for: [.defaultSearchSites]).sink { siteEvents.append($0) }.store(in: &cancellables)
    system.objectWillChange.sink { systemChanges += 1 }.store(in: &cancellables)

    home.selectedLatestMediaServer = "emby"
    XCTAssertTrue(siteEvents.isEmpty, "修改首页服务器不得触发搜索站点订阅者")
    XCTAssertEqual(systemChanges, 0, "修改无关偏好不得触发设置页刷新")

    system.defaultSearchSites = [1, 2]
    XCTAssertEqual(siteEvents, [.defaultSearchSites])
    XCTAssertEqual(systemChanges, 1)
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
}
