import Foundation
import XCTest

/// 搜索页这几处接线是 develop 侧会话架构加的，变基时被整段覆盖丢掉过一次。
/// `SearchView` 是 SwiftUI 视图，接线本身没法在单测里跑起来，这里按源码断言盯住。
final class SearchViewSessionHooksTests: XCTestCase {
  private static let path = "MoviePilot-TV/Views/Pages/SearchView.swift"

  func testSearchViewReloadsSitesWhenTheSourceChangesInSource() throws {
    let source = try Self.source(at: Self.path)
    XCTAssertTrue(
      source.contains(".onChange(of: apiService.accessPolicy.searchSiteSource)"),
      "站点来源变化（版本补核完成或服务器升级）后，搜索页必须重取站点列表")
  }

  func testSearchViewKeepsForegroundGatesInSource() throws {
    let source = try Self.source(at: Self.path)
    XCTAssertTrue(
      source.contains(".task(id: isSelected && scenePhase == .active)"),
      "站点列表与权限归一化只能在搜索页真正在前台时跑")
    XCTAssertTrue(
      source.contains("isForeground: isSelected && scenePhase == .active"),
      "热门行不能在后台用用户身份发请求：认证恢复失败会投到一个看不见的页面上")
  }

  func testSearchViewUsesTheFilteredNavigationResetInSource() throws {
    let source = try Self.source(at: Self.path)
    XCTAssertTrue(
      source.contains(".onReceive(apiService.navigationResets)"),
      "导航重置要带 isValid 过滤，旧实例排在主队列里的通知不能触发")
    XCTAssertFalse(
      source.contains("publisher(for: .imageNavigationPresentationWillReset"),
      "不要退回裸 NotificationCenter 订阅")
  }

  private static func source(at path: String) throws -> String {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: repositoryRoot.appendingPathComponent(path))
  }
}
