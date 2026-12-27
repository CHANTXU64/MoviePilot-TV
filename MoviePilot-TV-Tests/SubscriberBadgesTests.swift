import XCTest

@testable import MoviePilot_TV

/// 卡片右上角标出订阅是谁加的：只给管理员看，能分出用户、插件和外部名字。
@MainActor
final class SubscriberBadgesTests: XCTestCase {
  private let stub = StubBackend()

  override func setUp() {
    super.setUp()
    SubscriberBadgesURLProtocol.backend = stub
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriberBadgesURLProtocol.self))
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(SubscriberBadgesURLProtocol.self)
    super.tearDown()
  }

  private func makeService(isAdministrator: Bool = true) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://subscriber-badges.local/mp"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(isAdministrator),
      permissions: ["subscribe": true], user_id: 1, user_name: "me", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    return service
  }

  private static let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData {
    UIColor.red.setFill()
    $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
  }

  func testClassifiesUsersPluginsAndExternalNames() async throws {
    stub.json["/user/"] = """
      [{"name":"me","avatar":"data:image/png;base64,\(Self.png.base64EncodedString())"},
       {"name":"妈妈","avatar":null},{"name":"爸爸","avatar":"https://subscriber-badges.local/broken.png"},{"avatar":"没有名字"}]
      """
    stub.json["/plugin/"] = #"[{"plugin_name":"榜单订阅","plugin_icon":"rank a.png"},{"plugin_name":"没图标"},{"id":"x"}]"#
    stub.images["/mp/plugin_icon/rank a.png"] = Self.png
    let badges = SubscriberBadges(apiService: makeService())

    await badges.load(names: ["me", "妈妈", "爸爸", "榜单订阅", "没图标", "Seerr"])

    XCTAssertEqual(badges.badges.mapValues(\.kind), [
      "me": .user, "妈妈": .user, "爸爸": .user, "榜单订阅": .plugin, "没图标": .plugin, "Seerr": .other,
    ])
    XCTAssertEqual(
      Set(badges.badges.values.filter { $0.image != nil }.map(\.name)), ["me", "榜单订阅"], "读不出来的头像画首字")
    XCTAssertEqual(stub.queries["/plugin/"], ["state=installed"])
    XCTAssertEqual(badges.badge(for: Subscribe(id: 1, name: "某剧", type: "电视剧", username: " 妈妈 "))?.name, "妈妈")
    XCTAssertNil(badges.badge(for: Subscribe(id: 2, name: "某剧", type: "电视剧", username: "")))

    let own = badges.badges["me"]
    await badges.load(names: ["me"])
    XCTAssertEqual(badges.badges, ["me": try XCTUnwrap(own)], "服务器有几个用户时，只有自己的订阅也标")
    XCTAssertEqual(stub.queries["/user/"]?.count, 1, "10 分钟内不重读")
  }

  func testSingleUserIsUnmarkedUntilAnotherSourceAppears() async {
    stub.json["/user/"] = #"[{"name":"me"}]"#
    let badges = SubscriberBadges(apiService: makeService())
    await badges.load(names: ["me"])
    XCTAssertTrue(badges.badges.isEmpty)
    XCTAssertNil(stub.queries["/plugin/"], "都是用户时不读插件")

    await badges.load(names: ["me", "榜单订阅"])
    XCTAssertEqual(badges.badges.mapValues(\.kind), ["me": .user, "榜单订阅": .other], "插件列表读不到时按外部名字标")
  }

  func testUserListFailureStillTellsSeveralSourcesApartAndIsRetried() async {
    stub.json["/plugin/"] = #"[{"plugin_name":"榜单订阅","plugin_icon":"rank a.png"}]"#
    stub.images["/mp/plugin_icon/rank a.png"] = Self.png
    let badges = SubscriberBadges(apiService: makeService())
    await badges.load(names: ["me"])
    XCTAssertTrue(badges.badges.isEmpty, "只有一个来源时，不知道服务器上有没有别人")

    await badges.load(names: ["me", "妈妈", "榜单订阅"])
    XCTAssertEqual(badges.badges.mapValues(\.kind), ["me": .other, "妈妈": .other, "榜单订阅": .plugin])
    XCTAssertEqual(badges.badges(for: ["me", "妈妈"]).count, 2, "筛选菜单照常能用")

    stub.json["/user/"] = """
      [{"name":"me","avatar":"data:image/png;base64,\(Self.png.base64EncodedString())"},{"name":"妈妈"}]
      """
    await badges.load(names: ["me", "妈妈", "榜单订阅"])
    XCTAssertEqual(badges.badges.mapValues(\.kind), ["me": .user, "妈妈": .user, "榜单订阅": .plugin])
    XCTAssertNotNil(badges.badges["me"]?.image, "读到以后换成头像")
  }

  func testFailedRereadKeepsMarkedAvatarsAndIcons() async {
    stub.json["/user/"] = """
      [{"name":"me","avatar":"data:image/png;base64,\(Self.png.base64EncodedString())"},{"name":"妈妈"}]
      """
    stub.json["/plugin/"] = #"[{"plugin_name":"榜单订阅","plugin_icon":"rank a.png"}]"#
    stub.images["/mp/plugin_icon/rank a.png"] = Self.png
    let service = makeService()
    let badges = SubscriberBadges(apiService: service)
    await badges.load(names: ["me", "榜单订阅"])
    let marked = badges.badges
    XCTAssertEqual(marked.values.filter { $0.image != nil }.count, 2)

    stub.json = [:]
    service.sessionScope.serverUsersCache.invalidateAll()
    service.sessionScope.installedPluginsCache.invalidateAll()
    await badges.load(names: ["me", "榜单订阅", "Seerr"])
    XCTAssertEqual(stub.queries["/user/"]?.count, 2)
    XCTAssertEqual(badges.badges["me"], marked["me"])
    XCTAssertEqual(badges.badges["榜单订阅"], marked["榜单订阅"])
    XCTAssertEqual(badges.badges["Seerr"]?.kind, .other)
  }

  func testOrdinaryUserSendsNoRequests() async {
    stub.json["/user/"] = #"[{"name":"me"},{"name":"妈妈"}]"#
    let badges = SubscriberBadges(apiService: makeService(isAdministrator: false))
    await badges.load(names: ["me", "妈妈"])
    XCTAssertTrue(badges.badges.isEmpty)
    XCTAssertTrue(stub.queries.isEmpty)
  }

  func testPluginIconURLs() {
    let service = makeService()
    XCTAssertEqual(
      service.pluginIconURL("榜 单?.png")?.absoluteString,
      "https://subscriber-badges.local/mp/plugin_icon/%E6%A6%9C%20%E5%8D%95%3F.png")
    let remote = "https://raw.example.com/a.png?x=1&y=2"
    XCTAssertEqual(
      service.pluginIconURL(remote)?.absoluteString,
      "https://subscriber-badges.local/mp/api/v1/system/img/1?imgurl=https%3A%2F%2Fraw.example.com%2Fa.png%3Fx%3D1%26y%3D2")
    service.useImageCache = true
    XCTAssertEqual(service.pluginIconURL(remote)?.absoluteString.hasSuffix("&cache=true"), true)
    XCTAssertNil(service.pluginIconURL("  "))
  }
}

private final class StubBackend: @unchecked Sendable {
  private let lock = NSLock()
  private var _json: [String: String] = [:]
  private var _images: [String: Data] = [:]
  private var _queries: [String: [String]] = [:]
  var json: [String: String] { get { lock.withLock { _json } } set { lock.withLock { _json = newValue } } }
  var images: [String: Data] { get { lock.withLock { _images } } set { lock.withLock { _images = newValue } } }
  /// 只记后端接口。
  var queries: [String: [String]] { lock.withLock { _queries } }

  func respond(to url: URL) -> (Data, String)? {
    lock.withLock {
      let path = url.path(percentEncoded: false)
      guard let range = path.range(of: "/api/v1") else { return _images[path].map { ($0, "image/png") } }
      let endpoint = String(path[range.upperBound...])
      _queries[endpoint, default: []].append(url.query ?? "")
      return _json[endpoint].map { (Data(#"{"success":true,"data":\#($0)}"#.utf8), "application/json") }
    }
  }
}

private final class SubscriberBadgesURLProtocol: URLProtocol {
  nonisolated(unsafe) static var backend: StubBackend?

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "subscriber-badges.local" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let (data, type) = Self.backend?.respond(to: url) ?? (Data(), "")
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: type.isEmpty ? 502 : 200, httpVersion: nil, headerFields: ["Content-Type": type])
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
