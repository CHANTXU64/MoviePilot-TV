import AetherEngine
import Combine
import Kingfisher
import Network
import UIKit
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SessionAccountOwnershipTests: XCTestCase {
  private let stub = SessionRefreshURLProtocol.stub
  private let keychain = TestKeychain()
  private let server = "https://session-refresh-tests.local"
  private let a = String(repeating: "a", count: 32)
  private let b = String(repeating: "b", count: 32)
  private lazy var defaults: InterruptedDefaults = {
    let suite = "SessionAccountOwnershipTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return InterruptedDefaults(suiteName: suite)!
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

  private func removeCurrentAccount(_ manager: SessionManager) throws {
    XCTAssertTrue(manager.removeAccount(try XCTUnwrap(manager.store.index.account(manager.recordID))))
    manager.accountData.retryTrialDeletions()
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

  func testColdStartupAndRenewalKeepPendingAccountReadsAndDiskImages() async throws {
    for cold in [true, false] {
      let original = try await login()
      let manager = cold ? launch() : original
      let api = manager.current
      await stub.respond("/subscribe", json: #"[{"id":12,"name":"已缓存","type":"电影","tmdbid":10}]"#)
      await stub.respond("/system/img/0", data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
      await stub.respond("/widget/context", status: -1)
      if cold {
        await api.refreshCurrentUserForStartup()
      } else {
        _ = try await manager.reloginStoredSession()
      }
      XCTAssertTrue(manager.session.ownership.pending)
      await owner(a)
      await stub.holdNext("/widget/context")
      let checking = Task { await api.verifyAccount() }
      await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
      let rows = try await api.fetchSubscriptions()
      XCTAssertEqual(rows.first?.id, 12)
      let url = try XCTUnwrap(URL(string: server + "/api/v1/system/img/0?imgurl=" + UUID().uuidString))
      let source = api.imageSource(for: url)
      defer { ImageCache.default.removeImage(forKey: source.cacheKey) }
      _ = try await KingfisherManager.shared.retrieveImage(
        with: source, options: api.imageOptions(for: url) + [.waitForCache])
      try await ImageCache.default.removeImage(forKey: source.cacheKey, fromDisk: false)
      await stub.resumeHeld()
      await checking.value
      XCTAssertTrue(manager.current === api && manager.session.canMaintainAccount)
      let cached = try await api.fetchSubscriptions()
      XCTAssertEqual(cached.first?.id, 12)
      let image = try await KingfisherManager.shared.retrieveImage(
        with: api.imageSource(for: url), options: api.imageOptions(for: url) + [.onlyFromCache])
      XCTAssertEqual(image.cacheType, .disk)
      let requests = await count("/subscribe")
      let downloads = await count("/system/img/0")
      XCTAssertEqual(requests, 1)
      XCTAssertEqual(downloads, 1)
    }
  }

  func testRefreshFailurePreservesVisibleScopeButStillRequiresVerificationBeforeWriting() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/download/clients", json: #"[{"name":"A","type":"qbittorrent"}]"#)
    await stub.respond("/download", json: #"[{"hash":"other","username":"someone","title":"任务","name":"任务","state":"downloading","progress":10}]"#)
    await stub.respond("/rule/custom", json: #"{"rules":[{"id":"keep","name":"高清"}]}"#)
    let downloads = DownloadTaskViewModel(apiService: api)
    await downloads.initialLoad()
    let settings = SystemViewModel(apiService: api)
    await settings.loadCustomFilterRules()
    XCTAssertEqual(settings.customFilterRules.map(\.id), ["keep"])
    XCTAssertEqual(downloads.downloads.first?.hash, "other")
    for status in [-1, 503] {
      await stub.respond("/system/global", status: status)
      _ = try? await api.fetchSettings()
      XCTAssertNil(api.backendVersion.confirmed)
      XCTAssertEqual(api.accessPolicy.downloads, .all)
      XCTAssertNil(downloads.downloadScopeNotice)
      XCTAssertEqual(downloads.downloads.first?.hash, "other")
      XCTAssertEqual(settings.customFilterRules.map(\.id), ["keep"])
      XCTAssertEqual(api.accessPolicy.searchSiteSource, .site)
      XCTAssertFalse(api.accessPolicy.distinguishesForbidden)
    }
    let previousSites = settings.defaultSearchSites
    defer { settings.defaultSearchSites = previousSites }
    settings.defaultSearchSites = [1, 9]
    await stub.respond("/site", json: #"[{"id":1,"name":"站点","is_active":true,"domain":"site.local"}]"#)
    await settings.loadSites()
    XCTAssertEqual(settings.availableSites.map(\.id), [1])
    XCTAssertEqual(settings.defaultSearchSites, [1, 9])
    let stopped = await downloads.stopDownload(clientName: "A", hash: "other")
    XCTAssertFalse(stopped)
    let requests = await stub.calls(under: "/download/stop")
    XCTAssertTrue(requests.isEmpty)
    let restored = launch()
    XCTAssertEqual(restored.current.accessPolicy.downloads, .own)
    XCTAssertEqual(restored.current.accessPolicy.ruleAccess, .pendingVersion)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
    await api.verifyAccount()
    XCTAssertNotNil(api.backendVersion.confirmed)
    XCTAssertEqual(downloads.downloads.first?.hash, "other")
    let reads = await count("/download")
    XCTAssertEqual(reads, 1)
    await stub.respond("/system/global", status: 503)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(api.accessPolicy.downloads, .own)
    XCTAssertEqual(api.accessPolicy.ruleAccess, .pendingVersion)
    XCTAssertTrue(settings.customFilterRules.isEmpty)
  }

  func testUnconfirmedSiteListPreservesExplicitAndDefaultSearchTargets() async throws {
    for version in ["v3.3.4", "v3.3.5"] {
      await configure()
      let basic = #"{"BACKEND_VERSION":"\#(version)"}"#
      await stub.respond("/system/global", json: basic)
      let manager = launch()
      _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      let settings = SystemViewModel(apiService: api)
      let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
      defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
      settings.defaultSearchSites = [9]
      settings.defaultSubtitleSearchSites = [8]
      let filter = SiteFilterViewModel(apiService: api)
      await stub.respond("/site", json: #"[{"id":1,"name":"站点","domain":"site.local","is_active":true}]"#)
      await filter.loadSites()
      XCTAssertEqual(filter.siteScope.range, .all)

      await stub.respond("/system/global", status: 503)
      _ = try? await api.fetchSettings()
      XCTAssertNil(api.backendVersion.confirmed)
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("9"))
      filter.selectedSites = [9]
      await filter.loadSites()
      XCTAssertEqual(filter.availableSites.map(\.id), [1])
      XCTAssertEqual(filter.selectedSites, [9])
      XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("9"))
      filter.selectedSites = []
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("1"))
      filter.selectedSites = nil
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("9"))
      XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("8"))

      let handler = MediaActionHandler(apiService: api)
      let media = MediaInfo(tmdb_id: 550, title: "A", type: "电影")
      let resource = await handler.searchResourcesTargetUsingDefaultSites(for: media, source: nil)
      let subtitle = await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: nil)
      XCTAssertEqual(resource?.sites, "9")
      XCTAssertEqual(subtitle?.sites, "8")
      await settings.loadSites()
      XCTAssertEqual(settings.defaultSearchSites, [9])
      XCTAssertEqual(settings.defaultSubtitleSearchSites, [8])

      await stub.respond("/system/global", json: basic)
      await api.verifyAccount()
      XCTAssertNotNil(api.backendVersion.confirmed)
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("9"), "补核成功不能让之前的列表变成完整配置")
      filter.selectedSites = [1, 9]
      await filter.loadSites()
      XCTAssertEqual(filter.selectedSites, [1])
      await settings.loadSites()
      XCTAssertEqual(settings.defaultSearchSites, [9])
      XCTAssertEqual(settings.defaultSubtitleSearchSites, [8])
      XCTAssertTrue(settings.needsSiteSelection([9]))
    }
  }

  func testReenabledSitesRejoinDefaultAndPageSearchesWithoutReselection() async throws {
    let manager = try await login()
    let api = manager.current
    let settings = SystemViewModel(apiService: api)
    settings.defaultSearchSites = [1, 3, 9]
    settings.defaultSubtitleSearchSites = [1, 3]
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [1, 3, 9]

    for active in [false, true] {
      await stub.respond("/site", json: #"""
        [{"id":1,"name":"一","domain":"one.local","is_active":true},
         {"id":3,"name":"三","domain":"three.local","is_active":\#(active)}]
        """#)
      await settings.loadSites()
      await filter.loadSites()
      XCTAssertEqual(settings.siteChoiceScope.range, .all)
      XCTAssertEqual(settings.defaultSearchSites, [1, 3])
      XCTAssertEqual(settings.defaultSubtitleSearchSites, [1, 3])
      XCTAssertEqual(filter.selectedSites, [1, 3])
      let expected: SearchSiteScope.Query = .sites(active ? "1,3" : "1")
      XCTAssertEqual(filter.submission(for: .resource), expected)
      let defaults = SiteFilterViewModel(apiService: api)
      await defaults.loadSites()
      XCTAssertEqual(defaults.submission(for: .resource), expected)
      XCTAssertEqual(defaults.submission(for: .subtitle), expected)
    }
  }

  func testEditingOtherSitesKeepsDisabledDefaultsAndPageChoicesUntilExplicitCleanup() async throws {
    let manager = try await login()
    let api = manager.current
    let settings = SystemViewModel(apiService: api)
    settings.defaultSearchSites = [1, 2, 3]
    settings.defaultSubtitleSearchSites = [1, 3]
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [1, 2, 3]

    func loadSites(thirdActive: Bool) async {
      await stub.respond("/site", json: #"""
        [{"id":1,"name":"一","domain":"one.local","is_active":true},
         {"id":2,"name":"二","domain":"two.local","is_active":true},
         {"id":3,"name":"三","domain":"three.local","is_active":\#(thirdActive)}]
        """#)
      await settings.loadSites()
      await filter.loadSites()
    }

    await loadSites(thirdActive: false)
    settings.defaultSearchSites.remove(2)
    settings.defaultSubtitleSearchSites.insert(2)
    filter.selectedSites = filter.editedSelection([1, 3])
    XCTAssertEqual(settings.defaultSearchSites, [1, 3])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [1, 2, 3])
    XCTAssertEqual(filter.selectedSites, [1, 3])
    XCTAssertEqual(filter.submission(for: .resource), .sites("1"))
    XCTAssertEqual(settings.siteChoiceScope.resolve(settings.defaultSubtitleSearchSites), .sites("1,2"))

    // 用户明确清理字幕站点，资源偏好和页面临时选择不受影响。
    settings.defaultSubtitleSearchSites = try XCTUnwrap(
      settings.siteChoiceScope.visibleSelection(settings.defaultSubtitleSearchSites))
    await loadSites(thirdActive: true)
    XCTAssertEqual(filter.submission(for: .resource), .sites("1,3"))
    filter.selectedSites = nil
    XCTAssertEqual(filter.submission(for: .resource), .sites("1,3"))
    XCTAssertEqual(filter.submission(for: .subtitle), .sites("1,2"))
  }

  func testPendingOwnerKeepsSelectedSitesEvenWithConfirmedVersion() async throws {
    let manager = try await pending()
    let api = manager.current
    XCTAssertNotNil(api.backendVersion.confirmed)
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [9]
    await stub.respond("/site", json: #"[{"id":1,"name":"站点","domain":"site.local","is_active":true}]"#)
    await filter.loadSites()
    XCTAssertEqual(filter.siteScope.range, .enabled)
    XCTAssertEqual(filter.selectedSites, [9])
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("9"))

    await stub.respond("/site", json: #"[{"id":1,"name":"启用","is_active":true},{"id":2,"name":"停用","is_active":false}]"#)
    filter.selectedSites = [2, 9]
    await filter.loadSites()
    XCTAssertEqual(filter.selectedSites, [2, 9])
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2,9"))
    filter.selectedSites = [2]
    XCTAssertEqual(filter.siteQuery(for: .resource), .needsSelection)
    filter.selectedSites = filter.editedSelection([1, 2, 9])
    XCTAssertEqual(filter.selectedSites, [1, 9])
    XCTAssertEqual(filter.submission(for: .resource), .sites("1,9"))
  }

  func testSiteResponseCannotClipSelectionAcrossVersionVerification() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [9]
    await stub.respond("/site", json: #"[{"id":1,"name":"站点","domain":"site.local","is_active":true}]"#)
    for attempt in 1...2 {
      await stub.holdNext("/site")
      let load = Task { await filter.loadSites() }
      await stub.waitForRequest(path: "/api/v1/site", count: attempt)
      if attempt == 1 {
        await stub.respond("/system/global", status: 503)
        _ = try? await api.fetchSettings()
        XCTAssertNil(api.backendVersion.confirmed)
      } else {
        await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
        await api.verifyAccount()
        XCTAssertNotNil(api.backendVersion.confirmed)
      }
      await stub.resumeHeld()
      await load.value
      XCTAssertEqual(filter.siteScope.range, .enabled)
      XCTAssertEqual(filter.selectedSites, [9])
    }
  }

  private func loginForSiteFallback() async throws -> SessionManager {
    await configure()
    await stub.respond("/login/access-token", json: #"{"access_token":"viewer","token_type":"bearer","user_id":1,"user_name":"viewer","permissions":{"search":true}}"#)
    await stub.respond("/user/current", json: #"{"id":1,"name":"viewer","permissions":{"search":true}}"#)
    await stub.respond("/system/global", status: 503)
    await stub.respond("/site/rss", json: #"[{"id":1,"name":"订阅站","is_active":true}]"#)
    let manager = launch()
    _ = try await manager.login(username: "viewer", password: "secret", serverURL: server)
    manager.current.authenticationRetryDelaysForTesting = []
    XCTAssertEqual(manager.current.accessPolicy.searchSiteSource, .unverifiedSite)
    return manager
  }

  func testUnverifiedSiteFallsBackOnlyForLegacyPermissionDenial() async throws {
    for status in [400, 403] {
      let manager = try await loginForSiteFallback()
      await stub.respond("/site", status: status, json: #"{"success":false,"message":"用户权限不足"}"#)
      let filter = SiteFilterViewModel(apiService: manager.current)
      filter.selectedSites = [2]
      await filter.loadSites()
      XCTAssertNil(filter.siteLoadError)
      XCTAssertEqual(filter.siteScope.range, .subscription)
      XCTAssertEqual(filter.availableSites.map(\.id), [1])
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"))
      XCTAssertEqual(filter.siteScope.resolve([]), .sites(nil))
      let paths = await stub.requestPaths().filter { $0.contains("/site") || $0.hasSuffix("/user/current") }
      let probe = status == 403 ? ["/api/v1/user/current"] : []
      XCTAssertEqual(paths, ["/api/v1/site"] + probe + ["/api/v1/site/rss"])
    }
  }

  func testUnverifiedSiteReplayAfterRenewalFallsBackOnlyForPermissionDenial() async throws {
    for (detail, expectsFallback) in [("用户权限不足", true), ("token校验不通过", false)] {
      let manager = try await loginForSiteFallback()
      await stub.respond(
        "/site", status: 401, json: #"{"detail":"Could not validate credentials"}"#,
        headers: ["WWW-Authenticate": "Bearer"])
      await stub.respond(
        "/user/current", status: 401, json: #"{"detail":"Could not validate credentials"}"#,
        headers: ["WWW-Authenticate": "Bearer"])
      await stub.respond(
        "/login/access-token",
        json: #"{"access_token":"viewer-renewed","token_type":"bearer","user_id":1,"user_name":"viewer","permissions":{"search":true}}"#)
      await stub.setHoldLoginResponses(true)
      let filter = SiteFilterViewModel(apiService: manager.current)
      filter.selectedSites = [2]
      let load = Task { await filter.loadSites() }
      await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
      await stub.respond("/user/current", json: #"{"id":1,"name":"viewer","permissions":{"search":true}}"#)
      await stub.respond("/site", status: 403, json: #"{"detail":"\#(detail)"}"#)
      await stub.releaseLoginResponses()
      await load.value

      XCTAssertEqual(manager.current.token, "viewer-renewed", detail)
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"), detail)
      let siteCalls = await stub.calls(under: "/site")
      if expectsFallback {
        XCTAssertNil(filter.siteLoadError, detail)
        XCTAssertEqual(filter.siteScope.range, .subscription, detail)
        XCTAssertEqual(filter.availableSites.map(\.id), [1], detail)
        XCTAssertEqual(siteCalls, ["GET /api/v1/site", "GET /api/v1/site", "GET /api/v1/site/rss"], detail)
      } else {
        XCTAssertNotNil(filter.siteLoadError, detail)
        XCTAssertEqual(filter.siteScope.range, .unavailable, detail)
        XCTAssertEqual(siteCalls, ["GET /api/v1/site", "GET /api/v1/site"], detail)
      }
    }
  }

  func testSiteDenialWithFailedCredentialProbeNeverUsesRSS() async throws {
    for status in [400, 404, 503] {
      let manager = try await loginForSiteFallback()
      await stub.respond("/site", status: 403, json: #"{"detail":"用户权限不足"}"#)
      await stub.respond("/user/current", status: status, json: #"{"detail":"用户权限不足"}"#)
      let filter = SiteFilterViewModel(apiService: manager.current)
      filter.selectedSites = [2]
      await filter.loadSites()
      XCTAssertEqual(filter.siteScope.range, .unavailable)
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"))
      XCTAssertNotNil(filter.siteLoadError)
      if status == 503 { XCTAssertEqual(filter.siteLoadError, "服务器暂时不可用，请稍后再试") }
      let probes = await count("/user/current")
      let requests = await stub.calls(under: "/site")
      XCTAssertEqual(probes, 1)
      XCTAssertEqual(requests, ["GET /api/v1/site"])
    }
  }

  func testConfirmedModernSiteDenialNeverUsesRSS() async throws {
    let manager = try await loginForSiteFallback()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
    await manager.current.verifyAccount()
    XCTAssertEqual(manager.current.accessPolicy.searchSiteSource, .site)
    await stub.respond("/site", status: 403, json: #"{"detail":"用户权限不足"}"#)
    let filter = SiteFilterViewModel(apiService: manager.current)
    await filter.loadSites()
    XCTAssertNotNil(filter.siteLoadError)
    XCTAssertEqual(filter.siteScope.range, .unavailable)
    let requests = await stub.calls(under: "/site")
    XCTAssertEqual(requests, ["GET /api/v1/site"])
  }

  func testUnverifiedSiteFailurePreservesCauseAndSkipsRSS() async throws {
    let manager = try await loginForSiteFallback()
    let filter = SiteFilterViewModel(apiService: manager.current)
    await stub.respond("/site", json: #"[{"id":2,"name":"搜索站","is_active":true}]"#)
    await filter.loadSites()
    filter.selectedSites = []
    for (status, message) in [
      (-1, "服务器暂时没有响应，请稍后再试"), (429, "请求过于频繁，请稍后再试"),
      (500, "服务器暂时不可用，请稍后再试"), (400, "站点加载失败，请重试。"),
      (200, "站点加载失败，请重试。"),
    ] {
      await stub.respond("/site", status: status, json: #"{"detail":"参数错误"}"#)
      await filter.loadSites()
      XCTAssertEqual(filter.siteLoadError, message, "status \(status)")
      XCTAssertEqual(filter.siteScope.range, .enabled)
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"))
    }
    let rss = await count("/site/rss")
    XCTAssertEqual(rss, 0)
  }

  func testSearchOnlyForegroundFailureRetainsSiteEndpointUntilConfirmedChange() async throws {
    await configure()
    await stub.respond("/login/access-token", json: #"{"access_token":"member","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"search":true}}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/site", json: #"[{"id":1,"name":"站点","is_active":true}]"#)
    await stub.respond("/system/global", status: 503)
    _ = try? await api.fetchSettings()
    let sites = try await api.fetchSearchableSites()
    XCTAssertEqual(sites.sites.map(\.id), [1])
    let oldEndpoint = await count("/site/rss")
    XCTAssertEqual(oldEndpoint, 0)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.4"}"#)
    await api.verifyAccount()
    XCTAssertEqual(api.accessPolicy.searchSiteSource, .rss)
  }

  func testDownloadNoticePublishesWhenOnlyConfirmationChanges() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.10"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let downloads = DownloadTaskViewModel(apiService: api)
    var notices: [String?] = []
    let subscription = downloads.$downloadScopeNotice.dropFirst().sink { notices.append($0) }
    defer { subscription.cancel() }
    await stub.respond("/system/global", status: 503)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(api.accessPolicy.downloads, .own)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.10"}"#)
    await api.verifyAccount()
    XCTAssertEqual(api.accessPolicy.downloads, .own)
    XCTAssertEqual(notices, ["服务器版本待核实，暂时仅显示当前账号的下载任务。", nil])
  }

  func testSystemInfoAndManualRecheckNeverConsumeAnOldProbeResult() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let settings = SystemViewModel(apiService: api)
    await stub.respond("/system/global", status: 503)
    await api.refreshCurrentUserForStartup()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    await settings.recheckBackendVersion()
    XCTAssertFalse(settings.backendVersionCheckFailed)
    XCTAssertEqual(settings.backendVersion, "v3.3.6")
    await api.refreshCurrentUserForStartup()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.7"}"#)
    await settings.loadSystemInfo()
    XCTAssertEqual(settings.backendVersionText, "v3.3.7")
    let reads = await count("/system/global")
    XCTAssertEqual(reads, 5)
  }

  private func settingsWithIncompatibleBackend(_ client: APIService) async -> SystemViewModel {
    let data = Data("""
      {"segments":[
        {"tvVersion":"\(AppVersionInfo.currentAppVersion())","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.3.5"},
        {"tvVersion":"999.0.0","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.3.6"}
      ]}
      """.utf8)
    let settings = SystemViewModel(apiService: client,
      appUpdateService: AppUpdateService(defaults: defaults,
        fetchManifest: { .document(data) }, fetchRelease: { .installable("v999.0.0") }))
    await settings.checkVersionsIfNeeded()
    return settings
  }

  func testRestoredBackendCannotShowIncompatibilityUntilConfirmed() async throws {
    let original = try await login()
    let first = await settingsWithIncompatibleBackend(original.current)
    XCTAssertEqual(first.backendVersionStatusLine?.isIncompatible, true)
    let restored = launch()
    restored.current.authenticationRetryDelaysForTesting = []
    let settings = await settingsWithIncompatibleBackend(restored.current)
    XCTAssertEqual(settings.backendVersionText, "v3.3.5（上次确认）")
    XCTAssertNil(settings.backendVersionStatusLine)
    await settings.recheckBackendVersion()
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
  }

  func testAdminEnvironmentVersionOverridesHistoricalLabelWithoutGrantingWriteAccess() async throws {
    await configure()
    await stub.respond("/login/access-token", json: #"{"access_token":"admin","token_type":"bearer","user_id":1,"user_name":"admin","super_user":true}"#)
    let manager = launch()
    _ = try await manager.login(username: "admin", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let settings = await settingsWithIncompatibleBackend(api)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
    await stub.respond("/system/global", status: 503)
    _ = try? await api.fetchSettings()
    XCTAssertEqual(settings.backendVersionText, "v3.3.5（上次确认）")
    XCTAssertNil(settings.backendVersionStatusLine)
    await stub.respond("/system/env", json: #"{"VERSION":"v3.3.6"}"#)
    await settings.loadSystemInfo()
    XCTAssertEqual(settings.backendVersion, "v3.3.6")
    XCTAssertEqual(settings.backendVersionText, "v3.3.6")
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
    XCTAssertNil(settings.availableAppUpdateVersion, "凭据有效时环境版本可用于排除不兼容的更新")
    XCTAssertNil(api.backendVersion.confirmed)

    let credential = api.session.credentialID
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 503)
    await api.verifyAccount(.foreground)
    XCTAssertEqual(api.session.credentialID, credential)
    XCTAssertEqual(api.session.ownership.credentialRejected, true)
    XCTAssertEqual(settings.backendVersionText, "v3.3.6（上次确认）")
    XCTAssertNil(settings.backendVersionStatusLine)
    XCTAssertEqual(settings.availableAppUpdateVersion, "v999.0.0", "失效凭据下的历史版本不能决定普通更新提示")
  }

  func testVersionRecheckCannotExpandDownloadActionScope() async throws {
    try await checkDownloadScopeExpansion(previous: "v3.2.10")
    try await checkDownloadScopeExpansion(previous: "dev")
  }

  private func checkDownloadScopeExpansion(previous: String) async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"\#(previous)"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/system/global", status: -1)
    _ = try await manager.reloginStoredSession()
    await stub.respond("/download/clients", json: #"[{"name":"A","type":"qbittorrent"}]"#)
    await stub.respond("/download", json: #"[{"hash":"same","username":"test-user","title":"任务","name":"任务","state":"downloading","progress":10}]"#)
    let model = DownloadTaskViewModel(apiService: api)
    await model.initialLoad()
    XCTAssertEqual(api.accessPolicy.downloads, .own)
    XCTAssertEqual(model.downloadScopeNotice, "服务器版本待核实，暂时仅显示当前账号的下载任务。")
    XCTAssertEqual(model.downloads.first?.hash, "same")
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.11"}"#)
    let sent = await model.stopDownload(clientName: "A", hash: "same")
    XCTAssertFalse(sent)
    XCTAssertEqual(model.errorMessage, "下载任务范围已变化，请重新选择任务并操作")
    XCTAssertEqual(api.accessPolicy.downloads, .all)
    XCTAssertNil(model.downloadScopeNotice)
    let calls = await stub.calls(under: "/download/stop")
    XCTAssertTrue(calls.isEmpty)
  }

  func testBatchRedoWithoutTargetRequiresConfirmedVersionBeforeSending() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"dev"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    XCTAssertEqual(api.backendVersion, .unknown)
    let model = ReorganizeViewModel(logIds: [42, 43], fileItem: nil, apiService: api)
    model.prepareSubmission()
    XCTAssertNil(model.confirmation?.first?.reorganize)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.4.1"}"#)
    let sent = await model.submit(background: true)
    XCTAssertFalse(sent)
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.4.1"))
    XCTAssertFalse(model.unconfirmed)
    let requests = await stub.calls(under: "/transfer/manual")
    XCTAssertTrue(requests.isEmpty)
    model.prepareSubmission()
    XCTAssertEqual(model.confirmation?.map(\.reorganize), [true, true])
  }

  func testFirstVersionCheckCannotChangeStorageOfPreparedTransfer() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"dev"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    XCTAssertEqual(api.backendVersion, .unknown)
    let model = ReorganizeViewModel(logIds: [42], fileItem: nil, targetStorage: "archive", apiService: api)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.0"}"#)
    let submitted = await model.submit(background: false)
    XCTAssertFalse(submitted)
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.0"))
    XCTAssertEqual(model.errorMessage, "目标存储规则已变化，请重新确认整理目录")
    let calls = await stub.calls(under: "/transfer/manual")
    XCTAssertTrue(calls.isEmpty)
  }

  func testShelfRefreshRetriesOldTokenRejectionButFallsBackForMissingArtwork() async throws {
    for missingArtwork in [false, true] {
      let manager = try await login()
      let api = manager.current
      let store = try shelfStore()
      let path = missingArtwork ? "/art" : "/recommend/movie"
      let success = #"[{"tmdb_id":10,"type":"电影","title":"卡片","poster_path":"https://images.local/1.jpg","backdrop_path":"https://session-refresh-tests.local/api/v1/art"}]"#
      await stub.respond("/recommend/movie", json: success)
      await stub.respond(path, status: missingArtwork ? 404 : 401)
      await stub.holdNext(path)
      let publisher = TopShelfManager(
        manager: manager, store: store, fetchSources: { [] },
        fetchRecommendations: { _ in try await api.fetchRecommend(path: "/recommend/movie") },
        fetchDetail: { $0 },
        fetchImage: { url in
          guard url.path.hasSuffix("/art") else {
            return TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
          }
          return try await api.fetchTopShelfImageResource(at: url)
        },
        storeToken: { _, _ in true }, notifyChange: {})
      publisher.start()
      await stub.waitForRequest(path: "/api/v1" + path)
      await stub.respond("/login/access-token", json: #"{"access_token":"renewed","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
      _ = try await manager.reloginStoredSession()
      await stub.respond("/recommend/movie", json: success)
      await stub.respond("/art", status: 404)
      await stub.resumeHeld()
      let deadline = ContinuousClock.now + .seconds(3)
      while publisher.status == .syncing && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(publisher.status, .ready)
      XCTAssertEqual(try store.loadState()?.snapshot?.items.first?.needsImageRetry, true)
      let loads = await count("/recommend/movie")
      XCTAssertEqual(loads, missingArtwork ? 1 : 2)
      let imageLoads = await count("/art")
      XCTAssertEqual(imageLoads, 1)
    }
  }

  func testApplicableShelfSyncContinuesAcrossRenewal() async throws {
    let manager = try await login()
    let api = manager.current
    let store = try shelfStore()
    var shared: [String] = []
    await stub.respond("/recommend/movie",
      json: #"[{"tmdb_id":10,"type":"电影","title":"卡片","poster_path":"https://images.local/1.jpg"}]"#)
    await stub.holdNext("/recommend/movie")
    let publisher = TopShelfManager(
      manager: manager, store: store, fetchSources: { [] },
      fetchRecommendations: { _ in try await api.fetchRecommend(path: "/recommend/movie") },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { token, _ in shared.append(token); return true }, notifyChange: {})
    publisher.start()
    await stub.waitForRequest(path: "/api/v1/recommend/movie")
    await stub.respond("/login/access-token", json: #"{"access_token":"renewed","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(shared.last, "renewed")
    await stub.resumeHeld()
    let deadline = ContinuousClock.now + .seconds(3)
    while publisher.status != .ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(publisher.status, .ready)
    XCTAssertEqual(try store.loadState()?.snapshot?.items.count, 1)
    let loads = await count("/recommend/movie")
    XCTAssertEqual(loads, 1)
  }

  func testVersionIsRestoredOnlyForTheSameLoginAndNeverGrantsAccess() async throws {
    let original = try await login()
    let manager = launch()
    let client = manager.current
    client.authenticationRetryDelaysForTesting = []
    XCTAssertEqual(client.backendVersion, .provisional(try XCTUnwrap(MoviePilotVersion("v3.3.5"))))
    XCTAssertEqual(client.settings?.BACKEND_VERSION, "v3.3.5")
    XCTAssertTrue(client.supportsSharedMediaMapping)
    XCTAssertFalse(client.accessPolicy.distinguishesForbidden)
    XCTAssertFalse(client.accessPolicy.canReadRules)
    XCTAssertEqual(client.accessPolicy.searchSiteSource, .unverifiedSite)
    await stub.respond("/system/global", status: -1)
    await client.refreshCurrentUserForStartup()
    XCTAssertTrue(manager.session.canMaintainAccount)
    XCTAssertEqual(launch().session.backendVersion, original.session.backendVersion.pending)
    await stub.respond("/widget/context", status: 403)
    _ = try await manager.login(username: "other", password: "secret", serverURL: server + ":8443")
    XCTAssertEqual(manager.session.backendVersion, .unknown)
    XCTAssertNil(manager.current.settings)
    XCTAssertEqual(launch().session.backendVersion, .unknown)
  }

  func testRestoredVersionAloneCannotConfigureOrRefreshShelf() async throws {
    let manager = try await login()
    let store = try shelfStore()
    let first = shelf(manager, store: store)
    first.start(refreshImmediately: false)
    await first.refreshNow()
    let preview = try XCTUnwrap(try store.loadState()?.snapshot)
    let cold = launch()
    let api = cold.current
    api.authenticationRetryDelaysForTesting = []
    var shared: [String] = []
    let publisher = shelf(cold, store: store) { shared.append($0) }
    publisher.start(refreshImmediately: false)
    await stub.respond("/system/global", status: 503)
    await api.refreshCurrentUserForStartup()
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertEqual(api.settings?.BACKEND_VERSION, "v3.3.5")
    await publisher.refreshNow()
    XCTAssertEqual(publisher.status, .waitingForConfiguration)
    XCTAssertTrue(shared.isEmpty)
    XCTAssertNil(try store.loadState()?.refreshConfiguration)
    XCTAssertEqual(try store.loadState()?.snapshot, preview)

    // 真正读到的图片设置不依赖版本号能否解析。
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"dev","GLOBAL_IMAGE_CACHE":true}"#)
    _ = try await api.fetchSettings()
    XCTAssertNil(api.backendVersion.confirmed)
    let deadline = ContinuousClock.now + .seconds(3)
    while publisher.status != .ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(publisher.status, .ready)
    XCTAssertFalse(shared.isEmpty)
    let published = try XCTUnwrap(try store.loadState())
    XCTAssertEqual(published.refreshConfiguration?.useImageCache, true)
    XCTAssertEqual(published.snapshot?.refreshConfiguration?.useImageCache, true)
  }

  func testMissingVersionFieldDoesNotInvalidateLegacySession() async throws {
    await configure()
    _ = try seedLegacy()
    let manager = launch()
    XCTAssertEqual(manager.session.token, "original")
    XCTAssertEqual(manager.session.backendVersion, .unknown)
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.backendVersion, BackendVersion("v3.3.5"))
    XCTAssertEqual(launch().session.backendVersion, manager.session.backendVersion.pending)
  }

  func testAuthenticatedOwnerDenialAllowsOnlyVersionIndependentWritesOnCustomBuilds() async throws {
    for version in ["dev", "v3.1.9-custom"] {
      for code in [401, 403, 404] {
        await configure()
        await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"\#(version)"}"#)
        await stub.respond("/widget/context", status: code)
        let manager = launch()
        _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
        let api = manager.current
        api.authenticationRetryDelaysForTesting = []
        XCTAssertEqual(api.backendVersion, .unknown)
        XCTAssertEqual(api.session.account?.owner, .unsupported)
        XCTAssertTrue(api.session.canMaintainAccount)
        let deleted = try await api.deleteSubscription(id: 12)
        XCTAssertTrue(deleted)
        let versionReads = await count("/system/global")
        XCTAssertEqual(versionReads, 1, "固定协议的操作不需要等待版本补读")
        do {
          _ = try await api.resetSubscription(id: 12)
          XCTFail("版本未知时不能猜测重置订阅的请求方法")
        } catch let error as APIError {
          guard case .backendVersionUnavailable = error else { throw error }
          XCTAssertEqual(error.localizedDescription, "无法确认 MoviePilot 版本，这次操作没有执行。请检查服务器版本和网络连接。")
          XCTAssertEqual(APIError.failureText(error, fallback: "失败"), error.localizedDescription)
        }
        let writes = await stub.calls(under: "/subscribe")
        XCTAssertEqual(writes, ["DELETE /api/v1/subscribe/12"])
        let logins = await count("/login/access-token")
        XCTAssertEqual(logins, 1)
      }
    }
  }

  func testDeniedOwnerIsRetriedEvenWhenOnlyTheOwnerEndpointRecovers() async throws {
    for status in [503, 200] {
      let manager = try await login()
      let old = manager.current
      await stub.respond("/system/global", status: status, json: #"{"BACKEND_VERSION":"broken"}"#)
      await stub.respond("/widget/context", status: 403)
      _ = try await manager.reloginStoredSession()
      let fallback = manager.current
      fallback.authenticationRetryDelaysForTesting = []
      XCTAssertFalse(old.isValid)
      XCTAssertEqual(fallback.session.account?.owner, .unsupported)
      XCTAssertTrue(fallback.session.canMaintainAccount)
      XCTAssertNil(fallback.backendVersion.confirmed)
      do { _ = try await old.deleteSubscription(id: 12); XCTFail() } catch is CancellationError {}

      await owner(status == 503 ? a : b)
      await fallback.verifyAccount(.foreground)
      XCTAssertFalse(fallback.isValid)
      XCTAssertEqual(manager.session.account?.owner, .verified(status == 503 ? a : b))
      XCTAssertTrue(manager.session.canMaintainAccount)
      XCTAssertNil(manager.session.backendVersion.confirmed)
      do { _ = try await fallback.deleteSubscription(id: 12); XCTFail() } catch is CancellationError {}
      let sent = await count("/subscribe/12")
      XCTAssertEqual(sent, 0)
      let deleted = try await manager.current.deleteSubscription(id: 12)
      XCTAssertTrue(deleted)
    }
  }

  func testOnlyForegroundRetriesDeniedOwnerOnSupportedConfirmedVersion() async throws {
    for version in ["v3.1.9", "v3.2.0"] {
      await configure()
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"\#(version)"}"#)
      await stub.respond("/widget/context", status: 403)
      let manager = launch()
      _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
      let client = manager.current
      XCTAssertEqual(client.session.account?.owner, .unsupported)
      XCTAssertEqual(client.backendVersion, BackendVersion(version))
      await owner(b)
      await client.verifyAccount(.tabChange)
      let afterTab = await count("/widget/context")
      XCTAssertEqual(afterTab, 1)
      XCTAssertTrue(client.isValid)

      await stub.respond("/widget/context", status: 503)
      await client.verifyAccount(.foreground)
      XCTAssertTrue(client.session.canMaintainAccount)
      XCTAssertEqual(client.session.account?.owner, .unsupported)
      await owner(b)
      await client.verifyAccount(.foreground)
      await manager.current.verifyAccount(.foreground)
      let probes = await count("/widget/context")
      let versions = await count("/system/global")
      XCTAssertEqual(versions, 1)
      if version == "v3.1.9" {
        XCTAssertEqual(probes, 1)
        XCTAssertTrue(client.isValid)
        XCTAssertEqual(manager.session.account?.owner, .unsupported)
      } else {
        XCTAssertEqual(probes, 3)
        XCTAssertFalse(client.isValid)
        XCTAssertEqual(manager.session.account?.owner, .verified(b))
        do { _ = try await client.deleteSubscription(id: 12); XCTFail() } catch is CancellationError {}
        let writes = await count("/subscribe/12")
        XCTAssertEqual(writes, 0)
      }
    }
  }

  func testForegroundJoiningChallengeRechecksDeniedOwnerWithoutAnotherProbe() async throws {
    try await foregroundJoiningChallenge(probeFails: false)
  }

  func testForegroundJoiningFailedChallengeIsolatesConflictingOwner() async throws {
    try await foregroundJoiningChallenge(probeFails: true)
  }

  private func foregroundJoiningChallenge(probeFails: Bool) async throws {
    await configure()
    await stub.respond("/widget/context", status: 404)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    XCTAssertEqual(api.session.account?.owner, .unsupported)
    XCTAssertFalse(api.needsVerification)
    await owner(b)
    await stub.respond("/dashboard/storage", status: 401)
    if probeFails { await stub.respond("/user/current", status: 503) }
    await stub.holdNext("/user/current")
    let read = Task { try? await api.fetchStorage() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    let foreground = Task { await api.verifyAccount(.foreground) }
    await waitForRecoveryCallers(2, on: api)
    await stub.resumeHeld()
    await foreground.value
    _ = await read.value
    let probes = await count("/user/current")
    let owners = await count("/widget/context")
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(owners, 2, "登录一次，回前台补查一次")
    if probeFails {
      XCTAssertNil(manager.session.account)
      XCTAssertTrue(manager.session.ownership.pending)
      XCTAssertTrue(manager.current.isAuthenticationRetryScheduledForTesting)
    } else {
      XCTAssertEqual(manager.session.account?.owner, .verified(b))
    }
    XCTAssertFalse(api.isValid)
  }

  func testForegroundOwnerRecheckHonorsRetryAfterWithoutSuspendingFallback() async throws {
    await configure()
    await stub.respond("/widget/context", status: 404)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    await stub.respond("/widget/context", status: 429, headers: ["Retry-After": "60"])
    await api.verifyAccount(.foreground)
    await owner(a)
    await api.verifyAccount(.foreground)
    let deleted = try await api.deleteSubscription(id: 12)
    XCTAssertTrue(deleted)
    XCTAssertEqual(manager.session.account?.owner, .unsupported)
    let probes = await count("/widget/context")
    XCTAssertEqual(probes, 2)
  }

  func testUnresolvedVersionAndDeniedOwnerShareRetryBudget() async throws {
    for throttled in [true, false] {
      let manager = try await login()
      await stub.respond("/system/global", status: throttled ? 429 : 503,
        headers: throttled ? ["Retry-After": "60"] : [:])
      await stub.respond("/widget/context", status: 401)
      _ = try await manager.reloginStoredSession()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      for _ in 0..<6 {
        do { _ = try await api.resetSubscription(id: 12); XCTFail() } catch let error as VerificationFailure {
          XCTAssertEqual(error.reason, throttled ? .throttled : .server)
        }
      }
      let owners = await count("/widget/context")
      let versions = await count("/system/global")
      XCTAssertEqual(owners, throttled ? 2 : 6, "首次登录后，换票和补核合计最多五次")
      XCTAssertEqual(versions, owners)
      XCTAssertTrue(api.session.canMaintainAccount)
      let writes = await count("/subscribe/reset/12")
      XCTAssertEqual(writes, 0)
    }
  }

  func testTemporaryOwnerFailureOnRenewalCannotReusePriorDenial() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"dev"}"#)
    await stub.respond("/widget/context", status: 404)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    XCTAssertEqual(api.session.account?.owner, .unsupported)
    XCTAssertTrue(api.session.canMaintainAccount)

    await stub.respond("/widget/context", status: 503)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.current === api)
    XCTAssertTrue(api.session.ownership.pending)
    let before = await count("/user/current")
    do { _ = try await api.deleteSubscription(id: 12); XCTFail() } catch is OwnershipUnconfirmed {}
    let after = await count("/user/current")
    XCTAssertEqual(after, before, "换票已核实主凭据，只补查缺失的归属和版本")
    let writes = await count("/subscribe/12")
    XCTAssertEqual(writes, 0)
  }

  func testOwnerDenialCannotVerifyRestoredCredentialsWhenPrimaryProbeFails() async throws {
    let original = try await login()
    let manager = launch()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/system/global", status: 503)
    await stub.respond("/widget/context", status: 404)
    await stub.respond("/user/current", status: 503)
    await api.refreshCurrentUserForStartup()
    XCTAssertEqual(api.session.account, original.session.account)
    XCTAssertTrue(api.session.ownership.pending)
    do { _ = try await api.deleteSubscription(id: 12); XCTFail() } catch is OwnershipUnconfirmed {}
    let writes = await count("/subscribe/12")
    XCTAssertEqual(writes, 0)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    await api.verifyAccount()
    XCTAssertFalse(api.isValid)
    XCTAssertEqual(manager.session.account?.owner, .unsupported)
    XCTAssertTrue(manager.session.canMaintainAccount)
  }

  func testFirstConfirmedVersionDeterminesUnsentSubscriptionMethod() async throws {
    await configure()
    await stub.respond("/system/global", json: "{}")
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    XCTAssertEqual(api.backendVersion, .unknown)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
    await stub.respond("/subscribe/reset/12", json: #"{"success":true}"#)
    let result = try await api.resetSubscription(id: 12)
    XCTAssertTrue(result.success)
    let writes = await stub.calls(under: "/subscribe/reset")
    XCTAssertEqual(writes, ["POST /api/v1/subscribe/reset/12"])
    let owners = await count("/widget/context")
    XCTAssertEqual(owners, 1)
    let versions = await count("/system/global")
    XCTAssertEqual(versions, 2)
  }

  func testVersionResolvedDuringPreparationIsRecheckedAtSend() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.0"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/system/global", json: "{}")
    _ = try await api.fetchSettings()
    XCTAssertEqual(api.backendVersion, .unknown)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.0"}"#)
    do {
      _ = try await api.withVerifiedMutation(requiring: .subscription) {
        XCTAssertTrue(api.backendVersion.confirmedSupports("v3.0.0"))
        await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v2.15.6"}"#)
        _ = try await api.fetchSettings()
        return try await api.resetSubscription(id: 12)
      }
      XCTFail("目标复核期间协议变了，不能发送")
    } catch is BackendChanged {}
    let calls = await count("/subscribe/reset/12")
    XCTAssertEqual(calls, 0)
  }

  func testVersionAndTokenArePublishedTogetherAndKeepApplicableCaches() async throws {
    let manager = try await login()
    let api = manager.current
    let poster = try XCTUnwrap(URL(string: server + "/api/v1/system/img/poster"))
    let downloader = try XCTUnwrap(api.imageDownloader(for: poster))
    let scope = api.sessionScope
    await stub.respond("/subscribe", json: #"[{"id":12,"name":"已缓存","type":"电影","tmdbid":10}]"#)
    _ = try await api.fetchSubscriptions()
    await stub.respond("/login/access-token", json: #"{"access_token":"renewed","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": "resource_cookie=renewed; Path=/api/v1"])
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    await stub.holdNext("/widget/context")
    let renewal = Task { try await manager.reloginStoredSession() }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 2)
    await stub.waitForRequest(path: "/api/v1/system/global", count: 2)
    XCTAssertNotEqual(api.token, "renewed")
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.5"))
    let before = try await api.fetchSubscriptions()
    await stub.resumeHeld()
    _ = try await renewal.value
    XCTAssertTrue(manager.current === api && api.sessionScope === scope)
    XCTAssertEqual(api.token, "renewed")
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.6"))
    XCTAssertTrue(api.imageDownloader(for: poster) === downloader)
    let image = api.imageRequestModifier(for: poster)?.modified(for: URLRequest(url: poster))
    XCTAssertEqual(image?.value(forHTTPHeaderField: "Cookie"), "resource_cookie=renewed")
    let after = try await api.fetchSubscriptions()
    XCTAssertEqual(before.first?.id, 12)
    XCTAssertEqual(after.first?.id, 12)
    let requests = await count("/subscribe")
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(launch().session.backendVersion, api.backendVersion.pending)
  }

  func testSearchOnlyUpgradeReplacesRSSWithoutDroppingSelectionOrOtherCaches() async throws {
    await configure()
    await stub.respond("/login/access-token", json: #"{"access_token":"viewer","token_type":"bearer","user_id":1,"user_name":"viewer","permissions":{"search":true}}"#)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.4"}"#)
    await stub.respond("/site/rss", json: #"[{"id":1,"name":"旧站","is_active":true}]"#)
    await stub.respond("/site", json: #"[{"id":2,"name":"新站","is_active":true}]"#)
    await stub.respond("/tmdb/110/1", json: #"[{"id":11,"episode_number":1,"name":"第一集"}]"#)
    let manager = launch()
    _ = try await manager.login(username: "viewer", password: "secret", serverURL: server)
    let api = manager.current
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [3]
    await filter.loadSites()
    XCTAssertEqual(filter.availableSites.map(\.id), [1])
    _ = try await api.fetchTmdbEpisodes(tmdbID: 110, season: 1, episodeGroup: nil)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.current === api)
    XCTAssertFalse(filter.hasLoadedSites)
    XCTAssertEqual(api.accessPolicy.searchSiteSource, .site)
    await filter.loadSites()
    XCTAssertEqual(filter.availableSites.map(\.id), [2])
    XCTAssertEqual(filter.siteScope.range, .enabled)
    XCTAssertEqual(filter.selectedSites, [3])
    let episodes = try await api.fetchTmdbEpisodes(tmdbID: 110, season: 1, episodeGroup: nil)
    XCTAssertEqual(episodes.first?.name, "第一集")
    let calls = await count("/tmdb/110/1")
    XCTAssertEqual(calls, 1)
  }

  func testUnknownVersionBetweenLegacyAndModernCannotSkipOwnerRecheck() async throws {
    for invalid in ["{}", #"{"BACKEND_VERSION":"broken"}"#] {
      await configure()
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.1.9"}"#)
      await stub.respond("/widget/context", status: 404)
      let manager = launch()
      _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      XCTAssertEqual(api.session.account?.owner, .unsupported)
      await stub.respond("/system/global", json: invalid)
      _ = try await api.fetchSettings()
      XCTAssertEqual(api.backendVersion, .unknown)
      await owner(b)
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.0"}"#)
      if invalid == "{}" {
        _ = try await api.fetchSettings()
        XCTAssertTrue(api.session.ownership.pending)
      } else {
        await api.verifyAccount()
        XCTAssertFalse(api.isValid, "并行核对已取得新 owner，应立即隔离旧实例")
      }
      do { _ = try await api.deleteSubscription(id: 12); XCTFail() } catch is CancellationError {}
      XCTAssertFalse(api.isValid)
      XCTAssertEqual(manager.session.account?.owner, .verified(b))
      let owners = await count("/widget/context")
      let writes = await count("/subscribe/12")
      XCTAssertEqual(owners, 2)
      XCTAssertEqual(writes, 0)
    }
  }

  func testForegroundRechecksOwnershipAcrossTheContextEndpointBoundary() async throws {
    let manager = try await login()
    let initial = manager.current
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.1.9"}"#)
    do { _ = try await initial.fetchSettings(); XCTFail() } catch is CancellationError {}
    XCTAssertFalse(initial.isValid)
    XCTAssertEqual(manager.session.account?.owner, .unsupported)
    let legacy = manager.current
    legacy.authenticationRetryDelaysForTesting = []
    await owner(b)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.0"}"#)
    _ = try await legacy.fetchSettings()
    XCTAssertTrue(manager.session.ownership.pending)
    do { _ = try await legacy.deleteSubscription(id: 12); XCTFail() } catch is CancellationError {}
    XCTAssertFalse(legacy.isValid)
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    XCTAssertEqual(manager.session.backendVersion, BackendVersion("v3.2.0"))
    let calls = await count("/subscribe/12")
    XCTAssertEqual(calls, 0)
    let versionCalls = await count("/system/global")
    XCTAssertEqual(versionCalls, 3)
  }

  func testLegacySeasonsRebuildUnderSameBusinessKeyWhenForegroundDetectsUpgrade() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v2.15.6"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let media = MediaInfo(tmdb_id: 110, source: "themoviedb", title: "剧", type: "电视剧", season: 2)
    await stub.respond("/media/seasons", json: #"[{"season_number":1}]"#)
    await stub.holdNext("/media/seasons")
    let request = Task { try await api.getMediaSeasons(media: media) }
    await stub.waitForRequest(path: "/api/v1/media/seasons")
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.0"}"#)
    _ = try await api.fetchSettings()
    await stub.respond("/media/seasons", json: #"[{"season_number":2}]"#)
    await stub.resumeHeld()
    let seasons = try await request.value
    let cached = try await api.getMediaSeasons(media: media)
    XCTAssertEqual(seasons.compactMap(\.season_number), [2])
    XCTAssertEqual(cached.compactMap(\.season_number), [2])
    let queries = await stub.queries("/media/seasons")
    XCTAssertEqual(queries.count, 2)
    XCTAssertEqual(queries.first?["mediaid"], "tmdb:110")
    XCTAssertNil(queries.last?["mediaid"])
    XCTAssertEqual(queries.last?["media_source"], "themoviedb")
    XCTAssertEqual(queries.last?["media_id"], "110")
    XCTAssertEqual(queries.last?["season"], "2")
    XCTAssertEqual(launch().session.backendVersion, api.backendVersion.pending)
  }

  func testSubtitleDownloadBlockedDuringVerificationIsNotSent() async throws {
    let manager = try await pending()
    let model = SubtitleDownloadViewModel(
      subtitle: SubtitleInfo(title: "字幕", enclosure: "https://sub.example/a.zip"),
      request: SubtitleSearchRequest(kind: .title(keyword: "搜索"), sites: nil, displayTitle: "搜索", mediaInfo: nil),
      apiService: manager.current)
    model.mediaId = "550"
    let submission = try XCTUnwrap(model.submit())
    await submission.value
    XCTAssertEqual(model.remoteExchange, .failed(.notSent))
    XCTAssertEqual(model.statusMessage, OwnershipUnconfirmed.pending.localizedDescription)
    let writes = await count("/download/subtitle")
    XCTAssertEqual(writes, 0)
  }

  func testVersionCheckClassifiesHTTPFailuresBeforeSendingMutation() async throws {
    typealias Reason = APIError.TemporaryFailure
    let cases: [(Int, Reason?)] = [
      (404, nil), (408, .timeout), (429, .throttled), (500, .server), (502, .server), (200, nil),
    ]
    for (status, expected) in cases {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      await stub.respond("/system/global", status: status, json: #"{"success":false,"message":"429: 版本未知"}"#)
      _ = try await manager.reloginStoredSession()
      do {
        _ = try await api.resetSubscription(id: 12)
        XCTFail("必须先核实版本")
      } catch let failure as VerificationFailure {
        XCTAssertEqual(APIError.WriteFailure(failure), .notSent)
        XCTAssertEqual(failure.reason, expected, "HTTP \(status)")
        guard case APIError.httpStatus(let code, _, _) = failure.underlying else {
          return XCTFail("补核失败丢失原始 HTTP 错误")
        }
        XCTAssertEqual(code, status)
      } catch APIError.backendVersionUnavailable {
        XCTAssertNil(expected, "HTTP \(status)")
      }
      let writes = await count("/subscribe/reset/12")
      XCTAssertEqual(writes, 0)
    }
  }

  func testPendingVersionAndOwnerShareChecksAndDoNotRepeatUnsentWrite() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/system/global", status: 503)
    await stub.respond("/widget/context", status: -1)
    _ = try await manager.reloginStoredSession()
    await owner(a)
    await stub.respond("/subscribe/reset/12", json: #"{"success":true}"#)
    await stub.holdNext("/widget/context")
    let first = Task { try await api.resetSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let second = Task { try await api.resetSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/system/global", count: 3)
    await stub.resumeHeld()
    for write in [first, second] {
      do { _ = try await write.value; XCTFail() } catch let failure as VerificationFailure {
        XCTAssertEqual(failure.localizedDescription, "服务器暂时不可用，这次操作没有执行，请稍后再试")
      }
    }
    let owners = await count("/widget/context")
    let versions = await count("/system/global")
    XCTAssertEqual(owners, 3)
    XCTAssertEqual(versions, 3)
    XCTAssertTrue(manager.session.canMaintainAccount)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    await api.verifyAccount()
    let before = await count("/subscribe/reset/12")
    XCTAssertEqual(before, 0)
    let result = try await api.resetSubscription(id: 12)
    XCTAssertTrue(result.success)
    let calls = await stub.calls(under: "/subscribe/reset")
    XCTAssertEqual(calls, ["POST /api/v1/subscribe/reset/12"])
  }

  func testManualTrialRulesVerifyProvisionalVersionBeforeAccessingServerSettings() async throws {
    await configure()
    await stub.respond("/login/access-token", json:
      #"{"access_token":"admin","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":true}"#)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","is_superuser":true}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let service = api.sessionScope.episodeTrial
    service.noteFilterGroupPresent()  // 关闭后台自动补齐，只观察设置页的操作。
    await stub.respond("/system/global", status: 503)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.5").pending)

    let path = "/system/setting/UserFilterRuleGroups"
    let before = await count("/system/global")
    let blocked = await service.addFilterRulesFromSettings()
    guard case .failed(let reason) = blocked else { return XCTFail("版本补核失败时应给出原因") }
    XCTAssertTrue(reason.contains("服务器暂时不可用"))
    let attempted = await count("/system/global")
    XCTAssertEqual(attempted, before + 1)
    let blockedRequests = await stub.calls(under: "/system/setting")
    XCTAssertTrue(blockedRequests.isEmpty)

    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
    await stub.respond(path, json: #"{"value":[{"name":"\#(EpisodeTrialFilterProvisioning.groupName)"}]}"#)
    let retried = await service.addFilterRulesFromSettings()
    XCTAssertEqual(retried, .ready)
    let requests = await stub.calls(under: "/system/setting")
    XCTAssertEqual(requests, ["GET /api/v1" + path])
  }

  func testWriteWaitingForRenewalPreservesTransportFailureAndCancellation() async throws {
    for code: URLError.Code? in [.notConnectedToInternet, .timedOut, nil] {
      let manager = try await login()
      let api = manager.current
      await stub.setHoldLoginResponses(true)
      await stub.setLoginTransportError(code)
      let renewal = Task { try await manager.reloginStoredSession() }
      await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
      // 等待写入加入本次换票后才在主线程放行，取消时旧实例仍然有效。
      let release = Task { @MainActor in
        if code == nil { api.authRecovery.cancelRenewal() }
        await stub.releaseLoginResponses()
      }
      do {
        _ = try await api.deleteSubscription(id: 12)
        XCTFail("换票未成功，不能发出删除")
      } catch is CancellationError {
        XCTAssertNil(code)
      } catch {
        let feedback = APIError.failureText(error, fallback: "")
        if code == .notConnectedToInternet {
          XCTAssertEqual(feedback, "网络连接不可用，这次操作没有执行，请检查网络")
        } else if code == .timedOut {
          XCTAssertEqual(feedback, "服务器暂时没有响应，这次操作没有执行，请稍后再试")
        } else {
          XCTFail("取消不应触发业务错误，收到 \(error)")
        }
      }
      await release.value
      _ = await renewal.result
      XCTAssertTrue(api.isValid)
      let writes = await count("/subscribe/12")
      XCTAssertEqual(writes, 0)
    }
  }

  func testRenewalBeforeWriteRejectsChangedProtocolButAllowsSameMethod() async throws {
    for next in ["v2.15.6", "v3.0.1"] {
      await configure()
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.0"}"#)
      let manager = launch()
      _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
      let api = manager.current
      await stub.respond("/subscribe/reset/12", json: #"{"success":true}"#)
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"\#(next)"}"#)
      await stub.holdNext("/system/global")
      let renewal = Task { try await manager.reloginStoredSession() }
      await stub.waitForRequest(path: "/api/v1/system/global", count: 2)
      let write = Task { try await api.resetSubscription(id: 12) }
      await Task.yield()
      let during = await count("/subscribe/reset/12")
      XCTAssertEqual(during, 0)
      await stub.resumeHeld()
      _ = try await renewal.value
      do {
        let result = try await write.value
        XCTAssertEqual(next, "v3.0.1")
        XCTAssertTrue(result.success)
      } catch is BackendChanged {
        XCTAssertEqual(next, "v2.15.6")
      }
      let calls = await stub.calls(under: "/subscribe/reset")
      XCTAssertEqual(calls, next == "v2.15.6" ? [] : ["POST /api/v1/subscribe/reset/12"])
    }
  }

  func testProvisionalVersionCannotWaiveSubscriptionResetAndRecheckNeverClearsProgress() async throws {
    try await checkSubscriptionResetWarning(refreshWhileConfirming: false)
    try await checkSubscriptionResetWarning(refreshWhileConfirming: true)
  }

  private func checkSubscriptionResetWarning(refreshWhileConfirming: Bool) async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.1.9"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let original = Subscribe(id: 12, name: "示例", type: "电视剧", season: 1, tmdbid: 10)
    let model = SubscribeSheetViewModel(subscribe: original, apiService: api)
    model.subscribe.season = 2
    XCTAssertFalse(model.willResetSubscriptionProgressOnSave)
    await stub.respond("/widget/context", status: 404)
    await stub.respond("/system/global", status: 503)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(model.willResetSubscriptionProgressOnSave)
    let saveVersion = model.saveVersion
    XCTAssertEqual(saveVersion, BackendVersion("v3.1.9").pending)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.0"}"#)
    if refreshWhileConfirming {
      await api.verifyAccount()
      XCTAssertEqual(model.saveVersion, BackendVersion("v3.2.0"))
      XCTAssertEqual(SubscribeIdentityResetConfirmation.text(for: saveVersion).title, "修改季或剧集组可能会重置进度")
    }
    let saved = await model.save(from: saveVersion)
    XCTAssertFalse(saved)
    XCTAssertEqual(model.errorMessage, "服务器已更新，请重新操作")
    let writes = await stub.calls(under: "/subscribe")
    XCTAssertTrue(writes.isEmpty)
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
    } catch let error as OwnershipUnconfirmed {
      XCTAssertEqual(APIError.failureText(error, fallback: ""), "账号已核实，这次操作没有执行，请重新操作")
    }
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
    var firstPageResets = 0
    let firstPage = first.navigationResets.sink { _ in firstPageResets += 1 }
    defer { observation.cancel(); firstPage.cancel() }
    NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: first)
    XCTAssertEqual(firstPageResets, 1)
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
    XCTAssertEqual(firstPageResets, 1, "旧页面既不接收失效客户端的迟到通知，也不跟随新账号")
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

  func testQueuedGridPreloadStaysWithItsPageClient() async throws {
    let manager = try await login()
    let first = manager.current
    let grid = GridPreloadDebouncer()
    let item = MediaInfo(tmdb_id: 123, title: "延迟预载", type: "电影")
    var clients: [APIService] = []
    func schedule(_ client: APIService) {
      grid.schedule(for: item, listIdentity: .make(), stackID: UUID(), apiService: client, delayMs: 0) {
        api, _, _ in clients.append(api)
      }
    }

    schedule(first)
    manager.logout()
    XCTAssertFalse(first.isValid)
    schedule(manager.current)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(clients.count, 1)
    XCTAssertTrue(clients.first === manager.current)
  }

  func testForegroundWaitsForIndependentOwnerLookupAfterUserProbe() async throws {
    let manager = try await pending()
    let api = manager.current
    await owner(a)
    await stub.holdNext("/widget/context")
    let check = Task { await api.verifyAccount(.write) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let foreground = Task {
      await api.verifyAccount(.foreground)
      return api.session.canMaintainAccount
    }
    let deadline = ContinuousClock.now + .seconds(3)
    while api.authRecovery.waitingForAccount < 2, ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(api.authRecovery.waitingForAccount, 2)
    XCTAssertTrue(manager.session.ownership.pending)
    await stub.resumeHeld()
    await check.value
    let verified = await foreground.value
    let probes = await count("/user/current")
    let owners = await count("/widget/context")
    XCTAssertTrue(verified)
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(owners, 3, "前台核验应等待在途归属查询，不另查一次")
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

  func testNewAdministratorCanSetUpTrialRulesWhenOldMutationCausesRenewal() async throws {
    let manager = try await login()
    let old = manager.current
    let root = ContentViewModel(manager: old.fixtureManager)
    await root.prepareStartupIfNeeded()
    let subscriptions = SubscriptionsViewModel(apiService: old)
    let row = Subscribe(id: 12, name: "电影", type: "电影", state: "S", tmdbid: 101)
    subscriptions.movieSubscriptions = [row]
    await stub.respond("/subscribe/status/12", status: 401)
    await stub.respond(
      "/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#,
      headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", json: #"{"access_token":"admin","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":true}"#)
    let group = EpisodeTrialFilterProvisioning.group
    let existing = String(decoding: try JSONEncoder().encode([group]), as: UTF8.self)
    await stub.respond("/system/setting/UserFilterRuleGroups", json: #"{"value":\#(existing)}"#)
    do {
      _ = try await subscriptions.toggleSubscribeStatus(subscribe: row)
      XCTFail("权限变化后原写入必须结束")
    } catch is CancellationError {}
    XCTAssertFalse(old.isValid)
    XCTAssertTrue(manager.current.accessPolicy.isAdministrator)
    XCTAssertTrue(manager.session.canMaintainAccount)
    XCTAssertEqual(root.sessionInstanceID, manager.session.instanceID)
    await stub.waitForRequest(path: "/api/v1/system/setting/UserFilterRuleGroups")
    let calls = await stub.calls(under: "/subscribe/status")
    XCTAssertEqual(calls, ["PUT /api/v1/subscribe/status/12"])
    withExtendedLifetime(root) {}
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

  func testTransientProbesAfterBusinessChallengeDoNotWarnAboutLogin() async throws {
    for status in [-1, URLError.notConnectedToInternet.rawValue, 404, 500, 503, 429] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      let warnings = NotificationCounter()
      let observer = manager.notifications(.authenticationNeedsAttention).sink { _ in warnings.increment() }
      defer { observer.cancel() }
      await stub.respond("/dashboard/storage", status: 401)
      await stub.respond("/user/current", status: status)
      for attempt in 1...6 {
        do {
          _ = try await api.fetchStorage()
          XCTFail("认证未恢复")
        } catch let failure as AuthenticationRecoveryFailure {
          let cause = try XCTUnwrap(failure.underlying as? APIError)
          if status == 404 { XCTAssertTrue(cause.isNotFound) }
          else {
            XCTAssertGreaterThanOrEqual(attempt, 5)
            XCTAssertTrue(cause.isTemporary)
          }
        } catch let error as APIError {
          XCTAssertLessThan(attempt, 5)
          XCTAssertTrue(error.isTemporary, "\(error)")
        }
      }
      let probes = await count("/user/current")
      XCTAssertEqual(probes, 5, "探测 \(status) 应占用本轮预算")
      XCTAssertEqual(warnings.count(), 0, "探测 \(status) 不代表登录异常")
      XCTAssertTrue(api.session.canMaintainAccount)
      XCTAssertTrue(manager.current === api)
      XCTAssertNil(manager.loginDraft)
    }
  }

  private func waitForRecoveryCallers(_ count: Int, on api: APIService) async {
    let deadline = ContinuousClock.now + .seconds(2)
    while api.authRecovery.waitingCallers < count, ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(api.authRecovery.waitingCallers, count)
  }

  func testConcurrentChallengesShareOneProbeAndOneAmbiguousVerdict() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let warnings = NotificationCounter()
    let observer = manager.notifications(.authenticationNeedsAttention).sink { _ in warnings.increment() }
    defer { observer.cancel() }
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Basic"])
    await stub.holdNext("/user/current")
    let calls = (0..<4).map { _ in Task { try await api.fetchStorage() } }
    await stub.waitForRequest(path: "/api/v1/dashboard/storage", count: 4)
    await stub.waitForRequest(path: "/api/v1/user/current")
    await waitForRecoveryCallers(4, on: api)
    await stub.resumeHeld()
    for call in calls {
      do { _ = try await call.value; XCTFail() }
      catch APIError.authenticationChallenge(401, _) {}
    }
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(warnings.count(), 0)
    for expected in [0, 1, 1] {
      await api.verifyAccount(.tabChange)
      XCTAssertEqual(warnings.count(), expected)
    }
    let logins = await count("/login/access-token")
    XCTAssertEqual(logins, 1)
    XCTAssertTrue(manager.session.canMaintainAccount)
  }

  func testBusinessChallengeHonorsProbeRetryAfterAcrossEntries() async throws {
    let manager = try await login()
    let api = manager.current
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 429, headers: ["Retry-After": "60"])
    _ = try? await api.fetchStorage()
    await api.verifyAccount(.foreground)
    await api.verifyAccount(.tabChange)
    _ = try? await api.fetchStorage()
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
    XCTAssertTrue(manager.session.canMaintainAccount)
    XCTAssertNil(manager.loginDraft)
  }

  func testDetailSurvivesLoginBackoffOnTheSameNavigationEntry() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = [2]
    await stub.respond("/media/456", status: 401)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setLoginFailure(statusCode: 503)
    let media = MediaInfo(tmdb_id: 456, title: "电影", type: "电影")
    let preloader = api.mediaPreloader
    defer { preloader.tearDown() }
    let entry = try XCTUnwrap(preloader.acquireNavigation(for: media, owner: UUID(), mode: .baseDetailOnly))
    try await waitForState { entry.detailRetryNumber == 1 || entry.isDetailFailed }
    XCTAssertFalse(entry.isDetailFailed)
    await stub.setLoginFailure(statusCode: nil)
    await stub.respond("/media/456", json: #"{"tmdb_id":456,"title":"恢复后的详情","type":"电影"}"#)
    try await waitForState { entry.isDetailReady || entry.isDetailFailed }
    XCTAssertTrue(entry.isDetailReady)
    XCTAssertEqual(entry.fullDetail?.title, "恢复后的详情")
    XCTAssertTrue(manager.current === api)
    let reads = await count("/media/456")
    let logins = await count("/login/access-token")
    XCTAssertEqual(reads, 2, "退避中不能带已拒凭据再读")
    XCTAssertEqual(logins, 3, "初始登录、首次失败和一次定时恢复")
  }

  func testOpeningInFlightPreloadCanRestartPausedAuthenticationOnce() async throws {
    try await openDetailWithPausedAuthentication(sharedRead: false)
  }

  func testOpeningDetailCanResumePausedAuthenticationWhenBackgroundReadStartedFirst() async throws {
    try await openDetailWithPausedAuthentication(sharedRead: true)
  }

  private func openDetailWithPausedAuthentication(sharedRead: Bool) async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 503)
    for _ in 0..<5 { _ = try? await api.fetchStorage() }
    now.addTimeInterval(11)
    let preloader = api.mediaPreloader
    defer { preloader.tearDown() }
    await stub.respond("/media/123", status: 401)
    let candidate = try XCTUnwrap(preloader.preloadIfNeeded(
      for: MediaInfo(tmdb_id: 123, title: "候选", type: "电影")))
    try await waitForState { candidate.isDetailFailed || candidate.detailRetryNumber != nil }
    XCTAssertTrue(candidate.isDetailFailed, "后台不能根据保存的 503 继续空转")
    let paused = await count("/user/current")
    XCTAssertEqual(paused, 5)

    let media = MediaInfo(tmdb_id: 456, title: "电影", type: "电影")
    let entry: MediaPreloadTask
    let background: Task<MediaInfo?, Never>?
    if sharedRead {
      await stub.respond("/media/456", status: 401)
      await stub.holdNext("/media/456")
      background = Task {
        await SessionOperation.$isBackground.withValue(true) { try? await api.fetchMediaDetail(media: media) }
      }
      await stub.waitForRequest(path: "/api/v1/media/456")
      entry = try XCTUnwrap(preloader.acquireNavigation(for: media, owner: UUID(), mode: .baseDetailOnly))
      let query = SessionScope.DetailQuery(identity: try XCTUnwrap(media.identity), type: media.type)
      try await waitForState { preloader.hasForegroundRead(for: query) }
    } else {
      background = nil
      await stub.respond("/media/456", status: 503)
      entry = try XCTUnwrap(preloader.preloadIfNeeded(for: media))
      try await waitForState { entry.detailRetryNumber == 1 }
      await stub.respond("/media/456", status: 401)
      await stub.holdNext("/media/456")
      await stub.waitForRequest(path: "/api/v1/media/456", count: 2)
      XCTAssertTrue(preloader.acquireNavigation(for: media, owner: UUID()) === entry)
    }
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/media/456", json: #"{"tmdb_id":456,"title":"新详情","type":"电影"}"#)
    await stub.resumeHeld()
    _ = await background?.value
    try await waitForState { entry.isDetailReady || entry.isDetailFailed }
    XCTAssertTrue(entry.isDetailReady)
    let probes = await count("/user/current")
    let logins = await count("/login/access-token")
    XCTAssertEqual(probes, 6)
    XCTAssertEqual(logins, 2)
    let reads = await count("/media/456")
    XCTAssertEqual(reads, sharedRead ? 2 : 3)
  }

  private func waitForState(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(7)
    while !ready(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(ready(), "等待状态变化超时")
  }

  func testLateSSEForbiddenDuringRenewalCancelsInsteadOfFallingBack() async throws {
    let manager = try await login()
    let api = manager.current
    await stub.respond("/search/title/stream", status: 403, headers: ["Set-Cookie": "old=1; Path=/"])
    await stub.holdNext("/search/title/stream")
    let stream = api.searchTitleStream(keyword: "电影", sites: nil)
    await stub.waitForRequest(path: "/api/v1/search/title/stream")
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setHoldLoginResponses(true)
    let recovery = Task { await api.verifyAccount(.foreground) }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    XCTAssertTrue(api.session.ownership.credentialRejected == true)
    await stub.resumeHeld()
    do {
      for try await _ in stream { XCTFail("旧流不能交付事件") }
      XCTFail("旧流应被取消")
    } catch is CancellationError {} catch { XCTFail("不应触发降级搜索：\(error)") }
    XCTAssertTrue(api.sessionCookies.isEmpty)
    await stub.releaseLoginResponses()
    await recovery.value
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
  }

  func testMissingStoredPasswordPreservesScheduledUserProbe() async throws {
    let manager = try await login()
    let api = manager.current
    api.setStoredCredentialsForTesting(username: "test-user", password: nil)
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authenticationRetryDelaysForTesting = [0.3]
    await stub.respond("/user/current", status: 503)
    await api.verifyAccount(.foreground)
    XCTAssertTrue(api.isAuthenticationRetryScheduledForTesting)
    let completed = expectation(description: "缺少密码不影响已安排的主凭据探测")
    let observer = manager.sessions.filter { $0.currentUser?.user_name == "recovered" }.first()
      .sink { _ in completed.fulfill() }
    defer { observer.cancel() }
    for _ in 0..<5 {
      do { _ = try await manager.reloginStoredSession(); XCTFail() }
      catch APIError.credentialsUnavailable {}
      XCTAssertTrue(api.isAuthenticationRetryScheduledForTesting)
    }
    await stub.respond("/user/current", json:
      #"{"id":1,"name":"recovered","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    now.addTimeInterval(1)
    await fulfillment(of: [completed], timeout: 3)
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
    let logins = await count("/login/access-token")
    XCTAssertEqual(logins, 1)
  }

  func testRetryWakingBeforeDeadlineIsRescheduled() async throws {
    let manager = try await login()
    let api = manager.current
    let start = Date()
    var now = start
    api.authRecovery.nowForTesting = { now }
    api.authenticationRetryDelaysForTesting = [0.06]
    await stub.respond("/user/current", status: 503)
    await api.verifyAccount(.foreground)
    await stub.respond("/user/current", json:
      #"{"id":1,"name":"recovered","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    let completed = expectation(description: "到期后自动继续探测")
    let observer = manager.sessions.filter { $0.currentUser?.user_name == "recovered" }.first()
      .sink { _ in completed.fulfill() }
    defer { observer.cancel() }
    try await Task.sleep(for: .milliseconds(160))
    let early = await count("/user/current")
    XCTAssertEqual(early, 1)
    XCTAssertTrue(api.isAuthenticationRetryScheduledForTesting)
    now = start.addingTimeInterval(1)
    await fulfillment(of: [completed], timeout: 3)
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
  }

  func testPausedAuthenticationRequiresUserAfterCooldownAndIgnoresSettingsSuccess() async throws {
    let manager = try await login()
    let api = manager.current
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 503)
    for _ in 0..<5 { _ = try? await api.fetchStorage() }
    await stub.respond("/user/current", json:
      #"{"id":1,"name":"recovered","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await api.fetchSettings()
    now.addTimeInterval(9)
    await api.verifyAccount(.foreground)
    _ = try? await api.fetchStorage()
    now.addTimeInterval(2)
    var polled = false
    await DownloadTaskView.runAutoRefresh(
      initialLoad: {}, loadDownloads: {
        _ = try? await api.fetchStorage()
        polled = true
      }, sleep: { _ in }, isCancelled: { polled })
    let paused = await count("/user/current")
    XCTAssertEqual(paused, 5)
    XCTAssertEqual(api.currentUserName, "test-user")
    do { _ = try await api.fetchStorage(); XCTFail() }
    catch APIError.authenticationChallenge(401, _) {}
    let resumed = await count("/user/current")
    XCTAssertEqual(resumed, 6)
    XCTAssertEqual(api.currentUserName, "recovered")
    XCTAssertTrue(manager.current === api)
  }

  func testStartupDoesNotWaitForOldBaseSettingsWhenRenewalFails() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setLoginFailure(statusCode: 503)
    await stub.setHoldLoginResponses(true)
    await stub.holdNext("/system/global")
    let finished = expectation(description: "换票失败后不再等旧凭据的基础设置")
    let startup = Task {
      await api.refreshCurrentUserForStartup()
      finished.fulfill()
    }
    await stub.waitForRequest(path: "/api/v1/system/global", count: 2)
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    await stub.releaseLoginResponses()
    await fulfillment(of: [finished], timeout: 1)
    await stub.resumeHeld()
    await startup.value
    XCTAssertTrue(api.session.ownership.credentialRejected == true)
    XCTAssertNil(api.backendVersion.confirmed)
  }

  func testCancellingSettingsCallerPreservesSharedReadAndVerifiedVersion() async throws {
    let manager = try await login()
    let api = manager.current
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    await stub.respond("/system/global/user", json: "{}")
    await stub.holdNext("/system/global")
    let cancelled = expectation(description: "离开的调用方立即停止等待")
    let first = Task {
      do { _ = try await api.fetchSettings(); XCTFail() }
      catch is CancellationError { cancelled.fulfill() }
      catch { XCTFail("\(error)") }
    }
    await stub.waitForRequest(path: "/api/v1/system/global", count: 2)
    first.cancel()
    await fulfillment(of: [cancelled], timeout: 1)
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.5"))
    let second = Task { try await api.fetchSettings() }
    let deadline = ContinuousClock.now + .seconds(2)
    while api.baseSettingsWaiters == 0, ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(api.baseSettingsWaiters, 1)
    await stub.resumeHeld()
    await first.value
    let settings = try await second.value
    XCTAssertEqual(settings.BACKEND_VERSION, "v3.3.6")
    let requests = await count("/system/global")
    XCTAssertEqual(requests, 2, "初次登录以外只读一次")
  }

  func testConcurrentUserAndBackground401ShareLoginThroughVersionCommitAndCallerCanLeave() async throws {
    let manager = try await login()
    let api = manager.current
    let original = api.session.credentialID
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.holdNext("/user/current")
    let cancelled = expectation(description: "离开的等待者不必等探测返回")
    let first = Task {
      do { _ = try await api.fetchStorage(); XCTFail() }
      catch is CancellationError { cancelled.fulfill() }
      catch { XCTFail("\(error)") }
    }
    await stub.waitForRequest(path: "/api/v1/user/current")
    let background = Task {
      try await SessionOperation.$isBackground.withValue(true) { try await api.fetchStorage() }
    }
    await stub.waitForRequest(path: "/api/v1/dashboard/storage", count: 2)
    let tab = Task { await api.verifyAccount(.tabChange) }
    await waitForRecoveryCallers(3, on: api)
    first.cancel()
    await fulfillment(of: [cancelled], timeout: 1)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    await stub.setHoldLoginResponses(true)
    await stub.resumeHeld()
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    await stub.holdNext("/system/global")
    await stub.releaseLoginResponses()
    await stub.waitForRequest(path: "/api/v1/system/global", count: 2)
    XCTAssertEqual(api.session.credentialID, original)
    XCTAssertTrue(api.session.ownership.pending)
    await stub.respond("/dashboard/storage", json: #"{"total_storage":100,"used_storage":41}"#)
    let incoming = Task { try await api.fetchStorage() }
    await waitForRecoveryCallers(3, on: api)
    let prior = await count("/dashboard/storage")
    XCTAssertEqual(prior, 2)
    await stub.resumeHeld()
    await tab.value
    for request in [background, incoming] {
      let storage = try await request.value
      XCTAssertEqual(storage.used_storage, 41)
    }
    let reads = await count("/dashboard/storage")
    XCTAssertEqual(reads, 4)
    await first.value
    let probes = await count("/user/current")
    let versions = await count("/system/global")
    let logins = await count("/login/access-token")
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(logins, 2, "初次登录和一次换票")
    XCTAssertEqual(versions, 2)
    XCTAssertNotEqual(api.session.credentialID, original)
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.6"))
    XCTAssertTrue(manager.current === api && api.session.canMaintainAccount)
  }

  func testManualLoginWinsOverHeldAutomaticRejection() async throws {
    let manager = try await login()
    let api = manager.current
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 401, json: #"{"detail":"用户名或密码错误"}"#)
    await stub.holdNext("/login/access-token")
    let old = Task { try await api.fetchStorage() }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    await stub.respond("/login/access-token", json:
      #"{"access_token":"manual","token_type":"bearer","user_id":2,"user_name":"next","permissions":{"search":true}}"#)
    _ = try await manager.login(username: "next", password: "new", serverURL: server)
    await stub.resumeHeld()
    do { _ = try await old.value; XCTFail() } catch is CancellationError {}
    XCTAssertFalse(api.isValid)
    XCTAssertEqual(manager.session.token, "manual")
    XCTAssertEqual(launch().session.currentUser?.user_name, "next")
    XCTAssertNil(manager.loginDraft)
  }

  func testColdStartReturnsBeforeFiniteRetriesAndHonorsLoginRetryAfter() async throws {
    _ = try await login()
    let manager = launch()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = [0.04]
    await stub.respond("/user/current", status: 503)
    await api.refreshCurrentUserForStartup()
    let startup = await count("/user/current")
    XCTAssertEqual(startup, 1)
    XCTAssertTrue(manager.session.ownership.pending)
    await stub.waitForRequest(path: "/api/v1/user/current", count: 5)
    try await Task.sleep(for: .milliseconds(130))
    let stopped = await count("/user/current")
    XCTAssertEqual(stopped, 5)
    XCTAssertFalse(api.isAuthenticationRetryScheduledForTesting)

    api.authRecovery.nowForTesting = { Date().addingTimeInterval(11) }
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 429, headers: ["Retry-After": "120"])
    await api.verifyAccount(.tabChange)
    await api.verifyAccount(.foreground)
    _ = try? await api.deleteSubscription(id: 12)
    try await Task.sleep(for: .milliseconds(120))
    let logins = await count("/login/access-token")
    let writes = await count("/subscribe/12")
    XCTAssertEqual(logins, 2)
    XCTAssertEqual(writes, 0)
    XCTAssertEqual(manager.session.ownership.credentialRejected, true)
    XCTAssertNil(manager.loginDraft)
  }

  func testAuthenticatedSuccessOnlyRechecksPendingOwnerOnceWithoutRelogin() async throws {
    let manager = try await login()
    let api = manager.current
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authenticationRetryDelaysForTesting = [3600]
    await stub.respond("/widget/context", status: 503)
    _ = try await manager.reloginStoredSession()
    await owner(a)
    _ = try await api.fetchStorage()
    let throttled = await count("/widget/context")
    XCTAssertEqual(throttled, 2)
    now.addTimeInterval(3601)
    await stub.respond("/dashboard/storage", json: #"{"success":false,"message":"失败"}"#)
    _ = try? await api.fetchStorage()
    await stub.respond("/dashboard/storage", json: #"{"total_storage":100,"used_storage":20}"#)
    await stub.holdNext("/widget/context")
    let checked = expectation(description: "当前用户成功读取后补核归属")
    let observer = manager.sessions.filter(\.canMaintainAccount).first().sink { _ in checked.fulfill() }
    defer { observer.cancel() }
    let requests = (0..<4).map { _ in Task { try await api.fetchStorage() } }
    for request in requests {
      let storage = try await request.value
      XCTAssertEqual(storage.used_storage, 20)
    }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    XCTAssertTrue(manager.session.ownership.pending)
    await stub.resumeHeld()
    await fulfillment(of: [checked], timeout: 2)
    let probes = await count("/user/current")
    let lookups = await count("/widget/context")
    let logins = await count("/login/access-token")
    XCTAssertEqual(probes, 0)
    XCTAssertEqual(lookups, 3)
    XCTAssertEqual(logins, 2)
    XCTAssertEqual(api.session.account?.owner, .verified(a))
  }

  func testRejectedTokenOnlyRetriesLoginAfterCooldownAndNeverSendsOldTokenAgain() async throws {
    let manager = try await login()
    let api = manager.current
    let credential = api.session.credentialID
    api.authenticationRetryDelaysForTesting = []
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 503)
    for _ in 0..<6 { _ = try? await api.fetchStorage() }
    let attempts = await count("/login/access-token")
    XCTAssertEqual(attempts, 6, "初始登录及五次自动尝试")
    now.addTimeInterval(11)
    await stub.respond("/login/access-token", json:
      #"{"access_token":"rotated","token_type":"bearer","user_id":1,"user_name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try? await SessionOperation.$isBackground.withValue(true) { try await api.fetchStorage() }
    XCTAssertEqual(api.session.credentialID, credential)
    XCTAssertTrue(api.session.ownership.credentialRejected == true)
    await stub.respond("/dashboard/storage", json: #"{"total_storage":100,"used_storage":42}"#)
    let storage = try await api.fetchStorage()
    XCTAssertEqual(storage.used_storage, 42)
    let reads = await count("/dashboard/storage")
    let probes = await count("/user/current")
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(probes, 1)
    XCTAssertTrue(manager.current === api)
    XCTAssertEqual(api.token, "rotated")
    XCTAssertTrue(api.session.canMaintainAccount)
  }

  func testLate401WaitsForSameFailedLogin() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 503)
    await stub.holdNext("/dashboard/storage")
    let late = Task { try await api.fetchStorage() }
    await stub.waitForRequest(path: "/api/v1/dashboard/storage")
    await stub.setHoldLoginResponses(true)
    let first = Task { try await api.fetchStorage() }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    await stub.resumeHeld()
    await waitForRecoveryCallers(2, on: api)
    await stub.releaseLoginResponses()
    for call in [late, first] {
      do { _ = try await call.value; XCTFail() }
      catch APIError.httpStatus(503, _, _) {}
    }
    let probes = await count("/user/current")
    let logins = await count("/login/access-token")
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(logins, 2)
    XCTAssertTrue(manager.current === api && manager.session.ownership.pending)
  }

  func testThrottledCurrentUserProbeCannotReplaceResourceCookie() async throws {
    await configure()
    await stub.setResourceCookie("resource_cookie=original")
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    XCTAssertEqual(api.sessionCookies.map(\.value), ["original"])
    await stub.respond("/user/current", status: 429, headers: [
      "Retry-After": "60", "Set-Cookie": "resource_cookie=blocked; Path=/api/v1; HttpOnly",
    ])
    await api.verifyAccount(.foreground)
    await api.verifyAccount(.foreground)
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
    _ = try await api.fetchStorage()
    let cookie = await stub.header(named: "Cookie", forPath: "/api/v1/dashboard/storage")
    XCTAssertEqual(cookie, "resource_cookie=original")
  }

  func testSilentFailureKeepsVerifiedSessionAndPublishedShelf() async throws {
    let manager = try await login()
    let service = manager.current
    let store = try shelfStore()
    let publisher = shelf(manager, store: store)
    publisher.start(refreshImmediately: false)
    await publisher.refreshNow()
    let configuration = try XCTUnwrap(try store.loadState()?.refreshConfiguration)
    let revision = try XCTUnwrap(manager.store.marker(for: manager.recordID)).revision
    keychain.canWrite = false

    for status in [-1, 503, 401, 429] {
      await stub.respond("/user/current", status: status, headers: status == 429 ? ["Retry-After": "60"] : [:])
      await service.verifyAccount(.foreground)
      XCTAssertTrue(manager.current === service)
      XCTAssertTrue(manager.session.canMaintainAccount, "上次已核实，探测失败 \(status) 不改变归属")
      XCTAssertEqual(manager.session.account?.owner, .verified(a))
      XCTAssertEqual(manager.store.marker(for: manager.recordID)?.revision, revision)
      XCTAssertNil(manager.pendingPlaintextConsent)
      XCTAssertEqual(try store.loadState()?.refreshConfiguration, configuration)
    }

    await service.verifyAccount(.foreground)
    let deleted = try await service.deleteSubscription(id: 12)
    XCTAssertTrue(deleted)
    let probes = await count("/user/current")
    let writes = await count("/subscribe/12")
    XCTAssertEqual(probes, 4, "遵守 Retry-After，已核实的写入不触发补查")
    XCTAssertEqual(writes, 1)
  }

  func testRecheckingSameCredentialPreservesConfirmationOnlyWithoutContraryEvidence() async throws {
    let manager = try await login()
    let first = manager.current
    await stub.respond("/user/current", status: 503)
    await stub.respond("/widget/context", status: -1)
    await first.refreshCurrentUserForStartup()
    XCTAssertTrue(manager.session.canMaintainAccount)
    XCTAssertEqual(manager.session.account?.owner, .verified(a))

    await owner(b)
    await first.refreshCurrentUserForStartup()
    XCTAssertFalse(first.isValid, "主凭据未核实时发现 owner 冲突也须立即隔离")
    XCTAssertNil(manager.session.account)
    XCTAssertTrue(manager.session.ownership.pending)
  }

  func testIsolatedOwnerResumesPrimaryProbeWithoutTrafficAndKeepsRetryAfter() async throws {
    for status in [503, 429] {
      _ = try await login()
      let manager = launch()
      let old = manager.current
      await owner(b)
      await stub.respond("/user/current", status: status, headers: status == 429 ? ["Retry-After": "60"] : [:])
      await old.refreshCurrentUserForStartup()
      let isolated = manager.current
      XCTAssertFalse(old.isValid)
      XCTAssertNil(isolated.session.account)
      XCTAssertTrue(isolated.session.ownership.pending)
      await stub.respond("/user/current", json:
        #"{"id":1,"name":"verified","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
      if status == 429 {
        await isolated.verifyAccount(.foreground)
        let limited = await count("/user/current")
        XCTAssertEqual(limited, 1)
        XCTAssertTrue(isolated.session.ownership.pending)
        isolated.authRecovery.nowForTesting = { Date().addingTimeInterval(61) }
        await isolated.verifyAccount(.tabChange)
      } else {
        let confirmed = expectation(description: "无业务流量时继续核对新分区")
        let observer = manager.sessions.filter(\.canMaintainAccount).first().sink { _ in confirmed.fulfill() }
        defer { observer.cancel() }
        await fulfillment(of: [confirmed], timeout: 5)
      }
      let probes = await count("/user/current")
      let logins = await count("/login/access-token")
      XCTAssertEqual(probes, 2)
      XCTAssertEqual(logins, 1)
      XCTAssertTrue(manager.session.canMaintainAccount)
      XCTAssertEqual(manager.session.account?.owner, .verified(b))
      XCTAssertEqual(manager.current.currentUserName, "verified")
    }
  }

  func testSilentProbeStillAppliesPermissionRevocationAfterTransientFailure() async throws {
    let manager = try await login()
    let first = manager.current
    XCTAssertTrue(first.accessPolicy.canSubscribe)
    first.authenticationRetryDelaysForTesting = [0.15]
    let revoked = expectation(description: "自动重试发现权限撤销")
    let observation = manager.sessions.filter { $0.instanceID != first.session.instanceID }
      .first().sink { _ in revoked.fulfill() }
    defer { observation.cancel() }
    await stub.respond("/user/current", status: -1)
    await first.verifyAccount(.foreground)
    XCTAssertTrue(manager.session.canMaintainAccount)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"search":true}}"#)
    await fulfillment(of: [revoked], timeout: 3)
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
    XCTAssertFalse(first.isValid)
    XCTAssertFalse(manager.current.accessPolicy.canSubscribe)
    XCTAssertEqual(manager.session.account?.owner, .verified(a))
  }

  func testQueuedForegroundRefreshCannotFollowLogout() async throws {
    let manager = try await login()
    let model = ContentViewModel(manager: manager, warningDefaults: defaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model.prepareStartupIfNeeded()
    XCTAssertTrue(model.isLoggedIn)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.0.3"}}"#)
    let before = await count("/system/global")
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    manager.logout()
    try await Task.sleep(for: .milliseconds(100))
    let after = await count("/system/global")
    XCTAssertEqual(after, before)
    XCTAssertNil(manager.current.settings)
    XCTAssertNil(model.backendVersionWarning)
  }

  func testQueuedPaginatorNoticeCannotFollowLogout() async throws {
    let manager = try await login()
    let notifications = NotificationManager(manager: manager)
    NotificationCenter.default.post(name: .paginatorDidReachErrorLimit, object: manager.current)
    manager.logout()
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    XCTAssertFalse(notifications.isShowing)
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

  func testConfirmedVersionAndDeniedOwnerStillIsolateMalformedSuccess() async throws {
    for code in [401, 403, 404] {
      let manager = try await login()
      await stub.respond("/widget/context", status: code)
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.0"}"#)
      let service = manager.current
      _ = try await manager.reloginStoredSession()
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

  private func seedLegacy(
    downloadOnly: Bool = false, ownership: AccountOwnership? = nil
  ) throws -> EpisodeTrialCredential {
    let user = Token(
      access_token: "", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true], user_id: 1, user_name: "original", avatar: nil)
    let record = StoredSessionRecord(
      formatVersion: nil, revision: 1, baseURL: server, token: "original", currentUser: user,
      username: "original", password: "secret", imageNamespace: "legacy-namespace", ownership: ownership)
    // 同一用例会多次模拟从旧客户端升级，每轮从尚未接管的旧存储开始。
    defaults.removeObject(forKey: SessionStore.indexKey)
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

  func testDismissDuringOwnerCheckDoesNotDeleteOtherCreation() async throws {
    let manager = try await pending()
    let api = manager.current
    let sheet = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "已有订阅", type: "电视剧", season: 1, tmdbid: 123490),
      isNewSubscription: true, apiService: api)
    await stub.respond("/subscribe", json: "[]")
    await stub.respond("/subscribe/media/123490", json: "{}")
    await owner(a)
    await stub.holdNext("/widget/context")
    let open = Task { await sheet.loadData() }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let before = await stub.calls(under: "/subscribe")
    XCTAssertTrue(before.isEmpty, "补核应在查重之前完成")
    await sheet.cancel()
    await stub.respond("/subscribe", json: #"{"success":true,"message":"订阅已存在","data":{"id":830}}"#)
    await stub.respond("/subscribe/830", json: #"{"id":830,"name":"已有订阅","type":"电视剧","tmdbid":123490,"season":1,"state":"R","username":"test-user"}"#)
    await stub.resumeHeld()
    _ = await open.value
    XCTAssertTrue(api === manager.current)
    XCTAssertTrue(api.session.canMaintainAccount)
    let all = await stub.calls(under: "/subscribe")
    XCTAssertEqual(all, before, "面板已关闭，不得创建或回滚另一设备的订阅")
  }

  func testCreationDuringVerificationOpensExistingSubscriptionWithoutPostingOrRollback() async throws {
    let manager = try await pending()
    let sheet = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "同一部电影", type: "电影", tmdbid: 123490),
      isNewSubscription: true, apiService: manager.current)
    await stub.respond("/subscribe", json: "[]")
    await stub.respond("/subscribe/media/123490", json: "{}")
    await owner(a)
    await stub.holdNext("/widget/context")
    let open = Task { await sheet.loadData() }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let existing = #"{"id":830,"name":"同一部电影","type":"电影","tmdbid":123490,"state":"R"}"#
    await stub.respond("/subscribe", json: "[\(existing)]")
    await stub.respond("/subscribe/media/123490", json: existing)
    await stub.respond("/subscribe/830", json: existing)
    await stub.respond("/site/rss", json: "[]")
    await stub.respond("/download/clients", json: "[]")
    await stub.respond("/download/paths", json: "[]")
    await stub.resumeHeld()
    let ready = await open.value
    XCTAssertTrue(ready)
    XCTAssertFalse(sheet.isNewSubscription)
    XCTAssertEqual(sheet.subscribe.id, 830)
    await sheet.cancel()
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe", "GET /api/v1/subscribe/media/123490", "GET /api/v1/subscribe/830"])
  }

  func testValidatedOperationDoesNotWaitAgainBetweenTargetCheckAndWrite() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/widget/context", status: -1)
    do {
      try await api.withVerifiedMutation {
        _ = try await manager.reloginStoredSession()
        XCTAssertTrue(manager.current === api)
        XCTAssertTrue(api.session.ownership.pending)
        await owner(a)
        _ = try await api.deleteSubscription(id: 12)
      }
      XCTFail("目标校验后的再次待核对必须结束原操作")
    } catch is OwnershipUnconfirmed {}
    let probes = await count("/widget/context")
    let writes = await count("/subscribe/12")
    XCTAssertEqual(probes, 2)
    XCTAssertEqual(writes, 0)
    let next = try await api.deleteSubscription(id: 12)
    XCTAssertTrue(next, "下一次用户操作可以重新核对")
  }

  func testSubscriptionFeedbackFromRetiredClientCannotCoverNewAccount() async throws {
    let manager = try await pending()
    let notifications = NotificationManager(manager: manager)
    let oldSender = notifications.sender(for: manager.current)
    oldSender.show(message: "旧账号提示")
    XCTAssertEqual(notifications.message, "旧账号提示")
    let list = SubscriptionsViewModel(apiService: manager.current)
    let item = Subscribe(id: 12, name: "原电影", type: "电影", state: "S", tmdbid: 1)
    list.movieSubscriptions = [item]
    await owner(b)
    do {
      _ = try await list.toggleSubscribeStatus(subscribe: item)
      XCTFail("换人后旧操作必须取消")
    } catch is CancellationError {}
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    XCTAssertFalse(notifications.isShowing)
    notifications.sender(for: manager.current).show(message: "当前账号提示")
    oldSender.show(message: "旧订阅操作失败", type: .error)
    XCTAssertEqual(notifications.message, "当前账号提示")
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertTrue(calls.allSatisfy { $0 == "GET /api/v1/subscribe" }, "只允许列表刷新，不能发起状态变更：\(calls)")
  }

  func testSeasonDeletionChecksMembersAfterOwnerVerification() async throws {
    let manager = try await pending()
    let api = manager.current
    let row = Subscribe(id: 12, name: "剧集", type: "电视剧", season: 1, tmdbid: 101)
    let model = SubscribeSeasonViewModel(mediaInfo: MediaInfo(tmdb_id: 101, title: "剧集", type: "电视剧"), apiService: api)
    let original = try XCTUnwrap(SeasonSubscriptionSummary(subscribe: row))
    model.seasonSubscriptions = [1: original]
    await stub.respond("/subscribe", json: #"[{"id":12,"name":"剧集","type":"电视剧","season":1,"tmdbid":101}]"#)
    await owner(a)
    await stub.holdNext("/widget/context")
    let deletion = Task { await model.unsubscribeSeason(original) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let before = await stub.calls(under: "/subscribe")
    XCTAssertTrue(before.isEmpty)
    await stub.respond("/subscribe", json: #"[{"id":13,"name":"剧集","type":"电视剧","season":1,"tmdbid":101}]"#)
    await stub.resumeHeld()
    await deletion.value
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe"])
    XCTAssertEqual(model.seasonSubscriptions[1]?.id, 13)
    XCTAssertNotNil(model.errorMessage)
  }

  func testDownloadActionDoesNotFollowClientSelectionAcrossVerification() async throws {
    let manager = try await pending()
    let downloads = DownloadTaskViewModel(apiService: manager.current)
    await stub.respond("/download/clients", json: #"[{"name":"A","type":"qbittorrent"},{"name":"B","type":"qbittorrent"}]"#)
    await stub.respond("/download", json: #"[{"hash":"same","title":"任务","name":"任务","state":"downloading","progress":10}]"#)
    await downloads.initialLoad()
    XCTAssertEqual(downloads.loadedClient, "A")
    XCTAssertEqual(downloads.downloads.first?.hash, "same")
    await owner(a)
    await stub.holdNext("/widget/context")
    let pause = Task { await downloads.stopDownload(clientName: "A", hash: "same") }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    downloads.selectedClient = "B"
    await downloads.loadDownloads()
    await stub.resumeHeld()
    let stopped = await pause.value
    XCTAssertFalse(stopped)
    XCTAssertEqual(downloads.loadedClient, "B")
    XCTAssertEqual(downloads.downloads.first?.hash, "same")
    let calls = await stub.calls(under: "/download/stop")
    XCTAssertTrue(calls.isEmpty, "暂停是有副作用的 GET")
  }

  func testFailedForegroundVersionCheckCannotEnableForkUntilFixedVersionIsConfirmed() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.0"}"#)
    await stub.respond("/widget/context", status: 404)
    await stub.respond("/subscribe/fork", json: #"{"success":true,"data":{"id":901}}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let handler = SubscriptionHandler(apiService: api)
    let share = try JSONDecoder().decode(SubscribeShare.self, from: Data(
      #"{"id":88,"subscribe_id":88,"share_title":"分享","share_user":"tester","name":"分享","type":"电影","tmdbid":88}"#.utf8))
    handler.forkSheetRequest = share
    XCTAssertTrue(api.accessPolicy.canViewShares)
    XCTAssertFalse(handler.forkCapability.isAvailable)
    await stub.respond("/system/global", status: 503)
    _ = try? await api.fetchSettings()
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertEqual(api.backendVersion, BackendVersion("v3.0.0").afterRefreshFailure)
    XCTAssertFalse(handler.forkCapability.isAvailable)
    let blocked = await handler.fork(share: share)
    XCTAssertNil(blocked)
    XCTAssertTrue(handler.forkErrorMessage?.contains("上次确认") == true)
    do {
      _ = try await api.forkSubscription(share: share)
      XCTFail("请求层也应阻止复用")
    } catch is BackendChanged {}
    let blockedWrites = await stub.calls(under: "/subscribe/fork")
    XCTAssertTrue(blockedWrites.isEmpty)

    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.5"}"#)
    _ = try await api.fetchSettings()
    XCTAssertTrue(handler.forkCapability.isAvailable)
    XCTAssertNil(handler.forkErrorMessage)
    let automaticWrites = await stub.calls(under: "/subscribe/fork")
    XCTAssertTrue(automaticWrites.isEmpty)
    let retried = await handler.fork(share: share)
    XCTAssertEqual(retried, 901)
    let writes = await stub.calls(under: "/subscribe/fork")
    XCTAssertEqual(writes, ["POST /api/v1/subscribe/fork"])
  }

  func testDismissedForkCannotStartAfterOwnerVerification() async throws {
    let manager = try await pending()
    let handler = SubscriptionHandler(apiService: manager.current)
    let share = try JSONDecoder().decode(SubscribeShare.self, from: Data(
      #"{"id":88,"subscribe_id":88,"share_title":"分享","share_user":"tester","name":"分享","type":"电影","tmdbid":88}"#.utf8))
    handler.forkSheetRequest = share
    XCTAssertNil(handler.forkCapability.unavailableReason)
    await owner(a)
    await stub.holdNext("/widget/context")
    let fork = Task { await handler.fork(share: share) }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    handler.forkSheetRequest = nil
    await stub.resumeHeld()
    let result = await fork.value
    XCTAssertNil(result)
    XCTAssertNil(handler.forkErrorMessage)
    let calls = await stub.calls(under: "/subscribe/fork")
    XCTAssertTrue(calls.isEmpty)
  }

  func testHistoryFingerprintFromBeforeRenewalCannotAuthorizeDeleteOrReorganize() async throws {
    enum Action { case delete, aiRedo, manual }
    for operation in [Action.delete, .aiRedo, .manual] {
      let manager = try await login()
      let api = manager.current
      let credential = api.session.credentialID
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5","AI_AGENT_ENABLE":true}"#)
      _ = try await api.fetchSettings()
      let model = TransferHistoryViewModel(apiService: api)
      let snapshot = model.captureMutationSession()
      let row = #"{"id":10,"title":"原记录","type":"电影","status":true}"#
      let item = try JSONDecoder().decode(TransferHistory.self, from: Data(row.utf8))
      model.items = [item]
      let manual = ReorganizeViewModel(logIds: [item.id], fileItem: nil, validateBeforeSubmit: {
        try await model.validateBeforeReorganize(items: [item], sourceSession: snapshot)
      }, sourceSession: snapshot, apiService: api)
      await stub.respond("/history/transfer", json: #"{"list":[\#(row)],"total":1}"#)
      await stub.holdNext("/history/transfer")
      let action = Task {
        switch operation {
        case .aiRedo:
          await model.triggerAiRedo(for: item, sourceSession: snapshot)
        case .delete:
          await model.deleteHistory(item: item, deleteSource: true, deleteDest: true, sourceSession: snapshot)
        case .manual:
          let submitted = await manual.submit(background: false)
          XCTAssertFalse(submitted)
        }
      }
      await stub.waitForRequest(path: "/api/v1/history/transfer")
      _ = try await manager.reloginStoredSession()
      XCTAssertTrue(manager.current === api && api.session.canMaintainAccount)
      XCTAssertNotEqual(api.session.credentialID, credential)
      await stub.respond("/history/transfer", json: #"{"list":[],"total":0}"#)
      await stub.resumeHeld()
      await action.value
      let deadline = ContinuousClock.now + .seconds(3)
      while model.isMutatingHistory && ContinuousClock.now < deadline { await Task.yield() }
      XCTAssertFalse(model.isMutatingHistory)
      let calls = await stub.calls(under: "/history/transfer")
      XCTAssertEqual(calls, ["GET /api/v1/history/transfer"])
      let transfers = await stub.calls(under: "/transfer/manual")
      XCTAssertTrue(transfers.isEmpty)
      XCTAssertTrue((model.mutationRetryMessage ?? model.errorMessage ?? manual.errorMessage ?? "").contains("凭据"))
    }
  }

  func testBatchDeleteKeepsSentReceiptAndStopsRemainingItemsAfterVerifiedRenewal() async throws {
    let manager = try await login()
    let model = TransferHistoryViewModel(apiService: manager.current)
    let rows = #"[{"id":10,"title":"A","type":"电影","status":true},{"id":11,"title":"B","type":"电影","status":true}]"#
    await stub.respond("/system/setting/public/Storages", json: #"{"value":[]}"#)
    await stub.respond("/history/transfer", json: #"{"list":\#(rows),"total":2}"#)
    await model.refresh()
    model.selectAll()
    XCTAssertEqual(model.selectedIds, [10, 11])
    await stub.respond("/history/transfer", json: #"{"success":true,"list":\#(rows),"total":2}"#)
    await stub.holdNext("/history/transfer", method: "DELETE")
    model.deleteSelected(items: model.selectedItemsSnapshot(), deleteSource: true, deleteDest: true,
      sourceSession: model.captureMutationSession())
    await stub.waitForRequest(path: "/api/v1/history/transfer", count: 3)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.session.canMaintainAccount)
    await stub.resumeHeld()
    let deadline = ContinuousClock.now + .seconds(3)
    while model.isDeleting && ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertFalse(model.isDeleting)
    let calls = await stub.calls(under: "/history/transfer")
    XCTAssertEqual(calls, ["GET /api/v1/history/transfer", "GET /api/v1/history/transfer", "DELETE /api/v1/history/transfer"])
    XCTAssertEqual(model.items.map(\.id), [11])
    XCTAssertEqual(model.selectedIds, [11])
    XCTAssertTrue(model.errorMessage?.contains("已停止删除剩余记录") == true)
  }

  func testForkEditorRechecksDetailsLoadedBeforeRenewal() async throws {
    try await checkForkEditor(replaced: true)
    try await checkForkEditor(replaced: false)
  }

  private func checkForkEditor(replaced: Bool) async throws {
    let manager = try await login()
    let api = manager.current
    let handler = SubscriptionHandler(apiService: api)
    let share = try JSONDecoder().decode(SubscribeShare.self, from: Data(
      #"{"id":88,"subscribe_id":88,"share_title":"分享","share_user":"tester","name":"分享","type":"电影","tmdbid":88}"#.utf8))
    await stub.respond("/subscribe/fork", json: #"{"success":true,"data":{"id":901}}"#)
    let created = await handler.fork(share: share)
    let id = try XCTUnwrap(created)
    await stub.respond("/subscribe/901", json: #"{"id":901,"name":"原记录","type":"电影","tmdbid":88}"#)
    await stub.holdNext("/subscribe/901")
    let open = Task { await handler.fetchSubscriptionAndShowEditor(subId: id) }
    await stub.waitForRequest(path: "/api/v1/subscribe/901")
    _ = try await manager.reloginStoredSession()
    if replaced {
      await stub.respond("/subscribe/901", json: #"{"id":901,"name":"新记录","type":"电影","tmdbid":99}"#)
    }
    await stub.respond("/subscribe", json: #"{"success":true}"#)
    await stub.respond("/subscribe/search/901", json: #"{"success":true}"#)
    await stub.resumeHeld()
    await open.value
    let request = try XCTUnwrap(handler.editorRequest)
    let editor = SubscribeSheetViewModel(request: request, apiService: api)
    XCTAssertEqual(editor.subscribe.tmdbid, 88)
    let saved = await editor.save()
    XCTAssertEqual(saved, !replaced)
    if replaced {
      XCTAssertTrue(editor.errorMessage?.contains("订阅已变化") == true)
    } else {
      XCTAssertNil(editor.errorMessage)
    }
    let calls = await stub.calls(under: "/subscribe")
    let opening = ["POST /api/v1/subscribe/fork", "GET /api/v1/subscribe/901", "GET /api/v1/subscribe/901"]
    XCTAssertEqual(calls, replaced ? opening : opening + ["PUT /api/v1/subscribe", "POST /api/v1/subscribe/search/901"])
  }

  func testHistoryDeletionChecksFingerprintAfterOwnerVerification() async throws {
    let manager = try await pending()
    let model = TransferHistoryViewModel(apiService: manager.current)
    let original = try JSONDecoder().decode(
      TransferHistory.self, from: Data(#"{"id":10,"title":"原记录","type":"电影","status":true}"#.utf8))
    model.items = [original]
    let snapshot = model.captureMutationSession()
    await owner(a)
    await stub.respond("/history/transfer", json: #"{"list":[{"id":10,"title":"原记录","type":"电影","status":true}],"total":1}"#)
    await stub.holdNext("/widget/context")
    let deletion = Task {
      await model.deleteHistory(item: original, deleteSource: true, deleteDest: true, sourceSession: snapshot)
    }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    let before = await stub.calls(under: "/history/transfer")
    XCTAssertTrue(before.isEmpty)
    await stub.respond("/history/transfer", json: #"{"list":[{"id":10,"title":"新记录","type":"电影","status":false}],"total":1}"#)
    await stub.resumeHeld()
    await deletion.value
    let calls = await stub.calls(under: "/history/transfer")
    XCTAssertFalse(calls.isEmpty)
    XCTAssertTrue(calls.allSatisfy { $0 == "GET /api/v1/history/transfer" })
    XCTAssertNotNil(model.mutationRetryMessage)
  }

  func testFirstVerificationShouldNotDeleteRecognizedTrialAsOrdinary() async throws {
    await configure()
    let credential = try seedLegacy()
    await stub.respond("/widget/context", status: -1)
    let manager = launch()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await api.refreshCurrentUserForStartup()
    XCTAssertNil(api.session.account)
    let list = SubscriptionsViewModel(apiService: api)
    await stub.respond("/subscribe", json: #"[{"id":12,"type":"电视剧","name":"试看的电视剧","season":1,"tmdbid":101,"state":"S","filter":"\#(credential.marker)"}]"#)
    await list.loadData()
    let item = try XCTUnwrap(list.tvSubscriptions.first)
    XCTAssertNil(list.episodeTrials.trialState(of: item))
    let editor = SubscribeSheetViewModel(subscribe: item, isNewSubscription: false, apiService: api)
    await owner(a)
    await api.verifyAccount()
    XCTAssertTrue(api === manager.current)
    XCTAssertEqual(api.session.account?.owner, .verified(a))
    XCTAssertNotNil(list.episodeTrials.trialState(of: item))
    await stub.respond("/subscribe", json: "[]")
    let deleted = try await list.deleteSubscribe(subscribe: item)
    XCTAssertFalse(deleted)
    let saved = await editor.save()
    XCTAssertFalse(saved)
    XCTAssertTrue(editor.isHeldByEpisodeTrial)
    let reset = try await list.resetSubscribe(subscribe: item)
    let toggled = try await list.toggleSubscribeStatus(subscribe: item)
    let searched = try await list.searchSubscribe(subscribe: item)
    XCTAssertFalse(reset.success || toggled.success || searched)
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe"], "普通操作不得绕开本机试看的停批次流程")
  }

  func testPriorUnconfirmedCreationCannotEraseNewConfirmedTrial() async throws {
    await configure()
    let confirmed = try seedLegacy()
    let manager = launch()
    await stub.respond("/widget/context", status: 403)
    await manager.current.refreshCurrentUserForStartup()
    let fallback = try XCTUnwrap(manager.session.account)
    XCTAssertEqual(fallback.owner, .unsupported)
    XCTAssertEqual(manager.session.ownership.migrationSource, fallback.trialKey)
    XCTAssertEqual(manager.current.sessionScope.episodeTrial.credentials, [confirmed])
    let account = AccountIdentity(profileKey: fallback.profileKey, owner: .verified(a))
    let old = EpisodeTrialCredential(marker: "old-unconfirmed", target: confirmed.target, owner: confirmed.owner)
    defaults.set(try JSONEncoder().encode([old]), forKey: account.trialKey + ".credentials")
    await owner(a)
    let restored = launch()
    await restored.current.refreshCurrentUserForStartup()
    XCTAssertEqual(restored.session.account, account)
    XCTAssertNil(defaults.data(forKey: fallback.trialKey + ".credentials"))
    let loaded = restored.current.sessionScope.episodeTrial.credentials
    XCTAssertEqual(loaded.first?.subscriptionID, confirmed.subscriptionID)
    XCTAssertEqual(loaded.first?.batchID, confirmed.batchID)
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
      // 旧标记可能占用同一集的下载，也可能占住同一季中另一集的订阅。
      let oldTarget = downloadOnly ? credential.target : EpisodeTrialTarget(
        identity: MediaIdentity(source: "themoviedb", mediaId: "101"), season: 1, episodeGroup: nil,
        seasonKey: "101-1", episodeKey: "101-1-4", episodeNumber: 4, title: nil)
      let marker = EpisodeTrialCredential(marker: "unconfirmed", target: oldTarget, owner: credential.owner)
      defaults.set(try JSONEncoder().encode([marker]), forKey: account.trialKey + ".credentials")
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
      try removeCurrentAccount(manager)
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

  func testNewerTargetProgressWinsAndRemovingOneAccountCannotAffectOther() async throws {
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
    try removeCurrentAccount(manager)
    XCTAssertNil(defaults.data(forKey: target.trialKey + ".credentials"))
    XCTAssertTrue(defaults.bool(forKey: other.trialKey + ".filterGroupSeen"))
  }

  func testRenewalAtMediaDecodeBoundaryDropsResultAndKeepsSessionDownloaderUntilAccountSwitch() async throws {
    let manager = try await login()
    let client = manager.current
    let poster = try XCTUnwrap(URL(string: server + "/api/v1/system/img/poster"))
    let key = client.imageSource(for: poster).cacheKey
    let namespace = client.session.imageNamespace
    let downloader = try XCTUnwrap(client.imageDownloader(for: poster))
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
    XCTAssertEqual(client.session.imageNamespace, namespace)
    XCTAssertTrue(client.imageDownloader(for: poster) === downloader)
    XCTAssertEqual(client.imageSource(for: poster).cacheKey, key)
    await owner(a)
    await client.verifyAccount()
    XCTAssertEqual(client.session.imageNamespace, namespace)
    XCTAssertTrue(client.imageDownloader(for: poster) === downloader)
    XCTAssertEqual(client.imageSource(for: poster).cacheKey, key)
    await owner(b)
    await client.refreshCurrentUserForStartup()
    XCTAssertNotEqual(manager.current.session.imageNamespace, namespace)
    XCTAssertTrue(manager.current.imageDownloader(for: poster) !== downloader)
    XCTAssertEqual(manager.current.imageSource(for: poster).cacheKey, key)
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
    let latest = "home.latestMedia.selectedServer.v2_" + profile
    let resume = "home.continueWatching.selectedServer.v1_" + profile
    let sites = "defaultSearchSites_" + profile
    defaults.set("原新增", forKey: latest)
    defaults.set("原续看", forKey: resume)
    defaults.set([12], forKey: sites)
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
    XCTAssertEqual(defaults.string(forKey: latest), "原新增")
    XCTAssertEqual(defaults.string(forKey: resume), "原续看")
    XCTAssertEqual(defaults.array(forKey: sites) as? [Int], [12])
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
    do {
      _ = try await action.value
      XCTFail("旧核对不能放行这次删除")
    } catch let error as OwnershipUnconfirmed {
      XCTAssertEqual(APIError.failureText(error, fallback: ""), "登录凭据已刷新，这次操作没有执行，请重新操作")
    }
    XCTAssertTrue(manager.current === client)
    XCTAssertTrue(client.session.ownership.pending)
    let restored = launch()
    XCTAssertEqual(restored.current.token, "third")
    XCTAssertTrue(restored.session.ownership.pending)
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 0)
  }

  func testRejectedCredentialLosesReadScopeWithoutFlashingListsOnSuccessfulRecovery() async throws {
    for fail in [false, true] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      await stub.respond("/download/clients", json: #"[{"name":"A","type":"qbittorrent"}]"#)
      await stub.respond("/download", json: #"[{"hash":"other","username":"another","name":"任务","state":"downloading","progress":10}]"#)
      await stub.respond("/rule/custom", json: #"{"rules":[{"id":"keep","name":"高清"}]}"#)
      let downloads = DownloadTaskViewModel(apiService: api)
      await downloads.initialLoad()
      let settings = SystemViewModel(apiService: api)
      await settings.loadCustomFilterRules()
      XCTAssertEqual(downloads.downloads.first?.hash, "other")
      XCTAssertEqual(settings.customFilterRules.map(\.id), ["keep"])
      await stub.respond("/dashboard/storage", status: 401)
      await stub.respond(
        "/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#,
        headers: ["WWW-Authenticate": "Bearer"])
      if fail { await stub.respond("/login/access-token", status: 503) }
      await stub.setHoldLoginResponses(true)
      let action = Task { try await api.fetchStorage() }
      await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
      XCTAssertEqual(api.session.ownership.credentialRejected, true)
      XCTAssertNil(api.backendVersion.confirmed)
      XCTAssertNil(api.backendVersion.lastConfirmedForCredential)
      XCTAssertEqual(api.accessPolicy.downloads, .own)
      XCTAssertEqual(api.accessPolicy.ruleAccess, .pendingVersion)
      XCTAssertEqual(api.accessPolicy.searchSiteSource, .unverifiedSite)
      XCTAssertEqual(downloads.downloads.first?.hash, "other")
      XCTAssertEqual(settings.customFilterRules.map(\.id), ["keep"])
      await stub.releaseLoginResponses()
      _ = await action.result
      XCTAssertTrue(manager.current === api)
      if fail {
        XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.5").pending)
        XCTAssertFalse(api.session.canMaintainAccount)
        XCTAssertTrue(downloads.downloads.isEmpty)
        XCTAssertTrue(settings.customFilterRules.isEmpty)
      } else {
        XCTAssertEqual(api.backendVersion, BackendVersion("v3.3.5"))
        XCTAssertTrue(api.session.canMaintainAccount)
        XCTAssertEqual(downloads.downloads.first?.hash, "other")
        XCTAssertEqual(settings.customFilterRules.map(\.id), ["keep"])
      }
      let reads = await count("/download")
      XCTAssertEqual(reads, 1)
    }
  }

  func testSentMutationDeliversItsReceiptDuringCredentialRejectionWithoutRestoringCookies() async throws {
    let manager = try await login()
    let client = manager.current
    await stub.respond("/subscribe/12", json: #"{"success":true}"#, headers: ["Set-Cookie": "session=old; Path=/"])
    await stub.holdNext("/subscribe/12")
    let action = Task { try await client.deleteSubscription(id: 12) }
    await stub.waitForRequest(path: "/api/v1/subscribe/12")
    await stub.respond(
      "/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#,
      headers: ["WWW-Authenticate": "Bearer"])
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
    // 只挂起归属补核，让并发的业务 401 探测主凭据。启动核验本身也会合并这次探测。
    let manager = try await pending()
    let client = manager.current
    await owner(a)
    await stub.holdNext("/widget/context")
    let verifying = Task { await client.verifyAccount() }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    await stub.respond(
      "/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#,
      headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/login/access-token", status: 503)
    do {
      _ = try await client.fetchStorage()
      XCTFail("恢复期间的网关失败应交给原请求")
    } catch APIError.httpStatus(503, _, _) {}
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

  func testForcedSubscriptionCheckCannotFallBackToCachedSeasonAfterRenewal() async throws {
    for status in [200, 401] {
      let manager = try await login()
      let api = manager.current
      await stub.respond("/subscribe", json: #"[{"id":12,"name":"剧集","type":"电视剧","season":1,"tmdbid":10}]"#)
      let seasons = SubscribeSeasonViewModel(
        mediaInfo: MediaInfo(tmdb_id: 10, title: "剧集", type: "电视剧"), apiService: api)
      let loaded = await seasons.checkSubscriptionStatus()
      XCTAssertTrue(loaded)
      seasons.requestUnsubscribe(season: 1)
      let confirmed = try XCTUnwrap(seasons.showUnsubscribeConfirm)
      XCTAssertEqual(confirmed.id, 12)
      await stub.respond("/subscribe", status: status, json: "[]")
      await stub.holdNext("/subscribe")
      let refresh = Task { await seasons.unsubscribeSeason(confirmed) }
      await stub.waitForRequest(path: "/api/v1/subscribe", count: 2)
      await stub.respond("/login/access-token", json: #"{"access_token":"renewed","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
      _ = try await manager.reloginStoredSession()
      await stub.respond("/subscribe", json: #"[{"id":12,"name":"剧集","type":"电视剧","season":1,"tmdbid":10},{"id":13,"name":"同季新增","type":"电视剧","season":1,"tmdbid":10}]"#)
      await stub.resumeHeld()
      await refresh.value
      XCTAssertEqual(seasons.errorMessage, "这一季的订阅刚刚有变化，请确认后重新取消")
      let operations = await stub.calls(under: "/subscribe")
      XCTAssertFalse(operations.contains { $0.hasPrefix("DELETE ") })
      let rows = try await api.fetchSubscriptions()
      XCTAssertEqual(rows.compactMap(\.id), [12, 13])
      let header = await stub.header(named: "Authorization", forPath: "/api/v1/subscribe")
      XCTAssertEqual(header, "Bearer renewed")
      let calls = await count("/subscribe")
      XCTAssertEqual(calls, 3)
    }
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
    await stub.respond("/subscribe", json: #"[{"id":12,"type":"电影","name":"原电影","tmdbid":1}]"#)
    await list.loadData()
    XCTAssertEqual(list.movieSubscriptions, [original])
    await stub.respond("/subscribe", json: "[]")
    let deleted = try await list.deleteSubscribe(subscribe: original)
    XCTAssertTrue(deleted)
    let after = await count("/subscribe/12")
    XCTAssertEqual(after, 1, "在已核实的凭据下重新读到记录，无需额外复查")
  }

  private func waitForSubscription(_ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), "等待订阅确认或回执超时")
  }

  func testPendingMovieMenuAndDetailRejectRecreatedRemoteSubscription() async throws {
    for fromMenu in [true, false] {
      let manager = try await pending()
      let client = manager.current
      let movie = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "测试电影", type: "电影")
      // TMDB 也能命中豆瓣来源的记录。新订阅沿用了原编号和片名，只有创建时间不同。
      let record = #"{"id":12,"type":"电影","tmdbid":456,"media_source":"douban","media_id":"123","date":"first","username":"me"}"#
      await stub.respond("/subscribe/media/456", json: record)
      let menu = SubscriptionHandler(apiService: client)
      let detail = MediaDetailViewModel(detail: movie, apiService: client)
      await owner(a)
      await stub.holdNext("/widget/context")
      let cancellation: Task<Bool, Never>?
      if fromMenu {
        menu.handleSubscribe(movie, expectedSubscribed: true)
        try await waitForSubscription { menu.unsubscribeConfirmationMessage != nil }
        cancellation = nil
        menu.confirmUnsubscribe()
      } else {
        let prepared = try await detail.prepareHeaderUnsubscribeConfirmation()
        let confirmation = try XCTUnwrap(prepared)
        cancellation = Task { await detail.cancelSubscription(confirmation: confirmation) }
      }
      await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
      let before = await stub.calls(under: "/subscribe/12")
      XCTAssertTrue(before.isEmpty)
      await stub.respond("/subscribe/12", json: record.replacingOccurrences(of: "first", with: "second"))
      await stub.resumeHeld()
      if let cancellation {
        let didCancel = await cancellation.value
        XCTAssertFalse(didCancel)
        XCTAssertNotNil(detail.unsubscribeFailureMessage)
      } else {
        try await waitForSubscription { !menu.isUnsubscribing && !menu.notificationMessage.isEmpty }
      }
      let calls = await stub.calls(under: "/subscribe/12")
      XCTAssertEqual(calls, ["GET /api/v1/subscribe/12"])
    }
  }

  func testMovieConfirmationPendingAtOpenRechecksActualMappedRecordAfterBackgroundProbe() async throws {
    let manager = try await pending()
    let movie = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "测试电影", type: "电影")
    let record = #"{"id":12,"type":"电影","tmdbid":456,"media_source":"douban","media_id":"123","username":"me"}"#
    await stub.respond("/subscribe/media/456", json: record)
    let detail = MediaDetailViewModel(detail: movie, apiService: manager.current)
    let prepared = try await detail.prepareHeaderUnsubscribeConfirmation()
    let confirmation = try XCTUnwrap(prepared)
    let lookupPolicy = await stub.readCachePolicy(for: "/subscribe/media/456")
    XCTAssertEqual(lookupPolicy, .reloadIgnoringLocalCacheData)
    await owner(a)
    await manager.current.verifyAccount()
    XCTAssertTrue(manager.session.canMaintainAccount)
    await stub.respond("/subscribe/12", json: #"{"success":true,"data":\#(record)}"#)
    let cancelled = await detail.cancelSubscription(confirmation: confirmation)
    XCTAssertTrue(cancelled)
    let calls = await stub.calls(under: "/subscribe/12")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe/12", "DELETE /api/v1/subscribe/12"])
    let recheckPolicy = await stub.readCachePolicy(for: "/subscribe/12")
    XCTAssertEqual(recheckPolicy, .reloadIgnoringLocalCacheData)
  }

  func testPendingCancellationRejectsRecordNoLongerMappedToTheDisplayedMovie() async throws {
    let manager = try await pending()
    let movie = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "测试电影", type: "电影")
    let record = #"{"id":12,"type":"电影","tmdbid":456,"media_source":"douban","media_id":"123"}"#
    await stub.respond("/subscribe/media/456", json: record)
    let detail = MediaDetailViewModel(detail: movie, apiService: manager.current)
    let prepared = try await detail.prepareHeaderUnsubscribeConfirmation()
    let confirmation = try XCTUnwrap(prepared)
    await owner(a)
    await stub.respond("/subscribe/12", json: record.replacingOccurrences(of: "456", with: "789"))
    let cancelled = await detail.cancelSubscription(confirmation: confirmation)
    XCTAssertFalse(cancelled)
    let calls = await stub.calls(under: "/subscribe/12")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe/12"])
  }

  func testPendingListActionsRejectRemoteChangesWhileDisplayedRecordIsUnchanged() async throws {
    let original = Subscribe(
      id: 12, name: "原剧", type: "电视剧", season: 2, username: "me", date: "first", tmdbid: 1, episode_group: "one")
    let record = #"{"id":12,"type":"电视剧","season":2,"username":"me","date":"first","tmdbid":1,"episode_group":"one"}"#
    for (action, remote) in [
      ("暂停", record.replacingOccurrences(of: "one", with: "other")),
      ("恢复", record.replacingOccurrences(of: "first", with: "second")),
      ("重置", record.replacingOccurrences(of: #""season":2"#, with: #""season":3"#)),
      ("搜索", record.replacingOccurrences(of: #""me""#, with: #""other""#)),
      ("删除", "{}"),
    ] {
      let manager = try await pending()
      let list = SubscriptionsViewModel(apiService: manager.current)
      var row = original
      row.state = action == "恢复" ? "S" : "R"
      list.tvSubscriptions = [row]
      await stub.respond("/subscribe/12", json: remote)
      await owner(a)
      do {
        switch action {
        case "暂停", "恢复": _ = try await list.toggleSubscribeStatus(subscribe: row)
        case "重置": _ = try await list.resetSubscribe(subscribe: row)
        case "搜索": _ = try await list.searchSubscribe(subscribe: row)
        default: _ = try await list.deleteSubscribe(subscribe: row)
        }
        XCTFail("远端目标变化后不能继续\(action)")
      } catch APIError.requestRejected(let message) {
        XCTAssertTrue(message.contains("订阅已变化"))
      }
      let calls = await stub.calls(under: "/subscribe")
      XCTAssertEqual(calls, ["GET /api/v1/subscribe/12"], action)
      XCTAssertEqual(list.tvSubscriptions, [row])
    }
  }

  func testSubscriptionCheckFailureDoesNotImplyAnUnconfirmedSave() async throws {
    let manager = try await pending()
    let movie = Subscribe(id: 12, name: "原电影", type: "电影", tmdbid: 1)
    let editor = SubscribeSheetViewModel(subscribe: movie, apiService: manager.current)
    await owner(a)
    await stub.respond("/subscribe/12", status: 504)
    let saved = await editor.save()
    XCTAssertFalse(saved)
    XCTAssertEqual(editor.errorMessage, "服务器暂时不可用，这次操作没有执行，请稍后再试")
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe/12"])
  }

  func testPendingEditChecksOriginalInsteadOfChangedDraftBeforeSaving() async throws {
    let manager = try await pending()
    let movie = Subscribe(id: 12, name: "原电影", type: "电影", tmdbid: 1)
    let editor = SubscribeSheetViewModel(subscribe: movie, apiService: manager.current)
    editor.subscribe.tmdbid = 2
    await owner(a)
    await stub.holdNext("/widget/context")
    let task = Task { await editor.save() }
    await stub.waitForRequest(path: "/api/v1/widget/context", count: 3)
    await stub.respond("/subscribe/12", json: #"{"id":12,"type":"电影","tmdbid":2}"#)
    await stub.resumeHeld()
    let saved = await task.value
    XCTAssertFalse(saved)
    XCTAssertNotNil(editor.errorMessage)
    XCTAssertEqual(editor.subscribe.tmdbid, 2)
    let retried = await editor.save()
    XCTAssertFalse(retried)
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertEqual(calls, Array(repeating: "GET /api/v1/subscribe/12", count: 2))
  }

  func testStaleListAndReopenedEditorCannotUseVerificationOfAnotherAction() async throws {
    let manager = try await pending()
    let list = SubscriptionsViewModel(apiService: manager.current)
    await stub.respond("/subscribe", json: #"[{"id":12,"type":"电影","name":"旧电影","tmdbid":1}]"#)
    await list.loadData()
    let row = try XCTUnwrap(list.movieSubscriptions.first)
    await owner(a)
    await manager.current.verifyAccount()
    XCTAssertTrue(manager.session.canMaintainAccount)
    await stub.respond("/subscribe/12", json: #"{"id":12,"type":"电影","tmdbid":2}"#)
    for _ in 0..<2 {
      do {
        _ = try await list.deleteSubscribe(subscribe: row)
        XCTFail("旧列表重试也必须复查")
      } catch APIError.requestRejected(let message) {
        XCTAssertTrue(message.contains("订阅已变化"))
      }
    }
    let editor = SubscribeSheetViewModel(
      request: SubscriptionEditorRequest(subscribe: row, origin: list.subscriptionOrigin), apiService: manager.current)
    editor.subscribe.include = "2160p"
    let saved = await editor.save()
    XCTAssertFalse(saved)
    let calls = await stub.calls(under: "/subscribe/12")
    XCTAssertEqual(calls, Array(repeating: "GET /api/v1/subscribe/12", count: 3))
  }

  func testListCanChangeDuringRemoteRecheck() async throws {
    let manager = try await pending()
    let list = SubscriptionsViewModel(apiService: manager.current)
    let row = Subscribe(id: 12, name: "原电影", type: "电影", tmdbid: 1)
    list.movieSubscriptions = [row]
    await owner(a)
    await stub.respond("/subscribe/12", json: #"{"id":12,"type":"电影","tmdbid":1}"#)
    await stub.holdNext("/subscribe/12")
    let deletion = Task { try await list.deleteSubscribe(subscribe: row) }
    await stub.waitForRequest(path: "/api/v1/subscribe/12")
    list.movieSubscriptions = []
    await stub.resumeHeld()
    do {
      _ = try await deletion.value
      XCTFail("复查期间原记录已从列表消失")
    } catch APIError.requestRejected(let message) {
      XCTAssertTrue(message.contains("订阅已变化"))
    }
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe/12"])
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

  private func interruptMigration(beforeJournal: Bool = false) async throws -> (SessionManager, EpisodeTrialCredential) {
    await configure()
    let credential = try seedLegacy()
    let destination = AccountIdentity(profileKey: server + "|user:1", owner: .verified(a))
    defaults.refused = beforeJournal ? legacy + ".outgoing" : destination.trialKey + ".filterGroupSeen"
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertTrue(manager.session.canMaintainAccount)
    XCTAssertEqual(manager.session.pendingTrialMigration, legacy)
    return (manager, credential)
  }

  func testRemovingAccountWithBoundMigrationCannotRestoreTrialOnNextLogin() async throws {
    for beforeJournal in [true, false] {
      let (manager, _) = try await interruptMigration(beforeJournal: beforeJournal)
      let target = try XCTUnwrap(manager.session.account)
      let other = AccountIdentity(profileKey: target.profileKey, owner: .verified(b))
      defaults.set(true, forKey: other.trialKey + ".filterGroupSeen")
      defaults.refused = nil
      try removeCurrentAccount(manager)

      XCTAssertFalse(EpisodeTrialStorage.hasData(for: target, defaults: defaults))
      XCTAssertNil(defaults.object(forKey: legacy + ".outgoing"))
      XCTAssertNil(defaults.object(forKey: legacy + ".credentials"))
      XCTAssertNil(defaults.object(forKey: legacy + ".filterGroupSeen"))
      let cold = launch()
      XCTAssertNil(cold.session.token)
      _ = try await cold.login(username: "test-user", password: "secret", serverURL: server)
      XCTAssertNil(cold.session.pendingTrialMigration)
      XCTAssertEqual(cold.session.account, target)
      XCTAssertTrue(cold.current.sessionScope.episodeTrial.credentials.isEmpty)
      XCTAssertFalse(cold.current.sessionScope.episodeTrial.hasSeenFilterGroup)
      XCTAssertTrue(defaults.bool(forKey: other.trialKey + ".filterGroupSeen"))
    }
  }

  func testClearingAnotherOwnerPreservesBoundMigrationForOriginalOwner() async throws {
    let (manager, credential) = try await interruptMigration()
    let target = try XCTUnwrap(manager.session.account)
    let other = AccountIdentity(profileKey: target.profileKey, owner: .verified(b))
    let journal = try XCTUnwrap(defaults.data(forKey: legacy + ".outgoing"))
    defaults.set(true, forKey: other.trialKey + ".filterGroupSeen")
    var ownership = manager.session.ownership
    let affected = try EpisodeTrialStorage.clear(other, ownership: &ownership, defaults: defaults)
    XCTAssertEqual(affected, [other.trialKey])
    XCTAssertEqual(ownership, manager.session.ownership)
    XCTAssertFalse(EpisodeTrialStorage.hasData(for: other, defaults: defaults))
    XCTAssertEqual(defaults.data(forKey: legacy + ".outgoing"), journal)
    defaults.refused = nil
    let cold = launch()
    await cold.current.refreshCurrentUserForStartup()
    XCTAssertEqual(cold.current.sessionScope.episodeTrial.credentials, [credential])
  }

  func testRemovingUnsupportedAccountLeavesUnboundLegacyDataUnclaimed() async throws {
    await configure()
    _ = try seedLegacy()
    await stub.respond("/widget/context", status: 403)
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    let fallback = try XCTUnwrap(manager.session.account)
    XCTAssertEqual(manager.session.ownership.migrationSource, fallback.trialKey)
    XCTAssertNil(defaults.object(forKey: legacy + ".credentials"), "迁移成功后原记录已删除")
    // 同一编号下后来出现的旧版数据没有迁移绑定，不能认作这个分区的记录。
    defaults.set(true, forKey: legacy + ".filterGroupSeen")
    try removeCurrentAccount(manager)
    XCTAssertFalse(EpisodeTrialStorage.hasData(for: fallback, defaults: defaults))
    let cold = launch()
    await owner(a)
    _ = try await cold.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(cold.session.account?.owner, .verified(a))
    XCTAssertTrue(cold.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertFalse(cold.current.sessionScope.episodeTrial.hasSeenFilterGroup)
    XCTAssertTrue(defaults.bool(forKey: legacy + ".filterGroupSeen"))
  }

  func testRemovingOutgoingSourceDoesNotActivatePartiallyCopiedTrials() async throws {
    try await checkInterruptedOutgoingCopy(hasOriginal: false)
    try await checkInterruptedOutgoingCopy(hasOriginal: true)
  }

  func testFailedRollbackKeepsJournalAndCannotResumeForwardMigration() async throws {
    try await checkInterruptedOutgoingCopy(hasOriginal: false, interrupt: .restoreTarget)
    try await checkInterruptedOutgoingCopy(hasOriginal: true, interrupt: .restoreTarget)
    try await checkInterruptedOutgoingCopy(hasOriginal: true, interrupt: .removeSource)
  }

  private enum RollbackStep { case restoreTarget, removeSource }

  private func checkInterruptedOutgoingCopy(hasOriginal: Bool, interrupt: RollbackStep? = nil) async throws {
    await configure()
    let credential = try seedLegacy()
    await stub.respond("/widget/context", status: 403)
    let first = launch()
    await first.current.refreshCurrentUserForStartup()
    let fallback = try XCTUnwrap(first.session.account)
    let target = AccountIdentity(profileKey: fallback.profileKey, owner: .verified(a))
    let original = EpisodeTrialCredential(marker: "original", target: credential.target, owner: credential.owner)
    let credentialsKey = target.trialKey + ".credentials"
    if hasOriginal { defaults.set(try JSONEncoder().encode([original]), forKey: credentialsKey) }
    let endingKey = target.trialKey + ".endings"
    let old = EpisodeTrialStoredEnding(key: credential.target.episodeKey, ending: .cancelled, endedAt: Date())
    defaults.set(try JSONEncoder().encode([old]), forKey: endingKey)
    defaults.refused = target.trialKey + ".filterGroupSeen"
    await owner(a)
    let manager = launch()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.pendingTrialMigration, fallback.trialKey)
    XCTAssertNotNil(defaults.data(forKey: fallback.trialKey + ".outgoing"))
    let copy = try XCTUnwrap(defaults.data(forKey: credentialsKey))
    XCTAssertEqual(try JSONDecoder().decode([EpisodeTrialCredential].self, from: copy), [credential])
    let newer = EpisodeTrialStoredEnding(key: "101-1-4", ending: .noEligibleResource, endedAt: Date())
    let updated = try JSONEncoder().encode([newer])
    defaults.set(updated, forKey: endingKey)
    // 重登后归属接口又被拒绝，这行只剩备用分区。移除它时要回滚未完成的迁出，不能动目标账号自己的记录。
    manager.logout()
    await stub.respond("/widget/context", status: 403)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(manager.session.account, fallback)
    let row = try XCTUnwrap(manager.store.index.account(manager.recordID))
    XCTAssertEqual(row.cleanupPartitions.map(\.owner), [.unsupported])
    await owner(a)
    if let interrupt {
      defaults.refused = interrupt == .restoreTarget ? credentialsKey : fallback.trialKey + ".credentials"
      try removeCurrentAccount(manager)
      XCTAssertNotNil(defaults.data(forKey: fallback.trialKey + ".outgoing"))
      if interrupt == .restoreTarget { XCTAssertEqual(defaults.data(forKey: credentialsKey), copy) }
      _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
      XCTAssertEqual(manager.session.account, target)
      XCTAssertFalse(manager.current.sessionScope.episodeTrial.isPartitionOpen, "回滚完成前不能打开目标分区")
      XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
      defaults.refused = nil
    } else {
      defaults.refused = nil
      try removeCurrentAccount(manager)
    }
    let cold = launch()
    if interrupt == nil {
      _ = try await cold.login(username: "test-user", password: "secret", serverURL: server)
    } else {
      await cold.current.refreshCurrentUserForStartup()
    }
    XCTAssertEqual(cold.session.account, target)
    XCTAssertNil(cold.session.pendingTrialMigration)
    XCTAssertFalse(EpisodeTrialStorage.hasData(for: fallback, defaults: defaults))
    XCTAssertEqual(defaults.data(forKey: endingKey), updated)
    XCTAssertEqual(cold.current.sessionScope.episodeTrial.credentials, hasOriginal ? [original] : [])
  }

  func testIncompleteTrialMigrationProtectsMarkedRecordAndWholeSeasonOnly() async throws {
    let (manager, credential) = try await interruptMigration()
    let api = manager.current
    let list = SubscriptionsViewModel(apiService: api)
    let marked = #"{"id":12,"name":"试看的剧","type":"电视剧","season":1,"tmdbid":101,"state":"S","filter":"\#(credential.marker)"}"#
    let formal = #"{"id":13,"name":"正式订阅","type":"电视剧","season":1,"tmdbid":101,"episode_group":"other"}"#
    let movie = #"{"id":14,"name":"电影","type":"电影","tmdbid":102}"#
    await stub.respond("/subscribe", json: "[\(marked),\(formal),\(movie)]")
    await list.loadData()
    let row = try XCTUnwrap(list.tvSubscriptions.first { $0.id == 12 })
    XCTAssertTrue(list.episodeTrials.credentials.isEmpty)
    for action in ["删除", "搜索", "重置", "恢复"] {
      do {
        switch action {
        case "删除": _ = try await list.deleteSubscribe(subscribe: row)
        case "搜索": _ = try await list.searchSubscribe(subscribe: row)
        case "重置": _ = try await list.resetSubscribe(subscribe: row)
        default: _ = try await list.toggleSubscribeStatus(subscribe: row)
        }
        XCTFail("记录还没加载时不能执行\(action)")
      } catch {
        XCTAssertTrue(APIError.failureText(error, fallback: "请求失败").contains("试看"))
      }
    }
    let editor = SubscribeSheetViewModel(subscribe: row, apiService: api)
    editor.subscribe.filter = nil
    let saved = await editor.save()
    XCTAssertFalse(saved)
    XCTAssertTrue(editor.errorMessage?.contains("试看") == true)
    let season = SubscribeSeasonViewModel(mediaInfo: MediaInfo(tmdb_id: 101, type: "电视剧"), apiService: api)
    await season.checkSubscriptionStatus(forceRefresh: true)
    let summary = try XCTUnwrap(season.seasonSubscriptions[1])
    await season.unsubscribeSeason(summary)
    XCTAssertTrue(season.errorMessage?.contains("试看") == true)
    let calls = await stub.calls(under: "/subscribe")
    XCTAssertTrue(calls.allSatisfy { $0 == "GET /api/v1/subscribe" }, "\(calls)")
    await stub.respond("/subscribe/14", json: #"{"success":true}"#)
    let unrelated = try XCTUnwrap(list.movieSubscriptions.first)
    let deleted = try await list.deleteSubscribe(subscribe: unrelated)
    XCTAssertTrue(deleted)
    defaults.refused = nil
    await api.verifyAccount()
    XCTAssertNotNil(list.episodeTrials.trialState(of: row))
    let stillBlocked = try await list.deleteSubscribe(subscribe: row)
    XCTAssertFalse(stillBlocked)
  }

  func testMalformedProbeIsolatesPartialTrialDataUntilOriginalOwnerReturnsAfterRelaunch() async throws {
    let (manager, credential) = try await interruptMigration()
    let previous = manager.current
    let journal = try XCTUnwrap(defaults.data(forKey: legacy + ".outgoing"))
    defaults.refused = nil
    await stub.respond("/widget/context", json: "<html>proxy</html>")
    await previous.refreshCurrentUserForStartup()
    XCTAssertFalse(previous.isValid)
    XCTAssertNil(manager.session.account)
    XCTAssertFalse(manager.session.canMaintainAccount)
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertEqual(defaults.data(forKey: legacy + ".outgoing"), journal)

    let cold = launch()
    let trial = cold.current.sessionScope.episodeTrial
    await cold.current.refreshCurrentUserForStartup()
    XCTAssertNil(cold.session.account)
    XCTAssertTrue(trial.credentials.isEmpty)
    XCTAssertEqual(defaults.data(forKey: legacy + ".outgoing"), journal)

    await owner(a)
    await cold.current.verifyAccount()
    XCTAssertEqual(cold.session.account?.owner, .verified(a))
    XCTAssertTrue(trial === cold.current.sessionScope.episodeTrial)
    XCTAssertEqual(trial.credentials, [credential])
    XCTAssertTrue(trial.hasSeenFilterGroup)
    XCTAssertNil(cold.session.pendingTrialMigration)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
  }

  func testMalformedRenewalBeforeJournalResumesOnlyForBoundOwner() async throws {
    for sameOwner in [false, true] {
      let (manager, credential) = try await interruptMigration(beforeJournal: true)
      defaults.refused = nil
      await stub.respond("/widget/context", json: #"{"success":true,"data":{}}"#)
      _ = try await manager.reloginStoredSession()
      XCTAssertNil(manager.session.account)
      XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
      XCTAssertNotNil(defaults.data(forKey: legacy + ".credentials"))
      manager.rejectCredential(from: manager.current)

      let cold = launch()
      await owner(sameOwner ? a : b)
      _ = try await cold.reloginStoredSession()
      XCTAssertEqual(cold.session.account?.owner, .verified(sameOwner ? a : b))
      XCTAssertEqual(cold.current.sessionScope.episodeTrial.credentials, sameOwner ? [credential] : [])
      XCTAssertEqual(cold.current.sessionScope.episodeTrial.hasSeenFilterGroup, sameOwner)
      XCTAssertEqual(defaults.data(forKey: legacy + ".credentials") == nil, sameOwner)
      XCTAssertNil(cold.session.pendingTrialMigration)
      if !sameOwner {
        await owner(a)
        await cold.current.refreshCurrentUserForStartup()
        XCTAssertTrue(cold.current.sessionScope.episodeTrial.credentials.isEmpty)
        XCTAssertNotNil(defaults.data(forKey: legacy + ".credentials"))
      }
    }
  }

  func testStoredMigrationWithoutExplicitDestinationKeepsOriginalOwner() async throws {
    for sameOwner in [false, true] {
      await configure()
      let old = AccountOwnership(lastConfirmed: .verified(a), pending: false, migrationSource: legacy)
      let credential = try seedLegacy(ownership: old)
      let manager = launch()
      XCTAssertEqual(manager.session.pendingTrialMigration, legacy)
      XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
      await stub.respond("/widget/context", json: "<html/>")
      await manager.current.refreshCurrentUserForStartup()
      XCTAssertNil(manager.session.account)
      await owner(sameOwner ? a : b)
      await manager.current.verifyAccount()
      XCTAssertEqual(manager.current.sessionScope.episodeTrial.credentials, sameOwner ? [credential] : [])
      XCTAssertEqual(defaults.data(forKey: legacy + ".credentials") == nil, sameOwner)
    }
  }

  func testManualLoginCannotResumeIsolatedMigrationEvenForSameOwner() async throws {
    let (manager, _) = try await interruptMigration(beforeJournal: true)
    await stub.respond("/widget/context", json: "<html/>")
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertNil(manager.session.account)
    defaults.refused = nil
    await owner(a)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(manager.session.account?.owner, .verified(a))
    XCTAssertNil(manager.session.pendingTrialMigration)
    XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".credentials"))
  }

  func testBoundMigrationSurvivesRejectionPendingRenewalAndRelaunch() async throws {
    let (manager, credential) = try await interruptMigration()
    manager.rejectCredential(from: manager.current)
    XCTAssertEqual(manager.session.pendingTrialMigration, legacy)
    await stub.respond("/widget/context", status: -1)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertEqual(manager.session.pendingTrialMigration, legacy)
    defaults.refused = nil
    let cold = launch()
    let service = cold.current.sessionScope.episodeTrial
    XCTAssertTrue(service.credentials.isEmpty, "待核对时不能读到只写了一部分的目标分区")
    await owner(a)
    await cold.current.refreshCurrentUserForStartup()
    XCTAssertEqual(service.credentials, [credential])
    XCTAssertTrue(service.hasSeenFilterGroup)
    XCTAssertNil(cold.session.ownership.migrationSource)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
  }

  func testBoundMigrationBeforeJournalCanFinishOnlyForSameOwnerOnRenewal() async throws {
    for sameOwner in [false, true] {
      let (manager, credential) = try await interruptMigration(beforeJournal: true)
      defaults.refused = nil
      await owner(sameOwner ? a : b)
      _ = try await manager.reloginStoredSession()
      XCTAssertEqual(manager.current.sessionScope.episodeTrial.credentials, sameOwner ? [credential] : [])
      XCTAssertNil(manager.session.ownership.migrationSource)
      XCTAssertEqual(defaults.data(forKey: legacy + ".credentials") == nil, sameOwner)
    }
  }

  func testUnchangedProbeResumesInterruptedMigrationAndActivatesExistingTrialService() async throws {
    await configure()
    let credential = try seedLegacy()
    let destination = AccountIdentity(profileKey: server + "|user:1", owner: .verified(a))
    defaults.refused = destination.trialKey + ".filterGroupSeen"
    let manager = launch()
    let client = manager.current
    let trial = client.sessionScope.episodeTrial
    await client.refreshCurrentUserForStartup()
    XCTAssertTrue(client.session.canMaintainAccount)
    XCTAssertEqual(client.session.pendingTrialMigration, legacy)
    XCTAssertNotNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertTrue(trial.credentials.isEmpty)
    let verified = client.session

    await client.verifyAccount(.foreground)
    XCTAssertEqual(client.session, verified)
    XCTAssertTrue(trial.credentials.isEmpty)
    defaults.refused = nil
    await client.verifyAccount(.foreground)
    XCTAssertTrue(manager.current === client)
    XCTAssertTrue(client.sessionScope.episodeTrial === trial)
    XCTAssertEqual(client.session.credentialID, verified.credentialID)
    XCTAssertNil(client.session.ownership.migrationSource)
    XCTAssertEqual(trial.credentials, [credential])
    XCTAssertTrue(trial.hasSeenFilterGroup)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    XCTAssertNil(defaults.data(forKey: legacy + ".credentials"))
    XCTAssertNil(launch().session.ownership.migrationSource)
    let ownerRequests = await count("/widget/context")
    XCTAssertEqual(ownerRequests, 1, "重试本地写入不需要重新查询已核实的 owner")
  }

  func testOwnerChangeDuringMigrationDoesNotClaimLegacyDataOrBlockNewAccount() async throws {
    for failedBeforeJournal in [true, false] {
      await configure()
      defaults.removeObject(forKey: legacy + ".outgoing")
      _ = try seedLegacy()
      let first = AccountIdentity(profileKey: server + "|user:1", owner: .verified(a))
      let second = AccountIdentity(profileKey: first.profileKey, owner: .verified(b))
      defaults.refused = failedBeforeJournal ? legacy + ".outgoing" : first.trialKey + ".filterGroupSeen"
      let manager = launch()
      await manager.current.refreshCurrentUserForStartup()
      XCTAssertEqual(manager.session.pendingTrialMigration, legacy)
      XCTAssertEqual(defaults.data(forKey: legacy + ".outgoing") == nil, failedBeforeJournal)
      defaults.refused = nil
      await owner(b)
      await manager.current.refreshCurrentUserForStartup()
      XCTAssertEqual(manager.session.account, second)
      XCTAssertNil(manager.session.ownership.migrationSource)
      XCTAssertNil(defaults.data(forKey: second.trialKey + ".credentials"))
      XCTAssertNotNil(defaults.data(forKey: legacy + ".credentials"))
      XCTAssertTrue(manager.current.sessionScope.episodeTrial.credentials.isEmpty)
    }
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
    return TopShelfSharedStore(containerURL: url)
  }

  private func shelf(
    _ manager: SessionManager, store: TopShelfSharedStore,
    onShare: @escaping @MainActor (String) -> Void = { _ in }
  ) -> TopShelfManager {
    TopShelfManager(
      manager: manager, store: store,
      fetchSources: { [] },
      fetchRecommendations: { _ in
        [MediaInfo(tmdb_id: 10, source: "themoviedb", title: "卡片", type: "电影",
          poster_path: "https://images.local/1.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { token, _ in onShare(token); return true }, notifyChange: {})
  }

  func testProtectedImageInFlightCanFinishAfterVerifiedRenewal() async throws {
    try await checkProtectedImageDuringRenewal(switchAccount: false)
  }

  func testChangingAccountCancelsImageFromBeforeRenewalAndRevokesItsCookie() async throws {
    try await checkProtectedImageDuringRenewal(switchAccount: true)
  }

  private func checkProtectedImageDuringRenewal(switchAccount: Bool) async throws {
    await configure()
    await stub.setResourceCookie("resource_cookie=original")
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let client = manager.current
    let path = "/system/img/0"
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + path + "?imgurl=" + UUID().uuidString))
    let source = client.imageSource(for: url)
    let options = client.imageOptions(for: url) + [.waitForCache]
    let modifier = try XCTUnwrap(client.imageRequestModifier(for: url))
    func cookie() -> String? {
      modifier.modified(for: URLRequest(url: url))?.value(forHTTPHeaderField: "Cookie")
    }
    defer { ImageCache.default.removeImage(forKey: source.cacheKey) }
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    await stub.holdNext(path)
    let download = Task { try await KingfisherManager.shared.retrieveImage(with: source, options: options) }
    await stub.waitForRequest(path: "/api/v1" + path)
    let original = client.session
    await stub.respond("/login/access-token", json: #"{"access_token":"renewed","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(client === manager.current)
    XCTAssertNotEqual(original.credentialID, client.session.credentialID)
    XCTAssertEqual(cookie(), "resource_cookie=original")
    if switchAccount {
      await owner(b)
      await client.refreshCurrentUserForStartup()
      XCTAssertFalse(client === manager.current)
      XCTAssertNil(cookie())
    }
    await stub.resumeHeld()
    if switchAccount {
      do {
        _ = try await download.value
        XCTFail("换人时应取消旧实例的所有受保护下载")
      } catch let error as KingfisherError {
        XCTAssertTrue(error.isTaskCancelled, String(describing: error))
      }
      return
    }
    _ = try await download.value
    let current = client.imageSource(for: url)
    let cached = try await KingfisherManager.shared.retrieveImage(
      with: current, options: client.imageOptions(for: url) + [.onlyFromCache])
    XCTAssertNotEqual(cached.cacheType, .none)
    let requests = await count(path)
    XCTAssertEqual(requests, 1)
  }

  func testShelfCleanupNamespaceChangesOnlyWhenReplacementBecomesActive() async throws {
    let manager = try await login()
    let id = try XCTUnwrap(manager.recordID)
    let store = try shelfStore()
    let publisher = shelf(manager, store: store)
    await publisher.refreshNow()
    let initial = try XCTUnwrap(try store.loadState()?.activeSessionID)

    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let updated = manager.session.imageNamespace
    XCTAssertNotEqual(updated, initial)
    XCTAssertEqual(manager.store.index.account(id)?.imageNamespace, initial)
    XCTAssertEqual(try store.loadState()?.activeSessionID, initial)

    await publisher.refreshNow()
    XCTAssertEqual(try store.loadState()?.activeSessionID, updated)
    let persisted = SessionStore(defaults: defaults, keychain: keychain)
    XCTAssertEqual(persisted.index.account(id)?.imageNamespace, updated)
  }

  func testShelfRefreshSurvivesVerifiedRenewalButNotRejectionOrAccountChange() async throws {
    let manager = try await login()
    let store = try shelfStore()
    var shared: [String] = []
    let publisher = shelf(manager, store: store) { shared.append($0) }
    publisher.start(refreshImmediately: false)
    await publisher.refreshNow()
    publisher.setSynchronizationDeferred(true)
    let initial = try XCTUnwrap(try store.loadState())
    let snapshot = try XCTUnwrap(initial.snapshot)
    XCTAssertNotNil(initial.refreshConfiguration)
    await stub.respond("/login/access-token", json: #"{"access_token":"renewed","token_type":"bearer","user_id":1,"user_name":"test-user","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(shared.last, "renewed")
    XCTAssertEqual(try store.loadState(), initial)
    let update = TopShelfSnapshot(
      sessionID: snapshot.sessionID, selection: snapshot.selection, generatedAt: snapshot.generatedAt.addingTimeInterval(1),
      items: snapshot.items, refreshConfiguration: snapshot.refreshConfiguration)
    try store.publish(update, replacing: initial)
    XCTAssertThrowsError(try store.publish(snapshot, replacing: initial), "旧任务不能覆盖已发布的新批次")

    let beforeRejection = try XCTUnwrap(try store.loadState())
    manager.rejectCredential(from: manager.current)
    XCTAssertNil(try store.loadState()?.refreshConfiguration)
    XCTAssertEqual(try store.loadState()?.snapshot, update)
    XCTAssertThrowsError(try store.publish(update, replacing: beforeRejection))
    _ = try await manager.reloginStoredSession()
    let restored = try XCTUnwrap(try store.loadState())
    XCTAssertEqual(restored.refreshConfiguration, beforeRejection.refreshConfiguration)
    XCTAssertNotEqual(restored.refreshRevision, beforeRejection.refreshRevision)
    XCTAssertThrowsError(try store.publish(update, replacing: beforeRejection))
    await owner(b)
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertNotEqual(manager.session.imageNamespace, restored.activeSessionID)
    XCTAssertThrowsError(try store.publish(update, replacing: restored))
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
    let root = ContentViewModel(manager: cold, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))
    XCTAssertEqual(root.acceptTopShelfRoute(route), .preview)
    await root.prepareStartupIfNeeded()
    XCTAssertNil(root.topShelfRejection)
    XCTAssertEqual(root.disposition(for: route), .open)
    XCTAssertNotNil(store.cardImageURL(for: payload))
    XCTAssertFalse(shared.contains("pending"))
    let client = cold.current
    await owner(a)
    await client.refreshCurrentUserForStartup()
    XCTAssertTrue(client === cold.current)
    XCTAssertTrue(shared.contains("pending"))
    XCTAssertThrowsError(try store.publish(snapshot, replacing: before))
    await owner(b)
    await client.refreshCurrentUserForStartup()
    XCTAssertNil(store.cardImageURL(for: payload), "换了归属，旧货架撤下")
    XCTAssertEqual(root.disposition(for: route), .open, "卡片只说明要看哪部片，现在的账号能看就能打开")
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
  override func removeObject(forKey defaultName: String) {
    if defaultName != refused { super.removeObject(forKey: defaultName) }
  }
  override func set(_ value: Any?, forKey defaultName: String) {
    if defaultName != refused { super.set(value, forKey: defaultName) }
  }
  override func set(_ value: Bool, forKey defaultName: String) {
    if defaultName != refused { super.set(value, forKey: defaultName) }
  }
}

extension SessionAccountOwnershipTests {
  private func expireBearer() async {
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", json:
      #"{"access_token":"rotated","token_type":"bearer","user_id":1,"user_name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
  }

  private static let localManifestPath = "/mediaserver/stream-info"
  private static let localManifest = """
    {"success":true,"data":{"item_id":"42","server":"MoviePilot Local","media_source_id":"v42",
     "content_url":"http://internal/api/v1/mediaserver/stream?server=MoviePilot+Local&itemid=42&media_source_id=v42",
     "play_session_id":"local-42","progress_sync_mode":"userdata"}}
    """

  private func localSelection(pendingOwner: Bool = false) async throws -> (SessionManager, PlaybackSelection) {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.4.1"}"#)
    if pendingOwner { await stub.respond("/widget/context", status: -1) }
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    manager.current.authenticationRetryDelaysForTesting = []
    let pool = manager.current.sessionScope.playbackCoordinator.serverPoolForTesting
    let local = MediaServerConf(name: PlaybackServer.localName, type: "local", enabled: FlexibleBool(true))
    let target = try XCTUnwrap(pool.catalog(in: [local]).playableServer(named: local.name))
    await stub.respond("/mediaserver/detail", json: """
      {"success":true,"data":{"item_id":"42","item_type":"Movie","title":"测试","duration_ms":1000000,
       "media_sources":[{"id":"v42","container":"mkv"}]}}
      """)
    await stub.respond(Self.localManifestPath, json: Self.localManifest)
    let versions = try await pool.withConnection(to: target) {
      try await $0.playbackVersions(for: ServerMediaItem(id: "42", kind: .movie), isPlayback: true)
    }
    return (manager, try versions.select(.automatic))
  }

  func testLocalManifestPlaysWithoutProgressWhileOwnerIsPending() async throws {
    let (manager, selection) = try await localSelection(pendingOwner: true)
    XCTAssertNil(manager.session.account)
    let stream = try await selection.prepareStream()
    XCTAssertEqual(stream.playSessionID, "local-42")
    XCTAssertEqual(stream.progressNotice, "本次不保存观看进度")
    guard case .independent = stream.reporting else { return XCTFail("未核实成员不能上报进度") }
    XCTAssertFalse(manager.session.canMaintainAccount)
    let checks = await count("/widget/context")
    XCTAssertEqual(checks, 1)
  }

  func testLocalManifestDoesNotProbeAfterIdle() async throws {
    let (manager, selection) = try await localSelection()
    let api = manager.current
    api.authRecovery.nowForTesting = { Date().addingTimeInterval(601) }
    XCTAssertTrue(api.authRecovery.isIdle)
    let probes = await count("/user/current")
    let stream = try await selection.prepareStream()
    XCTAssertEqual(stream.playSessionID, "local-42")
    XCTAssertNil(stream.progressNotice)
    let after = await count("/user/current")
    XCTAssertEqual(after, probes)
    XCTAssertFalse(api.authRecovery.isIdle)
  }

  func testLocalManifestRenewsAndReopensSameSelectionOnlyOnce() async throws {
    let (manager, selection) = try await localSelection()
    let api = manager.current
    await expireBearer()
    await stub.respond(Self.localManifestPath, status: 401)
    await stub.holdNext(Self.localManifestPath)
    let opening = Task { try await selection.prepareStream() }
    await stub.waitForRequest(path: "/api/v1" + Self.localManifestPath)
    await stub.respond(Self.localManifestPath, json: Self.localManifest)
    await stub.resumeHeld()
    let stream = try await opening.value
    XCTAssertTrue(manager.current === api)
    XCTAssertEqual(stream.playSessionID, "local-42")
    XCTAssertNil(stream.progressNotice)
    let queries = await stub.queries(Self.localManifestPath)
    XCTAssertEqual(queries, Array(repeating: ["server": PlaybackServer.localName, "itemid": "42", "media_source_id": "v42"], count: 2))
    let bearer = await stub.header(named: "Authorization", forPath: "/api/v1" + Self.localManifestPath)
    XCTAssertEqual(bearer, "Bearer rotated")
  }

  func testLocalManifestCannotReopenAfterRenewalChangesOwner() async throws {
    let (manager, selection) = try await localSelection()
    let original = manager.current
    await expireBearer()
    await owner(b)
    await stub.respond(Self.localManifestPath, status: 401)
    do {
      _ = try await selection.prepareStream()
      XCTFail("旧账号选版不能带到新的成员分区")
    } catch is CancellationError {}
    XCTAssertFalse(manager.current === original)
    XCTAssertEqual(manager.session.account?.owner, .verified(b))
    let attempts = await count(Self.localManifestPath)
    XCTAssertEqual(attempts, 1)
  }

  func testLocalManifestCancelledDuringRenewalDoesNotReopenAbandonedVersion() async throws {
    let (manager, selection) = try await localSelection()
    await expireBearer()
    await stub.respond(Self.localManifestPath, status: 401)
    await stub.holdNext("/user/current")
    let abandoned = Task { try await selection.prepareStream() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    abandoned.cancel()
    do {
      _ = try await abandoned.value
      XCTFail("已取消的选版不能继续起播")
    } catch is CancellationError {}
    await stub.respond(Self.localManifestPath, json: Self.localManifest)
    await stub.resumeHeld()
    let stream = try await selection.prepareStream()
    XCTAssertEqual(manager.current.token, "rotated")
    XCTAssertEqual(stream.playSessionID, "local-42")
    let attempts = await count(Self.localManifestPath)
    XCTAssertEqual(attempts, 2, "只允许被拒的请求和最后一次选择")
  }

  func testLocalManifestRetiresBeforeBlockedRequestReturnsOnLite() async throws {
    let (manager, selection) = try await localSelection()
    await stub.holdNext(Self.localManifestPath)
    let cancelled = expectation(description: "撤下本地库立即结束取流等待")
    let opening = Task {
      do {
        _ = try await selection.prepareStream()
        XCTFail("不能交付已撤下的本地库")
      } catch is CancellationError {
        cancelled.fulfill()
      }
    }
    await stub.waitForRequest(path: "/api/v1" + Self.localManifestPath)
    manager.current.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.1", APP_EDITION: "lite")
    await fulfillment(of: [cancelled], timeout: 2)
    await stub.resumeHeld()
    try await opening.value
    let attempts = await count(Self.localManifestPath)
    XCTAssertEqual(attempts, 1)
  }

  func testLocalManifestDoesNotRetryUncertainFailuresOrPermissionDenial() async throws {
    let (manager, selection) = try await localSelection()
    let probes = await count("/user/current")
    for status in [-1, 502, 403] {
      await stub.respond(Self.localManifestPath, status: status)
      do {
        _ = try await selection.prepareStream()
        XCTFail("取流未成功")
      } catch APIError.networkError(let error) where status == -1 {
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
      } catch APIError.httpStatus(502, _, _) where status == 502 {
      } catch APIError.confirmedForbidden where status == 403 {}
    }
    let attempts = await count(Self.localManifestPath)
    let after = await count("/user/current")
    XCTAssertEqual(attempts, 3)
    XCTAssertEqual(after, probes)
    XCTAssertTrue(manager.session.canMaintainAccount)
  }

  func testQueryPostResumesAfterRenewalWithPendingOwnerButSchedulerGETNeverReplays() async throws {
    let manager = try await login()
    let api = manager.current
    await expireBearer()
    await stub.respond("/widget/context", status: -1)
    await stub.respond("/mediaserver/notexists", status: 401)
    await stub.holdNext("/user/current")
    let query = Task { try await api.checkSeasonsNotExists(mediaInfo: MediaInfo(tmdb_id: 7, title: "电影")) }
    await stub.waitForRequest(path: "/api/v1/user/current")
    await stub.respond("/system/runscheduler", status: 401)
    let write = Task { try await api.runDownloadTransfer() }
    await waitForRecoveryCallers(2, on: api)
    await stub.respond("/mediaserver/notexists", json: #"[{"season":3,"episodes":[2],"total_episode":2,"start_episode":1}]"#)
    await stub.resumeHeld()
    do {
      _ = try await write.value
      XCTFail("写入已被拒绝")
    } catch APIError.writeNotSent {}
    let result = try await query.value
    XCTAssertEqual(result.first?.episodes, [2])
    XCTAssertTrue(api.session.ownership.pending)
    let calls = await stub.calls(under: "/mediaserver/notexists")
    XCTAssertEqual(calls, Array(repeating: "POST /api/v1/mediaserver/notexists", count: 2))
    let bodies = await stub.missingSeasonQueryBodies
    let original = try XCTUnwrap(bodies.first)
    XCTAssertEqual(bodies, [original, original], "换票后重发必须保留首次查询的完整正文")
    let media = try JSONDecoder().decode(MediaInfo.self, from: original)
    XCTAssertEqual(media.tmdb_id, 7)
    XCTAssertEqual(media.title, "电影")
    let token = await stub.header(named: "Authorization", forPath: "/api/v1/mediaserver/notexists")
    XCTAssertEqual(token, "Bearer rotated")
    let writes = await stub.calls(under: "/system/runscheduler")
    XCTAssertEqual(writes, ["GET /api/v1/system/runscheduler"])
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
  }

  func testReplayedReadCannotStartAnotherProbe() async throws {
    let manager = try await login()
    await expireBearer()
    await stub.respond("/dashboard/storage", status: 401, json: #"{"detail":"再次拒绝"}"#)
    do {
      _ = try await manager.current.fetchStorage()
      XCTFail()
    } catch APIError.authenticationChallenge(let code, let message) {
      XCTAssertEqual(code, 401)
      XCTAssertEqual(message, "再次拒绝")
    }
    let reads = await count("/dashboard/storage")
    let probes = await count("/user/current")
    let logins = await count("/login/access-token")
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(logins, 2)
  }

  func testLegacyForbiddenMutationStopsAfterLoginWithoutReportingPermissionLoss() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v2.15.6"}"#)
    await stub.respond("/widget/context", status: 404)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let credential = api.session.credentialID
    for path in ["/system/runscheduler", "/user/current"] {
      await stub.respond(path, status: 403, json: #"{"detail":"token校验不通过"}"#)
    }
    do {
      _ = try await api.runDownloadTransfer()
      XCTFail("换票不能继续原写入")
    } catch APIError.writeNotSent {}
    XCTAssertTrue(api === manager.current)
    XCTAssertNotEqual(credential, api.session.credentialID)
    let writes = await count("/system/runscheduler")
    let probes = await count("/user/current")
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(probes, 1)
  }

  func testBatchDeleteStopsAtRejectedFirstRowWithoutReportingTwoFailures() async throws {
    let manager = try await login()
    let api = manager.current
    await expireBearer()
    let path = "/history/transfer"
    let rows = #"[{"id":10,"type":"电影","title":"A","status":true},{"id":11,"type":"电影","title":"B","status":true}]"#
    let model = TransferHistoryViewModel(apiService: api)
    model.items = try JSONDecoder().decode([TransferHistory].self, from: Data(rows.utf8))
    await stub.respond(path, json: #"{"list":\#(rows),"total":2}"#)
    await stub.holdNext(path, method: "GET")
    model.deleteSelected(items: model.items, deleteSource: true, deleteDest: true,
      sourceSession: model.captureMutationSession())
    await stub.waitForRequest(path: "/api/v1" + path)
    await stub.respond(path, status: 401)
    await stub.resumeHeld()
    try await waitForState { !model.isDeleting }
    let calls = await stub.calls(under: path)
    XCTAssertEqual(calls, ["GET /api/v1/history/transfer", "DELETE /api/v1/history/transfer"])
    XCTAssertEqual(api.token, "rotated")
    XCTAssertEqual(model.items.map(\.id), [10, 11])
    XCTAssertEqual(model.errorMessage, "部分记录删除失败：登录已自动恢复，id: 10 及剩余记录没有删除，请再操作一次")
    XCTAssertNil(model.mutationRetryMessage)
  }

  func testBatchDeleteKeepsRetryHintAfterEarlierFailure() async throws {
    let manager = try await login()
    await expireBearer()
    let path = "/history/transfer"
    let rows = #"[{"id":10,"type":"电影","title":"A","status":true},{"id":11,"type":"电影","title":"B","status":true}]"#
    let model = TransferHistoryViewModel(apiService: manager.current)
    model.items = try JSONDecoder().decode([TransferHistory].self, from: Data(rows.utf8))
    await stub.respond(path, json: #"{"list":\#(rows),"total":2}"#)
    await stub.holdNext(path, method: "GET")
    model.deleteSelected(items: model.items, deleteSource: true, deleteDest: true,
      sourceSession: model.captureMutationSession())
    await stub.waitForRequest(path: "/api/v1" + path)
    await stub.respond(path, json: #"{"success":false,"message":"/media/a.mkv 删除失败"}"#)
    await stub.resumeHeld(holdingNext: path)
    await stub.waitForRequest(path: "/api/v1" + path, count: 2)
    await stub.respond(path, status: 401)
    await stub.resumeHeld()
    try await waitForState { !model.isDeleting }
    XCTAssertEqual(
      model.errorMessage, "1 条记录删除失败：/media/a.mkv 删除失败。登录已自动恢复，id: 11 及剩余记录没有删除，请再操作一次")
  }

  func testLateChallengeDuringLoginBackoffReturnsFailureWithoutNewAttempt() async throws {
    for streaming in [false, true] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = [60]
      let path = streaming ? "/search/title/stream" : "/dashboard/storage"
      await stub.respond(path, status: 401)
      await stub.holdNext(path)
      let late = Task {
        if streaming {
          for try await _ in api.searchTitleStream(keyword: "电影", sites: nil) { XCTFail() }
        } else {
          _ = try await api.fetchStorage()
        }
      }
      await stub.waitForRequest(path: "/api/v1" + path)
      await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
      await stub.respond("/login/access-token", status: 503)
      await api.verifyAccount(.foreground)
      XCTAssertTrue(api.session.ownership.credentialRejected == true)
      XCTAssertFalse(api.authRecovery.isRecovering)
      await stub.resumeHeld()
      do {
        try await late.value
        XCTFail("不能吞掉换票失败")
      } catch {
        let recovery = error as? AuthenticationRecoveryFailure
        XCTAssertEqual(recovery != nil, streaming)
        guard case APIError.httpStatus(503, _, _) = recovery?.underlying ?? error else {
          XCTFail("应保留换票错误，实际收到 \(error)")
          continue
        }
      }
      let probes = await count("/user/current")
      let logins = await count("/login/access-token")
      XCTAssertEqual(probes, 1)
      XCTAssertEqual(logins, 2)
    }
  }

  func testCredentialChangeBeforeFirstSubscriptionSendDoesNotSpendReplay() async throws {
    let manager = try await login()
    let api = manager.current
    await expireBearer()
    await stub.setHoldLoginResponses(true)
    let renewal = Task { await api.verifyAccount(.foreground) }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    await stub.respond("/subscribe", status: 401)
    await stub.holdNext("/subscribe")
    let read = Task { try await api.fetchSubscriptions() }
    await waitForRecoveryCallers(2, on: api)
    let before = await count("/subscribe")
    XCTAssertEqual(before, 0)
    await stub.releaseLoginResponses()
    await renewal.value
    await stub.waitForRequest(path: "/api/v1/subscribe")
    await stub.respond("/subscribe", json: #"[{"id":12,"name":"恢复后","type":"电影"}]"#)
    await stub.resumeHeld()
    let subscriptions = try await read.value
    XCTAssertEqual(subscriptions.first?.id, 12)
    let reads = await count("/subscribe")
    let probes = await count("/user/current")
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(probes, 2)
  }

  func testRuleReadsStopBeforeReplayWhenNewCredentialHasNoVerifiedVersion() async throws {
    for path in ["/rule/groups", "/rule/custom"] {
      let manager = try await login()
      let api = manager.current
      XCTAssertTrue(api.accessPolicy.canReadRules && !api.accessPolicy.isAdministrator)
      await expireBearer()
      await stub.respond(path, status: 401)
      await stub.respond("/system/global", status: 503)
      do {
        if path == "/rule/groups" { _ = try await api.fetchFilterRuleGroups() }
        else { _ = try await api.fetchCustomFilterRules() }
        XCTFail("不能沿用换票前的规则读取范围")
      } catch is CancellationError {}
      XCTAssertTrue(manager.current === api)
      XCTAssertFalse(api.accessPolicy.canReadRules)
      let reads = await count(path)
      XCTAssertEqual(reads, 1)
    }
  }

  func testUnchangedSiteSourceSendsInitialRequestAndOneReplayAfterRenewal() async throws {
    let manager = try await login()
    let api = manager.current
    await expireBearer()
    await stub.respond("/site", status: 401)
    await stub.holdNext("/user/current")
    let search = Task { try await api.fetchSearchableSites() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    await stub.respond("/site", json: #"[{"id":23,"name":"站点","is_active":true}]"#)
    await stub.resumeHeld()
    let scope = try await search.value
    XCTAssertEqual(scope.sites.map(\.id), [23])
    XCTAssertEqual(scope.range, .enabled)
    let calls = await stub.calls(under: "/site")
    XCTAssertEqual(calls, ["GET /api/v1/site", "GET /api/v1/site"])
  }

  func testSearchSiteChallengeRebuildsAfterVersionCommitWithoutReplayingRSS() async throws {
    await configure()
    await stub.respond("/login/access-token", json: #"{"access_token":"viewer","token_type":"bearer","user_id":1,"user_name":"viewer","permissions":{"search":true}}"#)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.4"}"#)
    let manager = launch()
    _ = try await manager.login(username: "viewer", password: "secret", serverURL: server)
    let api = manager.current
    await stub.respond("/site/rss", status: 401)
    await stub.respond("/site", json: #"[{"id":2,"name":"新站","is_active":true}]"#)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", json: #"{"access_token":"new","token_type":"bearer","user_id":1,"user_name":"viewer","permissions":{"search":true}}"#)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.5"}"#)
    await stub.holdNext("/system/global")
    let search = Task { try await api.fetchSearchableSites() }
    await stub.waitForRequest(path: "/api/v1/system/global", count: 2)
    let concurrent = Task { try await api.fetchSearchableSites() }
    XCTAssertEqual(api.token, "viewer")
    // 凭据被拒时站点来源已变，两次读取各自等换票。让新列表等到两者都加入，才能确定只读一次。
    await stub.resumeHeld(holdingNext: "/site")
    await stub.waitForRequest(path: "/api/v1/site")
    try await waitForState { api.sessionScope.searchableSites.waitingCallers(for: "search") == 2 }
    await stub.resumeHeld()
    for load in [search, concurrent] {
      let scope = try await load.value
      XCTAssertEqual(scope.sites.map(\.id), [2])
      XCTAssertEqual(scope.range, .enabled)
    }
    let calls = await stub.calls(under: "/site")
    XCTAssertEqual(calls, ["GET /api/v1/site/rss", "GET /api/v1/site"])
    let versions = await count("/system/global")
    XCTAssertEqual(versions, 2)
  }

  private func resourceCookie(_ suffix: String) -> String {
    // JWT 的载荷仅含 purpose=resource，服务器的项目名称可配置。
    "MyMP=header.eyJwdXJwb3NlIjoicmVzb3VyY2UifQ.\(suffix)"
  }

  func testStreamAndProtectedImagesShareOneCookielessProbe() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let path = "/system/img/0"
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + path + "?imgurl=" + UUID().uuidString))
    let source = api.imageSource(for: url)
    defer { ImageCache.default.removeImage(forKey: source.cacheKey) }
    await stub.respond(path, status: 401)
    await stub.respond("/search/title/stream", status: 401)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("new") + "; Path=/api/v1; HttpOnly"])
    let video = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream?server=mp&itemid=42"))
    var videoHeaders: [[String: String]] = []
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: api), url: video) {
      videoHeaders.append($0)
    })
    defer { keeper.stop() }
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("old"))
    await stub.holdNext("/user/current")
    let stream = api.searchTitleStream(keyword: "电影", sites: nil)
    await stub.waitForRequest(path: "/api/v1/user/current")
    keeper.refused(401)
    let page = Task { try await KingfisherManager.shared.retrieveImage(with: source, options: api.imageOptions(for: url)) }
    let shelf = Task { try await api.fetchTopShelfImageResource(at: url) }
    await stub.waitForRequest(path: "/api/v1" + path, count: 2)
    await waitForRecoveryCallers(4, on: api)
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    await stub.respond("/search/title/stream", json: "data: {\"type\":\"done\",\"text\":\"恢复\"}\n\n",
      headers: ["Content-Type": "text/event-stream"])
    await stub.resumeHeld()
    let sent = await stub.header(named: "Cookie", forPath: "/api/v1/user/current")
    XCTAssertNil(sent)
    let authorization = await stub.header(named: "Authorization", forPath: "/api/v1/user/current")
    XCTAssertEqual(authorization, "Bearer " + (api.token ?? ""))
    var events: [String] = []
    for try await event in stream { if let text = event.text { events.append(text) } }
    XCTAssertEqual(events, ["恢复"])
    let poster = try await page.value
    XCTAssertGreaterThan(poster.image.size.width, 0)
    let artwork = try await shelf.value
    XCTAssertFalse(artwork.data.isEmpty)
    try await waitForState { videoHeaders.count == 1 }
    XCTAssertEqual(videoHeaders, [["Cookie": resourceCookie("new")]])
    let accept = await stub.header(named: "Accept", forPath: "/api/v1/search/title/stream")
    XCTAssertEqual(accept, "text/event-stream")
    for endpoint in [path, "/search/title/stream"] {
      let cookie = await stub.header(named: "Cookie", forPath: "/api/v1" + endpoint)
      XCTAssertEqual(cookie, resourceCookie("new"))
    }
    let probes = await count("/user/current")
    let logins = await count("/login/access-token")
    let images = await count(path)
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(logins, 1)
    XCTAssertEqual(images, 4)
  }

  func testLegacyStreamForbiddenRefreshesCookieAndRebuildsMediaEndpointAfterUpgrade() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v2.15.6"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    await stub.respond("/search/media/tmdb:7/stream", status: 403)
    await stub.respond("/user/current", status: 403, json: #"{"detail":"token校验不通过"}"#)
    await stub.setResourceCookie(resourceCookie("new"))
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.0.0"}"#)
    await stub.respond("/search/media/7/stream", json: "data: {\"type\":\"done\",\"text\":\"结果\"}\n\n",
      headers: ["Content-Type": "text/event-stream"])
    let stream = api.searchMediaStream(
      keyword: "tmdb:7", type: "电影", area: nil, title: "A+B & C", year: nil, season: nil, sites: "1,2")
    var events: [String] = []
    for try await event in stream { if let text = event.text { events.append(text) } }
    XCTAssertEqual(events, ["结果"])
    let queries = await stub.queries("/search/media/7/stream")
    XCTAssertEqual(queries.first?["media_source"], "themoviedb")
    XCTAssertEqual(queries.first?["title"], "A+B & C")
    XCTAssertEqual(queries.first?["sites"], "1,2")
    let cookie = await stub.header(named: "Cookie", forPath: "/api/v1/search/media/7/stream")
    XCTAssertEqual(cookie, resourceCookie("new"))
    let calls = await stub.calls(under: "/search")
    XCTAssertEqual(calls, ["GET /api/v1/search/media/tmdb:7/stream", "GET /api/v1/search/media/7/stream"])
  }

  func testSecondStreamRejectionDoesNotFallBackToAnotherSearch() async throws {
    // 旧版搜索允许开流失败后降级到普通请求，分页搜索不走这条路径。
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.1.1"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    await stub.respond("/search/title/stream", status: 401)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("new") + "; Path=/"])
    let model = ResourceResultViewModel(keyword: "电影", apiService: api)
    await model.search()
    XCTAssertNil(model.pagedSearch)
    await stub.waitForRequest(path: "/api/v1/search/title/stream")
    try await waitForState { !model.isLoading }
    XCTAssertNotNil(model.errorMessage)
    let searches = await stub.calls(under: "/search")
    XCTAssertEqual(searches, Array(repeating: "GET /api/v1/search/title/stream", count: 2))
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
  }

  func testLegacyStreamStillForbiddenAfterCookieRenewalCanUseBearerSearch() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v2.15.6"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    await stub.respond("/search/title/stream", status: 403)
    await stub.respond("/search/title", json: "[]")
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("new") + "; Path=/"])
    let model = ResourceResultViewModel(keyword: "电影", apiService: manager.current)
    await model.search()
    await stub.waitForRequest(path: "/api/v1/search/title/stream")
    try await waitForState { !model.isLoading }
    let calls = await stub.calls(under: "/search")
    XCTAssertEqual(calls, ["GET /api/v1/search/title/stream", "GET /api/v1/search/title/stream", "GET /api/v1/search/title"])
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
    XCTAssertNil(model.errorMessage)
  }

  func testStreamForbiddenUsesVersionConfirmedWhileOpening() async throws {
    let manager = try await login()
    let api = manager.current
    let credential = api.session.credentialID
    try manager.acceptBaseSettings(nil, from: api, credential: credential)
    XCTAssertFalse(api.accessPolicy.distinguishesForbidden)
    await stub.respond("/search/title/stream", status: 403)
    await stub.holdNext("/search/title/stream")
    let stream = api.searchTitleStream(keyword: "电影", sites: nil)
    await stub.waitForRequest(path: "/api/v1/search/title/stream")
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.5"), from: api, credential: credential)
    await stub.resumeHeld()
    do {
      for try await _ in stream { XCTFail() }
      XCTFail()
    } catch APIError.confirmedForbidden(403, let message) {
      XCTAssertEqual(message, "没有权限")
    }
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 0)
  }

  /// 取新片详情时登录失效，整批不换；只是没取到详情，就先用列表里的图。
  func testShelfDetailRecoveryFailurePreservesBatchButOrdinaryDetailFailureUsesListImage() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = [60]
    let store = try shelfStore()
    var cards = [10, 20].map { (id: Int) in
      MediaInfo(tmdb_id: id, source: "themoviedb", title: "卡片\(id)", type: "电影",
        poster_path: "https://images.local/\(id).jpg")
    }
    for id in [10, 20] {
      await stub.respond("/media/\(id)", json: #"{"tmdb_id":\#(id),"type":"电影","title":"卡片"}"#)
    }
    var now = Date()
    let publisher = TopShelfManager(
      manager: manager, store: store, fetchSources: { [] },
      fetchRecommendations: { _ in cards },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true }, notifyChange: {}, now: { now })
    await publisher.refreshNow()
    let published = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(published.items.count, 2)
    cards.append(MediaInfo(tmdb_id: 30, source: "themoviedb", title: "新片", type: "电影",
      poster_path: "https://images.local/30.jpg"))
    now += TopShelfSnapshot.freshness
    await stub.respond("/media/30", status: 401)
    await stub.respond("/user/current", status: 503)
    await publisher.refreshNow()
    XCTAssertEqual(publisher.status, .failed("顶层推荐更新失败"))
    XCTAssertEqual(try store.loadState()?.snapshot, published)
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
    await stub.respond("/media/30", status: 503)
    await publisher.refreshNow()
    XCTAssertEqual(publisher.status, .ready)
    let items = try XCTUnwrap(store.loadState()?.snapshot?.items)
    XCTAssertEqual(items.map(\.needsImageRetry), [nil, nil, true])
  }

  func testStreamCannotReplayForUnchangedOrUnrelatedCookie() async throws {
    for header in [nil, "proxy=other; Path=/", resourceCookie("old") + "; Path=/api/v1",
      resourceCookie("new") + "; Path=/different"] {
      await configure()
      await stub.setResourceCookie(resourceCookie("old"))
      let manager = launch()
      _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
      await stub.respond("/search/title/stream", status: 401)
      await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
        headers: header.map { ["Set-Cookie": $0] } ?? [:])
      do {
        for try await _ in manager.current.searchTitleStream(keyword: "电影", sites: nil) { XCTFail() }
        XCTFail("未取得可用的新资源令牌")
      } catch APIError.unauthorized {}
      let searches = await count("/search/title/stream")
      let probes = await count("/user/current")
      XCTAssertEqual(searches, 1)
      XCTAssertEqual(probes, 1)
      XCTAssertTrue(manager.current.isLoggedIn)
    }
  }

  func testPageImageSubscribersJoiningAcrossRenewalShareBothDownloads() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let path = "/system/img/0"
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + path + "?imgurl=" + UUID().uuidString))
    let source = api.imageSource(for: url)
    let options = api.imageOptions(for: url)
    defer { ImageCache.default.removeImage(forKey: source.cacheKey) }
    await stub.respond(path, status: 401)
    await stub.holdNext(path)
    let request = Task { try await KingfisherManager.shared.retrieveImage(with: source, options: options) }
    await stub.waitForRequest(path: "/api/v1" + path)
    let original = await stub.header(named: "Cookie", forPath: "/api/v1" + path)
    XCTAssertEqual(original, resourceCookie("old"))
    await stub.setResourceCookie(resourceCookie("new"))
    _ = try await manager.reloginStoredSession()
    // 第二个订阅者拿到新选项，但加入的是使用旧 Cookie 的底层任务。
    let joined = Task {
      try await KingfisherManager.shared.retrieveImage(with: source, options: api.imageOptions(for: url))
    }
    try await waitForState { api.imageRedirectCoordinator.bindingsForTesting == 2 }
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    await stub.resumeHeld(holdingNext: path)
    try await waitForState { api.imageRedirectCoordinator.bindingsForTesting == 4 }
    await stub.resumeHeld()
    for read in [request, joined] {
      let result = try await read.value
      XCTAssertGreaterThan(result.image.size.width, 0)
    }
    let updated = await stub.header(named: "Cookie", forPath: "/api/v1" + path)
    XCTAssertEqual(updated, resourceCookie("new"))
    let probes = await count("/user/current")
    let downloads = await count(path)
    XCTAssertEqual(probes, 0)
    XCTAssertEqual(downloads, 2)
  }

  func testPublicImageOnMoviePilotHostReturns401WithoutCredentialsOrRecovery() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let path = "/public/poster.jpg"
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + path))
    XCTAssertNotNil(api.requestCookieVault.cookieHeader(for: url))
    XCTAssertNil(api.imageDownloader(for: url))
    await stub.respond(path, status: 401)
    do {
      _ = try await api.fetchTopShelfImageResource(at: url)
      XCTFail("公开图片被拒时应返回原始状态码")
    } catch TopShelfImageError.httpStatus(401) {}
    let authorization = await stub.header(named: "Authorization", forPath: url.path)
    let cookie = await stub.header(named: "Cookie", forPath: url.path)
    XCTAssertNil(authorization)
    XCTAssertNil(cookie)
    let downloads = await count(path)
    let probes = await count("/user/current")
    let logins = await count("/login/access-token")
    XCTAssertEqual(downloads, 1)
    XCTAssertEqual(probes, 0)
    XCTAssertEqual(logins, 1, "只允许初始登录")
  }

  func testPageImageForbiddenAndRepeatedUnauthorizedStopAtTheirOwnLimits() async throws {
    for status in [403, 401] {
      let manager = try await login()
      let api = manager.current
      let path = "/system/img/0"
      let url = try XCTUnwrap(URL(string: server + "/api/v1" + path + "?imgurl=" + UUID().uuidString))
      await stub.respond(path, status: status)
      await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
        headers: ["Set-Cookie": resourceCookie("new") + "; Path=/"])
      do {
        _ = try await KingfisherManager.shared.retrieveImage(
          with: api.imageSource(for: url), options: api.imageOptions(for: url))
        XCTFail("仍被拒绝的图片不能加载成功")
      } catch KingfisherError.responseError(.invalidHTTPStatusCode(let response)) {
        XCTAssertEqual(response.statusCode, status)
      }
      let probes = await count("/user/current")
      let downloads = await count(path)
      XCTAssertEqual(probes, status == 403 ? 0 : 1)
      XCTAssertEqual(downloads, status == 403 ? 1 : 2)
    }
  }

  func testImageCancelledDuringRenewalNeverStartsSecondDownload() async throws {
    let manager = try await login()
    let api = manager.current
    let path = "/system/img/1"
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + path + "?imgurl=" + UUID().uuidString))
    await stub.respond(path, status: 401)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("new") + "; Path=/"])
    await stub.holdNext("/user/current")
    let image = Task {
      try await KingfisherManager.shared.retrieveImage(with: api.imageSource(for: url), options: api.imageOptions(for: url))
    }
    await stub.waitForRequest(path: "/api/v1/user/current")
    let joined = Task { await api.verifyAccount(.tabChange) }
    await waitForRecoveryCallers(2, on: api)
    image.cancel()
    await stub.resumeHeld()
    _ = await image.result
    await joined.value
    let images = await count(path)
    XCTAssertEqual(images, 1)
    XCTAssertTrue(api.sessionCookies.contains { $0.value.hasSuffix(".new") })
  }

  func testImageWarmRejectionDoesNotTriggerRecoveryOrSuppressPageDownload() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.useImageCache = true
    let configuration = MPImageWarmer.makeConfiguration()
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    let warmer = MPImageWarmer(apiService: api, configuration: configuration)
    defer { warmer.tearDown() }
    let path = "/system/cache/image"
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + path + "?url=" + UUID().uuidString))
    await stub.respond(path, status: 401)
    let handle = await warmer.warm(url)
    XCTAssertNotNil(handle)
    await stub.waitForRequest(path: "/api/v1" + path)
    try await waitForState { warmer.activeRequestCount == 0 }
    XCTAssertEqual(warmer.cachedURLCount, 0)
    let cookie = await stub.header(named: "Cookie", forPath: "/api/v1" + path)
    XCTAssertEqual(cookie, resourceCookie("old"))
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 0)
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    let source = api.imageSource(for: url)
    defer { ImageCache.default.removeImage(forKey: source.cacheKey) }
    let result = try await KingfisherManager.shared.retrieveImage(with: source, options: api.imageOptions(for: url))
    XCTAssertGreaterThan(result.image.size.width, 0)
    let images = await count(path)
    XCTAssertEqual(images, 2)
  }

  func testReplayedUserSettingsMergeOntoRenewedBaseWithoutRestartingFetch() async throws {
    let manager = try await login()
    let api = manager.current
    await expireBearer()
    await stub.respond("/system/global/user", status: 401)
    await stub.holdNext("/user/current")
    let settings = Task { try await api.fetchSettings(reusingStartup: true) }
    await stub.waitForRequest(path: "/api/v1/user/current")
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.6"}"#)
    await stub.respond("/system/global/user", json: #"{"USER_UNIQUE_ID":"current","BACKEND_VERSION":"v2.0.0"}"#)
    await stub.resumeHeld()
    let merged = try await settings.value
    XCTAssertEqual(merged.BACKEND_VERSION, "v3.3.6")
    XCTAssertEqual(merged.USER_UNIQUE_ID, "current")
    XCTAssertEqual(api.settings?.USER_UNIQUE_ID, "current")
    let basic = await count("/system/global")
    let profiles = await count("/system/global/user")
    XCTAssertEqual(basic, 2)
    XCTAssertEqual(profiles, 2)
  }

  func testLogoutBeforeSupersededSubscriptionReadResumesHidesRebuildSignal() async throws {
    let manager = try await login()
    let api = manager.current
    await stub.respond("/subscribe", json: "[]")
    await stub.holdNext("/subscribe")
    let original = Task { try await api.fetchSubscriptions() }
    await stub.waitForRequest(path: "/api/v1/subscribe")

    // 强刷取代仍在等待响应的读取。强刷完成换票和重建后，原等待者才沿取代链接收结果。
    await expireBearer()
    await stub.respond("/subscribe", status: 401)
    await stub.setHoldLoginResponses(true)
    let refresh = Task { try await api.fetchSubscriptions(forceRefresh: true) }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    await stub.respond("/subscribe", json: #"[{"id":12,"name":"新订阅","type":"电影"}]"#)
    await stub.releaseLoginResponses()
    let result = await refresh.result
    manager.logout()
    await stub.resumeHeld()

    XCTAssertEqual(try result.get().first?.id, 12)
    do {
      _ = try await original.value
      XCTFail("登出后不能交付旧订阅")
    } catch is CancellationError {}
    let reads = await count("/subscribe")
    XCTAssertEqual(reads, 3)
  }

  func testCoalescedSubscriptionRebuildDoesNotReenterRecoveryOnSecondChallenge() async throws {
    let manager = try await login()
    let api = manager.current
    await expireBearer()
    await stub.respond("/subscribe", status: 401, json: #"{"detail":"订阅请求被拒"}"#)
    await stub.holdNext("/user/current")
    let first = Task { try await api.fetchSubscriptions() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    let second = Task { try await api.fetchSubscriptions() }
    await stub.resumeHeld()
    for read in [first, second] {
      do {
        _ = try await read.value
        XCTFail()
      } catch APIError.authenticationChallenge(401, let message) {
        XCTAssertEqual(message, "订阅请求被拒")
      }
    }
    let calls = await stub.calls(under: "/subscribe")
    let probes = await count("/user/current")
    let token = await stub.header(named: "Authorization", forPath: "/api/v1/subscribe")
    XCTAssertEqual(calls, ["GET /api/v1/subscribe", "GET /api/v1/subscribe"])
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(token, "Bearer rotated")
  }

  func testLateReadAndMutationChallengesUseAlreadyCommittedCredentialWithoutNewProbe() async throws {
    for write in [false, true] {
      let manager = try await login()
      let api = manager.current
      let path = write ? "/system/runscheduler" : "/dashboard/storage"
      await stub.respond(path, status: 401)
      await stub.holdNext(path)
      let request = Task {
        if write {
          _ = try await api.runDownloadTransfer()
          XCTFail("不能将已被拒绝的写入当作成功")
        } else {
          let value = try await api.fetchStorage()
          XCTAssertEqual(value.used_storage, 51)
        }
      }
      await stub.waitForRequest(path: "/api/v1" + path)
      await expireBearer()
      _ = try await manager.reloginStoredSession()
      await stub.respond(path, json: #"{"success":true,"total_storage":100,"used_storage":51}"#)
      await stub.resumeHeld()
      do {
        try await request.value
        XCTAssertFalse(write)
      } catch APIError.writeNotSent {
        XCTAssertTrue(write)
      }
      let calls = await count(path)
      let probes = await count("/user/current")
      XCTAssertEqual(calls, write ? 1 : 2)
      XCTAssertEqual(probes, 0)
      XCTAssertTrue(manager.current === api)
    }
  }


  // MARK: - 写入反馈、业务 403 与闲置探测

  /// 写入收到认证拒绝时业务没有处理它。换票成功后不重发，告诉用户再操作一次。
  func testAuthenticationRejectedWriteReportsNotSentAfterRenewal() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/subscribe/13", status: 401)
    await stub.respond(
      "/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#, headers: ["WWW-Authenticate": "Bearer"])
    do {
      _ = try await api.deleteSubscription(id: 13)
      XCTFail("认证被拒的写入不能当成成功")
    } catch APIError.writeNotSent {
      XCTAssertEqual(APIError.WriteFailure(APIError.writeNotSent), .notSent)
      XCTAssertEqual(
        APIError.failureText(APIError.writeNotSent, fallback: "失败"), "登录已自动恢复，这次操作没有执行，请再操作一次")
    }
    XCTAssertTrue(api.isValid)
    XCTAssertEqual(api.token, "fresh-token")
    let logins = await count("/login/access-token")
    XCTAssertEqual(logins, 2)
    let writes = await stub.calls(under: "/subscribe/13")
    XCTAssertEqual(writes, ["DELETE /api/v1/subscribe/13"])
  }

  /// 认证被拒后探测暂时失败，同样能确定写入没有执行，提示按失败原因区分。
  func testAuthenticationRejectedWriteWithUnavailableProbeIsNotExecuted() async throws {
    for (status, expected) in [(503, "服务器暂时不可用，这次操作没有执行，请稍后再试"), (-1, "服务器暂时没有响应，这次操作没有执行，请稍后再试")] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      await stub.respond("/subscribe/13", status: 401)
      await stub.respond("/user/current", status: status)
      do {
        _ = try await api.deleteSubscription(id: 13)
        XCTFail("探测失败时写入不能当成成功")
      } catch {
        XCTAssertEqual(APIError.WriteFailure(error), .notSent)
        XCTAssertEqual(APIError.failureText(error, fallback: "失败"), expected)
      }
      let logins = await count("/login/access-token")
      XCTAssertEqual(logins, 1)
      let writes = await stub.calls(under: "/subscribe/13")
      XCTAssertEqual(writes, ["DELETE /api/v1/subscribe/13"])
    }
  }

  /// v3 的 403 直接返回原因，不探测、不重登。只有用户请求的功能权限拒绝才在后台刷新一次权限。
  func testV3ForbiddenSkipsProbeAndOnlyUserFeatureDenialRefreshesPermissions() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    let initialProbes = await count("/user/current")

    await stub.respond("/subscribe/13", status: 403, json: #"{"detail":"无权删除该订阅"}"#)
    do {
      _ = try await api.deleteSubscription(id: 13)
      XCTFail("业务拒绝应返回错误")
    } catch APIError.confirmedForbidden(403, let message) {
      XCTAssertEqual(message, "无权删除该订阅")
    }
    await stub.respond("/subscribe/13", status: 403, json: #"{"detail":"用户权限不足"}"#)
    do {
      _ = try await SessionOperation.$isBackground.withValue(true) { try await api.deleteSubscription(id: 13) }
      XCTFail("后台请求同样返回拒绝")
    } catch APIError.confirmedForbidden(403, let message) {
      XCTAssertEqual(message, "用户权限不足")
    }
    for _ in 0..<5 { await Task.yield() }
    var probes = await count("/user/current")
    XCTAssertEqual(probes, initialProbes, "普通业务拒绝和后台请求都不探测、不刷新权限")

    // 刷新后权限不变：只提示没有权限，30 秒内再遇拒绝不重复刷新。
    for _ in 0..<2 {
      do {
        _ = try await api.deleteSubscription(id: 13)
        XCTFail("功能权限拒绝应返回错误")
      } catch APIError.confirmedForbidden(403, let message) {
        XCTAssertEqual(message, "用户权限不足")
      }
    }
    await stub.waitForRequest(path: "/api/v1/user/current", count: initialProbes + 1)
    for _ in 0..<5 { await Task.yield() }
    probes = await count("/user/current")
    XCTAssertEqual(probes, initialProbes + 1)
    XCTAssertTrue(api.isValid)
    let logins = await count("/login/access-token")
    XCTAssertEqual(logins, 1)

    // 撤掉订阅权限后，刷新后按权限变化换人，入口随新实例消失。
    let revoked = manager.current
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":false,"manage":true}}"#)
    revoked.resetPermissionRefreshThrottleForTesting()
    do {
      _ = try await revoked.deleteSubscription(id: 13)
      XCTFail("功能权限拒绝应返回错误")
    } catch is APIError {}
    try await waitForState { !revoked.isValid }
    XCTAssertFalse(manager.current.accessPolicy.canSubscribe)
  }

  func testFeatureDenialUsesAllMessagesForBothBearerAndStream() async throws {
    for stream in [false, true] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      let path = stream ? "/search/title/stream" : "/dashboard/storage"
      func read() async throws {
        do {
          if stream {
            for try await _ in api.searchTitleStream(keyword: "电影", sites: nil) { XCTFail() }
          } else {
            _ = try await api.fetchStorage()
          }
          XCTFail("功能权限拒绝必须返回给原请求")
        } catch APIError.confirmedForbidden(403, let reason) {
          XCTAssertEqual(reason, stream ? "没有权限" : "拒绝访问")
        }
      }

      let initial = await count("/user/current")
      await stub.respond(path, status: 403, json: #"{"message_i18n":"拒绝访问","detail":"无权访问该记录"}"#)
      try await read()
      let denial = #"{"message_i18n":"拒绝访问","detail":"Insufficient user permissions"}"#
      await stub.respond(path, status: 403, json: denial)
      try await SessionOperation.$isBackground.withValue(true) { try await read() }
      await Task.yield()
      let background = await count("/user/current")
      XCTAssertEqual(background, initial)

      try await read()
      await stub.waitForRequest(path: "/api/v1/user/current", count: initial + 1)
      try await waitForState { !api.authRecovery.isRecovering }
      try await read()
      let refreshed = await count("/user/current")
      let attempts = await count(path)
      let logins = await count("/login/access-token")
      XCTAssertEqual(refreshed, initial + 1)
      XCTAssertEqual(attempts, 4)
      XCTAssertEqual(logins, 1)
    }
  }

  func testOnlySuccessfulBusinessResponsesResetIdleTime() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authRecovery.noteAuthenticated()
    let initial = await count("/user/current")
    for body in [#"{"success":false,"message":"操作失败"}"#, "<html>", "[{"] {
      now += 601
      await stub.respond("/dashboard/storage", json: body)
      _ = try? await api.fetchStorage()
      XCTAssertTrue(api.authRecovery.isIdle, body)
      _ = try await api.deleteSubscription(id: 12)
    }
    let probes = await count("/user/current")
    XCTAssertEqual(probes, initial + 3)

    now += 601
    await stub.respond("/dashboard/storage", json: #"{"total_storage":100,"used_storage":20}"#)
    _ = try await SessionOperation.$isBackground.withValue(true) { try await api.fetchStorage() }
    _ = try await api.deleteSubscription(id: 12)
    let after = await count("/user/current")
    XCTAssertEqual(after, probes, "成功的后台认证请求同样证明最近登录有效")
  }

  func testIdleWriteProbesUserEvenWithUnconfirmedVersion() async throws {
    await configure()
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"dev"}"#)
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    XCTAssertTrue(api.session.canMaintainAccount)
    XCTAssertNil(api.backendVersion.confirmed)
    api.authRecovery.nowForTesting = { Date().addingTimeInterval(601) }
    let before = await count("/user/current")
    _ = try await api.deleteSubscription(id: 12)
    let after = await count("/user/current")
    let writes = await count("/subscribe/12")
    XCTAssertEqual(after, before + 1)
    XCTAssertEqual(writes, 1)

    // 依赖版本的操作也只补查一次，仍不明确就不发出搜索。
    api.authRecovery.nowForTesting = { Date().addingTimeInterval(1202) }
    let lookups = await count("/system/global")
    do {
      _ = try await api.searchSubscription(id: 12)
      XCTFail("版本未确认时不能提交搜索")
    } catch APIError.backendVersionUnavailable {}
    let probes = await count("/user/current")
    let finalLookups = await count("/system/global")
    let searches = await count("/subscribe/search/12")
    XCTAssertEqual(probes, after + 1)
    XCTAssertEqual(finalLookups, lookups + 1)
    XCTAssertEqual(searches, 0)
  }

  func testIdleProbeRedirectStopsWriteUntilConfigurationRecovers() async throws {
    let manager = try await login()
    let api = manager.current
    api.authRecovery.nowForTesting = { Date().addingTimeInterval(601) }
    await stub.respond("/user/current", status: 303)
    do {
      _ = try await api.deleteSubscription(id: 12)
      XCTFail("配置异常时不应发出删除")
    } catch {
      XCTAssertEqual(APIError.WriteFailure(error), .notSent)
      XCTAssertTrue(APIError.failureText(error, fallback: "").contains("跳转"))
    }
    let blocked = await count("/subscribe/12")
    XCTAssertEqual(blocked, 0)
    XCTAssertTrue(api.session.canMaintainAccount)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await api.deleteSubscription(id: 12)
    let sent = await count("/subscribe/12")
    XCTAssertEqual(sent, 1)
  }

  func testCompatibleEmptyDownloadReceiptCountsAsActivityOnlyForThoseActions() async throws {
    let manager = try await login()
    let api = manager.current
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authRecovery.noteAuthenticated()
    now += 590
    await stub.respond("/download/stop/123", json: "")
    let action = try await api.stopDownload(clientName: "A", hash: "123")
    XCTAssertTrue(action.success)
    now += 11
    XCTAssertFalse(api.authRecovery.isIdle)
    now += 590
    await stub.respond("/dashboard/storage", json: "")
    _ = try? await api.fetchStorage()
    XCTAssertTrue(api.authRecovery.isIdle)
  }

  func testUserChallengeResumesBlockedProbeWithoutReplayingWrite() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    await stub.respond("/user/current", status: 303)
    await api.verifyAccount(.foreground)
    let before = await count("/user/current")
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/dashboard/storage", status: 401)
    _ = try? await SessionOperation.$isBackground.withValue(true) { try await api.fetchStorage() }
    let background = await count("/user/current")
    XCTAssertEqual(background, before)

    await stub.respond("/subscribe/12", status: 401)
    do {
      _ = try await api.deleteSubscription(id: 12)
      XCTFail("已被拒绝的写入不能自动重发")
    } catch APIError.writeNotSent {}
    let after = await count("/user/current")
    let writes = await count("/subscribe/12")
    XCTAssertEqual(after, before + 1)
    XCTAssertEqual(writes, 1)
  }

  /// 闲置超过 10 分钟的第一次用户写入先确认登录。自动写入和临时失败不拦。
  func testIdleUserWriteConfirmsLoginBeforeSending() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authRecovery.noteAuthenticated()
    func probes() async -> Int { await count("/user/current") }
    func writes() async -> Int { await count("/subscribe/12") }

    now += 599
    var before = await probes()
    _ = try await api.deleteSubscription(id: 12)
    var after = await probes()
    XCTAssertEqual(after, before, "闲置不到 10 分钟不探测")

    // 令牌已在闲置期间失效：先探测，再重新登录，然后只发送一次。
    now += 601
    await stub.respond(
      "/user/current", status: 401, json: #"{"detail":"token校验不通过"}"#, headers: ["WWW-Authenticate": "Bearer"])
    _ = try await api.deleteSubscription(id: 12)
    let paths = await stub.requestPaths()
    let login = try XCTUnwrap(paths.lastIndex(of: "/api/v1/login/access-token"))
    let probe = try XCTUnwrap(paths.lastIndex(of: "/api/v1/user/current"))
    let write = try XCTUnwrap(paths.lastIndex(of: "/api/v1/subscribe/12"))
    XCTAssertLessThan(probe, login)
    XCTAssertLessThan(login, write)
    var sent = await writes()
    XCTAssertEqual(sent, 2)
    XCTAssertTrue(api.isValid)
    XCTAssertEqual(api.token, "fresh-token")

    // 探测超时照常发送。
    now += 601
    await stub.respond("/user/current", status: -1)
    before = await probes()
    _ = try await api.deleteSubscription(id: 12)
    after = await probes()
    XCTAssertEqual(after, before + 1)
    sent = await writes()
    XCTAssertEqual(sent, 3)

    // 自动写入不探测。
    now += 601
    before = await probes()
    _ = try await SessionOperation.$isBackground.withValue(true) { try await api.deleteSubscription(id: 12) }
    after = await probes()
    XCTAssertEqual(after, before)
    sent = await writes()
    XCTAssertEqual(sent, 4)
    let logins = await count("/login/access-token")
    XCTAssertEqual(logins, 2)
  }

  /// 闲置期间列表里的编号可能已换成另一条订阅。确认登录后按原编号重读，不能删掉复用编号的记录。
  /// 核对没通过时，闲置计时虽已重置，页面上的旧记录再删仍要重读。换成服务器上的记录并核对通过后，不再多读。
  func testIdleSubscriptionWriteKeepsRecheckingStaleTargetUntilVerified() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authRecovery.noteAuthenticated()
    let list = SubscriptionsViewModel(apiService: api)
    let stale = Subscribe(id: 12, name: "原电影", type: "电影", tmdbid: 1)
    list.movieSubscriptions = [stale]
    let read = "GET /api/v1/subscribe/12"
    let delete = "DELETE /api/v1/subscribe/12"

    now += 601
    await stub.respond("/subscribe/12", json: #"{"id":12,"type":"电影","tmdbid":2,"success":true}"#)
    for attempt in 1...2 {
      do {
        _ = try await list.deleteSubscribe(subscribe: stale)
        XCTFail("编号已被另一条订阅复用，第 \(attempt) 次也不能删除")
      } catch {
        let text = APIError.failureText(error, fallback: SubscriptionCancelConfirmation.failureMessage)
        XCTAssertTrue(text.contains("订阅已变化"), text)
      }
      XCTAssertFalse(api.authRecovery.isIdle)
    }
    var calls = await stub.calls(under: "/subscribe/12")
    XCTAssertEqual(calls, [read, read])

    let current = Subscribe(id: 12, name: "新电影", type: "电影", tmdbid: 2)
    list.movieSubscriptions = [current]
    let deleted = try await list.deleteSubscribe(subscribe: current)
    XCTAssertTrue(deleted)
    calls = await stub.calls(under: "/subscribe/12")
    XCTAssertEqual(calls, [read, read, read, delete])

    list.movieSubscriptions = [current]
    _ = try await list.deleteSubscribe(subscribe: current)
    calls = await stub.calls(under: "/subscribe/12")
    XCTAssertEqual(calls, [read, read, read, delete, delete], "核对通过且未闲置时不再重读")
  }

  /// 等待的换票失败来自登录接口，字幕下载还没发出，回执必须记成未发送并保留原说明。
  func testSubtitleDownloadWaitingForFailedRenewalIsNotSent() async throws {
    let failures: [(Int, String, String)] = [
      (404, #"{"detail":"登录接口不存在"}"#, "登录接口不存在"),
      (200, #"{"success":false,"message":"登录服务维护中"}"#, ""),
      (200, #"{"unexpected":true}"#, ""),
    ]
    for (status, json, message) in failures {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      await stub.setHoldLoginResponses(true)
      if status == 200 {
        await stub.respond("/login/access-token", json: json)
      } else {
        await stub.setLoginFailure(statusCode: status, json: json)
      }
      let renewal = Task { try await manager.reloginStoredSession() }
      await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
      let model = SubtitleDownloadViewModel(
        subtitle: SubtitleInfo(title: "字幕", enclosure: "https://sub.example/a.zip"),
        request: SubtitleSearchRequest(kind: .title(keyword: "搜索"), sites: nil, displayTitle: "搜索", mediaInfo: nil),
        apiService: api)
      model.mediaId = "550"
      let submission = try XCTUnwrap(model.submit())
      for _ in 0..<5 { await Task.yield() }
      await stub.releaseLoginResponses()
      _ = await renewal.result
      await submission.value
      XCTAssertEqual(model.remoteExchange, .failed(.notSent), "登录 HTTP \(status)")
      if !message.isEmpty { XCTAssertEqual(model.statusMessage, message) }
      let writes = await count("/download/subtitle")
      XCTAssertEqual(writes, 0)
    }
  }

  /// 换账号后同一完整图片地址直接命中共享内存与磁盘缓存，不再下载；接口缓存与下载器、Cookie 仍按会话隔离。
  func testProtectedImageCacheIsSharedAcrossAccountsWhileAPICacheStaysIsolated() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("account-a"))
    let manager = launch()
    _ = try await manager.login(username: "account-a", password: "secret", serverURL: server)
    let apiA = manager.current
    let path = "/system/img/0"
    let url = try XCTUnwrap(
      URL(string: server + "/api/v1" + path + "?imgurl=https://img.local/shared.jpg&nonce=" + UUID().uuidString)
    )
    let sourceA = apiA.imageSource(for: url)
    defer { ImageCache.default.removeImage(forKey: sourceA.cacheKey) }

    await stub.respond("/subscribe", json: #"[{"id":12,"name":"账号A订阅","type":"电影","tmdbid":10}]"#)
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    let subsA = try await apiA.fetchSubscriptions()
    XCTAssertEqual(subsA.map(\.id), [12])
    let loadedA = try await KingfisherManager.shared.retrieveImage(
      with: sourceA, options: apiA.imageOptions(for: url) + [.waitForCache]
    )
    XCTAssertEqual(loadedA.cacheType, .none)
    var downloads = await count(path)
    var subscribeRequests = await count("/subscribe")
    XCTAssertEqual(downloads, 1)
    XCTAssertEqual(subscribeRequests, 1)

    await owner(b)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"token-b","token_type":"bearer","user_id":2,"user_name":"account-b","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("account-b") + "; Path=/api/v1; HttpOnly"]
    )
    await stub.respond(
      "/user/current",
      json: #"{"id":2,"name":"account-b","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
    )
    await stub.respond("/subscribe", json: #"[{"id":99,"name":"账号B订阅","type":"电影","tmdbid":20}]"#)
    _ = try await manager.login(username: "account-b", password: "secret", serverURL: server)
    let apiB = manager.current
    XCTAssertFalse(apiB === apiA)
    XCTAssertNotEqual(apiB.session.imageNamespace, apiA.session.imageNamespace)
    XCTAssertTrue(apiB.imageDownloader(for: url) !== apiA.imageDownloader(for: url))
    XCTAssertEqual(apiB.imageSource(for: url).cacheKey, url.absoluteString)
    XCTAssertNil(
      apiA.imageRequestModifier(for: url)?.modified(for: URLRequest(url: url))?.value(forHTTPHeaderField: "Cookie")
    )
    XCTAssertEqual(
      apiB.imageRequestModifier(for: url)?.modified(for: URLRequest(url: url))?.value(forHTTPHeaderField: "Cookie"),
      resourceCookie("account-b")
    )

    let memoryHit = try await KingfisherManager.shared.retrieveImage(
      with: apiB.imageSource(for: url), options: apiB.imageOptions(for: url)
    )
    XCTAssertEqual(memoryHit.cacheType, .memory)
    try await ImageCache.default.removeImage(forKey: sourceA.cacheKey, fromDisk: false)
    let diskHit = try await KingfisherManager.shared.retrieveImage(
      with: apiB.imageSource(for: url), options: apiB.imageOptions(for: url)
    )
    XCTAssertEqual(diskHit.cacheType, .disk)
    downloads = await count(path)
    XCTAssertEqual(downloads, 1, "跨账号同一图片地址不得重新下载")

    let subsB = try await apiB.fetchSubscriptions()
    XCTAssertEqual(subsB.map(\.id), [99], "接口缓存不能跨账号复用")
    subscribeRequests = await count("/subscribe")
    XCTAssertEqual(subscribeRequests, 2)
  }

  /// 查询参数或嵌入令牌不同的受保护图片地址分别缓存，不得误命中。
  func testProtectedImageCacheDistinguishesQueryParametersAndEmbeddedTokens() async throws {
    let manager = try await login()
    let api = manager.current
    let path = "/system/img/0"
    let nonce = UUID().uuidString
    let urlTokenA = try XCTUnwrap(
      api.getMediaServerPosterImageURL(
        image: "https://plex.local/library/metadata/1/thumb?X-Plex-Token=token-a&nonce=\(nonce)",
        useCookies: false
      )
    )
    let urlTokenB = try XCTUnwrap(
      api.getMediaServerPosterImageURL(
        image: "https://plex.local/library/metadata/1/thumb?X-Plex-Token=token-b&nonce=\(nonce)",
        useCookies: false
      )
    )
    let urlExtraParam = try XCTUnwrap(
      api.getMediaServerPosterImageURL(
        image: "https://plex.local/library/metadata/1/thumb?X-Plex-Token=token-a&nonce=\(nonce)",
        useCookies: true
      )
    )
    XCTAssertTrue(api.isProtectedImageURL(urlTokenA))
    XCTAssertTrue(urlTokenA.absoluteString.contains("X-Plex-Token%3Dtoken-a"))
    XCTAssertTrue(urlTokenB.absoluteString.contains("X-Plex-Token%3Dtoken-b"))
    XCTAssertTrue(urlExtraParam.absoluteString.contains("use_cookies=true"))
    let sourceA = api.imageSource(for: urlTokenA)
    let sourceB = api.imageSource(for: urlTokenB)
    let sourceExtra = api.imageSource(for: urlExtraParam)
    defer {
      ImageCache.default.removeImage(forKey: sourceA.cacheKey)
      ImageCache.default.removeImage(forKey: sourceB.cacheKey)
      ImageCache.default.removeImage(forKey: sourceExtra.cacheKey)
    }

    XCTAssertEqual(sourceA.cacheKey, urlTokenA.absoluteString)
    XCTAssertEqual(sourceB.cacheKey, urlTokenB.absoluteString)
    XCTAssertEqual(sourceExtra.cacheKey, urlExtraParam.absoluteString)
    XCTAssertEqual(Set([sourceA.cacheKey, sourceB.cacheKey, sourceExtra.cacheKey]).count, 3)

    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    _ = try await KingfisherManager.shared.retrieveImage(
      with: sourceA, options: api.imageOptions(for: urlTokenA) + [.waitForCache]
    )
    var downloads = await count(path)
    XCTAssertEqual(downloads, 1)

    for (otherURL, otherSource) in [(urlTokenB, sourceB), (urlExtraParam, sourceExtra)] {
      do {
        _ = try await KingfisherManager.shared.retrieveImage(
          with: otherSource, options: api.imageOptions(for: otherURL) + [.onlyFromCache]
        )
        XCTFail("查询参数或令牌不同的图片不应命中旧缓存：\(otherURL.absoluteString)")
      } catch {}
    }

    let loadedB = try await KingfisherManager.shared.retrieveImage(
      with: sourceB, options: api.imageOptions(for: urlTokenB) + [.waitForCache]
    )
    XCTAssertEqual(loadedB.cacheType, .none)
    downloads = await count(path)
    XCTAssertEqual(downloads, 2)
  }

  /// 权限指纹变化重建会话实例后，已下载的受保护图片继续命中缓存，不再重新下载。
  func testPermissionFingerprintChangeReusesDownloadedProtectedImageWithoutRedownloading() async throws {
    let manager = try await login()
    let apiBefore = manager.current
    let path = "/system/img/0"
    let url = try XCTUnwrap(
      URL(string: server + "/api/v1" + path + "?imgurl=https://img.local/perm.jpg&nonce=" + UUID().uuidString)
    )
    let sourceBefore = apiBefore.imageSource(for: url)
    let downloaderBefore = try XCTUnwrap(apiBefore.imageDownloader(for: url))
    defer { ImageCache.default.removeImage(forKey: sourceBefore.cacheKey) }

    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    let first = try await KingfisherManager.shared.retrieveImage(
      with: sourceBefore, options: apiBefore.imageOptions(for: url) + [.waitForCache]
    )
    XCTAssertEqual(first.cacheType, .none)
    var downloads = await count(path)
    XCTAssertEqual(downloads, 1)

    await stub.respond(
      "/user/current",
      json: #"{"id":1,"name":"test-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true,"features":{"discovery.explore":false}}}"#
    )
    await apiBefore.refreshCurrentUserForStartup()
    let apiAfter = manager.current
    XCTAssertFalse(apiAfter === apiBefore)
    XCTAssertNotEqual(apiAfter.session.imageNamespace, apiBefore.session.imageNamespace)
    XCTAssertTrue(apiAfter.imageDownloader(for: url) !== downloaderBefore)
    XCTAssertFalse(apiAfter.accessPolicy.canViewDetails)

    try await ImageCache.default.removeImage(forKey: sourceBefore.cacheKey, fromDisk: false)
    let cached = try await KingfisherManager.shared.retrieveImage(
      with: apiAfter.imageSource(for: url), options: apiAfter.imageOptions(for: url)
    )
    XCTAssertEqual(cached.cacheType, .disk)
    downloads = await count(path)
    XCTAssertEqual(downloads, 1, "权限指纹变化后已下载图片不应重新下载")
  }
}

extension SessionAccountOwnershipTests {
  func testPlaybackCookieKeeperFollowsOnlyCurrentSessionAndMatchingResource() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let scope = PlaybackScope(apiService: api)
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream?itemid=42&server=mp"))
    let old = api.requestCookieVault
    var headers: [[String: String]] = []
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: scope, url: url) { headers.append($0) })
    defer { keeper.stop() }
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("old"))
    XCTAssertNil(MoviePilotResourceCookieKeeper(scope: scope, url: url.deletingLastPathComponent()) { _ in XCTFail() })
    let external = try XCTUnwrap(URL(string: "https://other/api/v1/mediaserver/stream"))
    XCTAssertNil(MoviePilotResourceCookieKeeper(scope: scope, url: external) { _ in XCTFail() })
    func issue(_ value: String, path: String = "/api/v1", to vault: ResourceCookieVault) throws {
      let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Set-Cookie": value + "; Path=" + path + "; HttpOnly"]))
      vault.update(from: response, for: url)
    }
    try issue(resourceCookie("other"), path: "/api/v1/another", to: old)
    try issue("front=proxy", to: old)
    try await waitForState { keeper.headers["Cookie"]?.contains("front=proxy") == true }
    XCTAssertTrue(keeper.requestCookieVault === old)
    XCTAssertFalse(keeper.needsRenewal)
    XCTAssertTrue(headers.isEmpty)
    let late = try XCTUnwrap(keeper.refused(401, forCurrentHeaders: false))
    try issue(resourceCookie("same-bearer"), to: old)
    try await late.value()
    XCTAssertEqual(headers.count, 1, "迟到的 401 结束前要先把新头交给读取器")
    XCTAssertTrue(headers.last?["Cookie"]?.contains("front=proxy") == true)
    XCTAssertTrue(headers.last?["Cookie"]?.contains(self.resourceCookie("same-bearer")) == true)
    await stub.setResourceCookie(resourceCookie("new"))
    _ = try await manager.reloginStoredSession()
    try await waitForState { keeper.headers["Cookie"]?.contains(self.resourceCookie("new")) == true }
    XCTAssertFalse(old === api.requestCookieVault)
    let updates = headers.count
    try issue(resourceCookie("late"), to: old)
    keeper.stop()
    try issue(resourceCookie("stopped"), to: api.requestCookieVault)
    await Task.yield()
    XCTAssertEqual(headers.count, updates)
    let requests = await count("/user/current")
    XCTAssertEqual(requests, 0)
  }

  func testPlaybackProxy401AfterBackgroundBudgetExhaustionRenewsWithoutLogin() async throws {
    let manager = try await login()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = []
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    await stub.respond("/dashboard/storage", status: 401)
    await stub.respond("/user/current", status: 503)
    for _ in 0..<5 { _ = try? await api.fetchStorage() }
    now.addTimeInterval(11)
    _ = try? await api.authRecovery.run(.backgroundChallenge)
    let paused = await count("/user/current")
    XCTAssertEqual(paused, 5)
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    let scope = PlaybackScope(apiService: api)
    var updates = 0
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: scope, url: url) { _ in updates += 1 })
    defer { keeper.stop() }
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("new") + "; Path=/api/v1; HttpOnly"])
    let engine = EngineSignalsStandIn()
    let refused = PassthroughSubject<Int, Never>()
    var signals = engine.signals
    signals.sourceAuthorizationRefused = refused.eraseToAnyPublisher()
    let player = AetherPlayer(signalsForTesting: signals, openStream: engine.openStream)
    defer { player.stop() }
    player.routeCredentials = keeper
    player.load(.init(media: .url(url)), startTime: nil, selection: TrackSelectionPolicy())
    refused.send(401) // 载入尚未交给引擎，仍是旧请求。
    try await engine.waitUntilEngineTakesOver(player)
    refused.send(403)
    await Task.yield()
    let unchanged = await count("/user/current")
    XCTAssertEqual(unchanged, paused)
    refused.send(401)
    refused.send(401)
    try await waitForState { updates == 1 }
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("new"))
    let resumed = await count("/user/current")
    XCTAssertEqual(resumed, paused + 1)
  }

  func testPlaybackForegroundAndPlayWaitForFreshHeadersAndHonorLastIntent() async throws {
    enum Action { case foreground, playDuringRestore, pauseDuringRestore, stop, play }
    for action in [Action.foreground, .playDuringRestore, .pauseDuringRestore, .stop, .play] {
      let manager = try await login()
      let api = manager.current
      let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
      let engine = EngineSignalsStandIn()
      let player = AetherPlayer(signalsForTesting: engine.signals, openStream: engine.openStream)
      let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: api), url: url) {
        [weak player] headers in player?.updateRequestHeaders(headers)
      })
      defer { keeper.stop(); player.stop() }
      player.routeCredentials = keeper
      player.installHeadersForTesting = { _ in .installedForNextRebuild }
      var restores: [Bool] = []
      var headerReloads = 0
      player.reloadHeadersForTesting = { headerReloads += 1 }
      player.load(.init(media: .url(url)), startTime: nil, selection: .init())
      try await engine.waitUntilEngineTakesOver(player)
      engine.becomeReadyPaused()
      try await waitForState { player.loadReturnedAt != nil }
      await stub.waitForRequest(path: "/api/v1/user/current")
      try await waitForState { !api.authRecovery.hasRecoveryAttempt }
      XCTAssertTrue(keeper.needsRenewal)
      let fresh = resourceCookie("fresh")
      await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
        headers: ["Set-Cookie": fresh + "; Path=/api/v1; HttpOnly"])
      await stub.holdNext("/user/current")
      if action == .play {
        player.play()
      } else {
        player.restoreVideoForTesting = { [weak player] playing in
          XCTAssertEqual(player?.loadedPayload?.headers["Cookie"], fresh)
          restores.append(playing)
          player?.restoreVideoForTesting = nil
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
      }
      await stub.waitForRequest(path: "/api/v1/user/current", count: 2)
      XCTAssertTrue(restores.isEmpty)
      if action == .playDuringRestore || action == .pauseDuringRestore { player.play() }
      if action == .pauseDuringRestore { player.pause() }
      if action == .stop { player.stop(); keeper.stop() }
      await stub.resumeHeld()
      try await waitForState { !api.authRecovery.hasRecoveryAttempt }
      switch action {
      case .stop:
        XCTAssertTrue(restores.isEmpty)
        XCTAssertNil(player.loadedPayload)
      case .play:
        try await waitForState { headerReloads == 1 }
        XCTAssertEqual(player.loadedPayload?.headers["Cookie"], fresh)
      default:
        try await waitForState { !restores.isEmpty }
        XCTAssertEqual(restores, [action == .playDuringRestore])
        XCTAssertEqual(headerReloads, 0)
      }
      let count = await count("/user/current")
      XCTAssertEqual(count, 2)
    }
  }

  func testPlaybackEmptyReplacementVaultChecksForMissingResourceOnceMore() async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    var updates: [[String: String]] = []
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: api), url: url) { updates.append($0) })
    defer { keeper.stop() }
    keeper.missingCookieDelayForTesting = 0
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("old"))
    await stub.setResourceCookie(nil)
    await stub.holdNext("/user/current")
    _ = try await manager.reloginStoredSession()
    await stub.waitForRequest(path: "/api/v1/user/current")
    XCTAssertNil(keeper.headers["Cookie"], "新凭据不能沿用已经撤销的保管库")
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("recovered") + "; Path=/api/v1; HttpOnly"])
    await stub.resumeHeld()
    try await waitForState { keeper.headers["Cookie"] == self.resourceCookie("recovered") }
    XCTAssertEqual(updates.last?["Cookie"], resourceCookie("recovered"))
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
  }

  func testPlaybackReaderWaitsForSessionRetryAfterTemporaryProbeFailure() async throws {
    try await checkPlaybackReaderRetry(issueCookie: true)
  }

  func testPlaybackReaderStopsWhenSessionRetryHasNoFreshCookie() async throws {
    try await checkPlaybackReaderRetry(issueCookie: false)
  }

  private func checkPlaybackReaderRetry(issueCookie: Bool) async throws {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let api = manager.current
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authenticationRetryDelaysForTesting = [0.2]
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: api), url: url))
    defer { keeper.stop() }
    await stub.respond("/user/current", status: 503)
    let fresh = resourceCookie("retried")
    let fixture = try await PlaybackHTTPFixture.start { request in
      guard request.contains(fresh) else {
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/1\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx".utf8)
    }
    defer { fixture.cancel() }
    let port = try XCTUnwrap(fixture.port)
    let source = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/stream"))
    let reader = ProtectedVideoReader(url: source, headers: keeper.headers, probeDisc: false) { _ in
      try? await keeper.refused(401)?.value()
    }
    keeper.onChange = { [weak reader] in reader?.update(headers: $0) }
    defer { reader.retire() }
    let ended = expectation(description: "会话完成重试后不再等待")
    let pending = Task.detached {
      defer { ended.fulfill() }
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }
    await stub.waitForRequest(path: "/api/v1/user/current")
    try await waitForState { !api.authRecovery.isRecovering && api.isAuthenticationRetryScheduledForTesting }
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: issueCookie ? ["Set-Cookie": fresh + "; Path=/api/v1; HttpOnly"] : [:])
    now.addTimeInterval(1)
    await fulfillment(of: [ended], timeout: 3)
    let count = await pending.value
    XCTAssertEqual(count, issueCookie ? 1 : -1)
    XCTAssertEqual(reader.failure?.underlyingCode, issueCookie ? nil : 401)
    let probes = await self.count("/user/current")
    XCTAssertEqual(probes, 2)
  }

  private func playbackWithResourceCookie() async throws -> (SessionManager, URL, MoviePilotResourceCookieKeeper) {
    await configure()
    await stub.setResourceCookie(resourceCookie("old"))
    let manager = launch()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: manager.current), url: url))
    return (manager, url, keeper)
  }

  func testStoppingPlaybackDuringBackoffDetachesWithoutCancellingSessionRetry() async throws {
    let (manager, url, keeper) = try await playbackWithResourceCookie()
    let api = manager.current
    api.authenticationRetryDelaysForTesting = [2]
    await stub.respond("/user/current", status: 503)
    let challenge = try XCTUnwrap(keeper.refused(401))
    await stub.waitForRequest(path: "/api/v1/user/current")
    try await waitForState { !api.authRecovery.isRecovering && api.isAuthenticationRetryScheduledForTesting }
    let finished = expectation(description: "退出播放立即解除等待")
    Task {
      try? await challenge.value()
      finished.fulfill()
    }
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("fresh") + "; Path=/api/v1; HttpOnly"])
    keeper.stop()
    await fulfillment(of: [finished], timeout: 0.8)
    XCTAssertTrue(api.isAuthenticationRetryScheduledForTesting)
    try await waitForState { api.requestCookieVault.request(for: url).header == self.resourceCookie("fresh") }
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("old"))
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
  }

  func testCurrentChallengeJoinsPassiveWaitWithoutLosingProbe() async throws {
    let (manager, _, keeper) = try await playbackWithResourceCookie()
    defer { keeper.stop() }
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("fresh") + "; Path=/api/v1; HttpOnly"])
    let late = try XCTUnwrap(keeper.refused(401, forCurrentHeaders: false))
    let current = try XCTUnwrap(keeper.refused(401))
    try await current.value()
    try await late.value()
    XCTAssertTrue(keeper.requestCookieVault === manager.current.requestCookieVault)
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("fresh"))
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
  }

  func testCurrentChallengeDuringPassiveWaitProbesIfCredentialsDidNotChange() async throws {
    let (manager, _, keeper) = try await playbackWithResourceCookie()
    defer { keeper.stop() }
    let api = manager.current
    await stub.holdNext("/user/current")
    let existing = Task { _ = try? await api.authRecovery.run(.foreground) }
    await stub.waitForRequest(path: "/api/v1/user/current")
    let late = try XCTUnwrap(keeper.refused(401, forCurrentHeaders: false))
    await waitForRecoveryCallers(2, on: api)
    let current = try XCTUnwrap(keeper.refused(401))
    await stub.resumeHeld()
    await existing.value
    try await late.value()
    try await current.value()
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("old"))
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
  }

  func testPlaybackAuthorizationTimeoutDetachesFromInFlightProbe() async throws {
    let (manager, _, keeper) = try await playbackWithResourceCookie()
    defer { keeper.stop() }
    let api = manager.current
    keeper.authorizationTimeoutForTesting = 0.4
    await stub.holdNext("/user/current")
    let challenge = try XCTUnwrap(keeper.refused(401))
    await stub.waitForRequest(path: "/api/v1/user/current")
    await waitForRecoveryCallers(1, on: api)
    let finished = expectation(description: "到期后播放器不再等尚未返回的账号探测")
    Task {
      try? await challenge.value()
      finished.fulfill()
    }
    await fulfillment(of: [finished], timeout: 1.5)
    try await waitForState { api.authRecovery.waitingCallers == 0 }
    XCTAssertTrue(api.authRecovery.isRecovering)
    await stub.resumeHeld()
    try await waitForState { !api.authRecovery.isRecovering }
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 1)
  }

  func testPlaybackMissingCookieDoesNotWaitForRoutineRecheck() async throws {
    let manager = try await login()
    let api = manager.current
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    await stub.holdNext("/user/current")
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: api), url: url))
    defer { keeper.stop() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    let challenge = try XCTUnwrap(keeper.refused(401))
    await waitForRecoveryCallers(2, on: api)
    let ended = expectation(description: "成功探测后没有资源令牌，不等定时补查")
    Task {
      try? await challenge.value()
      ended.fulfill()
    }
    await stub.resumeHeld()
    await fulfillment(of: [ended], timeout: 2)
    XCTAssertFalse(keeper.isReady)
    let attempts = await count("/user/current")
    XCTAssertEqual(attempts, 1)
  }

  func testPlaybackCookieTimerSharesSessionRetryAfterTemporaryFailure() async throws {
    let manager = try await login()
    let api = manager.current
    var now = Date()
    api.authRecovery.nowForTesting = { now }
    api.authenticationRetryDelaysForTesting = [0.12]
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    await stub.respond("/user/current", status: 503)
    var updates: [[String: String]] = []
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: PlaybackScope(apiService: api), url: url) { updates.append($0) })
    defer { keeper.stop() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    try await waitForState { !api.authRecovery.isRecovering }
    XCTAssertTrue(api.isAuthenticationRetryScheduledForTesting)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("retried") + "; Path=/api/v1; HttpOnly"])
    now.addTimeInterval(1)
    try await waitForState { keeper.isReady }
    XCTAssertEqual(updates, [["Cookie": resourceCookie("retried")]])
    let attempts = await count("/user/current")
    XCTAssertEqual(attempts, 2)
  }

  func testPlaybackCookieTimerAndResumeRequireFreshResource() async throws {
    let manager = try await login()
    let api = manager.current
    let url = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream"))
    let now = Int(Date().timeIntervalSince1970)
    let claims = Data(#"{"purpose":"resource","iat":\#(now - 80),"exp":\#(now + 10)}"#.utf8)
      .base64EncodedString().replacingOccurrences(of: "=", with: "")
    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Set-Cookie": "MyMP=header.\(claims).sig; Path=/api/v1; HttpOnly"]))
    api.requestCookieVault.update(from: response, for: url)
    let due = try XCTUnwrap(api.requestCookieVault.request(for: url).renewalDate)
    XCTAssertEqual(due.timeIntervalSince1970, Double(now - 20), accuracy: 0.1)
    let scope = PlaybackScope(apiService: api)
    var updates = 0
    let keeper = try XCTUnwrap(MoviePilotResourceCookieKeeper(scope: scope, url: url) { _ in updates += 1 })
    defer { keeper.stop() }
    await stub.waitForRequest(path: "/api/v1/user/current")
    XCTAssertTrue(keeper.needsRenewal)
    XCTAssertEqual(updates, 0)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("resumed") + "; Path=/api/v1; HttpOnly"])
    try await waitForState { !api.authRecovery.hasRecoveryAttempt }
    await keeper.beforeResume()
    XCTAssertFalse(keeper.needsRenewal)
    XCTAssertEqual(keeper.headers["Cookie"], resourceCookie("resumed"))
    XCTAssertEqual(updates, 1)
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 2)
  }
}

extension SessionAccountOwnershipTests {
  private static let subtitlePath = "/mediaserver/stream-subtitle"

  func testPlaybackSubtitleDeadlineCancelsHeldRequestAndNextDownloadStillWorks() async throws {
    let manager = try await login()
    let api = manager.current
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + Self.subtitlePath + "?subtitle_id=film.srt"))
    await stub.respond(Self.subtitlePath, json: "字幕")
    await stub.holdNext(Self.subtitlePath)
    do {
      _ = try await api.playbackSubtitle(limit: 1024, deadline: .now.advanced(by: .milliseconds(250))) { url }
      XCTFail("超过总等待期限不能交付文件")
    } catch let error as APIError {
      XCTAssertEqual(error.temporaryFailure, .timeout)
      XCTAssertEqual(SubtitleLoadFailure(error), .timeout)
    }
    await stub.resumeHeld()
    let file = try await api.playbackSubtitle(limit: 1024) { url }
    XCTAssertEqual(try Data(contentsOf: file.url), Data("字幕".utf8))
  }

  func testPlaybackSubtitleDeadlineDetachesFromSharedBearerRecovery() async throws {
    let manager = try await login()
    let api = manager.current
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + Self.subtitlePath + "?subtitle_id=film.srt"))
    await expireBearer()
    await stub.respond(Self.subtitlePath, status: 401)
    await stub.holdNext("/user/current")
    let finished = expectation(description: "字幕到期后单独退出，认证探测仍在等待")
    let load = Task {
      defer { finished.fulfill() }
      do {
        _ = try await api.playbackSubtitle(limit: 1024, deadline: .now.advanced(by: .milliseconds(400))) { url }
        XCTFail("已超时的字幕不能重新下载")
      } catch {
        XCTAssertEqual(SubtitleLoadFailure(error), .timeout)
      }
    }
    await stub.waitForRequest(path: "/api/v1/user/current")
    await waitForRecoveryCallers(1, on: api)
    let other = Task { try await api.authRecovery.run(.challenge) }
    await waitForRecoveryCallers(2, on: api)
    await fulfillment(of: [finished], timeout: 1.5)
    XCTAssertTrue(api.authRecovery.isRecovering)
    await stub.resumeHeld()
    await load.value
    _ = try await other.value
    XCTAssertEqual(api.token, "rotated")
    let probes = await count("/user/current")
    let reads = await count(Self.subtitlePath)
    XCTAssertEqual(probes, 1)
    XCTAssertEqual(reads, 1)
  }

  func testSubtitleRejectsOversizedDeclaredLengthAndCancelsHeldBody() async throws {
    let manager = try await login()
    let api = manager.current
    let url = try XCTUnwrap(URL(string: server + "/api/v1" + Self.subtitlePath + "?subtitle_id=film.srt"))
    await stub.respond(Self.subtitlePath, data: Data([1]), headers: ["Content-Length": "100000000"])
    do {
      _ = try await api.playbackSubtitle(limit: 1024, address: { url })
      XCTFail("超限时不应交付正文")
    } catch let error as URLError { XCTAssertEqual(error.code, .dataLengthExceedsMaximum) }
    await stub.respond(Self.subtitlePath, json: "字幕")
    await stub.holdNext(Self.subtitlePath)
    let pending = Task { try await api.playbackSubtitle(limit: 1024, address: { url }) }
    await stub.waitForRequest(path: "/api/v1" + Self.subtitlePath, count: 2)
    pending.cancel()
    do {
      _ = try await pending.value
      XCTFail("取消下载后不能交付文件")
    } catch is CancellationError {}
    await stub.resumeHeld()
  }

  private var subtitleServer: MediaServerConf { .init(name: "mp", type: "jellyfin", enabled: FlexibleBool(true)) }

  private func playbackProgressFixture(_ api: APIService) async throws
    -> (PlaybackServerPool, PlaybackReporter, PlaybackSession)
  {
    let pool = PlaybackServerPool(apiService: api)
    let target = try XCTUnwrap(pool.catalog(in: [subtitleServer]).playableServer(named: "mp"))
    await stub.respond("/mediaserver/account-bindings", json: """
      {"success":true,"data":[{"server":"mp","server_type":"jellyfin","status":"bound","remote_username":"viewer","updated_at":100}]}
      """)
    await stub.respond("/mediaserver/detail", json: """
      {"success":true,"data":{"item_id":"42","title":"测试","duration_ms":1000000,"media_sources":[{"id":"v42"}]}}
      """)
    await stub.respond("/mediaserver/stream-info", json: """
      {"success":true,"data":{"item_id":"42","server":"mp","media_source_id":"v42",
       "content_url":"http://internal/api/v1/mediaserver/stream?server=mp&itemid=42&media_source_id=v42&play_session_id=p42",
       "play_session_id":"p42","progress_sync_mode":"session"}}
      """)
    await stub.respond("/mediaserver/progress", json: #"{"success":true,"data":{"reported":true}}"#)
    let connection = try await pool.withConnection(to: target) { $0 }
    let stream = try await connection.prepareStream(for: ServerMediaItem(id: "42", kind: .movie), version: .automatic)
    let reporter = PlaybackReporter(scope: pool.scope)
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: connection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: TrackMemoryStore(profile: nil), startup: .init(requested: .now))
    session.itemDidLoadForTesting()
    return (pool, reporter, session)
  }

  func testPlaybackProgressSkipsPendingOwnerAndOnlyContinuesForSameAccount() async throws {
    for same in [true, false] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      await stub.respond("/widget/context", status: -1)
      _ = try await manager.reloginStoredSession()
      XCTAssertTrue(api.session.ownership.pending)
      let (pool, reporter, session) = try await playbackProgressFixture(api)
      let generation = session.makePlayer().generation
      let checks = await count("/widget/context")
      session.handle(.positionConfirmed(100, isPlaying: true), generation: generation)
      session.handle(.tracksConfirmed(nil), generation: generation)
      session.saveProgress()
      XCTAssertFalse(reporter.hasPendingProgress)
      await reporter.waitForQueued()
      let reads = await count("/mediaserver/stream-info")
      let writes = await count("/mediaserver/progress")
      let afterWrites = await count("/widget/context")
      XCTAssertEqual(reads, 1)
      XCTAssertEqual(writes, 0)
      XCTAssertEqual(checks, afterWrites)

      await owner(same ? a : b)
      await api.verifyAccount(.foreground)
      XCTAssertEqual(pool.scope.isActive, same)
      session.handle(.positionConfirmed(110, isPlaying: true), generation: generation)
      session.saveProgress()
      await reporter.waitForQueued()
      session.stop()
      await reporter.waitForQueued()
      let finalWrites = await count("/mediaserver/progress")
      XCTAssertEqual(finalWrites, same ? 2 : 0, "补核后只处理后续的暂停和停止，不补发旧事件")
    }
  }

  func testPlaybackReverificationDropsQueuedStopButKeepsContinuousAuthorization() async throws {
    for pending in [true, false] {
      let manager = try await login()
      let api = manager.current
      api.authenticationRetryDelaysForTesting = []
      let (pool, reporter, session) = try await playbackProgressFixture(api)
      let path = "/mediaserver/progress"
      let before = await count(path)
      let marked = await count("/mediaserver/played")
      await stub.respond("/mediaserver/played", json: #"{"success":true,"data":true}"#)
      await stub.holdNext(path)
      session.handle(.positionConfirmed(950, isPlaying: true), generation: session.makePlayer().generation)
      await stub.waitForRequest(path: "/api/v1" + path, count: before + 1)
      session.stop()
      XCTAssertTrue(reporter.hasPendingProgress)
      if pending { await stub.respond("/widget/context", status: -1) }
      _ = try await manager.reloginStoredSession()
      XCTAssertEqual(api.session.ownership.pending, pending)
      if pending {
        XCTAssertFalse(reporter.hasPendingProgress)
        await owner(a)
        await api.verifyAccount(.foreground)
      }
      XCTAssertTrue(pool.scope.isActive)
      XCTAssertTrue(api.session.canMaintainAccount)
      XCTAssertEqual(reporter.hasPendingProgress, !pending)
      await stub.resumeHeld()
      await reporter.waitForQueued()
      let progressCount = await count(path)
      let playedCount = await count("/mediaserver/played")
      XCTAssertEqual(progressCount - before, pending ? 1 : 2)
      XCTAssertEqual(playedCount - marked, pending ? 0 : 1)
    }
  }

  func testPlaybackProgressDoesNotReplayStopAfterBearerChallenge() async throws {
    let manager = try await login()
    let api = manager.current
    let (pool, reporter, session) = try await playbackProgressFixture(api)
    session.handle(.positionConfirmed(950, isPlaying: true), generation: session.makePlayer().generation)
    await reporter.waitForQueued()
    await expireBearer()
    await stub.respond("/mediaserver/progress", status: 401)
    session.stop()
    await reporter.waitForQueued()
    let posts = await count("/mediaserver/progress")
    let played = await count("/mediaserver/played")
    XCTAssertTrue(pool.scope.isActive)
    XCTAssertEqual(posts, 2)
    XCTAssertEqual(played, 0)
  }

  /// 沿用实际登录实例、连接池和清单生成的附件。测试可在下载途中替换目录或凭据。
  private func subtitleFixture(_ api: APIService) async throws -> (PlaybackServerPool, PlaybackSubtitleFiles, ExternalSubtitle) {
    let pool = PlaybackServerPool(apiService: api)
    let target = try XCTUnwrap(pool.catalog(in: [subtitleServer]).playableServer(named: "mp"))
    await stub.respond("/mediaserver/detail", json: """
      {"success":true,"data":{"item_id":"42","title":"测试","media_sources":[{"id":"v42"}]}}
      """)
    await stub.respond("/mediaserver/stream-info", json: """
      {"success":true,"data":{"item_id":"42","server":"mp","media_source_id":"v42",
       "content_url":"http://internal/api/v1/mediaserver/stream?server=mp&itemid=42&media_source_id=v42",
       "subtitles":[{"subtitle_id":"film.srt",
       "url":"http://internal/api/v1/mediaserver/stream-subtitle?server=mp&itemid=42&subtitle_id=film.srt"}]}}
      """)
    let connection = try await pool.withConnection(to: target) { $0 }
    let stream = try await connection.prepareStream(for: ServerMediaItem(id: "42", kind: .movie), version: .automatic)
    let tracks = stream.primary.payload.externalSubtitles
    return (pool, PlaybackSubtitleFiles(connection: connection, tracks: tracks), try XCTUnwrap(tracks.first))
  }

  func testSubtitleDownloadRejectsForeignFileAndReplacedServerBeforeSending() async throws {
    let manager = try await login()
    let api = manager.current
    let (pool, files, track) = try await subtitleFixture(api)
    defer { files.close() }
    await stub.respond(Self.subtitlePath, json: "另一个文件")
    let other = ExternalSubtitle(
      url: try XCTUnwrap(URL(string: server + "/api/v1" + Self.subtitlePath + "?itemid=43&server=mp&subtitle_id=film.srt")),
      delivery: track.delivery)
    do {
      _ = try await files.localFile(for: other)
      XCTFail("不能用另一部片的同名字幕")
    } catch PlaybackError.notFound {}
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.1")
    do {
      _ = try await files.localFile(for: track)
      XCTFail("旧版本不应发起播放字幕下载")
    } catch PlaybackError.moviePilotTooOld(let name) { XCTAssertEqual(name, "mp") }
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    _ = pool.catalog(in: [])
    _ = pool.catalog(in: [subtitleServer])
    do {
      _ = try await files.localFile(for: track)
      XCTFail("同名新服务器不能接管旧清单")
    } catch PlaybackServerPool.CatalogChange.superseded {}
    let reads = await count(Self.subtitlePath)
    XCTAssertEqual(reads, 0)
  }

  func testSubtitleResponseIsDiscardedWhenServerChangesOrFileCloses() async throws {
    for replace in [true, false] {
      let manager = try await login()
      let (pool, files, track) = try await subtitleFixture(manager.current)
      defer { files.close(); pool.tearDown() }
      await stub.respond(Self.subtitlePath, json: "旧字幕")
      await stub.holdNext(Self.subtitlePath)
      let task = Task { try await files.localFile(for: track) }
      await stub.waitForRequest(path: "/api/v1" + Self.subtitlePath)
      if replace {
        _ = pool.catalog(in: [])
        _ = pool.catalog(in: [subtitleServer])
      } else {
        files.close()
      }
      await stub.resumeHeld()
      do {
        let file = try await task.value
        XCTFail("旧文件不应交付 \(file.lastPathComponent)")
      } catch PlaybackServerPool.CatalogChange.superseded { XCTAssertTrue(replace) }
      catch is CancellationError { XCTAssertFalse(replace) }
    }
  }

  func testSubtitleBearerReplayRechecksServerAndVersionBeforeSending() async throws {
    enum Change { case same, replace, downgrade }
    for change in [Change.same, .replace, .downgrade] {
      let manager = try await login()
      let api = manager.current
      let (pool, files, track) = try await subtitleFixture(api)
      defer { files.close(); pool.tearDown() }
      await expireBearer()
      await stub.respond(Self.subtitlePath, status: 401)
      if change == .downgrade {
        await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.3.1"}"#)
      }
      await stub.holdNext("/user/current")
      let load = Task { try await files.localFile(for: track) }
      await stub.waitForRequest(path: "/api/v1/user/current")
      if change == .replace {
        _ = pool.catalog(in: [])
        _ = pool.catalog(in: [subtitleServer])
      }
      await stub.respond(Self.subtitlePath, json: "换票后的字幕")
      await stub.resumeHeld()
      do {
        let local = try await load.value
        XCTAssertTrue(change == .same)
        XCTAssertEqual(try Data(contentsOf: local), Data("换票后的字幕".utf8))
        let sent = await stub.header(named: "Authorization", forPath: "/api/v1" + Self.subtitlePath)
        XCTAssertEqual(sent, "Bearer rotated")
      } catch PlaybackServerPool.CatalogChange.superseded { XCTAssertTrue(change == .replace) }
      catch PlaybackError.moviePilotTooOld { XCTAssertTrue(change == .downgrade) }
      XCTAssertTrue(manager.current === api)
      XCTAssertEqual(api.token, "rotated")
      let reads = await count(Self.subtitlePath)
      XCTAssertEqual(reads, change == .same ? 2 : 1)
    }
  }

  func testSubtitleBearerRejectionDoesNotReplayForResourceCookieAlone() async throws {
    let manager = try await login()
    let api = manager.current
    let (pool, files, track) = try await subtitleFixture(api)
    defer { files.close(); pool.tearDown() }
    await stub.respond(Self.subtitlePath, status: 401)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": resourceCookie("new") + "; Path=/api/v1; HttpOnly"])
    do {
      _ = try await files.localFile(for: track)
      XCTFail("只有资源 Cookie 变化，不应重发被拒的 Bearer 请求")
    } catch let error as APIError {
      guard case .unauthorized = error else { throw error }
      XCTAssertEqual(SubtitleLoadFailure(error), .denied)
    }
    let reads = await count(Self.subtitlePath)
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(api.requestCookieVault.cookieHeader(for: track.url), resourceCookie("new"))
  }
}

extension SessionAccountOwnershipTests {
  func testResourceRenewalReusesMatchedCookieAndNeverProbesForRetiredVault() async throws {
    let manager = try await login()
    let api = manager.current
    let vault = api.requestCookieVault
    let video = try XCTUnwrap(URL(string: server + "/api/v1/mediaserver/stream?itemid=42&server=mp"))
    let original = vault.request(for: video)
    let cookie = try XCTUnwrap(HTTPURLResponse(url: video, statusCode: 200, httpVersion: nil,
      headerFields: ["Set-Cookie": resourceCookie("shared") + "; Path=/api/v1; HttpOnly"]))
    vault.update(from: cookie, for: video)
    let renewed = try await api.renewResourceCookie(for: original, in: vault)
    XCTAssertTrue(renewed, "另一个请求已经为原地址取得新令牌")
    let sent = vault.request(for: video)
    await stub.setResourceCookie(resourceCookie("shared"))
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.current === api)
    XCTAssertFalse(vault === api.requestCookieVault)
    let stale = try await api.renewResourceCookie(for: sent, in: vault)
    XCTAssertFalse(stale, "只换保管库，沿用相同资源令牌，不能算续发成功")
    let probes = await count("/user/current")
    XCTAssertEqual(probes, 0)
  }
}
