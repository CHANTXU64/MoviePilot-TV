import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// 预览目录自己的检查。画面对不对靠打开场景看，这里只保证场景能打开、测试不会误用假服务器。
@MainActor
final class UIPreviewModeTests: XCTestCase {
  func testTestHostNeverUsesPreviewBackend() {
    XCTAssertFalse(UIPreviewMode.isEnabled)
    let protocols = URLSessionConfiguration.default.protocolClasses ?? []
    XCTAssertFalse(protocols.contains { $0 == UIPreviewURLProtocol.self })
  }

  /// 文档配图从场景里挑，写错场景编号时一取清单就停下。
  func testSceneIDsAreUnique() {
    let ids = UIPreviewScene.catalog.map(\.id)
    XCTAssertEqual(Set(ids).count, ids.count)
  }

  /// 首页、详情页、订阅和收藏都按同一份入库和进度说话。
  func testLibraryProgressIsPossible() throws {
    for id in UIPreviewLibrary.inLibrary { XCTAssertNotNil(UIPreviewLibrary.title(id), "\(id)") }
    for (id, episode) in UIPreviewLibrary.watching {
      let title = try XCTUnwrap(UIPreviewLibrary.title(id))
      XCTAssertLessThanOrEqual(episode.1, UIPreviewLibrary.episodesInLibrary(title, season: episode.0), title.title)
    }
  }

  /// 二级页的参数由正式模型解码，字段改名或类型变化时在这里就能发现。
  func testEveryPageSceneCanBePushed() {
    for scene in UIPreviewScene.all {
      guard case .page(let push) = scene.opening else { continue }
      let navigation = ImageNavigationCoordinator(apiService: .detailTestingInstance())
      push(navigation)
      XCTAssertFalse(navigation.path.isEmpty, scene.id)
    }
  }

  private func request(_ method: String, _ path: String) -> UIPreviewRequest {
    var request = URLRequest(url: URL(string: UIPreviewBackend.serverURL + path)!)
    request.httpMethod = method
    return UIPreviewRequest(request)
  }

  func testOverrideMatchesMethodAndPrefix() {
    let prefix = UIPreviewOverride(pattern: "/media/*", reply: .offline)
    XCTAssertTrue(prefix.matches(request("GET", "/api/v1/media/693134?title=1")))
    XCTAssertFalse(prefix.matches(request("GET", "/api/v1/mediaserver/latest")))
    let login = UIPreviewOverride(pattern: "POST /login/access-token", reply: .offline)
    XCTAssertTrue(login.matches(request("POST", "/api/v1/login/access-token")))
    XCTAssertFalse(login.matches(request("GET", "/api/v1/login/access-token")))
    XCTAssertTrue(UIPreviewOverride(pattern: "/Videos/*", reply: .never).matches(request("GET", "/Videos/1/stream")))
  }

  func testOverrideMatchesQueryAfterQuestionMark() {
    let version = UIPreviewOverride(pattern: "/Videos/*?693134-v1", reply: .offline)
    XCTAssertTrue(version.matches(request("GET", "/Videos/693134/stream.mkv?MediaSourceId=693134-v1")))
    XCTAssertFalse(version.matches(request("GET", "/Videos/693134/stream.mkv?MediaSourceId=693134-v0")))
    XCTAssertFalse(version.matches(request("GET", "/Videos/693134/stream.mkv")))
  }

  /// 刷新失败的场景靠第一次成功、之后失败；换场景要重新算起。
  func testAfterFirstRepliesOnlyFromSecondRequest() {
    defer { UIPreviewBackend.use([]) }
    let list = request("GET", "/api/v1/subscribe/")
    for _ in 0..<2 {
      UIPreviewBackend.use([UIPreviewOverride(pattern: "GET /subscribe/", reply: .afterFirst(.offline))])
      guard case .data = UIPreviewBackend.reply(to: list) else { return XCTFail("第一次应该照默认的回") }
      guard case .failure = UIPreviewBackend.reply(to: list) else { return XCTFail("第二次应该失败") }
    }
  }

  /// 试看整理完的场景靠第一次查到在整理、之后查不到。
  func testOnlyFirstFallsBackToDefaultFromSecondRequest() {
    defer { UIPreviewBackend.use([]) }
    let list = request("GET", "/api/v1/subscribe/")
    UIPreviewBackend.use([UIPreviewOverride(pattern: "GET /subscribe/", reply: .onlyFirst(.offline))])
    guard case .failure = UIPreviewBackend.reply(to: list) else { return XCTFail("第一次应该失败") }
    guard case .data = UIPreviewBackend.reply(to: list) else { return XCTFail("第二次应该照默认的回") }
  }

  func testCutOffKeepsVideoButStopsPartway() {
    defer { UIPreviewBackend.use([]) }
    UIPreviewBackend.use([UIPreviewOverride(pattern: "/Videos/*", reply: .cutOff(0.4))])
    var video = URLRequest(url: URL(string: UIPreviewBackend.mediaServerURL + "/Videos/693134/stream.mkv")!)
    video.httpMethod = "GET"
    guard case .file(_, _, let readable) = UIPreviewBackend.reply(to: UIPreviewRequest(video)) else {
      return XCTFail("应该还是那个视频文件")
    }
    XCTAssertEqual(readable, 0.4)
  }

  /// App 改完订阅会马上读回来核对，新加的规则也一样；假服务器要记得住，换场景再忘掉。
  func testBackendRemembersAddedRuleGroupUntilNextScene() throws {
    func groupNames() throws -> [String] {
      guard case .data(let data, _, _, _) = UIPreviewBackend.reply(to: request("GET", "/api/v1/system/setting/UserFilterRuleGroups")) else { return [] }
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let value = try XCTUnwrap((json["data"] as? [String: Any])?["value"] as? [[String: Any]])
      return value.compactMap { $0["name"] as? String }
    }
    defer { UIPreviewBackend.use([]) }
    UIPreviewBackend.use([])
    let original = try groupNames()
    var add = URLRequest(url: URL(string: UIPreviewBackend.serverURL + "/api/v1/rule/groups")!)
    add.httpMethod = "POST"
    add.httpBody = try JSONEncoder().encode(EpisodeTrialFilterProvisioning.group)
    _ = UIPreviewBackend.reply(to: UIPreviewRequest(add))
    XCTAssertEqual(try groupNames(), original + [EpisodeTrialFilterProvisioning.groupName])
    UIPreviewBackend.use([])
    XCTAssertEqual(try groupNames(), original)
  }
}
