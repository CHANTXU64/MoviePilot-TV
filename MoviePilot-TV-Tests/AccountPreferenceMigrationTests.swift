import Combine
import XCTest

@testable import MoviePilot_TV

private final class PreferenceMigrationDefaults: UserDefaults {
  var blocked: String?
  override func set(_ value: Any?, forKey key: String) {
    if key != blocked { super.set(value, forKey: key) }
  }
}

@MainActor
final class AccountPreferenceMigrationTests: XCTestCase {
  private let server = "https://preference-tests.local/mp"
  private let ownerA = String(repeating: "a", count: 32)
  private let ownerB = String(repeating: "b", count: 32)
  private let keychain = TestKeychain()
  private lazy var defaults: PreferenceMigrationDefaults = {
    let name = "AccountPreferenceMigrationTests.\(UUID())"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
    return PreferenceMigrationDefaults(suiteName: name)!
  }()

  private func launch() -> SessionManager {
    keychain.canWrite = true
    return SessionManager(store: SessionStore(defaults: defaults, keychain: keychain), retainsAccounts: true)
  }

  private func user(_ id: Int) -> Token {
    Token(access_token: "token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: id, user_name: "user\(id)", avatar: nil)
  }

  private func login(_ manager: SessionManager, id: Int, owner: String? = nil) {
    manager.replaceSession(
      baseURL: server, token: "token", currentUser: user(id), username: "user\(id)", password: nil,
      persist: true, verifiedPermissions: true,
      check: AccountCheck(owner: owner.map(OwnerEvidence.owner) ?? .unavailable,
        settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
  }

  private func seedGlobals() throws {
    let encoder = JSONEncoder()
    defaults.set(try encoder.encode(["recommend/tmdb_trending": false]), forKey: "MP_RECOMMEND")
    defaults.set(try encoder.encode(["recommend/tmdb_movies"]), forKey: "MP_RECOMMEND_ORDER")
    defaults.set(try encoder.encode(["douban": false]), forKey: "MP_EXPLORE_VISIBILITY")
    defaults.set(try encoder.encode(["bangumi"]), forKey: "MP_EXPLORE_ORDER")
    var config = ExploreConfiguration()
    config.selectedType = .tvs
    defaults.set(try encoder.encode(config), forKey: "MP_EXPLORE_DEFAULT")
    defaults.set(try encoder.encode(TopShelfSelection(exploration: config)), forKey: "MP_TOP_SHELF_SELECTION")
    defaults.set(true, forKey: "MP_TOP_SHELF_DISABLED")
    defaults.set(try encoder.encode(config), forKey: "MP_TOP_SHELF_EXPLORATION")
    defaults.set(false, forKey: "autoSearchNewSubscriptions")
    defaults.set(false, forKey: "defaultOpenTMDBDetail")
    defaults.set(false, forKey: "detailDoubanComments")
    defaults.set(false, forKey: "detailDoubanRecommendations")
    defaults.set(false, forKey: "preloadTMDBDetails")
  }

  func testSimplifiedSeasonPreferenceFollowsTheAccountAfterRelaunch() {
    let manager = launch()
    login(manager, id: 1, owner: ownerA)
    let first = SystemViewModel(apiService: manager.current)
    XCTAssertTrue(first.simplifySingleSeason)
    first.simplifySingleSeason = false
    login(manager, id: 2, owner: ownerB)
    XCTAssertTrue(SystemViewModel(apiService: manager.current).simplifySingleSeason)
    login(manager, id: 1, owner: ownerA)
    let restored = launch()
    XCTAssertFalse(SystemViewModel(apiService: restored.current).simplifySingleSeason)
  }

  func testTokenOnlyWaitsForIDThenAdoptsAllGlobalsWithoutOwner() throws {
    try seedGlobals()
    let record = StoredSessionRecord(formatVersion: 1, revision: 2, baseURL: server, token: "token",
      currentUser: nil, username: "user1", password: "pw", imageNamespace: "shelf")
    keychain.canWrite = true
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
    let manager = launch()
    XCTAssertFalse(manager.current.accountData.hasPreferenceAccount)
    XCTAssertNil(defaults.object(forKey: AccountDataStore.migrationKey))
    XCTAssertNotNil(defaults.data(forKey: "MP_RECOMMEND"))
    let root = ContentViewModel(manager: manager)
    let shelf = TopShelfManager(manager: manager, store: nil)
    shelf.setSynchronizationDeferred(true)
    shelf.start(refreshImmediately: false)
    var batches: [Set<AccountPreferenceID>] = []
    let observation = manager.accountData.preferenceUpdates.sink { _, ids in batches.append(ids) }
    defer { observation.cancel() }
    try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: user(1))
    XCTAssertNil(manager.session.account)
    XCTAssertTrue(manager.current.accountData.hasPreferenceAccount)
    XCTAssertEqual(batches.map(\.count), [11])
    let profile = try XCTUnwrap(manager.session.profileKey)
    for (id, oldKey) in AccountPreferenceID.globalKeys {
      XCTAssertNil(defaults.object(forKey: oldKey))
      XCTAssertNotNil(defaults.object(forKey: id.storageKey(profileKey: profile)))
    }
    XCTAssertEqual(defaults.object(forKey: "preloadTMDBDetails") as? Bool, false)
    XCTAssertEqual(defaults.object(forKey: "defaultOpenTMDBDetail") as? Bool, false, "所有账号共用的设置留在原处")
    let system = SystemViewModel(apiService: manager.current)
    XCTAssertFalse(system.doubanCommentsInDetail)
    XCTAssertFalse(system.doubanRecommendationsInDetail)
    XCTAssertFalse(system.autoSearchNewSubscriptions)
    system.focusEmphasisEnabled = false
    XCTAssertFalse(root.focusEmphasisEnabled)
    XCTAssertNil(shelf.selection)
    XCTAssertEqual(shelf.savedExploration?.selectedType, .tvs)
    let recommend = RecommendViewModel(selectShelf: false, apiService: manager.current)
    XCTAssertEqual(recommend.enableConfig["recommend/tmdb_trending"], false)
    XCTAssertEqual(recommend.orderedShelves.first?.id, "recommend/tmdb_movies")
    let explore = ExploreViewModel.makeBrowseViewModel(apiService: manager.current)
    XCTAssertEqual(explore.selectedType, .tvs)
    XCTAssertFalse(explore.availableSources.contains { $0.id == "douban" })
    XCTAssertEqual(explore.availableSources.first?.id, "bangumi")

    let old = manager.current
    manager.logout()
    XCTAssertFalse(root.focusEmphasisEnabled, "无当前账号时仅显示列表中上次使用的焦点偏好")
    login(manager, id: 2, owner: ownerB)
    XCTAssertTrue(root.focusEmphasisEnabled)
    XCTAssertNotNil(shelf.selection)
    XCTAssertNil(shelf.savedExploration)
    XCTAssertTrue(SystemViewModel(apiService: manager.current).autoSearchNewSubscriptions)
    XCTAssertFalse(old.accountData.setBool(true, for: .autoSearchNewSubscriptions))
    shelf.select(nil, from: old)
    XCTAssertNotNil(shelf.selection)
    login(manager, id: 1, owner: ownerA)
    XCTAssertFalse(root.focusEmphasisEnabled)
    XCTAssertNil(shelf.selection)
    login(manager, id: 1, owner: ownerB)
    XCTAssertFalse(manager.current.accountData.bool(for: .autoSearchNewSubscriptions))
    XCTAssertNil(shelf.selection)
  }

  func testColdRestorePreservesTargetAndDoesNotRewriteClearedValues() throws {
    try seedGlobals()
    let profile = server + "|user:1"
    let order = AccountPreferenceID.recommendOrder.storageKey(profileKey: profile)
    defaults.set(try JSONEncoder().encode([String]()), forKey: order)
    let record = StoredSessionRecord(formatVersion: 1, revision: 4, baseURL: server, token: "token",
      currentUser: user(1).withoutPersistedAccessToken(), username: "user1", password: nil, imageNamespace: "old")
    keychain.canWrite = true
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
    let manager = launch()
    let client = manager.current
    XCTAssertEqual(client.accountData.decoded([String].self, for: .recommendOrder), [])
    let page = RecommendViewModel(selectShelf: false, apiService: client)
    page.saveShelfOrder(["recommend/tmdb_movies"])
    page.resetShelfOrder()
    XCTAssertNil(defaults.data(forKey: order))
    defaults.set(try JSONEncoder().encode(["ghost"]), forKey: "MP_RECOMMEND_ORDER")
    let restored = launch()
    XCTAssertNil(restored.current.accountData.data(for: .recommendOrder))
    XCTAssertNil(defaults.object(forKey: "MP_RECOMMEND_ORDER"))
  }

  func testInterruptedMigrationOnlyResumesForOriginalProfile() throws {
    try seedGlobals()
    let first = server + "|user:1"
    defaults.blocked = AccountPreferenceID.exploreOrder.storageKey(profileKey: first)
    let manager = launch()
    login(manager, id: 1)
    XCTAssertEqual(defaults.string(forKey: AccountDataStore.migrationKey), first)
    XCTAssertNotNil(defaults.data(forKey: "MP_EXPLORE_ORDER"))
    XCTAssertEqual(manager.current.accountData.decoded([String].self, for: .exploreOrder), ["bangumi"])
    defaults.blocked = nil
    login(manager, id: 2)
    XCTAssertNil(manager.current.accountData.data(for: .exploreOrder))
    XCTAssertTrue(manager.current.accountData.bool(for: .autoSearchNewSubscriptions))
    let restarted = launch()
    XCTAssertEqual(defaults.string(forKey: AccountDataStore.migrationKey), first)
    login(restarted, id: 1)
    XCTAssertEqual(restarted.current.accountData.decoded([String].self, for: .exploreOrder), ["bangumi"])
    XCTAssertNil(defaults.data(forKey: "MP_EXPLORE_ORDER"))
  }

  func testInterruptedMigrationKeepsShelfDisabledAndResetDoesNotReviveSelection() throws {
    try seedGlobals()
    defaults.blocked = AccountPreferenceID.topShelfDisabled.storageKey(profileKey: server + "|user:1")
    let manager = launch()
    login(manager, id: 1, owner: ownerA)
    XCTAssertNil(TopShelfManager(manager: manager, store: nil).selection)
    defaults.blocked = nil
    manager.current.accountData.saveTopShelf(nil, disabled: true, policy: .userIntent)
    XCTAssertNil(manager.current.accountData.data(for: .topShelfSelection))
    let restored = launch()
    XCTAssertNil(restored.current.accountData.data(for: .topShelfSelection))
    XCTAssertNotNil(restored.current.accountData.data(for: .topShelfExploration))
  }

  func testInterruptedMigrationKeepsAutoSearchOffUntilExplicitlyChanged() {
    defaults.set(false, forKey: "autoSearchNewSubscriptions")
    defaults.blocked = AccountPreferenceID.autoSearchNewSubscriptions.storageKey(profileKey: server + "|user:1")
    let manager = launch()
    login(manager, id: 1)
    let system = SystemViewModel(apiService: manager.current)
    XCTAssertFalse(system.autoSearchNewSubscriptions)
    defaults.blocked = nil
    system.autoSearchNewSubscriptions = true
    XCTAssertTrue(system.autoSearchNewSubscriptions)
    let restored = launch()
    XCTAssertTrue(SystemViewModel(apiService: restored.current).autoSearchNewSubscriptions)
  }

  func testFocusEmphasisTurnsOnForEveryoneOnceThenRespectsNewChoice() {
    let profile = server + "|user:1"
    defaults.set(false, forKey: "focusEmphasisEnabled")
    defaults.set(false, forKey: "account.preference.focusEmphasis.\(profile)")
    let manager = launch()
    XCTAssertTrue(manager.focusEmphasisEnabled)
    login(manager, id: 1)
    XCTAssertTrue(manager.focusEmphasisEnabled, "旧版关掉的开关升级后也打开")
    SystemViewModel(apiService: manager.current).focusEmphasisEnabled = false
    XCTAssertFalse(launch().focusEmphasisEnabled, "升级后再关掉的要记住")
    manager.logout()
    XCTAssertFalse(manager.focusEmphasisEnabled, "退出后沿用上次使用的账号的选择")
    login(manager, id: 2)
    XCTAssertTrue(manager.focusEmphasisEnabled)
  }

  func testRemovingUnverifiedMigrationTargetClearsOnlyItsPreferences() async throws {
    try seedGlobals()
    let manager = launch()
    let first = server + "|user:1"
    defaults.blocked = AccountPreferenceID.exploreVisibility.storageKey(profileKey: first)
    login(manager, id: 1)
    defaults.blocked = nil
    login(manager, id: 2)
    let second = try XCTUnwrap(manager.session.profileKey)
    for id in AccountPreferenceID.allCases {
      defaults.set("A", forKey: id.storageKey(profileKey: first))
      defaults.set("B", forKey: id.storageKey(profileKey: second))
    }
    let row = try XCTUnwrap(manager.store.index.account(profile: first))
    XCTAssertNil(row.cleanupIdentity)
    let prior = AccountIdentity(profileKey: first, owner: .verified(ownerA))
    let fallback = AccountIdentity(profileKey: first, owner: .unsupported)
    for account in [prior, fallback] {
      manager.accountData.searchHistory.record("历史", accountKey: account.key)
      defaults.set(true, forKey: account.trialKey + ".filterGroupSeen")
    }
    let active = manager.session
    XCTAssertTrue(manager.removeAccount(row))
    manager.accountData.retryTrialDeletions()
    XCTAssertEqual(manager.session, active)
    for account in [prior, fallback] {
      XCTAssertEqual(manager.accountData.searchHistory.terms(for: account.key), ["历史"])
      XCTAssertTrue(defaults.bool(forKey: account.trialKey + ".filterGroupSeen"))
    }
    for id in AccountPreferenceID.allCases {
      XCTAssertNil(defaults.object(forKey: id.storageKey(profileKey: first)))
      XCTAssertEqual(defaults.string(forKey: id.storageKey(profileKey: second)), "B")
    }
    login(manager, id: 1)
    XCTAssertNil(manager.current.accountData.data(for: .exploreVisibility))
    XCTAssertNil(defaults.data(forKey: "MP_EXPLORE_VISIBILITY"))
  }

  func testCorruptTrialJournalDoesNotKeepRemovedAccountsPreferencesAndHistory() async throws {
    let manager = launch()
    login(manager, id: 1, owner: ownerA)
    try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: user(1),
      check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    let fallback = try XCTUnwrap(manager.session.account)
    XCTAssertEqual(fallback.owner, .unsupported)
    defaults.set(Data([0]), forKey: fallback.trialKey + ".outgoing")
    manager.accountData.searchHistory.record("搜索", accountKey: fallback.key)
    manager.current.accountData.setBool(true, for: .focusEmphasis)
    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    XCTAssertEqual(row.cleanupIdentity, fallback)
    XCTAssertTrue(manager.removeAccount(row))
    manager.accountData.retryTrialDeletions()
    XCTAssertNotNil(defaults.data(forKey: fallback.trialKey + ".outgoing"))
    XCTAssertTrue(manager.accountData.hasPendingTrialJournal(for: fallback))
    XCTAssertNil(defaults.object(forKey: AccountPreferenceID.focusEmphasis.storageKey(profileKey: row.profileKey)))
    XCTAssertEqual(manager.accountData.searchHistory.terms(for: fallback.key), [])
  }

  func testDiscHistoryUsesVerifiedOwnerAndStableEmbyInstance() throws {
    let manager = launch()
    login(manager, id: 1, owner: ownerA)
    func positions(_ address: String, instance: String?) throws -> LocalWatchPositions {
      let client = EmbyClient(baseURL: try XCTUnwrap(URL(string: address)), apiKey: "unused", deviceID: "TV")
      let connection = EmbyServerConnection(serverName: "家庭影院", client: client, userID: "viewer", serverID: instance)
      return try XCTUnwrap(DiscWatchProgress.positions(on: connection, scope: PlaybackScope(apiService: manager.current)))
    }
    let lan = "https://lan.invalid"
    let wan = "https://wan.invalid"
    let first = try positions(lan, instance: "A")
    XCTAssertTrue(first.record(.init(itemID: "42", completed: false, positionSeconds: 360, durationSeconds: 3600, playedAt: Date())))
    XCTAssertEqual(try positions(wan, instance: "A").all["42"]?.seconds, 360)
    XCTAssertTrue(try positions(lan, instance: "B").all.isEmpty)
    XCTAssertNotEqual(try positions(lan, instance: nil).server, try positions(wan, instance: nil).server)
    login(manager, id: 1, owner: ownerB)
    XCTAssertTrue(try positions(lan, instance: "A").all.isEmpty)
  }

  func testLocalWatchPositionsReuseRecordingFormatAndDoNotFollowOtherAccounts() throws {
    let manager = launch()
    login(manager, id: 1, owner: ownerA)
    let original = manager.current
    let account = original.accountData
    // 与录像分支已有的服务器 → 录像 ID → 秒数和片长一致。
    let old = ["https://dvr.test": ["12": ["seconds": 200.0, "duration": 2000.0]]]
    XCTAssertTrue(account.save(old, for: .localWatchPositions))
    let dvr = LocalWatchPositions(account: account, server: "https://dvr.test")
    let other = LocalWatchPositions(account: account, server: "https://another.test")
    XCTAssertEqual(dvr.all["12"]?.fraction, 0.1)
    XCTAssertTrue(other.all.isEmpty)
    func progress(_ id: String, _ seconds: Double, completed: Bool = false) -> WatchProgress {
      WatchProgress(itemID: id, completed: completed, positionSeconds: seconds, durationSeconds: 2000, playedAt: Date())
    }
    let live = LocalWatchPositions(account: account, server: dvr.server, storage: .liveTVRecordingPositions)
    let previous = Dictionary(uniqueKeysWithValues: (1...LocalWatchPositions.maximumPositions).map {
      (String($0), LocalWatchPositions.Position(seconds: 600, duration: 2000, updatedAt: Date(timeIntervalSince1970: Double($0))))
    })
    XCTAssertTrue(account.save([live.server: previous], for: .liveTVRecordingPositions))
    XCTAssertTrue(live.record(progress("new", 450)))
    XCTAssertEqual(live.all.count, LocalWatchPositions.maximumPositions)
    XCTAssertNil(live.all["1"])
    XCTAssertEqual(live.all["new"]?.seconds, 450)
    XCTAssertEqual(dvr.all["12"]?.seconds, 200)
    XCTAssertTrue(dvr.record(progress("13", 300)))
    XCTAssertTrue(other.record(progress("13", 220)))
    XCTAssertFalse(dvr.record(progress("13", .nan)))
    XCTAssertEqual(dvr.all["13"]?.seconds, 300)
    dvr.remove("13")
    XCTAssertNil(dvr.all["13"])
    XCTAssertEqual(other.all["13"]?.seconds, 220)
    XCTAssertTrue(dvr.record(progress("12", 1900, completed: true)))
    XCTAssertTrue(dvr.all.isEmpty)
    XCTAssertTrue(dvr.record(progress("42", 800)))
    login(manager, id: 2, owner: ownerA)
    XCTAssertFalse(dvr.record(progress("42", 1200)))
    let second = LocalWatchPositions(account: manager.current.accountData, server: dvr.server)
    XCTAssertTrue(second.all.isEmpty)
    login(manager, id: 1, owner: ownerA)
    let restored = LocalWatchPositions(account: manager.current.accountData, server: dvr.server)
    XCTAssertEqual(restored.all["42"]?.seconds, 800)
    let profile = try XCTUnwrap(manager.current.profileKey)
    let row = try XCTUnwrap(manager.store.index.account(profile: profile))
    XCTAssertTrue(manager.accountData.clearPreferences(for: row))
    XCTAssertTrue(restored.all.isEmpty)
  }

  func testLivePreferencesResetTogetherAndIgnoreRetiredPages() throws {
    let manager = launch()
    login(manager, id: 1, owner: ownerA)
    let old = manager.current
    let page = HomeViewModel(apiService: old)
    let settings = SystemViewModel(apiService: old)
    let root = ContentViewModel(manager: manager)
    old.accountData.setString("library", for: .homeLatestMediaServer)
    old.accountData.setString("library", for: .homeContinueWatchingServer)
    settings.focusEmphasisEnabled = false
    XCTAssertFalse(root.focusEmphasisEnabled)
    XCTAssertEqual(page.selectedLatestMediaServer, "library")
    XCTAssertEqual(page.selectedContinueWatchingServer, "library")
    let profile = try XCTUnwrap(old.profileKey)
    let row = try XCTUnwrap(manager.store.index.account(profile: profile))
    let legacyKey = "defaultSearchSites_\(server)_user1"
    defaults.set([7], forKey: legacyKey)
    XCTAssertTrue(manager.accountData.clearPreferences(for: row))
    XCTAssertNil(defaults.object(forKey: legacyKey))
    XCTAssertEqual(page.selectedLatestMediaServer, "")
    XCTAssertEqual(page.selectedContinueWatchingServer, "")
    XCTAssertTrue(root.focusEmphasisEnabled)
    login(manager, id: 2, owner: ownerB)
    settings.focusEmphasisEnabled = false
    XCTAssertTrue(root.focusEmphasisEnabled)
    XCTAssertFalse(old.accountData.hasPreferenceAccount)
  }

  func testPendingExplicitResetIsNotUndoneByOldUsernameOrHomeServerKeys() throws {
    let manager = launch()
    let legacySites = "defaultSearchSites_\(server)_user1"
    defaults.set([4], forKey: legacySites)
    defaults.set("stale", forKey: "home.latestMedia.selectedServer.v1")
    login(manager, id: 1)
    let scope = manager.current.accountData
    scope.setIntSet([], for: .defaultSearchSites)
    scope.setString(nil, for: .homeLatestMediaServer)
    try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: user(1),
      check: AccountCheck(owner: .owner(ownerA), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    let restored = launch()
    login(restored, id: 1, owner: ownerA)
    XCTAssertEqual(restored.current.accountData.intSet(for: .defaultSearchSites), [])
    XCTAssertNil(restored.current.accountData.string(for: .homeLatestMediaServer))
  }
}
