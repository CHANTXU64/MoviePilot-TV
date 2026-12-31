import Combine
import Foundation
import SwiftUI
import XCTest

@testable import MoviePilot_TV

private enum SearchViewModelTestFailure: Error, LocalizedError {
  case timedOut(String)

  var errorDescription: String? {
    switch self {
    case .timedOut(let description):
      return "Timed out waiting for \(description)"
    }
  }
}

private actor SearchAsyncGate {
  private var isOpen = false

  func wait() async {
    while !isOpen {
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func open() {
    isOpen = true
  }
}

/// 资源搜索流的终止形态：done（成功收尾）/ error（业务失败）/ eof（无终止断开）。
private enum SearchStreamTermination {
  case done
  case error
  case eof
}

@MainActor
private func drainSearchDefaultsNotifications() async {
  await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
    DispatchQueue.main.async {
      continuation.resume()
    }
  }
}

private func restoreSearchDefaultsArray(_ value: [Any]?, forKey key: String) {
  if let value {
    UserDefaults.standard.set(value, forKey: key)
  } else {
    UserDefaults.standard.removeObject(forKey: key)
  }
}

private func restoreSearchDefaultsString(_ value: String?, forKey key: String) {
  if let value {
    UserDefaults.standard.set(value, forKey: key)
  } else {
    UserDefaults.standard.removeObject(forKey: key)
  }
}

private func withTimeout<T: Sendable>(
  _ description: String,
  seconds: TimeInterval = 2,
  operation: @escaping @Sendable () async -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask {
      await operation()
    }
    group.addTask {
      try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      throw SearchViewModelTestFailure.timedOut(description)
    }

    let result = try await group.next()!
    group.cancelAll()
    return result
  }
}

@MainActor
final class SearchViewModelTests: XCTestCase {
  @MainActor
  func testSearchViewModelForwardsSiteFilterChangesToParent() {
    let client = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    defer { snapshot.restore(to: client) }

    let viewModel = SearchViewModel(apiService: client)
    let changeReceived = expectation(description: "父 VM 收到 siteFilter 变化")
    let cancellable = viewModel.objectWillChange.sink { _ in
      changeReceived.fulfill()
    }
    defer { cancellable.cancel() }

    viewModel.siteFilter.selectedSites = [1]

    wait(for: [changeReceived], timeout: 1)
  }

  func testOlderUnifiedSearchCompletionDoesNotClearLoadingForNewerSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    let oldSearchGate = SearchAsyncGate()
    let newSearchGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(oldSearchGate, forQuery: "old")
    await SearchViewModelURLProtocol.stub.setGate(newSearchGate, forQuery: "new")

    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"

    let oldSearchTask = Task { @MainActor in
      await viewModel.autoSearch()
    }
    defer { oldSearchTask.cancel() }

    try await withTimeout("old search request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "old")
    }

    viewModel.query = "new"
    let newSearchTask = Task { @MainActor in
      await viewModel.autoSearch()
    }
    defer { newSearchTask.cancel() }

    try await withTimeout("new search request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "new")
    }

    await oldSearchGate.open()
    try await withTimeout("old search to finish after new search starts") {
      await oldSearchTask.value
    }

    XCTAssertEqual(
      viewModel.unifiedQuery, "",
      "被取代的旧检索不得把自己的检索词写成当前结果的检索词")
    XCTAssertTrue(
      viewModel.isLoading,
      "A stale unified search must not clear loading while a newer search is still running."
    )
    XCTAssertFalse(
      viewModel.hasSearched,
      "A stale unified search must not mark a newer in-flight search as completed."
    )

    await newSearchGate.open()
    try await withTimeout("new search to finish") {
      await newSearchTask.value
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertTrue(viewModel.hasSearched)
    XCTAssertEqual(viewModel.unifiedQuery, "new", "结果换入后才更新显示的检索词")
    let bestResultTitles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item {
        return media.title
      }
      return nil
    }
    XCTAssertEqual(bestResultTitles, ["New Result"])
    let shareRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/subscribe/shares"
    )
    XCTAssertEqual(
      shareRequestCount,
      0,
      "Unified search should not auto-load subscription shares for a user without subscribe permission."
    )
  }

  func testNewUnifiedSearchKeepsPreviousBestResultsWhileInFlight() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()

    XCTAssertFalse(viewModel.isLoading)
    let oldResultTitles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item {
        return media.title
      }
      return nil
    }
    XCTAssertEqual(oldResultTitles, ["Old Result"])

    let newSearchGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(newSearchGate, forQuery: "new")
    viewModel.query = "new"
    let newSearchTask = Task { @MainActor in
      await viewModel.autoSearch()
    }
    defer { newSearchTask.cancel() }

    try await withTimeout("new unified search request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "new")
    }

    XCTAssertEqual(
      viewModel.bestResults.compactMap { item -> String? in
        if case .media(let media) = item { return media.title }
        return nil
      }, ["Old Result"], "加载中应保留上一轮最佳结果")
    XCTAssertEqual(Self.mediaTitles(of: viewModel), ["Old Result"], "新搜索在途时不清空上一轮结果")
    XCTAssertEqual(viewModel.unifiedQuery, "old", "结果还没换入，显示词仍是上一轮")
    XCTAssertFalse(viewModel.unifiedHasSearched, "加载中不能把上一轮结果当成新查询的结果")

    await newSearchGate.open()
    try await withTimeout("new unified search to finish") {
      await newSearchTask.value
    }

    XCTAssertFalse(viewModel.isLoading)
    let newResultTitles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item {
        return media.title
      }
      return nil
    }
    XCTAssertEqual(newResultTitles, ["New Result"])
  }

  func testUnifiedSearchSessionChangeEndsLoading() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "session-change")
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "session-change"

    let searchTask = Task { @MainActor in
      await viewModel.autoSearch()
    }
    defer { searchTask.cancel() }

    try await withTimeout("unified search request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "session-change")
    }

    configureChangedDiscoveryPermissionSession(service)
    await gate.open()
    try await withTimeout("unified search to stop after session change") {
      await searchTask.value
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.hasSearched)
  }

  func testResourceSearchSessionChangeEndsLoading() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "resource-session-change")
    service.baseURLForTesting = "http://search-tests.local"
    configureSearchPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "resource-session-change"
    await viewModel.autoSearch()

    try await withTimeout("resource search request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title/stream", query: "resource-session-change")
    }

    configureChangedSearchPermissionSession(service)
    await gate.open()

    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.hasSearched)
  }

  func testResourceSearchTreatsMediaKeyAsTitleText() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSearchPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "anilist:154587"
    await viewModel.autoSearch()

    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try await Task.sleep(nanoseconds: 1_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    let mediaStreamRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/media/154587/stream"
    )
    let titleStreamRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/title/stream"
    )
    XCTAssertEqual(mediaStreamRequestCount, 0)
    XCTAssertEqual(titleStreamRequestCount, 1)
  }

  /// 旧版（不支持分页）流式资源搜索中途取消：状态复位，放行的迟到结果不再发布。
  func testCancelResourceSearchResetsStateAndDropsLateResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "cancel-resource")
    service.baseURLForTesting = "http://search-tests.local"
    configureSearchPermissionSession(service)
    // 低于分页起始版本，走流式 searchStreamTask 而非 pagedSearch。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.13.14")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "cancel-resource"
    await viewModel.autoSearch()

    try await withTimeout("resource stream request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title/stream", query: "cancel-resource")
    }
    XCTAssertTrue(viewModel.isLoading)

    viewModel.cancelResourceSearch()
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.hasSearched)

    // 取消后才放行流：迟到事件不得把结果/加载态写回。
    await gate.open()
    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.hasSearched)
    XCTAssertTrue(viewModel.resourceResults.isEmpty)
  }

  /// 流式失败进入非流式 fallback 后取消：fallback 的迟到错误不得写回当前状态。
  func testCancelDuringFallbackDropsLateFallbackError() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    // eof：流式未收到 done → 抛错进入非流式 fallback。
    await SearchViewModelURLProtocol.stub.setStreamTermination(.eof, forQuery: "fallback-cancel")
    let fallbackGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(fallbackGate, forPath: "/api/v1/search/title")
    service.baseURLForTesting = "http://search-tests.local"
    configureSearchPermissionSession(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.13.14")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "fallback-cancel"
    await viewModel.autoSearch()

    try await withTimeout("fallback request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title", query: "fallback-cancel")
    }
    XCTAssertTrue(viewModel.isLoading)

    viewModel.cancelResourceSearch()
    await fallbackGate.open()
    try await Task.sleep(nanoseconds: 200_000_000)

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.hasSearched)
    XCTAssertNil(viewModel.resourceErrorMessage)
    XCTAssertTrue(viewModel.resourceResults.isEmpty)
  }

  @MainActor
  func testResourceSearchForwardsProductionAllActiveSitesFilter() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    await SearchViewModelURLProtocol.stub.setStreamTermination(
      .done, forQuery: "site-filter-forwarding")
    service.baseURLForTesting = "http://search-tests.local"
    configureSearchPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "site-filter-forwarding"
    viewModel.siteFilter.siteScope.sites = [
      Site(
        id: 2, name: "Active 2", domain: nil, url: nil, downloader: nil,
        is_active: FlexibleBool(true)),
      Site(
        id: 1, name: "Active 1", domain: nil, url: nil, downloader: nil,
        is_active: FlexibleBool(true)),
      Site(
        id: 3, name: "Inactive", domain: nil, url: nil, downloader: nil,
        is_active: FlexibleBool(false)),
    ]
    viewModel.siteFilter.siteScope.range = .all
    viewModel.siteFilter.selectedSites = []

    await viewModel.autoSearch()
    try await withTimeout("resource search to forward all active sites") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title/stream",
        query: "site-filter-forwarding"
      )
    }

    let sites = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/search/title/stream",
      query: "site-filter-forwarding"
    )
    XCTAssertEqual(sites, ["1,2"])
  }

  func testSearchTypesAndExecutionUseWebPermissionSplit() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    XCTAssertEqual(viewModel.availableSearchTypes, [.unified])

    viewModel.searchType = .resource
    viewModel.query = "forbidden-resource"
    await viewModel.autoSearch()
    let forbiddenResourceRequestCount =
      await SearchViewModelURLProtocol.stub.requestCount(path: "/api/v1/search/title/stream")
    XCTAssertEqual(forbiddenResourceRequestCount, 0)

    configureSearchPermissionSession(service)
    XCTAssertEqual(viewModel.availableSearchTypes, [.resource, .subtitle])
    let resourceOnly = SearchViewModel(apiService: service)
    XCTAssertEqual(resourceOnly.searchType, .resource, "首次绑定系统范围栏时就应选中有权限的范围")
    viewModel.normalizeSearchTypeForPermissions()
    XCTAssertEqual(viewModel.searchType, .resource)

    viewModel.searchType = .unified
    viewModel.query = "forbidden-metadata"
    await viewModel.autoSearch()
    let forbiddenMetadataRequestCount =
      await SearchViewModelURLProtocol.stub.requestCount(path: "/api/v1/media/search")
    XCTAssertEqual(forbiddenMetadataRequestCount, 0)

    await SearchViewModelURLProtocol.stub.reset()
    configureSubscribePermissionSession(service)
    let shareViewModel = SearchViewModel(apiService: service)
    XCTAssertEqual(shareViewModel.availableSearchTypes, [])
    shareViewModel.normalizeSearchTypeForPermissions()
    XCTAssertEqual(shareViewModel.searchType, .unified)

    shareViewModel.query = "科幻"
    await shareViewModel.autoSearch()
    let mediaRequestCount =
      await SearchViewModelURLProtocol.stub.requestCount(path: "/api/v1/media/search")
    let resourceRequestCount =
      await SearchViewModelURLProtocol.stub.requestCount(path: "/api/v1/search/title/stream")
    XCTAssertEqual(
      mediaRequestCount,
      0,
      "只有 subscribe 权限时不应暴露搜索模式或启动媒体搜索。"
    )
    XCTAssertEqual(resourceRequestCount, 0)
  }

  func testUnifiedSearchSeparatesNoMatchesFromOptionalShareFailureAndKeepsResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setMediaResults("[]", forQuery: "empty")
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = nil
    model.query = "empty"
    await model.autoSearch()
    XCTAssertNil(model.unifiedErrorMessage)
    await stub.setSearchFailures(["shares": 503])
    await model.autoSearch()
    // 这一轮没发布内容，页面上仍是上一轮的分页器；分享失败不该改写成搜索失败。
    XCTAssertNil(model.unifiedErrorMessage)
    XCTAssertTrue(model.canRetryShare)
    XCTAssertTrue(model.unifiedEmptyResultHint?.contains("订阅分享加载失败") == true)
    await stub.setMediaResults("{", forQuery: "broken")
    model.query = "broken"
    await model.autoSearch()
    XCTAssertEqual(model.unifiedErrorMessage, "部分分类搜索失败。无法解析服务器返回的搜索结果。")
    await stub.setSearchFailures(["collection": 429])
    model.query = "new"
    await model.autoSearch()
    XCTAssertTrue(model.collectionPaginator?.hasError == true)
    XCTAssertEqual(model.moviePaginator?.items.first?.title, "New Result")
    XCTAssertNil(model.unifiedErrorMessage)
  }

  func testUnifiedSearchRetryUsesSubmittedSourceAndOnlyFailedCategories() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setMediaResults("[]", forQuery: "submitted")
    await stub.setSearchFailures(["person": 429, "shares": 503])
    let model = SearchViewModel(apiService: service)
    model.query = "submitted"
    model.mediaSearchSource = .douban
    await model.autoSearch()
    XCTAssertEqual(model.unifiedErrorMessage, "部分分类搜索失败。请求过于频繁，请稍后再试")
    await stub.setSearchFailures([:])
    await stub.setPersonResults(#"[{"id":7,"name":"演员","source":"douban"}]"#, forQuery: "submitted")
    let mediaBefore = await stub.requestCount(path: "/api/v1/media/search", type: "media")
    let sharesBefore = await stub.requestCount(path: "/api/v1/subscribe/shares")
    XCTAssertEqual(mediaBefore, 1)
    XCTAssertEqual(sharesBefore, 1)
    await model.retryUnifiedSearch()
    let mediaAfter = await stub.requestCount(path: "/api/v1/media/search", type: "media")
    let sharesAfter = await stub.requestCount(path: "/api/v1/subscribe/shares")
    XCTAssertEqual(mediaAfter, mediaBefore, "已成功返回空结果的分类不重查")
    XCTAssertEqual(sharesAfter, sharesBefore, "核心分类重试不带上可选的分享请求")
    XCTAssertTrue(model.canRetryShare)
    XCTAssertEqual(model.installedShareRetryMessage, "订阅分享加载失败")
    XCTAssertNil(model.unifiedPartialFailureMessage)
    await stub.setShareResults(shareRowsJSON(), forQuery: "submitted")
    await model.retryUnifiedSearch()
    let shareRetries = await stub.requestCount(path: "/api/v1/subscribe/shares")
    let mediaAfterShare = await stub.requestCount(path: "/api/v1/media/search", type: "media")
    XCTAssertEqual(shareRetries, sharesBefore + 1)
    XCTAssertEqual(mediaAfterShare, mediaBefore)
    XCTAssertEqual(model.subscriptionSharePaginator?.items.first?.title, "Shared Old Pick")
    XCTAssertFalse(model.canRetryShare)
    XCTAssertNil(model.installedShareRetryMessage)
    XCTAssertNil(model.unifiedErrorMessage)
    XCTAssertEqual(model.personPaginator?.items.first?.name, "演员")
    XCTAssertEqual(model.query, "submitted")
    let people = await stub.sourceValues(path: "/api/v1/media/search", type: "person")
    XCTAssertEqual(people, ["douban", "douban"])
  }

  func testStaleRetryDoesNotSubmitEditedQueryOrSource() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setSearchFailures(["media": 503])
    let model = SearchViewModel(apiService: service)
    model.unifiedSearchDebounceNanoseconds = 5_000_000_000
    model.query = "submitted"
    model.mediaSearchSource = .bangumi
    await model.autoSearch()
    XCTAssertNotNil(model.unifiedErrorMessage)
    let before = await stub.requestCount(path: "/api/v1/media/search")
    model.mediaSearchSource = .douban
    await model.retryUnifiedSearch()
    model.query = "尚未提交"
    await model.retryUnifiedSearch()
    model.pauseAutoSearch()
    let after = await stub.requestCount(path: "/api/v1/media/search")
    XCTAssertEqual(after, before, "已失效的重试操作不能替用户提交新目标")
    XCTAssertEqual(model.query, "尚未提交")
    XCTAssertNil(model.unifiedErrorMessage)
  }

  func testUnifiedSearchFailureExcludesUnsupportedCategoriesAndRetryCannotReplaceNewSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setSearchFailures(["media": 503])
    let model = SearchViewModel(apiService: service)
    model.query = "old"
    model.mediaSearchSource = .bangumi
    await model.autoSearch()
    XCTAssertEqual(model.unifiedErrorMessage, "服务器暂时不可用，请稍后再试")
    await stub.reset()
    let gate = SearchAsyncGate()
    await stub.setGate(gate, forQuery: "old")
    let retry = Task { await model.retryUnifiedSearch() }
    try await withTimeout("等待重试请求实际发出") {
      await stub.waitForRequest(query: "old")
    }
    XCTAssertTrue(model.isLoading)
    model.query = "new"
    await model.autoSearch()
    await gate.open()
    await retry.value
    XCTAssertEqual(model.unifiedQuery, "new")
    XCTAssertEqual(model.moviePaginator?.items.first?.title, "New Result")
    XCTAssertNil(model.unifiedErrorMessage)
    XCTAssertFalse(model.isLoading)
  }

  func testMediaSourceSelectionOnlyAffectsNextUnifiedSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = .douban
    await Task.yield()

    let requestsBeforeSearch =
      await SearchViewModelURLProtocol.stub.requestCount(path: "/api/v1/media/search")
    XCTAssertEqual(requestsBeforeSearch, 0)

    viewModel.query = "source-selection"
    await viewModel.autoSearch()

    let mediaSources = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search",
      type: "media"
    )
    let collectionRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search",
      type: "collection"
    )
    let personSources = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search",
      type: "person"
    )

    XCTAssertEqual(Set(mediaSources.compactMap { $0 }), ["douban"])
    XCTAssertEqual(collectionRequestCount, 0)
    XCTAssertEqual(Set(personSources.compactMap { $0 }), ["douban"])
  }

  func testDefaultMediaSourceSelectionUsesBackendDefaults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "backend-default"
    await viewModel.autoSearch()

    let sourceValues = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search"
    )
    XCTAssertFalse(sourceValues.isEmpty)
    XCTAssertTrue(sourceValues.allSatisfy { $0 == nil })
  }

  func testPersonPaginatorRefreshClearsSeenIdentitySet() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "person-reset"
    await viewModel.autoSearch()

    let paginator = try XCTUnwrap(viewModel.personPaginator)
    XCTAssertEqual(paginator.items.map(\.id), ["douban-7", "themoviedb-7"])

    await paginator.refresh()

    XCTAssertEqual(paginator.items.map(\.id), ["douban-7", "themoviedb-7"])
  }

  func testTVMediaSourceDefaultsAreLoadedBySearchViewModel() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSearchPermissionSession(service)
    let settingsViewModel = SystemViewModel(apiService: service)
    let originalSource = settingsViewModel.defaultMediaSearchSource
    defer { settingsViewModel.defaultMediaSearchSource = originalSource }

    settingsViewModel.defaultMediaSearchSource = .douban
    XCTAssertEqual(SearchViewModel(apiService: service).mediaSearchSource, .douban)

    settingsViewModel.defaultMediaSearchSource = nil
    XCTAssertNil(SearchViewModel(apiService: service).mediaSearchSource)
  }

  func testSettingsHotUpdateSearchDefaultsKeepsPageSiteSelection() async throws {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-defaults.local"
    configureSearchPermissionSession(service)
    let profileKey = try XCTUnwrap(service.profileKey)
    let sitesKey = "defaultSearchSites_\(profileKey)"
    let sourceKey = "defaultMediaSearchSource_\(profileKey)"
    let previousSites = UserDefaults.standard.array(forKey: sitesKey)
    let previousSource = UserDefaults.standard.string(forKey: sourceKey)
    defer {
      restoreSearchDefaultsArray(previousSites, forKey: sitesKey)
      restoreSearchDefaultsString(previousSource, forKey: sourceKey)
    }

    UserDefaults.standard.set([1], forKey: sitesKey)
    UserDefaults.standard.set(MediaSearchSource.douban.rawValue, forKey: sourceKey)
    let viewModel = SearchViewModel(apiService: service)
    let settings = SystemViewModel(apiService: service)

    XCTAssertNil(viewModel.siteFilter.selectedSites)
    XCTAssertEqual(viewModel.siteFilter.siteButtonLabel, "默认")
    XCTAssertEqual(viewModel.siteFilter.siteQuery(for: .resource), .sites("1"))
    XCTAssertEqual(viewModel.mediaSearchSource, .douban)

    settings.defaultSearchSites = [2]
    settings.defaultMediaSearchSource = .anilist
    await drainSearchDefaultsNotifications()

    XCTAssertEqual(viewModel.siteFilter.siteQuery(for: .resource), .sites("2"))
    XCTAssertEqual(viewModel.mediaSearchSource, .anilist)

    NotificationCenter.default.post(
      name: .searchDefaultsDidChange,
      object: SearchDefaultsChange(
        profileKey: "another-profile",
        defaultMediaSearchSource: .bangumi
      )
    )
    await drainSearchDefaultsNotifications()

    XCTAssertEqual(viewModel.siteFilter.siteQuery(for: .resource), .sites("2"))
    XCTAssertEqual(viewModel.mediaSearchSource, .anilist)

    viewModel.siteFilter.selectedSites = [9]
    settings.defaultSearchSites = [9]
    settings.defaultMediaSearchSource = .themoviedb
    await drainSearchDefaultsNotifications()

    settings.defaultSearchSites = [3]
    settings.defaultMediaSearchSource = .bangumi
    await drainSearchDefaultsNotifications()

    XCTAssertEqual(viewModel.siteFilter.selectedSites, [9])
    // 聚合搜索页不再提供来源选择，始终跟随设置里的默认来源。
    XCTAssertEqual(viewModel.mediaSearchSource, .bangumi)
  }

  func testCancelledResourceSearchFilteringDoesNotPublishOldResultsOrClearNewLoading()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let filterSnapshot = SearchViewModelFilterSelectionSnapshot.selectHardRule(
      "allow-all", apiService: service)
    defer { filterSnapshot.restore() }

    let oldFilterGate = SearchAsyncGate()
    let newStreamGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setCustomFilterGate(oldFilterGate)
    await SearchViewModelURLProtocol.stub.setGate(newStreamGate, forQuery: "new")
    // old 搜索以 done 成功收尾，确保进入过滤阶段后验证其取消。
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "old"

    await viewModel.autoSearch()

    try await withTimeout("old resource stream request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title/stream", query: "old")
    }
    try await withTimeout("old resource search to enter async filtering") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/system/setting/CustomFilterRules")
    }

    viewModel.query = "new"
    await viewModel.autoSearch()

    try await withTimeout("new resource stream request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title/stream", query: "new")
    }
    try await withTimeout("old resource filtering request cancellation") {
      await SearchViewModelURLProtocol.stub.waitForCancellation(
        path: "/api/v1/system/setting/CustomFilterRules")
    }
    await Task.yield()

    XCTAssertEqual(
      viewModel.unifiedQuery, "",
      "资源搜索不再改写聚合搜索的检索词：两种搜索各自保留状态。")
    XCTAssertTrue(
      viewModel.isLoading,
      "A cancelled older resource search must not clear the loading state for the newer search."
    )
    XCTAssertTrue(
      viewModel.resourceResults.isEmpty,
      "A cancelled older resource search must not publish stale resource results while a newer search is in flight."
    )

    await oldFilterGate.open()
    await newStreamGate.open()
  }

  func testNewResourceSearchClearsPreviousResultsImmediately() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    // 第一次搜索以 done 成功收尾，确保发布旧结果。
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "old"

    await viewModel.autoSearch()
    let firstDeadline = Date().addingTimeInterval(2)
    while viewModel.resourceResults.isEmpty && Date() < firstDeadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertFalse(
      viewModel.resourceResults.isEmpty,
      "First search must publish results before the second search starts."
    )

    // 第二次搜索：响应被 gate 卡住期间，旧结果必须已被立即清空。
    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "new")
    // 第二次搜索以 done 成功收尾，确保 gate 打开后发布自己的结果。
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "new")
    viewModel.query = "new"
    await viewModel.autoSearch()

    XCTAssertTrue(
      viewModel.resourceResults.isEmpty,
      "A new resource search must clear previous results before its own response arrives."
    )

    await gate.open()
    let secondDeadline = Date().addingTimeInterval(2)
    while viewModel.resourceResults.isEmpty && Date() < secondDeadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertFalse(
      viewModel.resourceResults.isEmpty,
      "Second search must publish its own results after the gate opens."
    )
  }

  func testResourceSearchErrorEventDoesNotPublishPartialResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    // error 事件 = 整次搜索失败，不得发布已积累的部分结果。
    await SearchViewModelURLProtocol.stub.setStreamTermination(.error, forQuery: "broken")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "broken"

    await viewModel.autoSearch()
    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertEqual(viewModel.resourceErrorMessage, "站点搜索失败")
    XCTAssertTrue(
      viewModel.resourceResults.isEmpty,
      "An error event must not publish partially accumulated results as a successful search."
    )
  }

  func testResourceSearchEOFWithoutDoneUsesFallbackInsteadOfPartialResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.2")
    // EOF 无 done = 连接异常；丢弃流中部分结果，改走普通搜索端点。
    await SearchViewModelURLProtocol.stub.setStreamTermination(.eof, forQuery: "Star:Trek")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "Star:Trek"

    await viewModel.autoSearch()
    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertNil(viewModel.resourceErrorMessage)
    XCTAssertEqual(viewModel.resourceResults.first?.torrent_info?.title, "Fallback Resource")
    let fallbackRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/title")
    XCTAssertEqual(fallbackRequestCount, 1)
  }

  func testCustomFilterSkipsRulesForNonSuperuserSearchUserWithPersistedRuleSelection()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = Token(
      access_token: "limited-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["search": true],
      user_id: 305,
      user_name: "limited",
      avatar: nil
    )
    let filterSnapshot = SearchViewModelFilterSelectionSnapshot.selectHardRule(
      "allow-all", apiService: service)
    defer { filterSnapshot.restore() }

    let contexts = [
      Context(
        torrent_info: TorrentInfo(
          site: 1,
          site_name: "Test Site",
          site_order: 1,
          title: "Limited Result",
          description: "",
          enclosure: "https://example.test/limited",
          page_url: "https://example.test/limited",
          size: 1024,
          seeders: 10,
          peers: 1,
          pubdate: "2026-06-16 10:00:00",
          uploadvolumefactor: 1.0,
          downloadvolumefactor: 1.0,
          pri_order: 1,
          labels: [],
          volume_factor: "1x"
        )
      )
    ]

    let filtered = try await CustomFilterService.applyHardAndSoftFilter(
      to: contexts,
      using: service,
      caller: "limited-user-test"
    )

    XCTAssertEqual(filtered.count, 1)
    XCTAssertEqual(filtered.first?.torrent_info?.title, "Limited Result")
    let customFilterRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/system/setting/CustomFilterRules"
    )
    XCTAssertEqual(
      customFilterRequestCount,
      0,
      "Search users may keep using search results, but CustomFilterRules is a superuser-only setting."
    )
  }

  func testCustomFilterMissingRuleIdExcludesAllLikeBackend() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    // 所选规则 ID 不存在（后端 rule_set.get 为空返回 False）→ 全部排除。
    let filterSnapshot = SearchViewModelFilterSelectionSnapshot.selectHardRule(
      "missing-id", apiService: service)
    defer { filterSnapshot.restore() }

    let contexts = [
      Context(
        torrent_info: TorrentInfo(
          site: 1,
          site_name: "Test Site",
          site_order: 1,
          title: "Any Result",
          description: "",
          enclosure: "https://example.test/any",
          page_url: "https://example.test/any",
          size: 1024,
          seeders: 10,
          peers: 1,
          pubdate: "2026-06-16 10:00:00",
          uploadvolumefactor: 1.0,
          downloadvolumefactor: 1.0,
          pri_order: 1,
          labels: [],
          volume_factor: "1x"
        )
      )
    ]

    let filtered = try await CustomFilterService.applyHardAndSoftFilter(
      to: contexts,
      using: service,
      caller: "missing-rule-test"
    )

    XCTAssertTrue(
      filtered.isEmpty,
      "与后端 __match_rule 一致：所选规则 ID 不存在时全部排除，而非静默放行。"
    )
  }

  func testCustomFilterInvalidRuleShowsErrorAndDoesNotPublishResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    // 规则内容非法（include 是无法编译的正则）→ 显式报错，不发布已积累的结果。
    await SearchViewModelURLProtocol.stub.setCustomFilterRulesJSON(
      #"{"data":{"value":[{"id":"bad-regex","name":"Bad","include":["["]}]}}"#)
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "invalid")
    let filterSnapshot = SearchViewModelFilterSelectionSnapshot.selectHardRule(
      "bad-regex", apiService: service)
    defer { filterSnapshot.restore() }

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "invalid"

    await viewModel.autoSearch()
    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertTrue(
      viewModel.resourceResults.isEmpty,
      "规则内容非法时不得发布未过滤的结果。"
    )
    XCTAssertEqual(
      viewModel.resourceErrorMessage,
      "自定义过滤规则无效：正则表达式「[」无法编译"
    )
  }

  func testCustomFilterFetchNetworkFailurePassesThroughUnfiltered() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    // 拉取规则网络失败 → 与旧行为一致放行不过滤，不阻断结果。
    await SearchViewModelURLProtocol.stub.setCustomFilterRulesFailure()
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "netdown")
    let filterSnapshot = SearchViewModelFilterSelectionSnapshot.selectHardRule(
      "allow-all", apiService: service)
    defer { filterSnapshot.restore() }

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "netdown"

    await viewModel.autoSearch()
    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertEqual(viewModel.resourceResults.count, 1)
    XCTAssertNil(viewModel.resourceErrorMessage)
  }

  func testCustomFilterMissingSoftRuleIdGreysAllLikeBackend() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    // 所选软规则 ID 不存在（后端 rule_set.get 为空返回 False）→ 全部置灰。
    let filterSnapshot = SearchViewModelFilterSelectionSnapshot.selectSoftRule(
      "missing-id", apiService: service)
    defer { filterSnapshot.restore() }

    let contexts = [
      Context(
        torrent_info: TorrentInfo(
          site: 1,
          site_name: "Test Site",
          site_order: 1,
          title: "First Result",
          description: "",
          enclosure: "https://example.test/first",
          page_url: "https://example.test/first",
          size: 1024,
          seeders: 10,
          peers: 1,
          pubdate: "2026-06-16 10:00:00",
          uploadvolumefactor: 1.0,
          downloadvolumefactor: 1.0,
          pri_order: 1,
          labels: [],
          volume_factor: "1x"
        )
      ),
      Context(
        torrent_info: TorrentInfo(
          site: 1,
          site_name: "Test Site",
          site_order: 1,
          title: "Second Result",
          description: "",
          enclosure: "https://example.test/second",
          page_url: "https://example.test/second",
          size: 2048,
          seeders: 20,
          peers: 2,
          pubdate: "2026-06-16 10:00:00",
          uploadvolumefactor: 1.0,
          downloadvolumefactor: 1.0,
          pri_order: 2,
          labels: [],
          volume_factor: "1x"
        )
      ),
    ]

    let filtered = try await CustomFilterService.applyHardAndSoftFilter(
      to: contexts,
      using: service,
      caller: "missing-soft-rule-test"
    )

    XCTAssertEqual(filtered.count, 2)
    XCTAssertTrue(
      filtered.allSatisfy(\.isFilteredOut),
      "与后端 __match_rule 一致：所选软规则 ID 不存在时全部置灰。"
    )
  }

  func testMapMediaToSubscribePreservesUnifiedIdentity() {
    let subscribe = SearchViewModel(apiService: APIService.isolatedTestingInstance()).mapMediaToSubscribe(
      MediaInfo(
        tmdb_id: 42,
        anilist_id: 154_587,
        source: "anilist",
        mediaid_prefix: "anilist",
        media_id: "154587",
        title: "搜索结果",
        type: "电影"
      )
    )

    XCTAssertEqual(subscribe.anilistid, 154_587)
    XCTAssertEqual(subscribe.media_source, "anilist")
    XCTAssertEqual(subscribe.media_id, "154587")
    XCTAssertEqual(subscribe.mediaid, "anilist:154587")
  }

  // MARK: - F-225：可选订阅分享慢请求不得阻塞核心结果揭示

  @MainActor
  func testSlowSubscriptionShareRevealsCoreThenOnlyAddsShareRowWhenItLateArrives() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)

    let shareGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(shareGate, forPath: "/api/v1/subscribe/shares")
    await SearchViewModelURLProtocol.stub.setShareResults(shareRowsJSON(), forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    // 把超时窗口调短，稳定覆盖"分享慢于超时、核心先收口"的路径。
    viewModel.subscriptionShareTimeoutNanoseconds = 100_000_000

    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }

    try await withTimeout("subscription-share request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(path: "/api/v1/subscribe/shares")
    }

    // 分享请求被 gate 卡住；核心分类已返回，超时窗口一到搜索应先行收口。
    try await withTimeout("core reveal despite slow share", seconds: 3) {
      await searchTask.value
    }
    XCTAssertFalse(
      viewModel.isLoading,
      "Core results must end the full-page loader even when the optional share request exceeds the timeout."
    )

    let revealTitles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertTrue(
      revealTitles.contains("Old Result"),
      "Core media results should be revealed while the optional share row is still pending."
    )
    XCTAssertFalse(
      revealTitles.contains("Shared Old Pick"),
      "A share that has not returned must not be folded into the best-results row."
    )
    XCTAssertTrue(
      viewModel.subscriptionSharePaginator?.items.isEmpty ?? true,
      "The pending subscription-share row should stay empty until the request actually returns."
    )

    // 迟到分享放行：只补"订阅分享"行，不重开已算好的最佳行。
    await shareGate.open()
    let shareArrivalDeadline = Date().addingTimeInterval(3)
    while (viewModel.subscriptionSharePaginator?.items.isEmpty ?? true)
      && Date() < shareArrivalDeadline
    {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    let shareRowTitles = viewModel.subscriptionSharePaginator?.items.compactMap { $0.title } ?? []
    XCTAssertTrue(
      shareRowTitles.contains("Shared Old Pick"),
      "A late subscription share should appear as its own row once it arrives."
    )

    let settledTitles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertFalse(
      settledTitles.contains("Shared Old Pick"),
      "A late-arriving share must not re-open the already-computed best-results row."
    )
  }

  @MainActor
  func testSubscriptionShareReturningWithinTimeoutStillPopulatesItsRow() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)

    await SearchViewModelURLProtocol.stub.setShareResults(shareRowsJSON(), forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"

    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }
    try await withTimeout("search to finish with a fast share", seconds: 3) {
      await searchTask.value
    }

    XCTAssertFalse(viewModel.isLoading)
    let shareRowTitles = viewModel.subscriptionSharePaginator?.items.compactMap { $0.title } ?? []
    XCTAssertTrue(
      shareRowTitles.contains("Shared Old Pick"),
      "A share returning within the timeout window keeps its existing row behavior."
    )
  }

  @MainActor
  func testStaleSubscriptionShareCanceledByNewSearchCannotLeakOldItems() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)

    let shareGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(shareGate, forPath: "/api/v1/subscribe/shares")
    await SearchViewModelURLProtocol.stub.setShareResults(shareRowsJSON(), forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    viewModel.subscriptionShareTimeoutNanoseconds = 100_000_000

    let firstTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { firstTask.cancel() }
    try await withTimeout("first subscription-share request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(path: "/api/v1/subscribe/shares")
    }
    try await withTimeout("first search core reveal", seconds: 3) {
      await firstTask.value
    }

    // 分享仍在途：发起换词搜索，旧 paginator 会被 reset 取消，迟到旧分享不得泄漏。
    viewModel.query = "new"
    let secondTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { secondTask.cancel() }
    try await withTimeout("second search to finish", seconds: 3) {
      await secondTask.value
    }
    XCTAssertFalse(viewModel.isLoading)

    // 旧的"订阅分享"请求应在新搜索 reset 时被取消。
    try await withTimeout("stale old-share request to be cancelled", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForCancellation(
        path: "/api/v1/subscribe/shares",
        query: "old"
      )
    }

    // 放行旧分享也无济于事：当前搜索的分享行不得出现旧标题。
    await shareGate.open()
    let currentShareTitles = viewModel.subscriptionSharePaginator?.items.compactMap { $0.title } ?? []
    XCTAssertFalse(
      currentShareTitles.contains("Shared Old Pick"),
      "A share cancelled by a newer search must not leak its items into the current result."
    )
  }
}

private func shareRowsJSON() -> String {
  """
  [
    {"id":501,"share_title":"Shared Old Pick","name":"Shared Old Pick","poster":"/shared-old.jpg","type":"电影","year":"2026"}
  ]
  """
}

@MainActor
private struct SearchViewModelServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let serverURLDefaults: String?
  let accessTokenDefaults: String?

  static func capture(service: APIService) -> SearchViewModelServiceSnapshot {
    SearchViewModelServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      accessTokenDefaults: UserDefaults.standard.string(forKey: "accessToken")
    )
  }

  func restore(to service: APIService) {
    service.baseURLForTesting = baseURL
    service.tokenForTesting = token
    service.currentUserForTesting = currentUser

    if let serverURLDefaults {
      UserDefaults.standard.set(serverURLDefaults, forKey: "serverURL")
    } else {
      UserDefaults.standard.removeObject(forKey: "serverURL")
    }

    if let accessTokenDefaults {
      UserDefaults.standard.set(accessTokenDefaults, forKey: "accessToken")
    } else {
      UserDefaults.standard.removeObject(forKey: "accessToken")
    }
  }
}

private struct SearchViewModelHTTPStubResponse: Sendable {
  let statusCode: Int
  let data: Data
}

private actor SearchViewModelURLProtocolStub {
  private var gatesByQuery: [String: SearchAsyncGate] = [:]
  private var customFilterGate: SearchAsyncGate?
  private var customFilterRulesJSON: String?
  private var customFilterRulesFailure = false
  private var searchFailures: [String: Int] = [:]
  private var failingMediaSearchTypes: Set<String> = []
  private var mediaResultsByQuery: [String: String] = [:]
  /// query -> page -> JSON。用来造出“首屏那一页没有某个分类、后续页才有”的数据。
  private var mediaResultsByPage: [String: [String: String]] = [:]
  private var gatesByPath: [String: SearchAsyncGate] = [:]
  private var shareResultsByQuery: [String: String] = [:]
  private var personResultsByQuery: [String: String] = [:]
  private var requestedRequests: [SearchRecordedRequest] = []
  private var cancelledRequests: [SearchRecordedRequest] = []
  private var streamTerminations: [String: SearchStreamTermination] = [:]

  func reset() {
    gatesByQuery.removeAll()
    customFilterGate = nil
    customFilterRulesJSON = nil
    customFilterRulesFailure = false
    searchFailures.removeAll()
    mediaResultsByQuery.removeAll()
    mediaResultsByPage.removeAll()
    gatesByPath.removeAll()
    shareResultsByQuery.removeAll()
    personResultsByQuery.removeAll()
    requestedRequests.removeAll()
    cancelledRequests.removeAll()
    streamTerminations.removeAll()
    failingMediaSearchTypes.removeAll()
  }

  func setGate(_ gate: SearchAsyncGate, forQuery query: String) {
    gatesByQuery[query] = gate
  }

  /// 只卡住指定 path 的请求（如仅卡"订阅分享"，不波及同 query 的核心分类请求）。
  func setGate(_ gate: SearchAsyncGate, forPath path: String) {
    gatesByPath[path] = gate
  }

  func setCustomFilterGate(_ gate: SearchAsyncGate) {
    customFilterGate = gate
  }

  /// 覆盖 CustomFilterRules 返回的规则列表 JSON。
  func setCustomFilterRulesJSON(_ json: String) {
    customFilterRulesJSON = json
  }

  /// 让 CustomFilterRules 拉取以网络错误失败。
  func setCustomFilterRulesFailure() {
    customFilterRulesFailure = true
  }

  func setSearchFailures(_ statuses: [String: Int]) {
    searchFailures = statuses
  }

  /// 让 `/media/search` 以网络错误失败。传 `type` 时只让该分类失败，
  /// 用来覆盖「部分分类失败、其余结果仍要显示」的路径。
  func setMediaSearchFailure(type: String? = nil) {
    failingMediaSearchTypes.insert(type ?? "")
  }

  /// 覆盖 /media/search 返回的媒体 JSON 数组（按 title 参数匹配）。
  func setMediaResults(_ json: String, forQuery query: String) {
    mediaResultsByQuery[query] = json
  }

  /// 按页覆盖 /media/search?type=media 的返回（query -> page -> JSON）。
  func setMediaResults(_ jsonByPage: [String: String], forQuery query: String) {
    mediaResultsByPage[query] = jsonByPage
  }

  /// 覆盖“订阅分享”接口返回的分享 JSON 数组（按名称参数匹配）。
  func setShareResults(_ json: String, forQuery query: String) {
    shareResultsByQuery[query] = json
  }

  /// 覆盖 `/media/search?type=person` 返回的人物 JSON 数组（按 title 参数匹配）。
  func setPersonResults(_ json: String, forQuery query: String) {
    personResultsByQuery[query] = json
  }

  /// 配置资源搜索流的终止形态：done（成功收尾）/ error（业务失败）/ eof（无终止断开）。
  func setStreamTermination(_ termination: SearchStreamTermination, forQuery query: String) {
    streamTerminations[query] = termination
  }

  func response(for request: URLRequest) async throws -> SearchViewModelHTTPStubResponse {
    guard
      let url = request.url,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else {
      throw URLError(.badURL)
    }

    let queryItems = components.queryItems ?? []
    let query = queryItems.first(where: { $0.name == "title" })?.value
      ?? queryItems.first(where: { $0.name == "name" })?.value
      ?? queryItems.first(where: { $0.name == "keyword" })?.value
      ?? ""
    recordRequest(
      path: components.path,
      query: query,
      type: queryItems.first(where: { $0.name == "type" })?.value,
      source: queryItems.first(where: { $0.name == "media_source" })?.value
        ?? queryItems.first(where: { $0.name == "source" })?.value,
      sites: queryItems.first(where: { $0.name == "sites" })?.value
    )

    // 先记下请求再失败：失败也是真实发生过的请求，用于按分类制造失败。
    if components.path == "/api/v1/media/search", !failingMediaSearchTypes.isEmpty {
      let mediaType = queryItems.first(where: { $0.name == "type" })?.value ?? ""
      if failingMediaSearchTypes.contains("") || failingMediaSearchTypes.contains(mediaType) {
        throw URLError(.notConnectedToInternet)
      }
    }

    if components.path == "/api/v1/system/setting/CustomFilterRules",
      let gate = customFilterGate
    {
      await gate.wait()
    } else if let gate = gatesByPath[components.path] {
      await gate.wait()
    } else if let gate = gatesByQuery[query] {
      await gate.wait()
    }

    if components.path == "/api/v1/system/setting/CustomFilterRules",
      customFilterRulesFailure
    {
      throw URLError(.notConnectedToInternet)
    }

    let category = components.path == "/api/v1/subscribe/shares"
      ? "shares" : queryItems.first(where: { $0.name == "type" })?.value
    if let category, let status = searchFailures[category] {
      return SearchViewModelHTTPStubResponse(statusCode: status, data: Data("{}".utf8))
    }
    return SearchViewModelHTTPStubResponse(
      statusCode: 200,
      data: responseData(path: components.path, queryItems: queryItems, query: query)
    )
  }

  func waitForRequest(query: String) async {
    while !requestedRequests.contains(where: { $0.query == query }) {
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func waitForRequest(path: String, query: String? = nil) async {
    while !requestedRequests.contains(where: { request in
      request.path == path && (query == nil || request.query == query)
    }) {
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func recordCancellation(for request: URLRequest) {
    guard
      let url = request.url,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return }
    let queryItems = components.queryItems ?? []
    let query = queryItems.first(where: { $0.name == "title" })?.value
      ?? queryItems.first(where: { $0.name == "name" })?.value
      ?? queryItems.first(where: { $0.name == "keyword" })?.value
      ?? ""
    cancelledRequests.append(
      SearchRecordedRequest(
        path: components.path,
        query: query,
        type: queryItems.first(where: { $0.name == "type" })?.value,
        source: queryItems.first(where: { $0.name == "media_source" })?.value
        ?? queryItems.first(where: { $0.name == "source" })?.value,
        sites: queryItems.first(where: { $0.name == "sites" })?.value
      )
    )
  }

  /// 等某个请求被取消。五类检索都走 `/media/search`，只比路径和词的话，
  /// 系列或人物被取消也能满足断言，所以要点名 `type`。
  func waitForCancellation(path: String, query: String? = nil, type: String? = nil) async {
    while !cancelledRequests.contains(where: { request in
      request.path == path && (query == nil || request.query == query)
        && (type == nil || request.type == type)
    }) {
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func requestCount(path: String) -> Int {
    requestedRequests.filter { $0.path == path }.count
  }

  func requestCount(path: String, type: String) -> Int {
    requestedRequests.filter { $0.path == path && $0.type == type }.count
  }

  func sourceValues(path: String, type: String? = nil) -> [String?] {
    requestedRequests
      .filter { $0.path == path && (type == nil || $0.type == type) }
      .map(\.source)
  }

  func sitesValues(path: String, query: String? = nil) -> [String?] {
    requestedRequests
      .filter { $0.path == path && (query == nil || $0.query == query) }
      .map(\.sites)
  }

  private func recordRequest(
    path: String,
    query: String,
    type: String?,
    source: String?,
    sites: String?
  ) {
    requestedRequests.append(
      SearchRecordedRequest(path: path, query: query, type: type, source: source, sites: sites)
    )
  }

  private func responseData(path: String, queryItems: [URLQueryItem], query: String) -> Data {
    if path == "/api/v1/search/title/stream" {
      return resourceSearchStreamData(
        title: query == "new" ? "New Resource" : "Old Resource",
        termination: streamTerminations[query] ?? .eof
      )
    }
    if path == "/api/v1/search/title" {
      return Data("[\(resourceContextJSON(title: "Fallback Resource"))]".utf8)
    }
    if path == "/api/v1/system/setting/CustomFilterRules" {
      if let customFilterRulesJSON {
        return Data(customFilterRulesJSON.utf8)
      }
      return Data(
        """
        {"data":{"value":[{"id":"allow-all","name":"Allow All"}]}}
        """.utf8)
    }

    if path == "/api/v1/subscribe/shares" {
      if let shareResults = shareResultsByQuery[query] {
        return Data(shareResults.utf8)
      }
      return Data("[]".utf8)
    }

    let type = queryItems.first(where: { $0.name == "type" })?.value
    let page = queryItems.first(where: { $0.name == "page" })?.value ?? "1"
    if query == "person-reset", type == "person", page == "1" {
      return Data(
        """
        [
          {"source":"douban","id":7,"name":"豆瓣人物"},
          {"source":"douban","id":7,"name":"豆瓣重复人物"},
          {"source":"themoviedb","id":7,"name":"TMDB人物"}
        ]
        """.utf8)
    }
    if type == "person", let personResults = personResultsByQuery[query] {
      return Data(personResults.utf8)
    }
    guard type == nil || type == "media" else {
      return Data("[]".utf8)
    }

    if let jsonByPage = mediaResultsByPage[query], let json = jsonByPage[page] {
      return Data(json.utf8)
    }

    guard page == "1" else {
      return Data("[]".utf8)
    }

    let id = query == "new" ? 1002 : 1001
    let title = query == "new" ? "New Result" : "Old Result"
    if let custom = mediaResultsByQuery[query] {
      return Data(custom.utf8)
    }
    return Data(
      """
      [
        {
          "tmdb_id": \(id),
          "title": "\(title)",
          "type": "电影",
          "year": "2026",
          "poster_path": "/poster-\(id).jpg",
          "popularity": 100
        }
      ]
      """.utf8)
  }

  private func resourceSearchStreamData(
    title: String,
    termination: SearchStreamTermination
  ) -> Data {
    let append =
      "data: {\"type\":\"append\",\"text\":\"Searching\",\"value\":50,\"items\":["
      + resourceContextJSON(title: title)
      + "]}\n\n"
    switch termination {
    case .done:
      return Data(
        (append + "data: {\"type\":\"done\",\"text\":\"搜索完成\",\"items\":[]}\n\n").utf8
      )
    case .error:
      return Data(
        (
          append
            + "data: {\"type\":\"error\",\"success\":false,\"message\":\"站点搜索失败\"}\n\n"
        ).utf8
      )
    case .eof:
      return Data(append.utf8)
    }
  }

  private func resourceContextJSON(title: String) -> String {
    let slug = title.replacingOccurrences(of: " ", with: "-")
    return #"{"torrent_info":{"site":1,"site_name":"Test Site","site_order":1,"title":"\#(title)","description":"","enclosure":"https://example.test/\#(slug)","page_url":"https://example.test/\#(slug)","size":1024,"seeders":10,"peers":1,"pubdate":"2026-06-16 10:00:00","uploadvolumefactor":1.0,"downloadvolumefactor":1.0,"pri_order":1,"labels":[],"volume_factor":"1x"}}"#
  }
}

private struct SearchRecordedRequest: Equatable {
  let path: String
  let query: String
  let type: String?
  let source: String?
  let sites: String?
}

@MainActor
private func configureSearchPermissionSession(_ service: APIService) {
  service.tokenForTesting = "search-permission-token"
  service.currentUserForTesting = Token(
    access_token: "search-permission-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": false,
      "search": true,
      "subscribe": false,
      "manage": false,
      "admin": false,
    ],
    user_id: 301,
    user_name: "search-user",
    avatar: nil
  )
}

@MainActor
private func configureDiscoveryPermissionSession(_ service: APIService) {
  service.tokenForTesting = "discovery-permission-token"
  service.currentUserForTesting = Token(
    access_token: "discovery-permission-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": true,
      "search": false,
      "subscribe": false,
      "manage": false,
      "admin": false,
    ],
    user_id: 302,
    user_name: "discovery-user",
    avatar: nil
  )
}

@MainActor
private func configureSubscribePermissionSession(_ service: APIService) {
  service.tokenForTesting = "subscribe-permission-token"
  service.currentUserForTesting = Token(
    access_token: "subscribe-permission-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": false,
      "search": false,
      "subscribe": true,
      "manage": false,
      "admin": false,
    ],
    user_id: 303,
    user_name: "subscribe-user",
    avatar: nil
  )
}

@MainActor
private func configureDiscoveryAndSubscribePermissionSession(_ service: APIService) {
  service.tokenForTesting = "discovery-subscribe-permission-token"
  service.currentUserForTesting = Token(
    access_token: "discovery-subscribe-permission-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": true,
      "search": false,
      "subscribe": true,
      "manage": false,
      "admin": false,
    ],
    user_id: 304,
    user_name: "discovery-subscribe-user",
    avatar: nil
  )
}

@MainActor
private func configureChangedSearchPermissionSession(_ service: APIService) {
  service.currentUserForTesting = Token(
    access_token: service.token ?? "search-permission-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": false,
      "search": true,
      "subscribe": false,
      "manage": false,
      "admin": false,
    ],
    user_id: 401,
    user_name: "changed-search-user",
    avatar: nil
  )
}

@MainActor
private func configureChangedDiscoveryPermissionSession(_ service: APIService) {
  service.currentUserForTesting = Token(
    access_token: service.token ?? "discovery-permission-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": true,
      "search": false,
      "subscribe": false,
      "manage": false,
      "admin": false,
    ],
    user_id: 402,
    user_name: "changed-discovery-user",
    avatar: nil
  )
}

@MainActor
private func configureSuperUserSearchSession(_ service: APIService) {
  service.tokenForTesting = "super-user-search-token"
  service.currentUserForTesting = Token(
    access_token: "super-user-search-token",
    token_type: "bearer",
    super_user: FlexibleBool(true),
    permissions: [
      "discovery": true,
      "search": true,
      "subscribe": true,
      "manage": true,
    ],
    user_id: 304,
    user_name: "admin",
    avatar: nil
  )
}

@MainActor
private struct SearchViewModelFilterSelectionSnapshot {
  let hardKey: String
  let softKey: String
  let hardValue: String?
  let softValue: String?

  static func selectHardRule(_ ruleId: String, apiService: APIService)
    -> SearchViewModelFilterSelectionSnapshot
  {
    let profileKey = apiService.profileKey ?? "missing-profile"
    let hardKey = "selectedCustomFilterRuleId_\(profileKey)"
    let softKey = "selectedSoftFilterRuleId_\(profileKey)"
    let snapshot = SearchViewModelFilterSelectionSnapshot(
      hardKey: hardKey,
      softKey: softKey,
      hardValue: UserDefaults.standard.string(forKey: hardKey),
      softValue: UserDefaults.standard.string(forKey: softKey)
    )
    UserDefaults.standard.set(ruleId, forKey: hardKey)
    UserDefaults.standard.removeObject(forKey: softKey)
    return snapshot
  }

  static func selectSoftRule(_ ruleId: String, apiService: APIService)
    -> SearchViewModelFilterSelectionSnapshot
  {
    let profileKey = apiService.profileKey ?? "missing-profile"
    let hardKey = "selectedCustomFilterRuleId_\(profileKey)"
    let softKey = "selectedSoftFilterRuleId_\(profileKey)"
    let snapshot = SearchViewModelFilterSelectionSnapshot(
      hardKey: hardKey,
      softKey: softKey,
      hardValue: UserDefaults.standard.string(forKey: hardKey),
      softValue: UserDefaults.standard.string(forKey: softKey)
    )
    UserDefaults.standard.removeObject(forKey: hardKey)
    UserDefaults.standard.set(ruleId, forKey: softKey)
    return snapshot
  }

  func restore() {
    if let hardValue {
      UserDefaults.standard.set(hardValue, forKey: hardKey)
    } else {
      UserDefaults.standard.removeObject(forKey: hardKey)
    }

    if let softValue {
      UserDefaults.standard.set(softValue, forKey: softKey)
    } else {
      UserDefaults.standard.removeObject(forKey: softKey)
    }
  }
}

private final class SearchViewModelURLProtocol: URLProtocol, @unchecked Sendable {
  static let stub = SearchViewModelURLProtocolStub()

  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "search-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = SearchViewModelURLProtocolTaskContext(
      request: request,
      clientBox: SearchViewModelURLProtocolClientBox(protocolInstance: self, client: client)
    )

    loadingTask = SearchViewModelURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: SearchViewModelURLProtocolTaskContext)
    -> Task<Void, Never>
  {
    Task {
      do {
        let stubResponse = try await SearchViewModelURLProtocol.stub.response(for: context.request)
        guard !Task.isCancelled else { return }
        context.clientBox.succeed(request: context.request, stubResponse: stubResponse)
      } catch {
        guard !Task.isCancelled else { return }
        context.clientBox.fail(error)
      }
    }
  }

  override func stopLoading() {
    let requestToCancel = request
    Task {
      await SearchViewModelURLProtocol.stub.recordCancellation(for: requestToCancel)
    }
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class SearchViewModelURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: SearchViewModelURLProtocolClientBox

  init(request: URLRequest, clientBox: SearchViewModelURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class SearchViewModelURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(request: URLRequest, stubResponse: SearchViewModelHTTPStubResponse) {
    guard let url = request.url else {
      fail(URLError(.badURL))
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: stubResponse.statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      fail(URLError(.badServerResponse))
      return
    }

    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: stubResponse.data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}

// MARK: - 模糊匹配分档（最佳结果排序）

extension SearchViewModelTests {
  func testFuzzyMatchScoreBandsNeverOverlapAcrossTitles() {
    // 完全相等高于一切
    XCTAssertEqual(fuzzyMatchScore(text: "The Movie", query: "the movie"), 1000)

    // 超长标题的前缀匹配仍高于短标题的包含匹配（长度罚分不再打穿类别）
    let longPrefixTitle = "The Target " + String(repeating: "x", count: 600)
    XCTAssertEqual(fuzzyMatchScore(text: longPrefixTitle, query: "the target"), 600)
    XCTAssertGreaterThan(
      fuzzyMatchScore(text: longPrefixTitle, query: "the target"),
      fuzzyMatchScore(text: "A short target", query: "target")
    )

    // 超长标题的包含匹配仍高于任意顺序匹配
    let longContainTitle = String(repeating: "x", count: 200) + "target"
    XCTAssertEqual(fuzzyMatchScore(text: longContainTitle, query: "target"), 300)
    XCTAssertGreaterThan(
      fuzzyMatchScore(text: longContainTitle, query: "target"),
      fuzzyMatchScore(text: "Hamilton", query: "hml")
    )

    // 顺序匹配不低于档位下限，不匹配固定为 -1
    XCTAssertGreaterThanOrEqual(fuzzyMatchScore(text: "Hamilton", query: "hml"), 100)
    XCTAssertEqual(fuzzyMatchScore(text: "Nobody", query: "zzz"), -1)
  }

  func testFuzzyMatchScoreSubsequencePrefersWordStartAndConsecutive() {
    // 词首匹配高于非词首匹配（query 非连续子串，走顺序匹配档）
    XCTAssertGreaterThan(
      fuzzyMatchScore(text: "the lord", query: "lrd"),
      fuzzyMatchScore(text: "belorded", query: "lrd")
    )
    // 部分连续匹配高于全程分散（"ab" 紧邻 vs 每字符间隔）
    XCTAssertGreaterThan(
      fuzzyMatchScore(text: "xabxc", query: "abc"),
      fuzzyMatchScore(text: "xaxbxc", query: "abc")
    )
  }

  func testFuzzyMatchScoreChineseTitles() {
    // 完全相等最高
    XCTAssertEqual(fuzzyMatchScore(text: "流浪地球", query: "流浪地球"), 1000)
    // 前缀匹配高于包含匹配
    XCTAssertGreaterThan(
      fuzzyMatchScore(text: "流浪地球 2", query: "流浪地球"),
      fuzzyMatchScore(text: "我喜欢的流浪地球", query: "流浪地球")
    )
    // 中文标题无词首加分时，紧邻匹配仍高于间隔更远的匹配
    XCTAssertGreaterThan(
      fuzzyMatchScore(text: "流浪地球", query: "流地球"),
      fuzzyMatchScore(text: "流啊浪啊地球", query: "流地球")
    )
    // 不匹配固定为 -1
    XCTAssertEqual(fuzzyMatchScore(text: "三体", query: "流浪地球"), -1)
  }

  func testBestResultsOnlyFillCurrentUnifiedQuery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setMediaResults("""
      [
        {"tmdb_id":1,"source":"themoviedb","title":"星际","type":"电影"},
        {"tmdb_id":2,"source":"themoviedb","title":"星际迷航","type":"电影","popularity":55},
        {"tmdb_id":3,"source":"themoviedb","title":"星际迷航","type":"电影","popularity":45},
        {"tmdb_id":4,"source":"themoviedb","title":"星际穿越","type":"电影","popularity":35},
        {"tmdb_id":5,"source":"themoviedb","title":"星际冒险","type":"电影","popularity":25},
        {"tmdb_id":6,"source":"themoviedb","title":"星际旅行","type":"电影","popularity":15},
        {"tmdb_id":7,"source":"themoviedb","title":"热片","type":"电影","popularity":1200},
        {"tmdb_id":8,"source":"themoviedb","title":"星河际遇","type":"电影","popularity":0}
      ]
      """, forQuery: "星际")
    let model = SearchViewModel(apiService: service)
    model.query = "星际"
    await model.autoSearch()
    await model.waitForSuggestions()
    let titles = model.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertLessThan(try XCTUnwrap(titles.firstIndex(of: "星河际遇")), try XCTUnwrap(titles.firstIndex(of: "热片")))
    XCTAssertEqual(model.suggestions, ["星际迷航", "星际穿越", "星际冒险"])
    XCTAssertFalse(scope.hasSearchSuggestions)
    XCTAssertTrue(scope.recentSearches.isEmpty)
    model.searchType = .resource
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, [])
    model.searchType = .unified
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, [], "切回来不能从保留的旧卡片恢复临时补全")
    await model.autoSearch()
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions.count, 3)
    let cards = Self.mediaTitles(of: model)
    model.isSearchRootVisible = false
    scope.collectSearchMedia([MediaInfo(title: "星际穿越")], tier: .personal)
    model.refreshSuggestions()
    await model.waitForSuggestions()
    XCTAssertTrue(model.suggestions.isEmpty)
    model.isSearchRootVisible = true
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["星际穿越"], "返回时只保留实际点开的片名")
    XCTAssertEqual(Self.mediaTitles(of: model), cards)
    model.query = "星"
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["星际穿越"])
    model.pauseAutoSearch()
  }

  func testDetailNavigationDiscardsInFlightCompletionsButKeepsSearchResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await service.accountData.clearSearchRecords()
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    let gate = SearchAsyncGate()
    await stub.setGate(gate, forQuery: "new")
    let model = SearchViewModel(apiService: service)
    model.query = "new"
    let pending = Task { await model.submitCurrentSearch() }
    defer { pending.cancel() }
    try await withTimeout("start unified search before entering detail") {
      await stub.waitForRequest(query: "new")
    }
    model.isSearchRootVisible = false
    model.isSearchRootVisible = true
    await gate.open()
    await pending.value
    await model.waitForSuggestions()
    XCTAssertEqual(Self.mediaTitles(of: model), ["New Result"])
    XCTAssertTrue(model.suggestions.isEmpty)
    await model.submitCurrentSearch()
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["New Result"])
  }

  func testBestResultsFilterNoiseAndNonChineseAliasesWithoutChangingCards() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setMediaResults("""
      [
        {"tmdb_id":1,"title":"MOV2356","type":"电影"},
        {"tmdb_id":2,"title":"影视作品","original_title":"Movie A","type":"电影"},
        {"tmdb_id":3,"title":"Movie B","type":"电影"},
        {"tmdb_id":4,"title":"影片","original_title":"Movie 中文版","type":"电影"}
      ]
      """, forQuery: "mov")
    let model = SearchViewModel(apiService: service)
    model.query = "mov"
    await model.submitCurrentSearch()
    await model.waitForSuggestions()
    XCTAssertEqual(Set(Self.mediaTitles(of: model)), ["MOV2356", "影视作品", "Movie B", "影片"])
    XCTAssertEqual(Set(model.suggestions), ["Movie B", "Movie 中文版"])
    XCTAssertFalse(scope.hasSearchSuggestions)
  }

  func testRepeatedQueryWithNoResultsCannotReuseOldSuggestionsOrRecordFocus() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    let model = SearchViewModel(apiService: service)
    model.query = "old"
    await model.submitCurrentSearch()
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["Old Result"])

    await stub.setMediaResults("[]", forQuery: "old")
    await model.submitCurrentSearch()
    await model.waitForSuggestions()
    XCTAssertNotNil(model.unifiedEmptyResultHint)
    XCTAssertEqual(Self.mediaTitles(of: model), ["Old Result"])
    XCTAssertTrue(model.suggestions.isEmpty)
    model.noteUnifiedResultFocused()
    XCTAssertTrue(scope.recentSearches.isEmpty)
  }

  func testSwitchingScopesDiscardsPendingCompletionsButKeepsResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await service.accountData.clearSearchRecords()
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    let gate = SearchAsyncGate()
    await stub.setGate(gate, forQuery: "new")
    let model = SearchViewModel(apiService: service)
    model.query = "new"
    let pending = Task { await model.submitCurrentSearch() }
    defer { pending.cancel() }
    try await withTimeout("start unified search before switching scope") {
      await stub.waitForRequest(query: "new")
    }
    model.searchType = .resource
    model.searchType = .unified
    await gate.open()
    await pending.value
    await model.waitForSuggestions()
    XCTAssertEqual(Self.mediaTitles(of: model), ["New Result"])
    XCTAssertTrue(model.suggestions.isEmpty)
    await model.submitCurrentSearch()
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["New Result"], "再次主动搜索才能产生新一轮临时补全")
  }

  func testTypingKeepsMatchingLocalSuggestionsAndWaitsForCommittedBinding() async throws {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    scope.collectSearchNames(["星际穿越", "星际旅行", "Long Journey"])
    let model = SearchViewModel(apiService: service)
    model.unifiedSearchDebounceNanoseconds = 60_000_000_000
    defer { model.pauseAutoSearch() }
    for type in [SearchType.unified, .resource, .subtitle] {
      model.searchType = type
      model.query = "星"
      await model.waitForSuggestions()
      XCTAssertEqual(model.suggestions, ["星际穿越", "星际旅行"])
      var changes: [[String]] = []
      let observation = model.$suggestions.dropFirst().sink { changes.append($0) }
      model.query = "星际"
      await model.waitForSuggestions()
      XCTAssertEqual(model.suggestions, ["星际穿越", "星际旅行"])
      XCTAssertTrue(changes.isEmpty, "相同候选不应先清空再发布")
      observation.cancel()
      model.updateQueryComposition(isComposing: true)
      XCTAssertTrue(model.suggestions.isEmpty)
      model.query = "lon"
      model.updateQueryComposition(isComposing: false, text: "星际穿")
      await model.waitForSuggestions()
      XCTAssertTrue(model.suggestions.isEmpty, "上屏通知先到时不能拿旧拼音补全")
      model.query = "星际穿"
      await model.waitForSuggestions()
      XCTAssertEqual(model.suggestions, ["星际穿越"])
      model.query = ""
      XCTAssertTrue(model.suggestions.isEmpty)
    }
  }

  func testQueryChangeFiltersVisibleLocalSuggestionsBeforeLookupReturns() async throws {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    scope.collectSearchNames(["星际穿越", "星球大战", "星际", "飞向星际", "Long Journey"])
    let model = SearchViewModel(apiService: service)
    model.unifiedSearchDebounceNanoseconds = 60_000_000_000
    defer { model.pauseAutoSearch() }

    for type in [SearchType.unified, .resource, .subtitle] {
      model.searchType = type
      model.query = "星"
      await model.waitForSuggestions()
      XCTAssertEqual(model.suggestions, ["星际穿越", "星球大战", "星际", "飞向星际"])

      model.query = " 星际 "
      XCTAssertEqual(model.suggestions, ["星际穿越", "飞向星际"], "改字后立即撤下不匹配和完全相同的词")
      await model.waitForSuggestions()
      XCTAssertEqual(model.suggestions, ["星际穿越", "飞向星际"])

      model.query = "long"
      XCTAssertTrue(model.suggestions.isEmpty, "整词替换后不应短暂保留旧候选")
      await model.waitForSuggestions()
      XCTAssertEqual(model.suggestions, ["Long Journey"])
      model.query = " LONG J "
      XCTAssertEqual(model.suggestions, ["Long Journey"])
      model.query = "long journey"
      XCTAssertTrue(model.suggestions.isEmpty)
    }
  }

  func testTemporaryCompletionsPreferAliasPrefixAndExpireSeparatelyFromLocalNames() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    scope.collectSearchNames(["星际穿越"])
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setMediaResults("""
      [{"tmdb_id":1,"title":"飞向星际","original_name":"星际旅行","type":"电影"}]
      """, forQuery: "星")
    let model = SearchViewModel(apiService: service)
    defer { model.pauseAutoSearch() }
    model.query = "星"
    await model.submitCurrentSearch()
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["星际穿越", "星际旅行"])
    model.query = "星际"
    XCTAssertEqual(model.suggestions, ["星际穿越"], "改字时立即撤回第五级，保留匹配的本地候选")
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["星际穿越"])
  }

  func testLocalCompletionsFollowScopeHistoryAndComposition() async throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    scope.collectSearchMedia([
      MediaInfo(title: "星际穿越", original_title: "Interstellar"),
      MediaInfo(title: "Arrival", original_title: "降临 Arrival"),
    ])
    scope.collectSuggestions([try XCTUnwrap(SuggestionName("星际导演", person: true))], tier: .personal)
    scope.recordSearch("星际")
    scope.recordSearch("星际字幕.srt")
    let model = SearchViewModel(apiService: service)
    model.unifiedSearchDebounceNanoseconds = 60_000_000_000
    model.query = "星"
    model.query = "星际"
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["星际导演", "星际穿越"])
    model.updateQueryComposition(isComposing: true)
    XCTAssertTrue(model.suggestions.isEmpty)
    model.updateQueryComposition(isComposing: false)
    model.searchType = .subtitle
    model.query = "星"
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["星际", "星际穿越"])
    model.query = "int"
    await model.waitForSuggestions()
    XCTAssertTrue(model.suggestions.isEmpty)
    model.query = "降临"
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, ["降临 Arrival"])
    await scope.clearSearchRecords()
    model.refreshSuggestions()
    await model.waitForSuggestions()
    XCTAssertTrue(model.suggestions.isEmpty)
  }

  func testTMDBPeopleAndUnspecifiedSourcesDoNotDisableMoviePopularity() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    let model = SearchViewModel(apiService: service)
    for term in ["星际", "银河"] {
      let extra = term == "银河" ? #",{"tmdb_id":3,"title":"银河丙","type":"电影","popularity":9999}"# : ""
      await stub.setMediaResults("""
        [
          {"tmdb_id":1,"source":"themoviedb","title":"\(term)甲","type":"电影","popularity":1},
          {"tmdb_id":2,"source":"themoviedb","title":"\(term)乙","type":"电影","popularity":100}
          \(extra)
        ]
        """, forQuery: term)
      if term == "星际" {
        await stub.setPersonResults(
          #"[{"source":"themoviedb","id":33,"name":"星际人","popularity":5}]"#, forQuery: term)
      }
      model.query = term
      await model.submitCurrentSearch()
      let names = model.bestResults.compactMap { item -> String? in
        switch item {
        case .media(let media): media.title
        case .person(let person): person.name
        }
      }
      XCTAssertEqual(names, term == "星际" ? ["星际乙", "星际人", "星际甲"] : ["银河乙", "银河甲", "银河丙"])
    }
  }

  func testMixedSourcesNeverCompareRawPopularityOnEqualText() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    await SearchViewModelURLProtocol.stub.setMediaResults("""
      [
        {"douban_id":"1","source":"douban","title":"银河甲","type":"电影"},
        {"tmdb_id":2,"source":"themoviedb","title":"银河乙","type":"电影","popularity":1000}
      ]
      """, forQuery: "银河")
    let model = SearchViewModel(apiService: service)
    model.query = "银河"
    await model.autoSearch()
    XCTAssertEqual(model.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }, ["银河甲", "银河乙"])
  }


  func testPopularityBoostNormalizesPerSource() {
    func popularityBoost(source: String?, popularity: Double) -> Int {
      MediaPopularity.points(popularity, scale: MediaPopularity.scale(source: source)) ?? 0
    }
    // TMDB 热度指数：log10 基数 3，封顶 149
    XCTAssertEqual(popularityBoost(source: "themoviedb", popularity: 0.6), 10)
    XCTAssertEqual(popularityBoost(source: "themoviedb", popularity: 3), 30)
    XCTAssertEqual(popularityBoost(source: "themoviedb", popularity: 1900), 149)
    XCTAssertEqual(popularityBoost(source: "themoviedb", popularity: 0), 0)
    // AniList 收藏数：log10 基数 6，避免数十万收藏数全部顶满
    XCTAssertEqual(popularityBoost(source: "anilist", popularity: 4732), 91)
    XCTAssertEqual(popularityBoost(source: "anilist", popularity: 742091), 146)
    // 无热度来源与非法值不加分
    XCTAssertEqual(popularityBoost(source: "douban", popularity: 8), 0)
    XCTAssertEqual(popularityBoost(source: "bangumi", popularity: 8), 0)
    XCTAssertEqual(popularityBoost(source: nil, popularity: 8), 0)
  }

  func testBestResultsBoostedByPopularityWithinSingleSource() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    // 同来源（TMDB）：B 是长标题包含匹配（分低但超热），A 是短标题包含匹配（分高但冷门）。
    // 加权后 B 的热度加分应使其反超 A。
    let longTitle = String(repeating: "x", count: 250) + "abc"
    await SearchViewModelURLProtocol.stub.setMediaResults(
      """
      [
        {"tmdb_id": 2001, "source": "themoviedb", "title": "xxabcxxxx", "type": "电影", "year": "2026", "poster_path": "/a.jpg", "popularity": 0.5},
        {"tmdb_id": 2002, "source": "themoviedb", "title": "\(longTitle)", "type": "电影", "year": "2026", "poster_path": "/b.jpg", "popularity": 500}
      ]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "abc"
    await viewModel.autoSearch()

    XCTAssertFalse(viewModel.isLoading)
    let titles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertEqual(titles, [longTitle, "xxabcxxxx"])
  }

  /// F-055：人物最佳结果的准入必须与卡片渲染使用同一套图片判据。
  ///
  /// 这里刻意构造「三个条件同时成立」的最坏情形：查询词 `abc` 与人物名 `zzz` 完全不匹配
  /// （`maxS == -1 < 50`）且 douban 热度不加分（`pop < 1`）。旧准入读的是 TMDB 专属
  /// `profile_path`，会把「有可渲染豆瓣头像但无 profile_path」的人物当成无图低质结果排除出
  /// 最佳结果，而同一人仍出现在下方人物行（卡片用 source-aware 判定能渲染出图）。
  /// 生产环境实际触发较弱（豆瓣来源通常标题匹配分很高，`maxS < 50` 不成立），
  /// 此例固化的是判据本身而非频率。
  func testBestResultsAdmitPersonWithSourceAwareAvatarButNoTMDBProfilePath() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    service.useImageCache = false
    configureDiscoveryPermissionSession(service)

    // 媒体/合集侧清空，确保最佳结果只由人物决定。
    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "abc")
    await SearchViewModelURLProtocol.stub.setPersonResults(
      """
      [
        {
          "source": "douban",
          "id": 7,
          "name": "zzz",
          "profile_path": null,
          "avatar": "https://img1.doubanio.com/view/personage/s/public/abc123.jpg"
        }
      ]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "abc"
    await viewModel.autoSearch()

    XCTAssertFalse(viewModel.isLoading)
    let personNames = viewModel.bestResults.compactMap { item -> String? in
      if case .person(let person) = item { return person.name }
      return nil
    }
    XCTAssertEqual(personNames, ["zzz"], "有可渲染头像的人物不应因缺少 TMDB profile_path 被排除")
  }

  // MARK: - F-044 搜索人物职位翻译

  /// 中文界面下，人物行副标题不得显示 canonical 英文 `job`。
  func testSearchPersonJobIsTranslatedForPersonRow() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let savedLanguage = TranslationHelper.currentLanguage
    TranslationHelper.currentLanguage = .zhHans
    defer { TranslationHelper.currentLanguage = savedLanguage }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setPersonResults(
      """
      [{ "source": "themoviedb", "id": 11, "name": "张三", "job": "Director" }]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "abc"
    await viewModel.autoSearch()

    // 详情页的同一个人经 `StaffManager.processCrew` 后就是「导演」，
    // 两个界面对同一职位必须给出一致文案。
    XCTAssertEqual(viewModel.personPaginator?.items.map(\.job), ["导演"])
  }

  /// 最佳结果卡片副标题与人物行同源，同样不得漏翻。
  func testSearchPersonJobIsTranslatedForBestResultSubtitle() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let savedLanguage = TranslationHelper.currentLanguage
    TranslationHelper.currentLanguage = .zhHans
    defer { TranslationHelper.currentLanguage = savedLanguage }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    service.useImageCache = false
    configureDiscoveryPermissionSession(service)

    // 媒体侧清空，确保最佳结果只由人物决定。头像用于通过最佳结果准入（F-055 的判据）。
    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "abc")
    await SearchViewModelURLProtocol.stub.setPersonResults(
      """
      [
        {
          "source": "douban", "id": 12, "name": "zzz", "job": "Director",
          "profile_path": null,
          "avatar": "https://img1.doubanio.com/view/personage/s/public/abc123.jpg"
        }
      ]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "abc"
    await viewModel.autoSearch()

    let bestPersonJobs = viewModel.bestResults.compactMap { item -> String? in
      if case .person(let person) = item { return person.job }
      return nil
    }
    XCTAssertEqual(bestPersonJobs, ["导演"])
  }

  /// 阴性对照：已翻译值再次经过投影必须原样保留，不能叠加成「导演/导演」。
  func testSearchPersonJobProjectionIsIdempotentForTranslatedValue() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let savedLanguage = TranslationHelper.currentLanguage
    TranslationHelper.currentLanguage = .zhHans
    defer { TranslationHelper.currentLanguage = savedLanguage }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setPersonResults(
      """
      [{ "source": "douban", "id": 13, "name": "李四", "job": "导演", "character": "Neo" }]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "abc"
    await viewModel.autoSearch()

    XCTAssertEqual(viewModel.personPaginator?.items.map(\.job), ["导演"])
  }

  /// 阴性对照：多职位按 "/" 逐项翻译，且没有 job 的人物不被凭空造出职位、character 原样保留。
  func testSearchPersonJobProjectionHandlesMultiJobAndMissingJob() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let savedLanguage = TranslationHelper.currentLanguage
    TranslationHelper.currentLanguage = .zhHans
    defer { TranslationHelper.currentLanguage = savedLanguage }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setPersonResults(
      """
      [
        { "source": "themoviedb", "id": 14, "name": "王五", "job": "Director/Writer" },
        { "source": "themoviedb", "id": 15, "name": "赵六", "character": "Neo" }
      ]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.mediaSearchSource = nil
    viewModel.query = "abc"
    await viewModel.autoSearch()

    let items = try XCTUnwrap(viewModel.personPaginator?.items)
    XCTAssertEqual(items.count, 2)
    XCTAssertEqual(items[0].job, "导演/编剧")
    XCTAssertNil(items[1].job, "没有 job 的人物不应被投影出职位")
    XCTAssertEqual(items[1].character, "Neo", "character 不应被职位投影影响")
  }

  func testBestResultsDisablePopularityBoostForMixedSources() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    // 混合来源（TMDB + 豆瓣）：热度口径不可比，全部不计算热度，纯按匹配分排序。
    let longTitle = String(repeating: "x", count: 250) + "abc"
    await SearchViewModelURLProtocol.stub.setMediaResults(
      """
      [
        {"tmdb_id": 2003, "source": "themoviedb", "title": "\(longTitle)", "type": "电影", "year": "2026", "poster_path": "/a.jpg", "popularity": 500},
        {"douban_id": "2004", "source": "douban", "title": "xxabcxxxx", "type": "电影", "year": "2026", "poster_path": "/b.jpg", "popularity": null}
      ]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "abc"
    await viewModel.autoSearch()

    XCTAssertFalse(viewModel.isLoading)
    let titles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertEqual(titles, ["xxabcxxxx", longTitle])
  }

  func testBestResultsFilteredOutItemDoesNotCountAsMixedSource() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    // 豆瓣项因无海报且完全不匹配被过滤掉，不构成可见混池：TMDB 热度加权仍应生效。
    let longTitle = String(repeating: "x", count: 250) + "abc"
    await SearchViewModelURLProtocol.stub.setMediaResults(
      """
      [
        {"tmdb_id": 2005, "source": "themoviedb", "title": "\(longTitle)", "type": "电影", "year": "2026", "poster_path": "/a.jpg", "popularity": 500},
        {"tmdb_id": 2006, "source": "themoviedb", "title": "xxabcxxxx", "type": "电影", "year": "2026", "poster_path": "/b.jpg", "popularity": 0.5},
        {"douban_id": "2007", "source": "douban", "title": "zzzzzz", "type": "电影", "year": "2026", "poster_path": null, "popularity": null}
      ]
      """,
      forQuery: "abc"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "abc"
    await viewModel.autoSearch()

    XCTAssertFalse(viewModel.isLoading)
    let titles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertEqual(titles, [longTitle, "xxabcxxxx"])
  }
}

// MARK: - 最佳结果里的入库影片

extension SearchViewModelTests {
  func testTitleMatchScoreIgnoresPunctuationButNotGaps() {
    for (title, query, range) in [
      ("流浪地球", "流浪地球", 1000...1000), ("流浪地球2", "流浪地球", 600...700), ("流浪地球", "地球", 300...400),
      ("Spider-Man", "spider man", 1000...1000), ("蜘蛛侠：英雄无归", "蜘蛛侠英雄无归", 1000...1000),
      ("莱昂纳多·迪卡普里奥", "莱昂纳多迪卡普里奥", 1000...1000), ("哈利波特", "哈利·波特", 1000...1000),
      ("《流浪地球》", "流浪地球", 1000...1000), ("Mamma Mia!", "mamma mia", 1000...1000), ("#Alive", "alive", 1000...1000),
      ("Spider-Man", "spiderman", 1000...1000), ("Spider-Man", "spider m", 600...700),
      ("Mission: Impossible - Fallout", "mission impossible fall", 600...700),
      ("哈利·波特与魔法石", "哈利波特", 600...700), ("新·哈利·波特", "哈利波特", 300...400),
    ] {
      XCTAssertTrue(range.contains(titleMatchScore(title, query: query)), "\(query) → \(title)")
    }
    for (title, query) in [
      ("流浪地球", "流地球"), ("Hamilton", "hml"), ("You Promised", "up"),
      ("I, Tonya", "it"), ("The Matrix", "them"), ("Car Story", "cars"),
      ("流浪地球", "！"), ("流浪地球", ""),
    ] {
      XCTAssertLessThan(titleMatchScore(title, query: query), 300, "\(query) → \(title)")
    }
  }

  private func makeLibraryRankingModel(
    version: String = "v3.2.8", query: String, media: [MediaInfo], library: Set<Int>
  ) -> (SearchViewModel, LibraryRankingService) {
    let service = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: LibraryRankingService.self).current
    } as! LibraryRankingService
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
    service.media = media
    service.library = library
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .themoviedb
    model.query = query
    return (model, service)
  }

  private static func movie(_ id: Int, _ title: String, popularity: Double) -> MediaInfo {
    MediaInfo(tmdb_id: id, source: "themoviedb", title: title, type: "电影", popularity: popularity)
  }

  private static func people(_ names: [String], popularity: Double) throws -> [Person] {
    let rows = names.enumerated().map {
      #"{"id":\#($0.offset + 1),"source":"themoviedb","name":"\#($0.element)","profile_path":"/p.jpg","popularity":\#(popularity)}"#
    }
    return try JSONDecoder().decode([Person].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
  }

  func testBestResultsRaiseLibraryItemsOnlyForContiguousTitlesWithinTheSameBand() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let (model, service) = makeLibraryRankingModel(
      query: "地球",
      media: [
        Self.movie(5, "地动仪与球", popularity: 50), Self.movie(4, "地心引力球场", popularity: 1),
        Self.movie(3, "我的地球", popularity: 60), Self.movie(2, "流浪地球", popularity: 5),
        Self.movie(1, "地球", popularity: 1),
      ],
      library: [2, 4])
    await model.autoSearch()

    XCTAssertEqual(
      Self.mediaTitles(of: model), ["地球", "流浪地球", "我的地球", "地动仪与球", "地心引力球场"],
      "入库只在同一匹配档内提前，隔字匹配的不提前")
    let query = try XCTUnwrap(MediaStatusQuery(service.media[3]))
    XCTAssertEqual(service.cachedCardHit(for: query)?.title, "已入库 · Emby")
    XCTAssertEqual(service.statusBatches, 1, "首批结果合成一次查询")
    XCTAssertEqual(Set(service.counts), [20], "翻页要一直用同样的每页数量")
  }

  func testBestResultsRaiseLibraryItemWhenOnlyPunctuationDiffers() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let (model, _) = makeLibraryRankingModel(
      query: "哈利波特",
      media: [Self.movie(1, "哈利·波特与密室", popularity: 60), Self.movie(2, "哈利·波特与魔法石", popularity: 5)],
      library: [2])
    await model.autoSearch()

    XCTAssertEqual(Self.mediaTitles(of: model), ["哈利·波特与魔法石", "哈利·波特与密室"])

    // 没有海报、热度又低时，匹配分过低会被整条过滤。
    let (english, _) = makeLibraryRankingModel(
      query: "spider man",
      media: [Self.movie(3, "Spider and Man", popularity: 60), Self.movie(4, "Spider-Man", popularity: 0.5)],
      library: [])
    await english.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: english), ["Spider-Man", "Spider and Man"])
  }

  func testLargerFirstPageKeepsRoomForMatchingCollection() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let films = (1...20).map { Self.movie($0, "哈利·波特\($0)", popularity: 60) }
    let (model, service) = makeLibraryRankingModel(query: "哈利波特", media: films, library: [20])
    service.collections = [
      MediaInfo(source: "themoviedb", title: "哈利·波特外传", type: "系列", poster_path: "/c.jpg", collection_id: 1)
    ]
    await model.autoSearch()

    let titles = Self.mediaTitles(of: model)
    XCTAssertEqual(titles.count, 12, "留给系列后，剩下的位置仍由影片补满")
    XCTAssertEqual(titles.first, "哈利·波特20", "排在首批末尾的入库影片也能提前")
    XCTAssertTrue(titles.contains("哈利·波特外传"), "首批影片变多后不能挤掉系列")

    // 隔了字才对上的人物不能挤掉影片。
    let (weak, weakService) = makeLibraryRankingModel(query: "哈利波特", media: films, library: [])
    weakService.people = try Self.people(["哈大利波特"], popularity: 80)
    await weak.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: weak).count, 12)
  }

  /// 名字都对不上时完全按热度排，影片不能越过更热门的人物。
  func testUnmatchedBestResultsKeepPopularityOrder() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let (model, service) = makeLibraryRankingModel(
      query: "zzz", media: (1...10).map { Self.movie($0, "影片\($0)", popularity: 5) }, library: [])
    service.people = try Self.people((1...6).map { "人物\($0)" }, popularity: 80)
    await model.autoSearch()

    let people = model.bestResults.prefix(6).filter { if case .person = $0 { true } else { false } }
    XCTAssertEqual(people.count, 6)
    XCTAssertEqual(Self.mediaTitles(of: model).count, 6)
  }

  /// 重搜同一个词时卡片留在原位，入库和删除都要按新一轮结果更新。
  func testBestResultCardRefreshesLibraryTitleForNewSearchOfSameTerm() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let film = Self.movie(1, "流浪地球", popularity: 5)
    let (model, service) = makeLibraryRankingModel(query: "地球", media: [film], library: [])
    await model.submitCurrentSearch()
    let query = try XCTUnwrap(MediaStatusQuery(film))
    let firstID = try XCTUnwrap(model.moviePaginator?.listID)

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(
      rootView: SearchedLibraryCard(model: model, query: query)
        .environmentObject(service as APIService)
        .environment(\.scenePhase, .active))
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    func showsLibraryTitle() throws -> Bool {
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.preferredRange = .standard
      // 卡片居中，只截它那一块。逐像素检查整屏在未优化的测试构建里要十几秒。
      let size = CGSize(width: 560, height: 240)
      let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        window.drawHierarchy(in: window.bounds.offsetBy(
          dx: size.width / 2 - window.bounds.midX, dy: size.height / 2 - window.bounds.midY), afterScreenUpdates: true)
      }
      let bitmap = try XCTUnwrap(image.cgImage)
      guard bitmap.bitsPerPixel == 32 else { throw XCTSkip("需要 32 位图像采样") }
      let data = try XCTUnwrap(bitmap.dataProvider?.data)
      let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
      return stride(from: 0, to: bitmap.height * bitmap.bytesPerRow, by: 4).contains {
        Int(bytes[$0 + 1]) > max(Int(bytes[$0]), Int(bytes[$0 + 2])) + 60
      }
    }
    func waitForTitle(_ visible: Bool, _ message: String) async throws {
      for _ in 0..<60 where try showsLibraryTitle() != visible { try await Task.sleep(for: .milliseconds(50)) }
      XCTAssertEqual(try showsLibraryTitle(), visible, message)
    }
    try await Task.sleep(for: .milliseconds(300))
    try await waitForTitle(false, "还没入库")

    service.library = [1]
    service.sessionScope.mediaCardStatuses.invalidateAll()
    await model.submitCurrentSearch()
    XCTAssertNotEqual(model.moviePaginator?.listID, firstID)
    try await waitForTitle(true, "同一个词重搜后要显示已入库")

    service.library = []
    service.sessionScope.mediaCardStatuses.invalidateAll()
    await model.submitCurrentSearch()
    try await waitForTitle(false, "删除后重搜要撤下已入库")
  }

  func testSupersededSearchDoesNotQueryLibraryStatus() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let (model, service) = makeLibraryRankingModel(
      query: "地球", media: [Self.movie(1, "流浪地球", popularity: 5)], library: [1])
    let gate = SearchAsyncGate()
    service.mediaGate = gate
    let search = Task { await model.autoSearch() }
    for _ in 0..<1000 where service.counts.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
    XCTAssertFalse(service.counts.isEmpty)
    model.query = "月球"
    await gate.open()
    await search.value
    model.pauseAutoSearch()
    XCTAssertEqual(service.statusBatches, 0, "搜索框已换词，旧一轮不再查入库状态")
    XCTAssertTrue(model.bestResults.isEmpty)
  }

  func testSlowLibraryStatusKeepsOriginalOrderAndOldBackendSkipsLookup() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    await SearchViewModelURLProtocol.stub.reset()

    let media = [Self.movie(1, "我的地球", popularity: 60), Self.movie(2, "流浪地球", popularity: 5)]
    let (model, service) = makeLibraryRankingModel(query: "地球", media: media, library: [2])
    let gate = SearchAsyncGate()
    service.statusGate = gate
    model.libraryStatusTimeoutNanoseconds = 20_000_000
    // 相当于屏幕上的卡片也在等。没人等的查询不会发出，不能靠超时和合批的先后来保证。
    let query = try XCTUnwrap(MediaStatusQuery(media[1]))
    let card = Task { try await service.mediaCardStatus(for: query) }
    await model.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: model), ["我的地球", "流浪地球"])

    await gate.open()
    _ = try await card.value
    XCTAssertNotNil(service.cachedCardHit(for: query), "超时后查询照常完成，卡片可以补上提示")
    XCTAssertEqual(Self.mediaTitles(of: model), ["我的地球", "流浪地球"], "显示后不再换位置")

    let (oldModel, oldService) = makeLibraryRankingModel(version: "v3.2.0", query: "地球", media: media, library: [2])
    await oldModel.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: oldModel), ["我的地球", "流浪地球"])
    XCTAssertEqual(oldService.statusBatches, 0)
  }
}

// MARK: - F-140 / F-141 搜索提交词的规范化与年份词法

extension SearchViewModelTests {
  /// F-140：尾随空格必须在下发请求与本地评分之前被去掉，两者共用同一个串。
  ///
  /// 后端 `StringUtils.get_keyword` 自己会 `.strip()`，所以旧实现发出去的请求本来就干净；
  /// 但「最佳匹配」评分读的是用户原串，`fuzzyMatchScore(text: "Hamilton", query: "Hamilton ")`
  /// 走到顺序匹配档、文本先被消耗完而返回 `-1` —— 精确标题反而被 `Hamilton Musical`
  /// 这类带后缀的标题（包含匹配，684 分）反超。
  ///
  /// 这里同时断言两件事：请求确实按 `Hamilton` 发出（stub 按 title 值取响应，
  /// 若发的是带空格的串会取到空结果），以及精确标题排第一。
  func testTrailingWhitespaceIsStrippedBeforeRequestAndScoring() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setMediaResults(
      """
      [
        {"tmdb_id": 3001, "source": "themoviedb", "title": "Hamilton Musical", "type": "电影", "year": "2020", "poster_path": "/b.jpg", "popularity": 10},
        {"tmdb_id": 3002, "source": "themoviedb", "title": "Hamilton", "type": "电影", "year": "2020", "poster_path": "/a.jpg", "popularity": 10}
      ]
      """,
      forQuery: "Hamilton"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "Hamilton "
    await viewModel.autoSearch()

    XCTAssertEqual(viewModel.unifiedQuery, "Hamilton", "提交词必须是规范化后的串")
    // 刻意**不**用 `waitForRequest` 断言请求串：stub 按 `title` 值取响应，若发出的是带空格的
    // 串就取不到上面这份数据，下面的标题断言会连带失败 —— 这同时覆盖了「请求规范化」与
    // 「评分用同一个串」两半。而 `waitForRequest` 无超时，一旦请求串不符会死等而不是失败，
    // 反向验证时会挂住整个测试进程。

    let titles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertEqual(titles, ["Hamilton", "Hamilton Musical"], "精确标题不得被带后缀标题反超")
  }

  /// F-140：纯空白搜索词不得启动搜索。
  ///
  /// `"   ".isEmpty == false`，所以旧守卫 `guard !query.isEmpty` 拦不住 ——
  /// 会带着一串空格走完整个聚合搜索（四个分页器 + 订阅分享）并置 `hasSearched = true`，
  /// 结果必然为空，用户看到的是一个搜过、但没有结果的页面。
  /// F-140：纯空白提交不发请求。从**全新** ViewModel 起步只保留这一条真正有判别力的断言 ——
  /// `hasSearched` / `isLoading` / `bestResults` 在全新实例上本来就是初始值，怎么实现都过，
  /// 「上一轮结果不被清空」这类语义由下面两条从「已有结果 / 在途搜索」起步的用例负责。
  func testWhitespaceOnlyQueryDoesNotStartSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = " \n\t "
    await viewModel.autoSearch()

    XCTAssertEqual(viewModel.unifiedQuery, "", "空白串不该被记成一次提交")
    let mediaRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")
    let shareRequestCount = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/subscribe/shares")
    XCTAssertEqual(mediaRequestCount, 0, "纯空白不得触发任何搜索请求")
    XCTAssertEqual(shareRequestCount, 0)
  }

  /// 搜索框清空后聚合结果不再对应任何搜索词：立即撤下，交给热门行，且不再发请求。
  ///
  /// 与上一条配对：上一条从全新实例起步，证明空白串不发请求；本条从「已经搜出结果」
  /// 起步，证明清空搜索框会把上一轮聚合结果收走，而不是把旧结果留在屏幕上冒充空输入的内容。
  func testClearingQueryDiscardsUnifiedResultsWithoutNewRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()

    XCTAssertTrue(viewModel.hasSearched)
    XCTAssertEqual(Self.mediaTitles(of: viewModel), ["Old Result"])

    let mediaRequestCountBefore = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")

    viewModel.query = " \n\t "

    XCTAssertEqual(viewModel.unifiedQuery, "", "清空搜索框等于撤下上一次聚合检索词")
    XCTAssertFalse(viewModel.hasSearched, "空白搜索词下不存在「已经搜过」的聚合结果")
    XCTAssertEqual(Self.mediaTitles(of: viewModel), [], "上一轮聚合结果必须随搜索框清空而撤下")
    XCTAssertFalse(viewModel.isLoading)

    await viewModel.autoSearch()
    let mediaRequestCountAfter = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")
    XCTAssertEqual(mediaRequestCountAfter, mediaRequestCountBefore, "空白提交不得再发一次请求")
  }

  /// F-140：与上一条配对 —— 空白提交发生在**在途资源搜索**期间时不会把它取消掉
  /// （**现状固化**，本轮未改生产代码）。
  ///
  /// 这里刻意走 `.resource` 而不是 `.unified`：只有资源分支把在途任务存进 `searchStreamTask`
  /// （`.unified` 用的是几个局部 Task），所以「顺手补一个 `searchStreamTask?.cancel()`
  /// 再 return」这种改法只在资源分支上真的会打断搜索 —— 在 `.unified` 下它是空操作，
  /// 拿 `.unified` 写这条用例会得到一个测不出东西的假绿。
  ///
  /// 也正因如此，这条用例是**反悔保护**：将来若有人按「空白提交应先取消在途请求」的直觉去改，
  /// 这里会红。真要改也得连带处理 `isLoading` —— `finishSearchIfCurrent` 是清它的唯一出口
  /// 且带 generation 守卫，随手 cancel + 递增 generation 会把 `isLoading` 永久卡在 true。
  func testWhitespaceOnlySubmitDoesNotCancelInFlightSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "old")
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "new")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "old"
    await viewModel.autoSearch()

    // 流式搜索在 autoSearch 返回后才收尾（done 后还有一段收尾等待），轮询等同邻近用例。
    let firstDeadline = Date().addingTimeInterval(2)
    while viewModel.resourceResults.isEmpty && Date() < firstDeadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(viewModel.hasSearched)
    XCTAssertEqual(viewModel.resourceResults.first?.torrent_info?.title, "Old Resource")

    // 卡住「new」这一轮的资源搜索流，让它停在在途状态。
    let inFlightGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(
      inFlightGate, forPath: "/api/v1/search/title/stream")
    viewModel.query = "new"
    let inFlightTask = Task { @MainActor in
      await viewModel.autoSearch()
    }
    defer { inFlightTask.cancel() }

    try await withTimeout("in-flight resource search to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/search/title/stream", query: "new")
    }

    viewModel.query = "   "
    await viewModel.autoSearch()

    XCTAssertTrue(viewModel.isLoading, "空白提交不得取消在途搜索")

    await inFlightGate.open()
    // 注意：`inFlightTask` 只包住 `autoSearch()`，而资源分支在 `autoSearch()` 返回后才真正开始
    // 跑流（任务挂在 `searchStreamTask` 上）。所以这里必须轮询状态，不能 await 那个包装任务 ——
    // 它早就返回了，await 它等于什么都没等。
    // 收到 done 后实现里还有 1.5s 的收尾等待（`searchStreamDoneCloseDelay`），
    // 所以这里的上限比邻近用例宽一些，免得贴着边界偶然超时。
    let secondDeadline = Date().addingTimeInterval(5)
    while viewModel.isLoading && Date() < secondDeadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertEqual(
      viewModel.resourceResults.first?.torrent_info?.title, "New Resource",
      "在途搜索照常跑完并发布结果，没有被空白提交打断")
  }

  /// 三个标签各自保留结果：发起资源检索不能冲掉已经开始显示的聚合结果。
  func testSwitchingTabsKeepsEachSearchResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "shared-query")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "shared-query"
    await viewModel.autoSearch()

    let unifiedTitlesBefore = Self.mediaTitles(of: viewModel)
    XCTAssertFalse(unifiedTitlesBefore.isEmpty, "聚合检索应先拿到结果")
    let mediaRequestCountBefore = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")

    // 切到资源标签检索：不能冲掉聚合结果，也不该再发一遍聚合请求。
    viewModel.searchType = .resource
    await viewModel.autoSearch()

    XCTAssertEqual(viewModel.unifiedQuery, "shared-query", "资源检索不改写聚合检索词")
    XCTAssertTrue(viewModel.unifiedHasSearched, "资源检索不得把聚合结果标成未搜过")
    XCTAssertEqual(
      Self.mediaTitles(of: viewModel), unifiedTitlesBefore,
      "资源检索不得清空聚合结果")

    let mediaRequestCountAfterResource = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")
    XCTAssertEqual(
      mediaRequestCountAfterResource, mediaRequestCountBefore,
      "资源检索不得再发聚合请求")

    // 切回聚合标签：结果还在，且搜索词没变时不重搜。
    viewModel.searchType = .unified
    try await Task.sleep(nanoseconds: 300_000_000)

    let mediaRequestCountAfterSwitch = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")
    XCTAssertEqual(
      mediaRequestCountAfterSwitch, mediaRequestCountBefore,
      "聚合结果已经对得上搜索框时，切回聚合标签不该重搜")
    XCTAssertEqual(Self.mediaTitles(of: viewModel), unifiedTitlesBefore)

    // 反方向：已经开始显示的字幕结果，不能被随后发起的聚合检索清掉或作废。
    // 字幕会话是同步建立的，能稳定区分「聚合搜索顺手取消另外两种检索」这类实现。
    viewModel.searchType = .subtitle
    await viewModel.autoSearch()
    let subtitleSession = viewModel.subtitleSearch
    XCTAssertNotNil(subtitleSession, "字幕检索应先建立会话")

    viewModel.searchType = .unified
    viewModel.query = "another-query"
    await viewModel.autoSearch()

    XCTAssertTrue(
      viewModel.subtitleSearch === subtitleSession,
      "聚合检索不得取消或替换字幕检索会话")
    XCTAssertTrue(viewModel.subtitleHasSearched, "聚合检索不得把字幕结果标成未搜过")
  }

  /// 聚合标签打字防抖：连打只发最后一次，中间输入不产生请求。
  func testUnifiedTypingDebouncesToTheLastQuery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified

    viewModel.query = "a"
    viewModel.query = "ab"
    viewModel.query = "abc"

    try await Task.sleep(nanoseconds: 500_000_000)

    let earlyA = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "a")
    let earlyAB = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "ab")
    let finalABC = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "abc")

    XCTAssertEqual(earlyA.count, 0, "防抖窗口内的中间输入不发起检索")
    XCTAssertEqual(earlyAB.count, 0, "防抖窗口内的中间输入不发起检索")
    XCTAssertGreaterThan(finalABC.count, 0, "只有最后一次输入真的发起检索")
    XCTAssertEqual(viewModel.unifiedQuery, "abc")
    XCTAssertFalse(Self.mediaTitles(of: viewModel).isEmpty, "最后一次输入必须真的把结果发布出来")
  }

  /// 拼音组词时搜索框的值混着拼音：组词期间不发请求，选完字才按上屏的词检索。
  func testUnifiedDoesNotSearchWhileComposing() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified

    // 真机上先收到值变化、再收到「组词中」，第一下的防抖要被撤掉。
    viewModel.query = "l"
    viewModel.updateQueryComposition(isComposing: true)
    viewModel.query = "lo"
    viewModel.query = "lon"
    try await Task.sleep(nanoseconds: 400_000_000)
    XCTAssertFalse(viewModel.isUnifiedPending, "组词期间不会发请求，不该显示进度")

    // 选字时值先变成上屏的词，随后才报告组词结束。
    viewModel.query = "dragon"
    viewModel.updateQueryComposition(isComposing: false)
    try await Task.sleep(nanoseconds: 500_000_000)

    for pinyin in ["l", "lo", "lon"] {
      let requests = await SearchViewModelURLProtocol.stub.sitesValues(
        path: "/api/v1/media/search", query: pinyin)
      XCTAssertEqual(requests.count, 0, "组词中的拼音「\(pinyin)」不得发起检索")
    }
    let committed = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "dragon")
    XCTAssertGreaterThan(committed.count, 0, "组词结束后要按上屏的词检索")
    XCTAssertEqual(viewModel.unifiedQuery, "dragon")
  }

  /// 选字上屏后按较短的防抖检索；之后逐字母打字仍按普通防抖。
  func testCommittedWordUsesShorterDebounce() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 5_000_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified

    viewModel.query = "l"
    viewModel.updateQueryComposition(isComposing: true, text: "l")
    viewModel.query = "lon"
    // 值先变成上屏的词，随后才报告组词结束。
    viewModel.query = "dragon"
    viewModel.updateQueryComposition(isComposing: false, text: "dragon")
    try await Task.sleep(nanoseconds: 500_000_000)

    let committed = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "dragon")
    XCTAssertGreaterThan(committed.count, 0, "上屏的词不用等普通防抖")

    // 接着打英文字母：不是上屏的词，照旧按普通防抖等。
    viewModel.query = "dragonx"
    try await Task.sleep(nanoseconds: 500_000_000)
    let typed = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "dragonx")
    XCTAssertEqual(typed.count, 0, "逐字母输入仍按普通防抖")
  }

  /// 组词结束的通知先到、绑定值还是拼音：不能拿拼音去搜，等值变成上屏的词再排。
  func testCommitNotificationBeforeBindingWaitsForCommittedText() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified

    viewModel.updateQueryComposition(isComposing: true, text: "")
    viewModel.query = "lon"
    viewModel.updateQueryComposition(isComposing: false, text: "dragon")
    try await Task.sleep(nanoseconds: 300_000_000)

    let pinyin = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "lon")
    XCTAssertEqual(pinyin.count, 0, "绑定值还是拼音时不得检索")

    viewModel.query = "dragon"
    try await Task.sleep(nanoseconds: 500_000_000)
    let committed = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "dragon")
    XCTAssertGreaterThan(committed.count, 0, "值变成上屏的词后要检索")
  }

  /// 点最近搜索是代码改搜索框，收不到输入框通知：组词状态要一起清掉，否则聚合搜索全被挡住。
  func testApplyingRecentSearchEndsComposition() async {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .subtitle
    viewModel.updateQueryComposition(isComposing: true, text: "lon")

    await viewModel.applyRecentSearch("dragon")
    viewModel.cancelSubtitleSearch()

    XCTAssertFalse(viewModel.isComposingQuery, "整串换掉后不可能还在组词")
  }

  /// 没命中的提示只跟着那个词：改了词就撤下，改回来不用重搜也能再显示。
  func testEmptyResultHintFollowsTheSearchedQuery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    // 防抖拉长，确保下面改词期间不会真的发起检索。
    viewModel.unifiedSearchDebounceNanoseconds = 5_000_000_000
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()

    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "empty-b")
    viewModel.query = "empty-b"
    await viewModel.autoSearch()
    XCTAssertNotNil(viewModel.unifiedEmptyResultHint)

    viewModel.query = "empty-bx"
    XCTAssertNil(viewModel.unifiedEmptyResultHint, "搜索框已经不是那个词，提示要撤下")

    viewModel.query = "empty-b"
    XCTAssertNotNil(viewModel.unifiedEmptyResultHint, "改回那个词，提示要回来")
  }

  /// 页面每次出现都会调恢复；没暂停过时不能动组词状态或补排检索。
  func testResumeWithoutPauseIsNoOp() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.updateQueryComposition(isComposing: true, text: "lon")

    viewModel.resumeAutoSearch()

    XCTAssertTrue(viewModel.isComposingQuery, "没暂停过就恢复，不能把组词中清掉")
  }

  /// 聚合搜索在焦点移进结果时记进最近搜索；结果还没对上搜索框时不记。
  func testFocusingUnifiedResultsRecordsRecentSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    defer { scope.store.searchHistory.clear(accountKey: scope.searchAccount?.key) }

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified

    viewModel.query = "recent-unified"
    viewModel.noteUnifiedResultFocused()
    XCTAssertEqual(
      scope.recentSearches, [], "结果还没出来时不记")

    await viewModel.autoSearch()
    XCTAssertTrue(viewModel.unifiedResultsMatchQuery)
    viewModel.noteUnifiedResultFocused()
    viewModel.noteUnifiedResultFocused()
    XCTAssertEqual(
      scope.recentSearches, ["recent-unified"],
      "焦点移进结果后记下这个词，来回移动不重复记")
  }

  /// 搜 A 有结果、再搜没命中的 B：页面留着 A 的卡片，聚焦它们不能把 B 记进最近搜索。
  func testFocusingStaleResultsDoesNotRecordTheEmptyQuery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    defer { scope.store.searchHistory.clear(accountKey: scope.searchAccount?.key) }

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: viewModel), ["Old Result"])

    // B 没命中：结果保留上一轮的卡片，只给一行说明。
    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "empty-b")
    viewModel.query = "empty-b"
    await viewModel.autoSearch()
    XCTAssertNotNil(viewModel.unifiedEmptyResultHint, "没命中要给提示")
    XCTAssertEqual(Self.mediaTitles(of: viewModel), ["Old Result"], "旧卡片保留")

    // 此时聚焦到的是 A 的卡片。
    viewModel.noteUnifiedResultFocused()
    XCTAssertFalse(
      scope.recentSearches.contains("empty-b"),
      "没命中的词不能因为聚焦旧卡片被记进最近搜索")
  }

  /// 首屏那几页都只有电影、电视剧到第 4 页才出现：不能把电视剧判成终页，整行漏掉。
  func testUnifiedFindsCategoryThatAppearsOnLaterPage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await SearchViewModelURLProtocol.stub.setMediaResults(
      [
        "1": """
          [{"tmdb_id": 2001, "title": "首屏电影", "type": "电影", "year": "2026"}]
          """,
        "2": """
          [{"tmdb_id": 2003, "title": "第 2 页电影", "type": "电影", "year": "2026"}]
          """,
        "3": """
          [{"tmdb_id": 2004, "title": "第 3 页电影", "type": "电影", "year": "2026"}]
          """,
        "4": """
          [{"tmdb_id": 2002, "title": "第 4 页电视剧", "type": "电视剧", "year": "2026"}]
          """,
      ], forQuery: "mixed")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "mixed"
    await viewModel.autoSearch()

    XCTAssertFalse(
      viewModel.moviePaginator?.items.isEmpty ?? true,
      "电影行要有内容（先跑哪一类不确定，电影可能来自首屏页，也可能连带取回来）")
    XCTAssertEqual(
      viewModel.tvPaginator?.items.map(\.title), ["第 4 页电视剧"],
      "首屏这一页没有这一类时必须往后看，不能把空批当成数据源耗尽")
  }

  /// 核心四类全空时，晚到的“订阅分享”是唯一命中：不能提前报“没有找到”把它丢掉。
  func testUnifiedWaitsForShareWhenCoreCategoriesAreEmpty() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)
    await SearchViewModelURLProtocol.stub.setShareResults(shareRowsJSON(), forQuery: "share-only")
    // 核心四类必须真的全空，否则会走“核心先收口”的正常路径。
    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "share-only")

    let shareGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(shareGate, forPath: "/api/v1/subscribe/shares")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "share-only"
    // 常规窗口设得很短：核心全空时用的是另一个上限（默认 8 秒），分享在它之内到达。
    viewModel.subscriptionShareTimeoutNanoseconds = 100_000_000

    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }

    try await withTimeout("subscription-share request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(path: "/api/v1/subscribe/shares")
    }
    // 常规窗口（100ms）早已过去，这里才放行分享。
    try await Task.sleep(nanoseconds: 300_000_000)
    await shareGate.open()

    try await withTimeout("search to finish after the share arrives", seconds: 6) {
      await searchTask.value
    }

    XCTAssertNil(viewModel.unifiedEmptyResultHint, "分享还没落定就不能报没有找到")
    XCTAssertEqual(
      viewModel.subscriptionSharePaginator?.items.map(\.title), ["Shared Old Pick"],
      "唯一的分享命中必须能显示出来")
  }

  /// 核心全空、分享一直不回来：到上限就停掉它并说明超时，不能一直转圈等网络层超时。
  func testUnifiedStopsWaitingForShareAfterEmptyResultTimeout() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryAndSubscribePermissionSession(service)
    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "share-slow")

    let shareGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(shareGate, forPath: "/api/v1/subscribe/shares")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "share-slow"
    viewModel.subscriptionShareTimeoutNanoseconds = 50_000_000
    viewModel.subscriptionShareEmptyResultTimeoutNanoseconds = 200_000_000

    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }

    try await withTimeout("search to give up on the share", seconds: 5) {
      await searchTask.value
    }

    let hint = try XCTUnwrap(viewModel.unifiedEmptyResultHint)
    XCTAssertTrue(hint.contains("时限"), "要说清是分享超时，而不是结论性的没有找到：\(hint)")
    try await withTimeout("share request to be cancelled", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForCancellation(path: "/api/v1/subscribe/shares")
    }
    let requestsAfterTimeout = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/subscribe/shares")
    XCTAssertEqual(requestsAfterTimeout, 1, "停掉以后不能再发新的分享请求")

    await shareGate.open()
  }

  /// 组词中按提交：不能把没上屏的拼音发出去。
  func testUnifiedBlocksSubmitWhileComposing() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified
    viewModel.query = "long"
    viewModel.updateQueryComposition(isComposing: true)

    await viewModel.submitCurrentSearch()
    try await Task.sleep(nanoseconds: 300_000_000)

    let requests = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "long")
    XCTAssertEqual(requests.count, 0, "组词中提交不能发请求")
    XCTAssertFalse(viewModel.isUnifiedSearching)
  }

  /// 组词中从别的标签切回聚合：不能立刻按带拼音的内容检索。
  func testUnifiedBlocksScopeSwitchWhileComposing() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .resource
    viewModel.query = "long"
    viewModel.updateQueryComposition(isComposing: true)

    viewModel.searchType = .unified
    try await Task.sleep(nanoseconds: 300_000_000)

    let requests = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "long")
    XCTAssertEqual(requests.count, 0, "组词中切回聚合不能发请求")
  }

  /// 组词中切走再回来：离开期间收到的上屏词不能在后台检索，回到页面才补排。
  func testPausingAutoSearchOnTabSwitchStopsBackgroundSearchAndResumes() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified
    viewModel.updateQueryComposition(isComposing: true)

    // 切走 Tab 时页面做的收尾。
    viewModel.pauseAutoSearch()
    XCTAssertFalse(viewModel.isComposingQuery, "切走后不能还停在组词中")

    // 离开页面之后系统才把上屏词写进绑定：不能在后台自己发起检索。
    viewModel.query = "dragon"
    try await Task.sleep(nanoseconds: 300_000_000)
    let backgroundRequests = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "dragon")
    XCTAssertEqual(backgroundRequests.count, 0, "离开搜索页后不能发检索请求")

    // 回来时补排一次。
    viewModel.resumeAutoSearch()
    try await Task.sleep(nanoseconds: 500_000_000)

    let requests = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "dragon")
    XCTAssertGreaterThan(requests.count, 0, "回到搜索页要按已经上屏的词继续检索")
  }

  /// 旧结果还在屏幕上、新一轮检索在跑：标题上要有加载指示。
  func testUnifiedRefreshingWhileStaleResultsAreShown() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()
    XCTAssertFalse(viewModel.isUnifiedRefreshing, "没有在跑的检索时不给加载指示")

    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "new")
    viewModel.query = "new"
    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }

    try await withTimeout("new search to start", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "new")
    }
    XCTAssertTrue(
      viewModel.isUnifiedRefreshing,
      "上一轮的卡片还在屏幕上时，标题要显示正在检索")
    XCTAssertEqual(
      Self.mediaTitles(of: viewModel), ["Old Result"],
      "旧结果本身不能因为新一轮在跑就被清掉")

    await gate.open()
    await searchTask.value
    XCTAssertFalse(viewModel.isUnifiedRefreshing)
  }

  private func makePagingService() -> SearchPagingService {
    let service = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: SearchPagingService.self).current
    } as! SearchPagingService
    service.baseURLForTesting = "https://search-tests.local"
    configureDiscoveryPermissionSession(service)
    return service
  }

  func testRefillRecoversEmptyRowAfterLookaheadFailureWithoutRequest() async throws {
    let service = makePagingService()
    service.failFirstLookahead = true
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "partial"
    await model.submitCurrentSearch()
    let movie = try XCTUnwrap(model.moviePaginator)
    let tv = try XCTUnwrap(model.tvPaginator)
    XCTAssertEqual(movie.items.count, 1)
    XCTAssertTrue(tv.hasError)
    XCTAssertTrue(tv.hasMore)
    await movie.loadMore(movie.items.first?.id)
    let requests = service.pages
    model.refillExhaustedMediaRows()
    XCTAssertEqual(service.pages, requests)
    XCTAssertEqual(tv.items.map(\.title), ["第二页电视剧"])
    XCTAssertFalse(tv.hasError)
    XCTAssertNil(model.unifiedPartialFailureMessage)
  }

  func testCancelledRetryKeepsFailureAndCanRetryAgain() async throws {
    let service = makePagingService()
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "retry"
    service.failMedia = true
    await model.submitCurrentSearch()
    let failure = try XCTUnwrap(model.unifiedErrorMessage)
    service.failMedia = false
    service.cancelMedia = true
    await model.retryUnifiedSearch()
    XCTAssertEqual(model.unifiedErrorMessage, failure)
    XCTAssertFalse(model.unifiedHasSearched)
    XCTAssertNil(model.unifiedEmptyResultHint)
    service.cancelMedia = false
    await model.retryUnifiedSearch()
    XCTAssertNil(model.unifiedErrorMessage)
    XCTAssertEqual(model.moviePaginator?.items.first?.title, "首屏电影")
  }

  func testAPIInterruptionKeepsOldCardsAndOffersRetryForCurrentQueryOnly() async throws {
    let service = makePagingService()
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "原词"
    await model.submitCurrentSearch()
    let old = try XCTUnwrap(model.moviePaginator)
    service.cancelMedia = true
    model.query = "新词"
    await model.submitCurrentSearch()
    XCTAssertTrue(old === model.moviePaginator)
    XCTAssertTrue(old.isRetired)
    XCTAssertTrue(model.unifiedRetryMessage?.contains("新词") == true)
    XCTAssertFalse(model.isUnifiedPending)
    XCTAssertNil(model.unifiedErrorMessage)
    service.cancelMedia = false
    await model.retryUnifiedSearch()
    XCTAssertFalse(old === model.moviePaginator)
    XCTAssertEqual(model.unifiedQuery, "新词")
    XCTAssertNil(model.unifiedRetryMessage)
    service.cancelMedia = true
    model.query = "中断"
    await model.submitCurrentSearch()
    let pages = service.pages
    model.query = "另一个词"
    XCTAssertNil(model.unifiedRetryMessage)
    await model.retryUnifiedSearch()
    XCTAssertEqual(service.pages, pages)
    model.pauseAutoSearch()
  }

  func testAPICancellationDoesNotCompleteTheQueryAndAllowsAutoSearchAgain() async throws {
    let service = makePagingService()
    service.cancelMedia = true
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.unifiedSearchDebounceNanoseconds = 1_000_000
    model.query = "cancel"
    await model.submitCurrentSearch()
    XCTAssertFalse(service.pages.isEmpty)
    XCTAssertFalse(model.isUnifiedSearching)
    XCTAssertFalse(model.unifiedHasSearched)
    XCTAssertNil(model.unifiedErrorMessage)
    XCTAssertNil(model.unifiedEmptyResultHint)
    XCTAssertEqual(model.unifiedQuery, "")
    XCTAssertFalse(model.isUnifiedPending)
    XCTAssertNotNil(model.unifiedRetryMessage)
    service.cancelMedia = false
    model.pauseAutoSearch()
    model.resumeAutoSearch()
    let deadline = Date().addingTimeInterval(2)
    while !model.unifiedHasSearched, Date() < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(model.moviePaginator?.items.first?.title, "首屏电影")
    XCTAssertTrue(model.unifiedResultsMatchQuery)
  }

  func testLeavingStopsInstalledNextPageAndPreservesCursorForReturn() async throws {
    let service = makePagingService()
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "继续翻页"
    await model.submitCurrentSearch()
    let movie = try XCTUnwrap(model.moviePaginator)
    XCTAssertEqual(service.pages, [1, 2])
    let gate = SearchAsyncGate()
    service.nextGate = gate
    let loading = Task { await model.loadMore(movie, focusedID: movie.items.first?.id) }
    let deadline = Date().addingTimeInterval(2)
    while !service.pages.contains(3), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(service.pages, [1, 2, 3])
    model.pauseAutoSearch()
    while !service.nextCancelled, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(service.nextCancelled)
    await gate.open()
    await loading.value
    XCTAssertFalse(movie.isLoading)
    XCTAssertFalse(movie.isRetired)
    XCTAssertTrue(movie.hasMore)
    XCTAssertEqual(movie.items.map(\.title), ["首屏电影"])
    await model.loadMore(movie, focusedID: movie.items.first?.id)
    XCTAssertEqual(service.pages, [1, 2, 3])
    model.resumeAutoSearch()
    await model.loadMore(movie, focusedID: movie.items.first?.id)
    XCTAssertTrue(movie === model.moviePaginator)
    XCTAssertEqual(movie.items.count, 9)
    XCTAssertEqual(service.pages, [1, 2, 3, 3])
  }

  func testLeavingBeforeBatchAcceptanceReplaysBothRowsWithoutSkippingOrRepeating() async throws {
    for type in ["电影", "电视剧"] {
      let service = makePagingService()
      let model = SearchViewModel(apiService: service)
      model.mediaSearchSource = .bangumi
      model.query = "交接时离页"
      await model.submitCurrentSearch()
      let row = try XCTUnwrap(type == "电影" ? model.moviePaginator : model.tvPaginator)
      let other = try XCTUnwrap(type == "电影" ? model.tvPaginator : model.moviePaginator)
      let otherType = type == "电影" ? "电视剧" : "电影"
      let first = row.items.map(\.id)
      XCTAssertEqual(first.count, 1)
      service.extraPages[3] = (0..<8).map {
        MediaInfo(tmdb_id: 200 + $0, title: "本行\($0)", type: type)
      } + [MediaInfo(tmdb_id: 300, title: "另一行", type: otherType)]
      service.extraPages[4] = [MediaInfo(tmdb_id: 301, title: "接续", type: type)]
      row.beforeBatchAcceptanceForTesting = { [weak model] in model?.pauseAutoSearch() }
      await model.loadMore(row, focusedID: row.items.last?.id)
      row.beforeBatchAcceptanceForTesting = nil
      XCTAssertEqual(service.pages, [1, 2, 3])
      XCTAssertEqual(row.items.map(\.id), first)
      XCTAssertFalse(row.isRetired)

      model.resumeAutoSearch()
      await model.loadMore(row, focusedID: row.items.last?.id)
      XCTAssertEqual(service.pages, [1, 2, 3], "先接收已取回的页，不能跳页或重发")
      XCTAssertEqual(row.items.dropFirst().compactMap(\.title), (0..<8).map { "本行\($0)" })
      await model.loadMore(other, focusedID: other.items.last?.id)
      XCTAssertEqual(other.items.dropFirst().compactMap(\.title), ["另一行"])
      await model.loadMore(row, focusedID: row.items.last?.id)
      XCTAssertEqual(row.items.last?.title, "接续")
      XCTAssertEqual(row.items.count, 10)
      XCTAssertEqual(Set(row.items.map(\.id)).count, 10)
      XCTAssertEqual(service.pages, [1, 2, 3, 4, 5])
    }
  }

  func testResumeRefillsOtherRowAndConsumesDuplicateBatchOnlyOnce() async throws {
    let service = makePagingService()
    service.failFirstLookahead = true
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "重复页"
    await model.submitCurrentSearch()
    let movie = try XCTUnwrap(model.moviePaginator)
    let tv = try XCTUnwrap(model.tvPaginator)
    XCTAssertTrue(tv.hasError)
    let duplicate = try XCTUnwrap(movie.items.first)
    service.extraPages[3] = Array(repeating: duplicate, count: 8)
    service.extraPages[4] = [MediaInfo(tmdb_id: 401, title: "后续电影", type: "电影")]
    movie.beforeBatchAcceptanceForTesting = { [weak model] in model?.pauseAutoSearch() }
    await model.loadMore(movie, focusedID: movie.items.last?.id)
    movie.beforeBatchAcceptanceForTesting = nil
    XCTAssertEqual(service.pages, [1, 2, 2, 3])
    XCTAssertTrue(tv.items.isEmpty)

    model.resumeAutoSearch()
    XCTAssertEqual(tv.items.map(\.title), ["第二页电视剧"])
    XCTAssertFalse(tv.hasError)
    XCTAssertEqual(service.pages, [1, 2, 2, 3])
    await model.loadMore(movie, focusedID: movie.items.last?.id)
    XCTAssertEqual(movie.items.map(\.title), ["首屏电影", "后续电影"])
    XCTAssertEqual(tv.items.count, 1)
    XCTAssertEqual(service.pages, [1, 2, 2, 3, 4, 5])
  }

  func testClearingQueryRetiresAllRowsBeforeQueuedFocusAndRetry() async throws {
    let service = makePagingService()
    configureDiscoveryAndSubscribePermissionSession(service)
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "待清空"
    await model.submitCurrentSearch()
    let movie = try XCTUnwrap(model.moviePaginator)
    let tv = try XCTUnwrap(model.tvPaginator)
    let person = try XCTUnwrap(model.personPaginator)
    let collection = try XCTUnwrap(model.collectionPaginator)
    let share = try XCTUnwrap(model.subscriptionSharePaginator)
    service.failMedia = true
    await model.loadMore(movie, focusedID: movie.items.last?.id)
    XCTAssertTrue(movie.hasError)
    service.failMedia = false
    let pages = service.pages
    let sharePages = service.sharePages
    let callbacks = Task { @MainActor in
      await model.retryRow(movie)
      await model.loadMore(tv, focusedID: tv.items.last?.id)
      await model.loadMore(share, focusedID: share.items.last?.id)
    }
    model.query = ""
    await callbacks.value
    XCTAssertNil(model.moviePaginator)
    XCTAssertFalse(model.unifiedHasAnyResults)
    XCTAssertTrue(movie.isRetired && tv.isRetired && collection.isRetired)
    XCTAssertTrue(person.isRetired && share.isRetired)
    XCTAssertEqual(service.pages, pages)
    XCTAssertEqual(service.sharePages, sharePages)
  }

  func testLeavingAfterCoreRevealStopsShareAndOnlyRestartsShareOnReturn() async throws {
    let service = makePagingService()
    configureDiscoveryAndSubscribePermissionSession(service)
    let gate = SearchAsyncGate()
    service.shareGate = gate
    let model = SearchViewModel(apiService: service)
    model.subscriptionShareTimeoutNanoseconds = 50_000_000
    model.mediaSearchSource = .bangumi
    model.query = "慢分享"
    await model.submitCurrentSearch()
    let movie = try XCTUnwrap(model.moviePaginator)
    let share = try XCTUnwrap(model.subscriptionSharePaginator)
    XCTAssertTrue(share.isLoading)
    model.pauseAutoSearch()
    let deadline = Date().addingTimeInterval(2)
    while !service.shareCancelled, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(service.shareCancelled)
    XCTAssertFalse(share.isLoading)
    XCTAssertTrue(share.items.isEmpty)
    await gate.open()
    model.resumeAutoSearch()
    while share.items.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(share.items.first?.title, "Shared Old Pick")
    XCTAssertEqual(service.sharePages, [1, 1])
    XCTAssertEqual(service.pages, [1, 2])
    XCTAssertTrue(movie === model.moviePaginator)
    XCTAssertEqual(movie.items.count, 1)
  }

  func testRetryingCorePreservesShareTimeoutOrCancellationUntilShareRetry() async throws {
    for timeout in [true, false] {
      let service = makePagingService()
      configureDiscoveryAndSubscribePermissionSession(service)
      let gate = SearchAsyncGate()
      if timeout { service.shareGate = gate } else { service.cancelShare = true }
      service.failMedia = true
      let model = SearchViewModel(apiService: service)
      model.subscriptionShareEmptyResultTimeoutNanoseconds = 100_000_000
      model.mediaSearchSource = .bangumi
      model.query = "失败后重试"
      await model.submitCurrentSearch()
      XCTAssertNotNil(model.unifiedErrorMessage)
      XCTAssertFalse(model.canRetryShare)
      XCTAssertEqual(service.sharePages, [1])
      service.failMedia = false
      service.emptyMedia = true
      let initialCount = service.pages.count
      await model.retryUnifiedSearch()
      XCTAssertGreaterThan(service.pages.count, initialCount)
      XCTAssertNil(model.unifiedErrorMessage)
      XCTAssertFalse(model.isUnifiedPending)
      let hint = try XCTUnwrap(model.unifiedEmptyResultHint)
      XCTAssertTrue(hint.contains(timeout ? "时限" : "中断"))
      XCTAssertTrue(model.canRetryShare)
      XCTAssertEqual(service.sharePages, [1])
      let coreRequests = service.pages
      service.cancelShare = false
      await gate.open()
      await model.retryUnifiedSearch()
      XCTAssertEqual(service.pages, coreRequests)
      XCTAssertEqual(service.sharePages, [1, 1])
      XCTAssertEqual(model.subscriptionSharePaginator?.items.first?.title, "Shared Old Pick")
      XCTAssertNil(model.unifiedEmptyResultHint)
      XCTAssertFalse(model.canRetryShare)
    }
  }

  func testFailedShareRemainsRetryableWhenCoreRetryIsEmpty() async throws {
    let service = makePagingService()
    configureDiscoveryAndSubscribePermissionSession(service)
    service.failMedia = true
    service.failShare = true
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.query = "仅分享命中"
    await model.submitCurrentSearch()
    XCTAssertNotNil(model.unifiedErrorMessage)
    service.failMedia = false
    service.emptyMedia = true
    service.failShare = false
    await model.retryUnifiedSearch()
    let core = service.pages
    XCTAssertNil(model.unifiedErrorMessage)
    XCTAssertTrue(model.canRetryShare)
    XCTAssertTrue(model.unifiedEmptyResultHint?.contains("订阅分享加载失败") == true)
    XCTAssertFalse(model.isUnifiedPending)
    XCTAssertEqual(service.sharePages, [1])
    await model.retryUnifiedSearch()
    XCTAssertEqual(service.pages, core)
    XCTAssertEqual(service.sharePages, [1, 1])
    XCTAssertEqual(model.subscriptionSharePaginator?.items.first?.title, "Shared Old Pick")
    XCTAssertNil(model.unifiedEmptyResultHint)
    XCTAssertFalse(model.canRetryShare)
  }

  func testInterruptedShareCanRetryInPlaceAfterCoreRetryShowsCards() async throws {
    for timeout in [true, false] {
      let service = makePagingService()
      configureDiscoveryAndSubscribePermissionSession(service)
      let gate = SearchAsyncGate()
      if timeout { service.shareGate = gate } else { service.cancelShare = true }
      service.failMedia = true
      let model = SearchViewModel(apiService: service)
      model.mediaSearchSource = .bangumi
      model.query = "中断的分享"
      model.subscriptionShareEmptyResultTimeoutNanoseconds = 100_000_000
      await model.submitCurrentSearch()
      service.failMedia = false
      await model.retryUnifiedSearch()
      let core = service.pages
      let movie = try XCTUnwrap(model.moviePaginator)
      XCTAssertEqual(movie.items.count, 1)
      XCTAssertEqual(service.sharePages, [1])
      XCTAssertNotNil(model.installedShareRetryMessage)
      XCTAssertTrue(model.canRetryShare)
      XCTAssertNil(model.unifiedEmptyResultHint)
      service.cancelShare = false
      await gate.open()
      await model.retryUnifiedSearch()
      XCTAssertTrue(movie === model.moviePaginator)
      XCTAssertFalse(movie.isRetired)
      XCTAssertEqual(service.pages, core)
      XCTAssertEqual(service.sharePages, [1, 1])
      XCTAssertEqual(model.subscriptionSharePaginator?.items.first?.title, "Shared Old Pick")
      XCTAssertFalse(model.canRetryShare)
    }
  }

  func testPauseStopsAlreadyStartedAutoSearchAndResumesSameTarget() async throws {
    let service = makePagingService()
    let gate = SearchAsyncGate()
    service.gate = gate
    let model = SearchViewModel(apiService: service)
    model.mediaSearchSource = .bangumi
    model.unifiedSearchDebounceNanoseconds = 1_000_000
    model.query = "pause"
    let deadline = Date().addingTimeInterval(2)
    while service.pages.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(model.isUnifiedSearching)
    model.pauseAutoSearch()
    await gate.open()
    while !service.firstPageReturned, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(service.firstPageReturned)
    XCTAssertEqual(service.pages, [1])
    XCTAssertFalse(model.isUnifiedSearching)
    XCTAssertFalse(model.unifiedHasSearched)
    XCTAssertFalse(model.isUnifiedPending)
    XCTAssertNil(model.unifiedRetryMessage)
    model.resumeAutoSearch()
    XCTAssertTrue(model.isUnifiedPending, "恢复防抖时即显示进度")
    while !model.unifiedHasSearched, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(service.pages, [1, 1, 2])
    XCTAssertEqual(model.tvPaginator?.items.first?.title, "第二页电视剧")
  }

  /// 分类出现在首屏有界扫描之外：翻过另一行之后要能把这一行补回来。
  func testRefillRebuildsCategoryFoundBeyondInitialLookahead() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await SearchViewModelURLProtocol.stub.setMediaResults(
      [
        "1": #"[{"tmdb_id": 3001, "title": "第 1 页电影", "type": "电影", "year": "2026"}]"#,
        "2": #"[{"tmdb_id": 3002, "title": "第 2 页电影", "type": "电影", "year": "2026"}]"#,
        "3": #"[{"tmdb_id": 3003, "title": "第 3 页电影", "type": "电影", "year": "2026"}]"#,
        "4": #"[{"tmdb_id": 3004, "title": "第 4 页电影", "type": "电影", "year": "2026"}]"#,
        "5": #"[{"tmdb_id": 3005, "title": "第 5 页电视剧", "type": "电视剧", "year": "2026"}]"#,
      ], forQuery: "deep")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "deep"
    await viewModel.autoSearch()

    XCTAssertTrue(
      viewModel.tvPaginator?.items.isEmpty ?? true,
      "首屏只往后看 3 页，第 5 页的电视剧还没到")

    let mediaRequests = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search", type: "media")
    XCTAssertEqual(mediaRequests, 4, "首屏只取首页和三页前瞻")
    // 用户翻电影行：这一页同时把电视剧带进共享缓冲，补回它那一行。
    await viewModel.moviePaginator?.loadMore(nil)
    viewModel.refillExhaustedMediaRows()

    XCTAssertEqual(
      viewModel.tvPaginator?.items.map(\.title), ["第 5 页电视剧"],
      "翻过页之后要能把首屏没等到的分类补出来")
  }

  /// 新搜索在跑、旧结果还在屏上：旧分页器不能再翻页或重试。
  func testRetiredPaginatorsStopLoadingOnceNewSearchStarts() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()
    let oldPaginator = try XCTUnwrap(viewModel.moviePaginator)
    let before = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "old").count

    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "new")
    viewModel.query = "new"
    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }
    try await withTimeout("new search to start", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "new")
    }

    XCTAssertTrue(oldPaginator.isRetired, "新一轮开始后旧分页器要退役")
    // 所有加载入口都要被挡住，不只是 refresh / loadMore。
    await oldPaginator.loadMore(nil)
    await oldPaginator.startRetryAfterError().value
    await oldPaginator.refresh()
    await oldPaginator.retryAfterError()
    await oldPaginator.loadMoreOrRetryAfterError(nil)
    await oldPaginator.startLoadMoreOrRetryAfterError(nil).value

    let after = await SearchViewModelURLProtocol.stub.sitesValues(
      path: "/api/v1/media/search", query: "old").count
    XCTAssertEqual(after, before, "退役的分页器不能再为旧词发请求")

    await gate.open()
    await searchTask.value
  }

  /// 分类已经有结果、后续页又被判成终页时，另一行翻到的内容也要能补进来，且不额外发请求。
  func testRefillRecoversCategoryThatAlreadyHasResults() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await SearchViewModelURLProtocol.stub.setMediaResults(
      [
        "1": #"[{"tmdb_id": 4001, "title": "首屏电影", "type": "电影", "year": "2026"},{"tmdb_id": 4101, "title": "首屏电视剧", "type": "电视剧", "year": "2026"}]"#,
        "2": #"[{"tmdb_id": 4002, "title": "第 2 页电影", "type": "电影", "year": "2026"}]"#,
        "3": #"[{"tmdb_id": 4003, "title": "第 3 页电影", "type": "电影", "year": "2026"}]"#,
        "4": #"[{"tmdb_id": 4004, "title": "第 4 页电影", "type": "电影", "year": "2026"}]"#,
        "5": #"[{"tmdb_id": 4005, "title": "第 5 页电影", "type": "电影", "year": "2026"}]"#,
        "6": #"[{"tmdb_id": 4006, "title": "第 6 页电影", "type": "电影", "year": "2026"}]"#,
        "7": #"[{"tmdb_id": 4107, "title": "第 7 页电视剧", "type": "电视剧", "year": "2026"}]"#,
      ], forQuery: "deep-mixed")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "deep-mixed"
    await viewModel.autoSearch()

    let tvPaginator = try XCTUnwrap(viewModel.tvPaginator)
    XCTAssertEqual(tvPaginator.items.map(\.title), ["首屏电视剧"])

    // 电视剧行先触底：后面几页都没有它 → 被判成“没有更多”。
    await tvPaginator.loadMore(nil)
    XCTAssertFalse(tvPaginator.hasMore, "扫完几页没有新内容后会被判成没有更多")

    // 电影行继续往后翻，把第 7 页的电视剧带进共享缓冲。
    await viewModel.moviePaginator?.loadMore(nil)

    let requestsBeforeRefill = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")
    viewModel.refillExhaustedMediaRows()
    let requestsAfterRefill = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/media/search")

    XCTAssertEqual(
      tvPaginator.items.map(\.title), ["首屏电视剧", "第 7 页电视剧"],
      "已有结果的分页器被判终页后，也要能用共享缓冲里的内容补回来")
    XCTAssertEqual(
      requestsAfterRefill, requestsBeforeRefill,
      "补行只用缓冲里已有的内容，不该再发请求")
  }

  /// 默认来源变了：同一个词要按新来源重搜，不能继续用旧结果。
  func testChangingDefaultSourceResearchesSameQuery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let profileKey = try XCTUnwrap(service.profileKey)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified
    viewModel.query = "source-test"
    await viewModel.autoSearch()

    let before = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search", type: "media")

    let target: MediaSearchSource = viewModel.mediaSearchSource == .douban ? .themoviedb : .douban
    NotificationCenter.default.post(
      name: .searchDefaultsDidChange,
      object: SearchDefaultsChange(
        profileKey: profileKey, defaultMediaSearchSource: target))
    try await Task.sleep(nanoseconds: 500_000_000)

    let after = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search", type: "media")
    XCTAssertGreaterThan(after.count, before.count, "来源变了要按新来源重搜同一个词")
    XCTAssertEqual(after.last ?? nil, target.rawValue, "新请求要带上新来源")
  }

  /// 来源在途时被改：不能因为“词没变”就把新来源的搜索挡掉。
  func testChangingSourceWhileSearchInFlightStartsNewSourceSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let profileKey = try XCTUnwrap(service.profileKey)

    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "inflight-source")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 50_000_000
    viewModel.searchType = .unified
    viewModel.query = "inflight-source"
    let firstSearch = Task { @MainActor in await viewModel.autoSearch() }
    defer { firstSearch.cancel() }
    try await withTimeout("first search to start", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "inflight-source")
    }

    let target: MediaSearchSource = viewModel.mediaSearchSource == .douban ? .themoviedb : .douban
    NotificationCenter.default.post(
      name: .searchDefaultsDidChange,
      object: SearchDefaultsChange(
        profileKey: profileKey, defaultMediaSearchSource: target))

    // 同一个词、新来源：必须真的再发一次，而不是被「这个词还在跑」挡住。
    var sources = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search", type: "media")
    let deadline = Date().addingTimeInterval(3)
    while !sources.contains(where: { $0 == target.rawValue }), Date() < deadline {
      try await Task.sleep(nanoseconds: 30_000_000)
      sources = await SearchViewModelURLProtocol.stub.sourceValues(
        path: "/api/v1/media/search", type: "media")
    }
    XCTAssertEqual(viewModel.mediaSearchSource, target, "设置变更要同步到聚合搜索")
    XCTAssertTrue(
      sources.contains { $0 == target.rawValue },
      "新请求要带上新来源；实际来源=\(sources)，期望=\(target.rawValue)")

    await gate.open()
    await firstSearch.value
  }

  /// 在途时改了来源、新的搜索还没开始：这一轮的结果不能按新来源发布出去。
  func testInFlightResultIsNotPublishedAfterSourceChange() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let profileKey = try XCTUnwrap(service.profileKey)

    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "gate-source")

    let viewModel = SearchViewModel(apiService: service)
    // 防抖拉长：改来源之后新的搜索不会马上开始，能单独观察发布门禁。
    viewModel.unifiedSearchDebounceNanoseconds = 5_000_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 5_000_000_000
    viewModel.searchType = .unified
    viewModel.query = "gate-source"
    let searchTask = Task { @MainActor in await viewModel.autoSearch() }
    defer { searchTask.cancel() }
    try await withTimeout("search to start", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "gate-source")
    }

    let target: MediaSearchSource = viewModel.mediaSearchSource == .douban ? .themoviedb : .douban
    NotificationCenter.default.post(
      name: .searchDefaultsDidChange,
      object: SearchDefaultsChange(
        profileKey: profileKey, defaultMediaSearchSource: target))
    try await Task.sleep(nanoseconds: 100_000_000)

    await gate.open()
    await searchTask.value

    XCTAssertEqual(viewModel.unifiedQuery, "", "旧来源的结果不能发布")
    XCTAssertTrue(viewModel.bestResults.isEmpty, "旧来源的结果不能进入最佳结果")
    XCTAssertNil(viewModel.unifiedEmptyResultHint)
    viewModel.pauseAutoSearch()
  }

  /// 连续改来源：只按最后一个来源发一次，不能每个中间来源都发一轮。
  func testRapidSourceChangesIssueOnlyOneSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let profileKey = try XCTUnwrap(service.profileKey)

    // 一页里同时给电影和电视剧：首屏不用往后补看，一轮检索只会发一次 type=media 请求，
    // 这样请求数才能直接当成“跑了几轮”来断言。
    await SearchViewModelURLProtocol.stub.setMediaResults(
      #"""
      [{"tmdb_id": 5001, "title": "电影", "type": "电影", "year": "2026"},
       {"tmdb_id": 5002, "title": "电视剧", "type": "电视剧", "year": "2026"}]
      """#, forQuery: "burst-source")

    let viewModel = SearchViewModel(apiService: service)
    // 固定初始来源：别依赖 UserDefaults 里可能已经存在的默认值，否则这个用例会失去区分力。
    viewModel.mediaSearchSource = .anilist
    viewModel.unifiedSearchDebounceNanoseconds = 500_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 500_000_000
    viewModel.searchType = .unified
    viewModel.query = "burst-source"
    await viewModel.autoSearch()

    let first: MediaSearchSource = .douban
    let second: MediaSearchSource = .themoviedb
    for target in [first, second, first] {
      NotificationCenter.default.post(
        name: .searchDefaultsDidChange,
        object: SearchDefaultsChange(
          profileKey: profileKey, defaultMediaSearchSource: target))
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    try await Task.sleep(nanoseconds: 1_200_000_000)

    let sources = await SearchViewModelURLProtocol.stub.sourceValues(
      path: "/api/v1/media/search", type: "media")
    XCTAssertEqual(
      sources.filter { $0 == first.rawValue }.count, 1,
      "连续改来源只该按最后一个来源发一次；实际来源=\(sources)")
    XCTAssertEqual(
      sources.filter { $0 == second.rawValue }.count, 0,
      "中间来源不该发请求；实际来源=\(sources)")
    viewModel.pauseAutoSearch()
  }

  /// 换来源之后，上一轮“没有找到”的提示不能还挂在屏幕上。
  func testEmptyResultHintHidesAfterSourceChange() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let profileKey = try XCTUnwrap(service.profileKey)
    await SearchViewModelURLProtocol.stub.setMediaResults("[]", forQuery: "hint-source")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 5_000_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 5_000_000_000
    viewModel.searchType = .unified
    viewModel.query = "hint-source"
    await viewModel.autoSearch()
    XCTAssertNotNil(viewModel.unifiedEmptyResultHint, "没命中要给提示")

    let target: MediaSearchSource = viewModel.mediaSearchSource == .douban ? .themoviedb : .douban
    NotificationCenter.default.post(
      name: .searchDefaultsDidChange,
      object: SearchDefaultsChange(
        profileKey: profileKey, defaultMediaSearchSource: target))
    try await Task.sleep(nanoseconds: 100_000_000)

    XCTAssertNil(
      viewModel.unifiedEmptyResultHint,
      "换了来源就是另一次搜索，上一轮的“没有找到”要撤下")
    viewModel.pauseAutoSearch()
  }

  /// 一次检索是一次记录边界：同一个词重新搜过之后，焦点再进来要能重新记录。
  func testRecordingRecentSearchResetsPerSearchRun() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    let scope = service.accountData
    await scope.clearSearchRecords()
    defer { scope.store.searchHistory.clear(accountKey: scope.searchAccount?.key) }

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "三体"
    await viewModel.autoSearch()
    viewModel.noteUnifiedResultFocused()
    XCTAssertEqual(scope.recentSearches, ["三体"])

    // 设置页清空记录，然后同一个词重新搜一轮。
    await scope.clearSearchRecords()
    await viewModel.submitCurrentSearch()
    viewModel.noteUnifiedResultFocused()
    XCTAssertEqual(
      scope.recentSearches, ["三体"],
      "新的一轮检索要重新记一次，不能因为上一轮已经记过就被去重挡掉")
  }

  /// 资源与字幕只在按下按钮或回车时检索，打字本身不发起请求。
  func testResourceAndSubtitleDoNotSearchWhileTyping() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    // 防抖调短后等待窗口远长于它：误把聚合防抖套到资源/字幕上，这里就会发出请求。
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 50_000_000

    viewModel.searchType = .resource
    viewModel.query = "typing-resource"
    // 跨过聚合搜索的防抖窗口，确认资源检索不会被延迟触发。
    try await Task.sleep(nanoseconds: 900_000_000)
    let resourceRequests = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/title/stream")
    XCTAssertEqual(resourceRequests, 0, "资源检索不得随打字发起")

    viewModel.searchType = .subtitle
    viewModel.query = "typing-subtitle"
    try await Task.sleep(nanoseconds: 900_000_000)
    let subtitleRequests = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/subtitle/title/stream")
    XCTAssertEqual(subtitleRequests, 0, "字幕检索不得随打字发起")
  }

  /// 改了站点不重搜：站点只影响下一次按下的检索。
  func testManualSearchLabelsKeepSubmittedQueryAndSitesAcrossScopeChanges() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")
    let model = SearchViewModel(apiService: service)
    model.searchType = .subtitle
    // 旧版 RSS 列表不含这些站点时，仍按已提交的 ID 显示摘要。
    model.siteFilter.siteScope = SearchSiteScope(sites: [], range: .subscription)
    model.siteFilter.selectedSites = [3]
    model.query = "甲片"
    await model.submitCurrentSearch()
    let subtitle = try XCTUnwrap(model.subtitleSearch)
    XCTAssertNil(model.submittedSearchSummary)
    model.searchType = .resource
    model.query = "乙片"
    model.siteFilter.selectedSites = [4]
    await model.submitCurrentSearch()
    let paged = try XCTUnwrap(model.pagedSearch)
    XCTAssertNil(model.submittedSearchSummary)
    model.searchType = .subtitle
    XCTAssertTrue(model.subtitleSearch === subtitle)
    XCTAssertEqual(model.submittedSearchSummary, "已提交「甲片」 · 站点 #3")
    model.query = "甲片"
    XCTAssertNotNil(model.submittedSearchSummary, "只改站点也要区分原查询")
    model.siteFilter.selectedSites = [3]
    XCTAssertNil(model.submittedSearchSummary)
    model.searchType = .resource
    XCTAssertTrue(model.pagedSearch === paged)
    XCTAssertEqual(model.submittedSearchSummary, "已提交「乙片」 · 站点 #4")
    model.cancelPagedSearch()
    XCTAssertNil(model.submittedSearchSummary)
    model.cancelSubtitleSearch()
  }

  func testChangingSiteFilterDoesNotRestartResourceSearch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)
    await SearchViewModelURLProtocol.stub.setStreamTermination(.done, forQuery: "site-no-restart")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.unifiedSearchDebounceNanoseconds = 50_000_000
    viewModel.unifiedSearchCommitDebounceNanoseconds = 50_000_000
    viewModel.searchType = .resource
    viewModel.query = "site-no-restart"
    await viewModel.autoSearch()

    try await Task.sleep(nanoseconds: 200_000_000)
    let requestsBefore = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/title/stream")
    XCTAssertGreaterThan(requestsBefore, 0)

    viewModel.siteFilter.selectedSites = [1]
    // 窗口必须长于聚合搜索的防抖，否则「改站点后延迟重搜」这种实现也能过。
    try await Task.sleep(nanoseconds: 900_000_000)

    let requestsAfter = await SearchViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/search/title/stream")
    XCTAssertEqual(requestsAfter, requestsBefore, "改站点不得自动重搜")
    viewModel.query = "新草稿"
    let submitted = try XCTUnwrap(viewModel.submittedSearchSummary)
    XCTAssertTrue(submitted.contains("site-no-restart"))
    XCTAssertFalse(submitted.contains("新草稿"))
  }

  /// 只有部分分类失败时，其余结果要保留，同时给一行可见说明。
  func testPartialCategoryFailureIsVisibleAndKeepsOtherRows() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    await SearchViewModelURLProtocol.stub.setMediaSearchFailure(type: "collection")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    // 合集只认 TMDB；不固定来源时，环境里的默认来源会让系列请求直接跳过、测不到失败。
    viewModel.mediaSearchSource = .themoviedb
    viewModel.query = "partial"
    await viewModel.autoSearch()

    XCTAssertFalse(
      Self.mediaTitles(of: viewModel).isEmpty,
      "只有系列分类失败时，电影/电视剧的结果仍要显示")
    XCTAssertNil(viewModel.unifiedErrorMessage, "这不是整体失败")
    XCTAssertEqual(
      viewModel.unifiedPartialFailureMessage, "部分结果加载失败，可以重新搜索。",
      "失败的那一行不会出现在结果里，必须有可见说明")
  }

  /// 起新一轮聚合检索时，上一轮还没回来的请求要被取消，旧词的结果也不能换入。
  func testNewUnifiedSearchCancelsPreviousRunsInFlightRequests() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let oldGate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(oldGate, forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    let oldTask = Task { await viewModel.autoSearch() }
    defer { oldTask.cancel() }

    try await withTimeout("old search request to start") {
      await SearchViewModelURLProtocol.stub.waitForRequest(query: "old")
    }

    viewModel.query = "new"
    await viewModel.autoSearch()

    try await withTimeout("old request to be cancelled", seconds: 3) {
      // 五类检索都打 /media/search，只比路径和词的话系列或人物被取消也能过；
      // 这里点名 type=media，证明电影/电视剧共用的那个取数请求真的被取消了。
      await SearchViewModelURLProtocol.stub.waitForCancellation(
        path: "/api/v1/media/search", query: "old", type: "media")
    }
    XCTAssertEqual(viewModel.unifiedQuery, "new", "只有新词的结果会换入")
    XCTAssertEqual(Self.mediaTitles(of: viewModel), ["New Result"], "新词的结果已经就位")

    await oldGate.open()
    await oldTask.value
  }

  /// 直接清空搜索框：在途的 `type=media` 请求要跟着停，不能继续跑完。
  func testClearingTheQueryCancelsInFlightMediaRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let gate = SearchAsyncGate()
    await SearchViewModelURLProtocol.stub.setGate(gate, forQuery: "old")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    let searchTask = Task { await viewModel.autoSearch() }
    defer { searchTask.cancel() }

    try await withTimeout("media request to start", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForRequest(
        path: "/api/v1/media/search", query: "old")
    }

    // 清空搜索框：这一轮还没换到页面上，取消已装的分页器管不到它。
    viewModel.query = ""

    try await withTimeout("media request to be cancelled", seconds: 3) {
      await SearchViewModelURLProtocol.stub.waitForCancellation(
        path: "/api/v1/media/search", query: "old", type: "media")
    }

    await gate.open()
    await searchTask.value
  }

  private static func mediaTitles(of viewModel: SearchViewModel) -> [String] {
    viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item {
        return media.title
      }
      return nil
    }
  }

  /// F-140 的**阴性对照**：规范化只去首尾，不压缩内部空白。
  ///
  /// 内部空白的匹配质量属于评分层分档问题，不属于「提交词身份」问题；
  /// 一旦顺手压缩，就会改变 `hasPrefix`/`contains` 既有分档的输入，超出本条范围。
  func testInternalWhitespaceIsDeliberatelyPreserved() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setMediaResults(
      "[]", forQuery: "流浪地球  2")

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "流浪地球  2"
    await viewModel.autoSearch()

    XCTAssertEqual(viewModel.unifiedQuery, "流浪地球  2", "内部空白必须原样保留")
  }

  /// F-141：`1917` 这类数字片名不得被当成年份。
  ///
  /// 查询 `"1917 2019"` 时，旧词法 `(19|20)\d{2}` 扫到的是片名里的 1917：
  /// 于是《1917》（year = 2019）被判为年份不符，回退匹配被关掉，
  /// 而 `fuzzyMatchScore(text: "1917", query: "1917 2019")` 在顺序匹配档文本先耗尽 → `-1`。
  /// 该片若又无海报且热度 < 1，会被 `hasNoPoster && maxS < 50 && pop < 1` 整条淘汰，
  /// 搜索「1917 2019」反而找不到《1917》。
  ///
  /// 与后端 `[\s(]+(\d{4})[\s)]*` 同构后，年份取到 2019、纯标题回退词是 1917，精确标题得 1000。
  func testNumericTitleIsNotMistakenForSearchYear() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setMediaResults(
      """
      [
        {"tmdb_id": 1917, "source": "themoviedb", "title": "1917", "type": "电影", "year": "2019", "poster_path": null, "popularity": 0.5}
      ]
      """,
      forQuery: "1917 2019"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "1917 2019"
    await viewModel.autoSearch()

    let titles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertEqual(titles, ["1917"], "精确标题不得因年份误判被评分 -1 后淘汰")
  }

  /// F-141：剥年份必须连括号一起剥，不得留下 `()` 空壳。
  ///
  /// 旧实现只删数字：`"流浪地球 (2019)"` → 回退词变成 `"流浪地球 ()"`，与「流浪地球」
  /// 既非全等、非前缀、也非包含，顺序匹配又因括号对不上而失败 → 精确标题只得 `-1`，
  /// 而 `流浪地球特辑`（含「流浪地球」作为前缀）在旧实现里同样只得 `-1`，
  /// 两者同分后精确标题因无海报被淘汰，反而只剩特辑。
  func testParenthesizedYearIsRemovedTogetherWithItsBrackets() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    await SearchViewModelURLProtocol.stub.setMediaResults(
      """
      [
        {"tmdb_id": 4001, "source": "themoviedb", "title": "流浪地球特辑", "type": "电影", "year": "2019", "poster_path": "/b.jpg", "popularity": 5},
        {"tmdb_id": 4002, "source": "themoviedb", "title": "流浪地球", "type": "电影", "year": "2019", "poster_path": null, "popularity": 0.5}
      ]
      """,
      forQuery: "流浪地球 (2019)"
    )

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "流浪地球 (2019)"
    await viewModel.autoSearch()

    let titles = viewModel.bestResults.compactMap { item -> String? in
      if case .media(let media) = item { return media.title }
      return nil
    }
    XCTAssertEqual(titles, ["流浪地球", "流浪地球特辑"], "精确标题应回退到纯标题匹配并排在首位")
  }

  /// 候选登录在途时搜索流被取消：不能降级重搜，也不能把系统取消文案写成搜索失败。
  func testCancelledStreamDoesNotFallBackOrShowSystemCancellationError() async throws {
    let service = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: CancelledStreamSearchService.self).current
    } as! CancelledStreamSearchService
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "cancelled"
    await viewModel.autoSearch()
    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertFalse(viewModel.isLoading)
    XCTAssertNil(viewModel.resourceErrorMessage, "取消不能写成搜索失败")
    XCTAssertFalse(service.didFallback, "取消后不能降级发起同步搜索")
    XCTAssertTrue(viewModel.resourceResults.isEmpty)
    XCTAssertFalse(viewModel.hasSearched, "取消后不能算已完成搜索，界面不应显示未找到结果")
  }

  /// 空流先降级、降级请求又被取消：不能把系统取消文案写成搜索失败。
  func testCancelledFallbackDoesNotWriteSystemCancellationError() async throws {
    let service = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: FallbackCancelledSearchService.self).current
    } as! FallbackCancelledSearchService
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureSuperUserSearchSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .resource
    viewModel.query = "fallback-cancelled"
    await viewModel.autoSearch()
    let deadline = Date().addingTimeInterval(2)
    while viewModel.isLoading && Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertTrue(service.didFallback, "空流应进入降级分支")
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertNil(viewModel.resourceErrorMessage, "降级被取消不能写成搜索失败")
    XCTAssertFalse(viewModel.hasSearched, "降级被取消同样不能算已完成搜索")
  }

  func testUnifiedSearchFailureKeepsPreviousResultsAndShowsError() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SearchViewModelURLProtocol.stub.reset()
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)

    let viewModel = SearchViewModel(apiService: service)
    viewModel.searchType = .unified
    viewModel.query = "old"
    await viewModel.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: viewModel), ["Old Result"])

    await SearchViewModelURLProtocol.stub.setMediaSearchFailure()
    viewModel.query = "new"
    await viewModel.autoSearch()

    XCTAssertEqual(
      Self.mediaTitles(of: viewModel), ["Old Result"],
      "失败时保留上一轮结果，不清成空屏")
    XCTAssertNotNil(viewModel.unifiedErrorMessage, "失败必须可见，不能显示成「没有结果」")
    XCTAssertNil(viewModel.unifiedEmptyResultHint, "失败不能同时给出「没有找到」的提示")
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.unifiedHasSearched, "失败不算已经拿到结果")
  }

  /// 先成功一轮、再搜一轮失败后，重试必须真的重发请求并清掉失败态，不能是死按钮。
  func testRetryAfterFailureFollowingSuccessActuallySearches() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SearchViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SearchViewModelURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SearchViewModelServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://search-tests.local"
    configureDiscoveryPermissionSession(service)
    let stub = SearchViewModelURLProtocol.stub
    await stub.reset()
    await stub.setMediaResults(#"[{"id":1,"title":"Old Result","type":"电影"}]"#, forQuery: "old")

    let model = SearchViewModel(apiService: service)
    model.query = "old"
    await model.autoSearch()
    XCTAssertEqual(Self.mediaTitles(of: model), ["Old Result"])

    // 换词后整轮失败：屏幕保留上一轮结果，同时给出可见失败。
    await stub.setSearchFailures(["media": 503, "person": 503, "collection": 503])
    model.query = "broken"
    await model.autoSearch()
    XCTAssertNotNil(model.unifiedErrorMessage, "整轮失败要给可见提示")

    // 放开失败后重试：必须真的发出请求并把失败态清掉。
    await stub.setSearchFailures([:])
    await stub.setMediaResults(#"[{"id":2,"title":"New Result","type":"电影"}]"#, forQuery: "broken")
    await model.retryUnifiedSearch()
    XCTAssertNil(model.unifiedErrorMessage, "重试成功后失败提示要消失")
    XCTAssertEqual(
      model.moviePaginator?.items.first?.title, "New Result",
      "重试要真的发出请求并换入新结果")
  }

}

/// 搜索流在打开时即被取消（候选登录接管），用来固定消费方的收尾行为。
@MainActor
private final class CancelledStreamSearchService: APIService {
  private(set) var didFallback = false

  override func searchTitleStream(
    keyword: String,
    sites: String?
  ) -> AsyncThrowingStream<SearchStreamEvent, Error> {
    AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
  }

  override func searchResources(_ query: ResourceSearchQuery) async throws -> [Context] {
    didFallback = true
    throw CancellationError()
  }
}

/// 空流触发降级，但降级请求本身被取消（候选登录接管）。
@MainActor
private final class FallbackCancelledSearchService: APIService {
  private(set) var didFallback = false

  override func searchTitleStream(
    keyword: String,
    sites: String?
  ) -> AsyncThrowingStream<SearchStreamEvent, Error> {
    AsyncThrowingStream { $0.finish() }
  }

  override func searchResources(_ query: ResourceSearchQuery) async throws -> [Context] {
    didFallback = true
    throw CancellationError()
  }

}

@MainActor
private final class SearchPagingService: APIService {
  var pages = [Int]()
  var extraPages: [Int: [MediaInfo]] = [:]
  var cancelMedia = false
  var failMedia = false
  var failFirstLookahead = false
  var gate: SearchAsyncGate?
  var firstPageReturned = false
  var nextGate: SearchAsyncGate?
  var nextCancelled = false
  var emptyMedia = false
  var sharePages = [Int]()
  var shareGate: SearchAsyncGate?
  var shareCancelled = false
  var cancelShare = false
  var failShare = false

  override func searchSubscriptionShares(query: String, page: Int) async throws -> [SubscribeShare] {
    sharePages.append(page)
    if cancelShare { throw CancellationError() }
    if failShare { throw URLError(.timedOut) }
    await shareGate?.wait()
    if Task.isCancelled { shareCancelled = true }
    return try JSONDecoder().decode([SubscribeShare].self, from: Data(shareRowsJSON().utf8))
  }

  override func searchMedia(
    query: String, page: Int, count: Int?, source: MediaSearchSource?
  ) async throws -> [MediaInfo] {
    pages.append(page)
    if cancelMedia { throw CancellationError() }
    if failMedia { throw URLError(.timedOut) }
    if emptyMedia { return [] }
    if let extra = extraPages[page] { return extra }
    if page == 3, let nextGate {
      await nextGate.wait()
      if Task.isCancelled { nextCancelled = true }
      return (0..<8).map { MediaInfo(tmdb_id: 200 + $0, title: "续页\($0)", type: "电影") }
    }
    if page == 1 {
      await gate?.wait()
      firstPageReturned = true
      return [MediaInfo(tmdb_id: 101, title: "首屏电影", type: "电影")]
    }
    if page == 2 {
      if failFirstLookahead {
        failFirstLookahead = false
        throw URLError(.timedOut)
      }
      return [MediaInfo(tmdb_id: 102, title: "第二页电视剧", type: "电视剧")]
    }
    return []
  }
}

/// 和搜索页同样的接法，只留一张卡片，画面里的绿色只可能来自入库提示。
private struct SearchedLibraryCard: View {
  @EnvironmentObject private var service: APIService
  @ObservedObject var model: SearchViewModel
  let query: MediaStatusQuery

  var body: some View {
    BestResultCard(
      title: "流浪地球", libraryQuery: query, knownLibraryHit: service.cachedCardHit(for: query),
      searchID: model.moviePaginator?.listID) {}
  }
}

@MainActor
private final class LibraryRankingService: APIService {
  var media: [MediaInfo] = []
  var library: Set<Int> = []
  var collections: [MediaInfo] = []
  var people: [Person] = []
  var statusGate: SearchAsyncGate?
  var mediaGate: SearchAsyncGate?
  private(set) var counts: [Int?] = []
  private(set) var statusBatches = 0

  override func searchMedia(
    query: String, page: Int, count: Int?, source: MediaSearchSource?
  ) async throws -> [MediaInfo] {
    counts.append(count)
    await mediaGate?.wait()
    return page == 1 ? media : []
  }

  override func searchCollection(query: String, page: Int, source: MediaSearchSource?) async throws -> [MediaInfo] {
    page == 1 ? collections : []
  }

  override func searchPerson(query: String, page: Int, source: MediaSearchSource?) async throws -> [Person] {
    page == 1 ? people : []
  }

  override func fetchMediaCardStatuses(
    _ queries: [MediaStatusQuery], timeout: TimeInterval
  ) async throws -> [MediaCardStatus] {
    statusBatches += 1
    await statusGate?.wait()
    let rows = queries.map { query in
      library.contains(query.media_id.flatMap(Int.init) ?? 0)
        ? #"{"item_id":"item","server":"Emby","subscribed":false}"# : #"{"item_id":null,"subscribed":false}"#
    }
    return try JSONDecoder().decode([MediaCardStatus].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
  }
}
