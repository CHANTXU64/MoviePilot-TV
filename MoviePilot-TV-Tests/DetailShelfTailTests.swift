import Foundation
import XCTest

@testable import MoviePilot_TV

// MARK: - URLProtocol stub：按路径返回排队响应，可把请求挂住

private struct ShelfTailStubResponse: Sendable {
  let statusCode: Int
  let body: String
  /// 挂住：不回调也不结束，只有分页器取消时才结束，用来停在「加载更多」在途状态。
  var holds = false
}

private actor ShelfTailStub {
  private var queues: [String: [ShelfTailStubResponse]] = [:]
  private var counts: [String: Int] = [:]

  func reset() {
    queues.removeAll()
    counts.removeAll()
  }

  /// `key` 按路径前缀匹配：分页请求的页码在查询参数里，路径本身固定。
  func setResponses(_ responses: [ShelfTailStubResponse], forPath key: String) {
    queues[key] = responses
    counts[key] = 0
  }

  func requestCount(forPath key: String) -> Int { counts[key, default: 0] }

  func response(for request: URLRequest) async throws -> ShelfTailStubResponse {
    guard let url = request.url,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { throw URLError(.badURL) }
    let path = components.path
    guard let key = queues.keys.first(where: { path.hasPrefix($0) }) else {
      return ShelfTailStubResponse(statusCode: 200, body: "[]")
    }
    let index = counts[key, default: 0]
    counts[key] = index + 1
    let queue = queues[key] ?? []
    guard !queue.isEmpty else { return ShelfTailStubResponse(statusCode: 200, body: "[]") }
    return index < queue.count ? queue[index] : queue[queue.count - 1]
  }
}

private final class ShelfTailURLProtocol: URLProtocol, @unchecked Sendable {
  static let stub = ShelfTailStub()

  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "shelf-tail.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let box = ShelfTailClientBox(protocolInstance: self, client: client)
    loadingTask = Task {
      do {
        let stub = try await ShelfTailURLProtocol.stub.response(for: box.request)
        guard !stub.holds else { return }
        guard !Task.isCancelled else { return }
        box.succeed(stub)
      } catch {
        guard !Task.isCancelled else { return }
        box.fail(error)
      }
    }
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class ShelfTailClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?
  let request: URLRequest

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
    self.request = protocolInstance.request
  }

  func succeed(_ stub: ShelfTailStubResponse) {
    guard let url = request.url else { return }
    let response = HTTPURLResponse(
      url: url,
      statusCode: stub.statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: Data(stub.body.utf8))
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}

// MARK: - Fixtures

private let shelfTailRecommendPath = "/api/v1/tmdb/recommend/603/电影"

private let shelfTailDetailJSON =
  #"{"tmdb_id": 603, "source": "themoviedb", "title": "测试片", "type": "电影", "year": "2026", "poster_path": "/p.jpg", "popularity": 40}"#

private func shelfTailMediaJSON(id: Int, title: String) -> String {
  """
  [
    {"tmdb_id": \(id), "source": "themoviedb", "title": "\(title)", "type": "电影", "year": "2026", "poster_path": "/p\(id).jpg", "popularity": 10}
  ]
  """
}

private func decodeShelfTailMedia(json: String) throws -> MediaInfo {
  let parsed = try JSONDecoder().decode(MediaInfoJSON.self, from: Data(json.utf8))
  return MediaInfo(json: parsed)
}

@MainActor
private func configureShelfTailSession(_ service: APIService) {
  service.baseURLForTesting = "http://shelf-tail.local"
  service.tokenForTesting = "shelf-tail-token"
  service.currentUserForTesting = Token(
    access_token: "shelf-tail-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: [
      "discovery": true,
      "search": true,
      "subscribe": false,
      "manage": false,
      "admin": false,
    ],
    user_id: 603,
    user_name: "shelf-tail-user",
    avatar: nil
  )
}

@MainActor
private func waitUntilShelfTail(
  _ condition: () -> Bool,
  timeout: TimeInterval = 5,
  file: StaticString = #filePath,
  line: UInt = #line
) async {
  let deadline = Date().addingTimeInterval(timeout)
  while !condition() && Date() < deadline {
    try? await Task.sleep(for: .milliseconds(50))
  }
  if !condition() {
    XCTFail("等待条件超时", file: file, line: line)
  }
}

// MARK: - 测试

@MainActor
final class DetailShelfTailTests: XCTestCase {
  override func setUp() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ShelfTailURLProtocol.self))
    await ShelfTailURLProtocol.stub.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(ShelfTailURLProtocol.self)
  }

  /// 加载中优先于错误；只有失败过、又不在加载时才是重试。
  func testResolvePrefersLoadingThenRetry() {
    XCTAssertEqual(DetailShelfTail.resolve(isLoadingMore: true, hasError: true), .loading)
    XCTAssertEqual(DetailShelfTail.resolve(isLoadingMore: true, hasError: false), .loading)
    XCTAssertEqual(DetailShelfTail.resolve(isLoadingMore: false, hasError: true), .retry)
    XCTAssertEqual(DetailShelfTail.resolve(isLoadingMore: false, hasError: false), .none)
  }

  /// 出栈时行尾停在最后一帧：取消分页复位了实时状态，冻结值仍是在途的加载指示。
  func testCancelForPopKeepsShelfTailOnLastFrame() async throws {
    let service = APIService.isolatedTestingInstance()
    configureShelfTailSession(service)
    await ShelfTailURLProtocol.stub.setResponses(
      [ShelfTailStubResponse(statusCode: 200, body: shelfTailMediaJSON(id: 11, title: "推荐片"))],
      forPath: shelfTailRecommendPath
    )

    let media = try decodeShelfTailMedia(json: shelfTailDetailJSON)
    let viewModel = MediaDetailViewModel(detail: media, apiService: service)
    viewModel.applyFullDetail(media)
    await waitUntilShelfTail {
      viewModel.recommendPaginator.items.count == 1 && !viewModel.recommendPaginator.isLoadingMore
    }

    // 第二页挂住，让行尾停在「加载中」。
    await ShelfTailURLProtocol.stub.setResponses(
      [ShelfTailStubResponse(statusCode: 200, body: "[]", holds: true)],
      forPath: shelfTailRecommendPath
    )
    let load = Task { await viewModel.recommendPaginator.loadMore() }
    await waitUntilShelfTail { viewModel.recommendPaginator.isLoadingMore }
    XCTAssertEqual(viewModel.shelfTail(for: viewModel.recommendPaginator), .loading)

    viewModel.cancelForPop()
    XCTAssertFalse(viewModel.recommendPaginator.isLoadingMore, "取消分页后实时状态已复位")
    XCTAssertEqual(
      viewModel.shelfTail(for: viewModel.recommendPaginator), .loading,
      "退场帧仍显示离开前的加载指示")

    // 目标交接替换来源页的分支没有一次性标记：重复调用不能拿取消后的实时值覆盖冻结值。
    viewModel.cancelForPop()
    XCTAssertEqual(
      viewModel.shelfTail(for: viewModel.recommendPaginator), .loading,
      "重复离场不覆盖冻结值")
    load.cancel()
  }

  /// 重试已经排队、页面随即出栈：排队的任务开始时必须复核，不能再发请求。
  func testQueuedRetryDoesNotStartAfterPop() async throws {
    let service = APIService.isolatedTestingInstance()
    configureShelfTailSession(service)
    await ShelfTailURLProtocol.stub.setResponses(
      [ShelfTailStubResponse(statusCode: 200, body: shelfTailMediaJSON(id: 11, title: "推荐片"))],
      forPath: shelfTailRecommendPath
    )

    let media = try decodeShelfTailMedia(json: shelfTailDetailJSON)
    let viewModel = MediaDetailViewModel(detail: media, apiService: service)
    viewModel.applyFullDetail(media)
    await waitUntilShelfTail {
      viewModel.recommendPaginator.items.count == 1 && !viewModel.recommendPaginator.isLoading
    }

    await ShelfTailURLProtocol.stub.setResponses(
      [ShelfTailStubResponse(statusCode: 500, body: "{}")],
      forPath: shelfTailRecommendPath
    )
    for _ in 0..<3 { await viewModel.recommendPaginator.loadMore() }
    XCTAssertTrue(viewModel.recommendPaginator.hasError)

    let before = await ShelfTailURLProtocol.stub.requestCount(forPath: shelfTailRecommendPath)
    let retry = viewModel.retryShelf(viewModel.recommendPaginator)
    viewModel.cancelForPop()
    await retry?.value

    let after = await ShelfTailURLProtocol.stub.requestCount(forPath: shelfTailRecommendPath)
    XCTAssertEqual(after, before, "出栈后排队中的重试不能再发请求")
  }

  /// 连续失败到上限后行尾给出重试；手动重试能从当前游标继续，出栈后不再发请求。
  func testRetryShelfResumesAfterErrorLimit() async throws {
    let service = APIService.isolatedTestingInstance()
    configureShelfTailSession(service)
    await ShelfTailURLProtocol.stub.setResponses(
      [ShelfTailStubResponse(statusCode: 200, body: shelfTailMediaJSON(id: 11, title: "推荐片"))],
      forPath: shelfTailRecommendPath
    )

    let media = try decodeShelfTailMedia(json: shelfTailDetailJSON)
    let viewModel = MediaDetailViewModel(detail: media, apiService: service)
    viewModel.applyFullDetail(media)
    await waitUntilShelfTail {
      viewModel.recommendPaginator.items.count == 1 && !viewModel.recommendPaginator.isLoading
    }

    // 接下来三批失败，第四批恢复。
    await ShelfTailURLProtocol.stub.setResponses(
      [
        ShelfTailStubResponse(statusCode: 500, body: "{}"),
        ShelfTailStubResponse(statusCode: 500, body: "{}"),
        ShelfTailStubResponse(statusCode: 500, body: "{}"),
        ShelfTailStubResponse(statusCode: 200, body: shelfTailMediaJSON(id: 12, title: "下一页")),
      ],
      forPath: shelfTailRecommendPath
    )
    for _ in 0..<3 {
      await viewModel.recommendPaginator.loadMore()
    }
    XCTAssertTrue(viewModel.recommendPaginator.hasError)
    XCTAssertFalse(viewModel.recommendPaginator.hasMore, "连续失败到上限后不再自动加载")
    XCTAssertEqual(viewModel.shelfTail(for: viewModel.recommendPaginator), .retry)

    let retry = viewModel.retryShelf(viewModel.recommendPaginator)
    await retry?.value
    XCTAssertEqual(viewModel.recommendPaginator.items.count, 2)
    XCTAssertFalse(viewModel.recommendPaginator.hasError)
    XCTAssertEqual(viewModel.shelfTail(for: viewModel.recommendPaginator), .none)

    viewModel.cancelForPop()
    XCTAssertNil(viewModel.retryShelf(viewModel.recommendPaginator), "出栈后不再发重试请求")
  }
}
