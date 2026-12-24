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

  func testSceneIDsAreUnique() {
    let ids = UIPreviewScene.all.map(\.id)
    XCTAssertEqual(Set(ids).count, ids.count)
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

  func testOverrideMatchesMethodAndPrefix() {
    func request(_ method: String, _ path: String) -> UIPreviewRequest {
      var request = URLRequest(url: URL(string: UIPreviewBackend.serverURL + path)!)
      request.httpMethod = method
      return UIPreviewRequest(request)
    }
    let prefix = UIPreviewOverride(pattern: "/media/*", reply: .offline)
    XCTAssertTrue(prefix.matches(request("GET", "/api/v1/media/693134?title=1")))
    XCTAssertFalse(prefix.matches(request("GET", "/api/v1/mediaserver/latest")))
    let login = UIPreviewOverride(pattern: "POST /login/access-token", reply: .offline)
    XCTAssertTrue(login.matches(request("POST", "/api/v1/login/access-token")))
    XCTAssertFalse(login.matches(request("GET", "/api/v1/login/access-token")))
    XCTAssertTrue(UIPreviewOverride(pattern: "/Videos/*", reply: .never).matches(request("GET", "/Videos/1/stream")))
  }
}
