import Combine
import Kingfisher
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SessionAccountOwnershipTests: XCTestCase {
  private let stub = SessionRefreshURLProtocol.stub
  private let keychain = TestKeychain()
  private let server = "https://session-refresh-tests.local"
  private let a = String(repeating: "a", count: 32)
  private let b = String(repeating: "b", count: 32)
  private lazy var defaults: UserDefaults = {
    let suite = "SessionAccountOwnershipTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return UserDefaults(suiteName: suite)!
  }()
  private var legacy: String { "episodeTrial.v2.\(server)|user:1" }

  private func launch() -> SessionManager {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    return SessionManager(
      store: SessionStore(defaults: defaults, keychain: keychain), sessionConfiguration: configuration)
  }

  private func owner(_ id: String) async {
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(id)"}}"#)
  }

  private func configure() async {
    keychain.canWrite = true
    await stub.reset()
    await owner(a)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    await stub.respond("/subscribe/12", json: #"{"success":true}"#)
    await stub.respond("/system/runscheduler", json: #"{"success":true}"#)
  }

  private func login() async throws -> SessionManager {
    await configure()
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(manager.session.account?.owner, .verified(a))
    return manager
  }

  private func count(_ path: String) async -> Int {
    await stub.requestPaths().filter { $0 == "/api/v1" + path }.count
  }

  private func pending() async throws -> SessionManager {
    let manager = try await login()
    let service = manager.current
    let original = service.sessionSnapshot()
    let namespace = service.session.imageNamespace
    await stub.respond("/widget/context", status: -1)
    await stub.respond("/login/access-token", json: #"{"access_token":"new","token_type":"bearer","user_id":1,"user_name":"renamed","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.current === service)
    XCTAssertTrue(service.isSessionUnchanged(from: original))
    XCTAssertEqual(service.session.imageNamespace, namespace)
    XCTAssertTrue(service.session.ownership.pending)
    XCTAssertEqual(service.session.account?.owner, .verified(a))
    return manager
  }

  func testFirstVerificationKeepsNavigationAndDeclineButCannotAdoptAnOldAction() async throws {
    await configure()
    keychain.canWrite = false
    await stub.respond("/widget/context", status: -1)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let service = manager.current
    let original = manager.session
    let trial = service.sessionScope.episodeTrial
    XCTAssertNil(original.account)
    let request = try XCTUnwrap(manager.pendingPlaintextConsent)
    manager.respondToPlaintextConsent(request, allow: false)
    keychain.canWrite = true
    await owner(a)
    do {
      _ = try await service.deleteSubscription(id: 12)
      XCTFail("首次取得归属不能代替确认旧操作")
    } catch is OwnershipUnconfirmed {}
    XCTAssertTrue(service === manager.current)
    XCTAssertEqual(original.instanceID, manager.session.instanceID)
    XCTAssertEqual(original.credentialID, manager.session.credentialID)
    XCTAssertEqual(original.imageNamespace, manager.session.imageNamespace)
    XCTAssertEqual(manager.session.account?.owner, .verified(a))
    XCTAssertTrue(trial === manager.current.sessionScope.episodeTrial)
    XCTAssertNil(manager.pendingPlaintextConsent)
    XCTAssertNil(launch().session.token)
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 0)
  }

  func testDeclineSurvivesPermissionChangeAndMalformedOwnerUntilExplicitLogin() async throws {
    await configure()
    keychain.canWrite = false
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: false)
    let client = manager.current
    await stub.respond("/widget/context", json: "<html/>")
    await client.refreshCurrentUserForStartup()
    XCTAssertFalse(client.isValid)
    XCTAssertNil(manager.session.account)
    XCTAssertNil(manager.pendingPlaintextConsent)
    await owner(a)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"search":true}}"#)
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertFalse(manager.current.accessPolicy.canSubscribe)
    XCTAssertNil(manager.pendingPlaintextConsent)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertNotNil(manager.pendingPlaintextConsent)
  }

  func testConfirmedOwnerChangeEndsThePreviousLoginsDecline() async throws {
    await configure()
    keychain.canWrite = false
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: false)
    await owner(b)
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    XCTAssertNotNil(manager.pendingPlaintextConsent)
  }

  func testABARejectsOldClientAndLateNotifications() async throws {
    let manager = try await login()
    let first = manager.current
    let original = first.sessionSnapshot()
    let messages = NotificationManager(manager: manager)
    var resets = 0
    let observation = manager.notifications(.imageNavigationPresentationWillReset).sink { _ in resets += 1 }
    defer { observation.cancel() }
    NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: first)
    await owner(b)
    await stub.respond("/login/access-token", json: #"{"access_token":"b-token","token_type":"bearer","user_id":1,"user_name":"other","permissions":{"search":true}}"#)
    _ = try await manager.reloginStoredSession()
    XCTAssertFalse(first.isValid)
    XCTAssertEqual(first.token, "fresh-token")
    XCTAssertEqual(manager.current.token, "b-token")
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    do { _ = try await first.fetchStorage(); XCTFail("旧客户端发出了读取") }
    catch is CancellationError {}
    let reads = await count("/dashboard/storage")
    XCTAssertEqual(reads, 0)
    NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: first)
    NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: manager.current)
    XCTAssertEqual(resets, 2)
    NotificationCenter.default.post(name: .episodeTrialDidBecomeReady, object: manager.current,
      userInfo: [EpisodeTrialReadyNotice.messageKey: "就绪"])
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(messages.message, "就绪")
    await owner(a)
    _ = try await manager.reloginStoredSession()
    XCTAssertFalse(messages.isShowing)
    XCTAssertFalse(manager.current.isSessionUnchanged(from: original))
    XCTAssertFalse(first.isSessionUnchanged(from: original))
    XCTAssertFalse(first === manager.current)
    XCTAssertNotEqual(first.session.imageNamespace, manager.session.imageNamespace)
  }

  func testConcurrentWritesShareOneCheckAndBackgroundGETDoesNotProbe() async throws {
    let manager = try await pending()
    let service = manager.current
    do {
      _ = try await SessionOperation.$isBackground.withValue(true) { try await service.runDownloadTransfer() }
      XCTFail("后台 GET 不应提交")
    } catch is OwnershipUnconfirmed {}
    let before = await count("/widget/context")
    XCTAssertEqual(before, 2)
    let transfers = await count("/system/runscheduler")
    XCTAssertEqual(transfers, 0)
    await owner(a)
    await stub.holdNext("/widget/context")
    let deletion = Task { try await service.deleteSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let transfer = Task { try await service.runDownloadTransfer() }
    await stub.resumeHeld()
    let deleted = try await deletion.value
    let ran = try await transfer.value
    XCTAssertTrue(deleted && ran.success)
    _ = try await service.runDownloadTransfer()
    let probes = await count("/widget/context")
    XCTAssertEqual(probes, 3)
    let deletions = await count("/subscribe/12")
    XCTAssertEqual(deletions, 1)
    XCTAssertFalse(manager.session.ownership.pending)
  }

  func testTimeoutThenOwnerConflictNeverForwardsSubscriptionID() async throws {
    let manager = try await pending()
    let service = manager.current
    do { _ = try await service.deleteSubscription(id: 12); XCTFail() } catch is OwnershipUnconfirmed {}
    await owner(b)
    do { _ = try await service.deleteSubscription(id: 12); XCTFail() } catch is CancellationError {}
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    XCTAssertFalse(service.isValid)
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 0)
  }

  func testColdPendingRenewalKeepsLastOwnerAndRequiresPrimaryCheck() async throws {
    let manager = try await pending()
    let restored = launch()
    let service = restored.current
    XCTAssertEqual(restored.session.token, "new")
    XCTAssertEqual(restored.session.account, manager.session.account)
    XCTAssertTrue(restored.session.ownership.pending)
    await stub.respond("/user/current", status: 503)
    await service.refreshCurrentUserForStartup()
    XCTAssertTrue(service === restored.current)
    _ = try await service.fetchStorage()
    let authorization = await stub.header(named: "Authorization", forPath: "/api/v1/dashboard/storage")
    XCTAssertEqual(authorization, "Bearer new")
    await owner(a)
    do { _ = try await service.deleteSubscription(id: 12); XCTFail() } catch is OwnershipUnconfirmed {}
    let calls = await count("/subscribe/12")
    XCTAssertEqual(calls, 0)
    XCTAssertTrue(service.session.ownership.pending)
  }

  func testDeniedOwnerRequiresLiveVersionAndMalformedSuccessIsIsolated() async throws {
    for code in [401, 403, 404] {
      let manager = try await login()
      await stub.respond("/widget/context", status: code)
      await stub.respond("/system/global", status: 503)
      let service = manager.current
      _ = try await manager.reloginStoredSession()
      XCTAssertTrue(manager.current === service)
      XCTAssertTrue(manager.session.ownership.pending)
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.0"}"#)
      await service.verifyAccount()
      XCTAssertEqual(manager.session.account?.owner, .unsupported)
      XCTAssertFalse(manager.session.ownership.pending)
      XCTAssertFalse(service.isValid)
      let logins = await count("/login/access-token")
      XCTAssertEqual(logins, 2)
      await stub.respond("/widget/context", json: "<html/>")
      let fallback = manager.current
      _ = try await manager.reloginStoredSession()
      XCTAssertFalse(fallback.isValid)
      XCTAssertNil(manager.session.account)
      XCTAssertTrue(manager.session.ownership.pending)
    }
  }

  func testRenewalDuringProbeAndSettingsMergeCannotPublishOldCredentialOrVersion() async throws {
    let manager = try await login()
    let service = manager.current
    await stub.respond("/system/global/user", json: #"{"USER_UNIQUE_ID":"old","BACKEND_VERSION":"v2.0.0"}"#)
    await stub.holdNext("/system/global/user")
    let settings = Task { try await service.fetchSettings() }
    await stub.waitForRequest(path: "/api/v1/system/global/user")
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    _ = try await manager.reloginStoredSession()
    await stub.resumeHeld()
    do { _ = try await settings.value; XCTFail() } catch is CancellationError {}
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v3.3.6")
    XCTAssertNil(service.settings?.USER_UNIQUE_ID)
    await stub.respond("/user/current", json: #"{"id":1,"name":"stale","permissions":{}}"#)
    await stub.holdNext("/user/current")
    let probe = Task { await service.refreshCurrentUserForStartup() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    await stub.respond("/login/access-token", json: #"{"access_token":"rotated","token_type":"bearer","user_id":1,"user_name":"new","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    await stub.resumeHeld()
    await probe.value
    let restored = launch()
    XCTAssertEqual(restored.session.token, "rotated")
    XCTAssertEqual(restored.session.currentUser?.user_name, "new")
    XCTAssertTrue(restored.current.accessPolicy.canSubscribe)
    let loginHeader = await stub.header(named: "Authorization", forPath: "/api/v1/login/access-token")
    let settingsHeader = await stub.header(named: "Authorization", forPath: "/api/v1/system/global")
    XCTAssertNil(loginHeader)
    XCTAssertNil(settingsHeader)
  }

  private func seedLegacy(downloadOnly: Bool = false) throws -> EpisodeTrialCredential {
    let user = Token(
      access_token: "", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true], user_id: 1, user_name: "original", avatar: nil)
    let record = StoredSessionRecord(
      formatVersion: nil, revision: 1, baseURL: server, token: "original", currentUser: user,
      username: "original", password: "secret", imageNamespace: "legacy-namespace")
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
    let target = EpisodeTrialTarget(
      identity: MediaIdentity(source: "themoviedb", mediaId: "101"), season: 1, episodeGroup: nil,
      seasonKey: "101-1", episodeKey: "101-1-3", episodeNumber: 3, title: nil)
    let credential = EpisodeTrialCredential(
      marker: "tv-episode-trial-one", target: target, owner: "original", subscriptionID: 12,
      fingerprints: ["fingerprint"], batchID: "existing-batch", blockedWrite: .search, cancelRequested: true)
    if downloadOnly {
      let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(target))
      let data = try JSONSerialization.data(withJSONObject: [[
        "target": encoded, "subscriptionID": 12, "isOwnTrial": true
      ]])
      defaults.set(data, forKey: legacy + ".downloads")
    } else {
      defaults.set(try JSONEncoder().encode([credential]), forKey: legacy + ".credentials")
    }
    defaults.set(true, forKey: legacy + ".filterGroupSeen")
    return credential
  }

  func testUpgradeRetriesOnlyOriginalTokenAndDoesNotReimportMovedTrials() async throws {
    await configure()
    let credential = try seedLegacy()
    await stub.respond("/widget/context", status: -1)
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertNil(manager.session.account)
    XCTAssertEqual(manager.session.ownership.migrationSource, legacy)
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    await owner(a)
    let restarted = launch()
    let trial = restarted.current.sessionScope.episodeTrial
    XCTAssertTrue(trial.credentials.isEmpty)
    await restarted.current.refreshCurrentUserForStartup()
    XCTAssertTrue(trial === restarted.current.sessionScope.episodeTrial)
    XCTAssertEqual(trial.credentials, [credential])
    XCTAssertTrue(trial.hasSeenFilterGroup)
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
    let target = try XCTUnwrap(restarted.session.account?.trialKey)
    defaults.removeObject(forKey: target + ".credentials")
    let again = launch()
    await again.current.refreshCurrentUserForStartup()
    XCTAssertTrue(again.current.sessionScope.episodeTrial.credentials.isEmpty)
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/subscribe") })
  }

  func testDownloadOnlySurvivesUnsupportedToOwnerTransitionWithoutResurrection() async throws {
    await configure()
    _ = try seedLegacy(downloadOnly: true)
    let manager = launch()
    await stub.respond("/widget/context", status: 403)
    await manager.current.refreshCurrentUserForStartup()
    let fallback = try XCTUnwrap(manager.session.account)
    XCTAssertEqual(fallback.owner, .unsupported)
    XCTAssertEqual(manager.current.sessionScope.episodeTrial.followedDownloads, ["101-1-3"])
    await owner(a)
    let restored = launch()
    await restored.current.refreshCurrentUserForStartup()
    XCTAssertEqual(restored.session.account?.owner, .verified(a))
    XCTAssertEqual(restored.current.sessionScope.episodeTrial.followedDownloads, ["101-1-3"])
    XCTAssertNil(defaults.data(forKey: fallback.trialKey + ".downloads"))
    await stub.respond("/widget/context", status: 404)
    await restored.current.refreshCurrentUserForStartup()
    XCTAssertTrue(restored.current.sessionScope.episodeTrial.followedDownloads.isEmpty)
    let deletes = await count("/subscribe/12")
    XCTAssertEqual(deletes, 0)
  }

  func testReturningToOwnerKeepsActiveTrialsOverOldEndings() async throws {
    for downloadOnly in [false, true] {
      await configure()
      let credential = try seedLegacy(downloadOnly: downloadOnly)
      let manager = launch()
      await stub.respond("/widget/context", status: 403)
      await manager.current.refreshCurrentUserForStartup()
      let fallback = try XCTUnwrap(manager.session.account)
      XCTAssertEqual(fallback.owner, .unsupported)
      let account = AccountIdentity(profileKey: fallback.profileKey, owner: .verified(a))
      let key = account.trialKey + ".endings"
      let old = EpisodeTrialStoredEnding(key: credential.target.episodeKey, ending: .cancelled, endedAt: Date())
      let other = EpisodeTrialStoredEnding(key: "101-1-4", ending: .noEligibleResource, endedAt: Date())
      defaults.set(try JSONEncoder().encode([old, other]), forKey: key)
      await owner(a)
      await manager.current.refreshCurrentUserForStartup()
      XCTAssertEqual(manager.session.account, account)
      let service = manager.current.sessionScope.episodeTrial
      XCTAssertEqual(service.credentials, downloadOnly ? [] : [credential])
      XCTAssertEqual(service.followedDownloads, downloadOnly ? [credential.target.episodeKey] : [])
      let endings = try JSONDecoder().decode([EpisodeTrialStoredEnding].self, from: XCTUnwrap(defaults.data(forKey: key)))
      XCTAssertEqual(endings, [other])
      XCTAssertFalse(EpisodeTrialStorage.hasData(for: fallback, defaults: defaults))
      manager.clearAccountData(account)
    }
  }

  func testReloginCannotClaimLegacyRecordsEvenWhenProxyBlocksOwner() async throws {
    await configure()
    _ = try seedLegacy()
    let manager = launch()
    await stub.respond("/widget/context", status: 401)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(manager.session.account?.owner, .unsupported)
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".credentials"))
    manager.logout()
    await owner(b)
    _ = try await manager.login(username: "another", password: "secret", serverURL: server)
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".credentials"))
  }

  func testLegacyMigrationDoesNotReopenAnEpisodeWithANewerOwnerEnding() async throws {
    await configure()
    let credential = try seedLegacy()
    let target = AccountIdentity(profileKey: server + "|user:1", owner: .verified(a))
    let ending = EpisodeTrialStoredEnding(key: credential.target.episodeKey, ending: .cancelled, endedAt: Date())
    let data = try JSONEncoder().encode([ending])
    defaults.set(data, forKey: target.trialKey + ".endings")
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.account, target)
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertEqual(defaults.data(forKey: target.trialKey + ".endings"), data)
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
  }

  func testNewerTargetProgressWinsAndClearingOneAccountCannotAffectOther() async throws {
    await configure()
    var newer = try seedLegacy()
    newer.batchID = "new"
    let target = AccountIdentity(profileKey: server + "|user:1", owner: .verified(a))
    let other = AccountIdentity(profileKey: server + "|user:1", owner: .verified(b))
    defaults.set(try JSONEncoder().encode([newer]), forKey: target.trialKey + ".credentials")
    defaults.set(true, forKey: other.trialKey + ".filterGroupSeen")
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.current.sessionScope.episodeTrial.credentials, [newer])
    manager.clearAccountData(target)
    XCTAssertNil(defaults.data(forKey: target.trialKey + ".credentials"))
    XCTAssertTrue(defaults.bool(forKey: other.trialKey + ".filterGroupSeen"))
  }

  func testRenewalAtMediaDecodeBoundaryDropsResultAndKeepsProtectedImagePartition() async throws {
    let manager = try await login()
    let client = manager.current
    let poster = try XCTUnwrap(URL(string: server + "/api/v1/system/img/poster"))
    let key = client.imageSource(for: poster).cacheKey
    await stub.respond("/recommend/movie", json: #"[{"tmdb_id":10,"type":"电影","title":"旧结果"}]"#)
    await stub.respond("/widget/context", status: -1)
    client.beforeMediaPublicationForTesting = { [weak client] in
      client?.beforeMediaPublicationForTesting = nil
      _ = try await manager.reloginStoredSession()
    }
    do {
      _ = try await client.fetchRecommend(path: "/recommend/movie")
      XCTFail("不应交付换票前的解码结果")
    } catch is CancellationError {}
    XCTAssertTrue(client.session.ownership.pending)
    XCTAssertEqual(client.imageSource(for: poster).cacheKey, key)
    await owner(a)
    await client.verifyAccount()
    XCTAssertEqual(client.imageSource(for: poster).cacheKey, key)
    await owner(b)
    await client.refreshCurrentUserForStartup()
    XCTAssertNotEqual(manager.current.imageSource(for: poster).cacheKey, key)
  }

  func testPendingListsCannotTrimStoredSitesOrReplaceEitherHomeServer() async throws {
    await configure()
    await stub.respond("/login/access-token", json: #"{"access_token":"admin","token_type":"bearer","user_id":1,"user_name":"admin","super_user":true}"#)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    await stub.respond("/widget/context", status: -1)
    _ = try await manager.reloginStoredSession()
    let service = manager.current
    XCTAssertTrue(service.session.ownership.pending)
    let profile = try XCTUnwrap(service.profileKey)
    let disk = UserDefaults.standard
    let latest = "home.latestMedia.selectedServer.v2_" + profile
    let resume = "home.continueWatching.selectedServer.v1_" + profile
    let sites = "defaultSearchSites_" + profile
    let saved = [latest, resume, sites].map { ($0, disk.object(forKey: $0)) }
    defer { for (key, value) in saved { disk.set(value, forKey: key) } }
    disk.set("原新增", forKey: latest)
    disk.set("原续看", forKey: resume)
    disk.set([12], forKey: sites)
    await stub.respond("/site", json: "[]")
    await stub.respond("/system/setting/MediaServers", json: #"{"value":[{"name":"备用","type":"emby","enabled":true}]}"#)
    await stub.respond("/mediaserver/latest", json: "[]")
    await stub.respond("/mediaserver/playing", json: "[]")
    let home = HomeViewModel(apiService: service)
    let system = SystemViewModel(apiService: service)
    await home.refreshData()
    await system.loadSites()
    XCTAssertNil(system.siteLoadError)
    XCTAssertEqual(system.defaultSearchSites, [12])
    XCTAssertEqual(home.selectedLatestMediaServer, "备用")
    XCTAssertEqual(home.selectedContinueWatchingServer, "备用")
    XCTAssertEqual(disk.string(forKey: latest), "原新增")
    XCTAssertEqual(disk.string(forKey: resume), "原续看")
    XCTAssertEqual(disk.array(forKey: sites) as? [Int], [12])
  }

  func testOlderVerificationCannotReleaseWritesAfterASecondPendingRenewal() async throws {
    let manager = try await pending()
    let client = manager.current
    await owner(a)
    await stub.holdNext("/widget/context")
    let action = Task { try await client.deleteSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    await stub.respond("/widget/context", status: -1)
    await stub.respond("/login/access-token", json: #"{"access_token":"third","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    await stub.resumeHeld()
    do { _ = try await action.value; XCTFail() } catch is OwnershipUnconfirmed {}
    XCTAssertTrue(manager.current === client)
    XCTAssertTrue(client.session.ownership.pending)
    let restored = launch()
    XCTAssertEqual(restored.current.token, "third")
    XCTAssertTrue(restored.session.ownership.pending)
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 0)
  }

  func testSentMutationDeliversItsReceiptDuringCredentialRejectionWithoutRestoringCookies() async throws {
    let manager = try await login()
    let client = manager.current
    await stub.respond("/subscribe/12", json: #"{"success":true}"#, headers: ["Set-Cookie": "session=old; Path=/"])
    await stub.holdNext("/subscribe/12")
    let action = Task { try await client.deleteSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/subscribe/12")
    await stub.respond("/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#)
    await stub.respond("/dashboard/storage", status: 401)
    await stub.setHoldLoginResponses(true)
    let recovery = Task { try await client.fetchStorage() }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    XCTAssertEqual(manager.session.ownership.credentialRejected, true)
    await stub.resumeHeld()
    let receipt = await action.result
    XCTAssertTrue(client.sessionCookies.isEmpty)
    await stub.releaseLoginResponses()
    _ = await recovery.result
    let deleted = try receipt.get()
    XCTAssertTrue(deleted)
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 1)
  }

  func testSentMutationCannotDeliverItsReceiptToAnotherOwner() async throws {
    let manager = try await login()
    let client = manager.current
    await stub.holdNext("/subscribe/12")
    let action = Task { try await client.deleteSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/subscribe/12")
    await owner(b)
    _ = try await manager.reloginStoredSession()
    await stub.resumeHeld()
    do {
      _ = try await action.value
      XCTFail("不同账号不能接收旧实例的删除结果")
    } catch is CancellationError {}
    XCTAssertFalse(client.isValid)
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 1)
  }

  func testRejectedCredentialCannotBeRehabilitatedByEarlierOwnerProbe() async throws {
    let manager = try await login()
    let client = manager.current
    await stub.holdNext("/widget/context")
    let verifying = Task { await client.refreshCurrentUserForStartup() }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 2)
    await stub.waitForRequest(path: "/api/v1/user/current")
    await stub.respond("/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#)
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/login/access-token", status: 503)
    do {
      _ = try await client.fetchStorage()
      XCTFail("恢复期间的网关失败应交给原请求")
    } catch APIError.gatewayStatus(503, _) {}
    await stub.resumeHeld()
    await verifying.value
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertEqual(manager.session.ownership.credentialRejected, true)
    let restored = launch()
    XCTAssertEqual(restored.session.ownership.credentialRejected, true)
    do { _ = try await restored.current.fetchStorage(); XCTFail() } catch is CancellationError {}
    let reads = await count("/dashboard/storage")
    XCTAssertEqual(reads, 1)
  }

  func testDelayedSubscriptionResponsesCannotRefillCacheOrReplaceCookiesOnRenewal() async throws {
    let manager = try await login()
    let service = manager.current
    await stub.respond("/subscribe", json: #"[{"id":12,"name":"old","type":"电影","tmdbid":10}]"#,
      headers: ["Set-Cookie": "session=old; Path=/"])
    await stub.holdNext("/subscribe")
    let load = Task { try await service.fetchSubscriptions() }
    await stub.waitForRequest(path: "/api/v1/subscribe")
    await stub.respond("/subscribe", json: #"[{"id":12,"name":"new","type":"电影","tmdbid":11}]"#)
    await stub.respond("/widget/context", status: -1)
    _ = try await manager.reloginStoredSession()
    await stub.resumeHeld()
    let rows = try await load.value
    XCTAssertEqual(rows.first?.name, "new")
    XCTAssertFalse(service.sessionCookies.contains { $0.value == "old" })
    await owner(a)
    await service.verifyAccount()
    let cached = try await service.fetchSubscriptions()
    XCTAssertTrue(manager.current === service)
    XCTAssertEqual(cached.first?.name, "new")
    let requests = await count("/subscribe")
    XCTAssertEqual(requests, 2)
    await owner(b)
    await stub.respond("/subscribe", json: "[]")
    await service.refreshCurrentUserForStartup()
    let fresh = try await manager.current.fetchSubscriptions()
    XCTAssertTrue(fresh.isEmpty)
    let total = await count("/subscribe")
    XCTAssertEqual(total, 3)
  }

  func testSubscriptionConfirmationChecksTheDisplayedTargetAfterVerification() async throws {
    let manager = try await pending()
    let list = SubscriptionsViewModel(apiService: manager.current)
    let original = Subscribe(id: 12, name: "原电影", type: "电影", tmdbid: 1)
    list.movieSubscriptions = [original]
    await owner(a)
    await stub.holdNext("/widget/context")
    let action = Task { try await list.deleteSubscribe(subscribe: original) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    list.movieSubscriptions = [Subscribe(id: 12, name: "另一部电影", type: "电影", tmdbid: 2)]
    await stub.resumeHeld()
    let result = try await action.value
    XCTAssertFalse(result)
    let before = await count("/subscribe/12")
    XCTAssertEqual(before, 0)
    list.movieSubscriptions = [original]
    await stub.respond("/subscribe", json: "[]")
    let deleted = try await list.deleteSubscribe(subscribe: original)
    XCTAssertTrue(deleted)
    let after = await count("/subscribe/12")
    XCTAssertEqual(after, 1)
  }

  func testAllSubscriptionActionsRejectReusedAndMissingIDs() async throws {
    for action in ["暂停", "恢复", "重置", "搜索", "删除"] {
      let manager = try await pending()
      let list = SubscriptionsViewModel(apiService: manager.current)
      let original = Subscribe(id: 12, name: "原电影", type: "电影", state: action == "恢复" ? "S" : "R", tmdbid: 1)
      list.movieSubscriptions = [original]
      await owner(a)
      await stub.holdNext("/widget/context")
      @MainActor func perform() async throws -> Bool {
        switch action {
        case "删除": return try await list.deleteSubscribe(subscribe: original)
        case "搜索": return try await list.searchSubscribe(subscribe: original)
        case "重置": return try await list.resetSubscribe(subscribe: original).success
        default: return try await list.toggleSubscribeStatus(subscribe: original).success
        }
      }
      let operation = Task { try await perform() }
      await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
      list.movieSubscriptions = [Subscribe(id: 12, name: "另一部电影", type: "电影", tmdbid: 2)]
      await stub.resumeHeld()
      let replaced = try await operation.value
      XCTAssertFalse(replaced, action)
      list.movieSubscriptions = []
      let removed = try await perform()
      XCTAssertFalse(removed, action)
      let paths = await stub.requestPaths()
      XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/subscribe") }, action)
      let probes = await count("/widget/context")
      XCTAssertEqual(probes, 3, action)
    }
  }

  func testRateLimitAppliesToUserWritesAndRepeatedMalformedResponsesStayIsolated() async throws {
    let manager = try await login()
    await stub.respond("/widget/context", status: 429, headers: ["Retry-After": "60"])
    _ = try await manager.reloginStoredSession()
    do { _ = try await manager.current.deleteSubscription(id: 12); XCTFail() } catch is OwnershipUnconfirmed {}
    let requests = await count("/widget/context")
    XCTAssertEqual(requests, 2)
    await stub.respond("/widget/context", json: "<html>")
    _ = try await manager.reloginStoredSession()
    let isolated = manager.current
    for _ in 0..<7 { await isolated.verifyAccount() }
    XCTAssertTrue(manager.current === isolated)
    XCTAssertNil(manager.session.account)
    let probes = await count("/widget/context")
    XCTAssertEqual(probes, 7)
  }

  func testPermissionRevocationIsDurableEvenWhileOwnerTimesOut() async throws {
    let manager = try await login()
    let old = manager.current
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"search":true}}"#)
    await stub.respond("/widget/context", status: -1)
    await old.refreshCurrentUserForStartup()
    XCTAssertFalse(old.isValid)
    XCTAssertFalse(manager.current.accessPolicy.canSubscribe)
    let restored = launch()
    XCTAssertTrue(restored.session.ownership.pending)
    XCTAssertFalse(restored.current.accessPolicy.canSubscribe)
    XCTAssertEqual(restored.session.account?.owner, .verified(a))
  }

  func testUnsupportedRecordsCannotMoveAcrossLogoutAndRelogin() async throws {
    await configure()
    _ = try seedLegacy(downloadOnly: true)
    await stub.respond("/widget/context", status: 403)
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    let key = try XCTUnwrap(manager.session.account?.trialKey)
    manager.logout()
    _ = try await manager.login(username: "reused", password: "pwd", serverURL: server)
    XCTAssertNil(manager.session.ownership.migrationSource)
    await owner(b)
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.followedDownloads.isEmpty)
    XCTAssertNotNil(defaults.data(forKey: key + ".downloads"))
  }

  func testInterruptedMigrationOnlyResumesIntoItsRecordedDestination() async throws {
    await configure()
    let credential = try seedLegacy()
    let original = AccountIdentity(profileKey: server + "|user:1", owner: .verified(a))
    let another = AccountIdentity(profileKey: original.profileKey, owner: .verified(b))
    let suite = "InterruptedMigration.\(UUID().uuidString)"
    let disk = try XCTUnwrap(InterruptedDefaults(suiteName: suite))
    defer { disk.removePersistentDomain(forName: suite) }
    disk.set(defaults.data(forKey: legacy + ".credentials"), forKey: legacy + ".credentials")
    disk.set(true, forKey: legacy + ".filterGroupSeen")
    disk.refused = original.trialKey + ".filterGroupSeen"
    XCTAssertFalse(EpisodeTrialStorage.migrate(from: legacy, to: original, defaults: disk))
    XCTAssertNotNil(disk.data(forKey: legacy + ".outgoing"))
    XCTAssertNotNil(disk.data(forKey: legacy + ".credentials"))
    disk.refused = nil
    XCTAssertFalse(EpisodeTrialStorage.migrate(from: legacy, to: another, defaults: disk))
    XCTAssertNil(disk.data(forKey: another.trialKey + ".credentials"))
    var newer = credential
    newer.batchID = "newer"
    let advanced = try JSONEncoder().encode([newer])
    disk.set(advanced, forKey: original.trialKey + ".credentials")
    XCTAssertTrue(EpisodeTrialStorage.migrate(from: legacy, to: original, defaults: disk))
    XCTAssertTrue(EpisodeTrialStorage.migrate(from: legacy, to: original, defaults: disk))
    XCTAssertEqual(disk.data(forKey: original.trialKey + ".credentials"), advanced)
    XCTAssertTrue(disk.bool(forKey: original.trialKey + ".filterGroupSeen"))
    XCTAssertNil(disk.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(disk.data(forKey: legacy + ".credentials"))
  }

  private func shelfStore() throws -> TopShelfSharedStore {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    defaults.set(try JSONEncoder().encode(
      Dictionary(uniqueKeysWithValues: RecommendViewModel.allShelves.map { ($0.id, true) })),
      forKey: RecommendViewModel.localConfigKey)
    return TopShelfSharedStore(containerURL: url)
  }

  private func shelf(
    _ manager: SessionManager, store: TopShelfSharedStore,
    onShare: @escaping @MainActor (String) -> Void = { _ in }
  ) -> TopShelfManager {
    TopShelfManager(
      apiService: manager.current, store: store, defaults: defaults,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [MediaInfo(tmdb_id: 10, source: "themoviedb", title: "卡片", type: "电影",
          poster_path: "https://images.local/1.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { token, _ in onShare(token); return true }, notifyChange: {})
  }

  func testColdPendingShelfKeepsPreviewButRejectsInFlightPublicationAndCredential() async throws {
    let manager = try await login()
    let store = try shelfStore()
    var shared: [String] = []
    let publisher = shelf(manager, store: store) { shared.append($0) }
    publisher.start(refreshImmediately: false)
    await publisher.refreshNow()
    let before = try XCTUnwrap(try store.loadState())
    let snapshot = try XCTUnwrap(before.snapshot)
    let card = try XCTUnwrap(snapshot.items.first)
    let payload = try XCTUnwrap(TopShelfDeepLink.payload(from: card.displayURL))
    XCTAssertFalse(card.displayURL.absoluteString.contains(a))
    XCTAssertNotNil(before.refreshConfiguration)
    await stub.respond("/widget/context", status: -1)
    await stub.respond("/login/access-token", json: #"{"access_token":"pending","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    await publisher.refreshNow()
    XCTAssertFalse(shared.contains("pending"))
    XCTAssertNil(try store.loadState()?.refreshConfiguration)
    XCTAssertEqual(try store.loadState()?.snapshot, snapshot)
    XCTAssertThrowsError(try store.publish(snapshot, replacing: before))
    let cold = launch()
    let resumed = shelf(cold, store: store) { shared.append($0) }
    resumed.start(refreshImmediately: false)
    let root = ContentViewModel(apiService: cold.current, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))
    XCTAssertEqual(root.acceptTopShelfRoute(route), .preview)
    await root.prepareStartupIfNeeded()
    XCTAssertNil(root.staleTopShelfSignal)
    XCTAssertEqual(root.topShelfDecision(for: route).disposition, .open)
    XCTAssertNotNil(store.cachedItem(for: payload, at: Date()))
    XCTAssertFalse(shared.contains("pending"))
    let client = cold.current
    await owner(a)
    await client.refreshCurrentUserForStartup()
    XCTAssertTrue(client === cold.current)
    XCTAssertTrue(shared.contains("pending"))
    XCTAssertThrowsError(try store.publish(snapshot, replacing: before))
    await owner(b)
    await client.refreshCurrentUserForStartup()
    XCTAssertNil(store.cachedItem(for: payload, at: Date()))
    XCTAssertEqual(root.topShelfDecision(for: route).disposition, .discard)
  }

  func testLegacyShelfIsReplacedOnlyAfterPreparingTheNewBatch() async throws {
    await configure()
    _ = try seedLegacy()
    let manager = launch()
    let store = try shelfStore()
    let publisher = shelf(manager, store: store)
    let previous = TopShelfSharedState(schemaVersion: 1, activeSessionID: manager.session.imageNamespace,
      selection: publisher.selection, snapshot: nil)
    try store.saveState(previous)
    publisher.start(refreshImmediately: false)
    publisher.setSynchronizationDeferred(true)
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(try store.loadState()?.schemaVersion, 1)
    XCTAssertNil(store.presentation(at: Date()))
    publisher.setSynchronizationDeferred(false)
    await publisher.refreshNow()
    let updated = try XCTUnwrap(try store.loadState())
    XCTAssertEqual(updated.schemaVersion, TopShelfSharedState.currentSchemaVersion)
    XCTAssertEqual(updated.activeSessionID, manager.session.imageNamespace)
    XCTAssertEqual(updated.snapshot?.items.count, 1)
    let cold = launch()
    let resumed = shelf(cold, store: store)
    resumed.start(refreshImmediately: false)
    XCTAssertEqual(try store.loadState()?.snapshot, updated.snapshot)
  }
}

private final class InterruptedDefaults: UserDefaults {
  var refused: String?
  override func set(_ value: Bool, forKey defaultName: String) {
    if defaultName != refused { super.set(value, forKey: defaultName) }
  }
}
