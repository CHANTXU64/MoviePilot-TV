import Combine
import Kingfisher
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SubscribeSeasonContentViewTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  func testHomeDeleteReturnsBusinessFailureWhenSubscriptionStillExists() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    await SubscriptionSnapshotURLProtocol.stub.setSubscriptionDeleteResponse(
      #"{"success":false,"message":"delete rejected"}"#
    )
    let subscription = Subscribe(id: 501, name: "取消失败", type: "电影")
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([subscription])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([subscription])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscriptionsViewModel(apiService: service)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    let didDelete = try await viewModel.deleteSubscribe(subscribe: subscription)
    let deleteRequestCount =
      await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/subscribe/501")
    let subscriptionRefreshCount =
      await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()

    XCTAssertFalse(didDelete)
    XCTAssertEqual(viewModel.movieSubscriptions.map(\.id), [501])
    XCTAssertEqual(deleteRequestCount, 1)
    XCTAssertEqual(subscriptionRefreshCount, 2)
  }

  func testHomeDeleteTreatsMissingSubscriptionAfterRefreshAsConverged() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    await SubscriptionSnapshotURLProtocol.stub.setSubscriptionDeleteResponse(
      #"{"success":false,"message":"already deleted"}"#
    )
    let subscription = Subscribe(id: 502, name: "远端已删除", type: "电影")
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([subscription])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([])
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let notifications = SubscribeSeasonNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = SubscriptionsViewModel(apiService: service)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    let didDelete = try await viewModel.deleteSubscribe(subscribe: subscription)

    XCTAssertTrue(didDelete)
    XCTAssertTrue(viewModel.movieSubscriptions.isEmpty)
    XCTAssertEqual(notifications.count(), 1)
    let deleteRequestCount =
      await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/subscribe/502")
    let subscriptionRefreshCount =
      await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(deleteRequestCount, 1)
    XCTAssertGreaterThanOrEqual(subscriptionRefreshCount, 2)
  }

  func testHomeSubscriptionRefreshCanBypassCachedSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 101, name: "航海王", type: "电视剧", season: 1, tmdbid: 12345)
    ])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscriptionsViewModel(apiService: service)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertEqual(viewModel.tvSubscriptions.map(\.id), [101])

    await viewModel.refreshSubscriptions()
    XCTAssertEqual(viewModel.tvSubscriptions.map(\.id), [101])

    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertEqual(viewModel.tvSubscriptions, [])
  }

  func testHomeSubscriptionUpdateNotificationBypassesCachedSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 102, name: "航海王", type: "电视剧", season: 1, tmdbid: 12345)
    ])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([])
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscriptionsViewModel(apiService: service)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertEqual(viewModel.tvSubscriptions.map(\.id), [102])

    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    try await waitUntil(timeout: 2) {
      viewModel.tvSubscriptions.isEmpty
    }
  }

  func testHomeSubscriptionRefreshIgnoresStaleSnapshotReturnedAfterMutation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleGate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions(
      [Subscribe(id: 301, name: "旧订阅", type: "电视剧", season: 1, tmdbid: 811001)],
      waitFor: staleGate
    )
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 302, name: "新订阅", type: "电视剧", season: 2, tmdbid: 811001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscriptionsViewModel(apiService: service)
    let staleRefresh = Task {
      await viewModel.refreshSubscriptions(forceRefresh: true)
    }
    await staleGate.waitForWaiter()

    _ = try await service.deleteSubscription(id: 301)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertEqual(viewModel.tvSubscriptions.map(\.id), [302])

    await staleGate.open()
    _ = await staleRefresh.value

    XCTAssertEqual(viewModel.tvSubscriptions.map(\.id), [302])
  }

  func testSeasonSubscriptionStatusIgnoresStaleSnapshotReturnedAfterMutation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleGate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions(
      [Subscribe(id: 401, name: "旧分季", type: "电视剧", season: 1, tmdbid: 812001)],
      waitFor: staleGate
    )
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 402, name: "新分季", type: "电视剧", season: 2, tmdbid: 812001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 812001, title: "分季状态", type: "电视剧"),
      apiService: service
    )
    let staleRefresh = Task {
      await viewModel.checkSubscriptionStatus(forceRefresh: true)
    }
    await staleGate.waitForWaiter()

    _ = try await service.deleteSubscription(id: 401)
    await viewModel.checkSubscriptionStatus(forceRefresh: true)
    XCTAssertEqual(viewModel.subscribedSeasons, [2])

    await staleGate.open()
    _ = await staleRefresh.value

    XCTAssertEqual(viewModel.subscribedSeasons, [2])
    XCTAssertEqual(viewModel.seasonSubscriptions[2]?.id, 402)
    XCTAssertNil(viewModel.errorMessage)
  }

  func testChangingCurrentUserClearsCachedSubscriptionSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 601, name: "旧账号订阅", type: "电视剧", season: 1, tmdbid: 814001)
    ])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 602, name: "新账号订阅", type: "电视剧", season: 2, tmdbid: 814001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "first-user")

    let cachedSubscriptions = try await service.fetchSubscriptions(forceRefresh: true)
    XCTAssertEqual(cachedSubscriptions.map(\.id), [601])

    configureSubscriptionSnapshotAccess(service, userName: "second-user", userId: 2)
    let refreshedSubscriptions = try await service.fetchSubscriptions()

    XCTAssertEqual(refreshedSubscriptions.map(\.id), [602])
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testSearchSubscriptionClearsCachedSubscriptionSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 901, name: "搜索前订阅", type: "电视剧", season: 1, tmdbid: 817001)
    ])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 902, name: "搜索后订阅", type: "电视剧", season: 2, tmdbid: 817001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")

    let notifications = SubscribeSeasonNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let cachedSubscriptions = try await service.fetchSubscriptions(forceRefresh: true)
    XCTAssertEqual(cachedSubscriptions.map(\.id), [901])

    let searchSuccess = try await service.searchSubscription(id: 901)
    XCTAssertTrue(searchSuccess)
    XCTAssertEqual(notifications.count(), 0)
    let subscriptions = try await service.fetchSubscriptions()

    XCTAssertEqual(subscriptions.map(\.id), [902])
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testHomeSearchRefreshesItsListAndPublishesOneSubscriptionUpdate() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let refreshedSubscriptions = [
      Subscribe(id: 902, name: "搜索后订阅", type: "电视剧", season: 2, tmdbid: 817_001)
    ]
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions(refreshedSubscriptions)
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions(refreshedSubscriptions)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")

    let notifications = SubscribeSeasonNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = SubscriptionsViewModel(apiService: service)
    let original = Subscribe(id: 901, name: "搜索前订阅", type: "电视剧")
    viewModel.tvSubscriptions = [original]
    let success = try await viewModel.searchSubscribe(subscribe: original)

    XCTAssertTrue(success)
    XCTAssertEqual(viewModel.tvSubscriptions.map(\.id), [902])
    XCTAssertEqual(notifications.count(), 1)
    let searchRequestCount = await SubscriptionSnapshotURLProtocol.stub.requestCount(
      path: "/api/v1/subscribe/search/901")
    XCTAssertEqual(searchRequestCount, 1)
    await SubscriptionSnapshotURLProtocol.stub.waitForSubscribeRequestCount(2)
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testHomeStatusAndResetEachPublishOneSubscriptionUpdate() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let subscriptions = [
      Subscribe(id: 903, name: "状态订阅", type: "电视剧", season: 1, state: "R", tmdbid: 817_002)
    ]
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions(subscriptions)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")

    let notifications = SubscribeSeasonNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = SubscriptionsViewModel(apiService: service)
    viewModel.tvSubscriptions = subscriptions
    let statusResult = try await viewModel.toggleSubscribeStatus(subscribe: subscriptions[0])
    XCTAssertTrue(statusResult.success)
    XCTAssertEqual(notifications.count(), 1)
    await SubscriptionSnapshotURLProtocol.stub.waitForSubscribeRequestCount(2)
    let statusRefreshCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(statusRefreshCount, 2)

    let resetResult = try await viewModel.resetSubscribe(subscribe: subscriptions[0])
    XCTAssertTrue(resetResult.success)
    XCTAssertEqual(notifications.count(), 2)
    await SubscriptionSnapshotURLProtocol.stub.waitForSubscribeRequestCount(4)
    let resetRefreshCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(resetRefreshCount, 4)
  }

  func testConcurrentForcedSubscriptionRefreshStartsNewSnapshotRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions(
      [Subscribe(id: 701, name: "旧强刷", type: "电视剧", season: 1, tmdbid: 815001)],
      waitFor: gate
    )
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 702, name: "新强刷", type: "电视剧", season: 2, tmdbid: 815001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let firstRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    await gate.waitForWaiter()

    let secondRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    let secondSubscriptions = try await secondRefresh.value
    await gate.open()

    let firstSubscriptions = try await firstRefresh.value

    XCTAssertEqual(firstSubscriptions.map(\.id), [702])
    XCTAssertEqual(secondSubscriptions.map(\.id), [702])
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testForcedSubscriptionRefreshDoesNotReuseInFlightSnapshotAfterOutOfBandRemoteChange()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleGate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions(
      [Subscribe(id: 704, name: "远端完成前", type: "电视剧", season: 1, tmdbid: 815003)],
      waitFor: staleGate
    )
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let staleRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    await staleGate.waitForWaiter()

    let latestRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    await Task.yield()
    await staleGate.open()

    let staleSubscriptions = try await staleRefresh.value
    let latestSubscriptions = try await latestRefresh.value

    XCTAssertEqual(staleSubscriptions.map(\.id), [])
    XCTAssertEqual(latestSubscriptions.map(\.id), [])
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testOlderForcedSubscriptionRefreshErrorDoesNotOverrideNewerSnapshot()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleErrorGate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueServerError(waitFor: staleErrorGate)
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let staleRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    await staleErrorGate.waitForWaiter()

    let latestRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    let latestSubscriptions = try await latestRefresh.value
    await staleErrorGate.open()

    let staleSubscriptions = try await staleRefresh.value

    XCTAssertEqual(staleSubscriptions.map(\.id), [])
    XCTAssertEqual(latestSubscriptions.map(\.id), [])
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testLatestForcedSubscriptionRefreshPropagatesErrorWithoutRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueServerError()
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    do {
      _ = try await service.fetchSubscriptions(forceRefresh: true)
      XCTFail("The latest subscription snapshot failure must reach the caller.")
    } catch is CancellationError {
      XCTFail("A server failure must not be converted into cancellation.")
    } catch {
      // Expected.
    }

    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 1)
  }

  func testSharedSubscriptionSnapshotFailureReachesAllWaitersWithoutRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let responseGate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueServerError(waitFor: responseGate)
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let firstWaiter = Task {
      do {
        _ = try await service.fetchSubscriptions()
        return false
      } catch {
        return !(error is CancellationError)
      }
    }
    await responseGate.waitForWaiter()

    let secondWaiter = Task {
      do {
        _ = try await service.fetchSubscriptions()
        return false
      } catch {
        return !(error is CancellationError)
      }
    }
    await Task.yield()
    await responseGate.open()

    let firstFailed = await firstWaiter.value
    let secondFailed = await secondWaiter.value
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()

    XCTAssertTrue(firstFailed)
    XCTAssertTrue(secondFailed)
    XCTAssertEqual(subscribeRequestCount, 1)
  }

  func testStaleSnapshotFailureAfterMutationRereadsLatestSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleGate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueServerError(waitFor: staleGate)
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 905, name: "变更后订阅", type: "电视剧", season: 1, tmdbid: 817_005)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")

    let staleRefresh = Task {
      try await service.fetchSubscriptions(forceRefresh: true)
    }
    await staleGate.waitForWaiter()

    let searchSuccess = try await service.searchSubscription(id: 905)
    XCTAssertTrue(searchSuccess)
    let latestSubscriptions = try await service.fetchSubscriptions(forceRefresh: true)
    await staleGate.open()

    // 变更前发起的旧刷新随后失败时，调用方应重读到变更后的列表，而不是收到旧请求的错误。
    let staleCallerSubscriptions = try await staleRefresh.value
    XCTAssertEqual(latestSubscriptions.map(\.id), [905])
    XCTAssertEqual(staleCallerSubscriptions.map(\.id), [905])
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testQueuedSubscriptionSnapshotLoadDoesNotRunUnderNewSession() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "first-user")

    let firstSessionFetch = Task { () -> Bool in
      do {
        _ = try await service.fetchSubscriptions()
        return false
      } catch {
        return error is CancellationError
      }
    }
    // 调用方已创建共享加载任务、加载任务尚未执行时切换账号。
    await Task.yield()
    configureSubscriptionSnapshotAccess(service, userName: "second-user", userId: 2)

    let wasCancelled = await firstSessionFetch.value
    XCTAssertTrue(wasCancelled)
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 0)
  }

  func testMultiSeasonDetailCanRefreshAfterSeasonSubscriptionFailure() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueServerError()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 901, name: "分季刷新重试", type: "电视剧", season: 1, tmdbid: 817_001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let detail = MediaInfo(tmdb_id: 817_001, title: "分季刷新重试", type: "电视剧")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.fullDetail = detail
    preloadTask.isDetailReady = true

    let viewModel = MediaDetailViewModel(
      detail: MediaInfo(title: "占位详情", type: "电视剧"),
      apiService: service
    )
    viewModel.preloadTask = preloadTask

    let refreshedBeforeSeasonData = await MediaDetailView.applyReadyPreloadedDetail(
      from: preloadTask,
      to: viewModel,
      hasRefreshedSubscription: false
    )
    XCTAssertFalse(refreshedBeforeSeasonData)
    let requestCountBeforeSeasonData =
      await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(requestCountBeforeSeasonData, 0)

    preloadTask.seasonViewModel = SubscribeSeasonViewModel(
      mediaInfo: detail,
      apiService: service
    )
    let firstSeasonRefresh = await viewModel.refreshSubscriptionStatus()
    XCTAssertEqual(preloadTask.seasonViewModel?.errorMessage, "服务器暂时不可用，请稍后再试")
    let secondSeasonRefresh = await viewModel.refreshSubscriptionStatus()

    XCTAssertFalse(firstSeasonRefresh)
    XCTAssertTrue(secondSeasonRefresh)
    XCTAssertEqual(preloadTask.seasonViewModel?.subscribedSeasons, Set([1]))
    let requestCountAfterSeasonRefreshes =
      await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(requestCountAfterSeasonRefreshes, 2)
  }

  func testInitialEpisodeGroupSeedsSeasonSelection() {
    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 817_002, title: "剧集组导航", type: "电视剧"),
      initialEpisodeGroup: "group-a",
      apiService: fixtureClient
    )

    XCTAssertEqual(viewModel.selectedGroupId, "group-a")
  }

  func testAniListPrimaryIdentityRejectsAuxiliaryTMDBEpisodeGroup() throws {
    let media = MediaInfo(
      tmdb_id: 817_002,
      anilist_id: 154_587,
      source: "anilist",
      mediaid_prefix: "anilist",
      media_id: "154587",
      title: "葬送的芙莉莲",
      type: "电视剧"
    )
    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: media,
      initialEpisodeGroup: "group-a",
      apiService: fixtureClient
    )

    XCTAssertEqual(media.identity?.source, "anilist")
    XCTAssertEqual(viewModel.selectedGroupId, "")
    viewModel.selectedGroupId = "group-b"
    viewModel.prepareSubscription(seasonNumber: 1)
    XCTAssertNil(viewModel.sheetSubscribe?.episode_group)
    XCTAssertEqual(try viewModel.seasonAvailabilityMedia().episode_group, "")
  }

  /// 豆瓣等来源的详情不带 season_info：详情页分季行和 Web 订阅弹窗一样向 `/media/seasons` 要季，
  /// 不再显示「暂无分季信息」挡住订阅；详情自带分季时照旧直接用，不多发请求。
  func testDetailSeasonsFallBackToSeasonsAPIOnlyWhenDetailHasNoSeasons() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    try await stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "douban-seasons")

    let douban = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(douban_id: "36123456", source: "douban", media_id: "36123456", title: "豆瓣剧集", type: "电视剧"),
      apiService: service
    )
    await douban.loadData(forceRefreshSubscriptions: false)

    XCTAssertFalse(douban.hasSeasonLoadError)
    XCTAssertEqual(douban.seasonInfos.compactMap(\.season_number), [1])
    let doubanRequests = await stub.requestCount(path: "/api/v1/media/seasons")
    XCTAssertEqual(doubanRequests, 1)

    let tmdb = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(
        tmdb_id: 987_660, source: "themoviedb", media_id: "987660", title: "自带分季", type: "电视剧",
        season_info: [try makeSeason(number: 1), try makeSeason(number: 2)]),
      apiService: service
    )
    await tmdb.loadData(forceRefreshSubscriptions: false)

    XCTAssertEqual(tmdb.seasonInfos.compactMap(\.season_number), [1, 2])
    let totalRequests = await stub.requestCount(path: "/api/v1/media/seasons")
    XCTAssertEqual(totalRequests, 1, "详情自带分季时不请求季接口")
  }

  func testEpisodeGroupsRetryAutomaticallyWithoutBlockingDefaultSeasons() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await stub.setEpisodeGroupsGate(gate)
    await stub.failEpisodeGroupRequests(1)
    await stub.setEpisodeGroupsResponse(#"[{"id":"group-a","name":"Story Arc","group_count":2,"episode_count":10}]"#)
    try await stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "episode-group-failure")

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(
        tmdb_id: 987_654,
        source: "themoviedb",
        media_id: "987654",
        title: "剧集组失败",
        type: "电视剧"
      ),
      apiService: service
    )

    async let catalog: Void = viewModel.loadEpisodeGroups()
    await gate.waitForWaiter()
    await viewModel.loadSeasonManagementData()

    XCTAssertFalse(viewModel.hasSeasonLoadError)
    XCTAssertEqual(viewModel.seasonInfos.compactMap(\.season_number), [1])
    XCTAssertTrue(viewModel.episodeGroups.isEmpty)
    XCTAssertFalse(viewModel.episodeGroupCatalog.hasOnlyDefaultOrder, "未加载完成时保留日期提示")
    await gate.open()
    try await catalog

    XCTAssertEqual(viewModel.episodeGroups.map(\.id), ["group-a"])
    XCTAssertFalse(viewModel.episodeGroupCatalog.hasOnlyDefaultOrder, "有非空剧集组时保留日期提示")
    let groupRequests = await stub.requestCount(path: "/api/v1/media/groups/987654")
    XCTAssertEqual(groupRequests, 2)
    let seasonsRequests = await stub.requestCount(path: "/api/v1/media/seasons")
    XCTAssertEqual(seasonsRequests, 1)
    let options = EpisodeGroupPickerOptions.make(viewModel.episodeGroups, defaultSeasons: viewModel.defaultSeasonInfos)
    XCTAssertEqual(options.first(where: { $0.value.isEmpty })?.detail, "1 季 · 8 集")

    viewModel.seasonSubscriptions = [
      1: SeasonSubscriptionSummary(id: 61, season: 1, episodeGroup: "group-a")
    ]
    XCTAssertEqual(
      viewModel.unsubscribeConfirmationMessage(for: 1),
      "是否取消《剧集组失败》第 1 季订阅？\n当前订阅使用：故事线"
    )

    await stub.setGroupSeasons(groupId: "group-a", seasonNumber: 2)
    viewModel.selectedGroupId = "group-a"
    await viewModel.fetchSeasons()
    XCTAssertEqual(viewModel.seasonInfos.compactMap(\.season_number), [2])
    XCTAssertEqual(viewModel.defaultSeasonInfos.compactMap(\.season_number), [1])
  }

  private func singleSeasonService() throws -> APIService {
    let suite = "SingleSeasonTests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    let service = APIService.testingInstance(defaults: defaults)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    return service
  }

  func testSingleSeasonDetailWaitsForGroupsAndSharesTheAccountSetting() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = try singleSeasonService()
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    try await stub.setDefaultSubscriptions([])
    let gate = SubscriptionSnapshotAsyncGate()
    await stub.setEpisodeGroupsGate(gate)
    let season = try makeSeason(number: 3)
    let media = MediaInfo(tmdb_id: 1234, title: "唯一一季", type: "电视剧", season_info: [season])
    let task = MediaPreloadTask(partialMedia: media, apiService: service)
    task.fullDetail = media
    task.start()
    defer { task.cancel() }
    try await waitUntil { task.isSeasonDataLoaded }
    let seasons = try XCTUnwrap(task.seasonViewModel)
    let settings = SystemViewModel(apiService: service)
    XCTAssertTrue(settings.simplifySingleSeason)
    XCTAssertEqual(seasons.detailSeasonPresentation(), .checking)
    let initial = MediaDetailView.subscriptionLabel(
      detail: media, presentation: .shelf, seasons: nil, simplifySingleSeason: settings.simplifySingleSeason,
      subscribed: false, resolving: true)
    let checking = MediaDetailView.subscriptionLabel(
      detail: media, presentation: seasons.detailSeasonPresentation(), seasons: seasons,
      simplifySingleSeason: settings.simplifySingleSeason, subscribed: false, resolving: false)
    XCTAssertEqual(initial, checking)
    XCTAssertTrue(checking.loading)
    XCTAssertTrue(seasons.hasSubscriptionSnapshot, "组目录不应阻塞订阅状态")
    await gate.open()
    try await waitUntil { seasons.detailSeasonPresentation() == .single(season) }
    let presentation = seasons.detailSeasonPresentation()
    let ready = MediaDetailView.subscriptionLabel(
      detail: media, presentation: presentation, seasons: seasons, simplifySingleSeason: settings.simplifySingleSeason,
      subscribed: false, resolving: false)
    XCTAssertEqual(ready.title, "洗版", "这一季已经全部入库")
    XCTAssertFalse(ready.loading)
    XCTAssertEqual(MediaDetailView.subscriptionLabel(
      detail: media, presentation: presentation, seasons: seasons, simplifySingleSeason: true,
      subscribed: false, resolving: false, contentEntryLoading: true), ready,
      "单季直接订阅不等第二页")
    XCTAssertEqual(MediaDetailView.headerSubscribeButtonTitle(
      isSubscribed: true, detail: media, seasonPresentation: presentation), "已订阅")
    XCTAssertEqual(MediaDetailView.headerSubscribeButtonTitle(
      isSubscribed: false, detail: media, seasonPresentation: presentation), "订阅")
    XCTAssertEqual(seasons.detailSeasonPresentation(episodeSeasons: [season, try makeSeason(number: 1)]), .shelf)
    XCTAssertEqual(seasons.detailSeasonPresentation(episodeSeasons: [try makeSeason(number: 1)]), .shelf)
    let detail = MediaDetailViewModel(detail: media, apiService: service)
    defer { detail.cancelForPop() }
    var changed = false
    let observer = detail.objectWillChange.first().sink { changed = true }
    settings.simplifySingleSeason = false
    XCTAssertTrue(changed, "切换偏好时已打开的详情重绘")
    observer.cancel()
    XCTAssertFalse(SystemViewModel(apiService: service).simplifySingleSeason)
    XCTAssertEqual(seasons.detailSeasonPresentation(), .shelf)
    let coldShelf = MediaDetailView.subscriptionLabel(
      detail: media, presentation: .shelf, seasons: nil, simplifySingleSeason: settings.simplifySingleSeason,
      subscribed: false, resolving: true)
    let readyShelf = MediaDetailView.subscriptionLabel(
      detail: media, presentation: seasons.detailSeasonPresentation(), seasons: seasons,
      simplifySingleSeason: settings.simplifySingleSeason, subscribed: false, resolving: false)
    XCTAssertEqual(coldShelf.title, "分季订阅")
    XCTAssertEqual(coldShelf.title, readyShelf.title)
    XCTAssertTrue(coldShelf.loading)
    XCTAssertFalse(readyShelf.loading)
    XCTAssertEqual(readyShelf.icon, AppSymbol.subscribe)
    let pendingShelf = MediaDetailView.subscriptionLabel(
      detail: media, presentation: .shelf, seasons: seasons, simplifySingleSeason: false,
      subscribed: false, resolving: false, contentEntryLoading: true)
    XCTAssertEqual(pendingShelf.title, readyShelf.title)
    XCTAssertTrue(pendingShelf.loading, "分季数据先到时仍要等第二页能接住焦点")
    XCTAssertFalse(MediaDetailView.subscriptionLabel(
      detail: MediaInfo(title: "电影", type: "电影"), presentation: .shelf, seasons: nil,
      simplifySingleSeason: false, subscribed: false, resolving: false, contentEntryLoading: true).loading)
    XCTAssertEqual(MediaDetailView.subscriptionLabel(
      detail: MediaInfo(title: "电影", type: "电影"), presentation: .shelf, seasons: nil,
      simplifySingleSeason: settings.simplifySingleSeason, subscribed: false, resolving: true).title, "订阅")
    settings.simplifySingleSeason = true
    XCTAssertEqual(seasons.detailSeasonPresentation(), .single(season))
    seasons.selectedGroupId = "alternate"
    XCTAssertEqual(seasons.detailSeasonPresentation(), .shelf)
  }

  func testHeaderOffersUpgradeOnlyForLibraryMovieAndFullyAvailableSingleSeason() async throws {
    func label(
      _ detail: MediaInfo, _ presentation: DetailSeasonPresentation = .shelf, seasons: SubscribeSeasonViewModel? = nil,
      subscribed: Bool = false, resolving: Bool = false, upgradesMovie: Bool = false
    ) -> MediaDetailView.SubscriptionLabel {
      MediaDetailView.subscriptionLabel(
        detail: detail, presentation: presentation, seasons: seasons, simplifySingleSeason: true,
        subscribed: subscribed, resolving: resolving, upgradesMovie: upgradesMovie)
    }
    let movie = MediaInfo(tmdb_id: 1, title: "电影", type: "电影")
    XCTAssertEqual(label(movie, upgradesMovie: true), .init(title: "洗版", icon: AppSymbol.bestVersion))
    XCTAssertEqual(label(movie), .init(title: "订阅", icon: AppSymbol.subscribe))
    XCTAssertEqual(
      label(movie, subscribed: true, upgradesMovie: true), .init(title: "已订阅", icon: AppSymbol.subscribed))
    XCTAssertEqual(
      label(movie, resolving: true, upgradesMovie: true), label(movie, resolving: true), "转圈时不提前换字")

    let season = try makeSeason(number: 1)
    let show = MediaInfo(tmdb_id: 55, title: "单季剧", type: "电视剧", season_info: [season])
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    try await stub.setDefaultSubscriptions([])
    let service = try singleSeasonService()
    let seasons = SubscribeSeasonViewModel(mediaInfo: show, apiService: service)
    let loaded = await seasons.checkSubscriptionStatus(forceRefresh: true)
    XCTAssertTrue(loaded)
    XCTAssertEqual(label(show, .single(season), seasons: seasons).title, "订阅", "入库状态没查到")
    seasons.isSeasonAvailabilityLoaded = true
    XCTAssertEqual(label(show, .single(season), seasons: seasons).title, "洗版")
    XCTAssertEqual(label(show, .single(season), seasons: seasons).icon, AppSymbol.bestVersion)
    XCTAssertEqual(label(show, seasons: seasons).title, "分季订阅", "多季剧不变")
    seasons.seasonsNotExisted = [1: 1]
    XCTAssertEqual(label(show, .single(season), seasons: seasons).title, "订阅", "只入库一部分还要追更")
  }

  func testSingleSeasonRequiresCompleteDefaultSeasonsAndSuccessfulEmptyGroups() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = try singleSeasonService()
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let season = try makeSeason(number: 1)
    let special = try makeSeason(number: 0)
    let invalid = try JSONDecoder().decode(TmdbSeason.self, from: Data("{}".utf8))
    func model(_ id: Int, _ seasons: [TmdbSeason], count: Int? = nil) -> SubscribeSeasonViewModel {
      SubscribeSeasonViewModel(mediaInfo: MediaInfo(
        tmdb_id: id, type: "电视剧", season_info: seasons,
        rawPayload: count.map { ["number_of_seasons": .int($0)] }), apiService: service)
    }
    for invalidSeasons in [[], [season, special], [season, season], [invalid], [try makeSeason(number: -1)]] {
      let vm = model(51, invalidSeasons)
      try await vm.loadEpisodeGroups()
      XCTAssertEqual(vm.detailSeasonPresentation(), .shelf)
    }
    let partial = model(51, [season], count: 2)
    try await partial.loadEpisodeGroups()
    XCTAssertEqual(partial.detailSeasonPresentation(), .shelf)
    let scoped = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 51, type: "电视剧", season: 1), apiService: service)
    try await stub.setDefaultSubscriptions([])
    await scoped.loadData()
    try await scoped.loadEpisodeGroups()
    XCTAssertEqual(scoped.detailSeasonPresentation(), .shelf)
    let page = MediaDetailViewModel(detail: scoped.mediaInfo, apiService: service)
    defer { page.cancelForPop() }
    func presentation() -> DetailSeasonPresentation {
      scoped.detailSeasonPresentation(
        episodeSeasons: page.episodeSeasons, awaitingFullSeasonList: page.awaitingFullSeasonList)
    }
    XCTAssertEqual(presentation(), .checking, "单季范围查询不能提前决定头部文案")
    page.episodeRowCannotReportSeasonDidChange(true, tmdbID: 51)
    XCTAssertEqual(presentation(), .shelf, "空季表或加载失败时应回到分季入口")
    page.episodeRowCannotReportSeasonDidChange(false, tmdbID: 51)
    XCTAssertEqual(presentation(), .checking)
    let all = try await MediaDetailEpisodeSeasons.fetch(media: scoped.mediaInfo, forceRefresh: false, apiService: service)
    page.receivedEpisodeSeasons(all, tmdbID: 52)
    XCTAssertNil(page.episodeSeasons)
    page.receivedEpisodeSeasons(all, tmdbID: 51)
    XCTAssertEqual(presentation().singleSeason?.season_number, 1)
    let withGroups = try JSONDecoder().decode(MediaInfo.self, from: Data(#"""
      {"tmdb_id":51,"type":"电视剧","season_info":[{"season_number":1}],"episode_groups":[{"id":"story"}]}
      """#.utf8))
    let conflict = SubscribeSeasonViewModel(mediaInfo: withGroups, apiService: service)
    try await conflict.loadEpisodeGroups()
    XCTAssertTrue(conflict.episodeGroupCatalog.hasNoGroups)
    XCTAssertEqual(conflict.detailSeasonPresentation(), .shelf)
    let mismatched = SubscribeSeasonViewModel(mediaInfo: MediaInfo(
      tmdb_id: 51, source: "themoviedb", media_id: "99", type: "电视剧", season_info: [season]), apiService: service)
    try await mismatched.loadEpisodeGroups()
    XCTAssertTrue(mismatched.episodeGroupCatalog.hasNoGroups)
    XCTAssertEqual(mismatched.detailSeasonPresentation(), .shelf)
    let specials = model(51, [special])
    try await specials.loadEpisodeGroups()
    XCTAssertEqual(specials.detailSeasonPresentation(), .single(special))
    await stub.setEpisodeGroupsResponse(#"[{"id":"empty","name":"空组","group_count":0,"episode_count":0}]"#)
    let grouped = model(52, [season])
    try await grouped.loadEpisodeGroups()
    XCTAssertEqual(grouped.detailSeasonPresentation(), .shelf)
    await stub.failEpisodeGroupRequests(1, status: 404)
    let failed = model(53, [season])
    try await failed.loadEpisodeGroups()
    XCTAssertTrue(failed.episodeGroupCatalog.hasLoadFailed)
    XCTAssertEqual(failed.detailSeasonPresentation(), .shelf)
    await stub.setEpisodeGroupsResponse("[]")
    failed.episodeGroupCatalog.retryLoad()
    try await failed.loadEpisodeGroups()
    XCTAssertEqual(failed.detailSeasonPresentation(), .single(season))
  }

  func testSingleSeasonActionRechecksIntentUsesActualSeasonAndFreezesCancellation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = try singleSeasonService()
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    try await stub.setDefaultSubscriptions([])
    let season = try makeSeason(number: 3)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let media = MediaInfo(tmdb_id: 1234, title: "第三季", type: "电视剧", season_info: [season])
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    try await model.loadEpisodeGroups()
    await model.loadData()
    let target = try XCTUnwrap(model.detailSeasonPresentation().singleSeason)
    let gate = SubscriptionSnapshotAsyncGate()
    try await stub.enqueueSubscriptions([], waitFor: gate)
    let first = try XCTUnwrap(model.startSeasonAction(season: target, isSubscribed: false) { true })
    XCTAssertNil(model.startSeasonAction(season: target, isSubscribed: false) { true })
    await gate.waitForWaiter()
    XCTAssertTrue(model.isSeasonSubscribing(3))
    XCTAssertTrue(model.isSeasonFullyAvailable(3))
    model.seasonsNotExisted = [3: 1]
    XCTAssertFalse(model.isSeasonFullyAvailable(3))
    await gate.open()
    await first.value
    let form = try XCTUnwrap(model.sheetSubscribe)
    XCTAssertEqual(form.season, 3)
    XCTAssertEqual(form.mediaid, "tmdb:1234")
    XCTAssertNil(form.episode_group)
    XCTAssertEqual(form.best_version_full, 1, "复查订阅期间更新的入库状态不改变按下时的全集洗版意图")
    XCTAssertFalse(model.isSeasonSubscribing(3))
    model.sheetSubscribe = nil
    let subscription = Subscribe(id: 92, name: "第三季", type: "电视剧", season: 3, tmdbid: 1234)
    try await stub.setDefaultSubscriptions([subscription])
    await model.startSeasonAction(season: target, isSubscribed: false) { true }?.value
    XCTAssertNil(model.sheetSubscribe)
    XCTAssertNil(model.showUnsubscribeConfirm, "按下订阅时状态已变，不能反向取消")
    XCTAssertTrue(model.isSeasonSubscribed(3))
    await model.startSeasonAction(season: target, isSubscribed: true) { true }?.value
    let confirmation = try XCTUnwrap(model.showUnsubscribeConfirm)
    XCTAssertEqual(confirmation.season, 3)
    XCTAssertEqual(confirmation.id, 92)
    try await stub.setDefaultSubscriptions([])
    await model.unsubscribeSeason(confirmation)
    XCTAssertNil(model.errorMessage)
    XCTAssertNil(model.showUnsubscribeConfirm)
    let deletes = await stub.deleteRequestCount()
    XCTAssertEqual(deletes, 0)
  }

  func testSingleSeasonLabelWaitsForSnapshotAndExplainsRetryAndTrialCancellation() throws {
    let service = try singleSeasonService()
    let season = try makeSeason(number: 1)
    let media = MediaInfo(tmdb_id: 55, title: "订阅", type: "电视剧", season_info: [season])
    let seasons = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    func label(_ presentation: DetailSeasonPresentation, resolving: Bool) -> MediaDetailView.SubscriptionLabel {
      MediaDetailView.subscriptionLabel(
        detail: media, presentation: presentation, seasons: seasons, simplifySingleSeason: true,
        subscribed: false, resolving: resolving)
    }
    let pending = label(.shelf, resolving: true)
    XCTAssertEqual(label(.checking, resolving: false), pending)
    XCTAssertEqual(label(.single(season), resolving: true), pending)
    let retry = label(.single(season), resolving: false)
    XCTAssertEqual(retry.title, "重试订阅状态")
    XCTAssertEqual(retry.icon, AppSymbol.retry)
    XCTAssertEqual(retry.value, "订阅状态加载失败")
    seasons.seasonSubscriptions = [1: .init(id: 91, season: 1, episodeGroup: nil, trialState: .cancelling)]
    let stopping = label(.single(season), resolving: false)
    XCTAssertEqual(stopping.title, "取消试看中")
    XCTAssertTrue(stopping.loading)
    let multi = label(.shelf, resolving: false)
    XCTAssertEqual(multi.title, "分季订阅")
    XCTAssertEqual(multi.icon, AppSymbol.subscribe)
  }

  func testLateSeasonActionCannotReplaceAnOpenPresentation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = try singleSeasonService()
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let first = try makeSeason(number: 1)
    let second = try makeSeason(number: 2)
    let media = MediaInfo(tmdb_id: 1234, title: "两季", type: "电视剧", season_info: [first, second])
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    let gate = SubscriptionSnapshotAsyncGate()
    try await stub.enqueueSubscriptions([], waitFor: gate)
    let later = try XCTUnwrap(model.startSeasonAction(season: second, isSubscribed: false) { true })
    await gate.waitForWaiter()
    model.prepareSubscription(seasonNumber: 1)
    XCTAssertEqual(model.sheetSubscribe?.season, 1)
    await gate.open()
    await later.value
    XCTAssertEqual(model.sheetSubscribe?.season, 1, "第二季刷新完成后不能覆盖第一季的表单")
    XCTAssertFalse(model.isSeasonSubscribing(2))
  }

  func testSingleSeasonLeavesHeroDuringRefreshAndCannotPresentALateSheet() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = try singleSeasonService()
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let season = try makeSeason(number: 2)
    let media = MediaInfo(tmdb_id: 1234, title: "移到集行", type: "电视剧", season_info: [season])
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    try await model.loadEpisodeGroups()
    let target = try XCTUnwrap(model.detailSeasonPresentation().singleSeason)
    let gate = SubscriptionSnapshotAsyncGate()
    try await stub.enqueueSubscriptions([], waitFor: gate)
    let pending = try XCTUnwrap(model.startSeasonAction(season: target, isSubscribed: false) { true })
    await gate.waitForWaiter()
    pending.cancel()
    await gate.open()
    await pending.value
    XCTAssertNil(model.sheetSubscribe)
    XCTAssertFalse(model.isSeasonSubscribing(2))
    try await stub.setDefaultSubscriptions([])
    await model.startSeasonAction(season: target, isSubscribed: nil) { true }?.value
    XCTAssertNil(model.sheetSubscribe, "只重试查询时不打开表单")
    XCTAssertTrue(model.hasSubscriptionSnapshot)
    await model.startSeasonAction(season: target, isSubscribed: false) { true }?.value
    XCTAssertEqual(model.sheetSubscribe?.season, 2, "回到按钮再次按下可以正常打开")
  }

  func testSimplifiedDetailPresentsSubscriptionAndReturnsFocusToHeroWithoutSeasonCards() async throws {
    try await checkSingleSeasonEntry(press: .ready)
  }

  func testExplicitSeasonEntryKeepsItsCardWhenEmptyGroupListArrives() async throws {
    try await checkSingleSeasonEntry(press: .checkingGroups)
  }

  func testPressBeforeDetailIsReadyDoesNotForceSeasonShelfOrOpenSubscription() async throws {
    try await checkSingleSeasonEntry(press: .beforeDetail)
  }

  private enum SubscriptionPress { case beforeDetail, checkingGroups, ready }

  private func checkSingleSeasonEntry(press timing: SubscriptionPress) async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = try singleSeasonService()
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    try await stub.setDefaultSubscriptions([])
    let season = try makeSeason(number: 1)
    let gate = SubscriptionSnapshotAsyncGate()
    if timing == .checkingGroups { await stub.setEpisodeGroupsGate(gate) }
    defer { Task { await gate.open() } }
    let media = MediaInfo(tmdb_id: 23, title: "单季订阅", type: "电视剧", season_info: [season])
    let entry = ImageNavigationEntry(route: .media(media))
    let coordinator = ImageNavigationCoordinator(
      apiService: service, initialEntry: entry, startsInitialMediaLoad: false)
    coordinator.setStackForeground(true)
    let task = MediaPreloadTask(partialMedia: media, apiService: service)
    func revealDetail() async throws {
      task.fullDetail = media
      task.isDetailReady = true
      task.start()
      try await waitUntil {
        task.isSeasonDataLoaded && (timing == .checkingGroups || task.seasonViewModel?.episodeGroupCatalog.hasNoGroups == true)
      }
    }
    if timing != .beforeDetail { try await revealDetail() }
    let probe = DetailButtonProbe()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: NavigationStack {
      MediaDetailContainerView(
        media: media, preloadTask: task, routeID: entry.id, imageLifecycle: coordinator.lifecycle(for: entry))
    }
    .buttonStyle(DetailPressStyle(probe: probe))
    .environmentObject(coordinator)
    .environmentObject(NotificationManager(manager: service.fixtureManager))
    .environmentObject(MediaActionHandler(apiService: service))
    .environmentObject(service)
    .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      task.cancel()
      coordinator.retire()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    defer { probe.press = nil }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    var pressedHero: (any UIFocusItem)?
    if timing == .beforeDetail {
      try await waitUntil(timeout: 3) { system.focusedItem != nil && probe.press != nil }
      pressedHero = try XCTUnwrap(system.focusedItem)
      XCTAssertNil(task.fullDetail)
      try XCTUnwrap(probe.press)()
      try await revealDetail()
    }
    let model = try XCTUnwrap(task.seasonViewModel)
    XCTAssertEqual(model.detailSeasonPresentation(), timing == .checkingGroups ? .checking : .single(season))
    // 此剧只有集行能横向滚动。它应该在 Hero 底部露出，不能隔着一行季卡或标题。
    func episodes(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.contentSize.width > window.bounds.width { return scroll }
      for child in view.subviews {
        if let row = episodes(in: child) { return row }
      }
      return nil
    }
    try await waitUntil(timeout: 3) {
      guard let row = episodes(in: window), system.focusedItem != nil, probe.press != nil else { return false }
      let top = row.convert(row.bounds, to: window).minY
      return top > window.bounds.midY && top < window.bounds.maxY
    }
    let hero = try XCTUnwrap(system.focusedItem)
    if timing == .beforeDetail {
      // 等待翻页动画的时间，排除先露出集行再执行先前按键的情况。
      try await Task.sleep(for: .milliseconds(550))
      let row = try XCTUnwrap(episodes(in: window))
      let top = row.convert(row.bounds, to: window).minY
      XCTAssertGreaterThan(top, window.bounds.midY)
      XCTAssertLessThan(top, window.bounds.maxY)
      XCTAssertTrue(system.focusedItem === pressedHero)
      XCTAssertNil(host.presentedViewController)
      XCTAssertNil(model.sheetSubscribe)
      return
    }
    let press = try XCTUnwrap(probe.press)
    press()
    if timing == .checkingGroups {
      await gate.open()
      try await waitUntil(timeout: 3) {
        guard let focused = system.focusedItem else { return false }
        return model.episodeGroupCatalog.hasNoGroups && focused !== hero && focused.frame.height > 200
      }
      let card = try XCTUnwrap(system.focusedItem)
      try await Task.sleep(for: .milliseconds(550))
      XCTAssertTrue(system.focusedItem === card)
      XCTAssertNil(host.presentedViewController)
      XCTAssertNil(model.sheetSubscribe)
      return
    }
    try await waitUntil(timeout: 3) {
      guard let sheet = host.presentedViewController, sheet.transitionCoordinator == nil,
        let item = system.focusedItem else { return false }
      return sheet.contains(item)
    }
    XCTAssertEqual(model.sheetSubscribe?.season, 1)
    model.sheetSubscribe = nil
    try await waitUntil(timeout: 3) { host.presentedViewController == nil && system.focusedItem === hero }
    let settings = SystemViewModel(apiService: service)
    settings.simplifySingleSeason = false
    try await waitUntil(timeout: 3) {
      guard let row = episodes(in: window) else { return false }
      return row.convert(row.bounds, to: window).minY > window.bounds.maxY
    }
    XCTAssertTrue(system.focusedItem === hero)
  }

  func testSuccessfulEmptyEpisodeGroupCatalogDoesNotRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SubscriptionSnapshotURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "no-episode-groups")

    let catalog = EpisodeGroupCatalog(apiService: service)
    XCTAssertFalse(catalog.hasOnlyDefaultOrder)
    try await catalog.load(tmdbID: 987_654, apiService: service)

    XCTAssertTrue(catalog.groups.isEmpty)
    XCTAssertTrue(catalog.hasOnlyDefaultOrder)
    let requests = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/media/groups/987654")
    XCTAssertEqual(requests, 1)

    await SubscriptionSnapshotURLProtocol.stub.setEpisodeGroupsResponse(
      #"[{"id":"empty","name":"空编排","group_count":1,"episode_count":0}]"#)
    let withEmptyGroup = EpisodeGroupCatalog(apiService: service)
    try await withEmptyGroup.load(tmdbID: 987_655, apiService: service)
    XCTAssertEqual(withEmptyGroup.groups.map(\.id), ["empty"])
    XCTAssertTrue(withEmptyGroup.hasOnlyDefaultOrder)
  }

  func testEpisodeGroupCatalogRetriesOnlyTemporaryFailures() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let stub = SubscriptionSnapshotURLProtocol.stub
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "episode-group-retry")
    for status in [404, 409, 422, 200, 408, 429, 500, 502] {
      await stub.reset()
      await stub.failEpisodeGroupRequests(1, status: status)
      await stub.setEpisodeGroupsResponse(#"[{"id":"story","name":"Story","group_count":2,"episode_count":10}]"#)
      let catalog = EpisodeGroupCatalog(apiService: service)
      try await catalog.load(tmdbID: status, apiService: service)
      let retries = [408, 429, 500, 502].contains(status)
      XCTAssertEqual(catalog.hasLoadFailed, !retries, "HTTP \(status)")
      XCTAssertEqual(catalog.groups.map(\.id), retries ? ["story"] : [])
      let calls = await stub.requestCount(path: "/api/v1/media/groups/\(status)")
      XCTAssertEqual(calls, retries ? 2 : 1)
    }
  }

  func testEpisodeGroupCatalogStopsAfterOneAutomaticRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.failEpisodeGroupRequests(3)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "episode-group-retry-limit")

    let catalog = EpisodeGroupCatalog(apiService: service)
    try await catalog.load(tmdbID: 987_654, apiService: service)

    XCTAssertTrue(catalog.groups.isEmpty)
    XCTAssertTrue(catalog.hasLoadFailed)
    let requests = await stub.requestCount(path: "/api/v1/media/groups/987654")
    XCTAssertEqual(requests, 2)
  }

  func testFailedEpisodeGroupCatalogShowsRetryAndRecoversManually() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.failEpisodeGroupRequests(2)
    await stub.setEpisodeGroupsResponse(#"[{"id":"group-a","name":"Story Arc","group_count":2,"episode_count":10}]"#)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "episode-group-manual-retry")

    let catalog = EpisodeGroupCatalog(apiService: service)
    let menu = EpisodeGroupMenu(catalog: catalog, selection: .constant(""))
    XCTAssertFalse(menu.isVisible)
    let session = service.sessionSnapshot()
    try await catalog.load(tmdbID: 987_654, apiService: service)
    XCTAssertTrue(catalog.hasLoadFailed)
    XCTAssertTrue(menu.isVisible, "连续失败后应显示重试入口")

    let failedKey = catalog.loadKey(session: session)
    catalog.retryLoad()
    XCTAssertFalse(catalog.hasLoadFailed)
    XCTAssertNotEqual(catalog.loadKey(session: session), failedKey, "手动重试必须让界面加载任务重新执行")
    try await catalog.load(tmdbID: 987_654, apiService: service)

    XCTAssertEqual(catalog.groups.map(\.id), ["group-a"])
    XCTAssertFalse(catalog.hasLoadFailed)
    XCTAssertTrue(menu.isVisible)
    let requests = await stub.requestCount(path: "/api/v1/media/groups/987654")
    XCTAssertEqual(requests, 3)
  }

  func testEpisodeBrowserCompletesPartialDefaultSeasonsEvenWithASeasonHint() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setUnfilteredSeasonsResponse(#"[{"season_number":2,"episode_count":12}]"#)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "partial-episode-seasons")
    let media = try JSONDecoder().decode(MediaInfo.self, from: Data("""
      {"tmdb_id":987654,"type":"电视剧","season":1,"number_of_seasons":2,
        "season_info":[{"season_number":0,"episode_count":1},{"season_number":1,"episode_count":8}]}
      """.utf8))
    let detail = MediaDetailEpisodeSeasons.selectable(try XCTUnwrap(media.season_info))
    XCTAssertTrue(MediaDetailEpisodeSeasons.needsLookup(detail, media: media))

    let seasons = try await MediaDetailEpisodeSeasons.fetch(
      media: media, forceRefresh: false, apiService: service
    )
    XCTAssertEqual(seasons.compactMap(\.season_number), [1, 2, 0])
    XCTAssertFalse(MediaDetailEpisodeSeasons.needsLookup(seasons, media: media))
    let scopedSeasons = try await service.getMediaSeasons(media: media)
    XCTAssertEqual(scopedSeasons.compactMap(\.season_number), [1])
  }

  func testEpisodeGroupCatalogDoesNotRetryAfterAccountSwitch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let persistenceSnapshot = APIServicePersistenceSnapshot.capture()
    defer { persistenceSnapshot.restore() }
    let service = APIService.testingInstance()

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setEpisodeGroupsGate(gate)
    await SubscriptionSnapshotURLProtocol.stub.failEpisodeGroupRequests(1)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-account-a", userId: 1)

    let catalog = EpisodeGroupCatalog(apiService: service)
    let loadTask = Task { @MainActor in try await catalog.load(tmdbID: 987_655, apiService: service) }
    await gate.waitForWaiter()

    configureSubscriptionSnapshotAccess(service, userName: "season-account-b", userId: 2)
    await gate.open()
    do {
      try await loadTask.value
      XCTFail("切换账号应取消旧目录请求")
    } catch is CancellationError {
      XCTAssertTrue(catalog.groups.isEmpty)
    }
    let requests = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/media/groups/987655")
    XCTAssertEqual(requests, 1)
  }

  func testSeasonAvailabilityUsesSuccessfulResponseAcrossSameAccountRenewal()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let persistenceSnapshot = APIServicePersistenceSnapshot.capture()
    defer { persistenceSnapshot.restore() }
    let service = APIService.testingInstance()

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-account", userId: 1)
    let originalUIIdentity = service.session.instanceID

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_657, title: "分季凭据刷新", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonsNotExisted = [1: 0]
    viewModel.isSeasonAvailabilityLoaded = true
    let loadTask = Task { @MainActor in await viewModel.checkSeasonsStatus() }
    await gate.waitForWaiter()

    let refreshedUser = subscriptionSnapshotToken(
      userName: "season-account",
      userId: 1,
      accessToken: "subscription-snapshot-token-refreshed"
    )
    service.replaceSessionForTesting(
      baseURL: service.baseURL,
      token: refreshedUser.access_token,
      currentUser: refreshedUser
    )
    XCTAssertEqual(service.session.instanceID, originalUIIdentity)
    await gate.open()
    await loadTask.value

    XCTAssertTrue(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertTrue(viewModel.seasonsNotExisted.isEmpty, "服务端已返回空的缺集列表，应替换原徽标")
    let calls = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/mediaserver/notexists")
    XCTAssertEqual(calls, 1)
  }

  func testSeasonAvailabilityRefreshKeepsExistingBadgeUntilReplacementSucceeds()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-refresh", userId: 1)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_662, title: "分季后台刷新", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonsNotExisted = [1: 2]
    viewModel.isSeasonAvailabilityLoaded = true

    let refreshTask = Task { @MainActor in await viewModel.checkSeasonsStatus() }
    await gate.waitForWaiter()

    XCTAssertTrue(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertEqual(viewModel.getStatusText(season: 1), "缺失")

    await gate.open()
    await refreshTask.value

    XCTAssertTrue(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertEqual(viewModel.getStatusText(season: 1), "已入库")
  }

  func testSeasonAvailabilityRefreshFailureKeepsExistingBadge() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityResponse(
      statusCode: 500,
      json: #"{"detail":"season availability failed"}"#
    )
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-refresh-error", userId: 1)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_663, title: "分季刷新失败", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonsNotExisted = [1: 1]
    viewModel.isSeasonAvailabilityLoaded = true

    await viewModel.checkSeasonsStatus()

    XCTAssertTrue(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertEqual(viewModel.seasonsNotExisted, [1: 1])
    XCTAssertEqual(viewModel.getStatusText(season: 1), "部分缺失")
  }

  func testSeasonAvailabilityRefreshClearsOldBadgeWhenAccountAlreadyChanged() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-old-account", userId: 1)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_664, title: "分季切号刷新", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonsNotExisted = [1: 2]
    viewModel.isSeasonAvailabilityLoaded = true

    configureSubscriptionSnapshotAccess(service, userName: "season-new-account", userId: 2)
    let refreshTask = Task { @MainActor in await viewModel.checkSeasonsStatus() }
    await gate.waitForWaiter()

    XCTAssertFalse(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertTrue(viewModel.seasonsNotExisted.isEmpty)

    await gate.open()
    await refreshTask.value
    XCTAssertTrue(viewModel.isSeasonAvailabilityLoaded)
  }

  func testSeasonLoadKeepsSuccessfulAvailabilityAcrossSameAccountRenewal()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-load-account", userId: 1)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(
        tmdb_id: 987_660,
        title: "完整分季凭据刷新",
        type: "电视剧",
        season_info: [try makeSeason(number: 0)]
      ),
      apiService: service
    )
    viewModel.seasonsNotExisted = [1: 0]
    viewModel.isSeasonAvailabilityLoaded = true
    let loadTask = Task { @MainActor in
      await viewModel.fetchSeasons()
    }
    await gate.waitForWaiter()

    let refreshedUser = subscriptionSnapshotToken(
      userName: "season-load-account",
      userId: 1,
      accessToken: "season-load-token-refreshed"
    )
    service.replaceSessionForTesting(
      baseURL: service.baseURL,
      token: refreshedUser.access_token,
      currentUser: refreshedUser
    )
    await gate.open()
    await loadTask.value

    XCTAssertTrue(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertTrue(viewModel.seasonsNotExisted.isEmpty, "服务端已返回空的缺集列表，应替换原徽标")
    let calls = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/mediaserver/notexists")
    XCTAssertEqual(calls, 1)
    XCTAssertFalse(viewModel.isLoading)
  }

  func testSeasonLoadClearsLoadedAvailabilityWhenAccountChanges() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "old-account", userId: 1)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(
        tmdb_id: 987_661,
        title: "分季切换账号",
        type: "电视剧",
        season_info: [try makeSeason(number: 0)]
      ),
      apiService: service
    )
    viewModel.seasonsNotExisted = [1: 0]
    viewModel.isSeasonAvailabilityLoaded = true
    let loadTask = Task { @MainActor in
      await viewModel.fetchSeasons()
    }
    await gate.waitForWaiter()

    let newUser = subscriptionSnapshotToken(
      userName: "new-account",
      userId: 2,
      accessToken: "new-account-token"
    )
    service.replaceSessionForTesting(
      baseURL: service.baseURL,
      token: newUser.access_token,
      currentUser: newUser
    )
    await gate.open()
    await loadTask.value

    XCTAssertFalse(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertTrue(viewModel.seasonsNotExisted.isEmpty)
    XCTAssertFalse(viewModel.isLoading)
  }

  private final class CardHost<Content: View>: UIHostingController<Content> {
    nonisolated deinit {}
    private(set) var appeared = false

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      appeared = true
    }
  }

  private func cardImage(in view: UIView) -> PageManagedImageView? {
    if let surface = view as? PageManagedImageView { return surface }
    for child in view.subviews {
      if let surface = cardImage(in: child) { return surface }
    }
    return nil
  }

  func testSeasonManagementClosesRemovedSeasonPreview() async throws {
    try await checkSeasonPreview(response: #"[{"season_number":1}]"#, expected: [1])
  }

  func testSeasonManagementClosesPreviewOnEmptyOrFailedCatalog() async throws {
    try await checkSeasonPreview(response: "[]", expected: [])
    try await checkSeasonPreview(response: "{}", status: 429, expected: nil)
  }

  func testSeasonManagementKeepsPreviewWhenSameSeasonMovesAndMetadataChanges() async throws {
    for group in [nil, "alternate"] {
      try await checkSeasonPreview(
        response: #"[{"season_number":1},{"season_number":2,"name":"新名称","overview":"第一行\n第二行\n第三行\n第四行"}]"#,
        expected: [1, 2], group: group, subscribe: true)
    }
  }

  func testSeasonManagementDoesNotRetargetPreviewWhenSeasonNumbersRepeat() async throws {
    let other = try JSONDecoder().decode(TmdbSeason.self, from: Data(#"{"season_number":2,"name":"另一季"}"#.utf8))
    try await checkSeasonPreview(
      initial: [try makeSeason(number: 2), other],
      response: #"[{"season_number":2,"name":"另一季"}]"#, expected: [2])
    try await checkSeasonPreview(
      response: #"[{"season_number":2,"name":"上篇"},{"season_number":2,"name":"下篇"}]"#, expected: [2, 2])
  }

  private func checkSeasonPreview(
    initial: [TmdbSeason]? = nil, response: String, status: Int = 200, expected: [Int]?,
    group: String? = nil, subscribe: Bool = false
  ) async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    try await stub.setDefaultSubscriptions([])
    let seasons = try initial ?? [makeSeason(number: 2)]
    let model = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_668, title: "更新季目录", type: "电视剧", season_info: seasons),
      initialEpisodeGroup: group, apiService: service)
    if let group {
      await stub.setGroupSeasons(groupId: group, seasonNumber: 2)
      try await model.episodeGroupCatalog.loadSeasons(groupID: group, apiService: service)
      service.sessionScope.groupSeasonsCache.invalidateAll()
      await stub.setGroupSeasons(groupId: group, json: response, waitFor: gate)
    } else {
      await stub.setUnfilteredSeasonsResponse(response, status: status, waitFor: gate)
    }
    let beforeLoad = try XCTUnwrap(model.seasonInfos.first)
    XCTAssertTrue(model.isAwaitingSeasonData)
    XCTAssertFalse(model.showsLoadingState)
    XCTAssertNil(SubscribeSeasonContentView(viewModel: model).seasonPanel(for: beforeLoad).action)
    let load = Task { await model.loadSeasonManagementData() }
    defer { Task { await gate.open() } }
    await gate.waitForWaiter()
    XCTAssertTrue(model.isLoading)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousWindow = scene.windows.first(where: \.isKeyWindow)
    let window = CardFocusWindow(windowScene: scene)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    let preview = try XCTUnwrap(SubscribeSeasonContentView(viewModel: model).seasonCards(model.seasonInfos[...]).first)
    XCTAssertEqual(preview.season.season_number, 2)
    let probe = DetailButtonProbe()
    defer { probe.press = nil }
    let host = CardHost(rootView:
      SubscribeSeasonContentView(viewModel: model, layout: .grid(coordinator.rootLifecycle), loadsImages: false,
        hostsSubscriptionActions: false, selectedSeasonDetail: preview,
        decorateSeasonSheetForTesting: { sheet in
          AnyView(sheet.buttonStyle(FocusedButtonTrigger { probe.press = $0 }))
        })
        .environment(\.pageImageLifecycle, coordinator.rootLifecycle)
        .environmentObject(NotificationManager(manager: service.fixtureManager))
        .environmentObject(coordinator)
        .environmentObject(service))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousWindow?.makeKey()
      coordinator.retire()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitUntil(timeout: 10) {
      guard host.appeared, let sheet = host.presentedViewController, let item = focus.focusedItem else { return false }
      return sheet.transitionCoordinator == nil && sheet.contains(item)
    }
    let originalSheet = try XCTUnwrap(host.presentedViewController)
    func readingView(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView { return scroll }
      for child in view.subviews {
        if let scroll = readingView(in: child) { return scroll }
      }
      return nil
    }
    let reading = try XCTUnwrap(readingView(in: originalSheet.view))
    func buttons(in container: any UIFocusItemContainer) -> [any UIFocusItem] {
      container.focusItems(in: container.coordinateSpace.bounds).flatMap { item -> [any UIFocusItem] in
        if let nested = item.focusItemContainer { return buttons(in: nested) }
        return item.canBecomeFocused && !reading.contains(item) ? [item] : []
      }
    }
    let container = try XCTUnwrap(originalSheet.view.focusItemContainer)
    let placeholderHeight = reading.contentSize.height
    XCTAssertGreaterThan(placeholderHeight, 0)
    XCTAssertTrue(buttons(in: container).isEmpty)
    XCTAssertNil(probe.press)
    await gate.open()
    await load.value
    XCTAssertEqual(model.hasSeasonLoadError, expected == nil)
    if let expected { XCTAssertEqual(model.seasonInfos.compactMap(\.season_number), expected) }
    if subscribe {
      // 正文从一行占位变成多行简介。检查原面板的实际布局和获焦按钮，再按下它。
      try await waitUntil(timeout: 3) {
        reading.contentSize.height > placeholderHeight + 50 && buttons(in: container).count == 1
      }
      let button = try XCTUnwrap(buttons(in: container).first)
      window.focus(button)
      try await waitUntil(timeout: 3) { focus.focusedItem === button && probe.press != nil }
      XCTAssertTrue(host.presentedViewController === originalSheet)
      XCTAssertFalse(originalSheet.isBeingDismissed)
      XCTAssertNil(model.sheetSubscribe)
      try XCTUnwrap(probe.press)()
      try await waitUntil(timeout: 3) { host.presentedViewController == nil && model.sheetSubscribe != nil }
      let draft = try XCTUnwrap(model.sheetSubscribe)
      XCTAssertEqual(draft.tmdbid, 987_668)
      XCTAssertEqual(draft.season, 2)
      XCTAssertEqual(draft.episode_group, group)
    } else {
      XCTAssertNil(preview.current(in: model))
      try await waitUntil(timeout: 3) { host.presentedViewController == nil }
      XCTAssertNil(model.sheetSubscribe)
    }
    XCTAssertNil(model.showUnsubscribeConfirm)
  }

  func testGroupSwitchUsesSelectedEpisodeStillOnFirstLayout() async throws {
    let preferences = try cardImagePreferences(.disabled)
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let media = MediaInfo(tmdb_id: 987_667, title: "同季号不同剧照", type: "电视剧")
    let model = SubscribeSeasonViewModel(mediaInfo: media, initialEpisodeGroup: "a", apiService: service)
    let processor = DownsamplingImageProcessor(size: EpisodeCardLayout.stillSize)
    let cache = KingfisherManager.shared.cache
    var keys: [String: String] = [:]
    var pageKeys: [String: String] = [:]
    defer {
      for key in keys.values { cache.removeImage(forKey: key, processorIdentifier: processor.identifier) }
    }
    for (index, group) in ["a", "b"].enumerated() {
      await stub.setGroupSeasons(groupId: group, seasonNumber: 1)
      try await model.episodeGroupCatalog.loadSeasons(groupID: group, apiService: service)
      let path = "/\(UUID()).jpg"
      let endpoint = try service.tmdbEpisodesEndpoint(tmdbID: 987_667, season: 1, episodeGroup: group)
      service.sessionScope.tmdbEpisodesCache.replace(
        [TmdbEpisode(id: index + 10, episodeNumber: 1, stillPath: path)], for: endpoint)
      let url = try XCTUnwrap(service.getSeasonPosterURL(posterPath: path, mediaPosterPath: nil))
      let key = service.imageSource(for: url).cacheKey
      let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 36)).image { context in
        (index == 0 ? UIColor.blue : UIColor.red).setFill()
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
      }
      keys[group] = key
      pageKeys[group] = PageManagedImageView.slotKey(
        url: url, processor: processor, role: .content, retention: .episodeShelf,
        fadeDuration: 0.25, scaleFactor: nil, apiService: service)
      try await cache.store(image, forKey: key, processorIdentifier: processor.identifier)
      try await cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false)
      XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor.identifier), .disk)
    }
    XCTAssertNil(service.cachedTmdbEpisodes(tmdbID: 987_667, season: 1))
    let navigation = ImageNavigationCoordinator(apiService: service, removedLifecycleRetention: .milliseconds(1))
    navigation.setStackForeground(true)
    let entry = navigation.push(SubscribeSeasonRequest(mediaInfo: media, initialSeason: 1, initialEpisodeGroup: "a"))
    let page = navigation.lifecycle(for: entry)
    defer { navigation.retire() }
    let host = CardHost(rootView: MediaDetailEpisodesView(
      media: media, tmdbID: 987_667, subscriptionSeasons: model, playback: nil,
      allowsRequests: true, isContentVisible: true, showsHeader: true, onExpand: { _ in })
      .defaultAppStorage(preferences)
      .environment(\.pageImageLifecycle, page)
      .environmentObject(service)
      .environmentObject(NotificationManager(manager: service.fixtureManager)))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    try await waitUntil(timeout: 15) { host.appeared && self.cardImage(in: window)?.image != nil }
    let first = try XCTUnwrap(cardImage(in: window)?.image)
    model.selectedGroupId = "b"
    try await waitUntil {
      guard let image = self.cardImage(in: window)?.image else { return false }
      return image !== first
    }
    let stills = ["a": first, "b": try XCTUnwrap(cardImage(in: window)?.image)]
    for key in keys.values {
      XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor.identifier), .disk)
    }
    for group in ["a", "b", "a"] {
      model.selectedGroupId = group
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      let surface = try XCTUnwrap(cardImage(in: window))
      XCTAssertTrue(surface.image === stills[group], "首帧不能是灰底或上一组的剧照")
      XCTAssertEqual(surface.lastInstallFadeDuration, 0)
    }
    for (group, key) in pageKeys {
      XCTAssertTrue(page.episodeShelfImage(for: key) === stills[group])
    }
    navigation.path.removeLast()
    for key in pageKeys.values { XCTAssertNil(page.episodeShelfImage(for: key)) }
    try await waitUntil { page.phase == .released }
    XCTAssertNil(cardImage(in: window)?.image)
    for key in pageKeys.values { XCTAssertNil(page.episodeShelfImage(for: key)) }
    for key in keys.values {
      XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor.identifier), .disk)
    }
  }

  func testReturnToDefaultGroupUsesUpdatedResumeSeasonOnFirstLayout() async throws {
    try await checkResumeOnReturnToDefaultGroup(season: 2, episode: 1)
  }

  func testReturnToDefaultGroupUsesUpdatedResumePageOnFirstLayout() async throws {
    try await checkResumeOnReturnToDefaultGroup(season: 1, episode: 21)
  }

  private func checkResumeOnReturnToDefaultGroup(season: Int, episode: Int) async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let group = "alternate"
    let tmdbID = 987_669
    let seasons = try [makeSeason(number: 1), makeSeason(number: 2)]
    let media = MediaInfo(tmdb_id: tmdbID, title: "续播位置变更", type: "电视剧", season_info: seasons)
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    await stub.setGroupSeasons(groupId: group, seasonNumber: 1)
    try await model.episodeGroupCatalog.loadSeasons(groupID: group, apiService: service)

    let cache = KingfisherManager.shared.cache
    let processor = DownsamplingImageProcessor(size: EpisodeCardLayout.stillSize)
    var keys: [String] = []
    defer {
      for key in keys { cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false) }
    }
    func still(_ color: UIColor) async throws -> (path: String, image: UIImage) {
      let path = "/\(UUID()).jpg"
      let url = try XCTUnwrap(service.getSeasonPosterURL(posterPath: path, mediaPosterPath: nil))
      let key = service.imageSource(for: url).cacheKey
      let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 36)).image { context in
        color.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
      }
      keys.append(key)
      try await cache.store(image, forKey: key, processorIdentifier: processor.identifier, toDisk: false)
      return (path, image)
    }
    let alternate = try await still(.blue)
    let old = try await still(.red)
    let secondPage = try await still(.green)
    let secondSeason = try await still(.yellow)
    let expected = season == 2 ? secondSeason.image : secondPage.image
    func install(_ episodes: [TmdbEpisode], season: Int, group: String? = nil) throws {
      let key = try service.tmdbEpisodesEndpoint(tmdbID: tmdbID, season: season, episodeGroup: group)
      service.sessionScope.tmdbEpisodesCache.replace(episodes, for: key)
    }
    try install([TmdbEpisode(id: 301, episodeNumber: 1, stillPath: alternate.path)], season: 1, group: group)
    // 27 集才会分两页。第 21 集为第二页首集，错误地回到第一页也有图可显示。
    try install((1...27).map { number in
      TmdbEpisode(id: 100 + number, episodeNumber: number, stillPath: number == 21 ? secondPage.path : old.path)
    }, season: 1)
    try install([TmdbEpisode(id: 201, episodeNumber: 1, stillPath: secondSeason.path)], season: 2)

    var reportedSeason: Int?
    let notifications = NotificationManager(manager: service.fixtureManager)
    func shelf(_ hint: EpisodeRowHint) -> some View {
      MediaDetailEpisodesView(
        media: media, tmdbID: tmdbID, subscriptionSeasons: model, playback: nil,
        rowHint: hint, defaultSeasons: seasons, allowsRequests: true, isContentVisible: true,
        showsHeader: true, onExpand: { _ in }, onSeasonChange: { reportedSeason = $0 })
        .environmentObject(service)
        .environmentObject(notifications)
    }
    let host = CardHost(rootView: shelf(EpisodeRowHint(season: 1, episodeNumber: 1)))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousWindow?.makeKey()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitUntil(timeout: 5) {
      host.appeared && reportedSeason == 1 && self.cardImage(in: window)?.image === old.image
    }
    model.selectedGroupId = group
    try await waitUntil(timeout: 5) {
      reportedSeason == nil && focus.focusedItem != nil && self.cardImage(in: window)?.image === alternate.image
    }
    // 用户在浏览自定义组时，外层传入新的续播位置。此时本行应继续停在原卡。
    let focusedCard = try XCTUnwrap(focus.focusedItem)
    host.rootView = shelf(EpisodeRowHint(season: season, episodeNumber: episode))
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    XCTAssertTrue(focus.focusedItem === focusedCard)
    XCTAssertTrue(cardImage(in: window)?.image === alternate.image)

    model.selectedGroupId = ""
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    let surface = try XCTUnwrap(cardImage(in: window))
    XCTAssertTrue(surface.image === expected, "切回默认组的首帧应是新续播位置，不能先显示旧位置或灰底")
    XCTAssertEqual(surface.lastInstallFadeDuration, 0)
    try await waitUntil { reportedSeason == season }
    XCTAssertTrue(cardImage(in: window)?.image === expected)
  }

  func testGroupSwitchDisplaysSharedPosterWhileAvailabilityIsPending() async throws {
    try await checkGroupSwitchWithSharedPoster(mode: .disabled)
  }

  func testOptimizedGroupSwitchKeepsActiveSharedPosterWithoutCachingIt() async throws {
    try await checkGroupSwitchWithSharedPoster(mode: .enabled)
  }

  private func checkGroupSwitchWithSharedPoster(mode: MemoryOptimizationMode) async throws {
    let preferences = try cardImagePreferences(mode)
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setEpisodeGroupsResponse(
      #"[{"id":"a","name":"A","group_count":1,"episode_count":8},{"id":"b","name":"B","group_count":1,"episode_count":8}]"#)
    for group in ["a", "b"] { await stub.setGroupSeasons(groupId: group, seasonNumber: 1) }
    try await stub.setDefaultSubscriptions([])
    let media = MediaInfo(
      tmdb_id: 987_666, title: "切换剧集组", type: "电视剧", poster_path: "/\(UUID()).jpg")
    let model = SubscribeSeasonViewModel(mediaInfo: media, initialEpisodeGroup: "a", apiService: service)
    try await model.loadEpisodeGroups()
    await model.loadData()
    try await model.episodeGroupCatalog.loadSeasons(groupID: "b", apiService: service)
    XCTAssertEqual(model.getStatusText(season: 1), "已入库")
    let url = try XCTUnwrap(service.getSeasonPosterURL(posterPath: nil, mediaPosterPath: media.poster_path))
    let key = service.imageSource(for: url).cacheKey
    let processor = MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
    let cache = KingfisherManager.shared.cache
    let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 48)).image { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 32, height: 48))
    }
    try await cache.store(image, forKey: key, processorIdentifier: processor.identifier)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor.identifier) }
    try await cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false)

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    let host = CardHost(rootView:
      SubscribeSeasonContentView(viewModel: model, title: "分季订阅", hostsSubscriptionActions: false)
        .defaultAppStorage(preferences)
        .environment(\.pageImageLifecycle, coordinator.rootLifecycle)
        .environmentObject(coordinator)
        .environmentObject(service))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousWindow?.makeKey()
      coordinator.retire()
    }
    try await waitUntil(timeout: 15) { host.appeared && self.cardImage(in: window)?.image != nil }
    let first = try XCTUnwrap(cardImage(in: window)?.image)
    XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor.identifier), .disk)
    func assertPosterOnNextLayout() throws {
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      let surface = try XCTUnwrap(cardImage(in: window))
      XCTAssertTrue(surface.image === first, "目标组已有季表和海报，第一帧就应复用原图")
      XCTAssertEqual(surface.lastInstallFadeDuration, 0)
    }
    for group in ["b", "a"] {
      let gate = SubscriptionSnapshotAsyncGate()
      await stub.setSeasonAvailabilityGate(gate)
      defer { Task { await gate.open() } }
      model.selectedGroupId = group
      XCTAssertNil(model.getStatusText(season: 1), "同号的季不能沿用上一组的入库状态")
      let preview = try XCTUnwrap(model.seasonInfos.first)
      XCTAssertTrue(model.isAwaitingSeasonData)
      XCTAssertFalse(model.showsLoadingState)
      XCTAssertNil(SubscribeSeasonContentView(viewModel: model).seasonPanel(for: preview).action)
      try assertPosterOnNextLayout()
      let reading = expectation(description: "正在核对 \(group) 组的入库状态")
      Task {
        await gate.waitForWaiter()
        reading.fulfill()
      }
      await fulfillment(of: [reading], timeout: 3)
      XCTAssertFalse(model.showsLoadingState)
      XCTAssertTrue(model.isLoading)
      let season = try XCTUnwrap(model.seasonInfos.first)
      XCTAssertNil(SubscribeSeasonContentView(viewModel: model).seasonPanel(for: season).action)
      try assertPosterOnNextLayout()
      await gate.open()
      try await waitUntil { model.isSeasonAvailabilityLoaded && !model.isLoading }
      XCTAssertFalse(model.isAwaitingSeasonData)
      XCTAssertEqual(SubscribeSeasonContentView(viewModel: model).seasonPanel(for: season).action, .subscribe)
    }
    let count = await stub.requestCount(path: "/api/v1/media/group/seasons/a")
    XCTAssertEqual(count, 1)
    // 一轮界面更新内切回原组，组名看起来没变，清掉的入库状态仍须重新核对。
    model.selectedGroupId = "b"
    model.selectedGroupId = "a"
    XCTAssertTrue(model.isAwaitingSeasonData)
    try assertPosterOnNextLayout()
    try await waitUntil { !model.isAwaitingSeasonData && model.isSeasonAvailabilityLoaded }
    XCTAssertEqual(model.getStatusText(season: 1), "已入库")
  }

  func testGroupRefreshStopsOffscreenAndResumesSameSelectionOnReentry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    try await stub.setDefaultSubscriptions([])
    let gate = SubscriptionSnapshotAsyncGate()
    defer { Task { await gate.open() } }
    await stub.setGroupSeasons(groupId: "held", seasonNumber: 2, waitFor: gate)
    let media = MediaInfo(tmdb_id: 987_669, title: "重入分季", type: "电视剧", season_info: [try makeSeason(number: 1)])
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    await model.loadData()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    func page(_ visible: Bool) -> some View {
      Group {
        if visible {
          SubscribeSeasonContentView(viewModel: model, loadsImages: false, hostsSubscriptionActions: false)
        } else {
          Color.clear
        }
      }
      .environmentObject(coordinator)
      .environmentObject(service)
    }
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let host = CardHost(rootView: page(true))
    window.rootViewController = host
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
      coordinator.retire()
    }
    try await waitUntil(timeout: 10) { host.appeared }
    XCTAssertFalse(model.isAwaitingSeasonData)
    model.selectedGroupId = "held"
    let started = expectation(description: "切组请求已进入季目录")
    Task { await gate.waitForWaiter(); started.fulfill() }
    await fulfillment(of: [started], timeout: 3)
    XCTAssertTrue(model.isLoading)
    host.rootView = page(false)
    try await waitUntil(timeout: 3) { !model.isLoading }
    XCTAssertTrue(model.isAwaitingSeasonData)
    XCTAssertTrue(model.showsLoadingState)
    XCTAssertFalse(model.hasSeasonLoadError)
    await gate.open()
    host.rootView = page(true)
    try await waitUntil(timeout: 3) { !model.isAwaitingSeasonData }
    XCTAssertEqual(model.seasonInfos.map(\.season_number), [2])
    XCTAssertTrue(model.isSeasonAvailabilityLoaded)
    let reads = await stub.requestCount(path: "/api/v1/mediaserver/notexists")
    XCTAssertEqual(reads, 2, "初始加载和重入各核对一次，离页后不得继续核对")
  }

  func testGroupPickerKeepsSeasonAtTopDuringAndAfterEmptyGroupLoad() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setEpisodeGroupsResponse(#"[{"id":"empty","name":"空组","group_count":0,"episode_count":0}]"#)
    await stub.setUnfilteredSeasonsResponse(#"[{"season_number":1,"episode_count":8}]"#)
    await stub.setEmptyGroupSeasons(groupId: "empty")
    try await stub.setDefaultSubscriptions([])
    let media = MediaInfo(tmdb_id: 987_663, title: "切换剧集组", type: "电视剧")
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    func layout() -> DetailContentLayout {
      DetailContentLayout(
        rows: ["season", "episodes"], seasonUnavailable: !model.seasonShelfHasFocusTarget(showsHeader: true))
    }
    XCTAssertEqual(layout().firstVisibleRow, "episodes")
    try await model.loadEpisodeGroups()
    XCTAssertTrue(model.showsLoadingState)
    XCTAssertEqual(layout().firstVisibleRow, "season")
    XCTAssertFalse(model.seasonShelfHasFocusTarget(showsHeader: false))

    await model.loadData()
    XCTAssertFalse(model.seasonInfos.isEmpty)
    let loaded = layout()
    model.selectedGroupId = "empty"
    await model.fetchSeasons()
    XCTAssertFalse(model.showsLoadingState)
    XCTAssertFalse(model.hasSeasonLoadError)
    XCTAssertTrue(model.seasonInfos.isEmpty)
    XCTAssertFalse(model.seasonShelfHasFocusTarget(showsHeader: false))
    XCTAssertEqual(layout().firstVisibleRow, "season")
    XCTAssertNil(layout().realignment(from: loaded, focusedRow: "season"))

    model.selectedGroupId = ""
    await model.fetchSeasons()
    model.selectedGroupId = "empty"
    XCTAssertEqual(model.episodeGroupCatalog.seasonsByGroup["empty"]?.count, 0)
    XCTAssertTrue(model.showsLoadingState, "曾经为空的编排需要重查，不能先显示空态")
    await stub.setGroupSeasons(groupId: "empty", seasonNumber: 3)
    await model.fetchSeasons()
    XCTAssertFalse(model.isAwaitingSeasonData)
    XCTAssertEqual(model.seasonInfos.map(\.season_number), [3])
  }

  func testEpisodeGroupSeasonReadRecoversAfterCachedEmptyResult() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setEmptyGroupSeasons(groupId: "group-retry")

    let initial = try await service.getGroupSeasons(groupId: "group-retry")
    XCTAssertTrue(initial.isEmpty)
    let initialRequests = await stub.requestCount(path: "/api/v1/media/group/seasons/group-retry")
    XCTAssertEqual(initialRequests, 1, "空结果按 Web 原样返回，不在同一次读取里重查")

    await stub.setGroupSeasons(groupId: "group-retry", seasonNumber: 2)
    let retried = try await service.getGroupSeasons(groupId: "group-retry")
    let updated = try await service.getGroupSeasons(groupId: "group-retry")
    XCTAssertEqual(retried.compactMap(\.season_number), [2])
    XCTAssertEqual(updated.compactMap(\.season_number), [2])
    let requests = await stub.requestCount(path: "/api/v1/media/group/seasons/group-retry")
    XCTAssertEqual(requests, 2)
  }

  func testSeasonPageKeepsReadFailureUntilRetrySucceeds() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setUnfilteredSeasonsResponse("{}", status: 429)
    let media = MediaInfo(tmdb_id: 987_663, title: "分季重试", type: "电视剧")
    let model = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    await model.loadSeasonManagementData()
    XCTAssertEqual(model.seasonLoadError, "请求过于频繁，请稍后再试")
    XCTAssertNil(model.errorMessage, "整页错误不再重复弹出通知")
    await stub.setUnfilteredSeasonsResponse("[]")
    try await stub.setDefaultSubscriptions([])
    await model.retryLoadData()
    XCTAssertFalse(model.hasSeasonLoadError)
  }

  func testStandaloneSeasonPageShowsLoadingBeforeTheFirstLoadStarts() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setUnfilteredSeasonsResponse("[]")
    try await stub.setDefaultSubscriptions([])
    let media = MediaInfo(tmdb_id: 987_663, title: "分季首帧", type: "电视剧")

    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertTrue(viewModel.showsLoadingState, "加载任务还没跑时不能先显示「未查询到季集信息」")

    await viewModel.loadSeasonManagementData()
    XCTAssertTrue(viewModel.seasonInfos.isEmpty)
    XCTAssertFalse(viewModel.showsLoadingState, "确实查不到季信息时才显示空状态")
  }

  func testSeasonManagementDoesNotRetryEmptyButRecoversOnReentry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setUnfilteredSeasonsResponse("[]")
    try await stub.setDefaultSubscriptions([])
    let media = MediaInfo(tmdb_id: 987_658, title: "分季订阅", type: "电视剧")

    let firstVisit = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    await firstVisit.loadSeasonManagementData()

    XCTAssertTrue(firstVisit.seasonInfos.isEmpty)
    XCTAssertFalse(firstVisit.hasSeasonLoadError)
    XCTAssertFalse(firstVisit.isLoading)
    let firstVisitRequests = await stub.requestCount(path: "/api/v1/media/seasons")
    XCTAssertEqual(firstVisitRequests, 1)

    await stub.setUnfilteredSeasonsResponse(#"[{"season_number":2,"episode_count":12}]"#)
    let secondVisit = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    await secondVisit.loadSeasonManagementData()

    XCTAssertEqual(secondVisit.seasonInfos.compactMap(\.season_number), [2])
    XCTAssertEqual(secondVisit.defaultSeasonInfos.compactMap(\.episode_count), [12])
    XCTAssertFalse(secondVisit.hasSeasonLoadError)
    let secondVisitRequests = await stub.requestCount(path: "/api/v1/media/seasons")
    XCTAssertEqual(secondVisitRequests, 2)
  }

  func testSubscriptionRecoveryUpdatesEpisodeBrowsersSharedSeasonList() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    await stub.setEmptyGroupSeasons(groupId: "group-a")
    try await stub.setDefaultSubscriptions([])
    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_658, title: "剧集组切换", type: "电视剧"),
      apiService: service
    )

    viewModel.selectedGroupId = "group-a"
    let episodeCatalog = viewModel.episodeGroupCatalog
    try await episodeCatalog.loadSeasons(groupID: "group-a", apiService: service)
    XCTAssertEqual(episodeCatalog.seasonsByGroup["group-a"], [])
    await stub.setGroupSeasons(groupId: "group-a", seasonNumber: 2)
    await viewModel.fetchSeasons()

    XCTAssertEqual(viewModel.seasonInfos.compactMap(\.season_number), [2])
    XCTAssertEqual(episodeCatalog.seasonsByGroup["group-a"]?.compactMap(\.season_number), [2])
    XCTAssertFalse(viewModel.hasSeasonLoadError)
    let requests = await stub.requestCount(path: "/api/v1/media/group/seasons/group-a")
    XCTAssertEqual(requests, 2)
  }

  func testSharedEpisodeSeasonsKeepSingleRequestAcrossSameAccountRenewal() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "season-account", userId: 1)

    let stub = SubscriptionSnapshotURLProtocol.stub
    await stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    let groupID = "group-session-refresh"
    await stub.setGroupSeasons(groupId: groupID, seasonNumber: 1, waitFor: gate)
    let catalog = EpisodeGroupCatalog(apiService: service)
    let originalSession = service.sessionSnapshot()
    let interrupted = Task { try await catalog.loadSeasons(groupID: groupID, apiService: service) }
    await gate.waitForWaiter()

    let refreshedUser = subscriptionSnapshotToken(
      userName: "season-account", userId: 1, accessToken: "season-refreshed"
    )
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: refreshedUser.access_token, currentUser: refreshedUser
    )
    XCTAssertEqual(service.sessionSnapshot(), catalog.owner)
    XCTAssertEqual(service.sessionSnapshot(), originalSession)
    await stub.setGroupSeasons(groupId: groupID, seasonNumber: 2)
    let second = Task { try await catalog.loadSeasons(groupID: groupID, apiService: service) }
    await gate.open()
    try await interrupted.value
    try await second.value
    XCTAssertEqual(catalog.seasonsByGroup[groupID]?.compactMap(\.season_number), [1])
    let calls = await stub.requestCount(path: "/api/v1/media/group/seasons/\(groupID)")
    XCTAssertEqual(calls, 1)
  }

  func testChangingEpisodeGroupPreventsOlderSeasonLoadFromOverwritingNewSelection()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleGate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setGroupSeasons(
      groupId: "group-a",
      seasonNumber: 1,
      waitFor: staleGate
    )
    await SubscriptionSnapshotURLProtocol.stub.setGroupSeasons(
      groupId: "group-b",
      seasonNumber: 2
    )
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_658, title: "剧集组切换", type: "电视剧"),
      apiService: service
    )
    viewModel.selectedGroupId = "group-a"
    let staleLoad = Task { @MainActor in
      await viewModel.fetchSeasons()
    }
    await staleGate.waitForWaiter()

    viewModel.selectedGroupId = "group-b"
    await viewModel.fetchSeasons()

    let availabilityCountAfterCurrentLoad =
      await SubscriptionSnapshotURLProtocol.stub.requestCount(
        path: "/api/v1/mediaserver/notexists"
      )
    XCTAssertEqual(viewModel.seasonInfos.map(\.season_number), [2])
    XCTAssertEqual(availabilityCountAfterCurrentLoad, 1)

    await staleGate.open()
    await staleLoad.value

    let finalAvailabilityCount = await SubscriptionSnapshotURLProtocol.stub.requestCount(
      path: "/api/v1/mediaserver/notexists"
    )
    XCTAssertEqual(viewModel.seasonInfos.map(\.season_number), [2])
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.hasSeasonLoadError)
    XCTAssertEqual(finalAvailabilityCount, 1)
  }

  func testChangingEpisodeGroupPreventsOlderSubscriptionRefreshFromPublishing()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let staleGate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setGroupSeasons(
      groupId: "group-a",
      seasonNumber: 1
    )
    await SubscriptionSnapshotURLProtocol.stub.setGroupSeasons(
      groupId: "group-b",
      seasonNumber: 2
    )
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions(
      [Subscribe(id: 801, name: "旧剧集组", type: "电视剧", season: 1, tmdbid: 987_659)],
      waitFor: staleGate
    )
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 802, name: "新剧集组", type: "电视剧", season: 2, tmdbid: 987_659)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_659, title: "订阅阶段切组", type: "电视剧"),
      apiService: service
    )
    viewModel.selectedGroupId = "group-a"
    let staleLoad = Task { @MainActor in
      await viewModel.loadData(forceRefreshSubscriptions: true)
    }
    await staleGate.waitForWaiter()

    viewModel.selectedGroupId = "group-b"
    await viewModel.retryLoadData(forceRefreshSubscriptions: true)

    XCTAssertEqual(viewModel.seasonInfos.map(\.season_number), [2])
    XCTAssertEqual(viewModel.subscribedSeasons, [2])
    XCTAssertEqual(viewModel.seasonSubscriptions[2]?.id, 802)

    await staleGate.open()
    await staleLoad.value

    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
    XCTAssertEqual(viewModel.seasonInfos.map(\.season_number), [2])
    XCTAssertEqual(viewModel.subscribedSeasons, [2])
    XCTAssertEqual(viewModel.seasonSubscriptions[2]?.id, 802)
    XCTAssertNil(viewModel.errorMessage)
    XCTAssertFalse(viewModel.isLoading)
  }

  func testSubscriptionNotificationRefreshStopsWhenAccountChanges() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let persistenceSnapshot = APIServicePersistenceSnapshot.capture()
    defer { persistenceSnapshot.restore() }
    let service = APIService.testingInstance()

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let gate = SubscriptionSnapshotAsyncGate()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([], waitFor: gate)
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service, userName: "preloader-account-a", userId: 1)

    let preloader = MediaPreloader(apiService: service)
    defer { preloader.clearAll() }
    let media = MediaInfo(
      tmdb_id: 987_656,
      title: "通知切号",
      type: "电视剧",
      collection_id: 987_656
    )
    let preloadTask = preloader.preload(for: media)
    preloadTask.seasonViewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    preloader.pin(key: media.id)

    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    await gate.waitForWaiter()
    configureSubscriptionSnapshotAccess(service, userName: "preloader-account-b", userId: 2)
    await gate.open()
    try await Task.sleep(nanoseconds: 50_000_000)

    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 1)
  }

  func testPreloadedSeasonDataReusesCachedSubscriptionSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let preloader = MediaPreloader(apiService: service)
    preloader.clearAll()
    defer { preloader.clearAll() }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([
      Subscribe(id: 201, name: "预加载剧集", type: "电视剧", season: 1, tmdbid: 810001)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let firstTask = preloader.preload(
      for: MediaInfo(tmdb_id: 810001, title: "预加载剧集 A", type: "电视剧"))
    try await waitUntil {
      firstTask.isSeasonDataLoaded
    }
    let firstSubscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(firstSubscribeRequestCount, 1)

    let secondTask = preloader.preload(
      for: MediaInfo(tmdb_id: 810002, title: "预加载剧集 B", type: "电视剧"))
    try await waitUntil {
      secondTask.isSeasonDataLoaded
    }

    let secondSubscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(secondSubscribeRequestCount, 1)
  }

  func testSeasonSubscriptionSummaryIndexesMatchingMediaBySeason() {
    let media = MediaInfo(tmdb_id: 12345, type: "电视剧")
    let subscriptions = [
      Subscribe(
        id: 11,
        name: "Target",
        type: "电视剧",
        season: 1,
        tmdbid: 12345,
        episode_group: "group-a"
      ),
      Subscribe(id: 12, name: "Other Season", type: "电视剧", season: 2, tmdbid: 12345),
      Subscribe(id: 13, name: "Other Media", type: "电视剧", season: 3, tmdbid: 54321, episode_group: "group-b"),
      Subscribe(id: 14, name: "Movie", type: "电影", season: 4, tmdbid: 12345),
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries[1]?.id, 11)
    XCTAssertEqual(summaries[1]?.episodeGroup, "group-a")
    XCTAssertEqual(summaries[2]?.id, 12)
    XCTAssertNil(summaries[3])
    XCTAssertNil(summaries[4])
  }

  func testSeasonSubscriptionSummaryUsesWebIdentityFallbackOrder() {
    let media = MediaInfo(
      tmdb_id: 12_345,
      douban_id: "douban-target",
      bangumi_id: 13_579,
      anilist_id: 24_680,
      mediaid_prefix: "douban",
      media_id: "douban-target",
      type: "电视剧"
    )
    let subscriptions = [
      Subscribe(id: 15, name: "Raw TMDB", type: "电视剧", season: 1, tmdbid: 12_345),
      Subscribe(
        id: 16,
        name: "Canonical mismatch",
        type: "电视剧",
        season: 2,
        tmdbid: 12_345,
        media_source: "douban",
        media_id: "douban-other"
      ),
      Subscribe(
        id: 17,
        name: "Legacy mismatch",
        type: "电视剧",
        season: 3,
        tmdbid: 12_345,
        mediaid: "tmdb:54321"
      ),
      Subscribe(
        id: 18,
        name: "Earlier raw mismatch",
        type: "电视剧",
        season: 4,
        tmdbid: 54_321,
        doubanid: "douban-target"
      ),
      Subscribe(
        id: 19,
        name: "Raw AniList",
        type: "电视剧",
        season: 5,
        anilistid: 24_680
      ),
      Subscribe(
        id: 20,
        name: "Canonical match",
        type: "电视剧",
        season: 6,
        media_source: "douban",
        media_id: "douban-target"
      ),
      Subscribe(
        id: 21,
        name: "Raw Douban",
        type: "电视剧",
        season: 7,
        doubanid: "douban-target"
      ),
      Subscribe(
        id: 22,
        name: "Raw Bangumi",
        type: "电视剧",
        season: 8,
        bangumiid: 13_579
      ),
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries[1]?.id, 15)
    XCTAssertNil(summaries[2])
    XCTAssertNil(summaries[3])
    XCTAssertNil(summaries[4])
    XCTAssertEqual(summaries[5]?.id, 19)
    XCTAssertEqual(summaries[6]?.id, 20)
    XCTAssertEqual(summaries[7]?.id, 21)
    XCTAssertEqual(summaries[8]?.id, 22)
  }

  func testSeasonSubscriptionSummaryDisplaysRealEpisodeGroup() throws {
    let groups = [try makeEpisodeGroup(id: "group-a", name: "Story Arc")]
    let defaultSummary = SeasonSubscriptionSummary(id: 1, season: 1, episodeGroup: nil)
    let namedSummary = SeasonSubscriptionSummary(id: 2, season: 2, episodeGroup: "group-a")
    let unknownSummary = SeasonSubscriptionSummary(id: 3, season: 3, episodeGroup: "group-x")

    XCTAssertEqual(defaultSummary.statusDisplayText(episodeGroups: groups), "已订阅 · 默认剧集组")
    XCTAssertEqual(namedSummary.statusDisplayText(episodeGroups: groups), "已订阅 · 故事线")
    XCTAssertEqual(unknownSummary.statusDisplayText(episodeGroups: groups), "已订阅 · 剧集组：group-x")
  }

  func testSeasonSubscriptionSummaryTreatsEpisodeGroupAsConfigurationNotIdentity() {
    let media = MediaInfo(tmdb_id: 12345, type: "电视剧", episode_group: "group-b")
    let subscriptions = [
      Subscribe(id: 21, name: "Target", type: "电视剧", season: 1, tmdbid: 12345, episode_group: "group-a")
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries[1]?.id, 21)
    XCTAssertEqual(summaries[1]?.episodeGroup, "group-a")
  }

  func testSeasonSubscriptionSummaryMatchesMediaIdFallbackFromBackendSnapshot() {
    let media = MediaInfo(mediaid_prefix: "tmdb", media_id: "12345", type: "电视剧")
    let subscriptions = [
      Subscribe(id: 31, name: "Target", type: "电视剧", season: 1, mediaid: "tmdb:12345"),
      Subscribe(id: 32, name: "Other", type: "电视剧", season: 1, mediaid: "douban:12345"),
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries[1]?.id, 31)
  }

  func testSeasonSubscriptionSummaryFallsBackToMediaIdWhenSnapshotIdentifiersAreInvalid() {
    let media = MediaInfo(mediaid_prefix: "tmdb", media_id: "12345", type: "电视剧")
    let subscriptions = [
      Subscribe(id: 33, name: "Zero TMDB", type: "电视剧", season: 1, tmdbid: 0, mediaid: "tmdb:12345"),
      Subscribe(id: 34, name: "Zero Bangumi", type: "电视剧", season: 2, bangumiid: 0, mediaid: "tmdb:12345"),
      Subscribe(id: 35, name: "Blank Douban", type: "电视剧", season: 3, doubanid: "  ", mediaid: "tmdb:12345"),
      Subscribe(id: 36, name: "Invalid Fallback", type: "电视剧", season: 4, tmdbid: 0, mediaid: "tmdb:0"),
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries[1]?.id, 33)
    XCTAssertEqual(summaries[2]?.id, 34)
    XCTAssertEqual(summaries[3]?.id, 35)
    XCTAssertNil(summaries[4])
  }

  func testSeasonSubscriptionSummaryFallsBackToMediaIdWhenMediaIdentifiersAreInvalid() {
    let media = MediaInfo(
      tmdb_id: 0,
      douban_id: "  ",
      bangumi_id: 0,
      mediaid_prefix: "tmdb",
      media_id: "12345",
      type: "电视剧"
    )
    let subscriptions = [
      Subscribe(id: 37, name: "Target", type: "电视剧", season: 1, mediaid: "tmdb:12345")
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries[1]?.id, 37)
  }

  func testSubscribeApiMediaIdFallsBackWhenPrimaryIdentifiersAreInvalid() {
    let subscribe = Subscribe(
      id: 38,
      name: "Target",
      type: "电视剧",
      season: 1,
      tmdbid: 0,
      doubanid: "  ",
      bangumiid: 0,
      mediaid: "tmdb:12345"
    )

    XCTAssertEqual(subscribe.apiMediaId, "tmdb:12345")
  }

  func testSubscribeApiMediaIdKeepsOpaqueLegacyIdentifiersLikeWeb() {
    let mediaIds = ["tmdb:-1", "tmdb:abc", "bangumi:-1", "bangumi:abc"]

    for (offset, mediaId) in mediaIds.enumerated() {
      let subscribe = Subscribe(
        id: 90 + offset,
        name: "Invalid",
        type: "电视剧",
        season: 1,
        mediaid: mediaId
      )

      XCTAssertEqual(subscribe.apiMediaId, mediaId)
    }
  }

  func testSubscribeNavigationMediaInfoPreservesFallbackMediaIdWhenPrimaryIdentifiersAreInvalid() {
    let subscribe = Subscribe(
      id: 39,
      name: "Target",
      year: "2024",
      type: "电视剧",
      season: 1,
      tmdbid: 0,
      doubanid: "  ",
      bangumiid: 0,
      episode_group: "group-a",
      description: "简介",
      mediaid: "tmdb:12345"
    )

    let media = subscribe.navigationMediaInfo()

    XCTAssertEqual(media.apiMediaId, "tmdb:12345")
    XCTAssertEqual(media.title, "Target")
    XCTAssertEqual(media.year, "2024")
    XCTAssertEqual(media.season, 1)
    XCTAssertEqual(media.episode_group, "group-a")
    XCTAssertEqual(media.overview, "简介")
  }

  func testSeasonSubscriptionSummaryMatchesLegacyZeroButSkipsRawZeroIdentifiers() {
    let media = MediaInfo(
      tmdb_id: 0,
      douban_id: "  ",
      bangumi_id: 0,
      mediaid_prefix: "tmdb",
      media_id: "0",
      type: "电视剧"
    )
    let subscriptions = [
      Subscribe(id: 41, name: "Zero TMDB", type: "电视剧", season: 1, tmdbid: 0),
      Subscribe(id: 42, name: "Blank Douban", type: "电视剧", season: 2, doubanid: ""),
      Subscribe(id: 43, name: "Zero Bangumi", type: "电视剧", season: 3, bangumiid: 0),
      Subscribe(id: 44, name: "Empty MediaID", type: "电视剧", season: 4, mediaid: "tmdb:0"),
    ]

    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: subscriptions,
      matching: media
    )

    XCTAssertEqual(summaries.count, 1)
    XCTAssertEqual(summaries[4]?.id, 44)
  }

  func testSeasonSubscriptionSummaryKeepsNegativeRawIdentifiersLikeWeb() {
    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: [
        Subscribe(id: 45, name: "Negative TMDB", type: "电视剧", season: 1, tmdbid: -1)
      ],
      matching: MediaInfo(tmdb_id: -1, type: "电视剧")
    )

    XCTAssertEqual(summaries[1]?.id, 45)
  }

  func testSeasonSubscriptionSummaryTreatsBlankEpisodeGroupAsDefault() {
    let summary = SeasonSubscriptionSummary(id: 51, season: 1, episodeGroup: "  \n ")

    XCTAssertNil(summary.episodeGroup)
    XCTAssertEqual(summary.statusDisplayText(episodeGroups: []), "已订阅 · 默认剧集组")
  }

  func testSingleSeasonUnsubscribeKeepsBusinessFailureMessage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 61, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345)
    ])
    await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(
      #"{"success":false,"message":"该季订阅正在处理"}"#
    )
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    // 按媒体删除订阅要求已读到后端版本；版本未知时会被拒绝。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonSubscriptions = [
      3: SeasonSubscriptionSummary(id: 61, season: 3, episodeGroup: nil)
    ]
    viewModel.subscribedSeasons = [3]

    viewModel.requestUnsubscribe(season: 3)
    await viewModel.unsubscribeSeason(try XCTUnwrap(viewModel.showUnsubscribeConfirm))

    XCTAssertEqual(viewModel.errorMessage, "该季订阅正在处理")
    XCTAssertNotNil(viewModel.seasonSubscriptions[3])
    XCTAssertTrue(viewModel.subscribedSeasons.contains(3))
  }

  func testSeasonUnsubscribeStopsWhenAnotherSubscriptionJoinedTheSeasonAfterConfirmation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let groupA = Subscribe(
      id: 61, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-a")
    // 确认框打开后，别处在同一季建了另一个剧集组的订阅；分季摘要仍显示先建的 A。
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      groupA,
      Subscribe(id: 62, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-b"),
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonSubscriptions = SeasonSubscriptionSummary.indexBySeason(
      from: [groupA], matching: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"))
    viewModel.subscribedSeasons = [3]

    viewModel.requestUnsubscribe(season: 3)
    let confirmed = try XCTUnwrap(viewModel.showUnsubscribeConfirm)
    await viewModel.unsubscribeSeason(confirmed)

    XCTAssertEqual(viewModel.seasonSubscriptions[3]?.id, 61, "页面上显示的还是 A")
    let deleteCount = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    XCTAssertEqual(deleteCount, 0, "按季删除会把新建的 B 一起删掉，不能照原样删")
    XCTAssertEqual(viewModel.errorMessage, "这一季的订阅刚刚有变化，请确认后重新取消")
  }

  func testWholeSeasonUnsubscribeDoesNotCareWhichSubscriptionIsShownFirst() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let media = MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧")
    let groupA = Subscribe(
      id: 61, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-a")
    let groupB = Subscribe(
      id: 62, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-b")
    // 确认后强刷，列表顺序变了，页面改显示 B；这一季的订阅还是这两条。
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([groupB, groupA])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([])
    await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(#"{"success":true}"#)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
    viewModel.seasonSubscriptions = SeasonSubscriptionSummary.indexBySeason(from: [groupA, groupB], matching: media)
    viewModel.subscribedSeasons = [3]

    viewModel.requestUnsubscribe(season: 3)
    await viewModel.unsubscribeSeason(try XCTUnwrap(viewModel.showUnsubscribeConfirm))

    let deleteCount = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    XCTAssertEqual(deleteCount, 1, "要删的还是确认框里那两条：照常按季删除")
    XCTAssertNil(viewModel.errorMessage)
  }

  func testEpisodeTrialSeasonIsMarkedButFormalSubscriptionWins() {
    let media = MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧")
    let marker = EpisodeTrialTemporarySubscription.makeMarker(at: Date())
    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: [
        Subscribe(id: 71, name: "航海王", type: "电视剧", season: 1, state: "S", tmdbid: 12_345, filter: marker),
        Subscribe(id: 72, name: "航海王", type: "电视剧", season: 1, tmdbid: 12_345, episode_group: "group-a"),
        Subscribe(id: 73, name: "航海王", type: "电视剧", season: 2, state: "S", tmdbid: 12_345, filter: marker),
      ],
      matching: media) { $0.hasEpisodeTrialMarker ? .active : nil }

    XCTAssertEqual(summaries[1]?.id, 72, "同一季有正式订阅时显示正式订阅")
    XCTAssertEqual(summaries[1]?.isEpisodeTrial, false)
    XCTAssertEqual(summaries[1]?.sharesSeasonWithTrial, true, "取消时只能删这一条")
    XCTAssertEqual(summaries[2]?.isEpisodeTrial, true)
    XCTAssertEqual(summaries[2]?.sharesSeasonWithTrial, false)
    XCTAssertEqual(summaries[2]?.statusDisplayText(episodeGroups: []), "试看中 · 默认剧集组")
  }

  func testEpisodeTrialSeasonIsNeverUnsubscribed() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    let preloader = fixtureClient.mediaPreloader
    preloader.clearAll()
    defer {
      preloader.clearAll()
      snapshot.restore(to: service)
    }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let marker = EpisodeTrialTemporarySubscription.makeMarker(at: Date())
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([
      Subscribe(id: 63, name: "航海王", type: "电视剧", season: 3, state: "S", tmdbid: 12_345, start_episode: 5, filter: marker)
    ])
    await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(#"{"success":true}"#)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")
    // 本机发起的试看才算试看中。
    var credential = EpisodeTrialCredential(
      marker: marker,
      target: EpisodeTrialTarget(
        identity: MediaIdentity(source: "themoviedb", mediaId: "12345"), season: 3, episodeGroup: nil,
        seasonKey: "season-test", episodeKey: "season-test|5", episodeNumber: 5, title: "航海王"),
      owner: "subscription-snapshot")
    credential.subscriptionID = 63
    let trials = service.sessionScope.episodeTrial
    defer { trials.clearStoredStateForTesting() }
    try trials.recordCredentialForTesting(credential)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    await viewModel.checkSubscriptionStatus(forceRefresh: true)
    XCTAssertTrue(viewModel.isSeasonHeldByEpisodeTrial(3))

    viewModel.requestUnsubscribe(season: 3)
    XCTAssertNil(viewModel.showUnsubscribeConfirm, "试看中的季不进入取消确认")
    XCTAssertEqual(viewModel.episodeTrialNoticeSeason, 3)

    // 确认框打开后这一季才变成试看订阅，确认取消也不能删掉它。
    viewModel.episodeTrialNoticeSeason = nil
    viewModel.seasonSubscriptions = [3: SeasonSubscriptionSummary(id: 63, season: 3, episodeGroup: nil)]
    viewModel.requestUnsubscribe(season: 3)
    await viewModel.unsubscribeSeason(try XCTUnwrap(viewModel.showUnsubscribeConfirm))
    let deletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    XCTAssertEqual(deletes, 0)
    XCTAssertNil(viewModel.showUnsubscribeConfirm)
    XCTAssertEqual(viewModel.episodeTrialNoticeSeason, 3)
    XCTAssertTrue(viewModel.isSeasonHeldByEpisodeTrial(3))
  }

  func testTrialJoiningTheSeasonAfterAWholeSeasonConfirmationAsksAgain() async throws {
    // 确认框说要一起取消 A、B；确认前同季多了本机试看，不能再按季删：只删 A 会留下 B，要重新确认。
    // 这一季只有一条正式订阅时，改成按编号删它和确认的范围一样，照常删。
    for (formal, expectedDeletes) in [([66, 67], 0), ([66], 1)] {
      XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
      defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
      let service = APIService.testingInstance()
      let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
      defer { snapshot.restore(to: service) }

      await SubscriptionSnapshotURLProtocol.stub.reset()
      let media = MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧")
      let formalRows = formal.map {
        Subscribe(id: $0, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-\($0)")
      }
      let marker = EpisodeTrialTemporarySubscription.makeMarker(at: Date())
      let trialRow = Subscribe(
        id: 68, name: "航海王", type: "电视剧", season: 3, state: "S", tmdbid: 12_345, start_episode: 5, filter: marker)
      try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions(formalRows + [trialRow])
      await SubscriptionSnapshotURLProtocol.stub.setSubscriptionDeleteResponse(#"{"success":true}"#)
      await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(#"{"success":true}"#)
      service.baseURLForTesting = "http://subscription-snapshot-tests.local"
      configureSubscriptionSnapshotAccess(service)
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")
      var credential = EpisodeTrialCredential(
        marker: marker,
        target: EpisodeTrialTarget(
          identity: MediaIdentity(source: "themoviedb", mediaId: "12345"), season: 3, episodeGroup: nil,
          seasonKey: "season-test", episodeKey: "season-test|5", episodeNumber: 5, title: "航海王"),
        owner: "subscription-snapshot")
      credential.subscriptionID = 68
      let trials = service.sessionScope.episodeTrial
      defer { trials.clearStoredStateForTesting() }
      try trials.recordCredentialForTesting(credential)

      let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: service)
      let confirmed = try XCTUnwrap(SeasonSubscriptionSummary.indexBySeason(from: formalRows, matching: media)[3])
      XCTAssertTrue(confirmed.deletesWholeSeason)
      await viewModel.unsubscribeSeason(confirmed)

      let deletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
      XCTAssertEqual(deletes, expectedDeletes, "\(formal)")
      if expectedDeletes == 0 {
        XCTAssertEqual(viewModel.errorMessage, "这一季的订阅刚刚有变化，请确认后重新取消")
      } else {
        let byID = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/subscribe/66")
        XCTAssertEqual(byID, 1, "按编号删这一条，不按季删掉试看订阅")
        XCTAssertNil(viewModel.errorMessage)
      }
    }
  }

  func testTrialReadyDuringPageLoadDoesNotSkipLoadingSubscriptions() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    await SubscriptionSnapshotURLProtocol.stub.setGroupSeasons(groupId: "group-a", seasonNumber: 1)
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([
      Subscribe(id: 803, name: "试看入库", type: "电视剧", season: 1, tmdbid: 987_660)
    ])
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 987_660, title: "试看入库", type: "电视剧"),
      apiService: service
    )
    viewModel.selectedGroupId = "group-a"
    let load = Task { @MainActor in await viewModel.loadData(forceRefreshSubscriptions: true) }
    await gate.waitForWaiter()

    // 页面初始化查入库状态的途中，这部剧有一集试看入库，入库监听重查一次各季入库状态。
    let recheck = Task { @MainActor in await viewModel.checkSeasonsStatus() }
    try await Task.sleep(nanoseconds: 50_000_000)
    await gate.open()
    await load.value
    await recheck.value

    XCTAssertEqual(viewModel.seasonSubscriptions[1]?.id, 803, "初始化照样读完订阅状态")
    XCTAssertEqual(viewModel.subscribedSeasons, [1])
  }

  func testTrialEndingBeforeConfirmationDoesNotWidenTheDeletion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    let preloader = fixtureClient.mediaPreloader
    preloader.clearAll()
    defer {
      preloader.clearAll()
      snapshot.restore(to: service)
    }

    // 打开确认框时同季还有试看订阅，按规则只删 A；确认前试看结束了，刷新后只剩 A、B 两条正式订阅。
    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([
      Subscribe(id: 66, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345),
      Subscribe(id: 67, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-b"),
    ])
    await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(#"{"success":true}"#)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    var confirmed = SeasonSubscriptionSummary(id: 66, season: 3, episodeGroup: nil)
    confirmed.sharesSeasonWithTrial = true
    await viewModel.unsubscribeSeason(confirmed)

    let deletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    let byID = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/subscribe/66")
    XCTAssertEqual(deletes, 1)
    XCTAssertEqual(byID, 1, "只删确认框里的 A，不按季把 B 一起删掉")
    XCTAssertNil(viewModel.errorMessage)
  }

  func testUnsubscribingAFormalSubscriptionLeavesTheTrialInAnotherEpisodeGroupAlone() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    let preloader = fixtureClient.mediaPreloader
    preloader.clearAll()
    defer {
      preloader.clearAll()
      snapshot.restore(to: service)
    }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let marker = EpisodeTrialTemporarySubscription.makeMarker(at: Date())
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([
      Subscribe(id: 63, name: "航海王", type: "电视剧", season: 3, state: "S", tmdbid: 12_345, start_episode: 5, filter: marker),
      Subscribe(
        id: 64, name: "航海王", type: "电视剧", season: 3, username: "alice", date: "2026-12-04 10:00:00",
        tmdbid: 12_345, episode_group: "group-a"),
    ])
    await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(#"{"success":true}"#)
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")
    var credential = EpisodeTrialCredential(
      marker: marker,
      target: EpisodeTrialTarget(
        identity: MediaIdentity(source: "themoviedb", mediaId: "12345"), season: 3, episodeGroup: nil,
        seasonKey: "season-test", episodeKey: "season-test|5", episodeNumber: 5, title: "航海王"),
      owner: "subscription-snapshot")
    credential.subscriptionID = 63
    let trials = service.sessionScope.episodeTrial
    defer { trials.clearStoredStateForTesting() }
    try trials.recordCredentialForTesting(credential)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    await viewModel.checkSubscriptionStatus(forceRefresh: true)
    XCTAssertEqual(viewModel.seasonSubscriptions[3]?.id, 64, "页面上显示正式订阅")

    // 确认框里是剧集组 A 的订阅，确认前它在别处被删了：不能改删这一季现在显示的另一条。
    await viewModel.unsubscribeSeason(SeasonSubscriptionSummary(id: 65, season: 3, episodeGroup: "group-old"))
    let staleDeletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    XCTAssertEqual(staleDeletes, 0)
    XCTAssertNotNil(viewModel.errorMessage)
    viewModel.errorMessage = nil

    // ID 一样、剧集组变了：MoviePilot 把删掉的 ID 分给了另一个剧集组的新订阅，也不能删。
    var otherGroup = SeasonSubscriptionSummary(id: 64, season: 3, episodeGroup: "group-old")
    otherGroup.createdAt = "2026-12-04 10:00:00"
    otherGroup.owner = "alice"
    await viewModel.unsubscribeSeason(otherGroup)
    let reusedIDDeletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    XCTAssertEqual(reusedIDDeletes, 0)
    XCTAssertNotNil(viewModel.errorMessage)
    viewModel.errorMessage = nil

    // ID 和剧集组都一样，只有创建时间变了：原订阅在 Web 上删了又重新订阅，拿回了同一个 ID。旧确认不能删掉新订阅。
    var recreated = try XCTUnwrap(viewModel.seasonSubscriptions[3])
    recreated.createdAt = "2026-12-04 09:00:00"
    await viewModel.unsubscribeSeason(recreated)
    let recreatedDeletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    XCTAssertEqual(recreatedDeletes, 0)
    XCTAssertNotNil(viewModel.errorMessage)
    viewModel.errorMessage = nil

    viewModel.requestUnsubscribe(season: 3)
    await viewModel.unsubscribeSeason(try XCTUnwrap(viewModel.showUnsubscribeConfirm))

    // 按季删除不分剧集组，会连试看订阅一起删掉、不先停搜索：这里只能按订阅 ID 删正式的那条。
    let deletes = await SubscriptionSnapshotURLProtocol.stub.deleteRequestCount()
    let byID = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: "/api/v1/subscribe/64")
    XCTAssertEqual(deletes, 1)
    XCTAssertEqual(byID, 1)
    XCTAssertNil(viewModel.errorMessage)
  }

  func testSeasonPageFollowsLocalTrialChanges() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    let preloader = fixtureClient.mediaPreloader
    preloader.clearAll()
    defer {
      preloader.clearAll()
      snapshot.restore(to: service)
    }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    let marker = EpisodeTrialTemporarySubscription.makeMarker(at: Date())
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([
      Subscribe(id: 64, name: "航海王", type: "电视剧", season: 3, state: "S", tmdbid: 12_345, start_episode: 5, filter: marker)
    ])
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let trials = service.sessionScope.episodeTrial
    defer { trials.clearStoredStateForTesting() }
    let target = EpisodeTrialTarget(
      identity: MediaIdentity(source: "themoviedb", mediaId: "12345"), season: 3, episodeGroup: nil,
      seasonKey: "season-follow-test", episodeKey: "season-follow-test|5", episodeNumber: 5, title: "航海王")

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    await viewModel.checkSubscriptionStatus(forceRefresh: true)
    XCTAssertFalse(viewModel.isSeasonHeldByEpisodeTrial(3), "还没有本机凭据时按普通订阅显示")

    let following = Task { await viewModel.followEpisodeTrials() }
    defer { following.cancel() }
    try await Task.sleep(nanoseconds: 50_000_000)

    var credential = EpisodeTrialCredential(marker: marker, target: target, owner: "subscription-snapshot")
    credential.subscriptionID = 64
    try trials.recordCredentialForTesting(credential)
    try await waitUntil { viewModel.isSeasonHeldByEpisodeTrial(3) }
    XCTAssertEqual(viewModel.subscriptionStatusText(for: 3), "试看中 · 默认剧集组")

    credential.cancelRequested = true
    try trials.recordCredentialForTesting(credential)
    try await waitUntil { viewModel.isSeasonCancellingTrial(3) }

    // 同一季换成另一条凭据，原来那条就不再是本机的试看（相当于收尾或放手后移除了凭据）。
    let other = EpisodeTrialCredential(
      marker: EpisodeTrialTemporarySubscription.makeMarker(at: Date()), target: target, owner: "subscription-snapshot")
    try trials.recordCredentialForTesting(other)
    try await waitUntil { !viewModel.isSeasonHeldByEpisodeTrial(3) }
    XCTAssertEqual(viewModel.subscriptionStatusText(for: 3), "已订阅 · 默认剧集组")
  }

  func testSeasonBadgesRecheckWhenATrialEpisodeOfThisShowBecomesReady() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SubscriptionSnapshotURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    let trials = service.sessionScope.episodeTrial
    defer { trials.clearStoredStateForTesting() }

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    let following = Task { await viewModel.followEpisodeTrialReadiness() }
    defer { following.cancel() }
    try await Task.sleep(nanoseconds: 50_000_000)
    let path = "/api/v1/mediaserver/notexists"
    let before = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: path)

    trials.setProgressForTesting(.ready(server: "客厅"), key: "99999|3||900|1")
    trials.setProgressForTesting(.downloading(progress: 40, remainingSeconds: nil, speed: nil), key: "12345|3||234|5")
    try await Task.sleep(nanoseconds: 100_000_000)
    let unrelated = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: path)
    XCTAssertEqual(unrelated, before, "别的剧入库、这部剧还在下载时不重查")

    // 第一次重查卡在请求上时，另一集入库、随即又被详情页重读清掉：查完要再补查一次。
    let gate = SubscriptionSnapshotAsyncGate()
    await SubscriptionSnapshotURLProtocol.stub.setSeasonAvailabilityGate(gate)
    trials.setProgressForTesting(.ready(server: "客厅"), key: "12345|3||234|5")
    await gate.waitForWaiter()
    trials.setProgressForTesting(.ready(server: "客厅"), key: "12345|3||235|6")
    trials.setProgressForTesting(nil, key: "12345|3||235|6")
    await gate.open()

    var rechecks = 0
    for _ in 0..<50 where rechecks < 2 {
      try await Task.sleep(nanoseconds: 20_000_000)
      rechecks = await SubscriptionSnapshotURLProtocol.stub.requestCount(path: path) - before
    }
    XCTAssertEqual(rechecks, 2, "这部剧的试看入库后重查各季入库状态，查的途中又有集入库时查完再补一次")
  }

  func testEpisodeTrialSubscriptionCardNamesTheEpisode() {
    let marker = EpisodeTrialTemporarySubscription.makeMarker(at: Date())
    let trial = Subscribe(id: 1, name: "航海王", type: "电视剧", season: 2, state: "S", start_episode: 5, filter: marker)
    XCTAssertTrue(trial.hasEpisodeTrialMarker)
    XCTAssertEqual(trial.episodeTrialTargetText, "第 2 季第 5 集")
    let formal = Subscribe(id: 2, name: "航海王", type: "电视剧", season: 2, start_episode: 5, filter: "手写过滤")
    XCTAssertFalse(formal.hasEpisodeTrialMarker)
    XCTAssertNil(formal.episodeTrialTargetText)
  }

  func testSingleSeasonDeletePublishesBeforeFollowUpRefreshFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }

    let service = APIService.testingInstance()
    let snapshot = SubscriptionSnapshotServiceSnapshot.capture(service: service)
    let preloader = fixtureClient.mediaPreloader
    preloader.clearAll()
    defer {
      preloader.clearAll()
      snapshot.restore(to: service)
    }

    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.enqueueSubscriptions([
      Subscribe(id: 62, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345)
    ])
    try await SubscriptionSnapshotURLProtocol.stub.enqueueServerError(statusCode: 429)
    await SubscriptionSnapshotURLProtocol.stub.setMediaDeleteResponse(
      #"{"success":true}"#
    )
    service.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(service)
    // 按媒体删除订阅要求已读到后端版本；版本未知时会被拒绝。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let notifications = SubscribeSeasonNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧"),
      apiService: service
    )
    viewModel.seasonSubscriptions = [
      3: SeasonSubscriptionSummary(id: 62, season: 3, episodeGroup: nil)
    ]
    viewModel.subscribedSeasons = [3]

    viewModel.requestUnsubscribe(season: 3)
    await viewModel.unsubscribeSeason(try XCTUnwrap(viewModel.showUnsubscribeConfirm))

    XCTAssertEqual(notifications.count(), 1)
    XCTAssertNil(viewModel.showUnsubscribeConfirm)
    XCTAssertEqual(viewModel.errorMessage, "订阅已取消，但列表刷新失败，请求过于频繁，请稍后再试")
    let subscribeRequestCount = await SubscriptionSnapshotURLProtocol.stub.subscribeRequestCount()
    XCTAssertEqual(subscribeRequestCount, 2)
  }

  func testHomeSubscriptionUnsubscribeConfirmationUsesSubscribeEpisodeGroup() {
    let subscribe = Subscribe(
      id: 81,
      name: "葬送的芙莉莲",
      type: "电视剧",
      season: 1,
      episode_group: "group-a"
    )

    XCTAssertEqual(
      SubscriptionCancelConfirmation.message(for: subscribe),
      "是否取消《葬送的芙莉莲》第 1 季订阅？\n当前订阅使用：剧集组：group-a"
    )
  }

  func testHomeSubscriptionUnsubscribeConfirmationUsesDefaultEpisodeGroup() {
    let subscribe = Subscribe(
      id: 82,
      name: "迷宫饭",
      type: "电视剧",
      season: 1
    )

    XCTAssertEqual(
      SubscriptionCancelConfirmation.message(for: subscribe),
      "是否取消《迷宫饭》第 1 季订阅？\n当前订阅使用：默认剧集组"
    )
  }

  func testWholeSeasonUnsubscribeConfirmationListsEverySubscriptionItWillDelete() throws {
    let media = MediaInfo(tmdb_id: 12_345, title: "航海王", type: "电视剧")
    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: APIService.testingInstance())
    let summaries = SeasonSubscriptionSummary.indexBySeason(
      from: [
        Subscribe(id: 61, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345),
        Subscribe(id: 62, name: "航海王", type: "电视剧", season: 3, tmdbid: 12_345, episode_group: "group-b"),
        Subscribe(id: 63, name: "航海王", type: "电视剧", season: 4, tmdbid: 12_345),
      ],
      matching: media)

    // 按季删除会把同季另一个剧集组的订阅一起删掉：确认框要写出来。
    XCTAssertEqual(
      viewModel.unsubscribeConfirmationMessage(for: try XCTUnwrap(summaries[3])),
      "是否取消《航海王》第 3 季订阅？\n这一季有 2 条订阅，会一起取消：默认剧集组、剧集组：group-b")
    XCTAssertEqual(
      viewModel.unsubscribeConfirmationMessage(for: try XCTUnwrap(summaries[4])),
      "是否取消《航海王》第 4 季订阅？\n当前订阅使用：默认剧集组")
  }

  func testUnsubscribeConfirmationMessageUsesSpecialsNameForSeasonZero() {
    XCTAssertEqual(
      SubscriptionCancelConfirmation.message(
        title: "夏日重现",
        season: 0,
        episodeGroupText: "默认剧集组"
      ),
      "是否取消《夏日重现》特别篇订阅？\n当前订阅使用：默认剧集组"
    )
  }

  func testSeasonDisplayFormatterUsesUnifiedSeasonNameRules() {
    XCTAssertEqual(
      SeasonDisplayFormatter.name(seasonNumber: 0, rawName: nil),
      "特别篇"
    )
    XCTAssertEqual(
      SeasonDisplayFormatter.name(seasonNumber: 0, rawName: "  特别篇名称  "),
      "特别篇名称"
    )
    XCTAssertEqual(
      SeasonDisplayFormatter.name(seasonNumber: 2, rawName: "忽略的名称"),
      "第 2 季"
    )
    XCTAssertEqual(
      SeasonDisplayFormatter.name(seasonNumber: nil, rawName: "特别篇"),
      "未知季"
    )
    XCTAssertEqual(
      SeasonDisplayFormatter.name(seasonNumber: -1, rawName: nil),
      "未知季"
    )
  }

  func testSeasonDisplayFormatterTreatsWhitespaceOptionalTextAsMissing() {
    XCTAssertNil(SeasonDisplayFormatter.nonEmpty(" \n\t"))
    XCTAssertEqual(
      SeasonDisplayFormatter.nonEmpty(" 2024-01-01 \n"),
      "2024-01-01"
    )
    XCTAssertEqual(
      SeasonDisplayFormatter.cardTitle(
        seasonNumber: 0,
        rawName: " \n",
        airDate: " \t"
      ),
      "特别篇"
    )
    XCTAssertEqual(
      SeasonDisplayFormatter.cardTitle(
        seasonNumber: 2,
        rawName: nil,
        airDate: " 2024-01-01 "
      ),
      "第 2 季 · 2024"
    )
  }

  func testSeasonDisplayFormatterLocalizesGenericGroupSeasonLabels() {
    XCTAssertEqual(SeasonDisplayFormatter.localizedLabel("Season 3"), "第 3 季")
    XCTAssertEqual(SeasonDisplayFormatter.localizedLabel("season4"), "第 4 季")
    XCTAssertEqual(SeasonDisplayFormatter.name(seasonNumber: 0, rawName: "Specials"), "特别篇")
    XCTAssertEqual(SeasonDisplayFormatter.localizedLabel("Season 3 - Arlong Park"), "第 3 季 · Arlong Park")
    XCTAssertEqual(SeasonDisplayFormatter.localizedLabel("S3 • Twelve Guardian Ninja"), "第 3 季 · Twelve Guardian Ninja")
    XCTAssertEqual(SeasonDisplayFormatter.localizedLabel("SP • Specials"), "特别篇")
    XCTAssertEqual(SeasonDisplayFormatter.localizedLabel("1997"), "1997")
  }

  func testSeasonCardAndDetailSheetUseSharedDisplayFormatter() throws {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(
      contentsOf: repositoryRoot.appendingPathComponent(
        "MoviePilot-TV/Views/Pages/SubscribeSeasonView.swift"
      ),
      encoding: .utf8
    )

    XCTAssertTrue(source.contains("SeasonDisplayFormatter.cardTitle("))
    XCTAssertTrue(source.contains("SeasonDisplayFormatter.name("))
    XCTAssertTrue(source.contains("SeasonDisplayFormatter.nonEmpty(season.air_date)"))
    XCTAssertTrue(source.contains("SeasonDisplayFormatter.nonEmpty(season.overview)"))
  }

  /// 季详情正文：有简介时按空行分段；简介为空或只有空白时写「暂无简介」，不留空白页。
  func testSeasonDetailBlocksUseOverviewOrPlaceholder() throws {
    let withOverview = try JSONDecoder().decode(
      TmdbSeason.self,
      from: Data(#"{"season_number":1,"overview":"第一段。\n\n第二段。"}"#.utf8))
    XCTAssertEqual(
      SeasonDetailSheet.blocks(for: withOverview).map { String($0.text.characters) },
      ["第一段。", "第二段。"])

    let blank = try JSONDecoder().decode(
      TmdbSeason.self, from: Data(#"{"season_number":1,"overview":"  "}"#.utf8))
    let placeholder = SeasonDetailSheet.blocks(for: blank)
    XCTAssertEqual(placeholder.map { String($0.text.characters) }, ["暂无简介"])
    XCTAssertEqual(placeholder.first?.style, .secondary)
  }

  func testPrepareSubscriptionUsesSelectedPickerGroupForNewSubscriptionOnly() {
    let media = MediaInfo(tmdb_id: 12345, title: "航海王", type: "电视剧")
    configureSubscriptionSnapshotAccess(fixtureClient)
    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: fixtureClient)
    viewModel.selectedGroupId = "group-a"
    viewModel.seasonSubscriptions = [
      1: SeasonSubscriptionSummary(id: 71, season: 1, episodeGroup: "group-b")
    ]

    viewModel.prepareSubscription(seasonNumber: 2)

    XCTAssertEqual(viewModel.sheetSubscribe?.season, 2)
    XCTAssertEqual(viewModel.sheetSubscribe?.episode_group, "group-a")
    XCTAssertEqual(viewModel.subscriptionGroupText(for: 1), "剧集组：group-b")
  }

  func testUnknownSeasonAvailabilityDoesNotDisplayBadgeOrDefaultToBestVersion() {
    let media = MediaInfo(tmdb_id: 12345, title: "航海王", type: "电视剧")
    configureSubscriptionSnapshotAccess(fixtureClient)
    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: fixtureClient)

    XCTAssertNil(viewModel.getStatusText(season: 2))
    XCTAssertEqual(viewModel.getStatusColor(season: 2), "gray")

    viewModel.prepareSubscription(seasonNumber: 2)

    XCTAssertEqual(viewModel.sheetSubscribe?.season, 2)
    XCTAssertNil(viewModel.sheetSubscribe?.best_version)
    XCTAssertNil(viewModel.sheetSubscribe?.best_version_full)
  }

  func testLoadedEmptySeasonAvailabilityStillDisplaysAsAvailableAndDefaultsToFullBestVersion() {
    let media = MediaInfo(tmdb_id: 12345, title: "航海王", type: "电视剧")
    configureSubscriptionSnapshotAccess(fixtureClient)
    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: fixtureClient)
    viewModel.isSeasonAvailabilityLoaded = true

    XCTAssertEqual(viewModel.getStatusText(season: 2), "已入库")
    XCTAssertEqual(viewModel.getStatusColor(season: 2), "green")

    viewModel.prepareSubscription(seasonNumber: 2)

    XCTAssertEqual(viewModel.sheetSubscribe?.best_version, 1)
    XCTAssertEqual(viewModel.sheetSubscribe?.best_version_full, 1)
  }

  func testPartialSeasonAvailabilityUsesBackendDefaultSubscribeMode() {
    let media = MediaInfo(tmdb_id: 12345, title: "航海王", type: "电视剧")
    configureSubscriptionSnapshotAccess(fixtureClient)
    let viewModel = SubscribeSeasonViewModel(mediaInfo: media, apiService: fixtureClient)
    viewModel.isSeasonAvailabilityLoaded = true
    viewModel.seasonsNotExisted[2] = 1

    viewModel.prepareSubscription(seasonNumber: 2)

    XCTAssertEqual(viewModel.sheetSubscribe?.season, 2)
    XCTAssertNil(viewModel.sheetSubscribe?.best_version)
    XCTAssertNil(viewModel.sheetSubscribe?.best_version_full)
  }

  func testOnlyTVUsesSeasonSubscriptionAndCollectionsCannotSubscribe() {
    XCTAssertTrue(MediaInfo(tmdb_id: 1, title: "电影", type: "电影").canDirectlySubscribe)
    XCTAssertFalse(MediaInfo(tmdb_id: 2, title: "TMDB 剧", type: "电视剧").canDirectlySubscribe)
    XCTAssertFalse(MediaInfo(douban_id: "douban-1", title: "豆瓣剧", type: "电视剧").canDirectlySubscribe)
    XCTAssertFalse(MediaInfo(bangumi_id: 3, title: "Bangumi 剧", type: "电视剧").canDirectlySubscribe)
    XCTAssertFalse(
      MediaInfo(tmdb_id: 4, title: "合集", type: "系列", collection_id: 40)
        .canDirectlySubscribe
    )
    XCTAssertTrue(MediaInfo(tmdb_id: 5, title: "未知", type: "未知").canDirectlySubscribe)
    XCTAssertTrue(MediaInfo(tmdb_id: 6, title: "无合集 ID 的系列", type: "系列").canDirectlySubscribe)
    XCTAssertFalse(MediaInfo(source: "musicbrainz", media_id: "mb-1", title: "专辑", type: "音乐").canDirectlySubscribe)
  }

  func testUnknownSeasonsCannotReadOrSubmitSpecialsActions() async throws {
    let seasons = try JSONDecoder().decode([TmdbSeason].self,
      from: Data(#"[{},{"season_number":null},{"season_number":-1}]"#.utf8))
    for season in seasons {
      for subscribed in [false, true] {
        SubscribeSeasonContentView.performSeasonPrimaryAction(
          season: season, isSubscribed: subscribed, onSeasonTap: nil,
          showUnsubscribeConfirm: { XCTFail("未知季不能取消第 \($0) 季") },
          prepareSubscription: { XCTFail("未知季不能订阅第 \($0) 季") })
        await SubscribeSeasonViewModel.performSeasonPrimaryAction(
          season: season, isSubscribed: subscribed,
          refreshSubscribedState: { number in
            XCTFail("未知季不能查询第 \(number) 季")
            return subscribed
          },
          showUnsubscribeConfirm: { XCTFail("未知季不能取消第 \($0) 季") },
          prepareSubscription: { XCTFail("未知季不能订阅第 \($0) 季") })
      }
    }
  }

  func testSeasonCardsKeepUnknownSeasonsReadOnlyAndSpecialsActionable() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscriptionSnapshotURLProtocol.self) }
    fixtureClient.baseURLForTesting = "http://subscription-snapshot-tests.local"
    configureSubscriptionSnapshotAccess(fixtureClient)
    await SubscriptionSnapshotURLProtocol.stub.reset()
    try await SubscriptionSnapshotURLProtocol.stub.setDefaultSubscriptions([])
    let seasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(
      #"[{"season_number":1},{"season_number":0},{},{"season_number":-1},{"season_number":null}]"#.utf8))
    let model = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(title: "分季", type: "电视剧", season_info: seasons), apiService: fixtureClient)
    await model.loadData()
    model.isSeasonAvailabilityLoaded = true
    model.seasonsNotExisted = [0: 1, -1: 2]
    model.seasonSubscriptions = [0: SeasonSubscriptionSummary(id: 8, season: 0, episodeGroup: nil)]
    let view = SubscribeSeasonContentView(viewModel: model)
    let cards = view.seasonCards(model.seasonInfos[...])
    XCTAssertEqual(Set(cards.map(\.id)).count, seasons.count)
    XCTAssertEqual(view.seasonCards(model.seasonInfos[2...]).map(\.id), Array(cards.dropFirst(2)).map(\.id))
    let regular = try XCTUnwrap(cards.first { $0.season.season_number == 1 })
    let specials = try XCTUnwrap(cards.first { $0.season.season_number == 0 })
    XCTAssertEqual(view.seasonPanel(for: regular.season).action, .subscribe)
    let panel = view.seasonPanel(for: specials.season)
    XCTAssertEqual(panel.libraryStatus, "部分缺失")
    XCTAssertTrue(panel.isInLibrary)
    model.seasonsNotExisted = [0: 2]
    XCTAssertFalse(view.seasonPanel(for: specials.season).isInLibrary, "整季都缺时没有可收藏的条目")
    model.isSeasonAvailabilityLoaded = false
    XCTAssertFalse(view.seasonPanel(for: specials.season).isInLibrary)
    model.isSeasonAvailabilityLoaded = true
    model.seasonsNotExisted = [0: 1, -1: 2]
    XCTAssertEqual(panel.subscriptionBadge, "已订阅")
    XCTAssertEqual(panel.action, .unsubscribe)

    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: specials.season, isSubscribed: true,
      refreshSubscribedState: { model.isSeasonSubscribed($0) },
      showUnsubscribeConfirm: { model.requestUnsubscribe(season: $0) },
      prepareSubscription: { _ in XCTFail("已有特别篇订阅") })
    XCTAssertEqual(model.showUnsubscribeConfirm?.id, 8)
    model.seasonSubscriptions[0] = SeasonSubscriptionSummary(id: 9, season: 0, episodeGroup: nil, trialState: .active)
    XCTAssertEqual(view.seasonPanel(for: specials.season).subscriptionBadge, "试看中")
    for card in cards where (card.season.season_number ?? -1) < 0 {
      XCTAssertEqual(view.seasonPanel(for: card.season), .init(), "未知季不借用入库状态、试看或订阅操作")
    }
    model.seasonSubscriptions = [:]
    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: specials.season, isSubscribed: false,
      refreshSubscribedState: { model.isSeasonSubscribed($0) },
      showUnsubscribeConfirm: { _ in XCTFail("特别篇没有订阅") },
      prepareSubscription: { model.prepareSubscription(seasonNumber: $0) })
    XCTAssertEqual(model.sheetSubscribe?.season, 0)
  }

  func testSeasonPrimaryActionSubscribesSeasonWhenNavigationHandlerIsProvided() throws {
    let season = try makeSeason(number: 2)
    var tappedSeason: TmdbSeason?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    SubscribeSeasonContentView.performSeasonPrimaryAction(
      season: season,
      isSubscribed: false,
      onSeasonTap: { tappedSeason = $0 },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertNil(tappedSeason)
    XCTAssertNil(unsubscribedSeason)
    XCTAssertEqual(preparedSeason, 2)
  }

  func testSeasonPrimaryActionUnsubscribesSeasonWhenNavigationHandlerIsProvided() throws {
    let season = try makeSeason(number: 4)
    var tappedSeason: TmdbSeason?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    SubscribeSeasonContentView.performSeasonPrimaryAction(
      season: season,
      isSubscribed: true,
      onSeasonTap: { tappedSeason = $0 },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertNil(tappedSeason)
    XCTAssertEqual(unsubscribedSeason, 4)
    XCTAssertNil(preparedSeason)
  }

  func testSubscribedSeasonPrimaryActionShowsUnsubscribeConfirmationAfterRefreshConfirmsSubscription()
    async throws
  {
    let season = try makeSeason(number: 4)
    var refreshedSeason: Int?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: season,
      isSubscribed: true,
      refreshSubscribedState: { seasonNumber in
        refreshedSeason = seasonNumber
        return true
      },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertEqual(refreshedSeason, 4)
    XCTAssertEqual(unsubscribedSeason, 4)
    XCTAssertNil(preparedSeason)
  }

  func testSubscribedSeasonPrimaryActionSkipsUnsubscribeWhenRefreshFindsMissingSubscription()
    async throws
  {
    let season = try makeSeason(number: 4)
    var refreshedSeason: Int?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: season,
      isSubscribed: true,
      refreshSubscribedState: { seasonNumber in
        refreshedSeason = seasonNumber
        return false
      },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertEqual(refreshedSeason, 4)
    XCTAssertNil(unsubscribedSeason)
    XCTAssertNil(preparedSeason)
  }

  func testUnsubscribedSeasonPrimaryActionSkipsActionWhenRefreshFindsExistingSubscription()
    async throws
  {
    let season = try makeSeason(number: 5)
    var refreshedSeason: Int?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: season,
      isSubscribed: false,
      refreshSubscribedState: { seasonNumber in
        refreshedSeason = seasonNumber
        return true
      },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertEqual(refreshedSeason, 5)
    XCTAssertNil(unsubscribedSeason)
    XCTAssertNil(preparedSeason)
  }

  func testUnsubscribedSeasonPrimaryActionPreparesSubscribeAfterRefreshConfirmsMissingSubscription()
    async throws
  {
    let season = try makeSeason(number: 5)
    var refreshedSeason: Int?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: season,
      isSubscribed: false,
      refreshSubscribedState: { seasonNumber in
        refreshedSeason = seasonNumber
        return false
      },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertEqual(refreshedSeason, 5)
    XCTAssertNil(unsubscribedSeason)
    XCTAssertEqual(preparedSeason, 5)
  }

  func testSeasonPrimaryActionSkipsActionWhenRefreshFails() async throws {
    let season = try makeSeason(number: 6)
    var refreshedSeason: Int?
    var unsubscribedSeason: Int?
    var preparedSeason: Int?

    await SubscribeSeasonViewModel.performSeasonPrimaryAction(
      season: season,
      isSubscribed: false,
      refreshSubscribedState: { seasonNumber in
        refreshedSeason = seasonNumber
        return nil
      },
      showUnsubscribeConfirm: { unsubscribedSeason = $0 },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertEqual(refreshedSeason, 6)
    XCTAssertNil(unsubscribedSeason)
    XCTAssertNil(preparedSeason)
  }

  func testSeasonPrimaryActionKeepsSubscribeFallbackWithoutNavigationHandler() throws {
    let season = try makeSeason(number: 3)
    var preparedSeason: Int?

    SubscribeSeasonContentView.performSeasonPrimaryAction(
      season: season,
      isSubscribed: false,
      onSeasonTap: nil,
      showUnsubscribeConfirm: { _ in XCTFail("Unsubscribed an unsubscribed season") },
      prepareSubscription: { preparedSeason = $0 }
    )

    XCTAssertEqual(preparedSeason, 3)
  }

  func testSeasonAvailabilityPayloadPreservesRawMediaFieldsWhenOverridingEpisodeGroup()
    throws
  {
    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from: Data(
        """
        {
          "tmdb_id": 12345,
          "source": "themoviedb",
          "title": "插件扩展媒体",
          "type": "电视剧",
          "episode_group": "old-group",
          "plugin_context": {
            "provider": "custom",
            "opaque_id": "keep-me"
          }
        }
        """.utf8
      )
    )
    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: media,
      initialEpisodeGroup: "new-group",
      apiService: fixtureClient
    )

    let payload = try JSONDecoder().decode(
      [String: JSONValue].self,
      from: JSONEncoder().encode(viewModel.seasonAvailabilityMedia())
    )

    XCTAssertEqual(payload["episode_group"], .string("new-group"))
    XCTAssertEqual(
      payload["plugin_context"],
      .object([
        "provider": .string("custom"),
        "opaque_id": .string("keep-me"),
      ])
    )
  }

  func testSeasonPosterUsesAbsoluteURLAndFallsBackToMainPoster() {
    let service = fixtureClient
    let previous = service.useImageCache
    service.useImageCache = false
    defer { service.useImageCache = previous }

    XCTAssertEqual(
      service.getSeasonPosterURL(
        posterPath: "https://images.example/season.jpg",
        mediaPosterPath: "https://images.example/main.jpg"
      )?.absoluteString,
      "https://images.example/season.jpg"
    )
    XCTAssertEqual(
      service.getSeasonPosterURL(
        posterPath: " ",
        mediaPosterPath: "https://images.example/main.jpg"
      )?.absoluteString,
      "https://images.example/main.jpg"
    )
  }

  private func makeSeason(number: Int) throws -> TmdbSeason {
    let data = """
      {
        "air_date": "2024-01-01",
        "episode_count": 8,
        "name": "Season \(number)",
        "overview": "",
        "poster_path": "/season\(number).jpg",
        "season_number": \(number),
        "vote_average": 8.0
      }
      """.data(using: .utf8)!

    return try JSONDecoder().decode(TmdbSeason.self, from: data)
  }

  private func makeEpisodeGroup(id: String, name: String) throws -> EpisodeGroup {
    let data = """
      {
        "id": "\(id)",
        "name": "\(name)",
        "group_count": 1,
        "episode_count": 12
      }
      """.data(using: .utf8)!

    return try JSONDecoder().decode(EpisodeGroup.self, from: data)
  }

  private func waitUntil(
    timeout: TimeInterval = 1, file: StaticString = #filePath, line: UInt = #line,
    condition: @escaping () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() {
        return
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    XCTFail("Condition was not satisfied before timeout", file: file, line: line)
  }

  @MainActor
  private func configureSubscriptionSnapshotAccess(
    _ service: APIService,
    userName: String = "subscription-snapshot",
    userId: Int = 1,
    superUser: Bool = false
  ) {
    let user = subscriptionSnapshotToken(userName: userName, userId: userId, superUser: superUser)
    service.replaceSessionForTesting(
      baseURL: service.baseURL,
      token: user.access_token,
      currentUser: user
    )
  }

  private func subscriptionSnapshotToken(
    userName: String,
    userId: Int,
    accessToken: String = "subscription-snapshot-token",
    superUser: Bool = false
  ) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(superUser),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_id: userId,
      user_name: userName,
      avatar: nil
    )
  }
}

/// 只取当前焦点按钮的 SwiftUI 原生动作，测试不构造订阅草稿，也不直接改写表单来打开它。
@MainActor
private final class DetailButtonProbe {
  nonisolated deinit {}
  var press: (() -> Void)?
}

private struct DetailPressStyle: PrimitiveButtonStyle {
  let probe: DetailButtonProbe

  func makeBody(configuration: Configuration) -> some View {
    Target(configuration: configuration, probe: probe)
  }

  private struct Target: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let probe: DetailButtonProbe
    @FocusState private var focused: Bool

    var body: some View {
      Button(configuration)
        .buttonStyle(.automatic)
        .focused($focused)
        .onChange(of: focused, initial: true) { _, value in
          if value { probe.press = { configuration.trigger() } }
        }
    }
  }
}

private struct SubscriptionSnapshotServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let serverURLDefaults: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?

  @MainActor
  static func capture(service: APIService) -> SubscriptionSnapshotServiceSnapshot {
    SubscriptionSnapshotServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser")
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.baseURLForTesting = baseURL
    service.tokenForTesting = token
    service.currentUserForTesting = currentUser

    if let serverURLDefaults {
      UserDefaults.standard.set(serverURLDefaults, forKey: "serverURL")
    } else {
      UserDefaults.standard.removeObject(forKey: "serverURL")
    }
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(
        keychainValue,
        service: "MoviePilot-TV",
        account: account
      )
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }
    if let defaultsValue {
      UserDefaults.standard.set(defaultsValue, forKey: account)
    } else {
      UserDefaults.standard.removeObject(forKey: account)
    }
  }
}

private struct SubscriptionSnapshotStubResponse: Sendable {
  let statusCode: Int
  let data: Data
  let gate: SubscriptionSnapshotAsyncGate?

  init(statusCode: Int, data: Data, gate: SubscriptionSnapshotAsyncGate? = nil) {
    self.statusCode = statusCode
    self.data = data
    self.gate = gate
  }
}

private final class SubscribeSeasonNotificationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func count() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }

  func increment() {
    lock.lock()
    defer { lock.unlock() }
    value += 1
  }
}

private actor SubscriptionSnapshotAsyncGate {
  private var isOpen = false
  private var waiterCount = 0
  private var waitContinuations: [CheckedContinuation<Void, Never>] = []
  private var waiterContinuations: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    waiterCount += 1
    waiterContinuations.forEach { $0.resume() }
    waiterContinuations.removeAll()

    guard !isOpen else { return }
    await withCheckedContinuation { continuation in
      waitContinuations.append(continuation)
    }
  }

  func waitForWaiter() async {
    guard waiterCount == 0 else { return }
    await withCheckedContinuation { continuation in
      waiterContinuations.append(continuation)
    }
  }

  func waitForWaiterCount(_ count: Int) async {
    while waiterCount < count {
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func open() {
    isOpen = true
    waitContinuations.forEach { $0.resume() }
    waitContinuations.removeAll()
    waiterContinuations.forEach { $0.resume() }
    waiterContinuations.removeAll()
  }
}

private actor SubscriptionSnapshotURLProtocolStub {
  private var queuedResponses: [SubscriptionSnapshotStubResponse] = []
  private var defaultSubscriptionsData: Data?
  private var mediaDeleteResponseData: Data?
  private var subscriptionDeleteResponseData: Data?
  private var requestCounts: [String: Int] = [:]
  private var deleteCount = 0
  private var episodeGroupFailuresRemaining = 0
  private var episodeGroupsData = Data("[]".utf8)
  private var episodeGroupsGate: SubscriptionSnapshotAsyncGate?
  private var unfilteredSeasonsResponse: SubscriptionSnapshotStubResponse?
  private var seasonAvailabilityGate: SubscriptionSnapshotAsyncGate?
  private var seasonAvailabilityResponse = SubscriptionSnapshotStubResponse(
    statusCode: 200,
    data: Data("[]".utf8)
  )
  private var groupSeasonResponses: [String: SubscriptionSnapshotStubResponse] = [:]

  func reset() {
    queuedResponses.removeAll()
    defaultSubscriptionsData = nil
    mediaDeleteResponseData = nil
    subscriptionDeleteResponseData = nil
    requestCounts.removeAll()
    deleteCount = 0
    episodeGroupFailuresRemaining = 0
    episodeGroupsData = Data("[]".utf8)
    episodeGroupsGate = nil
    unfilteredSeasonsResponse = nil
    seasonAvailabilityGate = nil
    seasonAvailabilityResponse = SubscriptionSnapshotStubResponse(
      statusCode: 200,
      data: Data("[]".utf8)
    )
    groupSeasonResponses.removeAll()
  }

  func enqueueSubscriptions(
    _ subscriptions: [Subscribe],
    waitFor gate: SubscriptionSnapshotAsyncGate? = nil
  ) throws {
    let data = try SubscribeResponseFixture.data(for: subscriptions)
    queuedResponses.append(SubscriptionSnapshotStubResponse(statusCode: 200, data: data, gate: gate))
  }

  func enqueueServerError(
    statusCode: Int = 500,
    waitFor gate: SubscriptionSnapshotAsyncGate? = nil
  ) throws {
    guard let data = #"{"detail":"stale subscription snapshot"}"#.data(using: .utf8) else {
      throw URLError(.badServerResponse)
    }
    queuedResponses.append(SubscriptionSnapshotStubResponse(statusCode: statusCode, data: data, gate: gate))
  }

  func setDefaultSubscriptions(_ subscriptions: [Subscribe]) throws {
    defaultSubscriptionsData = try SubscribeResponseFixture.data(for: subscriptions)
  }

  func setMediaDeleteResponse(_ json: String) {
    mediaDeleteResponseData = Data(json.utf8)
  }

  func setSubscriptionDeleteResponse(_ json: String) {
    subscriptionDeleteResponseData = Data(json.utf8)
  }

  private var episodeGroupFailureStatus = 503

  func failEpisodeGroupRequests(_ count: Int, status: Int = 503) {
    episodeGroupFailureStatus = status
    episodeGroupFailuresRemaining = count
  }

  func setEpisodeGroupsResponse(_ json: String) {
    episodeGroupsData = Data(json.utf8)
  }

  func setUnfilteredSeasonsResponse(_ json: String, status: Int = 200, waitFor gate: SubscriptionSnapshotAsyncGate? = nil) {
    unfilteredSeasonsResponse = SubscriptionSnapshotStubResponse(statusCode: status, data: Data(json.utf8), gate: gate)
  }

  func setEpisodeGroupsGate(_ gate: SubscriptionSnapshotAsyncGate?) {
    episodeGroupsGate = gate
  }

  func setSeasonAvailabilityGate(_ gate: SubscriptionSnapshotAsyncGate?) {
    seasonAvailabilityGate = gate
  }

  func setSeasonAvailabilityResponse(statusCode: Int, json: String) {
    seasonAvailabilityResponse = SubscriptionSnapshotStubResponse(
      statusCode: statusCode,
      data: Data(json.utf8)
    )
  }

  func setEmptyGroupSeasons(groupId: String) {
    groupSeasonResponses[groupId] = SubscriptionSnapshotStubResponse(
      statusCode: 200,
      data: Data("[]".utf8)
    )
  }

  func setGroupSeasons(groupId: String, json: String, waitFor gate: SubscriptionSnapshotAsyncGate) {
    groupSeasonResponses[groupId] = SubscriptionSnapshotStubResponse(statusCode: 200, data: Data(json.utf8), gate: gate)
  }

  func setGroupSeasons(
    groupId: String,
    seasonNumber: Int,
    waitFor gate: SubscriptionSnapshotAsyncGate? = nil
  ) {
    let data = Data(
      """
      [
        {
          "air_date": "2024-01-01",
          "episode_count": 8,
          "name": "Season \(seasonNumber)",
          "overview": "",
          "poster_path": null,
          "season_number": \(seasonNumber),
          "vote_average": 8.0
        }
      ]
      """.utf8
    )
    groupSeasonResponses[groupId] = SubscriptionSnapshotStubResponse(
      statusCode: 200,
      data: data,
      gate: gate
    )
  }

  func subscribeRequestCount() -> Int {
    requestCounts["/api/v1/subscribe", default: 0] + requestCounts["/api/v1/subscribe/", default: 0]
  }

  func waitForSubscribeRequestCount(_ expectedCount: Int) async {
    for _ in 0..<2_000 {
      if subscribeRequestCount() >= expectedCount { return }
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func requestCount(path: String) -> Int {
    requestCounts[path, default: 0]
  }

  /// 所有删除请求，不论按订阅 ID 还是按媒体身份。
  func deleteRequestCount() -> Int { deleteCount }

  func response(for request: URLRequest) async throws -> SubscriptionSnapshotStubResponse {
    let path = request.url?.path ?? ""
    requestCounts[path, default: 0] += 1
    if request.httpMethod == "DELETE" { deleteCount += 1 }

    if request.httpMethod == "DELETE", path.hasPrefix("/api/v1/subscribe/media/"),
      let mediaDeleteResponseData
    {
      return SubscriptionSnapshotStubResponse(statusCode: 200, data: mediaDeleteResponseData)
    }

    if request.httpMethod == "DELETE", path.hasPrefix("/api/v1/subscribe/") {
      if let subscriptionDeleteResponseData {
        return SubscriptionSnapshotStubResponse(statusCode: 200, data: subscriptionDeleteResponseData)
      }
      return try jsonResponse(#"{"success":true}"#)
    }

    if request.httpMethod == "POST", path.hasPrefix("/api/v1/subscribe/search/") {
      return try jsonResponse(#"{"success":true}"#)
    }

    if request.httpMethod == "PUT", path.hasPrefix("/api/v1/subscribe/status/") {
      return try jsonResponse(#"{"success":true}"#)
    }

    if request.httpMethod == "POST", path.hasPrefix("/api/v1/subscribe/reset/") {
      return try jsonResponse(#"{"success":true}"#)
    }

    if path == "/api/v1/subscribe" || path == "/api/v1/subscribe/" {
      if !queuedResponses.isEmpty {
        let response = queuedResponses.removeFirst()
        if let gate = response.gate {
          await gate.wait()
        }
        return response
      }
      if let defaultSubscriptionsData {
        return SubscriptionSnapshotStubResponse(statusCode: 200, data: defaultSubscriptionsData)
      }
      throw URLError(.badServerResponse)
    }

    if path == "/api/v1/tmdb/23/1" || path == "/api/v1/tmdb/1234/3" {
      let episodes = (1...8).map { #"{"episode_number":\#($0),"name":"第\#($0)集"}"# }
      return try jsonResponse("[" + episodes.joined(separator: ",") + "]")
    }
    if path.hasPrefix("/api/v1/media/groups/") {
      if let episodeGroupsGate {
        await episodeGroupsGate.wait()
      }
      if episodeGroupFailuresRemaining > 0 {
        episodeGroupFailuresRemaining -= 1
        return SubscriptionSnapshotStubResponse(
          statusCode: episodeGroupFailureStatus, data: Data(#"{"success":false,"message":"500: 分组不可用"}"#.utf8))
      }
      return SubscriptionSnapshotStubResponse(
        statusCode: 200,
        data: episodeGroupsData
      )
    }

    if path == "/api/v1/media/seasons" {
      let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems
      if let unfilteredSeasonsResponse, query?.contains(where: { $0.name == "season" }) != true {
        if let gate = unfilteredSeasonsResponse.gate { await gate.wait() }
        return unfilteredSeasonsResponse
      }
      return try jsonResponse(Self.seasonsJSON)
    }

    if path.hasPrefix("/api/v1/media/group/seasons/"),
      let groupId = request.url?.lastPathComponent,
      let response = groupSeasonResponses[groupId]
    {
      if let gate = response.gate {
        await gate.wait()
      }
      return response
    }

    if path == "/api/v1/mediaserver/notexists" {
      if let seasonAvailabilityGate {
        await seasonAvailabilityGate.wait()
      }
      return seasonAvailabilityResponse
    }

    if path.hasPrefix("/api/v1/media/"),
      let last = request.url?.lastPathComponent,
      last != "search", last != "recognize", last != "seasons"
    {
      let tmdbId = Int(last)
      return try mediaDetailResponse(tmdbId: tmdbId)
    }

    throw URLError(.badServerResponse)
  }

  private func jsonResponse(_ json: String) throws -> SubscriptionSnapshotStubResponse {
    guard let data = json.data(using: .utf8) else {
      throw URLError(.badServerResponse)
    }
    return SubscriptionSnapshotStubResponse(statusCode: 200, data: data)
  }

  private func mediaDetailResponse(tmdbId: Int?) throws -> SubscriptionSnapshotStubResponse {
    try jsonResponse(
      """
      {
        "tmdb_id": \(tmdbId ?? 0),
        "title": "预加载剧集 \(tmdbId ?? 0)",
        "type": "电视剧"
      }
      """
    )
  }

  private static let seasonsJSON = """
    [
      {
        "air_date": "2024-01-01",
        "episode_count": 8,
        "name": "Season 1",
        "overview": "",
        "poster_path": null,
        "season_number": 1,
        "vote_average": 8.0
      }
    ]
    """
}

private final class SubscriptionSnapshotURLProtocol: URLProtocol {
  static let stub = SubscriptionSnapshotURLProtocolStub()

  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "subscription-snapshot-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = SubscriptionSnapshotURLProtocolTaskContext(
      request: request,
      clientBox: SubscriptionSnapshotURLProtocolClientBox(protocolInstance: self, client: client)
    )

    loadingTask = SubscriptionSnapshotURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: SubscriptionSnapshotURLProtocolTaskContext)
    -> Task<Void, Never>
  {
    Task {
      do {
        let stubResponse = try await SubscriptionSnapshotURLProtocol.stub.response(
          for: context.request)
        guard !Task.isCancelled else { return }
        context.clientBox.succeed(request: context.request, stubResponse: stubResponse)
      } catch {
        guard !Task.isCancelled else { return }
        context.clientBox.fail(error)
      }
    }
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class SubscriptionSnapshotURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: SubscriptionSnapshotURLProtocolClientBox

  init(request: URLRequest, clientBox: SubscriptionSnapshotURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class SubscriptionSnapshotURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(request: URLRequest, stubResponse: SubscriptionSnapshotStubResponse) {
    guard let url = request.url else {
      fail(URLError(.badURL))
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: stubResponse.statusCode,
        httpVersion: nil,
        headerFields: nil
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
