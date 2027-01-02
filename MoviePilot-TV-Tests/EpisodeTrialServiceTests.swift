import Combine
import CryptoKit
import Foundation
import os
import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// 试看服务按约定的端到端行为：只管本机凭据对应的订阅；取消以批次结束为准；查不到、查失败和远端结束分开处理。
/// 测试替身按 MoviePilot 的接口合同模拟：取消请求只让运行中的批次进入“停止中”，结束要由测试显式结算。
@MainActor
final class EpisodeTrialServiceTests: XCTestCase {
  override func setUp() async throws {
    FakeMoviePilot.shared.reset()
    XCTAssertTrue(APIService.installURLProtocolForTesting(EpisodeTrialURLProtocol.self))
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(EpisodeTrialURLProtocol.self)
  }

  private var backend: FakeMoviePilot { FakeMoviePilot.shared }

  private func withFamily(
    canSubscribe: Bool = true, version: String = "v3.3.5", hasAdmin: Bool = true,
    damagedRule: Bool = false,
    _ check: (SessionManager, EpisodeTrialService, EpisodeTrialRequest) async throws -> Void
  ) async throws {
    let suite = "TrialFamily.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let keychain = TestKeychain()
    keychain.canWrite = true
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [EpisodeTrialURLProtocol.self]
    let manager = SessionManager(store: SessionStore(defaults: defaults, keychain: keychain),
      sessionConfiguration: configuration, notifyShelfChange: {}, retainsAccounts: true)
    func login(id: Int, name: String) {
      let token = Token(access_token: name, token_type: "bearer", super_user: FlexibleBool(id == 1),
        permissions: ["discovery": true, "subscribe": canSubscribe], user_id: id, user_name: name, avatar: nil)
      manager.replaceSession(baseURL: "https://episode-trial.local", token: name, currentUser: token,
        username: name, password: "test", persist: true, verifiedPermissions: true,
        check: AccountCheck(owner: .owner(String(repeating: "a", count: 32)),
          settings: GlobalSettings(BACKEND_VERSION: version)))
    }
    if hasAdmin {
      login(id: 1, name: "admin")
      let admin = try XCTUnwrap(manager.session.account)
      let rule = EpisodeTrialRule(sites: [7], include: "Family-WEB")
      let data = try JSONEncoder().encode(rule)
      defaults.set(damagedRule ? Data("invalid".utf8) : data, forKey: admin.trialKey + ".rule")
    }
    login(id: 81, name: "fixture")
    let service = EpisodeTrialService(api: manager.current, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
    defer { service.tearDown(); manager.current.invalidate() }
    let request = try XCTUnwrap(EpisodeTrialRequest(
      media: MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧"),
      episode: MoviePilotEpisode(TmdbEpisode(id: 234, episodeNumber: 5), season: 2, index: 4)))
    try await check(manager, service, request)
  }

  func testMemberConfirmsCompletedBatchThroughAdminWhenSubscriptionDisappears() async throws {
    try await withFamily { _, service, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, recordsHistory: false)
      backend.deleteElsewhere(81)
      let result = await service.refresh(request)
      XCTAssertEqual(result, EpisodeTrialService.untrackable)
      XCTAssertTrue(backend.authorized("GET subscribe/execution/batches/" + FakeMoviePilot.batchID, as: "admin"))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testMemberDoesNotTreatHiddenBatchAsDeletionWithoutEvidence() async throws {
    try await withFamily { _, service, request in
      _ = await service.start(request)
      backend.loseBatch()
      backend.deleteElsewhere(81)
      let result = await service.refresh(request)
      XCTAssertEqual(result, EpisodeTrialService.untrackable)
      XCTAssertTrue(service.credentials.isEmpty)
      XCTAssertFalse(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testMemberLosesAccessBetweenReadingSubscriptionAndBatch() async throws {
    try await withFamily { _, service, request in
      _ = await service.start(request)
      let batch = "GET subscribe/execution/batches/" + FakeMoviePilot.batchID
      backend.hold(batch)
      let refresh = Task { await service.refresh(request) }
      do {
        defer { backend.releaseHold() }
        try await waitUntil { backend.isHolding }
        backend.finishSearch(submitted: true, recordsHistory: false)
        backend.deleteElsewhere(81)
      }
      let result = await refresh.value
      XCTAssertEqual(result, EpisodeTrialService.untrackable)
      XCTAssertTrue(backend.authorized(batch, as: "admin"))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testDamagedAdminRuleUsesDefaultsBeforeMemberSearch() async throws {
    try await withFamily(damagedRule: true) { _, service, request in
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      XCTAssertTrue(backend.authorized("POST subscribe/search/81", as: "fixture"))
      XCTAssertNotEqual(backend.searched.first?["include"] as? String, EpisodeTrialTemporarySubscription.blockedInclude)
    }
  }

  func testMemberCreatesSearchesCancelsAndDeletesWithOwnLoginAndAdminRule() async throws {
    backend.addFormal(state: "S", marker: EpisodeTrialTemporarySubscription.makeMarker(at: Date()))
    try await withFamily(version: "v3.3.2") { manager, service, request in
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      XCTAssertEqual(backend.searched.first?["include"] as? String, "Family-WEB")
      XCTAssertEqual(backend.mutations, ["POST subscribe", "PUT subscribe/status/81", "PUT subscribe", "POST subscribe/search/81"])
      XCTAssertFalse(service.needsFilterGroupDeletedNotice(for: request.key))
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0)
      XCTAssertEqual(service.trialState(of: try XCTUnwrap(backend.subscribe(81))), .active)
      XCTAssertTrue(service.canCancelTrial)
      XCTAssertThrowsError(try service.saveRule(EpisodeTrialRule()))
      let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
      XCTAssertFalse(proxy.createdSessionScope)
      XCTAssertTrue(backend.authorized("GET subscribe", as: "admin"))
      let cancelled = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(cancelled, .pending)
      backend.finishSearch(submitted: false)
      _ = await service.refresh(request)
      XCTAssertTrue(backend.mutations.contains("DELETE subscribe/81"))
      XCTAssertTrue(backend.mutations.contains { $0.hasSuffix("/cancel") })
      for request in backend.mutations {
        XCTAssertTrue(backend.authorized(request, as: "fixture"), request)
        XCTAssertFalse(backend.authorized(request, as: "admin"), request)
      }
      XCTAssertNotNil(backend.subscribe(70))
      XCTAssertFalse(proxy.createdSessionScope)
    }
  }

  func testAllFourSharedReadsLeaveAdministratorScopeClosed() async throws {
    try await withFamily { manager, _, request in
      let api = manager.current
      let proxy = try XCTUnwrap(api.adminSessionProxy)
      let index = manager.store.index
      let admin = try XCTUnwrap(index.accounts.first(where: \.isAdministrator))
      let stored = try XCTUnwrap(manager.store.readAccount(admin))
      let lookup = EpisodeTrialLookup(api)
      let pool = PlaybackServerPool(apiService: api)
      defer { pool.tearDown() }
      _ = try await pool.catalog()
      let evidence = try await proxy.supplement(
        ExternalEvidenceRequest(tmdbID: 91, candidates: []), directory: TmdbLookupStore.shared,
        deadline: ContinuousClock.now)
      XCTAssertEqual(evidence.locale, "zh-CN")
      _ = try await lookup.enabledClients()
      _ = try await lookup.conflict(for: request, excluding: [])
      for action in ["GET system/setting/MediaServers", "GET system/env", "GET download/clients", "GET subscribe"] {
        XCTAssertTrue(backend.authorized(action, as: "admin"), action)
        XCTAssertFalse(backend.authorized(action, as: "fixture"), action)
      }
      XCTAssertFalse(proxy.createdSessionScope)
      XCTAssertEqual(manager.store.index, index)
      let restored = try XCTUnwrap(manager.store.readAccount(admin))
      XCTAssertEqual(restored.state.token, stored.state.token)
      XCTAssertEqual(restored.state.ownership, stored.state.ownership)
      XCTAssertTrue(backend.mutations.isEmpty)
    }
  }

  func testMemberReadsOnlyGlobalGroupsWithAdminCredentials() async throws {
    let group = EpisodeTrialFilterProvisioning.groupName
    backend.seedRuleGroup(name: group, ruleString: "custom", mediaType: nil)
    backend.setFilterGroups(inherited: nil, global: ["中字"])
    try await withFamily { _, service, request in
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      XCTAssertEqual(backend.searched.first?["filter_groups"] as? [String], ["中字", group])
      XCTAssertTrue(backend.authorized("GET rule/groups", as: "fixture"))
      XCTAssertTrue(backend.authorized("GET system/setting/SubscribeFilterRuleGroups", as: "admin"))
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0)
    }
  }

  func testMemberWithoutPermissionVersionOrLoginDoesNotCreateOrSearch() async throws {
    for (permission, version, admin, message) in [
      (false, "v3.3.5", true, "订阅权限"), (true, "v3.3.1", true, "v3.3.2"), (true, "v3.3.5", false, "管理员"),
    ] {
      try await withFamily(canSubscribe: permission, version: version, hasAdmin: admin) { manager, service, request in
        let reason = try XCTUnwrap(service.unavailableReason)
        XCTAssertTrue(reason.contains(message))
        let result = await service.start(request)
        XCTAssertEqual(result, .unavailable(reason))
        XCTAssertEqual(backend.requestCount, 0)
        if !permission || version == "v3.3.1" {
          let current = manager.current.backendVersion
          XCTAssertThrowsError(try MutationRequirement.episodeTrial.validate(from: current, to: current, user: manager.current.currentUser))
        }
      }
    }
  }

  func testMemberSwitchBackFinishesTheOriginalBatchOnce() async throws {
    try await withFamily { manager, service, request in
      let member = try XCTUnwrap(manager.recordID)
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      let old = manager.current
      XCTAssertTrue(manager.activateAccount(admin.id))
      XCTAssertFalse(old.isValid)
      XCTAssertTrue(manager.activateAccount(member))
      await manager.current.verifyAccount(.startup)
      let resumed = EpisodeTrialService(api: manager.current, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      XCTAssertEqual(resumed.credentials.first?.batchID, FakeMoviePilot.batchID)
      backend.finishSearch(submitted: false)
      let finished = await resumed.refresh(request)
      XCTAssertEqual(finished, .concluded(.noEligibleResource))
      XCTAssertEqual(backend.searched.count, 1)
      XCTAssertTrue(backend.authorized("DELETE subscribe/81", as: "fixture"))
    }
  }

  func testSharedReceiptSurvivesFailedTransferCheckWhenStartingAgain() async throws {
    backend.addDownload(hash: "shared", progress: 26)
    try await withFamily { _, service, request in
      _ = await service.start(request)
      backend.finishDownload("shared")
      backend.clearDownloadHistory()
      backend.failTransferHistory(true)
      let repeated = await service.start(request)
      XCTAssertEqual(repeated, .submissionUnconfirmed)
      XCTAssertTrue(service.followedDownloads.contains(request.key))
      XCTAssertTrue(backend.mutations.isEmpty)
      await service.waitForNudgesForTesting()
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testSharedHashDoesNotChooseAnArbitraryDownloader() async throws {
    backend.addDownload(hash: "shared", progress: 11)
    backend.addOtherDownload(hash: "shared", seasonEpisode: "S02 E05")
    try await withFamily { _, service, request in
      let first = await service.start(request)
      XCTAssertEqual(first, .downloading(progress: nil))
      backend.finishDownload("shared")
      let remaining = await service.refresh(request)
      XCTAssertEqual(remaining, .downloading(progress: 30))
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
      XCTAssertTrue(backend.mutations.isEmpty)
    }
  }

  func testSharedDownloadUsesAdminThroughRestartAndNeverUsesEmptyPersonalList() async throws {
    backend.addDownload(hash: "shared", progress: 27)
    try await withFamily { manager, service, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .downloading(progress: 27))
      let api = manager.current
      let proxy = try XCTUnwrap(api.adminSessionProxy)
      service.tearDown()
      let resumed = EpisodeTrialService(api: api, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      XCTAssertTrue(resumed.followedDownloads.contains(request.key))
      backend.clearDownloadHistory()
      let next = await resumed.refresh(request)
      XCTAssertEqual(next, .downloading(progress: 27))
      XCTAssertFalse(backend.authorized("GET download", as: "fixture"))
      for request in ["GET download", "GET download/clients", "GET history/download", "GET transfer/queue"] {
        XCTAssertTrue(backend.authorized(request, as: "admin"), request)
      }
      XCTAssertFalse(proxy.createdSessionScope)
      backend.finishDownload("shared")
      _ = await resumed.refresh(request)
      await resumed.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"])
      XCTAssertTrue(backend.authorized("GET system/runscheduler", as: "admin"))
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      XCTAssertTrue(manager.removeAccount(admin))
      _ = await resumed.refresh(request)
      XCTAssertFalse(resumed.followedDownloads.contains(request.key))
      XCTAssertTrue(backend.mutations.isEmpty)
    }
  }

  func testTemporaryVersionFailurePreservesOwnedDownloadWithoutAlert() async throws {
    backend.addDownload(hash: "shared", progress: 27)
    try await withFamily { manager, service, request in
      let root = ContentViewModel(manager: manager)
      _ = await service.start(request)
      let api = manager.current
      try manager.acceptBaseSettings(nil, from: api, credential: api.session.credentialID,
        failure: VerificationFailure(reason: .timeout, underlying: URLError(.timedOut)))
      let before = backend.requestLog
      _ = await service.refresh(request)
      XCTAssertEqual(backend.requestLog, before)
      XCTAssertTrue(service.followedDownloads.contains(request.key))
      XCTAssertFalse(root.trialTrackingStopped)
      backend.clearDownloadHistory()
      backend.setProgress("shared", 68)
      try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.5"),
        from: api, credential: api.session.credentialID)
      let progress = await service.refresh(request)
      XCTAssertEqual(progress, .downloading(progress: 68))
      XCTAssertFalse(root.trialTrackingStopped)
    }
  }

  func testMoviePilotOutageKeepsDownloadPastLastAutomaticLoginAttempt() async throws {
    backend.addDownload(hash: "shared", progress: 27)
    try await withFamily { manager, service, request in
      let root = ContentViewModel(manager: manager)
      let initial = await service.start(request)
      XCTAssertEqual(initial, .downloading(progress: 27))
      await service.waitForNudgesForTesting()
      let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
      let clock = ClockBox()
      proxy.setVerificationTimingForTesting(delays: [0], now: { clock.now })
      let reads = backend.requestLog.filter { $0 == "GET user/current" }.count
      backend.setOffline(true)
      proxy.resume()
      await proxy.prepare()
      try await waitUntil {
        self.backend.requestLog.filter { $0 == "GET user/current" }.count >= reads + 5
          && !proxy.verificationPendingForTesting
      }
      XCTAssertEqual(proxy.status, .unavailable)
      let offlineRequests = backend.requestLog
      for _ in 0..<2 { _ = await service.refresh(request) }
      XCTAssertEqual(backend.requestLog, offlineRequests)
      XCTAssertTrue(service.followedDownloads.contains(request.key))
      XCTAssertFalse(root.trialTrackingStopped)

      backend.clearDownloadHistory()
      backend.setProgress("shared", 68)
      backend.setOffline(false)
      clock.advance(by: 120)
      await manager.current.verifyAccount(.foreground)
      await proxy.prepare()
      let resumed = await service.refresh(request)
      XCTAssertEqual(resumed, .downloading(progress: 68))
      XCTAssertTrue(backend.mutations.isEmpty)
      XCTAssertFalse(root.trialTrackingStopped)
    }
  }

  func testAdminRemovalEndsLocalTrackingOnceAndDoesNotTouchDownload() async throws {
    backend.addDownload(hash: "shared", progress: 27)
    try await withFamily { manager, service, request in
      let root = ContentViewModel(manager: manager)
      let started = await service.start(request)
      XCTAssertEqual(started, .downloading(progress: 27))
      await service.waitForNudgesForTesting()
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      let before = backend.requestLog
      XCTAssertTrue(manager.removeAccount(admin))
      XCTAssertTrue(root.trialTrackingStopped)
      root.trialTrackingStopped = false
      XCTAssertFalse(service.snapshot(key: request.key, seasonKey: request.seasonKey).isInProgress)
      XCTAssertTrue(service.followedDownloads.isEmpty)
      _ = await service.refresh(request)
      XCTAssertFalse(root.trialTrackingStopped)
      service.tearDown()

      let reopened = EpisodeTrialService(api: manager.current, sleep: ScriptedSleeper().sleep) { _, _ in
        XCTFail("跟踪已结束，不再轮询入库")
        return .notOnServer
      }
      defer { reopened.tearDown() }
      XCTAssertTrue(reopened.followedDownloads.isEmpty)
      _ = await reopened.refresh(request)
      XCTAssertFalse(root.trialTrackingStopped)
      XCTAssertEqual(backend.requestLog, before)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testSwitchingBackAfterAdminRemovalEndsTrackingBeforeOpeningDetails() async throws {
    for shared in [false, true] {
      backend.reset()
      try await withFamily { manager, service, request in
        let root = ContentViewModel(manager: manager)
        let member = try XCTUnwrap(manager.recordID)
        let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
        if shared { backend.addDownload(hash: "shared", progress: 27) }
        _ = await service.start(request)
        if !shared {
          backend.finishSearch(submitted: true)
          _ = await service.refresh(request)
        }
        XCTAssertTrue(service.followedDownloads.contains(request.key))
        await service.waitForNudgesForTesting()
        let writes = backend.mutations
        XCTAssertTrue(manager.activateAccount(admin.id))
        XCTAssertTrue(manager.removeAccount(admin))
        XCTAssertFalse(root.trialTrackingStopped)
        XCTAssertTrue(manager.activateAccount(member))
        let api = manager.current
        // 分区可能先于登录核实打开，也可能在核实完成后才创建。
        if !shared { _ = api.sessionScope.episodeTrial }
        await api.verifyAccount(.startup)
        let restored = api.sessionScope.episodeTrial
        XCTAssertEqual(api.adminSessionProxy?.status, .absent)
        XCTAssertFalse(restored.snapshot(key: request.key, seasonKey: request.seasonKey).isInProgress)
        XCTAssertTrue(restored.followedDownloads.isEmpty)
        XCTAssertTrue(root.trialTrackingStopped)
        root.trialTrackingStopped = false
        api.resetTrial()
        XCTAssertTrue(api.sessionScope.episodeTrial.followedDownloads.isEmpty)
        await api.sessionScope.episodeTrial.prepareAvailability()
        XCTAssertFalse(root.trialTrackingStopped)
        XCTAssertEqual(backend.mutations, writes)
        XCTAssertTrue(backend.scheduledJobs.isEmpty)
      }
    }
  }

  func testAdminRemovalDropsPassiveObservationWithoutAlert() async throws {
    backend.addDownload(hash: "shared", progress: 27)
    try await withFamily { manager, service, request in
      let root = ContentViewModel(manager: manager)
      _ = await service.refresh(request)
      XCTAssertTrue(service.followedDownloads.contains(request.key))
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      XCTAssertTrue(manager.removeAccount(admin))
      XCTAssertFalse(root.trialTrackingStopped)
      XCTAssertTrue(service.followedDownloads.isEmpty)
      XCTAssertTrue(backend.mutations.isEmpty)
    }
  }

  func testRemovingAdminDuringSearchStillCleansUpSubscriptionWithoutFollowingDownload() async throws {
    try await withFamily { manager, service, request in
      let root = ContentViewModel(manager: manager)
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      XCTAssertTrue(manager.removeAccount(admin))
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      XCTAssertTrue(backend.authorized("DELETE subscribe/81", as: "fixture"))
      XCTAssertFalse(backend.authorized("GET download", as: "fixture"))
      XCTAssertTrue(root.trialTrackingStopped)
      XCTAssertTrue(service.credentials.isEmpty)
      XCTAssertTrue(service.followedDownloads.isEmpty)
    }
  }

  func testAdministratorSignInDoesNotRestartEndedDownloadTracking() async throws {
    backend.addDownload(hash: "shared", progress: 27)
    try await withFamily { manager, service, request in
      let member = try XCTUnwrap(manager.recordID)
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      let login = try XCTUnwrap(manager.store.readAccount(admin))
      _ = await service.start(request)
      XCTAssertTrue(manager.removeAccount(admin))
      _ = await service.refresh(request)
      service.tearDown()
      backend.clearDownloadHistory()
      backend.setProgress("shared", 68)

      manager.replaceSession(baseURL: login.state.baseURL, token: login.state.token, currentUser: login.state.currentUser,
        username: login.username, password: login.password, persist: true, verifiedPermissions: true,
        check: AccountCheck(owner: .owner(String(repeating: "a", count: 32)),
          settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
      XCTAssertTrue(manager.activateAccount(member))
      await manager.current.verifyAccount(.startup)
      let resumed = EpisodeTrialService(api: manager.current, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      XCTAssertTrue(resumed.followedDownloads.isEmpty)
      let progress = await resumed.refresh(request)
      XCTAssertEqual(progress, .notStarted)
      XCTAssertFalse(resumed.snapshot(key: request.key, seasonKey: request.seasonKey).isInProgress)
      XCTAssertTrue(backend.mutations.isEmpty)
      XCTAssertFalse(backend.authorized("GET download", as: "fixture"))
    }
  }

  func testMemberViewingSharedProgressDoesNotNudgeAndFormalSubscriptionBlocksCreation() async throws {
    backend.addDownload(hash: "shared", progress: 31)
    try await withFamily { _, service, request in
      let found = await service.refresh(request)
      XCTAssertEqual(found, .downloading(progress: 31))
      backend.finishDownload("shared")
      _ = await service.refresh(request)
      await service.waitForNudgesForTesting()
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
    backend.reset()
    backend.addFormal(state: "S")
    try await withFamily { _, service, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .subscriptionPaused)
      XCTAssertTrue(backend.mutations.isEmpty)
    }
  }

  func testRemovingAdministratorDuringRuleReadStopsSearchButAllowsOwnerCleanup() async throws {
    backend.hold("GET rule/groups")
    try await withFamily { manager, service, request in
      let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
      let task = Task { await service.start(request) }
      try await waitUntil { backend.isHolding }
      XCTAssertTrue(manager.removeAccount(admin))
      backend.releaseHold()
      _ = await task.value
      XCTAssertEqual(backend.mutations, ["POST subscribe", "PUT subscribe/status/81"])
      let cancelled = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(cancelled, .done)
      XCTAssertTrue(backend.authorized("DELETE subscribe/81", as: "fixture"))
    }
  }

  // MARK: - 发起

  func testTrialCreatesPausesWritesRuleAndSearchesOnlyThisEpisode() async throws {
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertEqual(backend.mutations, [
        "POST subscribe", "PUT subscribe/status/81", "PUT subscribe", "POST subscribe/search/81",
      ])
      let created = try XCTUnwrap(backend.created.first)
      XCTAssertEqual(created["include"] as? String, "(?!)", "创建时拒绝所有资源")
      XCTAssertEqual(created["start_episode"] as? Int, 5)
      XCTAssertEqual(created["total_episode"] as? Int, 6)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(searched["start_episode"] as? Int, 5)
      XCTAssertEqual(searched["total_episode"] as? Int, 5, "补搜前总集数锁到目标集")
      XCTAssertEqual(searched["state"] as? String, "S")
      XCTAssertEqual(searched["include"] as? String, "WEB")
      XCTAssertEqual(created["best_version"] as? Int, 0, "普通订阅：按用户的搜索策略，不像洗版那样翻完所有站点才下载")
      XCTAssertEqual(searched["best_version"] as? Int, 0)
      XCTAssertEqual(searched["best_version_full"] as? Int, 0)
      XCTAssertEqual(service.credentials.count, 1)
      XCTAssertEqual(service.trialState(of: try XCTUnwrap(backend.subscribe(81))), .active)
    }
  }

  private func interruptTrialWrite(
    _ step: String,
    check: (APIService, EpisodeTrialService, UserDefaults, EpisodeTrialRequest) async throws -> Void
  ) async throws {
    backend.hold(step)
    try await withService { api, service, defaults, request in
      let manager = try XCTUnwrap(api.sessionManager)
      let user = try XCTUnwrap(api.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("renewed"))
      api.authenticationRetryDelaysForTesting = []
      let start = Task { await service.start(request) }
      try await waitUntil { backend.isHolding }
      manager.replaceSession(
        baseURL: api.baseURL, token: user.access_token, currentUser: user, username: "fixture", password: nil,
        persist: false, source: .renewal, check: AccountCheck(owner: .unavailable, settings: api.settings))
      backend.releaseHold()
      _ = await start.value
      XCTAssertTrue(manager.current === api)
      XCTAssertTrue(api.session.ownership.pending)
      XCTAssertEqual(backend.mutations.last, step)
      try await check(api, service, defaults, request)
    }
  }

  func testRejectedCreateDuringPendingRenewalRetiresOnlyTheRejectedMarker() async throws {
    backend.rejectCreate()
    try await interruptTrialWrite("POST subscribe") { api, service, defaults, _ in
      XCTAssertTrue(service.credentials.isEmpty)
      service.tearDown()
      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      XCTAssertTrue(resumed.credentials.isEmpty)
      XCTAssertEqual(backend.mutations, ["POST subscribe"])
    }
  }

  func testRejectedAndRedirectedSearchDuringPendingRenewalNeverReplay() async throws {
    let step = "POST subscribe/search/81"
    for redirected in [false, true] {
      backend.reset()
      if redirected { backend.redirectSearch(afterQueueing: false) } else { backend.rejectSearch() }
      try await interruptTrialWrite(step) { api, service, defaults, request in
        XCTAssertEqual(service.credentials.first?.subscriptionID, 81)
        service.tearDown()
        let sleeper = ScriptedSleeper(drive: [.proceed])
        let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
        defer { resumed.tearDown() }
        let stored = try XCTUnwrap(resumed.credentials.first)
        if redirected {
          XCTAssertEqual(stored.blockedWrite, .search)
        } else {
          XCTAssertEqual(stored.searchRejection, "MoviePilot 拒绝试看补搜")
        }
        XCTAssertEqual(sleeper.driveCount, 0)
        try api.fixtureManager.acceptProbe(
          from: api, credential: api.session.credentialID, user: api.currentUser,
          check: AccountCheck(owner: .denied(403), settings: api.settings))
        resumed.resumeIfVerified()
        try await waitUntil { sleeper.driveCount >= 2 || resumed.credentials.isEmpty }
        let result = await resumed.refresh(request)
        XCTAssertEqual(backend.mutations.filter { $0 == step }.count, 1)
        if redirected {
          XCTAssertEqual(resumed.credentials.first?.blockedWrite, .search)
          XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
        } else {
          XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
          XCTAssertEqual(result, .concluded(.searchIncomplete("MoviePilot 拒绝试看补搜")))
        }
      }
    }
  }

  func testAcceptedReceiptsSurvivePendingRenewalAndResumeWithoutAVisiblePage() async throws {
    for step in ["POST subscribe", "POST subscribe/search/81"] {
      backend.reset()
      backend.omitExecutionStatusOnSearch()
      try await interruptTrialWrite(step) { api, service, defaults, request in
        XCTAssertEqual(service.credentials.first?.subscriptionID, 81)
        let expectedBatch = step == "POST subscribe" ? nil : FakeMoviePilot.batchID
        XCTAssertEqual(service.credentials.first?.batchID, expectedBatch)
        service.tearDown()
        let sleeper = ScriptedSleeper(drive: [.proceed])
        let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
        defer { resumed.tearDown() }
        XCTAssertEqual(resumed.credentials.first?.subscriptionID, 81)
        XCTAssertEqual(resumed.credentials.first?.batchID, expectedBatch)
        XCTAssertEqual(sleeper.driveCount, 0)
        try api.fixtureManager.acceptProbe(
          from: api, credential: api.session.credentialID, user: api.currentUser,
          check: AccountCheck(owner: .denied(403), settings: api.settings))
        resumed.resumeIfVerified()
        try await waitUntil { sleeper.driveCount >= 2 }
        XCTAssertEqual(resumed.credentials.first?.batchID, FakeMoviePilot.batchID)
        XCTAssertEqual(backend.created.count, 1)
        XCTAssertEqual(backend.searched.count, 1)
      }
    }
  }

  func testSearchBatchComesFromTheSearchReplyAlone() async throws {
    // 订阅行上还没有执行状态时，按补搜回复认下这次批次，不再补搜第二次。
    backend.omitExecutionStatusOnSearch()
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      _ = await service.refresh(request)
      XCTAssertEqual(backend.searched.count, 1, "认下了批次，不重复补搜")
    }
  }

  func testSearchReplyWithOnlyBatchIDsIsStillAccepted() async throws {
    // 回复没填 `batch_id`、`batch_ids` 里只有一个批次时也认。
    backend.omitExecutionStatusOnSearch()
    backend.omitBatchIDOnSearch()
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      _ = await service.refresh(request)
      XCTAssertEqual(backend.searched.count, 1, "认下了批次，不重复补搜")
    }
  }

  func testSearchWithoutDownloadDeletesTrialAndAllowsStartingAgain() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: false)
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .concluded(.noEligibleResource))
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      XCTAssertTrue(service.credentials.isEmpty)

      let again = await service.start(request)
      XCTAssertEqual(again, .searching)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 2)
    }
  }

  func testUnfinishedSearchesExplainHowTheyEnded() async throws {
    for (state, expected) in [
      ("failed", EpisodeTrialProgress.concluded(.searchIncomplete("MoviePilot 没有完成本次试看搜索，可以重新试看"))),
      ("skipped", .concluded(.searchIncomplete("MoviePilot 跳过了本次试看搜索，可以重新试看"))),
    ] {
      backend.reset()
      try await withService { _, service, _, request in
        _ = await service.start(request)
        backend.settleBatch(state)
        let ended = await service.refresh(request)
        XCTAssertEqual(ended, expected, state)
        XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81", state)
      }
    }
  }

  func testStartingDuringPagePollIgnoresEarlierIdleResultForTiming() async throws {
    try await withService { _, service, _, request in
      var samples = [EpisodeTrialTiming.Sample]()
      service.timing.report = { samples.append($0) }
      backend.hold("GET history/download")
      let page = Task { await service.poll(request) }
      defer { page.cancel() }
      try await waitUntil { self.backend.isHolding }
      let start = Task { await service.start(request) }
      try await waitUntil { samples.contains { $0.step == .authorized } }
      backend.releaseHold()
      _ = await start.value
      backend.finishSearch(submitted: true, seasonEpisode: "S02")
      _ = await service.refresh(request)
      let steps = samples.map(\.step)
      XCTAssertFalse(steps.contains(.stopped))
      XCTAssertTrue(steps.contains(.created))
      XCTAssertTrue(steps.contains(.resource))
      XCTAssertEqual(steps.prefix(4), [.start, .authorized, .libraryLookup, .historyLookup])
      XCTAssertEqual(Set(samples.map(\.id)).count, 1)
    }
  }

  func testAppendedEpisodeUsesOnlyItsOwnProgress() async throws {
    let sleeper = ScriptedSleeper(polls: [.run {
      FakeMoviePilot.shared.finishSearch(submitted: true, seasonEpisode: "S02", selectedFiles: [[0, 1]])
      FakeMoviePilot.shared.setProgress("target-hash", 63.5)
    }, .suspend])
    try await withService(sleep: sleeper.sleep) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      backend.enableSeasonPacks(true)
      backend.reportFileProgress(2430)
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(snapshot.progress, .downloadingResource(progress: 27))
      XCTAssertTrue(snapshot.hasEpisodeProgress)
      XCTAssertNil(snapshot.downloadEstimate)
      XCTAssertEqual(service.streamOffer(request.key)?.target.episode, request.target.episodeNumber)
      XCTAssertNotNil(snapshot.streamID)
    }
  }

  func testEpisodeProgressSurvivesPendingAndPausesETAWhileStalled() async throws {
    let clock = ClockBox()
    let gate = OSAllocatedUnfairLock(initialState: (permits: 0, waiting: [CheckedContinuation<Void, Never>]()))
    @Sendable func waitNextPoll() async {
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          let ready = gate.withLock { state -> Bool in
            if state.permits > 0 {
              state.permits -= 1
              return true
            }
            state.waiting.append(continuation)
            return false
          }
          if ready { continuation.resume() }
        }
      } onCancel: {
        let pending = gate.withLock { state -> [CheckedContinuation<Void, Never>] in
          defer { state.waiting.removeAll() }
          return state.waiting
        }
        for continuation in pending { continuation.resume() }
      }
    }
    func releaseNextPoll() {
      let continuation = gate.withLock { state -> CheckedContinuation<Void, Never>? in
        if !state.waiting.isEmpty { return state.waiting.removeFirst() }
        state.permits += 1
        return nil
      }
      continuation?.resume()
    }
    let sleeper = ScriptedSleeper(polls: [
      .run {
        FakeMoviePilot.shared.finishSearch(submitted: true, seasonEpisode: "S02", selectedFiles: [[0, 1]])
        FakeMoviePilot.shared.setProgress("target-hash", 63.5)
      },
      .run(waitNextPoll), .run(waitNextPoll), .run(waitNextPoll), .run(waitNextPoll), .run(waitNextPoll), .suspend,
    ])
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      backend.enableSeasonPacks(true)
      backend.setTrialStatusOverride([
        "state": "waiting", "reason": "sampling", "retry_after_s": 2,
        "source_id": "fixture-src", "size_bytes": 9000, "completed_bytes": 1800,
      ])
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.snapshot(key: request.key, seasonKey: request.seasonKey).hasEpisodeProgress }
      XCTAssertEqual(service.snapshot(key: request.key, seasonKey: request.seasonKey).progress,
        .downloadingResource(progress: 20))

      @MainActor func pollStatus(_ payload: [String: Any], advance seconds: TimeInterval) async throws {
        let before = backend.requestLog.filter { $0 == "POST plugin/TrialStream/status" }.count
        clock.advance(by: seconds)
        backend.setTrialStatusOverride(payload)
        releaseNextPoll()
        try await waitUntil { self.backend.requestLog.filter { $0 == "POST plugin/TrialStream/status" }.count > before }
        try await Task.sleep(for: .milliseconds(50))
      }

      try await pollStatus([
        "state": "waiting", "reason": "sampling", "retry_after_s": 2,
        "source_id": "fixture-src", "size_bytes": 9000, "completed_bytes": 4500,
      ], advance: 35)
      XCTAssertEqual(service.snapshot(key: request.key, seasonKey: request.seasonKey).progress,
        .downloadingResource(progress: 50, remainingSeconds: 59))

      // 瞬时 pending 不带本集进度时，不闪烁成空进度也不清掉已有估算样本。
      try await pollStatus(["state": "waiting", "reason": "pending", "retry_after_s": 2], advance: 5)
      XCTAssertEqual(service.snapshot(key: request.key, seasonKey: request.seasonKey).progress,
        .downloadingResource(progress: 50, remainingSeconds: 59))

      // 停滞时保留进度并隐藏预计剩余时间，同时记录停顿区间。
      try await pollStatus([
        "state": "waiting", "reason": "stalled", "retry_after_s": 2,
        "source_id": "fixture-src", "size_bytes": 9000, "completed_bytes": 4500,
      ], advance: 5)
      XCTAssertEqual(service.snapshot(key: request.key, seasonKey: request.seasonKey).progress,
        .downloadingResource(progress: 50, remainingSeconds: nil))

      try await pollStatus([
        "state": "waiting", "reason": "stalled", "retry_after_s": 2,
        "source_id": "fixture-src", "size_bytes": 9000, "completed_bytes": 4500,
      ], advance: 20)
      XCTAssertEqual(service.snapshot(key: request.key, seasonKey: request.seasonKey).progress,
        .downloadingResource(progress: 50, remainingSeconds: nil))

      // 恢复下载后扣除停顿 30 秒，直接按实际活跃下载 40 秒推算剩余时间。
      try await pollStatus([
        "state": "waiting", "reason": "buffering", "retry_after_s": 2,
        "source_id": "fixture-src", "size_bytes": 9000, "completed_bytes": 5400,
      ], advance: 5)
      XCTAssertEqual(service.snapshot(key: request.key, seasonKey: request.seasonKey).progress,
        .downloadingResource(progress: 60, remainingSeconds: 40))
    }
  }

  func testAppendWithoutFileProgressDoesNotShowCombinedPercentage() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02", selectedFiles: [[0, 0], [4, 4]])
      backend.setProgress("target-hash", 50)
      _ = await service.refresh(request)
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(snapshot.progress, .downloadingResource(progress: nil))
      XCTAssertNil(snapshot.streamID)
    }
  }

  func testSeasonPackOffersOnlyTheRequestedEpisodeWithPluginSupport() async throws {
    let sleeper = ScriptedSleeper(polls: [.run {
      FakeMoviePilot.shared.finishSearch(submitted: true, seasonEpisode: "S02 E01-E24")
    }, .suspend])
    try await withService(sleep: sleeper.sleep) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.progress[request.key]?.stage == .download }
      guard case .downloadingResource = service.progress[request.key] else { return XCTFail("应识别为季包") }
      XCTAssertFalse(backend.requestLog.contains("POST plugin/TrialStream/status"))
      backend.enableSeasonPacks(true)
      await service.detectStreaming(refreshVersion: true)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      XCTAssertEqual(offer.target.episode, 5)
      XCTAssertEqual(offer.target.history_id, 2)
      XCTAssertEqual(offer.target.subscription_id, 81)
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertTrue(snapshot.canStreamEarly)
      XCTAssertTrue(EpisodeEntry.inProgressMessage(snapshot).contains("边下边播"))
      let item = EpisodeEntry(availability: .notOnServer, isCheckingAvailability: false,
        trial: snapshot, trialBlock: nil, canCancelTrial: true)
      XCTAssertEqual(item.primaryAction, .stream(offer.id))
      XCTAssertEqual(item.playPauseAction, .stream(offer.id))
      XCTAssertTrue(item.panel.buttons.contains(.stream(offer.id)))
      XCTAssertTrue(service.beginStreaming(offer))
      let lease = try await TrialStreamClient.open(api, offer: offer)
      XCTAssertEqual(lease.stream.size, 9000)
      backend.enableSeasonPacks(false)
      await service.detectStreaming()
      XCTAssertNil(service.streamOffer(request.key))
      XCTAssertTrue(service.isOpening(offer))
      service.endStreaming(offer, failed: false)
      XCTAssertFalse(service.beginStreaming(offer))
    }
  }

  func testTimingFollowsForegroundTrialOnlyAndDoesNotCountPollsTwice() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      var samples = [EpisodeTrialTiming.Sample]()
      service.timing.report = { samples.append($0) }
      _ = await service.refresh(request)
      XCTAssertTrue(samples.isEmpty)
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      _ = await service.refresh(request)
      backend.moveToQueue("target-hash")
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      _ = await service.refresh(request)
      library.value = .playable(server: "测试媒体库")
      _ = await service.refresh(request)
      let phases = samples.map(\.step)
      XCTAssertEqual(phases.first, .start)
      XCTAssertTrue(phases.contains(.searchSubmitted))
      XCTAssertTrue(phases.contains(.newReceipt))
      XCTAssertTrue(phases.contains(.downloading))
      XCTAssertTrue(phases.contains(.transferred))
      XCTAssertEqual(phases.last, .ready)
      XCTAssertEqual(Set(phases).count, phases.count)
      XCTAssertEqual(Set(samples.map(\.id)).count, 1)
      XCTAssertEqual(samples.map(\.elapsed), samples.map(\.elapsed).sorted())
    }
  }

  func testLegacyReceiptHasNoHistoryIdentity() throws {
    typealias Receipt = EpisodeTrialService.DownloadReceipt
    let legacy = try JSONDecoder().decode(Receipt.self, from: Data(#"{"hash":"existing"}"#.utf8))
    XCTAssertNil(legacy.historyID)
    for id in [-1, 0, 2] {
      let data = Data("{\"id\":\(id),\"download_hash\":\"abc\"}".utf8)
      let record = try JSONDecoder().decode(EpisodeTrialHistoryRecord.self, from: data)
      let saved = try JSONEncoder().encode(XCTUnwrap(Receipt(record)))
      let restored = try JSONDecoder().decode(Receipt.self, from: saved)
      XCTAssertEqual(restored.historyID, id > 0 ? id : nil)
    }
  }

  func testSubmittedDownloadIsFollowedAfterTrialIsDeleted() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81", "搜索结束就删订阅，不等入库")
      XCTAssertTrue(service.credentials.isEmpty)

      backend.moveToQueue("target-hash")
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)

      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)

      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
    }
  }

  func testImportedTrialIsRememberedForOneSubscribeReminderPerSeasonAcrossRestarts() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { api, service, defaults, request in
      @MainActor func reminds(_ service: EpisodeTrialService, _ key: String? = nil) -> Bool {
        service.remindsSubscription(episodeKey: key ?? request.key, seasonKey: request.seasonKey)
      }
      XCTAssertFalse(reminds(service), "没试看过的集不提醒")
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      XCTAssertTrue(reminds(service), "提交下载后就记下，入库后没打开过详情页就直接播也会提醒")
      backend.organize("target-hash", succeeded: true)
      _ = await service.refresh(request)
      library.value = .playable(server: "测试媒体库")
      _ = await service.refresh(request)
      XCTAssertTrue(service.followedDownloads.isEmpty)
      XCTAssertTrue(reminds(service))
      XCTAssertFalse(reminds(service, "\(request.seasonKey)-99"), "同一季里不是试看来的集不提醒")
      service.tearDown()

      let restarted = EpisodeTrialService(api: api, defaults: defaults) { _, _ in library.value }
      XCTAssertTrue(reminds(restarted), "重启后仍记得这一集是试看来的")
      restarted.finishSubscribeReminder(seasonKey: request.seasonKey)
      XCTAssertFalse(reminds(restarted))
      restarted.tearDown()

      let again = EpisodeTrialService(api: api, defaults: defaults) { _, _ in library.value }
      defer { again.tearDown() }
      XCTAssertFalse(reminds(again), "一季只提醒一次，重启后也不再提醒")
    }
  }

  func testEpisodeAlreadyInTheLibraryIsNotRememberedAsATrial() async throws {
    try await withService(library: .playable(server: "测试媒体库")) { _, service, _, request in
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      XCTAssertFalse(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testPendingAccountDoesNotShowOrConsumeTrialReminder() async throws {
    try await withService { api, service, _, request in
      @MainActor func reminds() -> Bool {
        service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey)
      }
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      XCTAssertTrue(reminds())

      let user = try XCTUnwrap(api.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("renewed"))
      api.authenticationRetryDelaysForTesting = []
      api.fixtureManager.replaceSession(
        baseURL: api.baseURL, token: user.access_token, currentUser: user, username: "fixture", password: nil,
        persist: false, source: .renewal, check: AccountCheck(owner: .unavailable, settings: api.settings))
      XCTAssertTrue(api.session.ownership.pending)
      XCTAssertFalse(reminds())
      service.finishSubscribeReminder(seasonKey: request.seasonKey)
      try api.fixtureManager.acceptProbe(
        from: api, credential: api.session.credentialID, user: api.currentUser,
        check: AccountCheck(owner: .denied(403), settings: api.settings))
      XCTAssertTrue(reminds(), "核对期间不能把本季标为已提醒")
    }
  }

  func testSubscribeReminderMigrationKeepsEpisodesAndNeverRemindsAgain() throws {
    func data(_ rows: [EpisodeTrialSubscribeReminder]) throws -> [String: Data] {
      [".reminders": try JSONEncoder().encode(rows)]
    }
    let merged = try EpisodeTrialService.mergeForMigration(
      source: data([.init(seasonKey: "1-1", episodeKeys: ["a"], isDone: true), .init(seasonKey: "2-1", episodeKeys: ["c"])]),
      target: data([.init(seasonKey: "1-1", episodeKeys: ["b"])]), returningFromUnsupported: false)
    let rows = try JSONDecoder().decode([EpisodeTrialSubscribeReminder].self, from: XCTUnwrap(merged[".reminders"]))
    XCTAssertEqual(rows, [
      .init(seasonKey: "2-1", episodeKeys: ["c"]), .init(seasonKey: "1-1", episodeKeys: ["a", "b"], isDone: true),
    ])

    let older = (0..<EpisodeTrialService.reminderLimit).map { EpisodeTrialSubscribeReminder(seasonKey: "old-\($0)") }
    let capped = try EpisodeTrialService.mergeForMigration(
      source: data(older), target: data(rows), returningFromUnsupported: false)
    let saved = try JSONDecoder().decode([EpisodeTrialSubscribeReminder].self, from: XCTUnwrap(capped[".reminders"]))
    XCTAssertEqual(saved, Array(older.dropFirst(rows.count)) + rows)
  }

  func testReadyEpisodeThatTheLibraryNoLongerHasStopsBeingPlayableAfterARecheck() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      _ = await service.refresh(request)
      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      @MainActor func entry() -> EpisodeEntry {
        EpisodeEntry(
          availability: .notOnServer, trial: service.snapshot(key: request.key, seasonKey: request.seasonKey),
          trialBlock: nil, canCancelTrial: true)
      }
      XCTAssertTrue(entry().isPlayable, "刚入库、详情页的播放状态还没重查时照样能直接播")

      // 重查途中才入库的不动：那次结果可能是入库前读的。
      service.libraryRechecked([request.key: .notOnServer], readyBeforeCheck: [])
      XCTAssertTrue(entry().isPlayable)

      // 重查前就已入库，这次读取失败：不知道还在不在，照样能播。
      let readyBefore = service.readyEpisodes(among: [request.key])
      XCTAssertEqual(readyBefore, [request.key])
      service.libraryRechecked([request.key: .failed("媒体服务器读取失败")], readyBeforeCheck: readyBefore)
      XCTAssertTrue(entry().isPlayable)
      for state in [MediaServerLibrary.IndexState.offline, .indexing] {
        service.libraryRechecked([request.key: .localIndexUnavailable(state)], readyBeforeCheck: readyBefore)
        XCTAssertEqual(service.progress[request.key], ready)
      }
      // 还在向 TMDB 核对：同样不知道，照样能播。
      service.libraryRechecked([request.key: .checking(server: "emby", files: 1)], readyBeforeCheck: readyBefore)
      XCTAssertTrue(entry().isPlayable)

      // 这次查到媒体服务器上确认没有了（文件被删）：不再显示能播，可以重新试看。
      service.libraryRechecked([request.key: .notOnServer], readyBeforeCheck: readyBefore)
      XCTAssertNil(service.progress[request.key])
      XCTAssertFalse(entry().isPlayable)
      XCTAssertNil(entry().cardStatus)
      XCTAssertTrue(entry().canStartTrial)

      // 页面再打开这一集时按服务器现状重新推导。
      library.value = .notOnServer
      let rederived = await service.refresh(request)
      XCTAssertEqual(rederived, .notStarted)
    }
  }

  func testReadyEpisodeThatIsOnlyAmongUnidentifiedFilesAfterARecheckIsNoLongerPlayable() async throws {
    // 入库后再查，没找到这一集、服务器上只剩认不出是哪一集的文件：和试看入口一样算没找到，不再显示能播，
    // 面板先说明这一集可能在那些文件里，再给「试看」。
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      let unmatched = EpisodeAvailability.unmatched(server: "测试媒体库")
      service.libraryRechecked(
        [request.key: unmatched], readyBeforeCheck: service.readyEpisodes(among: [request.key]))
      let entry = EpisodeEntry(
        availability: unmatched, trial: service.snapshot(key: request.key, seasonKey: request.seasonKey),
        trialBlock: nil, canCancelTrial: true)
      XCTAssertFalse(entry.isPlayable)
      XCTAssertEqual(entry.cardStatus, .attention)
      XCTAssertEqual(entry.panel.buttons, [.startTrial(isRetry: false), .recheck])
    }
  }

  func testReadyEpisodeThatIsOnlyFoundByNumbersAfterARecheckIsExplainedBeforePlaying() async throws {
    // 入库时确定是这一集，后来媒体服务器刷新元数据丢了 TMDB 单集编号，再查只按季号集号找到：以这次的结果为准，
    // 按下先打开面板说明可能不是这一集，不直接播。
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      let match = UncertainEpisodeMatch(season: 2, episode: 5, episodeGroup: nil, airDate: .matches)
      let uncertain = EpisodeAvailability.uncertain(server: "测试媒体库", match: match)
      service.libraryRechecked(
        [request.key: uncertain], readyBeforeCheck: service.readyEpisodes(among: [request.key]))
      let entry = EpisodeEntry(
        availability: uncertain, trial: service.snapshot(key: request.key, seasonKey: request.seasonKey),
        trialBlock: nil, canCancelTrial: true)
      XCTAssertFalse(entry.isPlayable)
      XCTAssertEqual(entry.primaryAction, .openPanel)
      XCTAssertEqual(entry.panel.message, match.message(server: "测试媒体库"))
      XCTAssertEqual(entry.panel.buttons, [.play])
    }
  }

  func testEpisodeFoundOnlyByNumbersCountsAsInTheLibrary() async throws {
    // 入库后服务器上的文件没有 TMDB 单集编号，只按季号集号对上：入库这一步只看服务器上有没有文件，也算入库，但要标明。
    let library = LibraryBox()
    let match = UncertainEpisodeMatch(season: 1, episode: 5, episodeGroup: nil, airDate: .differs(server: "2025-01-01", moviePilot: "2025-01-04"))
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.moveToQueue("target-hash")
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)

      library.value = .uncertain(server: "测试媒体库", match: match)
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库", uncertain: match))
    }
  }

  func testOrganizationFailureEndsTheTrial() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      let failed = await service.refresh(request)
      XCTAssertEqual(failed, .concluded(.organizationFailed))

      let again = await service.start(request)
      XCTAssertEqual(again, .searching, "整理失败后可以重新试看")
    }
  }

  func testSubmittedDownloadWithoutRecordStopsTracking() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, recordsHistory: false)
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.untrackable)
      XCTAssertTrue(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testTransferBeyondFirstPageTriggersLocatedScanWithoutAnotherOrganization() async throws {
    let scans = LibraryScanRecorder()
    try await withService(libraryScan: { context, scope in scans.record(context, scope) }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      backend.prependTransferRecords(100)
      let state = await service.refresh(request)
      XCTAssertEqual(state, .waitingForLibrary)
      XCTAssertEqual(backend.transferPages, [1, 2])
      guard state == .waitingForLibrary else { return }
      try await waitUntil { scans.scopes.count == 1 }
      XCTAssertEqual(scans.scopes, [.located(.init(path: FakeMoviePilot.organizedPath, category: "国产剧"))])
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testIncompleteTransferPagesKeepOrganizingUntilHistoryRecovers() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.moveToQueue("target-hash")
      let queued = await service.refresh(request)
      XCTAssertEqual(queued, .organizing)
      backend.organize("target-hash", succeeded: true)
      backend.prependTransferRecords(100, failPage: 2)
      let partial = await service.refresh(request)
      XCTAssertEqual(partial, .organizing)
      backend.prependTransferRecords(500)
      let truncated = await service.refresh(request)
      XCTAssertEqual(truncated, .organizing)
      XCTAssertFalse(backend.transferPages.contains(6))
      backend.prependTransferRecords(100, omitTotal: true)
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .waitingForLibrary)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferOnSixthPageIsFoundOnNextPollWhileOrganizing() async throws {
    let scans = LibraryScanRecorder()
    try await withService(libraryScan: { context, scope in scans.record(context, scope) }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.moveToQueue("target-hash")
      let queued = await service.refresh(request)
      XCTAssertEqual(queued, .organizing)
      backend.organize("target-hash", succeeded: true)
      backend.prependTransferRecords(500, omitTotal: true)
      let partial = await service.refresh(request)
      XCTAssertEqual(partial, .organizing)
      XCTAssertFalse(backend.transferPages.contains(6))
      let found = await service.refresh(request)
      XCTAssertEqual(found, .waitingForLibrary)
      XCTAssertTrue(backend.transferPages.contains(6))
      guard found == .waitingForLibrary else { return }
      try await waitUntil { scans.scopes.count == 1 }
      XCTAssertEqual(scans.scopes, [.located(.init(path: FakeMoviePilot.organizedPath, category: "国产剧"))])
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testMissingDownloadExpiresAcrossLargeUnfilteredHistoryScans() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      backend.prependTransferRecords(501, unfilteredOnly: true)
      let partial = await service.refresh(request)
      XCTAssertEqual(partial, .submissionUnconfirmed)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
      let missing = await service.refresh(request)
      XCTAssertEqual(missing, .waitingForOrganization)
      clock.advance(by: EpisodeTrialService.missingDownloadLimit)
      var current = await service.refresh(request)
      if current != EpisodeTrialService.downloadGone { current = await service.refresh(request) }
      XCTAssertEqual(current, EpisodeTrialService.downloadGone)
      XCTAssertFalse(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
    }
  }

  func testDeletedTrialEndsAfterLargeUnfilteredHistoryIsRead() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      backend.prependTransferRecords(501, unfilteredOnly: true)
      await service.downloadTaskDeleted(hash: "target-hash", downloader: "fixture-client")
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
      let deleted = await service.refresh(request)
      XCTAssertEqual(deleted, EpisodeTrialService.downloadDeleted)
      XCTAssertFalse(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferMovesIntoAlreadyReadPagesWithoutTotal() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      backend.prependTransferRecords(500, omitTotal: true, unfilteredOnly: true)
      await service.downloadTaskDeleted(hash: "target-hash", downloader: "fixture-client")
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)

      // 首页没变。删除中间两页后，目标从第六页移到了第三页，直接读第六页会误判用户删除。
      backend.prependTransferRecords(300, omitTotal: true, unfilteredOnly: true)
      var current = await service.refresh(request)
      XCTAssertNotEqual(current, EpisodeTrialService.downloadDeleted)
      if current != .waitingForLibrary { current = await service.refresh(request) }
      XCTAssertEqual(current, .waitingForLibrary)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferFailureBeyondTwoPollsIsRecheckedAfterTheQueue() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      backend.prependTransferRecords(900, unfilteredOnly: true)
      for _ in 0..<2 {
        let partial = await service.refresh(request)
        XCTAssertEqual(partial, .submissionUnconfirmed)
      }
      let current = await service.refresh(request)
      XCTAssertEqual(current, .concluded(.organizationFailed))
      XCTAssertEqual(backend.transferPages.filter { $0 == 10 }.count, 2)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferFoundWhileNewerRecordsArriveBetweenPolls() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      for newCount in 0...2 {
        backend.prependTransferRecords(900, unfilteredOnly: true, newer: newCount)
        let current = await service.refresh(request)
        XCTAssertEqual(current, newCount == 2 ? .waitingForLibrary : .submissionUnconfirmed)
      }
      XCTAssertTrue(backend.transferPages.contains(10))
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferInsertionDuringPagingDoesNotHideLaterSuccess() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      backend.prependTransferRecords(700, unfilteredOnly: true, insertBeforeSecondPage: true)
      var result = await service.refresh(request)
      for _ in 0..<3 where result != .waitingForLibrary { result = await service.refresh(request) }
      XCTAssertEqual(result, .waitingForLibrary)
      XCTAssertTrue(backend.transferPages.contains(8))
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferInsertionDuringPagingPreservesConfirmedMissingTime() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      let missing = await service.refresh(request)
      XCTAssertEqual(missing, .waitingForOrganization)
      clock.advance(by: EpisodeTrialService.missingDownloadLimit - 60)
      backend.prependTransferRecords(250, unfilteredOnly: true, insertBeforeSecondPage: true)
      _ = await service.refresh(request)
      clock.advance(by: 60)
      var result = await service.refresh(request)
      for _ in 0..<2 where result != EpisodeTrialService.downloadGone { result = await service.refresh(request) }
      XCTAssertEqual(result, EpisodeTrialService.downloadGone)
    }
  }

  func testTransferFailureOnPartialLastPageIsRecheckedAfterBudgetRunsOut() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      backend.prependTransferRecords(420, unfilteredOnly: true, insertBeforeSecondPage: true)
      let partial = await service.refresh(request)
      XCTAssertEqual(partial, .submissionUnconfirmed, "第 5 页读到了失败，还需要核实新增的首条记录")
      let latest = await service.refresh(request)
      XCTAssertEqual(latest, .concluded(.organizationFailed))
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testResumedFailureDoesNotDependOnTheOlderPageAfterTheBoundary() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      backend.prependTransferRecords(420, unfilteredOnly: true, insertBeforeSecondPage: true, following: 100)
      let partial = await service.refresh(request)
      XCTAssertEqual(partial, .submissionUnconfirmed)

      // 新增两条后，旧边界跨到第六页。第五页已经重新读到失败，后面只有更早的记录。
      backend.prependTransferRecords(420, failPage: 6, unfilteredOnly: true, newer: 2, following: 100)
      let latest = await service.refresh(request)
      XCTAssertEqual(latest, .concluded(.organizationFailed))
      XCTAssertFalse(backend.transferPages.contains(6))
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testOlderFailureOnSecondTitlePageDoesNotHideNewerSuccessUnderAlias() async throws {
    let scans = LibraryScanRecorder()
    try await withService(libraryScan: { context, scope in scans.record(context, scope) }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      backend.prependTransferRecords(100)
      backend.addSuccessUnderAlias("target-hash")
      let result = await service.refresh(request)
      XCTAssertEqual(result, .waitingForLibrary)
      guard result == .waitingForLibrary else { return }
      try await waitUntil { scans.scopes.count == 1 }
      XCTAssertEqual(scans.scopes, [.located(.init(path: FakeMoviePilot.organizedPath, category: "国产剧"))])
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testGrowingHistoryStillConfirmsMissingDownloadAndExpires() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      for newCount in 0...3 {
        backend.prependTransferRecords(501, unfilteredOnly: true, newer: newCount)
        let current = await service.refresh(request)
        switch newCount {
        case 1:
          XCTAssertEqual(current, .waitingForOrganization)
          clock.advance(by: EpisodeTrialService.missingDownloadLimit)
        case 3: XCTAssertEqual(current, EpisodeTrialService.downloadGone)
        default: XCTAssertEqual(current, .submissionUnconfirmed)
        }
      }
      XCTAssertFalse(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
    }
  }

  func testTransferScanRealignsAcrossFullAndPartialNewPagesWithoutTotal() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      for newCount in [0, 101, 102] {
        backend.prependTransferRecords(900, omitTotal: true, unfilteredOnly: true, newer: newCount)
        let current = await service.refresh(request)
        XCTAssertEqual(current, newCount == 102 ? .waitingForLibrary : .submissionUnconfirmed)
      }
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
    }
  }

  func testTransferCompletingAtMissingDeadlineWinsOverDownloadGone() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      let missing = await service.refresh(request)
      XCTAssertEqual(missing, .waitingForOrganization)
      clock.advance(by: EpisodeTrialService.missingDownloadLimit)
      backend.prependTransferRecords(1, unfilteredOnly: true)
      backend.moveToQueue("target-hash")
      backend.organizeRightAfterNextHistoryRead("target-hash")
      let result = await service.refresh(request)
      XCTAssertEqual(result, .waitingForLibrary)
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
    }
  }

  func testVisibleTransferScanContinuesQuicklyUntilHistoryIsComplete() async throws {
    let sleeper = ScriptedSleeper(polls: [
      .run { FakeMoviePilot.shared.finishSearch(submitted: true) },
      .run {
        FakeMoviePilot.shared.finishDownload("target-hash")
        FakeMoviePilot.shared.prependTransferRecords(1500, unfilteredOnly: true)
      },
      .proceed, .proceed, .proceed, .proceed, .suspend,
    ])
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { sleeper.delays.count == 7 && backend.scheduledJobs == ["transfer"] }
      XCTAssertEqual(Array(sleeper.delays.dropFirst(2)), Array(repeating: .seconds(5), count: 5))
      XCTAssertEqual(service.progress[request.key], .waitingForOrganization)
    }
  }

  func testTransferScanDoesNotSpeedUpAfterQueueFailureOrInBackground() async throws {
    let sleeper = ScriptedSleeper(polls: [
      .run { FakeMoviePilot.shared.finishSearch(submitted: true) },
      .run {
        FakeMoviePilot.shared.finishDownload("target-hash")
        FakeMoviePilot.shared.prependTransferRecords(1500, unfilteredOnly: true)
        FakeMoviePilot.shared.failTransferQueue(true)
      },
      .run { FakeMoviePilot.shared.failTransferQueue(false) }, .suspend, .suspend,
    ])
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let page = try await openPage(service, request)
      _ = await service.start(request)
      try await waitUntil { sleeper.delays.count == 4 }
      XCTAssertEqual(service.progress[request.key], .submissionUnconfirmed)
      XCTAssertTrue(backend.scheduledJobs.isEmpty)
      page.cancel()
      await page.value
      try await waitUntil { sleeper.delays.count == 5 }
      XCTAssertEqual(Array(sleeper.delays.dropFirst(2)), [.seconds(60), .seconds(5), .seconds(60)])
    }
  }

  func testDownloadRecordBeyondTheFirstHistoryPageIsFound() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.pushHistoryToSecondPage()
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
    }
  }

  func testDownloadHandoffStopsOnTheFirstMatchingHistoryPage() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.fillFirstHistoryPage()
      let before = backend.requestLog.count

      let downloading = await service.refresh(request)

      XCTAssertEqual(downloading, .downloading(progress: 42))
      XCTAssertEqual(backend.requestLog.dropFirst(before).filter { $0 == "GET history/download" }.count, 1)
    }
  }

  func testDownloadBetweenDownloaderAndQueueKeepsBeingWatched() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.finishDownload("target-hash")
      let between = await service.refresh(request)
      XCTAssertEqual(between, .downloading(progress: nil), "下载器里还没看到过这个任务：宽限内按正在下载显示")
      try await waitUntil { backend.scheduledJobs == ["transfer"] }
      XCTAssertEqual(backend.scheduledJobs, ["transfer"], "可能已经下完，照常催一次整理")
      backend.moveToQueue("target-hash")
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)
    }
  }

  func testWhileDownloadingOnlyTheDownloaderIsAsked() async throws {
    // 下载中页面 3 秒刷新一次：知道是哪个下载器以后，还在下载时只查它，不查整理记录和整理队列。
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.setDownloadMetrics("target-hash")
      _ = await service.refresh(request)
      let before = backend.requestLog.count
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
      XCTAssertEqual(Array(backend.requestLog.dropFirst(before)), ["GET download"])

      backend.finishDownload("target-hash")
      let after = backend.requestLog.count
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForOrganization)
      XCTAssertTrue(
        backend.requestLog.dropFirst(after).contains("GET history/transfer"), "下载器里没有了才查整理记录")
    }
  }

  func testStartFindsDownloadOnARecentlyEnabledClient() async throws {
    try await withService { _, service, _, request in
      backend.addDownload(hash: "earlier-hash", progress: 10)
      backend.finishDownload("earlier-hash")
      let before = await service.refresh(request)
      XCTAssertEqual(before, .notStarted)

      backend.addOtherDownload(hash: "earlier-hash", seasonEpisode: "S02 E05")
      let after = await service.start(request)
      XCTAssertEqual(after, .downloading(progress: 30))
      XCTAssertTrue(backend.mutations.isEmpty, "找到本集的下载后无需新建订阅或补搜")
    }
  }

  func testSeasonPackPublishesStatusWhileDownloaderTypeIsPending() async throws {
    backend.setDownloaderType("transmission")
    try await withService { api, service, _, request in
      // 搜索期间就会去读下载器类型；这次没读成。
      backend.failDownloadClients(true)
      _ = await service.start(request)
      try await waitUntil { backend.requestLog.contains("GET download/clients") }
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash")
      backend.setLeftTime("target-hash", "5分0秒")
      let pending = await service.refresh(request)
      XCTAssertEqual(pending, .downloadingResource(progress: nil, speed: "1.0M/s"))
      XCTAssertNil(
        EpisodeEntry.trialIndicator(service.snapshot(key: request.key, seasonKey: request.seasonKey))?.fraction,
        "还不知道下载器口径时不画整包百分比")

      backend.failDownloadClients(false)
      _ = try await api.fetchEpisodeTrialDownloadClients()
      let withEstimate = await service.refresh(request)
      XCTAssertEqual(withEstimate, .downloadingResource(progress: 42, remainingSeconds: 300))
    }
  }

  func testQBittorrentKeepsEstimateWhenDownloadClientCacheExpires() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }, downloadClientsCacheClock: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash")
      _ = await service.refresh(request)

      clock.advance(by: 60)
      backend.setProgress("target-hash", 52)
      let estimated = await service.refresh(request)
      XCTAssertEqual(estimated, .downloadingResource(progress: 52, remainingSeconds: 288))

      backend.hold("GET download/clients")
      clock.advance(by: 10)
      backend.setProgress("target-hash", 54)
      let pending = await service.refresh(request)
      XCTAssertEqual(pending, .downloadingResource(progress: 54, remainingSeconds: 269))
      try await waitUntil { backend.isHolding }
      backend.releaseHold()
      _ = try await api.fetchEpisodeTrialDownloadClients()

      clock.advance(by: 10)
      backend.setProgress("target-hash", 56)
      let resumed = await service.refresh(request)
      XCTAssertEqual(resumed, .downloadingResource(progress: 56, remainingSeconds: 252))
    }
  }

  func testRTorrentKeepsSpeedWhenDownloadClientCacheExpiresAndUsesRefreshedType() async throws {
    let clock = ClockBox()
    backend.setDownloaderType("rtorrent")
    try await withService(now: { clock.now }, downloadClientsCacheClock: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash", speed: "1.5M")
      backend.setLeftTime("target-hash", "5分0秒")
      let first = await service.refresh(request)
      XCTAssertEqual(first, .downloadingResource(progress: nil, speed: "1.5M/s"))

      clock.advance(by: 61)
      backend.setDownloaderType("transmission")
      backend.hold("GET download/clients")
      let pending = await service.refresh(request)
      XCTAssertEqual(pending, .downloadingResource(progress: nil, speed: "1.5M/s"))
      try await waitUntil { backend.isHolding }
      backend.releaseHold()
      _ = try await api.fetchEpisodeTrialDownloadClients()

      let refreshed = await service.refresh(request)
      XCTAssertEqual(refreshed, .downloadingResource(progress: 42, remainingSeconds: 300))
    }
  }

  func testFinishedDownloadAsksMoviePilotToOrganizeRightAwayOnce() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      XCTAssertEqual(backend.scheduledJobs, [], "还在下载时不催整理")

      backend.finishDownload("target-hash")
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForOrganization)
      try await waitUntil { backend.scheduledJobs == ["transfer"] }

      _ = await service.refresh(request)
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(backend.scheduledJobs, ["transfer"], "每次试看只催一次，之后等定时整理")
    }
  }

  func testRemainingDownloadTimeIsEstimatedFromTheAverageSpeedNotMoviePilotsLeftTime() async throws {
    // MoviePilot 的 left_time 把整季包里没选的集也算进去、按这一刻的速度算，快下完时反而变长：不用它。
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.setDownloadMetrics("target-hash")
      backend.setLeftTime("target-hash", "3时0分0秒")
      let first = await service.refresh(request)
      XCTAssertEqual(first, .downloading(progress: 42), "第一次看到时只记下起点")

      clock.advance(by: 20)
      backend.setProgress("target-hash", 45)
      let early = await service.refresh(request)
      XCTAssertEqual(early, .downloading(progress: 45), "看了不到半分钟，先不估")

      clock.advance(by: 40)
      backend.setProgress("target-hash", 52)
      let estimated = await service.refresh(request)
      // 60 秒下了 10%，还剩 48%：288 秒。
      XCTAssertEqual(estimated, .downloading(progress: 52, remainingSeconds: 288))

      clock.advance(by: 60)
      backend.setProgress("target-hash", 30)
      let rechecked = await service.refresh(request)
      XCTAssertEqual(rechecked, .downloading(progress: 30), "进度倒退（下载器重新校验）时从这里重新算起")

      clock.advance(by: 60)
      backend.setProgress("target-hash", 40)
      let resumed = await service.refresh(request)
      // 从倒退那一刻算：60 秒下了 10%，还剩 60%：360 秒。
      XCTAssertEqual(resumed, .downloading(progress: 40, remainingSeconds: 360))
    }
  }

  func testOrganizedEpisodeAsksTheMediaServerToScanAndFallsBackToTheWholeLibrary() async throws {
    let scans = LibraryScanRecorder()
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      libraryScan: { context, scope in scans.record(context, scope) }, availability: { _, _ in library.value },
      now: { clock.now }
    ) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.moveToQueue("target-hash")
      _ = await service.refresh(request)
      XCTAssertTrue(scans.scopes.isEmpty, "整理好之前不叫媒体服务器")

      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      let located = LibraryScanRequest.located(
        TransferredFileLocation(path: FakeMoviePilot.organizedPath, category: "国产剧"))
      try await waitUntil { scans.scopes.count == 1 }
      XCTAssertEqual(scans.scopes, [located], "按整理记录里整理后的路径找媒体库，`dest_fileitem` 优先")
      XCTAssertEqual(scans.tmdbIDs, [91])

      clock.advance(by: EpisodeTrialService.libraryScanFallbackDelay - 1)
      _ = await service.refresh(request)
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(scans.scopes, [located], "还没到兜底的时候不再叫")

      clock.advance(by: 2)
      _ = await service.refresh(request)
      try await waitUntil { scans.scopes.count == 2 }
      XCTAssertEqual(scans.scopes, [located, .everything], "叫过还没入库，可能刷错了地方：每台刷新整个库")

      clock.advance(by: 600)
      _ = await service.refresh(request)
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(scans.scopes.count, 2, "整个库也只刷一次，之后等媒体服务器自己入库")
      XCTAssertEqual(backend.scheduledJobs, [], "直接进了整理队列，没有等整理这一步，不用催 MoviePilot")

      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
    }
  }

  func testOrganizedTrialStopsFollowingAConflictingFileWithoutDeclaringItReady() async throws {
    let scans = LibraryScanRecorder()
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      libraryScan: { context, scope in scans.record(context, scope) }, availability: { _, _ in library.value },
      now: { clock.now }
    ) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      try await waitUntil { scans.scopes.count == 1 }
      library.value = .uncertain(
        server: "测试媒体库", match: UncertainEpisodeMatch(
          season: 1, episode: 5, episodeGroup: nil, airDate: .unknown, identityConflict: true))
      let verifying = await service.refresh(request)
      XCTAssertEqual(verifying, .waitingForLibrary)
      clock.advance(by: EpisodeTrialService.libraryScanFallbackDelay + 1)
      let conflict = await service.refresh(request)
      XCTAssertEqual(conflict, .concluded(.libraryConflict))
      let state = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertFalse(state.isTracked)
      XCTAssertFalse(state.isInProgress)
      XCTAssertFalse(conflict.isReady)
      let entry = EpisodeEntry(availability: library.value, trial: state, trialBlock: nil)
      XCTAssertTrue(entry.panel.buttons.contains(.recheck))
      XCTAssertFalse(entry.canStartTrial)
      await service.waitForNudgesForTesting()
      XCTAssertEqual(scans.scopes.count, 1, "已查到冲突文件时不再请求整库扫描")

      library.value = .playable(server: "测试媒体库")
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .ready(server: "测试媒体库"))
    }
  }

  func testEpisodeThatLandsSoonNeedsNoWholeLibraryScan() async throws {
    let scans = LibraryScanRecorder()
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      libraryScan: { context, scope in scans.record(context, scope) }, availability: { _, _ in library.value },
      now: { clock.now }
    ) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true)
      _ = await service.refresh(request)
      try await waitUntil { scans.scopes.count == 1 }

      library.value = .playable(server: "测试媒体库")
      clock.advance(by: EpisodeTrialService.libraryScanFallbackDelay + 1)
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(scans.scopes.count, 1, "按位置刷新就入库了，不刷整个库")
    }
  }

  // MARK: - 别处已有的东西
  // MARK: - 别处已有的东西

  func testExistingSubscriptionIsShownAndNeverTouched() async throws {
    backend.addFormal(state: "S")
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .subscriptionPaused)
      XCTAssertEqual(backend.mutations, [])
    }
  }

  func testSameTitleWithADifferentIDFromTheSameSourceIsNotRelated() async throws {
    // 同名翻拍：编号来源相同、编号不同，明确是另一部剧，不挡试看。
    backend.addFormal(state: "R", mediaID: "999")
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertFalse(backend.mutations.contains { $0.hasSuffix("subscribe/70") }, "别人的订阅不碰")
    }
  }

  func testSameTitleAndYearWithAStaleIDFromTheSameSourceStillBlocks() async throws {
    // TMDB 合并重复条目后旧订阅留着旧编号：片名、年份都一样时仍当同一部剧，不再建第二条订阅。
    backend.addFormal(state: "R", mediaID: "999", year: "2024")
    let media = MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧", year: "2024")
    try await withService(media: media) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .unavailable("已有相关订阅，无法确认与当前季集使用同一套编号"))
      XCTAssertFalse(backend.mutations.contains("POST subscribe"))
    }
  }

  func testEmptyYearIsTreatedAsMissingWhenMatchingRelatedSubscriptions() async throws {
    // 后端给的年份是空字符串：同来源不同编号时不能当成“年份相同”挡住试看。
    backend.addFormal(state: "R", mediaID: "999", year: "")
    let media = MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧", year: "")
    try await withService(media: media) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
    }
  }

  func testEmptyYearDoesNotHideACrossSourceSubscriptionWithTheSameTitle() async throws {
    // 跨来源只能看片名和年份：一边年份是空字符串时按没有年份算，同名就挡住，免得重复下载。
    backend.addFormal(state: "R", mediaID: "12345", year: "")
    backend.setFormalSource("douban")
    let media = MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧", year: "2024")
    try await withService(media: media) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .unavailable("已有相关订阅，无法确认与当前季集使用同一套编号"))
      XCTAssertFalse(backend.mutations.contains("POST subscribe"))
    }
  }

  func testIMDbSearchSwitchedOffOverridesTheDefaultSubscriptionConfig() async throws {
    // MoviePilot 新建订阅时按默认订阅配置打开了 IMDb 搜索；试看规则里关着，就要写成关。
    backend.overrideOnCreate("search_imdbid", 1)
    try await withService(rule: EpisodeTrialRule(sites: [7], searchByIMDb: false, filterGroups: nil)) {
      _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertEqual(try XCTUnwrap(backend.searched.first)["search_imdbid"] as? Int, 0)
    }
  }

  func testAdministratorIdentifiesAnotherMembersTrialWithoutTakingItOver() async throws {
    let other = backend.addFormal(state: "S", marker: EpisodeTrialTemporarySubscription.makeMarker(at: Date()))
    try await withService { _, service, _, request in
      XCTAssertNil(service.trialState(of: other), "没有本机凭据，不算试看中")
      let start = await service.start(request)
      XCTAssertEqual(start, .unavailable("其他家人正在试看这一季，请到订阅列表查看，或切回发起账号处理"))
      XCTAssertEqual(backend.mutations, [], "别的设备的试看订阅不暂停、不删")
      let cancelled = await service.cancelTrial(subscriptionID: 70)
      XCTAssertEqual(cancelled, .failed)
    }
  }

  func testCreateReturningExistingSubscriptionLeavesItAlone() async throws {
    backend.returnExistingOnCreate(state: "R")
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .waitingForSubscription)
      XCTAssertEqual(backend.mutations, ["POST subscribe"], "拿回的已有订阅不暂停、不改、不补搜、不删")
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testCreateOutcomeDoesNotDependOnMessageWording() async throws {
    backend.setCreateMessage("已添加订阅")
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
    }
  }

  func testEpisodeAlreadyDownloadingIsShownInsteadOfCreating() async throws {
    backend.addDownload(hash: "earlier-hash", progress: 30)
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .downloading(progress: 30))
      XCTAssertFalse(backend.mutations.contains("POST subscribe"))
      XCTAssertTrue(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testOldEpisodeHistoryAndActiveSeasonPackDoNotBlockStartingATrial() async throws {
    backend.addDownload(hash: "season-pack", progress: 30, seasonEpisode: "S02 E01-E10")
    try await withService { _, service, _, request in
      let result = await service.start(request)
      XCTAssertEqual(result, .searching)
      XCTAssertEqual(backend.searched.last?["start_episode"] as? Int, 5)
    }
  }

  func testDownloadFromElsewhereSeenByOpeningThePanelIsOnlyShown() async throws {
    // 只是打开了单集面板，看到的是别的入口在下的这一集：照常显示进度，但不替用户催 MoviePilot 整理、叫媒体服务器入库。
    backend.addDownload(hash: "earlier-hash", progress: 30)
    let scans = LibraryScanRecorder()
    try await withService(libraryScan: { context, scope in scans.record(context, scope) }) { _, service, _, request in
      let page = try await openPage(service, request)
      page.cancel()
      await page.value
      XCTAssertEqual(service.progress[request.key], .downloading(progress: 30))
      XCTAssertFalse(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))

      backend.finishDownload("earlier-hash")
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForOrganization)
      backend.organize("earlier-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(backend.scheduledJobs, [], "没按试看，不催整理")
      XCTAssertTrue(scans.scopes.isEmpty, "也不叫媒体服务器入库")
    }
  }

  func testDownloadFromElsewherePickedUpByPressingTrialIsNudged() async throws {
    // 用户按「试看」时这一集已经在下：接着跟这个下载，算本机发起的试看，下完照样催整理。
    backend.addDownload(hash: "earlier-hash", progress: 30)
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .downloading(progress: 30))
      backend.finishDownload("earlier-hash")
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForOrganization)
      try await waitUntil { backend.scheduledJobs == ["transfer"] }
    }
  }

  func testUnreachableDownloaderBlocksNewTrialWhenDownloadIsNotFound() async throws {
    backend.addDownload(hash: "earlier-hash", progress: nil, offline: true)
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .unavailable("有下载器暂时无法连接，无法确认这一集是否正在下载"), "具体原因显示在进度上")
      XCTAssertFalse(backend.mutations.contains("POST subscribe"))
    }
  }

  func testEpisodeThatMayBeAmongUnidentifiedFilesCanStillBeTrialled() async throws {
    // 服务器上有认不出是哪一集的文件：详情页说明这一集可能已经在里面后给了「试看」，服务照常发起。
    try await withService(library: .unmatched(server: "测试媒体库")) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertTrue(backend.mutations.contains("POST subscribe"))
    }
  }

  func testUnconfirmedLibraryBlocksNewTrial() async throws {
    try await withService(library: .failed("媒体服务器读取失败")) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .unavailable("媒体服务器读取失败"))
      XCTAssertEqual(backend.mutations, [])
    }
  }

  // MARK: - 回执丢失与恢复

  func testUnsentCreateRetiresOnlyFreshMarker() async throws {
    for reuse in [false, true] {
      backend.reset()
      try await withService { api, service, defaults, request in
        api.authenticationRetryDelaysForTesting = []
        var previousMarker: String?
        if reuse {
          backend.loseCreateReceipt(afterStoring: false)
          let lost = await service.start(request)
          XCTAssertEqual(lost, .submissionUnconfirmed)
          previousMarker = try XCTUnwrap(service.credentials.first?.marker)
          backend.loseCreateReceipt(afterStoring: nil)
        }
        backend.failCreate(status: 401)
        let result = await service.start(request)
        XCTAssertEqual(result, .unavailable("未能创建试看订阅，这次操作没有执行。"))
        XCTAssertTrue(backend.requestLog.contains("GET user/current"))
        XCTAssertEqual(backend.mutations, Array(repeating: "POST subscribe", count: reuse ? 2 : 1))
        XCTAssertEqual(service.credentials.map(\.marker), [previousMarker].compactMap { $0 })
        let later = await service.refresh(request)
        XCTAssertEqual(later, reuse ? .submissionUnconfirmed : .notStarted)
        service.tearDown()
        let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
        defer { resumed.tearDown() }
        XCTAssertEqual(resumed.credentials.map(\.marker), [previousMarker].compactMap { $0 })
      }
    }
  }

  func testRateLimitedCreateDoesNotLeaveTrialPending() async throws {
    backend.failCreate(status: 429)
    try await withService { _, service, _, request in
      let result = await service.start(request)
      XCTAssertEqual(result, .unavailable("请求过于频繁，这次操作没有执行，请稍后再试"))
      XCTAssertTrue(service.credentials.isEmpty)
      XCTAssertEqual(backend.mutations, ["POST subscribe"])
    }
  }

  func testLostCreateReceiptIsRecognizedByMarker() async throws {
    backend.loseCreateReceipt(afterStoring: true)
    try await withService { _, service, _, request in
      let lost = await service.start(request)
      XCTAssertEqual(lost, .submissionUnconfirmed)
      XCTAssertNil(service.credentials.first?.subscriptionID)

      let recovered = await service.start(request)
      XCTAssertEqual(recovered, .searching)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 1, "按标记认出来，不再新建")
      XCTAssertEqual(service.credentials.first?.subscriptionID, 81)
    }
  }

  func testUndeliveredCreateIsSentAgainWithTheSameMarker() async throws {
    backend.loseCreateReceipt(afterStoring: false)
    try await withService { _, service, _, request in
      let lost = await service.start(request)
      XCTAssertEqual(lost, .submissionUnconfirmed)
      let marker = try XCTUnwrap(service.credentials.first?.marker)

      backend.loseCreateReceipt(afterStoring: nil)
      let again = await service.start(request)
      XCTAssertEqual(again, .searching)
      XCTAssertEqual(backend.created.compactMap { $0["filter"] as? String }, [marker, marker])
    }
  }

  func testUndeliveredCreateCanBeStartedAgainFromThePanel() async throws {
    // 创建请求没送到 MoviePilot：服务不为它轮询，卡片不再显示试看中，面板说明后给「重新试看」，按下沿用同一个标记再建。
    backend.loseCreateReceipt(afterStoring: false)
    try await withService { _, service, _, request in
      let lost = await service.start(request)
      XCTAssertEqual(lost, .submissionUnconfirmed)
      @MainActor func entry() -> EpisodeEntry {
        EpisodeEntry(
          availability: .notOnServer, trial: service.snapshot(key: request.key, seasonKey: request.seasonKey),
          trialBlock: nil, canCancelTrial: true)
      }
      XCTAssertTrue(entry().trial.isSubmissionUnconfirmed)
      XCTAssertNil(entry().cardStatus, "没人在跟，不显示一直不变的「正在确认进度」")
      XCTAssertEqual(entry().panel.detail, EpisodeEntry.unconfirmedSubmissionMessage)
      XCTAssertEqual(entry().panel.buttons, [.startTrial(isRetry: true)])

      // 打开面板时查一次订阅列表，还是没有就停在这里。
      let page = try await openPage(service, request)
      page.cancel()
      await page.value
      XCTAssertEqual(entry().panel.buttons, [.startTrial(isRetry: true)])

      let marker = try XCTUnwrap(service.credentials.first?.marker)
      backend.loseCreateReceipt(afterStoring: nil)
      let again = await service.start(request)
      XCTAssertEqual(again, .searching)
      XCTAssertEqual(backend.created.compactMap { $0["filter"] as? String }, [marker, marker])
      XCTAssertFalse(entry().trial.isSubmissionUnconfirmed)
      XCTAssertEqual(entry().cancellableSubscriptionID, 81)
    }
  }

  func testUnconfirmedCreateIsNotPolled() async throws {
    backend.loseCreateReceipt(afterStoring: false)
    let sleeper = ScriptedSleeper()
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      _ = await service.start(request)
      let page = try await openPage(service, request)
      try await Task.sleep(for: .milliseconds(100))
      page.cancel()
      await page.value
      XCTAssertEqual(sleeper.delays, [], "创建没确认时不轮询")
      XCTAssertEqual(sleeper.driveCount, 0, "也不定时对账")
    }
  }

  func testSwitchingEpisodeWhileCreateIsUnconfirmedFailsOnceThenRecovers() async throws {
    backend.landCreateLate()
    try await withService { _, service, _, e05 in
      let e03 = try XCTUnwrap(EpisodeTrialRequest(
        media: MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧"),
        episode: MoviePilotEpisode(TmdbEpisode(id: 232, episodeNumber: 3), season: 2, index: 2)
      ))
      let lost = await service.start(e03)
      XCTAssertEqual(lost, .submissionUnconfirmed)
      let marker = try XCTUnwrap(service.credentials.first?.marker)

      // E03 的创建在服务器上排在后面才处理，E05 的创建按季去重拿回的是 E03 的占位。
      let mismatched = await service.start(e05)
      XCTAssertEqual(mismatched, .concluded(.failed("试看订阅的集数和要试看的这一集对不上，已停止试看")))
      XCTAssertEqual(backend.created.compactMap { $0["filter"] as? String }, [marker, marker], "同季换集沿用标记")
      XCTAssertTrue(backend.mutations.contains("DELETE subscribe/81"), "E03 的占位核对后删掉")
      XCTAssertNil(backend.subscribe(81))
      XCTAssertTrue(backend.searched.isEmpty, "没有为 E03 补搜")
      XCTAssertTrue(service.credentials.isEmpty)

      let retried = await service.start(e05)
      XCTAssertEqual(retried, .searching)
      XCTAssertEqual(backend.searched.count, 1)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(searched["start_episode"] as? Int, 5)
      XCTAssertEqual(searched["total_episode"] as? Int, 5)
      XCTAssertNotEqual(service.credentials.first?.marker, marker, "重试换新标记")
      XCTAssertEqual(service.credentials.first?.target.episodeNumber, 5)
    }
  }

  func testSwitchingEpisodeAfterUnconfirmedCreateLandedDeletesOldPlaceholderAndStartsNewEpisode() async throws {
    backend.loseCreateReceipt(afterStoring: true)
    try await withService { _, service, _, e05 in
      let e03 = try XCTUnwrap(EpisodeTrialRequest(
        media: MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧"),
        episode: MoviePilotEpisode(TmdbEpisode(id: 232, episodeNumber: 3), season: 2, index: 2)
      ))
      let lost = await service.start(e03)
      XCTAssertEqual(lost, .submissionUnconfirmed)
      let marker = try XCTUnwrap(service.credentials.first?.marker)
      XCTAssertNotNil(backend.subscribe(81), "E03 的占位已经落库，只是回执丢了")
      XCTAssertNil(service.snapshot(key: e05.key, seasonKey: e05.seasonKey).otherEpisodeInSeason, "没确认的 E03 不挡 E05")

      backend.loseCreateReceipt(afterStoring: nil)
      let started = await service.start(e05)
      XCTAssertEqual(started, .searching, "同一次按下就为 E05 发起")
      XCTAssertTrue(backend.mutations.contains("DELETE subscribe/81"), "E03 的占位核对后删掉")
      XCTAssertEqual(backend.searched.count, 1, "只补搜了一次")
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(searched["start_episode"] as? Int, 5, "补搜的是 E05，不是用户换掉的 E03")
      XCTAssertEqual(searched["total_episode"] as? Int, 5)
      XCTAssertEqual(service.credentials.count, 1)
      XCTAssertEqual(service.credentials.first?.target.episodeNumber, 5)
      XCTAssertNotEqual(service.credentials.first?.marker, marker)
      XCTAssertNil(service.snapshot(key: e05.key, seasonKey: e05.seasonKey).progress.flatMap(EpisodeTrialEnding.init),
        "没有留下“集数对不上”的结局")
      XCTAssertNil(service.snapshot(key: e03.key, seasonKey: e03.seasonKey).progress, "E03 不再显示没确认")
    }
  }

  func testLostSearchReceiptIsRecoveredFromTheSubscription() async throws {
    backend.loseSearchReceipt(afterQueueing: true)
    try await withService { _, service, _, request in
      let lost = await service.start(request)
      XCTAssertEqual(lost, .searching)
      XCTAssertNil(service.credentials.first?.batchID)

      _ = await service.refresh(request)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1, "不重复补搜")
    }
  }

  func testBatchRedirectWithoutExecutionStatusNeverRepeatsSearch() async throws {
    backend.redirectSearch(afterQueueing: true, toBatch: true)
    backend.omitExecutionStatusOnSearch()
    try await withService { _, service, _, request in
      _ = await service.start(request)
      _ = await service.refresh(request)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      XCTAssertFalse(backend.requestLog.contains("GET subscribe/execution/batches/\(FakeMoviePilot.batchID)"))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
      backend.edit(81, "execution_status", ["source": "manual", "batch_id": FakeMoviePilot.batchID])
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .searching)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      backend.settleBatch("completed")
      _ = await service.refresh(request)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81", "确认搜索结束后正常收尾")
    }
  }

  func testSearch303WithoutLocationWaitsForLateBatchInsteadOfSubmittingAgain() async throws {
    backend.omitExecutionStatusOnSearch()
    backend.returnSearch303WithoutLocation()
    try await withService { _, service, _, request in
      let first = await service.start(request)
      _ = await service.refresh(request)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      XCTAssertEqual(service.credentials.first?.blockedWrite, .search)
      guard case .unavailable = first else { return XCTFail("补搜被拦截后应提示核对") }
      backend.edit(81, "execution_status", ["source": "manual", "batch_id": FakeMoviePilot.batchID])
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .searching)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
    }
  }

  func testRedirectedCreateShowsConfigurationProblemWithoutAutomaticRetry() async throws {
    backend.redirectWrite("POST subscribe")
    try await withService { _, service, _, request in
      let result = await service.start(request)
      guard case .unavailable(let reason) = result else { return XCTFail("应说明创建被拦截") }
      XCTAssertTrue(reason.contains("反向代理"))
      let refreshed = await service.refresh(request)
      XCTAssertEqual(refreshed, result)
      XCTAssertEqual(backend.mutations, ["POST subscribe"])
      backend.redirectWrite(nil)
      let retried = await service.start(request)
      XCTAssertEqual(retried, .searching)
    }
  }

  func testRedirectedCreateRemainsBlockedAfterInterruptedManualRetry() async throws {
    backend.redirectWrite("POST subscribe", afterStoring: true)
    try await withService { api, service, defaults, request in
      _ = await service.start(request)
      XCTAssertEqual(service.credentials.first?.blockedWrite, .create)
      XCTAssertNotNil(backend.subscribe(81))
      backend.redirectWrite(nil)
      backend.failNextSubscriptionList()
      _ = await service.start(request)
      XCTAssertEqual(service.credentials.first?.blockedWrite, .create)
      service.tearDown()

      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: ScriptedSleeper().sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      _ = await resumed.refresh(request)
      XCTAssertEqual(resumed.credentials.first?.subscriptionID, 81)
      XCTAssertEqual(resumed.credentials.first?.blockedWrite, .prepare)
      XCTAssertEqual(backend.mutations, ["POST subscribe"], "核对结果不能自动写入或开始补搜")
    }
  }

  func testManualRetryCanClaimRedirectedCreateAfterSuccessfulRead() async throws {
    backend.redirectWrite("POST subscribe", afterStoring: true)
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.redirectWrite(nil)
      let result = await service.start(request)
      XCTAssertEqual(result, .searching)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 1)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
    }
  }

  func testRedirectedPreparationDoesNotRepeatOnRefreshOrRestart() async throws {
    for action in ["PUT subscribe/status/81", "PUT subscribe"] {
      backend.reset()
      backend.redirectWrite(action)
      try await withService { api, service, defaults, request in
        let first = await service.start(request)
        guard case .unavailable(let reason) = first else { return XCTFail("应说明暂停或写规则被拦截") }
        XCTAssertTrue(reason.contains("反向代理"))
        service.tearDown()
        let sleeper = ScriptedSleeper(drive: [.proceed])
        let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
        defer { resumed.tearDown() }
        try await waitUntil { sleeper.driveCount >= 2 }
        let refreshed = await resumed.refresh(request)
        XCTAssertEqual(refreshed, first)
        XCTAssertEqual(backend.mutations.filter { $0 == action }.count, 1)
        XCTAssertFalse(backend.mutations.contains("POST subscribe/search/81"))
        XCTAssertNotNil(backend.subscribe(81))
        let cancelled = await resumed.cancelTrial(subscriptionID: 81)
        XCTAssertEqual(cancelled, .done)
        XCTAssertNil(backend.subscribe(81))
      }
    }
  }

  func testBlockedCancelAndDeleteRequireExplicitRetry() async throws {
    for action in ["PUT subscribe/execution/batches/\(FakeMoviePilot.batchID)/cancel", "DELETE subscribe/81"] {
      backend.reset()
      backend.redirectWrite(action)
      try await withService { _, service, _, request in
        _ = await service.start(request)
        if action.hasPrefix("DELETE") { backend.settleBatch("completed") }
        let outcome = await service.cancelTrial(subscriptionID: 81)
        XCTAssertEqual(outcome, .blocked, "跳转拦截不能显示成正在取消")
        let refreshed = await service.refresh(request)
        XCTAssertEqual(backend.mutations.filter { $0 == action }.count, 1)
        XCTAssertEqual(service.trialState(of: try XCTUnwrap(backend.subscribe(81))), .active)
        guard case .unavailable(let reason) = refreshed else { return XCTFail("应提示配置错误") }
        let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
        let entry = EpisodeEntry(availability: .notOnServer, trial: snapshot, trialBlock: nil, canCancelTrial: true)
        XCTAssertEqual(entry.cancellableSubscriptionID, 81)
        XCTAssertEqual(entry.panel.detail, reason)
        XCTAssertTrue(reason.contains("反向代理"))
        backend.redirectWrite(nil)
        backend.settleBatch("cancelled")
        let retried = await service.cancelTrial(subscriptionID: 81)
        XCTAssertEqual(retried, .done)
        XCTAssertNil(backend.subscribe(81))
      }
    }
  }

  func testRedirectedSearchIsNotSubmittedAgainByBackgroundOrRefresh() async throws {
    backend.redirectSearch(afterQueueing: false)
    let sleeper = ScriptedSleeper(drive: [.proceed])
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let first = await service.start(request)
      try await waitUntil { sleeper.driveCount >= 2 }
      _ = await service.refresh(request)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      guard case .unavailable(let reason) = first else { return XCTFail("应显示配置错误，实际为 \(first)") }
      XCTAssertTrue(reason.contains("反向代理"))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
      let cancelled = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(cancelled, .done)
      XCTAssertTrue(service.credentials.isEmpty)
      XCTAssertNil(backend.subscribe(81))
    }
  }

  func testRedirectedSearchRecoversAnAlreadyQueuedBatchWithoutResubmitting() async throws {
    backend.redirectSearch(afterQueueing: true)
    try await withService { _, service, _, request in
      _ = await service.start(request)
      let progress = await service.refresh(request)
      XCTAssertEqual(progress, .searching)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
    }
  }

  func testRedirectedSearchSurvivesRestartWhenFirstReconciliationFails() async throws {
    backend.redirectSearch(afterQueueing: false, interruptReconciliation: true)
    try await withService { api, service, defaults, request in
      let interrupted = await service.start(request)
      guard case .unavailable(let message) = interrupted else { return XCTFail("应保留跳转拒绝原因") }
      XCTAssertTrue(message.contains("反向代理"))
      XCTAssertEqual(service.credentials.first?.blockedWrite, .search)
      XCTAssertNotNil(backend.subscribe(81), "没有核对成功不能删除")
      service.tearDown()

      let sleeper = ScriptedSleeper(drive: [.proceed])
      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      try await waitUntil { resumed.progress[request.key] != nil }
      guard case .unavailable(let reason) = resumed.progress[request.key] else {
        return XCTFail("重启后应显示拦截原因")
      }
      XCTAssertTrue(reason.contains("反向代理"))
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      XCTAssertNotNil(backend.subscribe(81))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
    }
  }

  func testBackgroundTrialKeepsProgressWhenSearchAuthenticationIsUnavailable() async throws {
    backend.loseSearchReceipt(afterQueueing: false)
    try await withService { api, service, defaults, request in
      api.authenticationRetryDelaysForTesting = []
      let initial = await service.start(request)
      XCTAssertEqual(initial, .searching)
      backend.loseSearchReceipt(afterQueueing: nil)
      backend.rejectSearchAuthentication(probeStatus: 503)
      let refreshed = await service.refresh(request)
      XCTAssertEqual(refreshed, .searching)
      XCTAssertEqual(service.progress[request.key], .searching)
      XCTAssertNil(service.credentials.first?.batchID)
      XCTAssertTrue(backend.requestLog.contains("GET user/current"))
      service.tearDown()

      let sleeper = ScriptedSleeper(drive: [.proceed])
      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      try await waitUntil { sleeper.driveCount >= 2 }
      XCTAssertNil(resumed.progress[request.key], "重启后没有旧进度，也不能发布让用户重新操作的通知")
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 3)
      backend.rejectSearchAuthentication(probeStatus: nil)
      let recovered = await resumed.refresh(request)
      XCTAssertEqual(recovered, .searching)
      XCTAssertEqual(resumed.credentials.first?.batchID, FakeMoviePilot.batchID)
    }
  }

  func testTrialSearchShowsWrappedAuthenticationRedirectWithoutBlockingTheWrite() async throws {
    backend.rejectSearchAuthentication(probeStatus: 303)
    try await withService { api, service, _, request in
      api.authenticationRetryDelaysForTesting = []
      let result = await service.start(request)
      guard case .unavailable(let reason) = result else { return XCTFail("应显示认证跳转被拒的原因") }
      XCTAssertTrue(reason.contains("跳转"))
      XCTAssertFalse(reason.contains("可能已经生效"))
      XCTAssertNil(service.credentials.first?.blockedWrite)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
    }
  }

  func testUndeliveredSearchIsSentAgain() async throws {
    backend.loseSearchReceipt(afterQueueing: false)
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.loseSearchReceipt(afterQueueing: nil)
      _ = await service.refresh(request)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 2)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
    }
  }

  func testRejectedSearchDeletesTheTrial() async throws {
    backend.rejectSearch()
    try await withService { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .concluded(.searchIncomplete("MoviePilot 拒绝试看补搜")))
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testUnreadWriteIsStillRecognizedAndContinues() async throws {
    backend.failReadBackAfterWrite()
    backend.normalizeWrites()
    try await withService(rule: EpisodeTrialRule(sites: [3, 7], include: "WEB")) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, EpisodeTrialService.unconfirmedQuery)
      XCTAssertFalse(backend.mutations.contains("POST subscribe/search/81"), "没读回来就先不补搜")

      let resumed = await service.refresh(request)
      XCTAssertEqual(resumed, .searching, "后端整理过站点顺序，仍认得是自己写的")
      XCTAssertTrue(backend.mutations.contains("POST subscribe/search/81"))
    }
  }

  // MARK: - 别处改过、删过

  func testEditElsewhereReleasesTheTrialWithoutDeletingIt() async throws {
    for (key, value) in [
      ("keyword", "用户改的" as Any), ("search_interval", 6 as Any), ("state", "R" as Any),
    ] {
      backend.reset()
      try await withService { _, service, _, request in
        _ = await service.start(request)
        backend.edit(81, key, value)
        backend.finishSearch(submitted: false)
        let released = await service.refresh(request)
        XCTAssertEqual(released, EpisodeTrialService.released, key)
        XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"), key)
        XCTAssertTrue(service.credentials.isEmpty, key)
        XCTAssertNil(service.trialState(of: try XCTUnwrap(backend.subscribe(81))), "之后按普通订阅处理")
      }
    }
  }

  func testMoviePilotMetadataRefreshIsNotAnEdit() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.edit(81, "name", "MoviePilot 刷新的剧名")
      backend.edit(81, "year", "2024")
      backend.finishSearch(submitted: false)
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .concluded(.noEligibleResource))
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
    }
  }

  func testEditBetweenListAndDeleteIsCaughtByRereading() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: false)
      backend.editOnNextBatchQuery(81, "keyword", "用户改的")
      let released = await service.refresh(request)
      XCTAssertEqual(released, EpisodeTrialService.released)
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"), "删除前按 ID 重读核对")
    }
  }

  func testTrialDeletedElsewhereEnds() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.deleteElsewhere(81)
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.removedElsewhere)
      XCTAssertTrue(service.credentials.isEmpty)
      XCTAssertFalse(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testTrialDeletedElsewhereAfterSubmittingIsStillFollowed() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.deleteElsewhere(81)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
      XCTAssertTrue(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testMoviePilotCompletingTheTrialAfterSubmittingKeepsFollowingTheDownload() async throws {
    // 普通订阅提交下载后，MoviePilot 自己把订阅标成完成并删掉：不当成在别处被删，接着跟踪下载、整理和入库。
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.deleteElsewhere(81)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"), "订阅已经没了，不再删")
      XCTAssertTrue(service.credentials.isEmpty)

      backend.moveToQueue("target-hash")
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)
      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
    }
  }

  func testMoviePilotCompletingTheTrialWithoutADownloadRecordStopsTrackingInsteadOfSayingDeleted() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, recordsHistory: false)
      backend.deleteElsewhere(81)
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.untrackable, "批次说提交过下载：是 MoviePilot 结束的订阅，不是被删")
    }
  }

  func testDownloaderFailureAfterMoviePilotDeletedTheTrialKeepsShowingTheTrialInProgress() async throws {
    // MoviePilot 提交下载后删了订阅，服务只剩跟下载。这时下载器查一次失败：卡片照样是试看中、集列表照常刷新，
    // 不出现「重新试看」，面板说明这次没确认到进度；不把上一次的百分比当成现在的。下载器恢复后接着显示下载进度。
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.deleteElsewhere(81)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
      XCTAssertTrue(service.credentials.isEmpty, "订阅已经没了，只剩跟下载")

      backend.failDownloader(true)
      let failed = await service.refresh(request)
      XCTAssertEqual(failed, EpisodeTrialService.unconfirmedQuery)
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertTrue(snapshot.isInProgress, "集列表据此接着刷新这一集")
      let entry = EpisodeEntry(availability: .notOnServer, trial: snapshot, trialBlock: nil, canCancelTrial: true)
      XCTAssertEqual(
        entry.cardStatus, .trialInProgress(EpisodeEntry.TrialIndicator(label: "试看中", percentage: nil, stage: nil)))
      XCTAssertFalse(entry.canStartTrial)
      XCTAssertEqual(entry.panel.detail, "暂时无法确认试看进度")
      XCTAssertEqual(entry.panel.buttons, [])

      backend.failDownloader(false)
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .downloading(progress: 42))
    }
  }

  // MARK: - 取消

  func testCancelWaitsForTheSearchToStopBeforeDeleting() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      let row = try XCTUnwrap(backend.subscribe(81))
      let pending = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(pending, .pending)
      XCTAssertTrue(backend.mutations.contains("PUT subscribe/execution/batches/\(FakeMoviePilot.batchID)/cancel"))
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"), "取消受理只是停止中，批次还没结束")
      XCTAssertEqual(service.trialState(of: row), .cancelling)
      XCTAssertEqual(service.progress[request.key], .cancelling)

      let stillCancelling = await service.refresh(request)
      XCTAssertEqual(stillCancelling, .cancelling)

      backend.settleBatch("cancelled")
      let cancelled = await service.refresh(request)
      XCTAssertEqual(cancelled, EpisodeTrialService.cancelled)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testCancelAfterTheSearchEndedDeletesRightAway() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.settleBatch("completed")
      let done = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(done, .done)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      XCTAssertFalse(backend.mutations.contains { $0.hasSuffix("/cancel") }, "已结束就不用再请求停止")
    }
  }

  func testCancelThatStillSubmittedADownloadKeepsFollowingIt() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      _ = await service.cancelTrial(subscriptionID: 81)
      backend.finishSearch(submitted: true, state: "cancelled")
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42), "停止前已提交的下载不动，接着看")
    }
  }

  func testCancelCleanupStillScansWhenTheSubmittedDownloadOrganized() async throws {
    let scans = LibraryScanRecorder()
    try await withService(libraryScan: { context, scope in scans.record(context, scope) }) { _, service, _, request in
      _ = await service.start(request)
      _ = await service.cancelTrial(subscriptionID: 81)
      backend.finishSearch(submitted: true, state: "cancelled")
      // 取消收尾时，搜索停止前提交的下载已经整理成功。
      backend.organize("target-hash", succeeded: true)

      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForLibrary)
      let located = LibraryScanRequest.located(
        TransferredFileLocation(path: FakeMoviePilot.organizedPath, category: "国产剧"))
      try await waitUntil { scans.scopes.count == 1 }
      XCTAssertEqual(scans.scopes, [located], "取消收尾确认的整理也要触发按路径扫描")

      backend.failTransferHistory(true)
      let after = await service.refresh(request)
      XCTAssertEqual(after, .waitingForLibrary, "取消收尾确认的整理结果要按回执保存")
    }
  }

  func testCancelIntentSurvivesRestart() async throws {
    try await withService { api, service, defaults, request in
      _ = await service.start(request)
      _ = await service.cancelTrial(subscriptionID: 81)
      service.tearDown()

      backend.settleBatch("cancelled")
      let sleeper = ScriptedSleeper(drive: [.proceed])
      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      XCTAssertEqual(resumed.credentials.first?.cancelRequested, true)
      try await waitUntil { resumed.credentials.isEmpty }
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81", "重启后不用打开这一集也会收尾")
    }
  }

  func testCancelWithoutAnySearchDeletesThePlaceholder() async throws {
    backend.loseSearchReceipt(afterQueueing: false)
    try await withService { _, service, _, request in
      _ = await service.start(request)
      let done = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(done, .done)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
    }
  }

  func testOrdinaryAccountWithoutLocalReceiptCannotCancel() async throws {
    try await withService(superUser: false) { _, service, _, _ in
      XCTAssertFalse(service.canCancelTrial)
      let failed = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(failed, .failed)
    }
  }

  // MARK: - 后台对账

  func testBackgroundDriveFinishesTheTrialWithoutReopeningTheEpisode() async throws {
    try await withService { api, service, defaults, request in
      _ = await service.start(request)
      service.tearDown()

      backend.finishSearch(submitted: false)
      let resumed = EpisodeTrialService(
        api: api, defaults: defaults, sleep: ScriptedSleeper(drive: [.proceed]).sleep
      ) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      try await waitUntil { resumed.credentials.isEmpty }
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      XCTAssertEqual(resumed.progress[request.key], .concluded(.noEligibleResource))
    }
  }

  func testStartJoiningInFlightSubmissionKeepsTimingThroughDownload() async throws {
    try await withService { _, service, _, request in
      var samples = [EpisodeTrialTiming.Sample]()
      service.timing.report = { samples.append($0) }
      backend.hold("GET history/download")
      let first = Task { await service.start(request) }
      try await waitUntil { self.backend.isHolding }
      // 第一次已经开始查询，等第二次发起并挂起后再放行。
      Task { @MainActor in self.backend.releaseHold() }
      let second = await service.start(request)
      let original = await first.value
      XCTAssertEqual([original, second], [.searching, .searching])
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 1)
      backend.finishSearch(submitted: true, seasonEpisode: "S02")
      _ = await service.refresh(request)
      let steps = samples.map(\.step)
      XCTAssertFalse(steps.contains(.interrupted))
      XCTAssertTrue(steps.contains(.created))
      XCTAssertTrue(steps.contains(.resource))
      XCTAssertEqual(Set(samples.map(\.id)).count, 1)
    }
  }

  func testConcurrentStartsShareOneSubmission() async throws {
    try await withService { _, service, _, request in
      async let first = service.start(request)
      async let second = service.start(request)
      let results = await [first, second]
      XCTAssertEqual(results, [.searching, .searching])
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 1)
    }
  }

  // MARK: - 结局、失败和收尾

  func testEndedTrialKeepsItsOutcomeUntilStartedAgain() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: false)
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .concluded(.noEligibleResource))
      let later = await service.refresh(request)
      XCTAssertEqual(later, .concluded(.noEligibleResource), "刷新不把结局改回可以试看")
      XCTAssertEqual(service.progress[request.key], .concluded(.noEligibleResource))

      let again = await service.start(request)
      XCTAssertEqual(again, .searching, "再次发起时才换掉结局")
    }
  }

  func testEndingSurvivesRestartUntilStartedAgain() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { api, service, defaults, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: false)
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .concluded(.noEligibleResource))
      service.tearDown()

      let restarted = EpisodeTrialService(api: api, defaults: defaults) { _, _ in library.value }
      XCTAssertTrue(restarted.progress.isEmpty)
      XCTAssertEqual(
        restarted.endings.map(\.key), [request.key], "卡片不刷新进度，重启后直接读保存的结局")
      let afterRestart = await restarted.refresh(request)
      XCTAssertEqual(afterRestart, .concluded(.noEligibleResource), "重启后结局还在")

      // 再次发起就清掉结局，即使这次因为媒体库读不出没有新建。
      library.value = .failed("媒体服务器读取失败")
      let again = await restarted.start(request)
      XCTAssertEqual(again, .unavailable("媒体服务器读取失败"))
      restarted.tearDown()

      library.value = .notOnServer
      let restartedAgain = EpisodeTrialService(api: api, defaults: defaults) { _, _ in library.value }
      defer { restartedAgain.tearDown() }
      let cleared = await restartedAgain.refresh(request)
      XCTAssertEqual(cleared, .notStarted, "清掉的结局重启后也不再出现")
    }
  }

  func testEndingClearedOnceTheEpisodeIsInTheLibrary() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { api, service, defaults, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: false)
      _ = await service.refresh(request)
      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      service.tearDown()

      library.value = .notOnServer
      let restarted = EpisodeTrialService(api: api, defaults: defaults) { _, _ in library.value }
      defer { restarted.tearDown() }
      let cleared = await restarted.refresh(request)
      XCTAssertEqual(cleared, .notStarted)
    }
  }

  func testUnreadableEndingsDoNotAffectCredentials() async throws {
    try await withService { api, service, defaults, request in
      _ = await service.start(request)
      service.tearDown()
      let key = "\(try XCTUnwrap(api.session.account?.trialKey)).endings"
      defaults.set(Data("不是结局".utf8), forKey: key)

      let restarted = EpisodeTrialService(api: api, defaults: defaults) { _, _ in .notOnServer }
      defer { restarted.tearDown() }
      XCTAssertEqual(restarted.credentials.first?.subscriptionID, 81, "结局读不出不影响凭据")
      let resumed = await restarted.refresh(request)
      XCTAssertEqual(resumed, .searching)
    }
  }

  func testCancelledAndDeletedTrialsKeepTheirOutcome() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.settleBatch("completed")
      let done = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(done, .done)
      let cancelled = await service.refresh(request)
      XCTAssertEqual(cancelled, EpisodeTrialService.cancelled)
    }
    backend.reset()
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.deleteElsewhere(81)
      _ = await service.refresh(request)
      let later = await service.refresh(request)
      XCTAssertEqual(later, EpisodeTrialService.removedElsewhere)
    }
  }

  func testCancelRequestedWhileAStepIsInFlightIsKept() async throws {
    backend.hold("PUT subscribe")
    try await withService { _, service, _, request in
      let start = Task { await service.start(request) }
      try await waitUntil { backend.isHolding }
      let cancel = Task { await service.cancelTrial(subscriptionID: 81) }
      try await Task.sleep(for: .milliseconds(50))
      backend.releaseHold()
      _ = await start.value
      let outcome = await cancel.value

      XCTAssertEqual(outcome, .pending)
      XCTAssertEqual(service.credentials.first?.cancelRequested, true, "在途的推进写回凭据时不抹掉取消意图")
      XCTAssertTrue(backend.mutations.contains("PUT subscribe/execution/batches/\(FakeMoviePilot.batchID)/cancel"))
      XCTAssertEqual(service.trialState(of: try XCTUnwrap(backend.subscribe(81))), .cancelling)

      backend.settleBatch("cancelled")
      let cancelled = await service.refresh(request)
      XCTAssertEqual(cancelled, EpisodeTrialService.cancelled)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
    }
  }

  func testDownloadGoneEverywhereEndsAfterTheLimit() async throws {
    let clock = ClockBox()
    let sleeper = ScriptedSleeper()
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      let missing = await service.refresh(request)
      XCTAssertEqual(missing, .waitingForOrganization, "整理前的空档照常等")

      clock.advance(by: EpisodeTrialService.missingDownloadLimit)
      let gone = await service.refresh(request)
      XCTAssertEqual(gone, EpisodeTrialService.downloadGone)
      let later = await service.refresh(request)
      XCTAssertEqual(later, EpisodeTrialService.downloadGone)

      let pollsBefore = sleeper.delays.count
      let page = Task { await service.poll(request) }
      try await Task.sleep(for: .milliseconds(100))
      page.cancel()
      await page.value
      XCTAssertEqual(sleeper.delays.count, pollsBefore, "结束观察后不再轮询")
    }
  }

  func testMissingDownloadStillExpiresAfterRestart() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, defaults, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.finishDownload("target-hash")
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .downloading(progress: nil), "下载器里还没看到过：宽限内按正在下载显示")
      service.tearDown()

      clock.advance(by: EpisodeTrialService.missingDownloadLimit)
      let resumed = EpisodeTrialService(api: api, defaults: defaults, now: { clock.now }) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      let gone = await resumed.refresh(request)
      XCTAssertEqual(gone, EpisodeTrialService.downloadGone)
      XCTAssertFalse(resumed.snapshot(key: request.key, seasonKey: request.seasonKey).isFollowingDownload)
    }
  }

  func testCurrentSeasonPackShowsResourceProgressAndStillWaitsForOrganization() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")

      _ = await service.refresh(request)
      let firstSnapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(
        EpisodeEntry.trialIndicator(firstSnapshot),
        EpisodeEntry.TrialIndicator(
          label: "下载中", percentage: 42, stage: .download, accessibilityLabel: "资源包下载中"))
      XCTAssertEqual(EpisodeEntry.inProgressMessage(firstSnapshot), "资源包已下载 42%，下完还要整理和入库才能播放")

      backend.setProgress("target-hash", 64)
      clock.advance(by: EpisodeTrialService.missingDownloadLimit + 1)
      let stillDownloading = await service.refresh(request)
      let updatedSnapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(EpisodeEntry.trialIndicator(updatedSnapshot)?.fraction, 0.64)
      let rechecked = await service.start(request)
      XCTAssertEqual(rechecked, stillDownloading)
      XCTAssertEqual(backend.searched.count, 1)
      XCTAssertEqual(backend.scheduledJobs, [], "当前季包仍在下载，无需触发全局整理")

      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)
    }
  }

  func testSeasonPackStillWaitingForLibraryKeepsDrivingTheFallbackScan() async throws {
    let scans = LibraryScanRecorder()
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      libraryScan: { context, scope in scans.record(context, scope) }, availability: { _, _ in library.value },
      now: { clock.now }
    ) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      _ = await service.refresh(request)
      // 同包其他文件还在下，任务一直在下载器里；这一集已经整理成功。
      backend.organize("target-hash", succeeded: true, keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .waitingForLibrary }
      let located = LibraryScanRequest.located(
        TransferredFileLocation(path: FakeMoviePilot.organizedPath, category: "国产剧"))
      try await waitUntil { scans.scopes.count == 1 }
      XCTAssertEqual(scans.scopes, [located], "按整理后的路径先找")

      // 按路径扫描没等到入库：后续轮询继续驱动，超过兜底间隔刷新整个库。
      clock.advance(by: EpisodeTrialService.libraryScanFallbackDelay + 1)
      _ = await service.refresh(request)
      try await waitUntil { scans.scopes.count == 2 }
      XCTAssertEqual(scans.scopes, [located, .everything], "缓存等待入库期间也要继续走兜底扫描")
    }
  }

  func testOrganizingThatLeavesTheQueueReturnsToTheDownload() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }

      // 整理失败、退出队列，同包任务继续下载。
      backend.organize("target-hash", succeeded: false, keepDownloading: true)
      backend.setProgress("target-hash", 73)
      var current = await service.refresh(request)
      for _ in 0..<50 where current != .downloadingResource(progress: 73) {
        try await Task.sleep(for: .milliseconds(20))
        current = await service.refresh(request)
      }
      XCTAssertEqual(current, .downloadingResource(progress: 73), "新一轮队列确认没有这一集，不能停在整理中")
    }
  }

  func testConfirmedLibraryStateSurvivesDownloadEndAndUnreadableTransferHistory() async throws {
    let scans = LibraryScanRecorder()
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      libraryScan: { context, scope in scans.record(context, scope) }, availability: { _, _ in library.value },
      now: { clock.now }
    ) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: true, keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .waitingForLibrary }
      let located = LibraryScanRequest.located(
        TransferredFileLocation(path: FakeMoviePilot.organizedPath, category: "国产剧"))
      try await waitUntil { scans.scopes.count == 1 }

      // 季包从下载列表消失，整理历史暂时也读不出来：已确认的整理结果和文件位置不能丢。
      backend.finishDownload("target-hash")
      backend.failTransferHistory(true)
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForLibrary, "已确认的入库进度不能退回正在确认")

      clock.advance(by: EpisodeTrialService.libraryScanFallbackDelay + 1)
      _ = await service.refresh(request)
      try await waitUntil { scans.scopes.count == 2 }
      XCTAssertEqual(scans.scopes, [located, .everything], "下载任务消失后仍要驱动兜底扫描")
    }
  }

  /// 整理成功后媒体服务器一直确认没有这一集：超过宽限就结束，不再永远停在等待入库。
  func testWaitingForLibraryEndsAfterConfirmedAbsence() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.finishDownload("target-hash")
      backend.organize("target-hash", succeeded: true)
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForLibrary)
      // 第二轮才开始累计“连续确认没有”。
      let started = await service.refresh(request)
      XCTAssertEqual(started, .waitingForLibrary)

      clock.advance(by: EpisodeTrialService.libraryWaitLimit + 1)
      let expired = await service.refresh(request)
      XCTAssertEqual(expired, EpisodeTrialService.libraryWaitExpired)
      XCTAssertTrue(
        service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey), "以后入库了照样提醒订阅")
    }
  }

  /// 读取失败、核对中或宽限未到都不结束；恢复确认没有后重新计时。
  func testWaitingForLibraryDoesNotEndOnReadFailureOrBeforeLimit() async throws {
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      availability: { _, _ in library.value }, now: { clock.now }
    ) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.finishDownload("target-hash")
      backend.organize("target-hash", succeeded: true)
      _ = await service.refresh(request)
      _ = await service.refresh(request)
      clock.advance(by: EpisodeTrialService.libraryWaitLimit - 1)
      let beforeLimit = await service.refresh(request)
      XCTAssertEqual(beforeLimit, .waitingForLibrary)

      library.value = .failed("媒体服务器读取失败")
      clock.advance(by: 5 * 60)
      let readFailure = await service.refresh(request)
      XCTAssertEqual(readFailure, .waitingForLibrary, "读取失败不能算确认没有")

      library.value = .notOnServer
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .waitingForLibrary, "恢复确认后重新计时")
      clock.advance(by: EpisodeTrialService.libraryWaitLimit + 1)
      let expired = await service.refresh(request)
      XCTAssertEqual(expired, EpisodeTrialService.libraryWaitExpired)
    }
  }

  func testFrontDeskOrganizedEpisodeKeepsConfirmedLibraryState() async throws {
    let scans = LibraryScanRecorder()
    let clock = ClockBox()
    let library = LibraryBox()
    try await withService(
      libraryScan: { context, scope in scans.record(context, scope) }, availability: { _, _ in library.value },
      now: { clock.now }
    ) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.finishDownload("target-hash")
      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      let located = LibraryScanRequest.located(
        TransferredFileLocation(path: FakeMoviePilot.organizedPath, category: "国产剧"))
      try await waitUntil { scans.scopes.count == 1 }

      backend.failTransferHistory(true)
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForLibrary, "前台首次确认的整理结果也要保存")

      clock.advance(by: EpisodeTrialService.libraryScanFallbackDelay + 1)
      _ = await service.refresh(request)
      try await waitUntil { scans.scopes.count == 2 }
      XCTAssertEqual(scans.scopes, [located, .everything])
    }
  }

  func testBackgroundLibraryConfirmationSurvivesDelayedEmptyDownloadLookup() async throws {
    let scans = LibraryScanRecorder()
    try await withService(libraryScan: { context, scope in scans.record(context, scope) }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      _ = await service.refresh(request)
      // 等上一轮后台核对结束，下面挂住的是新一轮的核对。
      try await Task.sleep(for: .milliseconds(50))

      // 后台核对读整理历史时先挂住；等它被挂住后再写入整理成功。
      backend.hold("GET history/transfer")
      let first = Task { await service.refresh(request) }
      let firstResult = await first.value
      XCTAssertEqual(firstResult, .downloadingResource(progress: 42))
      try await waitUntil { backend.isHolding }
      backend.organize("target-hash", succeeded: true, keepDownloading: true)

      // 前台的下载查询也挂住；先放行后台，让它读到整理成功并确认等待入库。
      backend.hold("GET download")
      let delayed = Task { await service.refresh(request) }
      try await Task.sleep(for: .milliseconds(50))
      backend.releaseHold()
      try await waitUntil { service.progress[request.key] == .waitingForLibrary }

      // 下载任务消失、整理历史也读不成：迟到的空下载列表不能清掉刚确认的入库阶段。
      backend.finishDownload("target-hash")
      backend.failTransferHistory(true)
      backend.releaseHold()
      let afterEmpty = await delayed.value
      XCTAssertEqual(afterEmpty, .waitingForLibrary, "下载查询挂起期间确认的整理结果不能被空列表覆盖")
    }
  }

  func testOrganizingRecheckDoesNotBlockTheNextLibraryCheck() async throws {
    let library = LibraryBox()
    try await withService(availability: { _, _ in library.value }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }

      // 下一轮整理复查在后台查队列并挂住；这一轮刷新仍应立刻返回。
      backend.hold("GET transfer/queue")
      _ = await service.refresh(request)
      try await waitUntil { backend.isHolding }

      // 媒体库已经能播：新刷新先查媒体库，不等上一轮挂起的队列。
      library.value = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      backend.releaseHold()
    }
  }

  func testOrganizingConfirmedWhileDownloaderIsOfflineSurvivesRecovery() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      backend.failDownloader(true)

      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing, "下载器连不上时也要按队列确认整理中")

      backend.failDownloader(false)
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .organizing, "下载器恢复后不能退回季包下载进度")
      XCTAssertEqual(service.progress[request.key], .organizing)
    }
  }

  func testUnreadableTransferHistoryKeepsOrganizingWhenTheQueueIsEmpty() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }

      // 整理失败退出队列，但整理历史暂时读不出来：只能确认退出了队列，不能因此回到下载。
      backend.organize("target-hash", succeeded: false, keepDownloading: true)
      backend.failTransferHistory(true)
      backend.setProgress("target-hash", 73)
      _ = await service.refresh(request)
      _ = await service.refresh(request)
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(service.progress[request.key], .organizing)

      // 历史恢复可读，确认整理失败后才回到同包下载。
      backend.failTransferHistory(false)
      var current = await service.refresh(request)
      for _ in 0..<50 where current != .downloadingResource(progress: 73) {
        try await Task.sleep(for: .milliseconds(20))
        current = await service.refresh(request)
      }
      XCTAssertEqual(current, .downloadingResource(progress: 73))
    }
  }

  /// 季包消失、整理历史暂时不可读、队列为空：已确认的整理中不能丢；
  /// 下一轮继续 fresh 查库，媒体库入库后直接变 ready。
  func testUnreadableHistoryAfterSeasonPackDisappearsKeepsOrganizingAndFindsLibrary() async throws {
    let availability = CachedAvailabilityBox()
    try await withService(availability: { _, fresh in availability.read(fresh: fresh) }) {
      api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }

      // 季包消失；整理记录其实已成功但暂时读不出来；队列已空。
      backend.organize("target-hash", succeeded: true)
      backend.failTransferHistory(true)
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing, "历史读不出来时不能把已确认的整理中清掉")
      XCTAssertEqual(service.progress[request.key], .organizing)

      // 媒体库已经入库：下一轮必须 fresh 查库，不能沿用旧的 notOnServer 缓存。
      availability.live = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
    }
  }

  func testSlowOrganizeQueueDoesNotHoldSeasonPackProgress() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setProgress("target-hash", 73)
      backend.moveToQueue("target-hash", keepDownloading: true)
      backend.hold("GET transfer/queue")

      let refresh = Task { await service.refresh(request) }
      let publishing = await refresh.value
      XCTAssertEqual(publishing, .downloadingResource(progress: 73), "队列没回包也先发布下载进度")
      try await waitUntil { backend.isHolding }

      backend.releaseHold()
      try await waitUntil { service.progress[request.key] == .organizing }
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing, "整理结果到了就推进阶段，不被迟到的下载快照退回去")
    }
  }

  func testQBittorrentSeasonPackEstimatesOnlyWhileItsSelectionIsStableAndDownloading() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash")
      _ = await service.refresh(request)

      clock.advance(by: 60)
      backend.setProgress("target-hash", 52)
      _ = await service.refresh(request)
      let downloading = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(
        EpisodeEntry.trialIndicator(downloading),
        EpisodeEntry.TrialIndicator(
          label: "下载还需约 5 分钟", percentage: 52, stage: .download, accessibilityLabel: "资源包下载还需约 5 分钟"))
      XCTAssertEqual(
        EpisodeEntry.inProgressMessage(downloading), "资源包已下载 52%，还需约 5 分钟，下完还要整理和入库才能播放")

      clock.advance(by: 10)
      backend.setDownloadMetrics("target-hash", speed: "0.0B")
      backend.setProgress("target-hash", 60)
      _ = await service.refresh(request)
      let checking = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(
        EpisodeEntry.trialIndicator(checking),
        EpisodeEntry.TrialIndicator(
          label: "下载中", percentage: 60, stage: .download, accessibilityLabel: "资源包下载中"),
        "MoviePilot 可能把校验也归为下载中，此时不会拿校验百分比估时间")

      backend.setDownloadMetrics("target-hash")
      backend.setProgress("target-hash", 52)
      _ = await service.refresh(request)
      clock.advance(by: 60)
      backend.setProgress("target-hash", 62)
      _ = await service.refresh(request)
      let resumed = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(EpisodeEntry.trialIndicator(resumed)?.label, "下载还需约 4 分钟")

      clock.advance(by: 10)
      backend.setDownloadMetrics("target-hash", selectedSize: 2_000)
      backend.setProgress("target-hash", 65)
      let changed = await service.refresh(request)
      XCTAssertEqual(changed, .downloadingResource(progress: 65), "追加选集后进度恰好仍在上升，也要重新采样")

      clock.advance(by: 60)
      backend.setProgress("target-hash", 75)
      let newEstimate = await service.refresh(request)
      XCTAssertEqual(newEstimate, .downloadingResource(progress: 75, remainingSeconds: 150))

      clock.advance(by: 10)
      backend.setDownloadMetrics("target-hash", selectedSize: 2_000, speed: "0.0B")
      let stalled = await service.refresh(request)
      XCTAssertEqual(stalled, .downloadingResource(progress: 75))

      // 停滞时进度没动，样本留着并记下这次停顿：恢复下载后马上接着估，不用再攒 30 秒。
      clock.advance(by: 10)
      backend.setDownloadMetrics("target-hash", selectedSize: 2_000)
      backend.setProgress("target-hash", 77)
      let resumedAfterStall = await service.refresh(request)
      // 80 秒里扣掉停滞的 10 秒，有效下载 70 秒下了 12%，还剩 23%：135 秒。
      XCTAssertEqual(resumedAfterStall, .downloadingResource(progress: 77, remainingSeconds: 135))
    }
  }

  func testTransmissionSmoothsSelectedDownloadTimeAndDropsItWhenUnavailable() async throws {
    let clock = ClockBox()
    backend.setDownloaderType("transmission")
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash")
      backend.setLeftTime("target-hash", "5分0秒")
      let first = await service.refresh(request)
      XCTAssertEqual(first, .downloadingResource(progress: 42, remainingSeconds: 300))

      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "30秒")
      _ = await service.refresh(request)
      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "7分0秒")
      let smoothed = await service.refresh(request)
      XCTAssertEqual(smoothed, .downloadingResource(progress: 42, remainingSeconds: 300))

      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "0秒")
      let unavailable = await service.refresh(request)
      XCTAssertEqual(unavailable, .downloadingResource(progress: 42))

      // 单次 0 秒抖动不抹掉之前平滑样本：恢复为 8 分钟后与前两个样本（30秒、7分）取中位数得到 7 分钟，而不是单点 8 分钟。
      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "8分0秒")
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, .downloadingResource(progress: 42, remainingSeconds: 420))
    }
  }

  /// Transmission 在返回 0 秒的这一轮若发生进度回退（或先升后回退），必须清空旧平滑样本，不能混入回退前估算。
  func testTransmissionProgressRegressionDuringUnavailableETAClearsPriorSamples() async throws {
    let clock = ClockBox()
    backend.setDownloaderType("transmission")
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash")
      backend.setLeftTime("target-hash", "5分0秒")
      _ = await service.refresh(request)

      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "30秒")
      _ = await service.refresh(request)
      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "7分0秒")
      let smoothed = await service.refresh(request)
      XCTAssertEqual(smoothed, .downloadingResource(progress: 42, remainingSeconds: 300))

      // 进度从 42% 回退到 41% 且返回 0 秒：旧样本必须清空。
      clock.advance(by: 10)
      backend.setProgress("target-hash", 41)
      backend.setLeftTime("target-hash", "0秒")
      let regressed = await service.refresh(request)
      XCTAssertEqual(regressed, .downloadingResource(progress: 41))

      // 恢复到 42% 并上报 8 分钟：只采纳新样本 8 分钟，不能混入回退前样本得到 7 分钟。
      clock.advance(by: 10)
      backend.setProgress("target-hash", 42)
      backend.setLeftTime("target-hash", "8分0秒")
      let freshAfterDrop = await service.refresh(request)
      XCTAssertEqual(freshAfterDrop, .downloadingResource(progress: 42, remainingSeconds: 480))

      // 再攒齐 3 个样本后，若 0 秒那轮进度先升到 45%，下一轮回退到 44% 也必须清空。
      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "6分0秒")
      _ = await service.refresh(request)
      clock.advance(by: 10)
      backend.setLeftTime("target-hash", "7分0秒")
      _ = await service.refresh(request)

      clock.advance(by: 10)
      backend.setProgress("target-hash", 45)
      backend.setLeftTime("target-hash", "0秒")
      _ = await service.refresh(request)

      clock.advance(by: 10)
      backend.setProgress("target-hash", 44)
      backend.setLeftTime("target-hash", "10分0秒")
      let freshAfterRiseThenDrop = await service.refresh(request)
      XCTAssertEqual(freshAfterRiseThenDrop, .downloadingResource(progress: 44, remainingSeconds: 600))
    }
  }

  func testRTorrentSeasonPackUsesIndeterminateProgressWithSpeed() async throws {
    let clock = ClockBox()
    backend.setDownloaderType("rtorrent")
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash", selectedSize: nil, speed: "1.5M")
      backend.setLeftTime("target-hash", "5分0秒")
      _ = await service.refresh(request)

      clock.advance(by: 60)
      backend.setProgress("target-hash", 52)
      let downloading = await service.refresh(request)
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(downloading, .downloadingResource(progress: nil, speed: "1.5M/s"))
      XCTAssertNil(EpisodeEntry.trialIndicator(snapshot)?.fraction, "整包百分比不能画成这一集的进度")
      XCTAssertEqual(EpisodeEntry.trialIndicator(snapshot)?.label, "下载中")
      XCTAssertEqual(EpisodeEntry.trialIndicator(snapshot)?.accessibilityLabel, "资源包下载中")
      XCTAssertEqual(
        EpisodeEntry.inProgressMessage(snapshot), "资源包正在下载，下完还要整理和入库才能播放")

      // 换成按所选文件报进度的下载器后，照常画百分比。
      backend.setDownloaderType("qbittorrent")
      backend.setDownloadMetrics("target-hash", selectedSize: 1_000)
      _ = try await api.fetchEpisodeTrialDownloadClients(forceRefresh: true)
      let qbittorrent = await service.refresh(request)
      XCTAssertEqual(qbittorrent, .downloadingResource(progress: 52))
    }
  }

  func testRTorrentSingleEpisodeStillShowsPercent() async throws {
    backend.setDownloaderType("rtorrent")
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.setDownloadMetrics("target-hash", speed: "1.5M")
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42, speed: "1.5M/s"), "单集任务的整种子就是这一集")
    }
  }

  func testSeasonPackTrialResumesAfterRestartWithoutSearchingAgain() async throws {
    let library = LibraryBox()
    try await withService { api, service, defaults, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      let first = await service.refresh(request)
      XCTAssertEqual(first, .downloadingResource(progress: 42))
      XCTAssertTrue(service.credentials.isEmpty)
      service.tearDown()
      backend.clearDownloadHistory()

      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: ScriptedSleeper().sleep) { _, _ in library.value }
      defer { resumed.tearDown() }
      let snapshot = resumed.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertTrue(snapshot.isFollowingDownload)
      let refreshed = await resumed.refresh(request)
      let startedAgain = await resumed.start(request)
      XCTAssertEqual(refreshed, .downloadingResource(progress: 42))
      XCTAssertEqual(startedAgain, .downloadingResource(progress: 42))
      XCTAssertEqual(backend.created.count, 1)
      XCTAssertEqual(backend.searched.count, 1)

      library.value = .playable(server: "测试媒体库")
      let ready = await resumed.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
      let reopened = EpisodeTrialService(api: api, defaults: defaults) { _, _ in library.value }
      defer { reopened.tearDown() }
      XCTAssertFalse(reopened.snapshot(key: request.key, seasonKey: request.seasonKey).isFollowingDownload)
    }
  }

  func testOwnedReceiptUsesItsDownloaderWhileAnotherClientHasTheSamePack() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.addOtherDownload(hash: "target-hash", seasonEpisode: "S02 E01-E10")
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: 42))

      backend.finishDownload("target-hash")
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForOrganization, "另一台下载器仍有同 hash 任务，不延长本次下载")
    }
  }

  func testConfirmedPackDownloadOutranksUnattributedFailureHistory() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.addOtherDownload(hash: "target-hash", seasonEpisode: "S02 E01-E10")
      backend.organize("target-hash", succeeded: false, keepDownloading: true)

      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: 42))
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isFollowingDownload)
    }
  }

  func testReceiptWithoutConfirmedSelectionDoesNotGuessTheDownloader() async throws {
    // 没有确认记录时认不出本次是哪台下载器，在下的同 hash 任务不论单集还是季包都不推断成本次的下载。
    for seasonEpisode in ["S02 E05", "S02 E01-E10"] {
      backend.reset()
      try await withService { _, service, _, request in
        _ = await service.start(request)
        backend.finishSearch(submitted: true, seasonEpisode: seasonEpisode, confirmedDownloaders: nil)
        let unconfirmed = await service.refresh(request)
        XCTAssertEqual(unconfirmed, .submissionUnconfirmed, seasonEpisode)
      }
    }
  }

  func testDownloaderOutsideTheConfirmedListDoesNotHoldTheTrial() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(
        submitted: true, seasonEpisode: "S02 E01-E10", confirmedDownloaders: ["fixture-client", "third-client"])
      backend.addOtherDownload(hash: "target-hash", seasonEpisode: "S02 E01-E10")
      let unconfirmed = await service.refresh(request)
      XCTAssertEqual(unconfirmed, .submissionUnconfirmed)

      backend.finishDownload("target-hash")
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .waitingForOrganization, "确认记录之外的下载器在下同一种子，不算本次的任务")
      clock.advance(by: EpisodeTrialService.missingDownloadLimit)
      let expired = await service.refresh(request)
      XCTAssertEqual(expired, EpisodeTrialService.downloadGone)
    }
  }

  func testFailedQueueItemDoesNotHideTheOrganizationFailure() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      // 同一作业的其他集还没整理完，失败的这一集留在队列里。
      backend.moveToQueue("target-hash", state: "failed")
      let failed = await service.refresh(request)
      XCTAssertEqual(failed, .concluded(.organizationFailed))

      let again = await service.start(request)
      XCTAssertEqual(again, .searching, "队列里失败的任务不挡住重新试看")
    }
  }

  func testOrganizationFailureWaitsUntilTheDownloaderAnswers() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.organize("target-hash", succeeded: false)
      // 下载器这一轮超时：不知道资源包是不是还在下，不能按整理失败结束、清掉跟踪。
      backend.failDownloader(true)
      let unsure = await service.refresh(request)
      XCTAssertNotEqual(unsure, .concluded(.organizationFailed))
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)

      backend.failDownloader(false)
      // 整理队列这一轮超时：这一集可能已经重新排队，也不下结论。
      backend.failTransferQueue(true)
      let queueUnsure = await service.refresh(request)
      XCTAssertNotEqual(queueUnsure, .concluded(.organizationFailed))
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)

      backend.failTransferQueue(false)
      let failed = await service.refresh(request)
      XCTAssertEqual(failed, .concluded(.organizationFailed), "下载器和整理队列都确认这一集不在了，才按整理失败结束")
    }
  }

  func testReusedSubscriptionIDDoesNotPickUpAnEarlierTrialsDownload() async throws {
    // MoviePilot 删掉 ID 最大的订阅后，下一条订阅沿用这个 ID：上一次试看的下载记录带着同一个订阅 ID。
    try await withService { _, service, _, request in
      backend.addEarlierTrialDownload(subscriptionID: 81, date: "2026-11-20 09:00:00")
      _ = await service.start(request)
      XCTAssertEqual(service.credentials.first?.subscriptionID, 81)
      XCTAssertEqual(service.credentials.first?.subscribedAt, FakeMoviePilot.subscribedAt)

      backend.loseBatch()
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.batchLost)
      XCTAssertFalse(service.snapshot(key: request.key, seasonKey: request.seasonKey).isFollowingDownload)
    }
  }

  func testCredentialsKeepTheirStoredFormatSoOlderVersionsCanStillReadThem() async throws {
    // 下载回执单独存：装回旧版本时凭据照样读得出，进行中的试看订阅还有人收尾。
    try await withService { api, service, defaults, request in
      let prefix = "\(try XCTUnwrap(api.session.account?.trialKey))"
      _ = await service.start(request)
      let stored = try XCTUnwrap(defaults.data(forKey: prefix + ".credentials"))
      XCTAssertEqual(try JSONDecoder().decode([EpisodeTrialCredential].self, from: stored), service.credentials)
      XCTAssertFalse(service.credentials.isEmpty)

      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      _ = await service.refresh(request)
      let handedOver = try XCTUnwrap(defaults.data(forKey: prefix + ".credentials"))
      XCTAssertEqual(try JSONDecoder().decode([EpisodeTrialCredential].self, from: handedOver), [])
      XCTAssertNotNil(defaults.data(forKey: prefix + ".downloads"), "交接后的下载跟踪存在单独的键里")
    }
  }

  func testAmbiguousReceiptDoesNotAssumeEitherClientOwnsTheTargetEpisode() async throws {
    let clock = ClockBox()
    let reads = FreshReads()
    try await withService(availability: { _, fresh in
      reads.values.append(fresh)
      return .notOnServer
    }, now: { clock.now }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(
        submitted: true, seasonEpisode: "S02 E01-E10", confirmedDownloaders: ["fixture-client", "other-client"])
      backend.addOtherDownload(hash: "target-hash", seasonEpisode: "S02 E01-E10")
      let bothActive = await service.refresh(request)
      XCTAssertEqual(bothActive, .submissionUnconfirmed)
      let checkedAgain = await service.refresh(request)
      XCTAssertEqual(checkedAgain, .submissionUnconfirmed)
      XCTAssertEqual(reads.values, [true, false, false], "归属尚未确认时沿用媒体库缓存")

      backend.finishDownload("target-hash")
      clock.advance(by: EpisodeTrialService.missingDownloadLimit + 1)
      let onlyOtherClientActive = await service.start(request)
      XCTAssertEqual(onlyOtherClientActive, .submissionUnconfirmed)
      XCTAssertEqual(backend.scheduledJobs, [])
      XCTAssertEqual(backend.created.count, 1)

      backend.moveToQueue("target-hash")
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)
    }
  }

  /// 外部接手的下载已经在整理时也要记下阶段；任务退出队列后历史读不出来，
  /// 仍按已确认整理中继续 fresh 查库，入库后直接 ready。
  func testExternalOrganizingDownloadKeepsConfirmedStageAfterHistoryFailure() async throws {
    let availability = CachedAvailabilityBox()
    try await withService(availability: { _, fresh in availability.read(fresh: fresh) }) {
      _, service, _, request in
      backend.addDownload(hash: "target-hash", progress: 42)
      backend.moveToQueue("target-hash")
      let adopting = await service.refresh(request)
      XCTAssertEqual(adopting, .organizing)

      backend.organize("target-hash", succeeded: true)
      backend.failTransferHistory(true)
      let stillOrganizing = await service.refresh(request)
      XCTAssertEqual(stillOrganizing, .organizing, "外部接手后也要保留已确认的整理中")

      availability.live = .playable(server: "测试媒体库")
      let ready = await service.refresh(request)
      XCTAssertEqual(ready, .ready(server: "测试媒体库"))
    }
  }

  func testCurrentSeasonPackCanAppearAfterTheFirstDownloaderQuery() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02")
      backend.finishDownload("target-hash")

      // 刚加进下载器、下载列表里还没列出来：先按正在下载显示，不跳到整理再退回下载。
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .downloading(progress: nil))

      backend.setProgress("target-hash", 42)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: 42))
    }
  }

  func testSeasonPackRightAfterSearchShowsDownloadingAndThenTheRingWithoutDetours() async throws {
    // 实测：搜完提交了季包，下载器里还没列出来时卡片先跳到“整理”，列出来后又退回只有速率的下载，再变成进度环。
    try await withService { api, service, _, request in
      _ = await service.start(request)
      // 搜索期间就读好下载器类型。
      try await waitUntil { api.cachedEpisodeTrialDownloadClients() != nil }
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.finishDownload("target-hash")
      let notListedYet = await service.refresh(request)
      XCTAssertEqual(notListedYet, .downloading(progress: nil), "还没列出来：按正在下载显示，不跳到整理")

      backend.setDownloadMetrics("target-hash")
      backend.setProgress("target-hash", 42)
      let listed = await service.refresh(request)
      guard case .downloadingResource(let progress, _, _) = listed else { return XCTFail("\(listed)") }
      XCTAssertEqual(progress, 42, "一列出来就画进度环，不先显示一轮速率")
    }
  }

  func testOrganizationIsNudgedAtMostTwiceWhenTheDownloadKeepsDisappearing() async throws {
    // 下载器读不出来时 MoviePilot 可能给空列表：任务时有时无，不能每次消失都叫一次整个整理任务。
    // 最多两次：还没看到任务时一次（可能很快就下完了），看到它在下以后再补一次（下完要整理）。
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.finishDownload("target-hash")
      _ = await service.refresh(request)
      try await waitUntil { backend.scheduledJobs.count == 1 }

      for _ in 0..<3 {
        backend.setProgress("target-hash", 50)
        _ = await service.refresh(request)
        backend.finishDownload("target-hash")
        _ = await service.refresh(request)
      }
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(backend.scheduledJobs, ["transfer", "transfer"])
    }
  }

  func testCurrentReceiptRecognizesDownloadWithAbsoluteEpisodeNumberInTitle() async throws {
    try await withService(episodeNumber: 3) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, episodeNumber: 3, seasonEpisode: "S01 E15")

      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: 42))
      XCTAssertEqual(backend.searched.last?["start_episode"] as? Int, 3)
    }
  }

  func testOldTransferRecordDoesNotSettleNewTrialForTheSameEpisode() async throws {
    for succeeded in [false, true] {
      backend.reset()
      backend.organize("target-hash", succeeded: succeeded, date: "2026-11-21 12:04:59")
      try await withService { api, service, _, request in
        _ = try await api.fetchEpisodeTrialDownloadClients()
        _ = await service.start(request)
        backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")

        let downloading = await service.refresh(request)
        XCTAssertEqual(downloading, .downloadingResource(progress: 42))

        backend.moveToQueue("target-hash", keepDownloading: true)
        _ = await service.refresh(request)
        try await waitUntil { service.progress[request.key] == .organizing }
        let organizing = await service.refresh(request)
        XCTAssertEqual(organizing, .organizing)

        backend.organize("target-hash", succeeded: true)
        let organized = await service.refresh(request)
        XCTAssertEqual(organized, .waitingForLibrary)
      }
    }
  }

  func testFirstSeasonQueueUsesReportedSeasonWhenNumericSeasonIsMissing() async throws {
    try await withService(season: 1) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, season: 1, seasonEpisode: "S01")
      backend.moveToQueue("target-hash", season: nil, seasonEpisode: "S01 E05")

      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)
    }
  }

  func testCurrentTrialWaitsForThePackWhenItResumesAfterFinishing() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: 42))

      backend.finishDownload("target-hash")
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .waitingForOrganization)
      try await waitUntil { backend.scheduledJobs == ["transfer"] }

      // 正式订阅在整理之前给同一下载任务追加选集。
      backend.setProgress("target-hash", 30)
      let waiting = await service.refresh(request)
      XCTAssertEqual(waiting, .downloadingResource(progress: 30))

      clock.advance(by: EpisodeTrialService.missingDownloadLimit + 1)
      let stillWaiting = await service.refresh(request)
      XCTAssertEqual(stillWaiting, .downloadingResource(progress: 30))
      let checkedAgain = await service.start(request)
      XCTAssertEqual(checkedAgain, .downloadingResource(progress: 30))
      XCTAssertEqual(backend.searched.count, 1)
      XCTAssertEqual(backend.scheduledJobs, ["transfer"])

      backend.finishDownload("target-hash")
      let finishedAgain = await service.refresh(request)
      XCTAssertEqual(finishedAgain, .waitingForOrganization, "资源包再次下完后等待整理")
      backend.moveToQueue("target-hash")
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)
    }
  }

  func testUnrelatedSameHashActivityDoesNotExtendAnExternalDownloadsConfirmation() async throws {
    let clock = ClockBox()
    backend.addDownload(hash: "earlier-hash", progress: 42)
    try await withService(now: { clock.now }) { _, service, _, request in
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))

      backend.finishDownload("earlier-hash")
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .waitingForOrganization)

      backend.addDownload(hash: "earlier-hash", progress: 30, seasonEpisode: "S02 E01-E10")
      clock.advance(by: EpisodeTrialService.missingDownloadLimit)
      let expired = await service.refresh(request)
      XCTAssertEqual(expired, EpisodeTrialService.downloadGone)

      let retry = await service.start(request)
      XCTAssertEqual(retry, .searching)
      XCTAssertEqual(backend.searched.compactMap { $0["start_episode"] as? Int }, [5])
    }
  }

  func testStartingAgainIsNotBlockedByADownloadThatIsGone() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.finishDownload("target-hash")
      let again = await service.start(request)
      XCTAssertEqual(again, .searching)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 2)
    }
  }

  func testDeletingTheDownloadInTVEndsTheTrialRightAway() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)

      // 同一个 hash 在别的下载器上删掉的不算：认的是这次试看提交到的那台。
      backend.finishDownload("target-hash")
      await service.downloadTaskDeleted(hash: "target-hash", downloader: "other-client")
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)

      await service.downloadTaskDeleted(hash: "TARGET-HASH", downloader: "fixture-client")
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertFalse(snapshot.isTracked, "不用等查不到下载的期限")
      XCTAssertEqual(snapshot.progress, EpisodeTrialService.downloadDeleted)
      let refreshed = await service.refresh(request)
      XCTAssertEqual(refreshed, EpisodeTrialService.downloadDeleted, "结局留着，直到用户重新试看")

      let again = await service.start(request)
      XCTAssertEqual(again, .searching)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe" }.count, 2)
    }
  }

  func testDeletingASeasonPackWhileTheEpisodeIsOrganizingLeavesItToTheOrganizeQueue() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }

      // 季包还在下，这一集已经在整理：删掉下载不能直接写“下载任务已经删除”，交给整理收尾。
      backend.finishDownload("target-hash")
      await service.downloadTaskDeleted(hash: "target-hash", downloader: "fixture-client")
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertTrue(snapshot.isTracked)
      XCTAssertEqual(snapshot.progress, .organizing)

      // 文件随下载一起删掉，整理失败。
      backend.organize("target-hash", succeeded: false)
      var current = await service.refresh(request)
      for _ in 0..<50 where current != .concluded(.organizationFailed) {
        try await Task.sleep(for: .milliseconds(20))
        current = await service.refresh(request)
      }
      XCTAssertEqual(current, .concluded(.organizationFailed))
    }
  }

  func testDeletingASeasonPackBeforeTVSeesTheEpisodeInTheOrganizeQueueStillFollowsTheOrganizing() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      _ = await service.refresh(request)
      XCTAssertNotEqual(service.progress[request.key], .organizing)

      // MoviePilot 已经把这一集排进整理队列，TV 还没查到；这时用户删掉了季包。
      backend.moveToQueue("target-hash")
      await service.downloadTaskDeleted(hash: "target-hash", downloader: "fixture-client")
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(snapshot.progress, .organizing, "照整理队列走，不写“下载任务已经删除”")
      XCTAssertTrue(snapshot.isTracked)

      // 整理成功：接着等入库。
      backend.organize("target-hash", succeeded: true)
      var current = await service.refresh(request)
      for _ in 0..<50 where current != .waitingForLibrary {
        try await Task.sleep(for: .milliseconds(20))
        current = await service.refresh(request)
      }
      XCTAssertEqual(current, .waitingForLibrary)
    }
  }

  func testDeletingTheDownloadJustAsTheEpisodeFinishesOrganizingKeepsWaitingForTheLibrary() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)

      // 删除后核对时，整理历史读到的还是空的；紧接着这一集整理完、移出队列，再读队列也是空的。
      backend.moveToQueue("target-hash")
      backend.organizeRightAfterNextHistoryRead("target-hash")
      let before = backend.requestLog.count
      await service.downloadTaskDeleted(hash: "target-hash", downloader: "fixture-client")
      let historyReads = backend.requestLog.dropFirst(before).filter { $0 == "GET history/transfer" }.count
      XCTAssertEqual(historyReads, 2, "队列没命中后又查了一次整理记录")
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(snapshot.progress, .waitingForLibrary, "结束前再查一次整理记录，不写“下载任务已经删除”")
      XCTAssertTrue(snapshot.isTracked)
    }
  }

  func testRetrySucceedingBetweenHistoryAndQueueReadsIsNotReportedAsOrganizationFailure() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)

      // 上一次整理失败留下了记录；这一轮读完整理历史后，MoviePilot 重试成功、移出队列，再读队列是空的。
      backend.organize("target-hash", succeeded: false)
      backend.prependTransferRecords(1, unfilteredOnly: true)
      backend.organizeRightAfterNextHistoryRead("target-hash")
      let before = backend.requestLog.count
      let current = await service.refresh(request)
      let reads = backend.requestLog.dropFirst(before)
      let queue = try XCTUnwrap(reads.firstIndex(of: "GET transfer/queue"))
      XCTAssertTrue(reads[..<queue].contains("GET history/transfer"))
      XCTAssertTrue(reads[queue...].contains("GET history/transfer"), "写整理失败前，按读完队列后的整理记录再看一次")
      XCTAssertEqual(current, .waitingForLibrary, "重试已经成功，不能写“整理失败”")
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
    }
  }

  func testOrganizingFinishedBetweenHistoryAndQueueReadsGoesStraightToTheLibrary() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      _ = await service.refresh(request)
      backend.moveToQueue("target-hash")
      let organizing = await service.refresh(request)
      XCTAssertEqual(organizing, .organizing)

      // 读完整理历史（还是空的）后这一集整理完、移出队列，再读队列也是空的。
      backend.organizeRightAfterNextHistoryRead("target-hash")
      let current = await service.refresh(request)
      XCTAssertEqual(current, .waitingForLibrary, "退出整理中之前按读完队列后的记录再看一次，不退回等整理")
    }
  }

  func testSeasonPackOrganizedBetweenBackgroundHistoryAndQueueReadsDoesNotFallBackToTheDownload() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.moveToQueue("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil { service.progress[request.key] == .organizing }
      try await waitUntil { !service.isCheckingOrganizationForTesting(request.key) }

      // 后台核对读完整理历史（还是空的）后，这一集整理完、移出队列；同包其他集还在下。
      backend.organizeRightAfterNextHistoryRead("target-hash", keepDownloading: true)
      _ = await service.refresh(request)
      try await waitUntil {
        !backend.hasPendingOrganizeAfterHistoryRead && !service.isCheckingOrganizationForTesting(request.key)
      }
      XCTAssertEqual(service.progress[request.key], .waitingForLibrary, "不退回下载进度，也不等下一轮核对")
    }
  }

  func testExternalSeasonPackStillDownloadingAfterAFailedOrganizationKeepsWaiting() async throws {
    // 别处提交的季包，这一集整理失败退出了队列，其余的集还在下：包下完 MoviePilot 会重新整理，
    // 不能按“查不到下载”计时，过了期限也不写“一直没有等到这一集开始整理”。
    let clock = ClockBox()
    backend.addDownload(hash: "pack-hash", progress: 30, seasonEpisode: "S02")
    backend.moveToQueue("pack-hash", keepDownloading: true)
    try await withService(now: { clock.now }) { _, service, _, request in
      let adopted = await service.refresh(request)
      XCTAssertEqual(adopted, .organizing)

      backend.organize("pack-hash", succeeded: false, keepDownloading: true)
      let failed = await service.refresh(request)
      XCTAssertEqual(failed, .waitingForOrganization)

      clock.advance(by: EpisodeTrialService.missingDownloadLimit + 1)
      let later = await service.refresh(request)
      XCTAssertEqual(later, .waitingForOrganization)
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)
    }
  }

  func testFirstMissingCheckAfterTheGraceLeavesTheRetryForALateDownload() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.finishDownload("target-hash")
      let notListedYet = await service.refresh(request)
      XCTAssertEqual(notListedYet, .downloading(progress: nil))
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"])

      clock.advance(by: EpisodeTrialService.downloadAppearGrace)
      let afterGrace = await service.refresh(request)
      XCTAssertEqual(afterGrace, .waitingForOrganization)
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"], "第一次查空留一轮给下载器")

      clock.advance(by: 5)
      backend.setProgress("target-hash", 42)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42))
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"], "任务已出现，等下完再催")

      backend.finishDownload("target-hash")
      let finished = await service.refresh(request)
      XCTAssertEqual(finished, .waitingForOrganization)
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer", "transfer"])
    }
  }

  func testOrganizationIsNudgedAgainAfterConfirmingTheDownloadNeverAppeared() async throws {
    let clock = ClockBox()
    try await withService(now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true)
      backend.finishDownload("target-hash")
      let notListedYet = await service.refresh(request)
      XCTAssertEqual(notListedYet, .downloading(progress: nil))
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"])

      clock.advance(by: EpisodeTrialService.downloadAppearGrace)
      let afterGrace = await service.refresh(request)
      XCTAssertEqual(afterGrace, .waitingForOrganization)
      backend.hold("GET history/transfer")
      let immediateRefresh = Task { await service.refresh(request) }
      do {
        defer { backend.releaseHold() }
        try await waitUntil { backend.isHolding }
        clock.advance(by: 5)
      }
      _ = await immediateRefresh.value
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"], "整理历史较慢时，连刷也不能提前用掉补催机会")

      backend.failDownloader(true)
      _ = await service.refresh(request)
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer"], "查询失败不算确认查空")

      clock.advance(by: 5)
      backend.failDownloader(false)
      _ = await service.refresh(request)
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer", "transfer"], "恢复查询后仍查空，补催一次")

      _ = await service.refresh(request)
      await service.waitForNudgesForTesting()
      XCTAssertEqual(backend.scheduledJobs, ["transfer", "transfer"], "只补这一次")
    }
  }

  func testDeletingADownloadFromElsewhereLeavesNoTrialEnding() async throws {
    // 打开面板时接上的是别的入口在下的这一集，用户没按过「试看」：删掉后只是不再跟，不显示“试看结束”。
    backend.addDownload(hash: "earlier-hash", progress: 30)
    try await withService { _, service, _, request in
      let shown = await service.refresh(request)
      XCTAssertEqual(shown, .downloading(progress: 30))
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).isTracked)

      backend.finishDownload("earlier-hash")
      await service.downloadTaskDeleted(hash: "earlier-hash", downloader: "fixture-client")
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertFalse(snapshot.isTracked)
      XCTAssertNil(snapshot.progress, "没有结局，可以照常试看")
    }
  }

  func testPermanentFailureCleansUpInsteadOfRetrying() async throws {
    let scenarios: [(String, () -> Void, String)] = [
      ("普通订阅", { FakeMoviePilot.shared.overrideOnCreate("best_version", 1) }, "试看订阅没有按普通订阅创建，已停止试看"),
      ("集数", { FakeMoviePilot.shared.overrideOnCreate("start_episode", 4) }, "试看订阅的集数和要试看的这一集对不上，已停止试看"),
    ]
    for (name, scenario, message) in scenarios {
      backend.reset()
      scenario()
      let sleeper = ScriptedSleeper(drive: [.proceed])
      try await withService(sleep: sleeper.sleep) { _, service, _, request in
        let start = await service.start(request)
        XCTAssertEqual(start, .concluded(.failed(message)), name)
        XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81", name)
        XCTAssertFalse(backend.mutations.contains("POST subscribe/search/81"), name)
        XCTAssertTrue(service.credentials.isEmpty, "\(name)：不留下凭据定时重试")
        let later = await service.refresh(request)
        XCTAssertEqual(later, .concluded(.failed(message)), name)
      }
    }
  }

  func testWriteThatMoviePilotDidNotKeepIsCleanedUp() async throws {
    // 试看规则现在只写这些字段；挑一个仍由规则写入的排除项，让后端写回时丢掉它。
    backend.dropOnWrite("exclude")
    try await withService(rule: EpisodeTrialRule(exclude: "预告", filterGroups: nil)) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .concluded(.failed("MoviePilot 没有按试看规则保存这条订阅，已停止试看")))
      XCTAssertFalse(backend.mutations.contains("POST subscribe/search/81"))
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81", "认得出是自己写过的订阅，删掉而不是留下带规则的暂停订阅")
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testTrialClaimedByMarkerIsHandedToTheBackgroundDrive() async throws {
    backend.loseCreateReceipt(afterStoring: true)
    let sleeper = ScriptedSleeper()
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      _ = await service.start(request)
      XCTAssertNil(service.credentials.first?.subscriptionID)
      let claimed = await service.refresh(request)
      XCTAssertEqual(claimed, .searching)
      XCTAssertEqual(service.credentials.first?.subscriptionID, 81)
      try await waitUntil { sleeper.driveCount == 1 }
    }
  }

  func testUnreadCreateReceiptIsHandedToTheBackgroundDrive() async throws {
    backend.failReadBackAfterCreate()
    let sleeper = ScriptedSleeper()
    try await withService(sleep: sleeper.sleep) { api, service, defaults, request in
      let start = await service.start(request)
      XCTAssertEqual(start, EpisodeTrialService.unconfirmedQuery)
      XCTAssertEqual(service.credentials.first?.subscriptionID, 81, "回执给的 ID 先记进凭据")
      try await waitUntil { sleeper.driveCount == 1 }
      service.tearDown()

      let resumed = EpisodeTrialService(
        api: api, defaults: defaults, sleep: ScriptedSleeper(drive: [.proceed]).sleep
      ) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      try await waitUntil { backend.mutations.contains("POST subscribe/search/81") }
      XCTAssertEqual(
        backend.mutations, ["POST subscribe", "PUT subscribe/status/81", "PUT subscribe", "POST subscribe/search/81"],
        "后台对账接着暂停、写规则、补搜")
    }
  }

  func testTrialFromADoubanPageFollowsTheTMDBIdentityMoviePilotSaves() async throws {
    backend.convertIdentityOnCreate()
    let media = MediaInfo(tmdb_id: 91, douban_id: "3500", source: "douban", title: "试看测试", type: "电视剧")
    try await withService(media: media) { _, service, _, request in
      XCTAssertEqual(request.identity, MediaIdentity(source: "douban", mediaId: "3500"))
      let start = await service.start(request)
      XCTAssertEqual(start, .searching, "MoviePilot 换成 TMDB 身份后仍认得是本机的试看订阅")
      XCTAssertEqual(backend.created.first?["media_source"] as? String, "douban")

      backend.finishSearch(submitted: true)
      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloading(progress: 42), "下载记录上是 TMDB 身份也能接着看")
    }
  }

  func testMissingSearchBatchEndsTheTrial() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.loseBatch()
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.batchLost)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      XCTAssertTrue(service.credentials.isEmpty)
      XCTAssertFalse(service.remindsSubscription(episodeKey: request.key, seasonKey: request.seasonKey))
    }
  }

  func testCancelWithMissingSearchBatchDeletesTheTrial() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.loseBatch()
      let done = await service.cancelTrial(subscriptionID: 81)
      XCTAssertEqual(done, .done, "找不到这次搜索时不再等它结束")
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.cancelled)
    }
  }

  func testSearchBatchNetworkFailureIsNotTreatedAsMissing() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      backend.failBatchQuery()
      let failed = await service.refresh(request)
      XCTAssertEqual(failed, EpisodeTrialService.unconfirmedQuery)
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"), "网络失败下次再查，不删订阅")
      XCTAssertEqual(service.credentials.count, 1)
    }
  }

  func testOnlyHTTPNotFoundCanRetireTheTrialBatch() async throws {
    try await withService { _, service, _, request in
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      let writes = backend.mutations
      for status in [429, 500, 502, 200] {
        backend.rejectBatchQuery(status: status)
        let result = await service.refresh(request)
        XCTAssertEqual(result, EpisodeTrialService.unconfirmedQuery, "HTTP \(status)")
        XCTAssertEqual(service.credentials.count, 1)
        XCTAssertEqual(backend.mutations, writes, "无法核实批次时不能删除或重新补搜")
      }
      backend.loseBatch()
      let ended = await service.refresh(request)
      XCTAssertEqual(ended, EpisodeTrialService.batchLost)
      XCTAssertEqual(backend.mutations, writes + ["DELETE subscribe/81"])
      XCTAssertTrue(service.credentials.isEmpty)
    }
  }

  func testCurrentUserNotFoundKeepsSearchingTrial() async throws {
    try await checkTrialAfterMissingProbe(cancelling: false)
  }

  func testCurrentUserNotFoundKeepsCancellingTrial() async throws {
    try await checkTrialAfterMissingProbe(cancelling: true)
  }

  private func checkTrialAfterMissingProbe(cancelling: Bool) async throws {
    try await withService { api, service, _, request in
      api.authenticationRetryDelaysForTesting = []
      let started = await service.start(request)
      XCTAssertEqual(started, .searching)
      let writes = backend.mutations
      // 已确认 v3 的业务 403 可以直接结束请求。用 401 触发当前用户探测。
      let previousRequests = backend.requestLog.count
      backend.rejectBatchQuery(status: 401)
      if cancelling {
        let outcome = await service.cancelTrial(subscriptionID: 81)
        XCTAssertEqual(outcome, .pending)
      } else {
        let result = await service.refresh(request)
        XCTAssertEqual(result, EpisodeTrialService.unconfirmedQuery)
      }
      XCTAssertTrue(backend.requestLog.dropFirst(previousRequests).contains("GET user/current"))
      XCTAssertTrue(api.isValid)
      XCTAssertEqual(service.credentials.first?.batchID, FakeMoviePilot.batchID)
      XCTAssertEqual(backend.mutations, writes)

      backend.rejectBatchQuery(status: nil)
      let recovered = await service.refresh(request)
      XCTAssertEqual(recovered, cancelling ? .cancelling : .searching)
      let cancel = "PUT subscribe/execution/batches/\(FakeMoviePilot.batchID)/cancel"
      XCTAssertEqual(backend.mutations, cancelling ? writes + [cancel] : writes)
    }
  }

  func testWaitingForTheSearchReadsOnlyTheTrialSubscription() async throws {
    try await withService { _, service, _, request in
      _ = await service.start(request)
      let listReads = backend.subscriptionListReads
      let searching = await service.refresh(request)
      XCTAssertEqual(searching, .searching)
      XCTAssertEqual(backend.subscriptionListReads, listReads, "补搜发出后按 ID 读这一条，不拉整份列表")

      backend.edit(81, "keyword", "用户改的")
      let released = await service.refresh(request)
      XCTAssertEqual(released, EpisodeTrialService.released, "按 ID 读也认得出别处改过")
      XCTAssertFalse(backend.mutations.contains("DELETE subscribe/81"))
    }
  }

  // MARK: - 版本门槛

  func testVersionGateFollowsNewBehaviorPolarity() {
    XCTAssertFalse(EpisodeTrialAvailability.supports(backendVersion: BackendVersion(nil)))
    XCTAssertFalse(EpisodeTrialAvailability.supports(backendVersion: BackendVersion("v3.2.9")))
    XCTAssertFalse(EpisodeTrialAvailability.supports(backendVersion: BackendVersion("unknown")))
    XCTAssertTrue(EpisodeTrialAvailability.supports(backendVersion: BackendVersion("v3.2.10")))
    XCTAssertTrue(EpisodeTrialAvailability.supports(backendVersion: BackendVersion("v3.2.10-1")))
    XCTAssertTrue(EpisodeTrialAvailability.supports(backendVersion: BackendVersion("v3.3.0")))
    XCTAssertFalse(EpisodeTrialAvailability.isAvailable(canRequestSuperUserEndpoints: false, backendVersion: BackendVersion("v3.3.0")))
  }

  func testUnsupportedBackendNeverTouchesServer() async throws {
    for version in ["v3.2.9", nil] as [String?] {
      backend.reset()
      try await withService { api, service, _, request in
        api.settingsForTesting?.BACKEND_VERSION = version
        let result = await service.start(request)
        XCTAssertEqual(result, .unavailable(EpisodeTrialAvailability.requirementMessage))
        XCTAssertEqual(backend.requestCount, 0)
      }
    }
  }

  func testTemporaryVersionFailureKeepsTrialProgressWithoutSubmittingAgain() async throws {
    try await withService { api, service, _, request in
      let initial = await service.start(request)
      XCTAssertEqual(initial, .searching)
      let before = backend.mutations
      api.authenticationRetryDelaysForTesting = []
      try api.fixtureManager.acceptBaseSettings(
        nil, from: api, credential: api.session.credentialID,
        failure: VerificationFailure(reason: .offline, underlying: URLError(.notConnectedToInternet)))
      XCTAssertNil(api.backendVersion.confirmed)
      let refreshed = await service.refresh(request)
      XCTAssertEqual(refreshed, initial)
      XCTAssertEqual(service.progress[request.key], initial)
      XCTAssertEqual(backend.mutations, before)
    }
  }

  func testBackgroundDoesNotSubmitPendingSearchOnUnsupportedBackend() async throws {
    for version in ["v3.2.9", nil] as [String?] {
      backend.reset()
      backend.loseSearchReceipt(afterQueueing: false)
      try await withService { api, service, defaults, request in
        _ = await service.start(request)
        XCTAssertNil(service.credentials.first?.batchID)
        let legacyKey = "\(try XCTUnwrap(api.session.account?.trialKey)).credentials"
        defaults.set(try JSONEncoder().encode(service.credentials), forKey: legacyKey)
        service.tearDown()

        backend.loseSearchReceipt(afterQueueing: nil)
        api.settingsForTesting?.BACKEND_VERSION = version
        let sleeper = ScriptedSleeper(drive: [.proceed])
        let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
        defer { resumed.tearDown() }
        let unavailable = EpisodeTrialProgress.unavailable(EpisodeTrialAvailability.requirementMessage)
        try await waitUntil { resumed.progress[request.key] == unavailable }
        XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)

        let cancelled = await resumed.cancelTrial(subscriptionID: 81)
        XCTAssertEqual(cancelled, .done)
        XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
      }
    }
  }

  func testBackgroundRecoversAcceptedSearchOnUnsupportedBackend() async throws {
    backend.loseSearchReceipt(afterQueueing: true)
    try await withService { api, service, defaults, request in
      _ = await service.start(request)
      XCTAssertNil(service.credentials.first?.batchID)
      service.tearDown()

      api.settingsForTesting?.BACKEND_VERSION = "v3.2.9"
      backend.finishSearch(submitted: false)
      let sleeper = ScriptedSleeper(drive: [.proceed])
      let resumed = EpisodeTrialService(api: api, defaults: defaults, sleep: sleeper.sleep) { _, _ in .notOnServer }
      defer { resumed.tearDown() }
      try await waitUntil { resumed.progress[request.key] == .concluded(.noEligibleResource) }
      XCTAssertTrue(resumed.credentials.isEmpty)
      XCTAssertEqual(backend.mutations.filter { $0 == "POST subscribe/search/81" }.count, 1)
      XCTAssertEqual(backend.mutations.last, "DELETE subscribe/81")
    }
  }

  // MARK: - 规则

  /// 补好规则后，试看订阅引用试看组，排在继承的默认组之后；试看时只读，不再写规则。
  func testTrialUsesPriorityGroupAfterSetup() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, request in
      let setup = await service.addFilterRules()
      XCTAssertEqual(setup, .ready)
      XCTAssertEqual(backend.createdRuleIDs.count, EpisodeTrialFilterProvisioning.rules.count)
      XCTAssertEqual(backend.ruleGroupNames, [EpisodeTrialFilterProvisioning.groupName])
      let writes = backend.ruleWriteAttemptCount
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertEqual(backend.ruleWriteAttemptCount, writes, "试看时不写规则")
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(
        searched["filter_groups"] as? [String], ["MP默认组", EpisodeTrialFilterProvisioning.groupName],
        "试看组排在继承的默认组之后，继承的组照样筛选")
      XCTAssertEqual(searched["quality"] as? String, "", "试看组生效时放宽画质")
    }
  }

  /// 后台补齐只在试看可用时跑：管理员、版本够才写；同一会话只跑一次。
  func testBackgroundSetupRunsOnceWhenTrialIsAvailable() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, _ in
      service.setUpFilterRulesIfAvailable()
      for _ in 0..<300 where backend.ruleGroupNames.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(backend.ruleGroupNames, [EpisodeTrialFilterProvisioning.groupName])
      let writes = backend.ruleWriteAttemptCount
      service.setUpFilterRulesIfAvailable()
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(backend.ruleWriteAttemptCount, writes, "本会话已经补好，不再重复")
    }

    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB"), superUser: false) { _, service, _, _ in
      service.setUpFilterRulesIfAvailable()
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0, "非管理员不写服务器配置")
    }
  }

  /// 服务器上还没有试看组（没补上或被删了）：试看不等、不建，只去掉试看组，保留继承的组和画质限制。
  func testTrialWithoutPriorityGroupKeepsMoviePilotDefaults() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, request in
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0, "试看时不建规则")
      let searched = try XCTUnwrap(backend.searched.first)
      let groups = searched["filter_groups"] as? [String] ?? []
      XCTAssertFalse(groups.contains(EpisodeTrialFilterProvisioning.groupName), "不引用不存在的组")
      XCTAssertTrue(groups.contains("MP默认组"), "不能清掉继承的默认过滤组")
      XCTAssertEqual(searched["quality"] as? String, "MP 默认质量", "没用上试看组时保留画质限制")
    }
  }

  /// 打开设置页只读取候选项，不在服务器上创建规则。
  func testOpeningRuleEditorDoesNotWriteProvisioning() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { api, service, _, _ in
      let editor = EpisodeTrialRuleViewModel(service: service, apiService: api)
      await editor.load()
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0, "打开设置页不写服务器")
    }
  }

  /// 服务器上的同名组被用户改过：不覆盖、不补建，照用。
  func testModifiedGroupIsUsedAsIs() async throws {
    backend.reset()
    backend.seedRuleGroup(
      name: EpisodeTrialFilterProvisioning.groupName, ruleString: "tvTrialSeeders70&1080P", mediaType: "动漫")
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, request in
      let setup = await service.addFilterRules()
      XCTAssertEqual(setup, .ready)
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0, "组已存在就不写，也不补建它下面的规则")
      XCTAssertTrue(service.hasSeenFilterGroup, "原本就有的组也算见过，之后被删同样不再自动添加")
      _ = await service.start(request)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(searched["filter_groups"] as? [String], ["MP默认组", EpisodeTrialFilterProvisioning.groupName])
      XCTAssertEqual(
        searched["quality"] as? String, "MP 默认质量", "组被限定成动漫，对这部剧不一定生效，不放宽画质")
    }
  }

  /// 本机试看规则没选试看组时不自动写服务器；重新选上并保存后才补。
  func testBackgroundSetupWaitsUntilTrialGroupIsSelected() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB", filterGroups: nil)) { _, service, _, _ in
      service.setUpFilterRulesIfAvailable()
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0, "没选试看组不动服务器")
      try service.saveRule(EpisodeTrialRule(sites: [7], include: "WEB"))
      for _ in 0..<300 where backend.ruleGroupNames.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(backend.ruleGroupNames, [EpisodeTrialFilterProvisioning.groupName], "选上并保存后补上")
    }
  }

  /// 后台正在添加时按「添加试看规则组」：等后台这轮结束再看结果，不重复提交，也不报失败。
  func testManualAddWaitsForBackgroundSetup() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, _ in
      service.setUpFilterRulesIfAvailable()
      let outcome = await service.addFilterRulesFromSettings()
      XCTAssertEqual(outcome, .ready)
      XCTAssertEqual(backend.ruleWriteAttemptCount, EpisodeTrialFilterProvisioning.rules.count + 1, "只建一次")
    }
  }

  /// 自动添加过的组被删了：不再自动添加；下一次试看按默认规则走，弹窗关掉才算提示过；手动添加后不再提示。
  func testDeletedGroupIsNotReAddedAndIsNoticedOnce() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { api, service, _, request in
      let added = await service.addFilterRules()
      XCTAssertEqual(added, .ready)
      XCTAssertTrue(service.hasSeenFilterGroup)
      let first = EpisodeTrialRuleViewModel(service: service, apiService: api)
      await first.load()
      XCTAssertEqual(first.trialGroupStatus, .present)
      backend.removeRuleGroup(name: EpisodeTrialFilterProvisioning.groupName)
      let writes = backend.ruleWriteAttemptCount

      service.setUpFilterRulesIfAvailable()
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(backend.ruleWriteAttemptCount, writes, "删掉的组不再自动添加")

      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertFalse((searched["filter_groups"] as? [String] ?? []).contains(EpisodeTrialFilterProvisioning.groupName))
      XCTAssertEqual(searched["quality"] as? String, "MP 默认质量")
      XCTAssertTrue(service.needsFilterGroupDeletedNotice(for: request.key), "发起试看后弹窗说明")
      XCTAssertTrue(service.needsFilterGroupDeletedNotice(for: request.key), "弹窗没关掉前不算提示过")
      XCTAssertFalse(service.needsFilterGroupDeletedNotice(for: "其他集"), "只对这次准备订阅时发现缺组的集提示")

      let editor = EpisodeTrialRuleViewModel(service: service, apiService: api)
      await editor.load()
      XCTAssertEqual(editor.trialGroupStatus, .missing(wasDeleted: true), "设置页说明是被删了")
      XCTAssertTrue(service.needsFilterGroupDeletedNotice(for: request.key), "旧的选项不能清掉删除提示")
      await editor.addTrialGroup()
      XCTAssertEqual(editor.trialGroupStatus, .present)
      XCTAssertNil(editor.addTrialGroupError)
      XCTAssertTrue(backend.ruleGroupNames.contains(EpisodeTrialFilterProvisioning.groupName), "手动添加回来")
      XCTAssertFalse(service.needsFilterGroupDeletedNotice(for: request.key), "加回来以后不再提示已删除")
    }
  }

  /// 还没添加过（后台没补上）时试看不提示，设置页说明还没有并提供添加。
  func testMissingGroupNeverAddedIsNotNoticed() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { api, service, _, request in
      _ = await service.start(request)
      XCTAssertFalse(service.needsFilterGroupDeletedNotice(for: request.key))
      let editor = EpisodeTrialRuleViewModel(service: service, apiService: api)
      await editor.load()
      XCTAssertEqual(editor.trialGroupStatus, .missing(wasDeleted: false))
    }
  }

  /// 补过一次之后只读不写；没有超管权限时完全不碰服务器配置；写入失败时记下说明。
  func testProvisioningIsIdempotentAndSkippedWithoutSuperUser() async throws {
    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, _ in
      let first = await service.addFilterRules()
      XCTAssertEqual(first, .ready)
      let writes = backend.ruleWriteAttemptCount
      XCTAssertGreaterThan(writes, 0)
      let second = await service.addFilterRules()
      XCTAssertEqual(second, .ready)
      XCTAssertEqual(backend.ruleWriteAttemptCount, writes, "补过之后不再重复写")
    }

    backend.reset()
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB"), superUser: false) { _, service, _, _ in
      let outcome = await service.addFilterRules()
      XCTAssertEqual(outcome, .skipped)
      XCTAssertEqual(backend.ruleWriteAttemptCount, 0, "非超管不写服务器配置")
    }

    backend.reset()
    backend.failRuleWrites(true)
    defer { backend.failRuleWrites(false) }
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { api, service, _, _ in
      guard case .failed = await service.addFilterRules() else { return XCTFail("写入失败要报告") }
      XCTAssertFalse(service.hasSeenFilterGroup, "没加上不算见过，之后还会自动再试")
      let editor = EpisodeTrialRuleViewModel(service: service, apiService: api)
      await editor.addTrialGroup()
      XCTAssertTrue(editor.addTrialGroupError?.hasPrefix("没有添加成功：") == true, "手动添加失败时说明原因")
    }
  }

  /// 默认订阅配置没配组时，订阅原本用全局「订阅规则组」；带上试看组后要显式保留它们。
  func testPriorityGroupKeepsGlobalSubscribeGroups() async throws {
    backend.reset()
    backend.setFilterGroups(inherited: nil, global: ["中字", "排除原盘"])
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, request in
      _ = await service.addFilterRules()
      _ = await service.start(request)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(
        searched["filter_groups"] as? [String], ["中字", "排除原盘", EpisodeTrialFilterProvisioning.groupName])
    }
  }

  /// 读不到全局订阅规则组时不知道用户原本的筛选：不用试看组，也不放宽画质。
  func testUnreadableGlobalGroupsFallBackWithoutPriorityGroup() async throws {
    backend.reset()
    backend.setFilterGroups(inherited: nil, global: ["中字"], globalFails: true)
    try await withService(rule: EpisodeTrialRule(sites: [7], include: "WEB")) { _, service, _, request in
      _ = await service.addFilterRules()
      let start = await service.start(request)
      XCTAssertEqual(start, .searching)
      let searched = try XCTUnwrap(backend.searched.first)
      let groups = searched["filter_groups"] as? [String] ?? []
      XCTAssertFalse(groups.contains(EpisodeTrialFilterProvisioning.groupName))
      XCTAssertEqual(searched["quality"] as? String, "MP 默认质量")
    }
  }

  /// 试看规则里另选了组时用用户选的组，试看组排最后。
  func testUserSelectedGroupsReplaceInheritedOnes() async throws {
    backend.reset()
    let rule = EpisodeTrialRule(
      sites: [7], include: "WEB", filterGroups: [EpisodeTrialFilterProvisioning.groupName, "我的组"])
    try await withService(rule: rule) { _, service, _, request in
      _ = await service.addFilterRules()
      _ = await service.start(request)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(searched["filter_groups"] as? [String], ["我的组", EpisodeTrialFilterProvisioning.groupName])
    }
  }

  func testWithoutSavedRuleTrialKeepsMoviePilotDefaults() async throws {
    try await withService(rule: nil) { _, service, _, request in
      XCTAssertTrue(service.rule.isDefault)
      _ = await service.start(request)
      let searched = try XCTUnwrap(backend.searched.first)
      XCTAssertEqual(searched["include"] as? String, "MP 默认包含", "包含规则从拒绝所有资源换回默认配置")
    }
  }

  func testSavedRuleIsPublishedAndKeptForTheAccount() async throws {
    try await withService(rule: nil) { api, service, defaults, _ in
      let rule = EpisodeTrialRule(sites: [3], include: "1080[pi]", filterGroups: nil, downloader: "qb")
      try service.saveRule(rule)
      XCTAssertEqual(service.rule, rule)

      let reopened = EpisodeTrialService(api: api, defaults: defaults) { _, _ in .notOnServer }
      defer { reopened.tearDown() }
      XCTAssertEqual(reopened.rule, rule)

      service.tearDown()
      XCTAssertThrowsError(try service.saveRule(EpisodeTrialRule()), "拆除后的服务不能再写规则")
      XCTAssertEqual(reopened.rule, rule)
    }
  }

  func testRuleRoundTripsThroughTheEditingDraft() {
    let rule = EpisodeTrialRule(
      sites: [9, 2], searchByIMDb: true, include: "简中", exclude: "预告", filterGroups: ["高清"],
      downloader: "qb", savePath: "/tv")
    var draft = Subscribe(id: nil, name: "试看规则", type: "电视剧")
    rule.apply(to: &draft)
    XCTAssertEqual(
      EpisodeTrialRule(settingsOf: draft),
      EpisodeTrialRule(
        sites: [2, 9], searchByIMDb: true, include: "简中", exclude: "预告", filterGroups: ["高清"],
        downloader: "qb", savePath: "/tv"))

    // 选「默认」或清空输入框，都回到未指定。
    draft.sites = []
    draft.filter_groups = []
    draft.include = ""
    draft.search_imdbid = 0
    let cleared = EpisodeTrialRule(settingsOf: draft)
    XCTAssertNil(cleared.sites)
    XCTAssertNil(cleared.filterGroups)
    XCTAssertNil(cleared.include)
    XCTAssertFalse(cleared.searchByIMDb)

    // 默认规则写进草稿再读回，仍是默认：包含默认过滤组。
    var defaultDraft = Subscribe(id: nil, name: "试看规则", type: "电视剧")
    EpisodeTrialRule().apply(to: &defaultDraft)
    XCTAssertTrue(EpisodeTrialRule(settingsOf: defaultDraft).isDefault)
  }

  func testTrialNoticeTextsFollowContextAndCancellation() {
    typealias Notice = EpisodeTrialHoldNotice
    XCTAssertEqual(Notice.title(isCancelling: false), Notice.title)
    XCTAssertEqual(Notice.title(isCancelling: true), Notice.cancellingTitle)
    XCTAssertEqual(Notice.cancelButtonTitle(for: .manage), Notice.cancelTitle)
    XCTAssertEqual(Notice.cancelButtonTitle(for: .subscribe), Notice.cancelAndSubscribeTitle)
    for context in [Notice.Context.manage, .subscribe] {
      XCTAssertEqual(Notice.message(for: context, isCancelling: true, canCancel: true), Notice.cancellingMessage)
    }
    XCTAssertEqual(Notice.message(for: .manage, isCancelling: false, canCancel: true), Notice.manageMessage)
    XCTAssertEqual(Notice.message(for: .manage, isCancelling: false, canCancel: false), Notice.infoMessage)
    XCTAssertEqual(Notice.message(for: .subscribe, isCancelling: false, canCancel: true), Notice.subscribeMessage)
    XCTAssertEqual(Notice.message(for: .subscribe, isCancelling: false, canCancel: false), Notice.waitMessage)
  }

  /// 试看规则里质量、分辨率、特效不指定时沿用 MoviePilot 默认订阅配置，叫「默认」而不是「全部」。
  func testTrialRuleNamesUnspecifiedChoicesDefault() {
    for choices in [SubscribeRuleChoices.quality, SubscribeRuleChoices.resolution, SubscribeRuleChoices.effect] {
      let options = SubscribeRuleFieldRow.choiceOptions(
        choices, unspecifiedTitle: EpisodeTrialRuleViewModel.unspecifiedChoiceTitle)
      XCTAssertEqual(options.first?.title, "默认")
      XCTAssertEqual(options.first?.value, "")
      XCTAssertEqual(options.dropFirst().map(\.title), choices.dropFirst().map(\.title))
    }
  }

  /// 规则组按数组顺序执行：勾选、取消勾选都不打乱原来的顺序，新勾的接在后面。
  func testFilterGroupSelectionKeepsTheOrder() {
    let options = ["高清", "中字", "TV试看优先", "做种多"]
    let pick = SubscribeRuleChoices.filterGroups
    XCTAssertEqual(pick(["做种多", "高清"], ["做种多", "高清", "中字"], options), ["做种多", "高清", "中字"])
    XCTAssertEqual(pick(["做种多", "中字", "高清"], ["做种多", "高清"], options), ["做种多", "高清"], "取消一个不动其余顺序")
    XCTAssertEqual(pick(nil, ["中字", "高清"], options), ["高清", "中字"], "一次选多个时按选项顺序")
    XCTAssertEqual(pick(["已删除的组"], ["已删除的组", "高清"], options), ["已删除的组", "高清"], "服务器上没有的旧组照原样留着")
    for _ in 0..<20 {
      XCTAssertEqual(pick(["c", "a", "b"], ["a", "b", "c"], []), ["c", "a", "b"], "不随集合的遍历顺序变化")
    }
  }

  func testRuleEditorSavesOnlyWhenAsked() async throws {
    try await withService(rule: nil) { api, service, _, _ in
      try service.saveRule(EpisodeTrialRule(filterGroups: nil, downloader: "qb"))
      let editor = EpisodeTrialRuleViewModel(service: service, apiService: api)
      XCTAssertEqual(editor.draft.downloader, "qb")

      editor.draft.downloader = ""
      editor.draft.save_path = "/tv"
      XCTAssertEqual(service.rule, EpisodeTrialRule(filterGroups: nil, downloader: "qb"), "改草稿不写规则，按 Menu 关掉就不保存")

      XCTAssertTrue(editor.save())
      XCTAssertEqual(service.rule, EpisodeTrialRule(filterGroups: nil, savePath: "/tv"))

      service.tearDown()
      editor.draft.save_path = "/tv"
      XCTAssertFalse(editor.save())
      XCTAssertNotNil(editor.saveErrorMessage)
    }
  }

  // MARK: - 页面轮询和入库提示

  func testPollNeverStartsATrial() async throws {
    let sleeper = ScriptedSleeper()
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let page = try await openPage(service, request)
      try await Task.sleep(for: .milliseconds(100))
      page.cancel()
      await page.value
      XCTAssertEqual(service.progress[request.key], .notStarted)
      XCTAssertEqual(backend.mutations, [])
      XCTAssertEqual(sleeper.delays, [], "没有要跟的事时不轮询")
    }
  }

  func testPollKeepsRefreshingWhileTheTrialRuns() async throws {
    let sleeper = ScriptedSleeper(polls: [.proceed, .suspend])
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let page = try await openPage(service, request)
      _ = await service.start(request)
      try await waitUntil { sleeper.delays.count == 2 }
      let whileVisible = sleeper.delays
      page.cancel()
      await page.value
      XCTAssertEqual(whileVisible, [.seconds(5), .seconds(5)])
    }
  }

  func testPollFollowsAnExistingSubscriptionSlowlyAndNotInBackground() async throws {
    backend.addFormal(state: "R")
    let sleeper = ScriptedSleeper(polls: [.suspend])
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let page = try await openPage(service, request)
      try await waitUntil { sleeper.delays.count == 1 }
      XCTAssertEqual(sleeper.delays, [EpisodeTrialService.slowPollInterval])
      page.cancel()
      await page.value
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertEqual(sleeper.delays.count, 1, "离开页面后不在后台等正式订阅")
    }
  }

  func testEarlyStreamingRequiresVerifiedAdminAndSupportedEdition() async throws {
    try await withService { api, service, _, _ in
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .oldServer)
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      api.settingsForTesting?.APP_EDITION = "lite"
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .unsupported)
      XCTAssertFalse(backend.requestLog.contains { $0.contains("plugin/") })
    }
    try await withFamily(version: "v3.4.1") { _, service, _ in
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .administrator)
      XCTAssertFalse(backend.requestLog.contains { $0.contains("plugin/") })
    }
  }

  func testTrialDetectionSeparatesUnsupportedMissingAndTemporaryFailures() async throws {
    try await withService { api, service, _, _ in
      api.settingsForTesting?.BACKEND_VERSION = "v3.5.0"
      for (status, result) in [(404, TrialStreamClient.Detection.install), (503, .unknown),
        (0, .unknown), (200, .available(["fixture-client"]))] {
        backend.setTrialCapabilityStatus(status)
        await service.detectStreaming()
        XCTAssertEqual(service.streamDetection, result)
      }
      XCTAssertEqual(backend.requestLog.filter { $0.contains("TrialStream/capabilities") }.count, 4)
      XCTAssertEqual(backend.requestLog.filter { $0.contains("login/") }.count, 0)
    }
  }

  func testTrialDetectionOnMountAndEnteringSettingsFindsNewPlugin() async throws {
    try await withService { api, _, _, _ in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      let service = api.sessionScope.episodeTrial
      backend.setTrialCapabilityStatus(404)
      let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(rootView: TrialStreamDetection(api: api, inSettings: false))
      window.rootViewController = host
      window.isHidden = false
      defer { window.isHidden = true; window.rootViewController = nil }
      try await waitUntil { service.streamDetection == .install }
      backend.setTrialCapabilityStatus(200)
      host.rootView = TrialStreamDetection(api: api, inSettings: true)
      try await waitUntil { service.streamDetection == .available(["fixture-client"]) }
      XCTAssertEqual(backend.requestLog.filter { $0.contains("TrialStream/capabilities") }.count, 2)
    }
  }

  func testTrialRuntimeCanOnlyDelayAPositiveForecast() {
    let predicted = TrialStreamClient.Status(state: "startable", retry_after_s: 2,
      source_id: "sample", size_bytes: 9000, minimum_duration_s: 2401)
    XCTAssertFalse(predicted.fits(episodeMinutes: 40))
    XCTAssertTrue(predicted.fits(episodeMinutes: 41))
    XCTAssertTrue(predicted.fits(episodeMinutes: nil))
    let unknown = TrialStreamClient.Status(state: "startable", retry_after_s: 2,
      source_id: "sample", size_bytes: 9000, minimum_duration_s: nil)
    XCTAssertFalse(unknown.fits(episodeMinutes: 100))
  }

  func testTrialManualCheckSupersedesPendingForegroundDetection() async throws {
    try await withService { api, service, _, _ in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      backend.hold("GET plugin/TrialStream/capabilities")
      let foreground = Task { await service.detectStreaming() }
      try await waitUntil { backend.isHolding }
      // 在途检测使用的是旧快照。设置页发现本地版本需要重新核实。
      api.settingsForTesting?.BACKEND_VERSION = "v3.3.5"
      backend.upgradeTrialServer()
      let release = Task { @MainActor in self.backend.releaseHold() }
      await service.detectStreaming(refreshVersion: true)
      await release.value
      await foreground.value
      XCTAssertEqual(service.streamDetection, .available(["fixture-client"]))
      XCTAssertTrue(api.backendVersion.confirmedSupports("3.4.1"))
    }
  }

  func testTrialManualCheckReadsAnUpgradedServer() async throws {
    try await withService { _, service, _, _ in
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .oldServer)
      backend.upgradeTrialServer()
      await service.detectStreaming(refreshVersion: true)
      XCTAssertEqual(service.streamDetection, .available(["fixture-client"]))
    }
  }

  func testTemporarySelectionMismatchCanRecoverWithoutReopeningPage() async throws {
    try await withService { api, _, _, _ in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      let target = TrialStreamClient.Target(history_id: 2, subscription_id: 81, created_at: FakeMoviePilot.subscribedAt,
        media_source: "themoviedb", media_id: "91", season: 2, episode: 5, episode_group: nil,
        downloader: "fixture-client", season_packs: true)
      let client = TrialStreamClient()
      let now = Date()
      var offered = [Bool]()
      @MainActor func poll(after seconds: TimeInterval) {
        client.poll(api, key: "episode", target: target, episodeMinutes: 20, checkedAt: now.addingTimeInterval(seconds)) {
          offer, _ in offered.append(offer != nil)
        }
      }
      backend.delaySelectionOnce()
      poll(after: 0)
      try await waitUntil { offered.count == 1 }
      poll(after: 5)
      poll(after: 10)
      try await waitUntil { offered.count == 2 }
      XCTAssertEqual(offered, [false, true])
      XCTAssertEqual(backend.requestLog.filter { $0 == "POST plugin/TrialStream/status" }.count, 2)
    }
  }

  func testTrialStatusBackoffIsBoundedAndDoesNotLogUnknownServerText() throws {
    let now = Date()
    func decode(_ fields: String) throws -> TrialStreamClient.Status {
      try JSONDecoder().decode(TrialStreamClient.Status.self, from: Data(fields.utf8))
    }
    let legacy = try decode(#"{"state":"unsupported","retry_after_s":2}"#)
    XCTAssertEqual(legacy.nextCheck(after: now), now.addingTimeInterval(15))
    let transient = try decode(#"{"state":"gone","reason":"task_missing","retryable":true,"retry_after_s":9999}"#)
    XCTAssertEqual(transient.nextCheck(after: now), now.addingTimeInterval(30))
    XCTAssertTrue(transient.diagnostic(episodeMinutes: nil).contains("task_missing"))
    let blocked = try decode(#"{"state":"unsupported","reason":"container","retryable":false,"retry_after_s":2}"#)
    XCTAssertEqual(blocked.nextCheck(after: now), .distantFuture)
    let unknown = try decode(#"{"state":"waiting","reason":"/private/secret","size_bytes":10,"completed_bytes":11,"retry_after_s":1}"#)
    XCTAssertFalse(unknown.diagnostic(episodeMinutes: nil).contains("secret"))
    XCTAssertNil(unknown.filePercent)
    let waiting = try decode(#"{"state":"waiting","size_bytes":100,"completed_bytes":0,"retry_after_s":2}"#)
    XCTAssertEqual(waiting.filePercent, 0)
  }

  func testTrialCapabilityContract() throws {
    func result(_ version: String?, _ reason: String? = nil) throws -> TrialStreamClient.Detection {
      var data: [String: Any] = ["protocol_version": 1, "enabled": reason == nil,
        "eligible": reason == nil, "downloaders": ["qb"], "containers": ["mp4"]]
      data["plugin_version"] = version
      data["reason"] = reason
      return try TrialStreamClient.capability(JSONSerialization.data(withJSONObject: data))
    }
    XCTAssertEqual(try result(nil), .upgrade)
    XCTAssertEqual(try result("0.1.8"), .upgrade)
    XCTAssertEqual(try result("0.1.9", "disabled"), .install)
    XCTAssertEqual(try result("0.1.9", "configuration"), .configuration)
    XCTAssertEqual(try result("0.1.9", "unsupported"), .unsupported)
    XCTAssertEqual(try result("0.1.10"), .available(["qb"]))
    XCTAssertThrowsError(try TrialStreamClient.capability(Data("{}".utf8)))
  }

  func testTrialPluginProbeDenialCanRetryWithoutRecoveringLogin() async throws {
    try await withService { api, _, _, _ in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      backend.rejectTrialPlugin()
      let credential = api.session.credentialID
      let one = await TrialStreamClient.detect(api, credential: credential)
      let two = await TrialStreamClient.detect(api, credential: credential)
      XCTAssertEqual(one, .unknown)
      XCTAssertEqual(two, .unknown)
      XCTAssertEqual(api.session.credentialID, credential)
      XCTAssertTrue(api.isLoggedIn)
      XCTAssertEqual(backend.requestLog.filter { $0.contains("plugin/") || $0.contains("login/") },
        ["GET plugin/TrialStream/capabilities", "GET plugin/TrialStream/capabilities"])
    }
  }

  func testStreamOfferKeepsMatchedDoubanDownloadIdentity() async throws {
    let media = MediaInfo(tmdb_id: 91, douban_id: "3500", source: "douban", title: "试看测试", type: "电视剧")
    let sleeper = ScriptedSleeper(polls: [.run {
      FakeMoviePilot.shared.finishSearch(submitted: true, mediaSource: "douban", mediaID: "3500")
    }, .suspend])
    try await withService(sleep: sleeper.sleep, media: media) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      XCTAssertEqual(offer.target.media_source, "douban")
      XCTAssertEqual(offer.target.media_id, "3500")
      XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).canStreamEarly)
    }
  }

  func testTemporaryDetectionFailureKeepsSeasonPackOfferAndRetriesWhilePageIsOpen() async throws {
    let clock = ClockBox()
    let (resume, resumePoll) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let sleeper = ScriptedSleeper(polls: [.run {
      FakeMoviePilot.shared.finishSearch(submitted: true, seasonEpisode: "S02 E01-E24")
    }, .run {
      var iterator = resume.makeAsyncIterator()
      _ = await iterator.next()
    }, .suspend])
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      backend.enableSeasonPacks(true)
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))

      for status in [503, 0] {
        backend.setTrialCapabilityStatus(status)
        await service.detectStreaming()
        XCTAssertEqual(service.streamDetection, .unknown)
        XCTAssertEqual(service.streamOffer(request.key), offer, "检测暂时失败不能撤下还有效的入口")
        XCTAssertTrue(service.snapshot(key: request.key, seasonKey: request.seasonKey).canStreamEarly)
      }
      backend.setTrialCapabilityStatus(200)
      clock.advance(by: 16)
      XCTAssertNil(service.streamOffer(request.key), "没有新的状态时入口仍会过期")
      resumePoll.yield()
      try await waitUntil { service.streamDetection == .available(["fixture-client"], seasonPacks: true) }
      try await waitUntil { service.streamOffer(request.key) != nil }
    }
  }

  func testStatusHiccupKeepsOfferButDenialWithdrawsIt() async throws {
    let clock = ClockBox()
    let sleeper = ScriptedSleeper(polls: [.run { FakeMoviePilot.shared.finishSearch(submitted: true) }, .suspend])
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))

      backend.failTrialStatus([503, 0])
      clock.advance(by: 10)
      await service.detectStreaming()
      try await waitUntil { service.streamOfferCheckedAtForTesting(request.key) == clock.now }
      XCTAssertEqual(service.streamOffer(request.key), offer)
      XCTAssertEqual(backend.requestLog.filter { $0 == "POST plugin/TrialStream/status" }.count, 4)

      backend.failTrialStatus([403])
      await service.detectStreaming()
      try await waitUntil { service.streamOffer(request.key) == nil }
      XCTAssertFalse(service.snapshot(key: request.key, seasonKey: request.seasonKey).canStreamEarly)
    }
  }

  private func playbackOffer(_ api: APIService) -> TrialStreamClient.Offer {
    api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
    let target = TrialStreamClient.Target(history_id: 2, subscription_id: 81, created_at: FakeMoviePilot.subscribedAt,
      media_source: "themoviedb", media_id: "91", season: 2, episode: 5, episode_group: nil, downloader: "fixture-client")
    return TrialStreamClient.Offer(key: "episode", target: target, source: "fixture-src", size: 9000,
      credential: api.session.credentialID, snapshot: api.sessionSnapshot())
  }

  private func renewTrialAccount(_ api: APIService, pending: Bool = false) throws {
    let user = try XCTUnwrap(api.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("renewed"))
    api.authenticationRetryDelaysForTesting = []
    api.fixtureManager.replaceSession(
      baseURL: api.baseURL, token: user.access_token, currentUser: user, username: "fixture", password: nil,
      persist: false, source: .renewal, check: AccountCheck(owner: pending ? .unavailable : .denied(403), settings: api.settings))
    XCTAssertEqual(api.session.ownership.pending, pending)
  }

  func testTrialReaderChallengeWaitsForSameAccountVerification() async throws {
    try await withService { api, _, _, _ in
      let offer = playbackOffer(api)
      let lease = try await TrialStreamClient.open(api, offer: offer)
      let session = TrialTicketSession(api: api, offer: offer, lease: lease)
      let playback = TrialPlayback(stream: lease.stream)
      session.bind(playback)
      defer { playback.stop(); session.cancel() }
      try renewTrialAccount(api, pending: true)
      let challenge = Task { await playback.player.trialRenewal?(["X-Trial-Ticket": lease.stream.ticket]) }
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertTrue(backend.renewalRequests.isEmpty)
      try api.fixtureManager.acceptProbe(
        from: api, credential: api.session.credentialID, user: api.currentUser,
        check: AccountCheck(owner: .denied(403), settings: api.settings))
      await challenge.value
      XCTAssertEqual(session.lease.stream.ticket, "rotated")
      XCTAssertTrue(backend.authorized("POST plugin/TrialStream/open", as: "renewed"))
    }
  }

  func testTrialReaderChallengeReusesRequestWhenCredentialChangesInFlight() async throws {
    try await withService { api, _, _, _ in
      let offer = playbackOffer(api)
      let lease = try await TrialStreamClient.open(api, offer: offer)
      let session = TrialTicketSession(api: api, offer: offer, lease: lease)
      let playback = TrialPlayback(stream: lease.stream)
      session.bind(playback)
      defer { playback.stop(); session.cancel() }
      backend.hold("POST plugin/TrialStream/open")
      let challenge = Task { await playback.player.trialRenewal?(["X-Trial-Ticket": lease.stream.ticket]) }
      do {
        defer { backend.releaseHold() }
        try await waitUntil { self.backend.isHolding }
        try renewTrialAccount(api)
      }
      await challenge.value
      XCTAssertEqual(session.lease.stream.ticket, "rotated")
      XCTAssertEqual(backend.renewalRequests.count, 2)
      XCTAssertEqual(Set(backend.renewalRequests).count, 1)
      XCTAssertTrue(backend.authorized("POST plugin/TrialStream/open", as: "renewed"))
    }
  }

  func testProactiveTrialRenewalStopsWhenReplacementCredentialIsRefused() async throws {
    try await withService { api, _, _, _ in
      let offer = playbackOffer(api)
      let opened = try await TrialStreamClient.open(api, offer: offer)
      let lease = TrialStreamClient.Lease(stream: opened.stream, sessionID: opened.sessionID,
        expires: Date().addingTimeInterval(30), supportsHandoff: true)
      let session = TrialTicketSession(api: api, offer: offer, lease: lease)
      let playback = TrialPlayback(stream: lease.stream)
      defer { playback.stop(); session.cancel() }
      backend.failRenewals([401, 403])
      backend.hold("POST plugin/TrialStream/open")
      let renewal = Task { try await session.maintain(playback) }
      do {
        defer { backend.releaseHold() }
        try await waitUntil { self.backend.isHolding }
        try renewTrialAccount(api)
      }
      do {
        try await renewal.value
        XCTFail("新凭据被拒绝也必须退出，不能因这一轮换过凭据而吞掉错误")
      } catch APIError.authenticationChallenge(403, _) {}
      XCTAssertEqual(backend.renewalRequests.count, 2)
      XCTAssertEqual(Set(backend.renewalRequests).count, 1)
      XCTAssertTrue(backend.authorized("POST plugin/TrialStream/open", as: "renewed"))
    }
  }

  func testOrganizedRangeRetriesOnlyObsoleteCredentialAtSameOffset() async throws {
    for failure in [0, 401] {
      backend.reset()
      try await withService { api, _, _, _ in
        let offer = playbackOffer(api)
        let lease = try await TrialStreamClient.open(api, offer: offer)
        let prepared = try await TrialStreamClient.handoff(api, offer: offer, lease: lease, at: 0)
        let read = try XCTUnwrap(prepared)
        let initial = try await read(0)
        XCTAssertEqual(initial, FakeMoviePilot.trialVideo)
        backend.failTrialRange(failure)
        backend.hold("POST storage/download")
        let next = Task { try await read(173) }
        do {
          defer { backend.releaseHold() }
          try await waitUntil { self.backend.isHolding }
          try renewTrialAccount(api)
        }
        let bytes = try await next.value
        XCTAssertEqual(bytes, initial.dropFirst(173))
        XCTAssertTrue(backend.authorized("POST storage/download", as: "renewed"))
        backend.failTrialRange(401)
        do {
          _ = try await read(200)
          XCTFail("当前凭据被拒绝后不能重读")
        } catch DiscError.http(401) {}
        XCTAssertEqual(backend.requestLog.filter { $0 == "POST storage/download" }.count, 4)
      }
    }
  }

  func testTrialRenewsTicketWithNewCredentialAfterSameAccountRenewal() async throws {
    try await withService { api, _, _, _ in
      let offer = playbackOffer(api)
      let lease = try await TrialStreamClient.open(api, offer: offer)
      let session = TrialTicketSession(api: api, offer: offer, lease: lease)
      let player = TrialPlayback(stream: lease.stream)
      defer { player.stop(); session.cancel() }

      try renewTrialAccount(api, pending: true)
      XCTAssertNotEqual(api.session.credentialID, offer.credential)
      try await session.maintain(player)
      XCTAssertThrowsError(try TrialStreamClient.checkPlaying(api, offer)) {
        XCTAssertTrue(DiscError.canRetryRead($0), "核实期间按断线等待，不当作失去权限")
      }

      try api.fixtureManager.acceptProbe(
        from: api, credential: api.session.credentialID, user: api.currentUser,
        check: AccountCheck(owner: .denied(403), settings: api.settings))
      try await session.maintain(player)
      try await session.refresh(player)
      XCTAssertEqual(session.lease.stream.ticket, "rotated")
      XCTAssertEqual(session.lease.sessionID, lease.sessionID)

      api.settingsForTesting?.BACKEND_VERSION = "v3.3.5"
      do {
        try await session.maintain(player)
        XCTFail("明确不再支持时要结束播放")
      } catch {}
    }
  }

  func testTrialPlayerReportsExpiredEntryAndWaitsWhileInactive() async throws {
    let sleeper = ScriptedSleeper(polls: [.run { FakeMoviePilot.shared.finishSearch(submitted: true) }, .suspend])
    try await withService(sleep: sleeper.sleep) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      let expired = TrialStreamClient.Offer(key: offer.key, target: offer.target, source: offer.source,
        size: offer.size, credential: offer.credential, snapshot: offer.snapshot)

      let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
      let window = UIWindow(windowScene: scene)
      defer { window.isHidden = true; window.rootViewController = nil }
      var results = [Bool]()
      @MainActor func show(_ offer: TrialStreamClient.Offer, _ phase: ScenePhase) -> some View {
        TrialPlayerView(api: api, service: service, offer: offer, metadata: .init(title: "夏天")) { results.append($0) }
          .environment(\.scenePhase, phase).environmentObject(api)
      }
      window.rootViewController = UIHostingController(rootView: show(expired, .active))
      window.isHidden = false
      try await waitUntil { !results.isEmpty }
      XCTAssertEqual(results, [true], "入口过期要说明，不能悄悄关掉")

      results = []
      let host = UIHostingController(rootView: show(offer, .inactive))
      window.rootViewController = host
      try await waitUntil { backend.requestLog.contains("POST plugin/TrialStream/open") }
      try await Task.sleep(for: .milliseconds(600))
      XCTAssertEqual(results, [], "短暂不活跃时先等待")
      XCTAssertTrue(service.isOpening(offer))
      host.rootView = show(offer, .background)
      try await waitUntil { !results.isEmpty }
      XCTAssertEqual(results, [false], "用户离开 App 时不提示")
      XCTAssertFalse(service.isOpening(offer))
    }
  }

  func testDismissedTrialPanelOnlyWarnsForExpiredDownloadInSameSession() async throws {
    let clock = ClockBox()
    let sleeper = ScriptedSleeper(polls: [.run { FakeMoviePilot.shared.finishSearch(submitted: true) }, .suspend])
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      var warnings = 0
      @MainActor func confirm(_ snapshot: APIServiceSessionSnapshot, _ availability: EpisodeAvailability) -> TrialStreamClient.Offer? {
        let trial = service.snapshot(key: request.key, seasonKey: request.seasonKey)
        let entry = EpisodeEntry(availability: availability, trial: trial, trialBlock: nil)
        return service.confirmStreamOffer(offer.id, key: request.key, from: snapshot, entry: entry) { warnings += 1 }
      }
      XCTAssertEqual(confirm(offer.snapshot, .notOnServer), offer)
      XCTAssertNil(confirm(offer.snapshot, .playable(server: "入库完成")))
      clock.advance(by: 25)
      XCTAssertNil(confirm(.init(instanceID: UUID()), .notOnServer))
      XCTAssertNil(confirm(offer.snapshot, .playable(server: "入库完成")))
      XCTAssertEqual(warnings, 0)
      XCTAssertNil(confirm(offer.snapshot, .notOnServer))
      XCTAssertEqual(warnings, 1)
    }
  }

  func testStreamOfferExpiresAcrossPlaybackAndPageAbsenceButNotDuringOpen() async throws {
    let clock = ClockBox()
    let sleeper = ScriptedSleeper(polls: [.run { FakeMoviePilot.shared.finishSearch(submitted: true) }, .suspend])
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      clock.advance(by: 10)
      await service.detectStreaming()
      try await waitUntil { service.streamOfferCheckedAtForTesting(request.key) == clock.now }
      XCTAssertEqual(backend.requestLog.filter { $0 == "POST plugin/TrialStream/status" }.count, 2)
      clock.advance(by: 10)
      XCTAssertEqual(service.streamOffer(request.key), offer)
      XCTAssertTrue(service.beginStreaming(offer))
      clock.advance(by: 21)
      XCTAssertTrue(service.isOpening(offer))
      service.endStreaming(offer, failed: false)
      XCTAssertNil(service.streamOffer(request.key))
      XCTAssertFalse(service.beginStreaming(offer))
      await service.detectStreaming()
      try await waitUntil { service.streamOffer(request.key) != nil }
      let fresh = try XCTUnwrap(service.streamOffer(request.key))
      XCTAssertNotEqual(fresh.id, offer.id)
      page.cancel()
      await page.value
      clock.advance(by: 1)
      XCTAssertEqual(service.streamOffer(request.key), fresh)
      clock.advance(by: 20)
      XCTAssertNil(service.snapshot(key: request.key, seasonKey: request.seasonKey).streamID)
      XCTAssertFalse(service.beginStreaming(fresh))
    }
  }

  func testSingleEpisodeOpenSurvivesFailedSeasonPackCapabilityRecheck() async throws {
    let sleeper = ScriptedSleeper(polls: [.run { FakeMoviePilot.shared.finishSearch(submitted: true) }, .suspend])
    try await withService(sleep: sleeper.sleep) { api, service, _, request in
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      backend.enableSeasonPacks(true)
      await service.detectStreaming()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      XCTAssertEqual(offer.target.season_packs, true)
      XCTAssertTrue(service.beginStreaming(offer))
      backend.rejectTrialPlugin()
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .unknown)
      XCTAssertTrue(service.isOpening(offer))
      service.endStreaming(offer, failed: false)
      XCTAssertFalse(service.beginStreaming(offer))
    }
  }

  func testEarlyStreamingChecksVisibleReceiptAndOpensOnlyOnDemand() async throws {
    let sleeper = ScriptedSleeper(polls: [.run { FakeMoviePilot.shared.finishSearch(submitted: true) }, .suspend])
    try await withService(sleep: sleeper.sleep) { api, service, _, original in
      let request = try XCTUnwrap(EpisodeTrialRequest(
        media: original.media, episode: original.episode.fillingRuntime(serverSeconds: 1800)))
      api.settingsForTesting?.BACKEND_VERSION = "v3.4.1"
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .available(["fixture-client"]))
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil { service.streamOffer(request.key) != nil }
      let offer = try XCTUnwrap(service.streamOffer(request.key))
      XCTAssertEqual(offer.durationLimit, 1800)
      XCTAssertEqual(offer.target.history_id, 2)
      XCTAssertEqual(offer.target.subscription_id, 81)
      XCTAssertEqual(offer.target.created_at, FakeMoviePilot.subscribedAt)
      XCTAssertEqual(offer.target.episode, 5)
      XCTAssertEqual(offer.target.downloader, "fixture-client")
      XCTAssertEqual(backend.requestLog.filter { $0.contains("plugin/") }, [
        "GET plugin/TrialStream/capabilities", "POST plugin/TrialStream/status"
      ])
      let lease = try await TrialStreamClient.open(api, offer: offer)
      XCTAssertEqual(lease.stream.endpoint.path, "/api/v1/plugin/TrialStream")
      XCTAssertEqual(lease.stream.size, 9000)
      let session = TrialTicketSession(api: api, offer: offer, lease: lease)
      let player = TrialPlayback(stream: lease.stream)
      let a = Task { try await session.refresh(player) }
      let b = Task { try await session.refresh(player) }
      try await a.value
      try await b.value
      let next = session.lease
      XCTAssertEqual(backend.requestLog.filter { $0 == "POST plugin/TrialStream/open" }.count, 2)
      XCTAssertEqual(backend.trialOpenLimits, [1800, nil])
      player.stop()
      session.cancel()
      XCTAssertEqual(lease.sessionID, next.sessionID)
      XCTAssertNotEqual(lease.stream.ticket, next.stream.ticket)
      XCTAssertTrue(service.beginStreaming(offer))
      XCTAssertFalse(service.beginStreaming(offer))
      backend.rejectTrialPlugin()
      await service.detectStreaming()
      XCTAssertEqual(service.streamDetection, .unknown)
      XCTAssertTrue(service.isOpening(offer))
      service.endStreaming(offer, failed: false)
      XCTAssertFalse(service.isOpening(offer))
      XCTAssertNil(service.streamOffer(request.key))
      XCTAssertFalse(service.beginStreaming(offer))
    }
  }

  func testTrialRenewalReusesRequestAfterTimeoutAndUnavailableButStopsOnDenial() async throws {
    try await withService { api, _, _, _ in
      let offer = playbackOffer(api)
      let lease = try await TrialStreamClient.open(api, offer: offer)
      let session = TrialTicketSession(api: api, offer: offer, lease: lease)
      let player = TrialPlayback(stream: lease.stream)
      defer { player.stop(); session.cancel() }
      backend.failRenewals([0, 503])
      try await session.refresh(player)
      XCTAssertEqual(session.lease.stream.ticket, "rotated")
      XCTAssertEqual(backend.renewalRequests.count, 3)
      XCTAssertEqual(Set(backend.renewalRequests).count, 1)
      for status in [401, 403] {
        let before = backend.renewalRequests.count
        backend.failRenewals([status])
        do {
          try await session.refresh(player)
          XCTFail("登录失效后不能继续续期")
        } catch {
          XCTAssertEqual(backend.renewalRequests.count, before + 1)
        }
      }
      XCTAssertEqual(Set(backend.renewalRequests).count, 3)
    }
  }

  func testVisiblePageFollowsTheDownloadEveryFewSecondsAndTheBackgroundSlower() async throws {
    // 搜索、整理和入库状态在页面上快速推进，离开页面后继续确认入库。
    let sleeper = ScriptedSleeper(polls: [
      .run { FakeMoviePilot.shared.finishSearch(submitted: true) },
      .run { FakeMoviePilot.shared.finishDownload("target-hash") },
      .run { FakeMoviePilot.shared.moveToQueue("target-hash") },
      .run { FakeMoviePilot.shared.organize("target-hash", succeeded: true) },
      .suspend, .suspend,
    ])
    try await withService(sleep: sleeper.sleep) { _, service, _, request in
      let page = try await openPage(service, request)
      _ = await service.start(request)
      try await waitUntil { sleeper.delays.count == 5 }
      XCTAssertEqual(service.progress[request.key], .waitingForLibrary)
      XCTAssertEqual(sleeper.delays, [.seconds(5), .seconds(3), .seconds(5), .seconds(5), .seconds(5)])
      page.cancel()
      await page.value
      try await waitUntil { sleeper.delays.count == 6 }
      XCTAssertEqual(sleeper.delays.last, .seconds(30))
    }
  }

  func testVisibleResourcePackRefreshesProgressBetweenOrganizationChecks() async throws {
    let clock = ClockBox()
    let backend = self.backend
    let (nextPoll, resumePoll) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let (firstCheckDone, markFirstCheckDone) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let sleeper = ScriptedSleeper(polls: [
      .run { backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10") },
      .run {
        // 等第一轮整理核对结束（由测试确认后放行），再模拟快轮询。这两轮间隔不足 10 秒。
        var iterator = firstCheckDone.makeAsyncIterator()
        guard await iterator.next() != nil else { return }
        clock.advance(by: 3)
        backend.setProgress("target-hash", 56)
      },
      .run {
        clock.advance(by: 3)
        backend.setProgress("target-hash", 81)
      },
      .run {
        // 第 9 秒：离上次核对不到 10 秒，但差不到一个轮询间隔，这一轮就要核对（等到第 12 秒就晚了）。
        var iterator = nextPoll.makeAsyncIterator()
        guard await iterator.next() != nil else { return }
        clock.advance(by: 3)
        backend.moveToQueue("target-hash", keepDownloading: true)
      },
      .suspend,
    ])
    try await withService(sleep: sleeper.sleep, now: { clock.now }) { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      let page = try await openPage(service, request)
      defer { page.cancel() }
      _ = await service.start(request)
      try await waitUntil {
        backend.requestLog.contains("GET transfer/queue") && !service.isCheckingOrganizationForTesting(request.key)
      }
      markFirstCheckDone.yield()
      try await waitUntil { sleeper.delays.count == 4 }

      XCTAssertEqual(service.progress[request.key], .downloadingResource(progress: 81))
      XCTAssertEqual(sleeper.delays, [.seconds(5), .seconds(3), .seconds(3), .seconds(3)])
      let reads = backend.requestLog
      XCTAssertEqual(reads.filter { $0 == "GET download" }.count, 3)
      XCTAssertEqual(reads.filter { $0 == "GET transfer/queue" }.count, 1)

      resumePoll.yield()
      try await waitUntil { service.progress[request.key] == .organizing }
      XCTAssertEqual(service.progress[request.key], .organizing, "第 9 秒的这一轮核对到了整理中")
      XCTAssertEqual(backend.requestLog.filter { $0 == "GET transfer/queue" }.count, 2)
    }
  }

  func testViewingAnotherDownloadKeepsReadyNoticeForAdminAndMember() async throws {
    for member in [false, true] {
      backend.reset()
      backend.addDownload(hash: "shared", progress: 27)
      try await withFamily { manager, original, request in
        original.tearDown()
        if !member {
          let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
          XCTAssertTrue(manager.activateAccount(admin.id))
          await manager.current.verifyAccount(.startup)
        }
        let api = manager.current
        XCTAssertEqual(api.canRequestSuperUserEndpoints, !member)
        let notices = ReadyNoticeRecorder(api: api)
        let library = LibraryBox()
        let scans = LibraryScanRecorder()
        let sleeper = ScriptedSleeper(polls: [
          .suspend, .run { FakeMoviePilot.shared.finishDownload("shared") },
          .run { FakeMoviePilot.shared.organize("shared", succeeded: true) },
          .run { library.value = .playable(server: "测试媒体库") },
        ])
        let service = EpisodeTrialService(api: api, sleep: sleeper.sleep, libraryScan: scans.record) { _, _ in library.value }
        defer { service.tearDown() }
        let page = try await openPage(service, request)
        XCTAssertEqual(service.progress[request.key], .downloading(progress: 27))
        page.cancel()
        await page.value
        try await waitUntil { notices.messages.count == 1 }
        await service.waitForNudgesForTesting()
        XCTAssertEqual(service.progress[request.key], .ready(server: "测试媒体库"))
        XCTAssertTrue(backend.scheduledJobs.isEmpty)
        XCTAssertTrue(scans.scopes.isEmpty)
        XCTAssertTrue(backend.mutations.isEmpty)
      }
    }
  }

  func testLeavingThePageHandsOverAndAnnouncesWhenReady() async throws {
    let library = LibraryBox()
    // 第 1 次等待属于页面；页面离开后第 2 次属于后台跟踪，这时这一集已经入库。
    let sleeper = ScriptedSleeper(polls: [.suspend, .run {
      FakeMoviePilot.shared.finishSearch(submitted: true)
      library.value = .playable(server: "测试媒体库")
    }])
    try await withService(sleep: sleeper.sleep, availability: { _, _ in library.value }) { api, service, _, request in
      let notices = ReadyNoticeRecorder(api: api)
      let page = try await openPage(service, request)
      _ = await service.start(request)
      try await waitUntil { sleeper.delays.count == 1 }
      page.cancel()
      await page.value

      try await waitUntil { notices.messages.count == 1 }
      XCTAssertEqual(notices.messages, ["《试看测试》第 2 季第 5 集已入库，可以播放了。"])
    }
  }

  func testBackgroundTrialWaitsForConflictResolutionAndAnnouncesReady() async throws {
    let library = LibraryBox()
    let sleeper = ScriptedSleeper(polls: [
      .run { FakeMoviePilot.shared.finishSearch(submitted: true) },
      .run { FakeMoviePilot.shared.organize("target-hash", succeeded: true) },
      .run {
        var match = UncertainEpisodeMatch(season: 2, episode: 5, episodeGroup: nil, airDate: .unknown)
        match.identityConflict = true
        library.value = .uncertain(server: "测试媒体库", match: match)
      },
      .run { library.value = .playable(server: "测试媒体库") }
    ])
    try await withService(sleep: sleeper.sleep, availability: { _, _ in library.value }) { api, service, _, request in
      let notices = ReadyNoticeRecorder(api: api)
      _ = await service.start(request)
      try await waitUntil { notices.messages.count == 1 }
      XCTAssertEqual(service.progress[request.key], .ready(server: "测试媒体库"))
      XCTAssertEqual(sleeper.delays.count, 4)
    }
  }

  func testStartWithoutPageIsFollowedAndAnnounced() async throws {
    let library = LibraryBox()
    let sleeper = ScriptedSleeper(polls: [.run {
      FakeMoviePilot.shared.finishSearch(submitted: true)
      library.value = .playable(server: "测试媒体库")
    }])
    try await withService(sleep: sleeper.sleep, availability: { _, _ in library.value }) { api, service, _, request in
      let notices = ReadyNoticeRecorder(api: api)
      _ = await service.start(request)
      try await waitUntil { notices.messages.count == 1 }
      XCTAssertEqual(service.progress[request.key], .ready(server: "测试媒体库"))
    }
  }

  func testVisiblePageShowsReadyWithoutNotice() async throws {
    let library = LibraryBox()
    let sleeper = ScriptedSleeper(polls: [.run {
      FakeMoviePilot.shared.finishSearch(submitted: true)
      library.value = .playable(server: "测试媒体库")
    }])
    try await withService(sleep: sleeper.sleep, availability: { _, _ in library.value }) { api, service, _, request in
      let notices = ReadyNoticeRecorder(api: api)
      var refreshes = 0
      let observation = api.sessionScope.libraryContentChanges.sink { change in
        if change.concerns(request.media) { refreshes += 1 }
      }
      defer { observation.cancel() }
      let page = try await openPage(service, request)
      _ = await service.start(request)
      try await waitUntil { service.progress[request.key]?.isReady == true }
      _ = await service.refresh(request)
      page.cancel()
      await page.value
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertEqual(notices.messages, [])
      XCTAssertEqual(refreshes, 1, "页面可见也要刷新同剧详情，重复核对不重复刷新")
    }
  }

  /// 从没试看过、本来就在媒体库里的一集：页面在第一次刷新途中离开，也不提示“已入库”。
  func testLeavingMidRefreshDoesNotAnnounceAnEpisodeNeverTrialled() async throws {
    let checking = Flag()
    let availability: EpisodeTrialService.Availability = { _, _ in
      checking.isSet = true
      try? await Task.sleep(for: .milliseconds(200))
      return .playable(server: "测试媒体库")
    }
    try await withService(availability: availability) { api, service, _, request in
      let notices = ReadyNoticeRecorder(api: api)
      let page = Task { await service.poll(request) }
      try await waitUntil { checking.isSet }
      page.cancel()
      await page.value
      XCTAssertEqual(service.progress[request.key], .ready(server: "测试媒体库"))
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(notices.messages, [])
    }
  }

  /// 搜索、下载期间这一集进不了媒体库，按缓存查；要发起前和整理完等入库时才重读媒体服务器。
  func testLibraryIsReadFreshOnlyWhenItMayHaveChanged() async throws {
    let reads = FreshReads()
    try await withService(availability: { _, fresh in
      reads.values.append(fresh)
      return .notOnServer
    }) { _, service, _, request in
      _ = await service.start(request)
      _ = await service.refresh(request)
      backend.finishSearch(submitted: true)
      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      _ = await service.refresh(request)
      XCTAssertEqual(reads.values, [true, false, false, true])
    }
  }

  func testSeasonPackDownloadWithoutPercentageUsesCachedLibraryUntilOrganization() async throws {
    let reads = FreshReads()
    try await withService(availability: { _, fresh in
      reads.values.append(fresh)
      return .notOnServer
    }) { _, service, _, request in
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setProgress("target-hash", nil)
      let downloading = await service.refresh(request)
      let stillDownloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: nil))
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertNil(EpisodeEntry.trialIndicator(snapshot)?.fraction)
      XCTAssertEqual(EpisodeEntry.trialIndicator(snapshot)?.accessibilityLabel, "资源包下载中")
      XCTAssertEqual(stillDownloading, downloading)
      XCTAssertEqual(reads.values, [true, false, false])

      backend.organize("target-hash", succeeded: true)
      let organized = await service.refresh(request)
      XCTAssertEqual(organized, .waitingForLibrary)
      _ = await service.refresh(request)
      XCTAssertEqual(reads.values, [true, false, false, false, true])
    }
  }

  /// 季包拿不到合法百分比时仍保持资源包语义，并展示实时下载速率。
  func testSeasonPackWithoutPercentageKeepsResourceSemanticsAndSpeed() async throws {
    try await withService { api, service, _, request in
      _ = try await api.fetchEpisodeTrialDownloadClients()
      _ = await service.start(request)
      backend.finishSearch(submitted: true, seasonEpisode: "S02 E01-E10")
      backend.setDownloadMetrics("target-hash", speed: "1.5M")
      backend.setProgress("target-hash", nil)

      let downloading = await service.refresh(request)
      XCTAssertEqual(downloading, .downloadingResource(progress: nil, speed: "1.5M/s"))
      let snapshot = service.snapshot(key: request.key, seasonKey: request.seasonKey)
      XCTAssertEqual(EpisodeEntry.trialIndicator(snapshot)?.accessibilityLabel, "资源包下载中")
    }
  }

  // MARK: - 辅助

  /// 打开显示这一集的页面，等它第一次刷新完、进入等待。
  private func openPage(
    _ service: EpisodeTrialService, _ request: EpisodeTrialRequest
  ) async throws -> Task<Void, Never> {
    let page = Task { await service.poll(request) }
    try await waitUntil { service.progress[request.key] != nil }
    try await Task.sleep(for: .milliseconds(20))
    return page
  }

  private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<300 where !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition())
  }

  private func withService(
    library: EpisodeAvailability = .notOnServer,
    rule: EpisodeTrialRule? = EpisodeTrialRule(sites: [7], include: "WEB", filterGroups: nil),
    superUser: Bool = true,
    sleep: EpisodeTrialService.Sleep? = nil,
    libraryScan: EpisodeTrialService.LibraryScan? = nil,
    availability: EpisodeTrialService.Availability? = nil,
    now: @escaping @MainActor () -> Date = { Date() },
    downloadClientsCacheClock: @escaping () -> Date = Date.init,
    media: MediaInfo = MediaInfo(tmdb_id: 91, title: "试看测试", type: "电视剧"),
    season: Int = 2, episodeNumber: Int = 5,
    _ body: (APIService, EpisodeTrialService, UserDefaults, EpisodeTrialRequest) async throws -> Void
  ) async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let suite = "EpisodeTrialServiceTests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let api = APIService.isolatedTestingInstance { configuration in
      if FakeMoviePilot.shared.hasRedirect { configuration.timeoutIntervalForResource = 1 }
      return APIService.testingManager(configuration: configuration).current
    }
    api.episodeTrialDownloadClientsCacheClock = downloadClientsCacheClock
    let token = Token(
      access_token: "trial-fixture", token_type: "bearer", super_user: FlexibleBool(superUser),
      permissions: nil, user_id: 81, user_name: "fixture", avatar: nil)
    api.replaceSessionForTesting(baseURL: "https://episode-trial.local", token: token.access_token, currentUser: token)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")
    let availability = availability ?? { _, _ in library }
    // 规则按「之前已保存」放进存储再建服务，不经过 saveRule，免得保存触发后台补齐规则。
    if let rule, let profileKey = api.profileKey {
      defaults.set(try JSONEncoder().encode(rule), forKey: "\(AccountIdentity(profileKey: profileKey, owner: .unsupported).trialKey).rule")
    }
    let service = EpisodeTrialService(
      api: api, defaults: defaults, now: now, sleep: sleep ?? ScriptedSleeper().sleep,
      libraryScan: libraryScan ?? { _, _ in }, availability: availability)
    defer { service.tearDown() }
    if let rule { XCTAssertEqual(service.rule, rule, "测试规则要按已保存读进来") }
    let request = try XCTUnwrap(EpisodeTrialRequest(
      media: media,
      episode: MoviePilotEpisode(TmdbEpisode(id: 234, episodeNumber: episodeNumber), season: season, index: episodeNumber - 1)
    ))
    try await body(api, service, defaults, request)
  }
}

/// 服务里的等待按步骤编排。页面和后台跟踪的轮询（`polls`）、后台对账（`drive`）各有一串步骤，
/// 用完后挂起到被取消。`.proceed` 立即返回；`.run` 先改一下服务器再返回。
nonisolated private final class ScriptedSleeper: @unchecked Sendable {
  enum Step {
    case suspend
    case proceed
    case run(@Sendable () async -> Void)
  }

  private let lock = NSLock()
  private var requested: [Duration] = []
  private var drives = 0
  private var polls: [Step]
  private var drive: [Step]

  init(polls: [Step] = [], drive: [Step] = []) {
    self.polls = polls
    self.drive = drive
  }

  /// 轮询请求过的间隔（不含后台对账）。
  var delays: [Duration] { lock.withLock { requested } }
  var driveCount: Int { lock.withLock { drives } }

  var sleep: EpisodeTrialService.Sleep {
    { [self] delay in
      try Task.checkCancellation()
      let isDrive = delay == EpisodeTrialService.driveInterval
      let step = lock.withLock { () -> Step in
        if isDrive {
          drives += 1
          return drive.isEmpty ? .suspend : drive.removeFirst()
        }
        requested.append(delay)
        return polls.isEmpty ? .suspend : polls.removeFirst()
      }
      switch step {
      case .suspend: try await Task.sleep(for: .seconds(3600))
      case .proceed: return
      case .run(let change): await change()
      }
    }
  }
}

nonisolated private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = false

  var isSet: Bool {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

/// 测试控制的当前时间。
nonisolated private final class ClockBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = Date()

  var now: Date { lock.withLock { stored } }
  func advance(by interval: TimeInterval) { lock.withLock { stored.addTimeInterval(interval) } }
}

/// 记下试看服务叫媒体服务器入库的次数和范围。
@MainActor
private final class LibraryScanRecorder {
  private(set) var scopes: [LibraryScanRequest] = []
  private(set) var tmdbIDs: [Int] = []

  func record(_ context: EpisodePlaybackContext, _ scope: LibraryScanRequest) {
    scopes.append(scope)
    tmdbIDs.append(context.tmdbID)
  }
}

private final class FreshReads {
  var values: [Bool] = []
}

/// 测试改变的媒体库结果，后台跟踪的等待里会改它。
/// 模拟媒体库查询缓存：fresh 时才把 live 值写进缓存，非 fresh 沿用旧值。
@MainActor
private final class CachedAvailabilityBox {
  var live: EpisodeAvailability = .notOnServer
  private var cached: EpisodeAvailability = .notOnServer

  func read(fresh: Bool) -> EpisodeAvailability {
    if fresh { cached = live }
    return cached
  }
}

nonisolated private final class LibraryBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: EpisodeAvailability = .notOnServer

  var value: EpisodeAvailability {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

/// 记下某个 APIService 的试看服务发出的入库通知。
@MainActor
private final class ReadyNoticeRecorder {
  private(set) var messages: [String] = []
  private var observer: NSObjectProtocol?

  init(api: APIService) {
    observer = NotificationCenter.default.addObserver(
      forName: .episodeTrialDidBecomeReady, object: api, queue: .main
    ) { [weak self] notification in
      let message = notification.userInfo?[EpisodeTrialReadyNotice.messageKey] as? String
      MainActor.assumeIsolated { self?.messages.append(message ?? "") }
    }
  }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }
}

private final class EpisodeTrialURLProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "episode-trial.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let status: Int
    let body: Data
    do {
      (status, body) = (200, try FakeMoviePilot.shared.respond(to: request))
    } catch let redirect as FakeWriteRedirect {
      let target = redirect.toBatch
        ? URL(string: "https://episode-trial.local/api/v1/subscribe/execution/batches/\(FakeMoviePilot.batchID)")!
        : url.appendingPathComponent("result")
      let response = HTTPURLResponse(
        url: url, statusCode: redirect.toBatch ? 303 : 302, httpVersion: nil, headerFields: ["Location": target.absoluteString])!
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
      return
    } catch let error as FakeHTTPStatus {
      (status, body) = (error.code, (try? JSONSerialization.data(withJSONObject: ["detail": error.detail])) ?? Data())
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
      return
    }
    let range = status == 200 && url.path.hasSuffix("/storage/download")
    let headers = range ? ["Content-Type": "video/mp4", "Content-Range": "bytes 0-8999/9000"]
      : ["Content-Type": "application/json"]
    let response = HTTPURLResponse(
      url: url, statusCode: range ? 206 : status, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

nonisolated private struct FakeWriteRedirect: Error {
  var toBatch = false
}

/// 让替身返回一个 HTTP 错误状态，正文按 FastAPI 的 `detail` 格式。
nonisolated private struct FakeHTTPStatus: Error {
  let code: Int
  let detail: String
}

/// 按 MoviePilot 接口合同模拟的后端：订阅、搜索批次、下载历史、下载器、整理队列和整理历史。
/// 媒体都是 tmdb:91 第 2 季，试看的是第 5 集。
nonisolated private final class FakeMoviePilot: @unchecked Sendable {
  static let shared = FakeMoviePilot()
  static let batchID = "0123456789abcdef0123456789abcdef"
  /// 整理记录里整理后的文件路径。
  static let organizedPath = "/media/电视剧/国产剧/试看测试 (2025)/Season 2/试看测试 - S02E05.mkv"
  private static let finishedStates: Set<String> = ["completed", "failed", "cancelled", "skipped"]
  /// 新建订阅的添加时间，早于 `finishSearch` 写的下载记录。
  static let subscribedAt = "2026-11-21 12:00:00"

  private let lock = NSLock()
  private var offline = false
  func setOffline(_ value: Bool) { lock.withLock { offline = value } }
  private var rows: [Int: [String: Any]] = [:]
  private var nextID = 81
  private var batchState: String?
  private var batchSubmitted = 0
  private var history: [[String: Any]] = []
  private var historyOnSecondPage = false
  private var downloading: [String: Double?] = [:]
  private var downloadSeasonEpisodes: [String: String] = [:]
  private var downloadMetrics: [String: [String: Any]] = [:]
  private var downloaderType = "qbittorrent"
  private var otherDownloads: [String: String] = [:]
  /// 下载器按当前速度估的剩余时间（MoviePilot 的 `left_time`）。
  private var leftTimes: [String: String] = [:]
  private var offlineClient = false
  /// 下载器暂时连不上（查下载中的任务失败）。
  private var downloaderFails = false
  private var queue: [String: (episode: Int, season: Int?, seasonEpisode: String?, state: String?)] = [:]
  private var transfers: [String: (succeeded: Bool, date: String)] = [:]
  /// 整理历史接口暂时不可读。
  private var transferHistoryFails = false
  private var precedingTransfers = 0
  private var followingTransfers = 0
  private var newerTransfers = 0
  private var insertBeforeSecondPage = false
  private var aliasSuccessHash: String?
  private var failedTransferPage: Int?
  private var omitTransferTotal = false
  private var unfilteredTransfersOnly = false
  private var requestedTransferPages: [Int] = []
  var transferPages: [Int] { lock.withLock { requestedTransferPages } }

  func prependTransferRecords(
    _ count: Int, failPage: Int? = nil, omitTotal: Bool = false, unfilteredOnly: Bool = false, newer: Int = 0,
    insertBeforeSecondPage: Bool = false, following: Int = 0
  ) {
    lock.withLock {
      precedingTransfers = count
      followingTransfers = following
      newerTransfers = newer
      self.insertBeforeSecondPage = insertBeforeSecondPage
      unfilteredTransfersOnly = unfilteredOnly
      failedTransferPage = failPage
      omitTransferTotal = omitTotal
      requestedTransferPages = []
    }
  }

  func addSuccessUnderAlias(_ hash: String) {
    lock.withLock { aliasSuccessHash = hash }
  }

  private var organizesAfterHistoryRead: (hash: String, keepsDownloading: Bool)?
  private var downloadClientsFail = false
  private var transferQueueFails = false
  private var omitsExecutionStatusOnSearch = false
  private var omitsBatchIDOnSearch = false
  private var requests: [String] = []
  private var allRequests: [String] = []
  private var renewalFailures: [Int] = []
  private var openLimits: [Int?] = []
  var trialOpenLimits: [Int?] { lock.withLock { openLimits } }
  private var renewalIDs: [String] = []
  var renewalRequests: [String] { lock.withLock { renewalIDs } }
  func failRenewals(_ errors: [Int]) { lock.withLock { renewalFailures = errors } }
  private var globalVersion = "v3.3.5"
  func upgradeTrialServer() { lock.withLock { globalVersion = "v3.4.1" } }
  private var trialCapabilityStatus = 200
  func setTrialCapabilityStatus(_ status: Int) { lock.withLock { trialCapabilityStatus = status } }
  static let trialVideo = Data((0..<9000).map { UInt8(truncatingIfNeeded: $0) })
  private var rangeFailure: Int?
  func failTrialRange(_ code: Int) { lock.withLock { rangeFailure = code } }
  private var statusFailures: [Int] = []
  func failTrialStatus(_ errors: [Int]) { lock.withLock { statusFailures = errors } }
  private var selectionPending = false
  func delaySelectionOnce() { lock.withLock { selectionPending = true } }
  private var completedBytes: Int?
  func reportFileProgress(_ value: Int) { lock.withLock { completedBytes = value } }
  private var trialStatusOverride: [String: Any]?
  func setTrialStatusOverride(_ payload: [String: Any]?) { lock.withLock { trialStatusOverride = payload } }
  private var seasonPacks = false
  func enableSeasonPacks(_ enabled: Bool) { lock.withLock { seasonPacks = enabled } }
  private var deniesTrialPlugin = false
  func rejectTrialPlugin() { lock.withLock { deniesTrialPlugin = true } }
  private var scheduled: [String] = []
  private var totalRequests = 0
  private var listReads = 0
  private var createdBodies: [[String: Any]] = []
  private var searchedRows: [[String: Any]] = []
  /// 试看默认过滤规则：假后端里已存在的自定义规则和规则组。
  private var customRules: [[String: Any]] = []
  private var ruleGroups: [[String: Any]] = []
  /// 规则写接口是否失败（模拟没有权限或网络问题）。
  private var ruleWriteFails = false
  /// 新建订阅时从默认订阅配置继承的规则组；nil 表示默认订阅配置没配组。
  private var inheritedFilterGroups: [String]? = ["MP默认组"]
  /// 全局「订阅规则组」；读取失败时模拟网络问题。
  private var globalSubscribeGroups: [String]? = nil
  private var globalSubscribeGroupsFail = false
  /// 实际到达服务器的规则写入次数，用来证明补齐尝试过而不是被跳过。
  private var ruleWriteAttempts = 0
  /// 创建回执：nil 正常；true 落库后回执丢失；false 请求没送到。
  private var createLoss: Bool?
  private var createMessage = "新增订阅成功"
  /// 查询之后、新增之前，别处正好建了同季订阅，新增时按季去重返回它。
  private var existingOnCreate: String?
  /// 这次创建落库晚：回执丢了，下一次创建请求到达前才落库（模拟上一次请求在服务器上排在后面处理）。
  private var createLandsLate = false
  private var lateCreate: [String: Any]?
  /// 补搜回执：nil 正常；true 排上队后回执丢失；false 请求没送到。
  private var searchLoss: Bool?
  private var searchRedirect: Bool?
  private var redirectsToBatch = false
  private var search303WithoutLocation = false
  private var redirectedWrite: String?
  private var redirectAfterStoring = false
  private var failNextList = false
  private var interruptReconciliation = false
  private var createRejected = false
  private var createStatus: Int?
  private var searchProbeStatus: Int?
  private var searchRejected = false
  private var normalizesWrites = false
  private var failsReadBackAfterWrite = false
  private var readBackFails = false
  private var failsReadBackAfterCreate = false
  private var createOverrides: [String: Any] = [:]
  /// MoviePilot 新建订阅时把豆瓣等身份换成 TMDB。
  private var convertsIdentity = false
  private var droppedOnWrite: String?
  /// MoviePilot 已经没有这次搜索的记录（查批次返回 404）。
  private var batchMissing = false
  private var batchQueryFails = false
  private var batchQueryStatus: Int?
  private var pendingEdit: (id: Int, key: String, value: Any)?
  /// 收到这个请求时先停住，等测试放行（模拟推进中途在等服务器）。
  private var heldRequest: String?
  private var holding = false
  private let holdRelease = DispatchSemaphore(value: 0)

  var mutations: [String] { lock.withLock { requests } }
  /// 收到的全部请求（含读），按先后排列。
  var requestLog: [String] { lock.withLock { allRequests } }
  private var authorizations: [String: [String]] = [:]
  func authorized(_ action: String, as user: String) -> Bool {
    lock.withLock { authorizations[action]?.contains("Bearer " + user) == true }
  }
  /// 叫 MoviePilot 马上运行过的服务（`system/runscheduler` 的 `jobid`）。
  var scheduledJobs: [String] { lock.withLock { scheduled } }
  /// 读和写都算，用来证明某条路径完全没有访问服务器。
  var requestCount: Int { lock.withLock { totalRequests } }
  /// 读整份订阅列表的次数。
  var subscriptionListReads: Int { lock.withLock { listReads } }
  var created: [[String: Any]] { lock.withLock { createdBodies } }
  /// 每次补搜时订阅的样子。
  var searched: [[String: Any]] { lock.withLock { searchedRows } }
  /// 假后端上已有的自定义规则 ID。
  var createdRuleIDs: [String] { lock.withLock { customRules.compactMap { $0["id"] as? String } } }
  /// 假后端上已有的规则组名称。
  var ruleGroupNames: [String] { lock.withLock { ruleGroups.compactMap { $0["name"] as? String } } }
  func failRuleWrites(_ fails: Bool) { lock.withLock { ruleWriteFails = fails } }
  /// 模拟用户在 Web 端删掉规则组。
  func removeRuleGroup(name: String) { lock.withLock { ruleGroups.removeAll { ($0["name"] as? String) == name } } }
  /// 设置默认订阅配置里的规则组和全局订阅规则组。
  func setFilterGroups(inherited: [String]?, global: [String]?, globalFails: Bool = false) {
    lock.withLock {
      inheritedFilterGroups = inherited
      globalSubscribeGroups = global
      globalSubscribeGroupsFail = globalFails
    }
  }
  /// 预置一个已经存在的规则组，模拟用户在 Web 端改过或旧版本留下的对象。
  func seedRuleGroup(name: String, ruleString: String, mediaType: String?) {
    lock.withLock {
      var group: [String: Any] = ["name": name, "rule_string": ruleString]
      if let mediaType { group["media_type"] = mediaType }
      ruleGroups.append(group)
    }
  }
  /// 到达服务器的规则写入次数。
  var ruleWriteAttemptCount: Int { lock.withLock { ruleWriteAttempts } }

  func reset() {
    lock.withLock {
      offline = false
      rows = [:]
      nextID = 81
      batchState = nil
      batchSubmitted = 0
      history = []
      historyOnSecondPage = false
      downloading = [:]
      downloadSeasonEpisodes = [:]
      downloadMetrics = [:]
      downloaderType = "qbittorrent"
      otherDownloads = [:]
      leftTimes = [:]
      offlineClient = false
      downloaderFails = false
      queue = [:]
      transfers = [:]
      transferHistoryFails = false
      precedingTransfers = 0
      followingTransfers = 0
      newerTransfers = 0
      insertBeforeSecondPage = false
      aliasSuccessHash = nil
      failedTransferPage = nil
      omitTransferTotal = false
      unfilteredTransfersOnly = false
      requestedTransferPages = []
      organizesAfterHistoryRead = nil
      downloadClientsFail = false
      transferQueueFails = false
      omitsExecutionStatusOnSearch = false
      omitsBatchIDOnSearch = false
      requests = []
      allRequests = []
      seasonPacks = false
      completedBytes = nil
      trialStatusOverride = nil
      selectionPending = false
      statusFailures = []
      rangeFailure = nil
      deniesTrialPlugin = false
      globalVersion = "v3.3.5"
      trialCapabilityStatus = 200
      renewalFailures = []
      openLimits = []
      renewalIDs = []
      authorizations = [:]
      scheduled = []
      totalRequests = 0
      listReads = 0
      createdBodies = []
      searchedRows = []
      customRules = []
      ruleGroups = []
      ruleWriteFails = false
      inheritedFilterGroups = ["MP默认组"]
      globalSubscribeGroups = nil
      globalSubscribeGroupsFail = false
      ruleWriteAttempts = 0
      createLoss = nil
      createMessage = "新增订阅成功"
      existingOnCreate = nil
      createLandsLate = false
      lateCreate = nil
      searchLoss = nil
      searchRedirect = nil
      redirectsToBatch = false
      search303WithoutLocation = false
      redirectedWrite = nil
      redirectAfterStoring = false
      failNextList = false
      interruptReconciliation = false
      createRejected = false
      createStatus = nil
      searchProbeStatus = nil
      searchRejected = false
      normalizesWrites = false
      failsReadBackAfterWrite = false
      readBackFails = false
      failsReadBackAfterCreate = false
      createOverrides = [:]
      convertsIdentity = false
      droppedOnWrite = nil
      batchMissing = false
      batchQueryFails = false
      batchQueryStatus = nil
      pendingEdit = nil
      heldRequest = nil
      holding = false
    }
  }

  func subscribe(_ id: Int) -> Subscribe? {
    guard let row = lock.withLock({ rows[id] }), let data = try? JSONSerialization.data(withJSONObject: row) else {
      return nil
    }
    return try? JSONDecoder().decode(Subscribe.self, from: data)
  }

  // MARK: 场景

  /// 同季已有的订阅（ID 70）。带标记时就是别的设备留下的试看订阅。
  @discardableResult
  func addFormal(state: String, marker: String? = nil, mediaID: String = "91", year: String? = nil) -> Subscribe {
    lock.withLock {
      rows[70] = Self.formalRow(state: state, marker: marker, mediaID: mediaID)
      if let year { rows[70]?["year"] = year }
    }
    return subscribe(70)!
  }

  /// 把 `addFormal` 那条订阅改成另一个编号来源。
  func setFormalSource(_ source: String) { lock.withLock { rows[70]?["media_source"] = source } }

  private static func formalRow(state: String, marker: String?, mediaID: String) -> [String: Any] {
    var row: [String: Any] = [
      "id": 70, "name": "试看测试", "type": "电视剧", "season": 2, "media_source": "tmdb", "media_id": mediaID,
      "username": "other", "state": state,
    ]
    if let marker {
      row["filter"] = marker
      row["include"] = "WEB"
    }
    return row
  }

  func returnExistingOnCreate(state: String) { lock.withLock { existingOnCreate = state } }
  func setCreateMessage(_ message: String) { lock.withLock { createMessage = message } }
  func loseCreateReceipt(afterStoring: Bool?) { lock.withLock { createLoss = afterStoring } }
  func landCreateLate() { lock.withLock { createLandsLate = true } }
  func loseSearchReceipt(afterQueueing: Bool?) { lock.withLock { searchLoss = afterQueueing } }
  var hasRedirect: Bool { lock.withLock { searchRedirect != nil || redirectedWrite != nil } }
  func redirectWrite(_ action: String?, afterStoring: Bool = false) {
    lock.withLock {
      redirectedWrite = action
      redirectAfterStoring = afterStoring
    }
  }
  func failNextSubscriptionList() { lock.withLock { failNextList = true } }
  func redirectSearch(afterQueueing: Bool, interruptReconciliation: Bool = false, toBatch: Bool = false) {
    lock.withLock {
      redirectsToBatch = toBatch
      searchRedirect = afterQueueing
      self.interruptReconciliation = interruptReconciliation
    }
  }
  func returnSearch303WithoutLocation() { lock.withLock { search303WithoutLocation = true } }
  func rejectCreate() { lock.withLock { createRejected = true } }
  func failCreate(status: Int) { lock.withLock { createStatus = status } }
  func rejectSearchAuthentication(probeStatus: Int?) { lock.withLock { searchProbeStatus = probeStatus } }
  func rejectSearch() { lock.withLock { searchRejected = true } }
  func normalizeWrites() { lock.withLock { normalizesWrites = true } }
  func failReadBackAfterWrite() { lock.withLock { failsReadBackAfterWrite = true } }
  func failReadBackAfterCreate() { lock.withLock { failsReadBackAfterCreate = true } }
  /// 新建的订阅上这一项和请求的不一样。
  func overrideOnCreate(_ key: String, _ value: Any) { lock.withLock { createOverrides[key] = value } }
  func convertIdentityOnCreate() { lock.withLock { convertsIdentity = true } }
  /// 保存订阅时这一项没有保存下来。
  func dropOnWrite(_ key: String) { lock.withLock { droppedOnWrite = key } }
  func loseBatch() { lock.withLock { batchMissing = true } }
  func failBatchQuery() { lock.withLock { batchQueryFails = true } }
  func rejectBatchQuery(status: Int?) { lock.withLock { batchQueryStatus = status } }
  func hold(_ request: String) { lock.withLock { heldRequest = request } }
  var isHolding: Bool { lock.withLock { holding } }
  func releaseHold() { holdRelease.signal() }
  func edit(_ id: Int, _ key: String, _ value: Any) { lock.withLock { rows[id]?[key] = value } }
  func deleteElsewhere(_ id: Int) { lock.withLock { _ = rows.removeValue(forKey: id) } }
  /// 下一次查批次时，别处正好改了这条订阅（发生在读列表之后、删除之前）。
  func editOnNextBatchQuery(_ id: Int, _ key: String, _ value: Any) {
    lock.withLock { pendingEdit = (id, key, value) }
  }

  func settleBatch(_ state: String) { lock.withLock { batchState = state } }

  /// 搜索结束；提交下载时按 MoviePilot 的做法写下载记录（带订阅 ID），下载器里出现任务。
  func finishSearch(
    submitted: Bool, state: String = "completed", recordsHistory: Bool = true,
    season: Int = 2, episodeNumber: Int = 5, seasonEpisode: String = "S02 E05",
    confirmedDownloaders: [String]? = ["fixture-client"], mediaSource: String = "tmdb", mediaID: String = "91",
    selectedFiles: [[Int]] = [[1, 1]]
  ) {
    lock.withLock {
      batchState = state
      batchSubmitted = submitted ? 1 : 0
      guard submitted else { return }
      downloading["target-hash"] = 42
      downloadSeasonEpisodes["target-hash"] = seasonEpisode
      guard recordsHistory else { return }
      // `confirmedDownloaders` 为 nil：没有确认记录（v3.2.10 之前的 MoviePilot 写的下载记录）。
      var note: [String: Any] = ["subscription_download": ["subscription_id": 81]]
      if let confirmedDownloaders {
        note["confirmed_selection"] = [
          "version": 3, "downloaders": Dictionary(uniqueKeysWithValues: confirmedDownloaders.map { ($0, selectedFiles) }),
        ]
      }
      history.insert([
        "id": 2, "title": "MP 识别标题", "media_source": mediaSource, "media_id": mediaID,
        "seasons": String(format: "S%02d", season), "episodes": String(format: "E%02d", episodeNumber),
        "download_hash": "target-hash", "date": "2026-11-21 12:05:00",
        "note": note,
      ], at: 0)
    }
  }

  /// 模拟匹配的旧下载历史与同 hash 的实时任务。
  func addDownload(hash: String, progress: Double?, seasonEpisode: String = "S02 E05", offline: Bool = false) {
    lock.withLock {
      history.append([
        "id": 5, "media_source": "tmdb", "media_id": "91", "seasons": "S02", "episodes": "E05", "download_hash": hash,
      ])
      downloading[hash] = progress
      downloadSeasonEpisodes[hash] = seasonEpisode
      offlineClient = offline
    }
  }

  /// 上一次试看留下的下载记录（带订阅 ID），那次的下载早已不在下载器里。
  func addEarlierTrialDownload(subscriptionID: Int, date: String) {
    lock.withLock {
      history.append([
        "id": 1, "title": "MP 识别标题", "media_source": "tmdb", "media_id": "91", "seasons": "S02", "episodes": "E05",
        "download_hash": "earlier-trial-hash", "date": date,
        "note": ["subscription_download": ["subscription_id": subscriptionID]],
      ])
    }
  }

  func pushHistoryToSecondPage() { lock.withLock { historyOnSecondPage = true } }
  func fillFirstHistoryPage() {
    lock.withLock {
      history += (history.count..<100).map { ["id": 1_100 - $0, "download_hash": "other-\($0)"] }
    }
  }
  func clearDownloadHistory() { lock.withLock { history = [] } }
  func addOtherDownload(hash: String, seasonEpisode: String) {
    lock.withLock { otherDownloads[hash] = seasonEpisode }
  }
  func failDownloader(_ fails: Bool) { lock.withLock { downloaderFails = fails } }
  /// 整理历史接口暂时不可读（请求失败，不是没有记录）。
  func failTransferHistory(_ fails: Bool) { lock.withLock { transferHistoryFails = fails } }
  /// 下一次整理历史读完、回复发出之后，这个任务马上整理成功并移出队列（TV 先读历史、后读队列）。
  /// `keepDownloading`：季包里其他集还在下，任务留在下载器里。
  func organizeRightAfterNextHistoryRead(_ hash: String, keepDownloading: Bool = false) {
    lock.withLock { organizesAfterHistoryRead = (hash, keepDownloading) }
  }
  var hasPendingOrganizeAfterHistoryRead: Bool { lock.withLock { organizesAfterHistoryRead != nil } }
  /// 补搜后订阅行上还没写手动搜索的批次：只能从补搜回复里拿批次号。
  func omitExecutionStatusOnSearch() { lock.withLock { omitsExecutionStatusOnSearch = true } }
  /// 补搜回复不填 `batch_id`，只有 `batch_ids`。
  func omitBatchIDOnSearch() { lock.withLock { omitsBatchIDOnSearch = true } }
  /// 整理队列接口暂时不可读。
  func failTransferQueue(_ fails: Bool) { lock.withLock { transferQueueFails = fails } }
  func finishDownload(_ hash: String) { lock.withLock { _ = downloading.removeValue(forKey: hash) } }
  func setLeftTime(_ hash: String, _ text: String) { lock.withLock { leftTimes[hash] = text } }
  func setDownloaderType(_ type: String) { lock.withLock { downloaderType = type } }
  /// 下载器列表接口暂时读不出来。
  func failDownloadClients(_ fails: Bool) { lock.withLock { downloadClientsFail = fails } }
  func setDownloadMetrics(
    _ hash: String, selectedSize: Double? = 1_000, speed: String = "1.0M", state: String = "downloading"
  ) {
    lock.withLock {
      var metrics: [String: Any] = ["dlspeed": speed, "state": state]
      metrics["selected_size"] = selectedSize
      downloadMetrics[hash] = metrics
    }
  }
  func setProgress(_ hash: String, _ progress: Double?) {
    lock.withLock { _ = downloading.updateValue(progress, forKey: hash) }
  }

  func moveToQueue(
    _ hash: String, episode: Int = 5, season: Int? = 2, seasonEpisode: String? = nil, state: String? = nil,
    keepDownloading: Bool = false
  ) {
    lock.withLock {
      if !keepDownloading { downloading.removeValue(forKey: hash) }
      queue[hash] = (episode, season, seasonEpisode, state)
    }
  }

  func organize(_ hash: String, succeeded: Bool, date: String = "2026-11-21 12:05:00", keepDownloading: Bool = false) {
    lock.withLock {
      if !keepDownloading { downloading.removeValue(forKey: hash) }
      queue.removeValue(forKey: hash)
      transfers[hash] = (succeeded, date)
    }
  }

  // MARK: 接口

  func respond(to request: URLRequest) throws -> Data {
    let method = request.httpMethod ?? "GET"
    let path = request.url?.path.split(separator: "/").dropFirst(2).joined(separator: "/") ?? ""
    let held = lock.withLock { () -> Bool in
      guard heldRequest == "\(method) \(path)" else { return false }
      heldRequest = nil
      holding = true
      return true
    }
    if held {
      holdRelease.wait()
      lock.withLock { holding = false }
    }
    return try lock.withLock {
      let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
      let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
      totalRequests += 1
      allRequests.append("\(method) \(path)")
      if offline { throw URLError(.cannotConnectToHost) }
      authorizations["\(method) \(path)", default: []].append(request.value(forHTTPHeaderField: "Authorization") ?? "")
      if method != "GET" { requests.append("\(method) \(path)") }
      let redirects = redirectedWrite == "\(method) \(path)"
      if redirects && !redirectAfterStoring { throw FakeWriteRedirect() }
      if method == "POST", path == "storage/download" {
        if let code = rangeFailure {
          rangeFailure = nil
          if code == 0 { throw URLError(.cancelled) }
          throw FakeHTTPStatus(code: code, detail: "拒绝读取")
        }
        return Self.trialVideo
      }
      let value = try respond(method: method, path: path, query: query, request: request)
      if redirects { throw FakeWriteRedirect() }
      return try JSONSerialization.data(withJSONObject: value)
    }
  }

  private func respond(method: String, path: String, query: [String: String], request: URLRequest) throws -> Any {
    let accepted = ["success": true]
    let parts = path.split(separator: "/").map(String.init)
    let trailingID = parts.last.flatMap { Int($0) }
    let batchPath = "subscribe/execution/batches/\(Self.batchID)"
    switch (method, path) {
    case ("GET", "plugin") where query["state"] == "installed": return []
    case ("GET", "plugin/TrialStream/capabilities"):
      if trialCapabilityStatus == 0 { throw URLError(.timedOut) }
      if trialCapabilityStatus != 200 { throw FakeHTTPStatus(code: trialCapabilityStatus, detail: "检测失败") }
      if deniesTrialPlugin { throw FakeHTTPStatus(code: 401, detail: "插件未授权") }
      return ["plugin_version": seasonPacks ? "0.1.12" : "0.1.9", "protocol_version": 1,
        "season_packs": seasonPacks, "enabled": true, "eligible": true, "downloaders": ["fixture-client"],
        "containers": ["mkv", "mp4"]] as [String: Any]
    case ("POST", "plugin/TrialStream/status") where !statusFailures.isEmpty:
      let code = statusFailures.removeFirst()
      if code == 0 { throw URLError(.timedOut) }
      throw FakeHTTPStatus(code: code, detail: "状态查询失败")
    case ("POST", "plugin/TrialStream/status"):
      if seasonPacks, try body(request)["season_packs"] as? Bool != true {
        throw FakeHTTPStatus(code: 400, detail: "客户端未声明季包支持")
      }
      if selectionPending {
        selectionPending = false
        return ["state": "unsupported", "reason": "live_selection", "retryable": true, "retry_after_s": 10] as [String: Any]
      }
      if let trialStatusOverride { return trialStatusOverride }
      var status: [String: Any] = ["state": "startable", "minimum_duration_s": 0,
        "retry_after_s": 2, "source_id": "fixture-src", "size_bytes": 9000]
      status["completed_bytes"] = completedBytes
      return status
    case ("POST", "plugin/TrialStream/handoff"):
      return ["state": "ready", "session_id": "session", "source_id": "fixture-src",
        "file": ["storage": "local", "type": "file", "name": "ep.mp4", "path": "/tv/ep.mp4", "size": 9000],
        "piece_size": 16384, "piece_hashes": Data(Insecure.SHA1.hash(data: Self.trialVideo)).base64EncodedString()] as [String: Any]
    case ("POST", "plugin/TrialStream/open"):
      let value = try body(request)
      openLimits.append(value["duration_limit_s"] as? Int)
      let renewing = value["session_id"] as? String == "session"
      if renewing {
        if let id = value["request_id"] as? String { renewalIDs.append(id) }
        if !renewalFailures.isEmpty {
          let code = renewalFailures.removeFirst()
          if code == 0 { throw URLError(.timedOut) }
          throw FakeHTTPStatus(code: code, detail: "临时不可用")
        }
      }
      return ["source_id": "fixture-src", "size_bytes": 9000, "session_id": "session", "video_stream_index": 0,
        "ticket": renewing ? "rotated" : "initial", "handoff": true, "expires_at": Int(Date().timeIntervalSince1970) + 300] as [String: Any]
    case ("GET", "user/current") where searchProbeStatus != nil:
      throw FakeHTTPStatus(code: searchProbeStatus!, detail: "登录验证失败")
    case ("GET", "user/current") where batchQueryStatus == 401 || createStatus == 401:
      throw FakeHTTPStatus(code: 404, detail: "探测接口不存在")
    case ("GET", "user/current") where request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture":
      return ["id": 81, "name": "fixture", "is_superuser": false,
        "permissions": ["discovery": true, "subscribe": true]] as [String: Any]
    case ("GET", "user/current") where request.value(forHTTPHeaderField: "Authorization") == "Bearer admin":
      return ["id": 1, "name": "admin", "is_superuser": true] as [String: Any]
    case ("GET", "widget/context"):
      return ["success": true, "data": ["owner": String(repeating: "a", count: 32)]] as [String: Any]
    case ("GET", "system/global"):
      return ["success": true, "data": ["BACKEND_VERSION": globalVersion]] as [String: Any]
    case ("GET", "system/global/user") where globalVersion == "v3.4.1":
      return ["success": true, "data": [String: String]()] as [String: Any]
    case ("GET", "subscribe"):
      listReads += 1
      if failNextList {
        failNextList = false
        throw URLError(.networkConnectionLost)
      }
      if interruptReconciliation, requests.contains("POST subscribe/search/81") {
        interruptReconciliation = false
        throw URLError(.networkConnectionLost)
      }
      return rows.keys.sorted().compactMap { rows[$0] }
    case ("POST", "subscribe"):
      if let createStatus { throw FakeHTTPStatus(code: createStatus, detail: "创建被拒绝") }
      return try create(try body(request))
    case ("PUT", "subscribe"):
      return try save(try body(request))
    case ("GET", _) where parts.count == 2 && parts[0] == "subscribe" && trailingID != nil:
      if readBackFails {
        readBackFails = false
        throw URLError(.networkConnectionLost)
      }
      // MoviePilot 对不存在的订阅返回空对象。
      return rows[trailingID!] ?? [String: Any]()
    case ("DELETE", _) where parts.count == 2 && parts[0] == "subscribe" && trailingID != nil:
      return rows.removeValue(forKey: trailingID!) != nil ? accepted : ["success": false]
    case ("PUT", _) where path.hasPrefix("subscribe/status/") && trailingID != nil:
      guard rows[trailingID!] != nil else { return ["success": false] }
      rows[trailingID!]?["state"] = query["state"]
      return accepted
    case ("POST", _) where path.hasPrefix("subscribe/search/") && trailingID != nil:
      if searchProbeStatus != nil { throw FakeHTTPStatus(code: 401, detail: "登录已失效") }
      return try search(trailingID!)
    case ("GET", batchPath):
      if request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture", rows[81] == nil {
        throw FakeHTTPStatus(code: 404, detail: "没有找到这次搜索，请刷新后重试")
      }
      if batchMissing { throw FakeHTTPStatus(code: 404, detail: "没有找到这次搜索，请刷新后重试") }
      if batchQueryFails { throw URLError(.networkConnectionLost) }
      if let status = batchQueryStatus {
        let message = "404: 批次状态暂时无法查询"
        if status == 200 { return ["success": false, "message": message] }
        throw FakeHTTPStatus(code: status, detail: message)
      }
      if let edit = pendingEdit {
        pendingEdit = nil
        rows[edit.id]?[edit.key] = edit.value
      }
      guard let state = batchState else { throw URLError(.fileDoesNotExist) }
      return [
        "batch_id": Self.batchID, "state": state, "total_count": 1,
        "finished_count": Self.finishedStates.contains(state) ? 1 : 0, "download_counts": ["submitted": batchSubmitted],
      ] as [String: Any]
    case ("PUT", batchPath + "/cancel"):
      if batchMissing { return ["success": false, "message": "没有找到这次搜索，请刷新后重试"] }
      // 只给运行中的批次打上取消标记；任务到下一个检查点才停，结束要等测试结算。
      guard let state = batchState, !Self.finishedStates.contains(state) else {
        return ["success": false, "message": "这次搜索已经结束，暂时无法停止"]
      }
      batchState = "cancelling"
      return accepted
    case ("GET", "system/setting/CustomFilterRules"):
      return ["value": customRules]
    case ("GET", "mediaserver/clients"):
      return [["name": "Living", "type": "emby"]]
    case ("GET", "system/setting/MediaServers"):
      return ["data": ["value": [Any]()]]
    case ("GET", "system/env"):
      return ["TMDB_API_KEY": "fixture", "TMDB_API_DOMAIN": "tmdb.invalid", "TMDB_LOCALE": "zh-CN"]
    case ("GET", "rule/groups"):
      return ["rule_groups": ruleGroups]
    case ("GET", "system/setting/UserFilterRuleGroups"):
      return ["value": ruleGroups]
    // 试看设置页的候选项：站点、目录给空列表（下载器沿用下面的下载器列表）。
    case ("GET", "site/rss"):
      return [Any]()
    case ("GET", "download/paths"):
      return [Any]()
    case ("GET", "system/setting/SubscribeFilterRuleGroups"):
      guard !globalSubscribeGroupsFail else { throw URLError(.networkConnectionLost) }
      return ["value": globalSubscribeGroups.map { $0 as Any } ?? NSNull()]
    case ("POST", "rule/custom"):
      ruleWriteAttempts += 1
      guard !ruleWriteFails else { throw URLError(.networkConnectionLost) }
      var payload = try body(request)
      let id = payload["rule_id"] as? String
      // 和 MoviePilot 一样拒绝重复的规则 ID。
      if customRules.contains(where: { ($0["id"] as? String) == id }) {
        return ["success": false, "message": "rule_id '\(id ?? "")' 已存在"]
      }
      payload["id"] = id
      customRules.append(payload)
      return accepted
    case ("PUT", _) where path.hasPrefix("rule/custom/"):
      ruleWriteAttempts += 1
      guard !ruleWriteFails else { throw URLError(.networkConnectionLost) }
      let id = String(path.dropFirst("rule/custom/".count))
      guard let index = customRules.firstIndex(where: { ($0["id"] as? String) == id }) else {
        return ["success": false, "message": "自定义过滤规则不存在"]
      }
      let payload = try body(request)
      for key in ["name", "include", "seeders"] {
        guard let value = payload[key] else { continue }
        if let text = value as? String, text.isEmpty {
          // 与后端 normalize_optional_text 一致：空串等于清掉这条条件。
          customRules[index].removeValue(forKey: key)
        } else {
          customRules[index][key] = value
        }
      }
      return accepted
    case ("POST", "rule/groups"):
      ruleWriteAttempts += 1
      guard !ruleWriteFails else { throw URLError(.networkConnectionLost) }
      let payload = try body(request)
      if ruleGroups.contains(where: { ($0["name"] as? String) == (payload["name"] as? String) }) {
        return ["success": false, "message": "规则组名称已存在"]
      }
      ruleGroups.append(payload)
      return accepted
    case ("PUT", _) where path.hasPrefix("rule/groups/"):
      ruleWriteAttempts += 1
      guard !ruleWriteFails else { throw URLError(.networkConnectionLost) }
      let name = String(path.dropFirst("rule/groups/".count))
      guard let index = ruleGroups.firstIndex(where: { ($0["name"] as? String) == name }) else {
        return ["success": false, "message": "过滤规则组不存在"]
      }
      let payload = try body(request)
      for (key, value) in payload { ruleGroups[index][key] = value }
      return accepted
    case ("GET", "system/setting/public/DefaultTvSubscribeConfig"):
      return ["value": ["include": "MP 默认包含", "quality": "MP 默认质量"]]
    case ("GET", "history/download"):
      guard historyOnSecondPage else { return query["page"] == "1" ? history : [] }
      let filler = (0..<100).map { offset -> [String: Any] in
        [
          "id": 1_100 - offset, "media_source": "tmdb", "media_id": "777", "seasons": "S01", "episodes": "E01",
          "download_hash": "other-\(offset)",
        ]
      }
      return query["page"] == "1" ? filler : query["page"] == "2" ? history : []
    case ("GET", "download/clients"):
      if downloadClientsFail { throw URLError(.networkConnectionLost) }
      var clients = [["name": offlineClient ? "offline-client" : "fixture-client", "type": downloaderType]]
      if !otherDownloads.isEmpty { clients.append(["name": "other-client", "type": "qbittorrent"]) }
      return clients
    case ("GET", "download") where request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture":
      return [Any]()
    case ("GET", "download"):
      if query["name"] == "offline-client" || downloaderFails { throw URLError(.cannotConnectToHost) }
      if query["name"] == "other-client" {
        return otherDownloads.map { ["hash": $0.key, "season_episode": $0.value, "progress": 30] as [String: Any] }
      }
      guard query["name"] == "fixture-client" else { return [] as [Any] }
      return downloading.map { hash, progress -> [String: Any] in
        var task = downloadMetrics[hash] ?? [:]
        task["hash"] = hash
        task["season_episode"] = downloadSeasonEpisodes[hash] ?? ""
        if let progress { task["progress"] = progress }
        if let left = leftTimes[hash] { task["left_time"] = left }
        return task
      }
    case ("GET", "system/runscheduler"):
      scheduled.append(query["jobid"] ?? "")
      return accepted
    case ("GET", "transfer/queue"):
      if transferQueueFails { throw URLError(.timedOut) }
      return queue.map { hash, entry -> [String: Any] in
        let season: Any = entry.season.map { $0 as Any } ?? NSNull()
        var meta: [String: Any] = ["begin_season": season, "episode_list": [entry.episode]]
        if let seasonEpisode = entry.seasonEpisode { meta["season_episode"] = seasonEpisode }
        return [
          "media": ["media_source": "tmdb", "media_id": "91"],
          "season": season,
          "tasks": [
            ["downloader": "fixture-client", "download_hash": hash, "meta": meta, "state": entry.state.map { $0 as Any } ?? NSNull()]
          ],
        ]
      }
    case ("GET", "history/transfer"):
      let page = Int(query["page"] ?? "") ?? 1
      let size = Int(query["count"] ?? "") ?? 30
      requestedTransferPages.append(page)
      if unfilteredTransfersOnly, query["title"] != nil {
        return ["success": true, "data": ["list": [], "total": 0]] as [String: Any]
      }
      if transferHistoryFails || failedTransferPage == page { throw URLError(.networkConnectionLost) }
      if insertBeforeSecondPage, page == 2, query["title"] == nil { newerTransfers += 1 }
      let list = transfers.map { hash, entry -> [String: Any] in
        [
          "id": 9, "title": "MP 识别标题", "media_source": "tmdb", "media_id": "91", "seasons": "S02",
          "episodes": "E05", "download_hash": hash, "status": entry.succeeded, "date": entry.date, "category": "国产剧",
          "dest": "/media/旧字段/E05.mkv", "dest_fileitem": ["path": Self.organizedPath],
        ]
      }
      if let (hash, keepsDownloading) = organizesAfterHistoryRead {
        organizesAfterHistoryRead = nil
        if !keepsDownloading { downloading.removeValue(forKey: hash) }
        queue.removeValue(forKey: hash)
        transfers[hash] = (true, "2026-11-21 12:05:00")
      }
      if precedingTransfers > 0 || newerTransfers > 0 {
        let prefix: [[String: Any]] = (-newerTransfers..<precedingTransfers).map {
          ["id": 1000 + $0, "date": $0 < 0 ? "2026-11-21 12:06:00" : "2026-11-21 12:05:00", "download_hash": "other"]
        }
        var rows = prefix + list
        for index in 0..<followingTransfers {
          rows.append(["id": 10000 + index, "date": "2026-11-21 12:04:00", "download_hash": "other"])
        }
        if let hash = aliasSuccessHash {
          if query["title"] == nil {
            rows.insert([
              "id": 10, "title": "另一剧名", "media_source": "tmdb", "media_id": "91", "seasons": "S02",
              "episodes": "E05", "download_hash": hash, "status": true, "date": "2026-11-21 12:07:00",
              "src": "/alternate/E05.mkv", "dest": Self.organizedPath, "category": "国产剧",
            ], at: 0)
          } else if query["title"] != "MP 识别标题" { rows = [] }
        }
        var data: [String: Any] = ["list": Array(rows.dropFirst((page - 1) * size).prefix(size))]
        if !omitTransferTotal { data["total"] = rows.count }
        return ["success": true, "data": data] as [String: Any]
      }
      return ["success": true, "data": ["list": list]] as [String: Any]
    default:
      throw URLError(.unsupportedURL)
    }
  }

  private func create(_ body: [String: Any]) throws -> Any {
    createdBodies.append(body)
    if createRejected { return ["success": false] }
    if let state = existingOnCreate {
      rows[70] = Self.formalRow(state: state, marker: nil, mediaID: "91")
      return ["success": true, "message": "订阅已存在", "data": ["id": 70]] as [String: Any]
    }
    if createLoss == false { throw URLError(.timedOut) }
    if createLandsLate {
      createLandsLate = false
      lateCreate = body
      throw URLError(.timedOut)
    }
    if let late = lateCreate {
      lateCreate = nil
      _ = store(late)
    }
    // MoviePilot 由数据库唯一键按账号、类型、媒体身份、季和剧集组去重，已有就返回那一条。
    var identity = body
    if convertsIdentity { identity.merge(["media_source": "themoviedb", "media_id": "91"]) { _, new in new } }
    if let existing = rows.values.filter({ Self.sameIdentity($0, identity, username: "fixture") })
      .compactMap({ $0["id"] as? Int }).min()
    {
      if createLoss == true { throw URLError(.networkConnectionLost) }
      return ["success": true, "message": "订阅已存在", "data": ["id": existing]] as [String: Any]
    }
    let id = store(body)
    if createLoss == true { throw URLError(.networkConnectionLost) }
    return ["success": true, "message": createMessage, "data": ["id": id]] as [String: Any]
  }

  private static func sameIdentity(_ row: [String: Any], _ body: [String: Any], username: String) -> Bool {
    func text(_ value: Any?) -> String? { value.map { String(describing: $0) } }
    return text(row["username"]) == username
      && ["type", "media_source", "media_id", "season", "episode_group"].allSatisfy { text(row[$0]) == text(body[$0]) }
  }

  private func store(_ body: [String: Any]) -> Int {
    // MoviePilot 按电视剧默认订阅配置填上请求没给的项，并安排一分钟后的自动搜索（暂停后会跳过）。
    var fields = body
    if fields["quality"] == nil { fields["quality"] = "MP 默认质量" }
    if fields["filter_groups"] == nil, let inheritedFilterGroups { fields["filter_groups"] = inheritedFilterGroups }
    fields.merge(createOverrides) { _, override in override }
    if convertsIdentity {
      fields["media_source"] = "themoviedb"
      fields["media_id"] = "91"
    }
    fields["username"] = "fixture"
    fields["state"] = "N"
    fields["date"] = Self.subscribedAt
    fields["execution_status"] = ["source": "new", "batch_id": "fedcba9876543210fedcba9876543210"]
    let id = nextID
    nextID += 1
    fields["id"] = id
    rows[id] = fields
    if failsReadBackAfterCreate {
      failsReadBackAfterCreate = false
      readBackFails = true
    }
    return id
  }

  private func save(_ fields: [String: Any]) throws -> Any {
    guard let id = fields["id"] as? Int, rows[id] != nil else { return ["success": false] }
    for (key, value) in fields {
      if normalizesWrites, key == "sites", let sites = value as? [Int] {
        rows[id]?[key] = Array(sites.reversed())
      } else if normalizesWrites, value is NSNull, ["sites", "filter_groups"].contains(key) {
        rows[id]?[key] = [] as [Any]
      } else if key == droppedOnWrite {
        rows[id]?[key] = nil
      } else {
        rows[id]?[key] = value
      }
    }
    if failsReadBackAfterWrite {
      failsReadBackAfterWrite = false
      readBackFails = true
    }
    return ["success": true]
  }

  private func search(_ id: Int) throws -> Any {
    guard let row = rows[id] else { return ["success": false] }
    if searchRejected { return ["success": false, "message": "订阅不存在"] }
    if searchRedirect == false { throw FakeWriteRedirect(toBatch: redirectsToBatch) }
    if searchLoss == false { throw URLError(.timedOut) }
    searchedRows.append(row)
    // 补搜先写进队列再回复：订阅行带上最新一次手动搜索的批次。
    batchState = "running"
    if !omitsExecutionStatusOnSearch {
      rows[id]?["execution_status"] = ["source": "manual", "batch_id": Self.batchID]
    }
    if search303WithoutLocation { throw FakeHTTPStatus(code: 303, detail: "See Other") }
    if searchRedirect == true { throw FakeWriteRedirect(toBatch: redirectsToBatch) }
    if searchLoss == true { throw URLError(.networkConnectionLost) }
    // 和 MoviePilot 的回复一样：`batch_id` 是 `batch_ids` 的第一项。
    let batchID: Any = omitsBatchIDOnSearch ? NSNull() : Self.batchID
    return [
      "success": true,
      "data": ["batch_id": batchID, "batch_ids": [Self.batchID], "single": true, "target_count": 1],
    ] as [String: Any]
  }

  private func body(_ request: URLRequest) throws -> [String: Any] {
    var data = request.httpBody ?? Data()
    if data.isEmpty, let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let size = stream.read(&buffer, maxLength: buffer.count)
        guard size > 0 else { break }
        data.append(contentsOf: buffer.prefix(size))
      }
    }
    guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw URLError(.cannotParseResponse)
    }
    return fields
  }
}
