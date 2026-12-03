import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaDetailPlaybackPlaceholderTests: XCTestCase {
  private static let mpBase = "https://mp.detail-placeholder.local"
  private var services: [APIService] = []

  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailPlaceholderURLProtocol.self))
    DetailPlaceholderURLProtocol.stub.reset()
  }

  override func tearDown() {
    services = []
    APIService.removeURLProtocolForTesting(DetailPlaceholderURLProtocol.self)
    DetailPlaceholderURLProtocol.stub.reset()
    super.tearDown()
  }

  /// 回前台刷新到新的后端版本时，完整详情还没应用，不能提前发起入库核对：
  /// 那会用卡片编号构造播放目标，一直沿用到完整详情核对返回，期间详情已能播也可能用错编号。
  func testSettingsRefreshBeforeFullDetailDoesNotStartLibraryCheck() async {
    let service = makeService()
    let viewModel = makeViewModel(service: service)
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    await settle()

    XCTAssertTrue(
      DetailPlaceholderURLProtocol.stub.requests().isEmpty, "完整详情应用前不应发起入库核对")
    XCTAssertNil(viewModel.inAppPlaybackTarget)
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder, "没有核对结论前只保留禁用占位")
  }

  /// 读不到媒体服务器配置时核对任务已经结束，首帧占位也必须结束：
  /// 不能留下永久禁用、无障碍状态一直报「加载中」的播放按钮。
  func testFailedLibraryCheckEndsPlayPlaceholder() async {
    DetailPlaceholderURLProtocol.stub.configure { $0.failsMediaServerConfig = true }
    let service = makeService()
    let viewModel = makeViewModel(service: service)
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    viewModel.applyFullDetail(
      MediaInfo(tmdb_id: 1, source: "themoviedb", title: "占位电影", type: "电影"))

    let cleared = await waitUntil { !viewModel.showsPlayButtonPlaceholder }
    XCTAssertTrue(cleared, "核对失败后播放按钮应回到隐藏状态，不能一直显示加载中")
    XCTAssertNil(viewModel.inAppPlaybackTarget)
    XCTAssertTrue(
      DetailPlaceholderURLProtocol.stub.requests().contains {
        $0.path == "/api/v1/system/setting/MediaServers"
      }, "失败用例必须真的走到读取媒体服务器配置")
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = Self.mpBase
    service.tokenForTesting = "mp-token"
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    services.append(service)
    return service
  }

  private func makeViewModel(service: APIService) -> MediaDetailViewModel {
    MediaDetailViewModel(
      detail: MediaInfo(tmdb_id: 1, title: "占位电影", type: "电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "emby"),
      libraryCapabilities: LibraryEntryCapabilities(
        supportsInAppPlayback: true, supportsAppLink: false))
  }

  /// 设置变化经 `receive(on: DispatchQueue.main)` 和异步核对任务投递，这里让主队列和任务都跑完。
  private func settle() async {
    for _ in 0..<6 {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async { continuation.resume() }
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
  }

  private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
  }
}

private final class DetailPlaceholderStub: @unchecked Sendable {
  struct Scenario {
    var failsMediaServerConfig = false
    var mediaServerExists = #"{"success":true,"data":{"item":{"id":"m1","server":"emby"}}}"#
  }

  private let lock = NSLock()
  private var scenario = Scenario()
  private var recorded: [URL] = []

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    scenario = Scenario()
    recorded = []
  }

  func configure(_ change: (inout Scenario) -> Void) {
    lock.lock()
    defer { lock.unlock() }
    change(&scenario)
  }

  func record(_ url: URL) -> Scenario {
    lock.lock()
    defer { lock.unlock() }
    recorded.append(url)
    return scenario
  }

  func requests() -> [URL] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }
}

private final class DetailPlaceholderURLProtocol: URLProtocol {
  static let stub = DetailPlaceholderStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "mp.detail-placeholder.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let scenario = Self.stub.record(url)
    switch url.path {
    case "/api/v1/system/setting/MediaServers":
      if scenario.failsMediaServerConfig {
        respond(statusCode: 500, body: #"{"detail":"MediaServers unavailable"}"#)
      } else {
        respond(statusCode: 200, body: #"{"value":"[]"}"#)
      }
    case "/api/v1/mediaserver/exists":
      respond(statusCode: 200, body: scenario.mediaServerExists)
    default:
      respond(statusCode: 404, body: "{}")
    }
  }

  override func stopLoading() {}

  private func respond(statusCode: Int, body: String) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: statusCode, httpVersion: nil,
        headerFields: ["Content-Type": "application/json"])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
