import Foundation
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class FeaturePermissionTests: XCTestCase {
  private func user(
    _ features: [String: Bool] = [:],
    categories: [String: Bool] = ["discovery": true, "subscribe": true, "manage": true, "search": true],
    admin: Bool = false
  ) -> Token {
    Token(
      access_token: "test", token_type: "bearer", super_user: FlexibleBool(admin),
      permissions: categories, features: features, user_id: 17, user_name: "viewer", avatar: nil)
  }

  private func service(
    _ token: Token, version: String? = "v3.3.5", mode: String = "options"
  ) -> APIService {
    let api = APIService.isolatedTestingInstance()
    api.replaceSessionForTesting(
      baseURL: "https://permissions.local/\(mode)", token: token.access_token, currentUser: token)
    api.settingsForTesting = version.map { GlobalSettings(BACKEND_VERSION: $0) }
    return api
  }

  override func setUp() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(FeaturePermissionProtocol.self))
    FeaturePermissionProtocol.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(FeaturePermissionProtocol.self)
  }

  func testFeatureValuesAreStrictAndUnknownFlagsRoundTripWithoutGrantingAccess() throws {
    let raw = #"""
      {"access_token":"t","token_type":"bearer","super_user":false,"user_name":"viewer",
       "permissions":{"discovery":true,"search":1,"subscribe":"true","future":true,
        "features":{"discovery.recommend":false,"discovery.explore":"false","search.resource":true,
                    "subscribe.share":1,"plugin.demo":true,"future.key":false}}}
      """#
    let token = try JSONDecoder().decode(Token.self, from: Data(raw.utf8))
    let policy = AccessPolicy(user: token, version: .unknown)
    XCTAssertFalse(policy.canRecommend)
    XCTAssertTrue(policy.canExplore)
    XCTAssertFalse(policy.canSearchResources)
    XCTAssertFalse(policy.canSubscribe)
    XCTAssertEqual(token.userPermissions.flags?.features, [
      "discovery.recommend": false, "search.resource": true, "plugin.demo": true, "future.key": false,
    ])
    let stored = try JSONEncoder().encode(token.withoutPersistedAccessToken())
    let restored = try JSONDecoder().decode(Token.self, from: stored).withRestoredAccessToken("t")
    XCTAssertEqual(restored, token)
    XCTAssertEqual(restored?.permissions?["future"], true)
  }

  func testFingerprintUsesEveryRegisteredEffectiveFeature() {
    let baseline = user().userPermissions.fingerprint
    for key in PermissionFeature.allCases {
      let enabled = user([key.rawValue: true]).userPermissions
      let disabled = user([key.rawValue: false]).userPermissions
      XCTAssertEqual(baseline, enabled.fingerprint, key.rawValue)
      XCTAssertNotEqual(baseline, disabled.fingerprint, key.rawValue)
      XCTAssertFalse(disabled.allows(key))
      XCTAssertTrue(AccessPolicy(user: user([key.rawValue: false], admin: true), version: .unknown).allows(key))
      XCTAssertFalse(AccessPolicy(user: user([key.rawValue: true], categories: [:]), version: .unknown).allows(key))
    }
    XCTAssertEqual(baseline, user(["plugin.custom": false, "future": true]).userPermissions.fingerprint)
    XCTAssertNotEqual(baseline, user(admin: true).userPermissions.fingerprint)
  }

  func testCombinedPagesAndActionsHaveIndependentRequirements() async throws {
    let none = user(Dictionary(uniqueKeysWithValues: PermissionFeature.allCases.map { ($0.rawValue, false) }))
    let api = service(none)
    XCTAssertEqual(ContentViewModel.visibleTabs(for: none), [.home, .system])
    XCTAssertTrue(SearchViewModel(apiService: api).availableSearchTypes.isEmpty)
    let subscriptions = SubscriptionsViewModel(apiService: api)
    await subscriptions.loadData()
    await DownloadTaskViewModel(apiService: api).initialLoad()
    await SiteFilterViewModel(apiService: api).loadSites()
    XCTAssertTrue(FeaturePermissionProtocol.requests.isEmpty)
    XCTAssertTrue(api.accessPolicy.canSubscribe)
    XCTAssertTrue(api.accessPolicy.canAddDownload)
    let torrent = try JSONDecoder().decode(TorrentInfo.self, from: Data(#"{"title":"资源"}"#.utf8))
    var added = false
    let download = AddDownloadViewModel(torrent: torrent, onSuccess: { added = true }, apiService: api)
    await download.loadData()
    await download.addDownload()
    XCTAssertTrue(added)
    XCTAssertTrue(FeaturePermissionProtocol.requests.contains { $0.path.hasSuffix("/download/add") })

    let limited = user([
      "discovery.recommend": false, "search.resource": false, "subscribe.movie": false,
      "subscribe.share": false, "manage.downloading": false, "manage.filemanager": false,
    ])
    let partial = service(limited)
    XCTAssertEqual(ContentViewModel.visibleTabs(for: limited), [.search, .home, .subscriptions, .explore, .status, .system])
    XCTAssertEqual(SearchViewModel(apiService: partial).availableSearchTypes, [.unified])
    XCTAssertTrue(partial.accessPolicy.canTransfer(fromHistory: true))
    XCTAssertFalse(partial.accessPolicy.canTransfer(fromHistory: false))
    let rows = SubscriptionsViewModel(apiService: partial)
    await rows.loadData()
    XCTAssertTrue(rows.movieSubscriptions.isEmpty)
    XCTAssertEqual(rows.tvSubscriptions.map(\.name), ["剧集"])
    let explore = ExploreViewModel(apiService: partial, sourcePolicy: .contentSettings)
    await explore.refreshSources()
    XCTAssertFalse(explore.availableSources.contains(.subscriptionShare))
    let reversed = AccessPolicy(user: user(["manage.history": false]), version: .unknown)
    XCTAssertTrue(reversed.canViewStatus)
    XCTAssertFalse(reversed.canTransfer(fromHistory: true))
    XCTAssertTrue(reversed.canTransfer(fromHistory: false))
  }

  func testManualTransferChecksTheHistoryIDOfEachSubmittedForm() async {
    let api = service(user(["manage.filemanager": false]))
    var sent: [Int] = []
    for ids in [[12], [0], [12, 0], [12, 13]] {
      let model = ReorganizeViewModel(
        logIds: ids, fileItem: nil,
        previewRequest: { form in
          sent.append(form.logid)
          return .empty
        }, apiService: api)
      _ = await model.preview()
    }
    XCTAssertEqual(sent, [12, 12, 13])
  }

  func testDetailDeniedBeforeNavigationAndPreloadButMediaDataRemainsReadable() async throws {
    let api = service(user(["discovery.explore": false]))
    XCTAssertTrue(api.accessPolicy.canRecommend)
    XCTAssertFalse(api.accessPolicy.canViewDetails)
    XCTAssertFalse(api.accessPolicy.canPublish(TopShelfSelection(shelfID: "recommend/test", title: "推荐")))
    let stack = ImageNavigationCoordinator(apiService: api)
    stack.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { stack.retire() }
    let media = MediaInfo(tmdb_id: 17, title: "电影", type: "电影")
    let handler = MediaActionHandler(apiService: api)
    let notices = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .detailAccessDenied, object: api, queue: nil
    ) { _ in notices.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }
    let home = HomeViewModel(apiService: api)
    let card = try JSONDecoder().decode(
      MediaServerPlayItem.self, from: Data(#"{"title":"需识别","type":"电影"}"#.utf8))
    let latest = await home.cardDestination(for: card, server: "emby", using: handler, source: nil)
    let resume = await home.cardDestination(
      for: card, server: "emby", origin: nil, using: handler, source: nil, resume: true)
    XCTAssertNil(latest)
    XCTAssertNil(resume)
    XCTAssertEqual(notices.count(), 2)
    var stale = card
    stale.homeDestination = PlaybackServer.Destination()
    let old = await home.cardDestination(for: stale, server: "emby", using: handler, source: nil)
    XCTAssertNil(old)
    XCTAssertEqual(notices.count(), 2, "来源已失效的卡片不应误报详情权限不足")
    let opened = await handler.openMediaDetail(media, in: stack, sourceToken: stack.sourceToken())
    XCTAssertNil(opened)
    stack.push(media)
    stack.push(MediaInfo(title: "合集", type: "合集", collection_id: 20))
    stack.openExternal(ImageNavigationEntry(route: .media(media)), startsMediaLoad: true)
    XCTAssertTrue(stack.path.isEmpty)
    XCTAssertEqual(notices.count(), 6)
    let person = try JSONDecoder().decode(Person.self, from: Data(#"{"id":"2","name":"演员"}"#.utf8))
    stack.push(person)
    XCTAssertEqual(stack.path.count, 1)
    XCTAssertNil(api.mediaPreloader.preloadFocusedCandidateIfNeeded(for: media))
    XCTAssertNil(api.mediaPreloader.preloadAuxiliary(for: media, owner: UUID()))
    _ = api.mediaPreloader.preload(for: media)
    XCTAssertNil(api.mediaPreloader.peekTask(for: media))
    XCTAssertTrue(FeaturePermissionProtocol.requests.isEmpty)
    let detail = try await api.fetchMediaDetail(media: media)
    XCTAssertEqual(detail.title, "订阅资料")
  }

  func testForbiddenStreamsReachSearchPagesWithoutStartingFallback() async throws {
    let api = service(user(), version: "v3.0.0", mode: "denied")
    let search = SearchViewModel(apiService: api)
    search.searchType = .resource
    search.query = "电影"
    await search.autoSearch()
    let detail = ResourceResultViewModel(keyword: "电影", apiService: api)
    await detail.search()
    let subtitle = SubtitleSearchSession(
      request: SubtitleSearchRequest(
        kind: .title(keyword: "电影"), sites: nil, displayTitle: nil, mediaInfo: nil),
      apiService: api)
    subtitle.start()
    let deadline = ContinuousClock.now + .seconds(3)
    while (search.isLoading || detail.isLoading || subtitle.isSearching) && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(search.resourceErrorMessage, "没有权限")
    XCTAssertEqual(detail.errorMessage, "没有权限")
    XCTAssertEqual(subtitle.errorMessage, "没有权限")
    XCTAssertEqual(FeaturePermissionProtocol.requests.count, 3)
    XCTAssertTrue(FeaturePermissionProtocol.requests.allSatisfy { $0.path.hasSuffix("/stream") })
  }

  func testAccountWarningUsesEffectiveDetailAndResourcePermissionsWithoutBlockingLogin() throws {
    let token = user(["discovery.explore": false, "search.resource": false])
    let warning = try XCTUnwrap(AccountPermissionWarning.warning(for: token))
    XCTAssertEqual(warning.missingPermissions, [.discovery, .search])
    XCTAssertTrue(warning.message.contains("媒体详情"))
    XCTAssertTrue(warning.message.contains("资源与字幕搜索"))
    XCTAssertTrue(token.hasLoginAccessibleFeature)
    XCTAssertTrue(ContentViewModel.visibleTabs(for: token).contains(.recommend))
    XCTAssertNil(AccountPermissionWarning.warning(for: user(["discovery.recommend": false])))
  }

  func testUnresolvedCancellationOnlyPointsToAnAccessibleSubscriptionList() {
    let policy = AccessPolicy(user: user(["subscribe.movie": false]), version: .unknown)
    let movie = MediaInfo(tmdb_id: 123, type: "电影")
    let unknown = MediaInfo(tmdb_id: 123, type: "未知")
    XCTAssertTrue(policy.canViewTVSubscriptions)
    XCTAssertTrue(SubscriptionCancelConfirmation.unresolvedMessage(for: movie, access: policy).contains("联系管理员"))
    let full = AccessPolicy(user: user(), version: .unknown)
    XCTAssertTrue(SubscriptionCancelConfirmation.unresolvedMessage(for: movie, access: full).contains("订阅列表"))
    XCTAssertTrue(SubscriptionCancelConfirmation.unresolvedMessage(for: unknown, access: full).contains("联系管理员"))
  }

  func testSubscriptionTypePermissionsAt340ApplyToMenuSeasonTrialAndWrite() async throws {
    let token = user(["subscribe.tv": false, "subscribe.calendar": false])
    let series = MediaInfo(tmdb_id: 17, title: "剧", type: "电视剧")
    for version in ["v3.3.10", "v3.4.0", "v3.4.0-1", "v3.5.0"] {
      let api = service(token, version: version)
      let legacy = version == "v3.3.10"
      let handler = SubscriptionHandler(apiService: api)
      handler.handleSubscribe(series, expectedSubscribed: false)
      XCTAssertEqual(handler.tvSubscribeRequest != nil, legacy, version)
      let seasons = SubscribeSeasonViewModel(mediaInfo: series, apiService: api)
      seasons.prepareSubscription(seasonNumber: 1)
      XCTAssertEqual(seasons.sheetSubscribe?.season, legacy ? 1 : nil, version)
      XCTAssertEqual(api.accessPolicy.canSubscribe(to: "TV"), legacy)
      XCTAssertTrue(api.accessPolicy.canSubscribe(to: "电影"))
      XCTAssertTrue(api.accessPolicy.canViewShares)
      XCTAssertEqual(EpisodeTrialAvailability.memberRestriction(api) == "当前账号没有订阅权限", !legacy)
      let requirement = MutationRequirement.createSubscription("电视剧")
      if legacy {
        XCTAssertNoThrow(try requirement.validate(from: .unknown, to: api.backendVersion, user: token))
      } else {
        XCTAssertThrowsError(try requirement.validate(from: BackendVersion("v3.3.10"), to: api.backendVersion, user: token))
        XCTAssertThrowsError(try MutationRequirement.episodeTrial.validate(from: .unknown, to: api.backendVersion, user: token))
      }
    }

    let api = service(user(["subscribe.movie": false]), version: "v3.4.0")
    let movie = MediaInfo(tmdb_id: 17, title: "电影", type: "电影")
    let handler = SubscriptionHandler(apiService: api)
    handler.handleSubscribe(movie, expectedSubscribed: false)
    let draft = try JSONDecoder().decode(Subscribe.self, from: Data(#"{"name":"电影","type":"电影","media_source":"themoviedb","media_id":"17"}"#.utf8))
    do {
      _ = try await api.addSubscription(request: draft.addRequest)
      XCTFail("电影权限已关闭")
    } catch APIError.requestRejected(let reason) {
      XCTAssertTrue(reason.contains("权限"))
    }
    XCTAssertNil(handler.editorRequest)
    XCTAssertFalse(FeaturePermissionProtocol.requests.contains { $0.path.contains("/subscribe") })
    XCTAssertTrue(api.accessPolicy.canSubscribe(to: "电视剧"))
    XCTAssertFalse(AccessPolicy(user: token, version: .unknown).canSubscribe(to: "电视剧"))
    XCTAssertTrue(service(user(["subscribe.tv": false], admin: true), version: "v3.4.0").accessPolicy.canSubscribe(to: "电视剧"))
  }

  func testMissingMediaTypeUsesMoviePermissionBeforeLookupAndCreation() async throws {
    let api = service(user(["subscribe.movie": false]), version: "v3.4.0")
    let media = MediaInfo(tmdb_id: 17, title: "未标注类型")
    let handler = SubscriptionHandler(apiService: api)
    let task = MediaPreloadTask(partialMedia: media, apiService: api)
    let model = MediaDetailViewModel(detail: media, apiService: api)
    model.preloadTask = task
    defer { model.cancelForPop(); task.cancel() }

    XCTAssertNil(media.type)
    XCTAssertEqual(model.buildSubscribeRequest().type, "电影")
    XCTAssertFalse(api.accessPolicy.canSubscribe(to: media.subscriptionRequestType))
    handler.handleSubscribe(media, expectedSubscribed: false)
    _ = await model.refreshSubscriptionStatus()
    _ = await task.refreshDirectSubscription(for: media)
    XCTAssertEqual(task.isSubscribed, false)
    XCTAssertNil(handler.editorRequest)
    XCTAssertFalse(FeaturePermissionProtocol.requests.contains { $0.path.contains("/subscribe") })

    let unknown = MediaInfo(tmdb_id: 18, title: "其他类型", type: "未知")
    XCTAssertEqual(unknown.subscriptionRequestType, "未知")
    XCTAssertTrue(api.accessPolicy.canSubscribe(to: unknown.subscriptionRequestType))
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    XCTAssertTrue(api.accessPolicy.canSubscribe(to: media.subscriptionRequestType))
  }

  func testColdDetailRevealsRelatedRowsIfSeasonAccessIsRevokedDuringLoading() async throws {
    for revokeEarly in [true, false] {
      let api = service(user(["subscribe.tv": false]), version: "v3.3.10", mode: "season")
      let card = MediaInfo(tmdb_id: 124, title: "分季未完成", type: "电视剧")
      let task = MediaPreloadTask(partialMedia: card, apiService: api)
      let model = MediaDetailViewModel(detail: card, apiService: api)
      model.preloadTask = task
      defer {
        FeaturePermissionProtocol.takePending()?.failRefresh()
        model.cancelForPop()
        task.cancel()
      }
      task.start()
      let deadline = ContinuousClock.now + .seconds(3)
      while !(task.isDetailReady && FeaturePermissionProtocol.waitingForResponse), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(FeaturePermissionProtocol.waitingForResponse)
      XCTAssertNotNil(task.seasonViewModel)
      XCTAssertFalse(task.isSeasonDataLoaded)
      model.applyFullDetail(try XCTUnwrap(task.fullDetail))
      let contentReady = MediaDetailLoadingCover.isReady(
        fullDetailLoaded: task.fullDetail != nil, usesLoadingTransition: true, wasPreloaded: false,
        detailReady: task.isDetailReady, contentReady: model.isFirstRowReady)
      XCTAssertFalse(contentReady)
      let headerLoading = MediaDetailLoadingCover.waitsForHeader(
        contentPageLoading: !contentReady, hasAppliedDetail: model.hasAppliedFullDetail,
        awaitingTarget: false, failed: task.isDetailFailed)
      XCTAssertFalse(headerLoading)
      XCTAssertEqual(MediaDetailLoadingCover.contentEntry(
        headerLoading: headerLoading, contentPageLoading: !contentReady,
        allowsRequests: true, failed: task.isDetailFailed), .loading)
      XCTAssertTrue(MediaDetailLoadingCover.waitsForHeader(
        contentPageLoading: !contentReady, hasAppliedDetail: model.hasAppliedFullDetail,
        awaitingTarget: true, failed: false))
      let updated = GlobalSettings(BACKEND_VERSION: "v3.4.0")
      if revokeEarly { api.settingsForTesting = updated }
      XCTAssertFalse(model.isFirstRowReady)
      let relatedDeadline = ContinuousClock.now + .seconds(3)
      while !model.isRelatedRowReady, ContinuousClock.now < relatedDeadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(model.isRelatedRowReady)
      if !revokeEarly {
        XCTAssertFalse(model.isFirstRowReady, "仍有分季权限时应继续等待")
        api.settingsForTesting = updated
      }
      XCTAssertNil(task.seasonViewModel)
      XCTAssertFalse(task.isSeasonDataLoaded)
      let relatedReady = MediaDetailLoadingCover.isReady(
        fullDetailLoaded: task.fullDetail != nil, usesLoadingTransition: true, wasPreloaded: false,
        detailReady: task.isDetailReady, contentReady: model.isFirstRowReady)
      XCTAssertTrue(relatedReady)
      XCTAssertEqual(MediaDetailLoadingCover.contentEntry(
        headerLoading: false, contentPageLoading: !relatedReady, allowsRequests: true, failed: false), .ready)
    }
  }

  func testPopularUsesSharePermissionOnlySince340AndKeepsMediaResponse() async throws {
    let selection = TopShelfSelection(exploration: ExploreConfiguration(source: .popular))
    XCTAssertFalse(selection.isSubscriptionShare)
    for token in [user(["subscribe.share": false]), user(categories: ["discovery": true])] {
      let old = BackendVersion("v3.3.10")
      XCTAssertTrue(AccessPolicy(user: token, version: old).canPublish(selection))
      XCTAssertTrue(AccessPolicy(user: token, version: old.afterRefreshFailure).canPublish(selection))
      for version in [old.pending, .unknown, BackendVersion("v3.4.0"), BackendVersion("v3.4.0-1")] {
        let policy = AccessPolicy(user: token, version: version)
        XCTAssertFalse(policy.canUseExploreSource(.popular))
        XCTAssertFalse(policy.canPublish(selection))
        XCTAssertTrue(policy.canPublish(TopShelfSelection(exploration: ExploreConfiguration(source: .themoviedb))))
      }
      let api = service(token, version: "v3.4.0")
      do {
        _ = try await api.fetchRecommend(path: selection.requestPath)
        XCTFail("无分享权限不应请求热门订阅")
      } catch is CancellationError {}
    }
    XCTAssertTrue(FeaturePermissionProtocol.requests.isEmpty)
    for token in [user(), user(["subscribe.share": false], admin: true)] {
      let api = service(token, version: "v3.4.0")
      XCTAssertTrue(api.accessPolicy.canPublish(selection))
      let items = try await api.fetchRecommend(path: selection.requestPath)
      XCTAssertEqual(items.first?.tmdb_id, 7)
    }
  }

  func testOperationPermissionsRequireCurrentCredentialAndWriteRecheck() throws {
    let token = user(["subscribe.tv": false, "subscribe.calendar": false], categories: ["subscribe": true])
    let old = BackendVersion("v3.3.10")
    let write = MutationRequirement.createSubscription("电视剧")
    XCTAssertTrue(write.requiresVersion(for: token))
    XCTAssertFalse(MutationRequirement.createSubscription("电影").requiresVersion(for: token))
    for version in [old.pending, BackendVersion("dev"), .unknown] {
      let policy = AccessPolicy(user: token, version: version)
      XCTAssertFalse(policy.canReadLatestMedia)
      XCTAssertFalse(policy.canReadSubscriptionCalendar)
      XCTAssertFalse(policy.canSubscribe(to: "电视剧"))
      XCTAssertThrowsError(try write.validate(from: old, to: version, user: token))
    }
    let previous = AccessPolicy(user: token, version: old.afterRefreshFailure)
    XCTAssertTrue(previous.canReadLatestMedia)
    XCTAssertTrue(previous.canReadSubscriptionCalendar)
    XCTAssertThrowsError(try write.validate(from: old, to: old.afterRefreshFailure, user: token))
    XCTAssertNoThrow(try write.validate(from: old.pending, to: old, user: token))
    XCTAssertNoThrow(try MutationRequirement.createSubscription("电影").validate(from: old, to: .unknown, user: token))
  }

  func testVersionBoundaries() {
    for version in [nil, "dev", "v2.15.6", "v3.0.0", "v3.2.10", "v3.2.11", "v3.3.4", "v3.3.5", "v3.3.5-1"] {
      let policy = AccessPolicy(user: user(), version: BackendVersion(version))
      XCTAssertEqual(policy.canReadRules, version?.hasPrefix("v3") == true)
      XCTAssertEqual(policy.downloads, ["v3.2.11", "v3.3.4", "v3.3.5", "v3.3.5-1"].contains(version) ? .all : .own)
      let fallback: AccessPolicy.SearchSiteSource = version == nil || version == "dev" ? .unverifiedSite : .legacySite
      XCTAssertEqual(policy.searchSiteSource, version?.hasPrefix("v3.3.5") == true ? .site : fallback)
    }
    XCTAssertEqual(AccessPolicy(user: user(categories: [:]), version: .unknown).downloads, .unavailable)
    let member = user(categories: ["subscribe": true])
    XCTAssertEqual(AccessPolicy(user: member, version: BackendVersion("v3.2.10")).downloads, .unavailable)
    let current = AccessPolicy(user: member, version: BackendVersion("v3.2.11"))
    XCTAssertEqual(current.downloads, .own)
    XCTAssertFalse(current.canManageDownloads)
  }

  func testUnconfirmedVersionUsesSiteBeforeRSSForSearchOnlyAccounts() async {
    let searchOnly = user(categories: ["search": true])
    XCTAssertEqual(AccessPolicy(user: searchOnly, version: .unknown).searchSiteSource, .unverifiedSite)
    XCTAssertEqual(
      AccessPolicy(user: searchOnly, version: BackendVersion("v3.3.5").pending).searchSiteSource, .unverifiedSite)
    XCTAssertEqual(AccessPolicy(user: searchOnly, version: BackendVersion("v3.3.4")).searchSiteSource, .rss)
    XCTAssertEqual(AccessPolicy(user: searchOnly, version: BackendVersion("v3.3.5")).searchSiteSource, .site)

    let api = service(searchOnly, version: nil)
    let filter = SiteFilterViewModel(apiService: api)
    await filter.loadSites()
    XCTAssertEqual(filter.siteScope.range, .enabled)
    XCTAssertEqual(filter.availableSites.map(\.id), [1, 2])
    filter.selectedSites = [2, 9]
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2,9"))
    XCTAssertNil(filter.siteLoadError)
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site"])
  }

  func testSearchUsesAllEnabledOptionsAndSubscriptionEditorUsesOnlyRSS() async throws {
    for categories in [
      ["search": true], ["search": true, "subscribe": true],
      ["search": true, "manage": true, "subscribe": true],
    ] {
      let api = service(user(["manage.site": false], categories: categories))
      let settings = SystemViewModel(apiService: api)
      settings.defaultSearchSites = []
      settings.defaultSubtitleSearchSites = []
      let filter = SiteFilterViewModel(apiService: api)
      await filter.loadSites()
      XCTAssertEqual(filter.siteScope.range, .enabled)
      XCTAssertEqual(filter.siteQuery(for: .resource), .sites("1,2"))
      filter.selectedSites = []
      XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("1,2"))
      let handler = MediaActionHandler(apiService: api)
      let media = MediaInfo(tmdb_id: 17, title: "电影", type: "电影")
      let resource = await handler.searchResourcesTargetUsingDefaultSites(for: media, source: nil)
      let subtitle = await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: nil)
      XCTAssertEqual(resource?.sites, "1,2")
      XCTAssertEqual(subtitle?.sites, "1,2")
      for try await _ in api.searchTitleStream(keyword: "电影", sites: resource?.sites) {}
      _ = try await api.searchSubtitles(XCTUnwrap(subtitle))
      for url in FeaturePermissionProtocol.requests.suffix(2) {
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first { $0.name == "sites" }?.value, "1,2")
      }
      settings.defaultSearchSites = [1, 3]
      settings.defaultSubtitleSearchSites = [3]
      await settings.loadSites()
      XCTAssertEqual(settings.defaultSearchSites, [1, 3])
      XCTAssertEqual(settings.defaultSubtitleSearchSites, [3])
      if categories["subscribe"] == true {
        let editor = SubscribeSheetViewModel(
          subscribe: Subscribe(id: 3, name: "订阅", type: "电影", tmdbid: 17),
          isNewSubscription: false, apiService: api)
        await editor.loadData()
        await editor.filterGroupTask?.value
        XCTAssertEqual(editor.sites.map(\.id), [1])
        XCTAssertEqual(editor.filterGroups.map(\.name), ["首选"])
      }
      settings.defaultSearchSites = []
      settings.defaultSubtitleSearchSites = []
    }
  }

  func testEnabledOptionsConstrainShortcutRequestsWithoutRewritingPreferences() async throws {
    let api = service(user(categories: ["search": true]))
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [2, 3]
    settings.defaultSubtitleSearchSites = [3]
    await settings.loadSites()
    XCTAssertEqual(settings.siteChoiceLabel(settings.defaultSearchSites), "本次搜索 1 个站点")
    XCTAssertTrue(settings.needsSiteSelection(settings.defaultSubtitleSearchSites))
    XCTAssertEqual(settings.siteChoiceScope.hiddenSelections([3]).map(\.label), ["站点 3（本次搜索不可用）"])
    let handler = MediaActionHandler(apiService: api)
    let media = MediaInfo(tmdb_id: 17, title: "电影", type: "电影")
    let blocked = await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: nil)
    XCTAssertNil(blocked)
    settings.defaultSubtitleSearchSites.insert(1)
    let resource = await handler.searchResourcesTargetUsingDefaultSites(for: media, source: nil)
    let subtitle = await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: nil)
    XCTAssertEqual(resource?.sites, "2")
    XCTAssertEqual(subtitle?.sites, "1")
    for try await _ in api.searchTitleStream(keyword: "电影", sites: resource?.sites) {}
    _ = try await api.searchSubtitles(XCTUnwrap(subtitle))
    XCTAssertEqual(FeaturePermissionProtocol.requests.suffix(2).map { url in
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "sites" }?.value
    }, ["2", "1"])
    XCTAssertEqual(settings.defaultSearchSites, [2, 3])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [1, 3])
  }

  func testLegacyRSSReselectionUnblocksResourceAndSubtitleShortcuts() async {
    let api = service(user(categories: ["search": true]), version: "v3.3.4", mode: "rssInactive")
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [2]
    settings.defaultSubtitleSearchSites = [2, 9]
    await settings.loadSites()
    XCTAssertEqual(settings.availableSites.map(\.id), [1])
    XCTAssertEqual(settings.defaultSearchSites, [2])
    XCTAssertTrue(settings.needsSiteSelection(settings.defaultSearchSites))
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [2, 9])
    XCTAssertEqual(settings.siteChoiceScope.hiddenSelections([9]).map(\.label), ["站点 9（状态未知）"])
    settings.defaultSearchSites.insert(1)
    settings.defaultSubtitleSearchSites.insert(1)
    XCTAssertEqual(settings.defaultSearchSites, [1])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [1, 2, 9], "RSS 未返回的 9 仍可能可用，普通勾选保留停用的 2")
    let handler = MediaActionHandler(apiService: api)
    let media = MediaInfo(tmdb_id: 17, title: "电影", type: "电影")
    let resource = await handler.searchResourcesTargetUsingDefaultSites(for: media, source: nil)
    let subtitle = await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: nil)
    XCTAssertEqual(resource?.sites, "1")
    XCTAssertEqual(subtitle?.sites, "1,9")
    XCTAssertTrue(FeaturePermissionProtocol.requests.allSatisfy { $0.lastPathComponent == "rss" })
  }

  func testFullSiteListRetainsUnknownFlagsInSettingsAndPageSelection() async {
    let api = service(user(), mode: "sparseSites")
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [1, 2, 3, 4, 9]
    settings.defaultSubtitleSearchSites = [1, 2, 4]
    await settings.loadSites()
    XCTAssertEqual(settings.availableSites.map(\.id), [1])
    XCTAssertEqual(settings.defaultSearchSites, [1, 2, 3, 4])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [1, 2, 4])
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [1, 2, 3, 4, 9]
    await filter.loadSites()
    XCTAssertEqual(filter.siteScope.range, .all)
    XCTAssertEqual(filter.selectedSites, [1, 2, 3, 4])
    XCTAssertEqual(filter.submission(for: .resource), .sites("1"))
    XCTAssertEqual(filter.editedSelection([1, 2, 3, 4, 9]), [1, 2, 3, 4])
    filter.selectedSites = [2, 3]
    XCTAssertEqual(filter.siteQuery(for: .subtitle), .needsSelection)
  }

  func testPendingVersionOnlyReplacesDisabledSitesOnDeliberateReselection() async {
    let api = service(user(), version: nil, mode: "full")
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [3]
    settings.defaultSubtitleSearchSites = [3, 9]
    await settings.loadSites()
    XCTAssertEqual(settings.defaultSearchSites, [3])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [3, 9])
    XCTAssertTrue(settings.needsSiteSelection([3]))
    settings.defaultSearchSites.insert(1)
    settings.defaultSubtitleSearchSites.insert(2)
    XCTAssertEqual(settings.defaultSearchSites, [1])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [2, 3, 9])
    let filter = SiteFilterViewModel(apiService: api)
    await filter.loadSites()
    XCTAssertEqual(filter.submission(for: .resource), .sites("1"))
    XCTAssertEqual(filter.submission(for: .subtitle), .sites("2,3,9"))
  }

  func testHiddenSiteChoicesRequireExplicitReplacementWithoutBroadeningToAll() async throws {
    let api = service(user(), version: nil, mode: "full")
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [1, 3]
    settings.defaultSubtitleSearchSites = [1, 3]
    await settings.loadSites()
    let scope = settings.siteChoiceScope
    XCTAssertFalse(scope.canFilterSelection)
    XCTAssertEqual(scope.resolve(settings.defaultSearchSites), .sites("1,3"))
    XCTAssertFalse(settings.needsSiteSelection(settings.defaultSearchSites))
    let handler = MediaActionHandler(apiService: api)
    let media = MediaInfo(tmdb_id: 17, title: "电影", type: "电影")
    let resource = await handler.searchResourcesTargetUsingDefaultSites(for: media, source: nil)
    let subtitle = await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: nil)
    XCTAssertEqual(resource?.sites, "1,3")
    XCTAssertEqual(subtitle?.sites, "1,3")
    XCTAssertEqual(scope.hiddenSelections([9]).map(\.label), ["站点 9（状态未知）"])
    XCTAssertEqual(scope.hiddenSelections(settings.defaultSearchSites).map(\.label), ["三（已停用）"])
    settings.defaultSearchSites = try XCTUnwrap(scope.visibleSelection(settings.defaultSearchSites))
    XCTAssertEqual(settings.defaultSearchSites, [1])
    XCTAssertEqual(scope.resolve(settings.defaultSearchSites), .sites("1"))
    settings.defaultSubtitleSearchSites.remove(1)
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [3])
    XCTAssertEqual(scope.hiddenSelections(settings.defaultSubtitleSearchSites).map(\.id), [3])
    XCTAssertNil(scope.visibleSelection(settings.defaultSubtitleSearchSites))
    XCTAssertEqual(scope.resolve(settings.defaultSubtitleSearchSites), .needsSelection)
    settings.defaultSubtitleSearchSites.insert(2)
    XCTAssertEqual(scope.resolve(settings.defaultSubtitleSearchSites), .sites("2"))
  }

  func testUnknownSiteIsVisibleAndCanBeRemovedWithoutLosingValidChoice() async throws {
    let api = service(user(), mode: "sparseSites")
    let settings = SystemViewModel(apiService: api)
    let previous = settings.defaultSearchSites
    defer { settings.defaultSearchSites = previous }
    settings.defaultSearchSites = [1, 3]
    await settings.loadSites()
    settings.defaultSearchSites.remove(1)
    let scope = settings.siteChoiceScope
    XCTAssertEqual(scope.resolve(settings.defaultSearchSites), .needsSelection)
    XCTAssertEqual(scope.hiddenSelections(settings.defaultSearchSites).map(\.label), ["空值（状态未知）"])
    settings.defaultSearchSites.insert(1)
    XCTAssertEqual(settings.defaultSearchSites, [1, 3])
    settings.defaultSearchSites = try XCTUnwrap(scope.visibleSelection(settings.defaultSearchSites))
    XCTAssertEqual(settings.siteChoiceLabel(settings.defaultSearchSites), "启用")
    XCTAssertEqual(scope.resolve(settings.defaultSearchSites), .sites("1"))
  }

  func testMissingLibrarySearchTargetSkipsSiteQueryAfterResolution() async {
    let api = service(user(), mode: "empty")
    let handler = MediaActionHandler(apiService: api)
    let item = MediaInfo(title: " \n", type: "电影")
    let resource = await handler.searchResourcesTargetUsingDefaultSites(for: item, recognizeIfNeeded: true, source: nil)
    let subtitle = await handler.subtitleSearchRequestUsingDefaultSites(for: item, source: nil)
    XCTAssertNil(resource)
    XCTAssertNil(subtitle)
    XCTAssertTrue(FeaturePermissionProtocol.requests.isEmpty)
    let identified = await handler.subtitleSearchRequestUsingDefaultSites(
      for: item, resolveIdentity: { MediaInfo(tmdb_id: 603, type: "电影") }, source: nil)
    XCTAssertEqual(identified?.initialMediaIdentity?.mediaKey, "tmdb:603")
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site"])
  }

  func testFirstSiteLoadBlocksSearchAndDetailUntilScopeIsKnown() async throws {
    let api = service(user(), mode: "late")
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [2, 9]
    settings.defaultSubtitleSearchSites = [9]
    let search = SearchViewModel(apiService: api)
    search.query = "电影"
    search.searchType = .resource
    XCTAssertFalse(search.canSubmitSearch)
    let detail = MediaDetailViewModel(detail: MediaInfo(tmdb_id: 17, title: "电影", type: "电影"), apiService: api)
    for filter in [search.siteFilter, detail.siteFilter] {
      let load = Task { await filter.loadSites() }
      defer { load.cancel() }
      let deadline = ContinuousClock.now + .seconds(3)
      while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      let held = try XCTUnwrap(FeaturePermissionProtocol.takePending())
      XCTAssertEqual(filter.submission(for: .resource), .loading)
      XCTAssertEqual(filter.submission(for: .subtitle), .loading)
      if filter === search.siteFilter {
        let history = api.accountData.recentSearches
        for type in [SearchType.resource, .subtitle] {
          let feedback = NotificationManager(manager: api.fixtureManager)
          search.searchType = type
          XCTAssertFalse(search.canSubmitSearch)
          await search.applyRecentSearch("其他片名")
          XCTAssertEqual(search.query, "电影")
          XCTAssertFalse(feedback.isShowing)
          await search.submitCurrentSearch()
          XCTAssertTrue(feedback.isShowing)
          XCTAssertTrue(feedback.message.contains("正在加载站点"))
          XCTAssertEqual(api.accountData.recentSearches, history)
          await search.autoSearch()
        }
        XCTAssertNil(search.pagedSearch)
        XCTAssertNil(search.subtitleSearch)
        search.searchType = .unified
        XCTAssertTrue(search.canSubmitSearch)
      }
      held.finishSiteOptions(id: 2)
      await load.value
      XCTAssertEqual(filter.submission(for: .resource), .sites("2"))
      XCTAssertEqual(filter.siteQuery(for: .subtitle), .needsSelection)
    }
    XCTAssertTrue(FeaturePermissionProtocol.requests.allSatisfy { !$0.path.contains("/search/") })
    search.searchType = .resource
    XCTAssertTrue(search.canSubmitSearch)
    await search.submitCurrentSearch()
    XCTAssertEqual(search.pagedSearch?.query.sites, "2")
    search.cancelPagedSearch()
  }

  func testInitialSiteFailureReleasesSubmissionWithoutBroadeningSelection() async {
    let api = service(user(), mode: "failed")
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = [9]
    await filter.loadSites()
    XCTAssertEqual(filter.siteReloadTitle, "服务器暂时不可用，请稍后再试 重新加载")
    XCTAssertEqual(filter.submission(for: .subtitle), .sites("9"))
  }

  func testCancelledFirstSiteLoadWithDefaultsReleasesWaitAndAllowsReload() async throws {
    let api = service(user(), mode: "late")
    let settings = SystemViewModel(apiService: api)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [1, 2]
    settings.defaultSubtitleSearchSites = [2]
    let search = SearchViewModel(apiService: api)
    search.searchType = .resource
    search.query = "电影"
    let filter = search.siteFilter
    let first = Task { await filter.loadSites() }
    let deadline = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(search.canSubmitSearch)
    XCTAssertTrue(filter.isLoadingSites)
    first.cancel()
    await first.value
    XCTAssertFalse(filter.isLoadingSites)
    XCTAssertFalse(filter.hasLoadedSites)
    XCTAssertNotNil(filter.siteLoadError)
    XCTAssertEqual(filter.siteReloadTitle, "站点加载已中断。 重新加载")
    XCTAssertTrue(search.canSubmitSearch)
    XCTAssertEqual(filter.submission(for: .resource), .sites("1,2"))
    XCTAssertEqual(filter.submission(for: .subtitle), .sites("2"))

    let retry = Task { await filter.loadSites() }
    defer { retry.cancel() }
    let retryDeadline = ContinuousClock.now + .seconds(3)
    while (FeaturePermissionProtocol.requests.count < 2 || !FeaturePermissionProtocol.waitingForResponse)
      && ContinuousClock.now < retryDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(search.canSubmitSearch)
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions()
    await retry.value
    XCTAssertNil(filter.siteLoadError)
    XCTAssertEqual(filter.siteReloadTitle, "重新加载")
    XCTAssertEqual(filter.submission(for: .resource), .sites("2"))
  }

  func testCancelledSearchTabLoadDoesNotBlockImmediateReentry() async throws {
    let api = service(user(), mode: "reenter")
    let filter = SearchViewModel(apiService: api).siteFilter
    filter.selectedSites = []
    var firstPublished = false
    let first = Task { await filter.loadSites { _ in firstPublished = true } }
    defer { first.cancel() }
    let deadline = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(FeaturePermissionProtocol.waitingForResponse)
    XCTAssertTrue(filter.isLoadingSites)
    first.cancel()
    // 同一主线程轮次立即重入，旧等待者尚未退出。底层请求可继续供新页面使用。
    let response = Task { @MainActor in
      await first.value
      let loading = filter.isLoadingSites
      FeaturePermissionProtocol.takePending()?.finishSiteOptions()
      return loading
    }
    var published = false
    await filter.loadSites { _ in published = true }
    let waitedForResponse = await response.value
    XCTAssertTrue(waitedForResponse)
    XCTAssertFalse(firstPublished)
    XCTAssertTrue(published)
    XCTAssertFalse(filter.isLoadingSites)
    XCTAssertNil(filter.siteLoadError)
    XCTAssertEqual(filter.availableSites.map(\.id), [2])
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"))
    XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("2"))
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site"])
  }

  func testRefreshKeepsAllEnabledSitesOnlyWithinTheSameScopeAndSource() async throws {
    let api = service(user(), mode: "refresh")
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = []
    await filter.loadSites()
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("1,2"))
    let refresh = Task { await filter.loadSites() }
    defer { refresh.cancel() }
    let deadline = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(filter.isLoadingSites)
    XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("1,2"))
    XCTAssertEqual(filter.submission(for: .resource), .sites("1,2"))
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).failRefresh()
    await refresh.value
    XCTAssertNotNil(filter.siteLoadError)
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("1,2"))
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.4")
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites(nil))
    XCTAssertTrue(filter.availableSites.isEmpty)
    api.replaceSessionForTesting(baseURL: "https://permissions.local/other", token: "other", currentUser: user())
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites(nil))
  }

  func testSettingsReloadFromUnconfirmedVersionUsesSiteWithoutTrimmingPreferences() async {
    let api = service(user(categories: ["search": true]), version: nil)
    let model = SystemViewModel(apiService: api)
    let previous = model.defaultSearchSites
    defer { model.defaultSearchSites = previous }
    model.defaultSearchSites = [2, 3]
    await model.loadSites()
    XCTAssertEqual(model.availableSites.map(\.id), [1, 2])
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    await model.loadSites()
    XCTAssertEqual(model.availableSites.map(\.id), [1, 2])
    XCTAssertEqual(model.defaultSearchSites, [2, 3])
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site", "site"])
  }

  func testVersionLostDuringSiteRefreshDoesNotPublishOptionsAsFullConfiguration() async throws {
    let api = service(user(categories: ["search": true]), mode: "refresh")
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = []
    await filter.loadSites()
    let refresh = Task { await filter.loadSites() }
    defer { refresh.cancel() }
    let deadline = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    api.settingsForTesting = nil
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions()
    let retry = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < retry {
      try await Task.sleep(for: .milliseconds(10))
    }
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions()
    await refresh.value
    XCTAssertEqual(filter.siteScope.range, .enabled)
    XCTAssertEqual(filter.availableSites.map(\.id), [2])
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"))
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site", "site", "site"])
  }

  func testEachSiteWaiterChecksSourceAgainBeforePublishing() async throws {
    let api = service(user(categories: ["search": true]), version: nil, mode: "late")
    let first = SiteFilterViewModel(apiService: api)
    let second = SiteFilterViewModel(apiService: api)
    var results: [[Int]] = []
    // 两个调用方共用第一次 /site/ 请求。版本补齐后，另一个等待者必须重读。
    let publish: (SearchSiteScope) -> Void = { scope in
      XCTAssertEqual(scope.range, .enabled)
      results.append(scope.sites.map(\.id))
      if results.count == 1 { api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5") }
    }
    let initial = Task { await first.loadSites(onSuccess: publish) }
    let secondLoad = Task { await second.loadSites(onSuccess: publish) }
    defer {
      initial.cancel()
      secondLoad.cancel()
    }
    let deadline = ContinuousClock.now + .seconds(3)
    while !(first.isLoadingSites && second.isLoadingSites && FeaturePermissionProtocol.waitingForResponse)
      && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(first.isLoadingSites && second.isLoadingSites)
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site"])
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions(id: 1)
    let retry = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < retry {
      try await Task.sleep(for: .milliseconds(10))
    }
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions()
    await initial.value
    await secondLoad.value
    XCTAssertEqual(results, [[1], [2]])
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site", "site"])
    XCTAssertEqual([first, second].filter { $0.siteScope.range == .unavailable }.count, 1)
    XCTAssertEqual([first, second].filter { $0.siteScope.resolve([]) == .sites("2") }.count, 1)
  }

  func testVersionConfirmedWhileLoadingSiteUsesEnabledSearchSites() async throws {
    let api = service(user(categories: ["search": true]), version: nil, mode: "late")
    let filter = SiteFilterViewModel(apiService: api)
    filter.selectedSites = []
    let load = Task { await filter.loadSites() }
    defer { load.cancel() }
    let deadline = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions()
    let retry = ContinuousClock.now + .seconds(3)
    while !FeaturePermissionProtocol.waitingForResponse && ContinuousClock.now < retry {
      try await Task.sleep(for: .milliseconds(10))
    }
    try XCTUnwrap(FeaturePermissionProtocol.takePending()).finishSiteOptions()
    await load.value
    XCTAssertEqual(filter.siteScope.range, .enabled)
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("2"))
    XCTAssertEqual(FeaturePermissionProtocol.requests.map(\.lastPathComponent), ["site", "site"])
  }

  func testOnlyConfirmedFullResponseCanRemoveSavedSites() async throws {
    for (mode, version, expected) in [
      ("options", "v3.3.5", [1, 3, 9]), ("empty", "v3.3.5", [1, 3, 9]),
      ("failed", "v3.3.5", [1, 3, 9]), ("full", "v3.3.5", [1, 3]),
      ("options", "v3.3.4", [1, 3, 9]), ("full", "v3.3.4", [1, 3]),
      ("full", nil, [1, 3, 9]),
    ] {
      let api = service(user(), version: version, mode: mode)
      let settings = SystemViewModel(apiService: api)
      settings.defaultSearchSites = [1, 3, 9]
      await settings.loadSites()
      XCTAssertEqual(settings.defaultSearchSites.sorted(), expected, "\(mode) @ \(version ?? "nil")")
      XCTAssertEqual(settings.siteLoadError != nil, mode == "failed")
      settings.defaultSearchSites = []
    }
    for mode in ["options", "empty"] {
      let upgradedLegacy = service(
        user(["manage.site": false], categories: ["search": true, "manage": true]),
        version: "v3.3.4", mode: mode)
      let upgradedScope = try await upgradedLegacy.fetchSearchableSites()
      XCTAssertEqual(upgradedScope.range, .enabled, mode)
      XCTAssertEqual(upgradedScope.normalized([1, 3, 9]), [1, 3, 9], mode)
    }
    let legacy = service(user(categories: ["search": true]), version: "v3.3.4")
    let legacyScope = try await legacy.fetchSearchableSites()
    XCTAssertEqual(legacyScope.range, .subscription)
    XCTAssertEqual(legacyScope.resolve([]), .sites(nil))
    XCTAssertEqual(legacyScope.sites.map(\.id), [1])
    let unconfirmed = service(user(categories: ["search": true]), version: nil)
    let unconfirmedScope = try await unconfirmed.fetchSearchableSites()
    XCTAssertEqual(unconfirmedScope.range, .enabled)
    XCTAssertEqual(unconfirmedScope.resolve([]), .sites("1,2"))
    XCTAssertEqual(unconfirmedScope.sites.map(\.id), [1, 2])
  }

  func testMemberRuleQueriesKeepValidGroupsAndApplyValidRulesAmongSparseEntries() async throws {
    let api = service(user(), mode: "sparse")
    let editor = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 3, name: "订阅", type: "电影", tmdbid: 17), apiService: api)
    let loaded = await editor.loadData()
    await editor.filterGroupTask?.value
    XCTAssertTrue(loaded)
    XCTAssertNil(editor.filterGroupWarning)
    XCTAssertEqual(editor.ruleOptions.filterGroups.map(\.name), ["首选", "备选"])
    let settings = SystemViewModel(apiService: api)
    settings.selectedHardFilterRuleId = "keep"
    defer { settings.selectedHardFilterRuleId = nil }
    await settings.loadCustomFilterRules()
    XCTAssertEqual(settings.customFilterRules.map(\.id), ["keep", "another"])
    XCTAssertEqual(settings.selectedHardFilterRuleId, "keep")
    let rows = try JSONDecoder().decode([Context].self, from: Data(
      #"[{"torrent_info":{"title":"电影 2160p"}},{"torrent_info":{"title":"电影 720p"}}]"#.utf8))
    let filtered = try await CustomFilterService.applyHardAndSoftFilter(to: rows, using: api)
    XCTAssertEqual(filtered.compactMap { $0.torrent_info?.title }, ["电影 2160p"])
  }

  func testFailedMemberRuleListDoesNotClearSavedFilter() async {
    let api = service(user(), mode: "invalid-rule-list")
    let settings = SystemViewModel(apiService: api)
    settings.selectedHardFilterRuleId = "keep"
    defer { settings.selectedHardFilterRuleId = nil }
    await settings.loadCustomFilterRules()
    XCTAssertTrue(settings.rulesLoadFailed)
    XCTAssertEqual(settings.selectedHardFilterRuleId, "keep")
  }

  func testMemberRuleQueriesAndMissingFilterCleanup() async throws {
    let api = service(user(), version: "v3.0.0")
    let settings = SystemViewModel(apiService: api)
    settings.selectedHardFilterRuleId = "missing"
    settings.selectedSoftFilterRuleId = "kept"
    defer {
      settings.selectedHardFilterRuleId = nil
      settings.selectedSoftFilterRuleId = nil
    }
    await settings.loadCustomFilterRules()
    XCTAssertNil(settings.selectedHardFilterRuleId)
    XCTAssertEqual(settings.selectedSoftFilterRuleId, "kept")
    XCTAssertEqual(settings.customFilterRules.map(\.id), ["kept"])
    let groups = try await api.fetchFilterRuleGroups()
    XCTAssertEqual(groups.first?.name, "首选")
    XCTAssertEqual(FeaturePermissionProtocol.requests.compactMap(\.query), ["include_group_refs=false", "include_usage=false"])
  }

  func testLibraryPermissionKeyUpdatesFingerprintAndLoginAccessibility() {
    let libraryOnly = user(categories: ["library": true])
    let libraryDenied = user(categories: ["library": false])
    let adminDenied = user(categories: ["library": false], admin: true)

    XCTAssertTrue(libraryOnly.canAccess(.library))
    XCTAssertTrue(libraryOnly.hasLoginAccessibleFeature)
    XCTAssertFalse(libraryDenied.canAccess(.library))
    XCTAssertFalse(libraryDenied.hasLoginAccessibleFeature)
    XCTAssertNotEqual(libraryOnly.userPermissions.fingerprint, libraryDenied.userPermissions.fingerprint)
    XCTAssertTrue(adminDenied.canAccess(.library))
    XCTAssertEqual(adminDenied.userPermissions.fingerprint, user(categories: ["library": true], admin: true).userPermissions.fingerprint)
  }

  func testLibraryPermissionVersionBoundariesAndLatestMediaShiftAt342() {
    let discoveryOnly = user(categories: ["discovery": true, "search": true, "subscribe": true])
    let explicitDenied = user(categories: ["discovery": true, "search": true, "subscribe": true, "library": false])
    let libraryOnly = user(categories: ["library": true])
    let subscribeOnly = user(categories: ["subscribe": true])
    let none = user(categories: [:])
    let admin = user(categories: ["library": false], admin: true)

    // v3.4.2 与热修复：全部媒体库接口、最近入库与查库均只认 library
    for raw in ["v3.4.2", "v3.4.2-1", "v3.5.0"] {
      let version = BackendVersion(raw)
      for denied in [discoveryOnly, explicitDenied] {
        let policy = AccessPolicy(user: denied, version: version)
        XCTAssertFalse(policy.canAccessLibrary, raw)
        XCTAssertTrue(policy.isLibraryPermissionDenied, raw)
        XCTAssertFalse(policy.canShowLibraryTab, raw)
        XCTAssertFalse(policy.canReadLatestMedia, raw)
        XCTAssertFalse(policy.canCheckLibraryExists, raw)
        XCTAssertFalse(policy.canCheckMissingSeasons, raw)
      }
      let granted = AccessPolicy(user: libraryOnly, version: version)
      XCTAssertTrue(granted.canAccessLibrary, raw)
      XCTAssertFalse(granted.isLibraryPermissionDenied, raw)
      XCTAssertTrue(granted.canShowLibraryTab, raw)
      XCTAssertTrue(granted.canReadLatestMedia, raw)
      XCTAssertTrue(granted.canCheckLibraryExists, raw)
      XCTAssertTrue(granted.canCheckMissingSeasons, raw)

      let adminPolicy = AccessPolicy(user: admin, version: version)
      XCTAssertTrue(adminPolicy.canAccessLibrary, raw)
      XCTAssertFalse(adminPolicy.isLibraryPermissionDenied, raw)
      XCTAssertTrue(adminPolicy.canShowLibraryTab, raw)
      XCTAssertTrue(adminPolicy.canReadLatestMedia, raw)
      XCTAssertTrue(adminPolicy.canCheckLibraryExists, raw)
      XCTAssertTrue(adminPolicy.canCheckMissingSeasons, raw)
    }

    // v3.4.0–v3.4.1（含刷新暂时失败）：无 library 分类，最近入库按 discovery，exists 按 discovery|search.resource|subscribe
    for version in [BackendVersion("v3.4.0"), BackendVersion("v3.4.1"), BackendVersion("v3.4.1").afterRefreshFailure] {
      let discovery = AccessPolicy(user: discoveryOnly, version: version)
      XCTAssertTrue(discovery.canAccessLibrary)
      XCTAssertFalse(discovery.isLibraryPermissionDenied)
      XCTAssertTrue(discovery.canShowLibraryTab)
      XCTAssertTrue(discovery.canReadLatestMedia)
      XCTAssertTrue(discovery.canCheckLibraryExists)
      XCTAssertTrue(discovery.canCheckMissingSeasons)

      let sub = AccessPolicy(user: subscribeOnly, version: version)
      XCTAssertTrue(sub.canAccessLibrary)
      XCTAssertFalse(sub.canReadLatestMedia)
      XCTAssertTrue(sub.canCheckLibraryExists)
      XCTAssertTrue(sub.canCheckMissingSeasons)

      let empty = AccessPolicy(user: none, version: version)
      XCTAssertTrue(empty.canAccessLibrary)
      XCTAssertFalse(empty.canReadLatestMedia)
      XCTAssertFalse(empty.canCheckLibraryExists)
      XCTAssertTrue(empty.canCheckMissingSeasons)
    }

    // v3.3.10 及更早版本：无操作权限限制
    for version in [BackendVersion("v3.3.10"), BackendVersion("v3.3.10").afterRefreshFailure] {
      let empty = AccessPolicy(user: none, version: version)
      XCTAssertTrue(empty.canAccessLibrary)
      XCTAssertTrue(empty.canReadLatestMedia)
      XCTAssertTrue(empty.canCheckLibraryExists)
      XCTAssertTrue(empty.canCheckMissingSeasons)
    }

    // 冷启动待核实：显式 library:false 或缓存版本 >= v3.4.2 立即拒绝；< v3.4.2 保留读取目录入口，写操作与查库等待确认
    let pendingOld = BackendVersion("v3.4.1").pending
    let pendingDiscovery = AccessPolicy(user: discoveryOnly, version: pendingOld)
    XCTAssertTrue(pendingDiscovery.canShowLibraryTab)
    XCTAssertTrue(pendingDiscovery.canAccessLibraryForReading)
    XCTAssertFalse(pendingDiscovery.canAccessLibrary)
    XCTAssertFalse(pendingDiscovery.isLibraryPermissionDenied)
    XCTAssertFalse(pendingDiscovery.canReadLatestMedia)
    XCTAssertFalse(pendingDiscovery.canCheckLibraryExists)

    let pendingNew = BackendVersion("v3.4.2").pending
    let pendingNewDiscovery = AccessPolicy(user: discoveryOnly, version: pendingNew)
    XCTAssertFalse(pendingNewDiscovery.canShowLibraryTab)
    XCTAssertFalse(pendingNewDiscovery.canAccessLibraryForReading)
    XCTAssertFalse(pendingNewDiscovery.canAccessLibrary)
    XCTAssertTrue(pendingNewDiscovery.isLibraryPermissionDenied)

    let pendingDenied = AccessPolicy(user: explicitDenied, version: .unknown)
    XCTAssertFalse(pendingDenied.canShowLibraryTab)
    XCTAssertFalse(pendingDenied.canAccessLibraryForReading)
    XCTAssertFalse(pendingDenied.canAccessLibrary)
    XCTAssertTrue(pendingDenied.isLibraryPermissionDenied)

    let pendingGranted = AccessPolicy(user: libraryOnly, version: .unknown)
    XCTAssertTrue(pendingGranted.canShowLibraryTab)
    XCTAssertTrue(pendingGranted.canAccessLibraryForReading)
    XCTAssertTrue(pendingGranted.canAccessLibrary)
    XCTAssertTrue(pendingGranted.canReadLatestMedia)
    XCTAssertTrue(pendingGranted.canCheckLibraryExists)
  }

  func testLibraryPermissionGatesProductionEntriesAndTabsAt342() async throws {
    let denied = user(categories: ["discovery": true, "search": true, "subscribe": true, "library": false])
    let api = service(denied, version: "v3.4.2")
    let availability = api.playbackAvailability

    XCTAssertFalse(availability.isSupported)
    XCTAssertFalse(availability.canReadMediaRows)
    XCTAssertFalse(availability.canBrowseLibraries)
    XCTAssertFalse(availability.offers(mediaType: "电影", userEnabled: true))
    XCTAssertTrue(availability.isLibraryPermissionDenied)
    XCTAssertEqual(availability.versionRequirementText(rawVersion: "v3.4.2").summary, "缺少权限")
    XCTAssertTrue(availability.versionRequirementText(rawVersion: "v3.4.2").detail.contains("媒体库与播放权限"))
    XCTAssertEqual(SystemViewModel.playbackSettingRows(availability: availability, inAppPlaybackEnabled: true, offersDiscSearch: false), [.versionRequirement])
    XCTAssertEqual(SystemViewModel.playbackPreferenceSections(availability: availability, inAppPlaybackEnabled: true), [])
    XCTAssertEqual(EpisodeTrialAvailability.memberRestriction(api), "当前账号没有媒体库与播放权限")

    // 媒体库 Tab 隐藏且默认落点切到推荐，而不是搜索或隐藏的媒体库
    let deniedTabs = ContentViewModel.visibleTabs(for: denied, backendVersion: BackendVersion("v3.4.2"))
    XCTAssertEqual(deniedTabs, [.search, .subscriptions, .recommend, .explore, .system])
    XCTAssertEqual(ContentViewModel.resolvedSelectedTab(.home, visibleTabs: deniedTabs), .recommend)

    let libraryOnly = user(categories: ["library": true])
    let libraryTabs = ContentViewModel.visibleTabs(for: libraryOnly, backendVersion: BackendVersion("v3.4.2"))
    XCTAssertEqual(libraryTabs, [.home, .system])
    XCTAssertEqual(ContentViewModel.resolvedSelectedTab(.home, visibleTabs: libraryTabs), .home)

    // 生产入口不向 /mediaserver/* 或 /media/status 发请求
    let home = HomeViewModel(apiService: api)
    await home.loadData()
    XCTAssertTrue(home.latestMedia.isEmpty)
    XCTAssertTrue(home.continueWatching.isEmpty)

    let movie = MediaInfo(tmdb_id: 17, source: "themoviedb", media_id: "17", title: "电影", type: "电影")
    let ref = try await api.fetchMediaServerItemRef(media: movie)
    XCTAssertNil(ref)
    XCTAssertFalse(api.canReadCardStatus)

    let series = MediaInfo(tmdb_id: 124, source: "themoviedb", media_id: "124", title: "剧集", type: "电视剧")
    let seasons = SubscribeSeasonViewModel(mediaInfo: series, apiService: api)
    await seasons.checkSeasonsStatus()
    XCTAssertFalse(seasons.isSeasonAvailabilityLoaded)
    XCTAssertTrue(seasons.seasonsNotExisted.isEmpty)

    // 写操作补核拒绝无 library 权限的账号
    XCTAssertThrowsError(try MutationRequirement.mediaFavorite.validate(from: .unknown, to: BackendVersion("v3.4.2"), user: denied))
    XCTAssertThrowsError(try MutationRequirement.watchMark(local: false).validate(from: .unknown, to: BackendVersion("v3.4.2"), user: denied))
    XCTAssertThrowsError(try MutationRequirement.episodeTrial.validate(from: .unknown, to: BackendVersion("v3.4.2"), user: denied))
    XCTAssertNoThrow(try MutationRequirement.mediaFavorite.validate(from: .unknown, to: BackendVersion("v3.4.2"), user: libraryOnly))

    // 播放协调器返回明确的权限错误，不误报版本过低
    let coordinator = api.sessionScope.playbackCoordinator
    await coordinator.play(.serverItem(serverName: "emby", itemID: "42"))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.libraryAccessDenied.errorDescription)

    XCTAssertTrue(FeaturePermissionProtocol.requests.isEmpty, "无 library 权限不应发出任何媒体库请求: \(FeaturePermissionProtocol.requests)")
  }

  func testContentViewModelHidesLibraryTabWhenBackendConfirms342WithoutLibraryPermission() {
    let manager = APIService.isolatedManager()
    let token = user(categories: ["discovery": true, "subscribe": true])
    manager.current.replaceSessionForTesting(
      baseURL: "https://permissions.local/tabs", token: token.access_token, currentUser: token)

    let content = ContentViewModel(manager: manager)
    XCTAssertTrue(content.visibleTabs.contains(.home))
    XCTAssertEqual(content.selectedTab, .home)

    manager.current.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.2")
    XCTAssertFalse(content.visibleTabs.contains(.home))
    XCTAssertEqual(content.selectedTab, .recommend)
  }

  func testSubscribeSeasonViewModelTracksMissingSeasonsAccessAcrossVersionChanges() async throws {
    let legacySubscriber = user(categories: ["discovery": true, "subscribe": true])
    let api = service(legacySubscriber, version: "v3.4.0", mode: "missing-seasons")
    var pending = api.session
    pending.backendVersion = pending.backendVersion.pending
    api.installBaseSettings(nil, state: pending, failure: nil)

    let seasonList = try JSONDecoder().decode([TmdbSeason].self, from: Data(#"[{"season_number":1}]"#.utf8))
    let series = MediaInfo(tmdb_id: 124, source: "themoviedb", media_id: "124", title: "剧集", type: "电视剧", season_info: seasonList)
    let seasons = SubscribeSeasonViewModel(mediaInfo: series, apiService: api)
    await seasons.loadData()
    XCTAssertFalse(seasons.isSeasonAvailabilityLoaded)
    XCTAssertTrue(seasons.seasonsNotExisted.isEmpty)
    XCTAssertFalse(FeaturePermissionProtocol.requests.contains { $0.path.hasSuffix("/mediaserver/notexists") })

    // 确认后端低于 v3.4.2 后自动补查分季缺失状态。
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    let deadline = ContinuousClock.now + .seconds(3)
    while !seasons.isSeasonAvailabilityLoaded && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(seasons.isSeasonAvailabilityLoaded)
    XCTAssertEqual(seasons.seasonsNotExisted[1], 1)

    // 确认升级到 v3.4.2 且未授 library 后清空已缓存的分季缺失状态。
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.2")
    XCTAssertFalse(seasons.isSeasonAvailabilityLoaded)
    XCTAssertTrue(seasons.seasonsNotExisted.isEmpty)
  }
}

private final class FeaturePermissionProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var recorded: [URL] = []
  nonisolated(unsafe) private static var pending: FeaturePermissionProtocol?
  static var waitingForResponse: Bool { lock.withLock { pending != nil } }
  static func takePending() -> FeaturePermissionProtocol? {
    lock.withLock {
      defer { pending = nil }
      return pending
    }
  }
  static var requests: [URL] { lock.withLock { recorded } }
  static func reset() { lock.withLock { recorded.removeAll() } }

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "permissions.local" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {
    Self.lock.withLock { if Self.pending === self { Self.pending = nil } }
  }

  func finishSiteOptions(id: Int = 2) {
    send(body: #"[{"id":\#(id),"name":"站点\#(id)","is_active":true}]"#, status: 200)
  }

  func failRefresh() {
    send(body: "{}", status: 500)
  }

  override func startLoading() {
    guard let url = request.url else { return }
    Self.lock.withLock { Self.recorded.append(url) }
    let path = url.path.split(separator: "/").dropFirst(3).joined(separator: "/")
    var status = 200
    let body: String
    switch path {
    case _ where url.pathComponents[1] == "denied": status = 403; body = "{}"
    case "subscribe/popular": body = #"[{"tmdb_id":7,"type":"电影","title":"热门订阅"}]"#
    case "site":
      if url.pathComponents[1] == "reenter" || url.pathComponents[1] == "late"
        || (url.pathComponents[1] == "refresh" && Self.requests.count > 1)
      {
        Self.lock.withLock { Self.pending = self }
        return
      }
      switch url.pathComponents[1] {
      case "failed": status = 500; body = "{}"
      case "empty": body = "[]"
      case "sparseSites":
        body = #"""
          [{"id":1,"name":"启用","is_active":true},{"id":2,"name":"未返回"},
           {"id":3,"name":"空值","is_active":null},{"id":4,"name":"停用","is_active":false}]
          """#
      case "full": body = #"[{"id":1,"name":"一","is_active":true},{"id":2,"name":"二","is_active":true},{"id":3,"name":"三","is_active":false}]"#
      default: body = #"[{"id":1,"name":"一","is_active":true},{"id":2,"name":"二","is_active":true}]"#
      }
    case "site/rss":
      if url.pathComponents[1] == "late" {
        Self.lock.withLock { Self.pending = self }
      } else if url.pathComponents[1] == "rssInactive" {
        send(body: #"[{"id":1,"name":"一","is_active":true},{"id":2,"name":"二","is_active":false}]"#, status: 200)
      } else {
        finishSiteOptions(id: 1)
      }
      return
    case "download/clients": body = "[]"
    case "download/add": body = #"{"success":true}"#
    case "download/paths": body = "[]"
    case "rule/custom" where url.pathComponents[1] == "invalid-rule-list":
      body = #"{"success":true,"data":{"count":0}}"#
    case "rule/custom" where url.pathComponents[1] == "sparse":
      body = #"""
        {"success":true,"data":{"rules":[
          {"id":"keep","name":"高清","include":"2160p"},{"id":"no-name"},{"id":"null","name":null},
          {"id":"blank","name":""},{"name":"无 ID"},{"id":"","name":"空 ID"},{"id":"another","name":"其他"}
        ]}}
        """#
    case "rule/groups" where url.pathComponents[1] == "sparse":
      body = #"{"success":true,"data":{"rule_groups":[{"name":"首选"},{},{"name":null},{"name":""},{"name":"备选"}]}}"#
    case "rule/custom": body = #"{"success":true,"data":{"rules":[{"id":"kept","name":"保留"}]}}"#
    case "rule/groups": body = #"{"success":true,"data":{"rule_groups":[{"name":"首选"}]}}"#
    case "subscribe": body = #"[{"id":1,"name":"电影","type":"电影"},{"id":2,"name":"剧集","type":"电视剧"}]"#
    case "search/title/stream": body = "data: {\"type\":\"done\"}\n\n"
    case "media/124" where url.pathComponents[1] == "season":
      body = #"{"tmdb_id":124,"title":"分季未完成","type":"电视剧","season_info":[{"season_number":1}]}"#
    case "mediaserver/notexists" where url.pathComponents[1] == "season":
      Self.lock.withLock { Self.pending = self }
      return
    case "mediaserver/notexists" where url.pathComponents[1] == "missing-seasons":
      body = #"[{"season":1,"episodes":[2],"total_episode":2,"start_episode":1}]"#
    case "media/17": body = #"{"tmdb_id":17,"title":"订阅资料","type":"电影"}"#
    case let other where other.hasPrefix("search/subtitle/") || other.hasPrefix("discover/"): body = "[]"
    default: status = 404; body = "{}"
    }
    send(body: body, status: status)
  }

  private func send(body: String, status: Int) {
    guard let url = request.url else { return }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
