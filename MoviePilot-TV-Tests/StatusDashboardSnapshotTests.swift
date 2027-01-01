import XCTest

@testable import MoviePilot_TV

@MainActor
final class StatusDashboardSnapshotTests: XCTestCase {
  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(StatusDashboardURLProtocol.self))
    StatusDashboardURLProtocol.stub.reset()
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(StatusDashboardURLProtocol.self)
    StatusDashboardURLProtocol.stub.reset()
    super.tearDown()
  }

  func testEpisodeCountProjectionNilShowsNotFetched() {
    XCTAssertEqual(StatusView.episodeCountText(nil), "未获取")
    XCTAssertEqual(StatusView.episodeCountText(0), "0")
    XCTAssertEqual(StatusView.episodeCountText(6), "6")
  }

  func testStorageRowDistinguishesUnavailableCapacityFromZeroUsageAcrossRefreshes() async {
    let model = StatusViewModel(apiService: makeService())
    var row: StorageOverviewRow {
      StorageOverviewRow(storage: model.storage, unavailableValueText: model.unavailableValueText)
    }
    XCTAssertEqual(row.capacityText, "正在获取…")
    XCTAssertEqual(row.voiceOverValue, "正在获取…")

    let stub = StatusDashboardURLProtocol.stub
    let path = "/api/v1/dashboard/storage"
    stub.setBody(for: path, #"{"total_storage":100,"used_storage":96}"#)
    await model.refreshAllData()
    XCTAssertEqual(row.capacityText, "96 B / 100 B")
    XCTAssertEqual(row.voiceOverValue, "96 B / 100 B，已用 96%")

    stub.setBody(for: path, #"{"total_storage":0,"used_storage":0}"#)
    await model.refreshAllData()
    XCTAssertNil(model.refreshFailureReason)
    XCTAssertNil(row.ratio)
    XCTAssertEqual(row.capacityText, "未获取")
    XCTAssertEqual(row.voiceOverValue, "未获取")

    stub.setBody(for: path, #"{"total_storage":100,"used_storage":0}"#)
    await model.refreshAllData()
    XCTAssertEqual(row.ratio, 0)
    XCTAssertEqual(row.capacityText, "0 B / 100 B")
    XCTAssertEqual(row.voiceOverValue, "0 B / 100 B，已用 0%")
  }

  private func makeService(superUser: Bool = true) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://status-dashboard-tests.local"
    service.tokenForTesting = superUser ? "dashboard-token" : "manage-token"
    service.currentUserForTesting = Token(
      access_token: service.tokenForTesting ?? "",
      token_type: "bearer",
      super_user: FlexibleBool(superUser),
      permissions: superUser ? nil : [UserPermissionKey.manage.rawValue: true],
      user_name: superUser ? "dashboard-admin" : "dashboard-manager",
      avatar: nil
    )
    return service
  }

  func testManageOnlyHidesDashboardAndDoesNotRequest() async {
    let service = makeService(superUser: false)
    let viewModel = StatusViewModel(apiService: service)

    XCTAssertFalse(viewModel.canRequestSuperUserEndpoints)
    await viewModel.refreshAllData()

    // manage-only 不请求任何 Dashboard 数据，三项保持空，View 侧整组隐藏。
    XCTAssertNil(viewModel.statistic)
    XCTAssertNil(viewModel.storage)
    XCTAssertNil(viewModel.downloader)
    XCTAssertTrue(StatusDashboardURLProtocol.stub.requestPaths().isEmpty)
  }

  func testPollingRefreshesOnlyLiveMetricsAndExplicitRefreshRechecksAll() async {
    let model = StatusViewModel(apiService: makeService())
    await model.refreshAllData()
    await model.refreshAllData(isPolling: true)
    await model.refreshAllData(isPolling: true)
    await model.refreshAllData()
    let paths = StatusDashboardURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/downloader" }.count, 4)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/storage" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/statistic" }.count, 2)
  }

  func testPollRetriesFailedForcedRefreshBeforeCachedSnapshotExpires() async {
    for endpoint in ["storage", "statistic"] {
      let stub = StatusDashboardURLProtocol.stub
      stub.reset()
      let path = "/api/v1/dashboard/" + endpoint
      let model = StatusViewModel(apiService: makeService())
      await model.refreshAllData()
      stub.setStatusCode(for: path, 500)
      await model.refreshAllData()
      XCTAssertNotNil(model.refreshFailureReason)
      await model.refreshAllData(isPolling: true)
      XCTAssertNotNil(model.refreshFailureReason, "旧值不能证明服务已恢复")
      XCTAssertEqual(stub.requestPaths().filter { $0 == path }.count, 3)
      stub.setStatusCode(for: path, 200)
      await model.refreshAllData(isPolling: true)
      XCTAssertNil(model.refreshFailureReason)
      await model.refreshAllData(isPolling: true)
      XCTAssertEqual(stub.requestPaths().filter { $0 == path }.count, 4)
    }
  }

  func testPartialFailureKeepsPreviousCompleteSnapshot() async throws {
    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)

    await viewModel.refreshAllData()
    XCTAssertEqual(viewModel.unavailableValueText, "未获取")
    XCTAssertEqual(viewModel.statistic?.movie_count, 2)
    XCTAssertEqual(viewModel.storage?.total_storage, 100)
    XCTAssertEqual(viewModel.downloader?.download_speed, 7)

    StatusDashboardURLProtocol.stub.setStatusCode(
      for: "/api/v1/dashboard/storage", 500)
    await viewModel.refreshAllData()

    XCTAssertEqual(viewModel.refreshFailureReason, "服务器暂时不可用，正在自动重试")
    // 任一失败整组不发布：三个值都保留上一完整快照，不形成混合快照
    XCTAssertEqual(viewModel.statistic?.movie_count, 2)
    XCTAssertEqual(viewModel.storage?.total_storage, 100)
    XCTAssertEqual(viewModel.downloader?.download_speed, 7)
    XCTAssertEqual(viewModel.unavailableValueText, "未获取")
  }

  func testBadResponseMarksPreviousSnapshotUntilRecovery() async {
    let model = StatusViewModel(apiService: makeService())
    let stub = StatusDashboardURLProtocol.stub
    await model.refreshAllData()
    XCTAssertEqual(model.statistic?.movie_count, 2)
    stub.setBody(for: "/api/v1/dashboard/statistic", #"{"movie_count":9}"#)
    for body in ["invalid", #"{"success":false,"message":"不可用"}"#] {
      stub.setBody(for: "/api/v1/dashboard/storage", body)
      await model.refreshAllData()
      XCTAssertEqual(model.refreshFailureReason, "更新失败，正在自动重试")
      XCTAssertEqual(model.statistic?.movie_count, 2)
      XCTAssertEqual(model.storage?.total_storage, 100)
    }
    stub.reset()
    await model.refreshAllData()
    XCTAssertNil(model.refreshFailureReason)
  }

  func testFirstLoadPartialFailurePublishesNothing() async throws {
    StatusDashboardURLProtocol.stub.setStatusCode(
      for: "/api/v1/dashboard/storage", 500)

    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)
    XCTAssertEqual(viewModel.unavailableValueText, "正在获取…")

    await viewModel.refreshAllData()

    XCTAssertEqual(viewModel.unavailableValueText, "未获取")
    XCTAssertEqual(viewModel.refreshFailureReason, "服务器暂时不可用，正在自动重试")
    XCTAssertNil(viewModel.statistic)
    XCTAssertNil(viewModel.storage)
    XCTAssertNil(viewModel.downloader)

    StatusDashboardURLProtocol.stub.setStatusCode(for: "/api/v1/dashboard/storage", 200)
    await viewModel.refreshAllData()
    XCTAssertNil(viewModel.refreshFailureReason)

    XCTAssertEqual(viewModel.statistic?.movie_count, 2)
    XCTAssertEqual(viewModel.storage?.total_storage, 100)
    XCTAssertEqual(viewModel.downloader?.download_speed, 7)
  }

  func testInitialLoadingTextRemainsUntilCompleteSnapshotArrives() async throws {
    StatusDashboardURLProtocol.stub.setDownloaderDelay(nanoseconds: 500_000_000)

    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)

    let task = Task { await viewModel.refreshAllData() }
    try await waitUntil("downloader request in flight") {
      StatusDashboardURLProtocol.stub.requestPaths().contains("/api/v1/dashboard/downloader")
    }

    XCTAssertEqual(viewModel.unavailableValueText, "正在获取…")
    XCTAssertNil(viewModel.statistic)
    XCTAssertNil(viewModel.storage)
    XCTAssertNil(viewModel.downloader)

    await task.value

    XCTAssertEqual(viewModel.unavailableValueText, "未获取")
    XCTAssertEqual(viewModel.statistic?.movie_count, 2)
    XCTAssertEqual(viewModel.storage?.total_storage, 100)
    XCTAssertEqual(viewModel.downloader?.download_speed, 7)
  }

  func testStatisticMissingFieldStillPublishesWholeDashboard() async throws {
    // 后端统计响应缺 tv_count/episode_count：视作 0/未获取，不得让整组三连取失败。
    StatusDashboardURLProtocol.stub.setBody(
      for: "/api/v1/dashboard/statistic", #"{"movie_count":2}"#)

    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)

    await viewModel.refreshAllData()

    XCTAssertEqual(viewModel.statistic?.movie_count, 2)
    XCTAssertEqual(viewModel.statistic?.tv_count, 0)
    XCTAssertNil(viewModel.statistic?.episode_count)
    // 同批的存储/下载器照常发布，未被统计缺键拖累。
    XCTAssertEqual(viewModel.storage?.total_storage, 100)
    XCTAssertEqual(viewModel.downloader?.download_speed, 7)
  }

  func testDownloaderMissingFieldStillPublishesWholeDashboard() async throws {
    // 无下载器/离线/旧版本响应可能只给部分速度字段。
    StatusDashboardURLProtocol.stub.setBody(
      for: "/api/v1/dashboard/downloader", #"{"download_speed":7}"#)

    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)

    await viewModel.refreshAllData()

    XCTAssertEqual(viewModel.downloader?.download_speed, 7)
    XCTAssertEqual(viewModel.downloader?.upload_speed, 0)
    XCTAssertEqual(viewModel.downloader?.download_size, 0)
    XCTAssertEqual(viewModel.downloader?.upload_size, 0)
    XCTAssertEqual(viewModel.downloader?.free_space, 0)
    XCTAssertEqual(viewModel.statistic?.movie_count, 2)
    XCTAssertEqual(viewModel.storage?.total_storage, 100)
  }

  func testSessionChangeDoesNotPublishResults() async throws {
    StatusDashboardURLProtocol.stub.setDownloaderDelay(nanoseconds: 500_000_000)

    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)

    let task = Task { await viewModel.refreshAllData() }
    try await waitUntil("downloader request in flight") {
      StatusDashboardURLProtocol.stub.requestPaths().contains("/api/v1/dashboard/downloader")
    }

    // 请求在途时切换会话：结果不得发布到新会话
    service.tokenForTesting = "other-token"
    await task.value

    XCTAssertFalse(viewModel.hasCompletedInitialLoad)
    XCTAssertNil(viewModel.statistic)
    XCTAssertNil(viewModel.storage)
    XCTAssertNil(viewModel.downloader)
  }

  func testCancellationDoesNotPublishResults() async throws {
    StatusDashboardURLProtocol.stub.setDownloaderDelay(nanoseconds: 500_000_000)

    let service = makeService()
    let viewModel = StatusViewModel(apiService: service)

    let task = Task { await viewModel.refreshAllData() }
    try await waitUntil("downloader request in flight") {
      StatusDashboardURLProtocol.stub.requestPaths().contains("/api/v1/dashboard/downloader")
    }

    task.cancel()
    await task.value

    XCTAssertFalse(viewModel.hasCompletedInitialLoad)
    XCTAssertNil(viewModel.statistic)
    XCTAssertNil(viewModel.storage)
    XCTAssertNil(viewModel.downloader)
  }

  private func waitUntil(
    _ description: String,
    timeoutNanoseconds: UInt64 = 1_500_000_000,
    predicate: @escaping @MainActor () -> Bool
  ) async throws {
    let start = ContinuousClock.now
    while !predicate() {
      if start.duration(to: .now) > .nanoseconds(Int64(timeoutNanoseconds)) {
        XCTFail("Timed out waiting for \(description)")
        return
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }
}

private final class StatusDashboardURLProtocolStub: @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var statusCodes: [String: Int] = [:]
  private var bodyOverrides: [String: String] = [:]
  private var downloaderDelayNanoseconds: UInt64 = 0

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    paths = []
    statusCodes = [:]
    bodyOverrides = [:]
    downloaderDelayNanoseconds = 0
  }

  func setStatusCode(for path: String, _ statusCode: Int) {
    lock.lock()
    defer { lock.unlock() }
    statusCodes[path] = statusCode
  }

  func setBody(for path: String, _ body: String) {
    lock.lock()
    defer { lock.unlock() }
    bodyOverrides[path] = body
  }

  func bodyOverride(for path: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return bodyOverrides[path]
  }

  func setDownloaderDelay(nanoseconds: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    downloaderDelayNanoseconds = nanoseconds
  }

  func requestPaths() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return paths
  }

  func statusCode(for path: String) -> Int? {
    lock.lock()
    defer { lock.unlock() }
    return statusCodes[path]
  }

  func downloaderDelayNanosecondsValue() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return downloaderDelayNanoseconds
  }

  func record(path: String) {
    lock.lock()
    defer { lock.unlock() }
    paths.append(path)
  }
}

private final class StatusDashboardURLProtocol: URLProtocol {
  static let stub = StatusDashboardURLProtocolStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "status-dashboard-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let path = url.path
    Self.stub.record(path: path)

    if path == "/api/v1/dashboard/downloader" {
      let delay = Self.stub.downloaderDelayNanosecondsValue()
      if delay > 0 {
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) {
          self.respond(statusCode: 200, body: Self.downloaderJSON)
        }
        return
      }
    }

    switch path {
    case "/api/v1/dashboard/statistic":
      respond(
        statusCode: Self.stub.statusCode(for: path) ?? 200,
        body: Self.stub.bodyOverride(for: path) ?? Self.statisticJSON)
    case "/api/v1/dashboard/storage":
      respond(
        statusCode: Self.stub.statusCode(for: path) ?? 200,
        body: Self.stub.bodyOverride(for: path) ?? Self.storageJSON)
    case "/api/v1/dashboard/downloader":
      respond(
        statusCode: Self.stub.statusCode(for: path) ?? 200,
        body: Self.stub.bodyOverride(for: path) ?? Self.downloaderJSON)
    default:
      respond(statusCode: 200, body: "{}")
    }
  }

  override func stopLoading() {}

  private static let statisticJSON = #"{"movie_count":2,"tv_count":3,"episode_count":4}"#
  private static let storageJSON = #"{"total_storage":100,"used_storage":40}"#
  private static let downloaderJSON =
    #"{"download_speed":7,"upload_speed":1,"download_size":20,"upload_size":2,"free_space":60}"#

  private func respond(statusCode: Int, body: String) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
