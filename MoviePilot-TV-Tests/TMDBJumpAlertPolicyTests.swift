import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// F-122：`getTMDBJumpTarget` 在「真正无匹配」时是否弹「未识别到此媒体的TMDB信息」，
/// 必须按调用方区分 —— 以 TMDB 为目标动作用默认（弹），识别失败可自愈的「搜索资源」不弹。
@MainActor
final class TMDBJumpAlertPolicyTests: XCTestCase {

  /// 走「清洗后标题为空」这条**不发网络请求**的早退路径抵达 no-match 分支：
  /// 「第二季」会被季数清洗规则整条剥掉，`recognizeTmdbId` 随即返回 nil。
  private func unrecognizableItem() -> MediaInfo {
    MediaInfo(title: "第二季", type: "电视剧")
  }

  func testUnrecognizedMediaNotifiesByDefault() async throws {
    let handler = MediaActionHandler()
    XCTAssertFalse(handler.showTMDBNotFoundAlert)

    let target = await handler.getTMDBJumpTarget(for: unrecognizableItem())

    XCTAssertNil(target)
    XCTAssertTrue(handler.showTMDBNotFoundAlert, "「TMDB详情页」这类调用方默认应弹提示")
  }

  func testUnrecognizedMediaCanSkipNotification() async throws {
    let handler = MediaActionHandler()
    XCTAssertFalse(handler.showTMDBNotFoundAlert)

    let target = await handler.getTMDBJumpTarget(
      for: unrecognizableItem(), notifyWhenUnrecognized: false)

    // 返回值必须与默认路径一致（否则调用方的标题兜底分支不会触发），只是不弹窗。
    XCTAssertNil(target)
    XCTAssertFalse(handler.showTMDBNotFoundAlert, "「搜索资源」自愈为标题搜索，不应弹提示")
  }

  /// 识别请求失败（网络断开）不是「媒体不存在」：以 TMDB 为目标的动作提示失败，不弹「未识别」。
  func testRecognitionFailureNotifiesTMDBTargetedCaller() async throws {
    let service = try makeFailingService()
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionFailureURLProtocol.self) }
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "这个杀手不太冷", type: "电影", year: "1994"), useSharedMapping: false)

    XCTAssertNil(target)
    XCTAssertEqual(handler.tmdbRecognitionFailureCount, 1, "按下后识别失败要让用户知道")
    XCTAssertFalse(handler.showTMDBNotFoundAlert, "识别失败不是没有匹配")
  }

  /// 切走后旧识别才因网络错误失败：页面归属已失效，不能再弹失败提示。
  func testRecognitionFailureAfterLeavingPageDoesNotNotify() async throws {
    let service = try makeFailingService()
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionFailureURLProtocol.self) }
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)
    let attempt = handler.beginRecognition(
      source: MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken()))

    coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    for _ in 0..<50 where handler.isRecognizingTmdb {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertFalse(attempt.canPublish)

    _ = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "这个杀手不太冷", type: "电影", year: "1994"),
      useSharedMapping: false,
      attempt: attempt)

    XCTAssertEqual(handler.tmdbRecognitionFailureCount, 0, "离页后的失败不能再弹提示")
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
  }

  /// 「搜索资源」这类会退回按标题搜索的调用方，识别失败时同样不打扰用户。
  func testRecognitionFailureSilentForSelfHealingCaller() async throws {
    let service = try makeFailingService()
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionFailureURLProtocol.self) }
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "这个杀手不太冷", type: "电影", year: "1994"),
      notifyWhenUnrecognized: false, useSharedMapping: false)

    XCTAssertNil(target)
    XCTAssertEqual(handler.tmdbRecognitionFailureCount, 0)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
  }

  private func makeFailingService() throws -> APIService {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionFailureURLProtocol.self))
    let service = APIService.isolatedTestingInstance()
    let account = Token(
      access_token: "tmdb-recognition-failure-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 902,
      user_name: "tmdb-recognition-failure-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://\(TMDBRecognitionFailureURLProtocol.host)",
      token: account.access_token,
      currentUser: account
    )
    return service
  }

  /// 已知 TMDB ID 时根本不走识别，两条路径都不该弹。
  func testResolvedIdNeverNotifies() async throws {
    let handler = MediaActionHandler()

    let target = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "这个杀手不太冷", type: "电影"), targetTmdbId: 101)

    XCTAssertEqual(target?.tmdb_id, 101)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
  }
}

/// 调用点守卫：弹窗策略是「按调用方」区分的，行为测试覆盖不到具体传参，
/// 故按本仓库既有做法直接断言源码中两个按钮的传参差异。
final class TMDBJumpAlertCallSiteTests: XCTestCase {

  private func source(_ relativePath: String) throws -> String {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    return try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath))
  }

  func testHomeSearchResourcesSkipsNotification() throws {
    let homeView = try source("MoviePilot-TV/Views/Pages/HomeView.swift")

    XCTAssertTrue(
      homeView.contains("notifyWhenUnrecognized: false, useSharedMapping: false"),
      "Home「搜索资源」识别失败会自愈为标题搜索，必须显式不弹提示，且不为辅助映射多等查询"
    )
    XCTAssertTrue(
      homeView.contains("attempt: attempt"),
      "Home「搜索资源」的进度、弹窗和跳转必须共用同一次动作归属"
    )
    // 首页卡片按下即打开详情页，长按菜单不再有「TMDB详情页」，也就不再有默认弹提示的调用。
    XCTAssertFalse(homeView.contains("Label(\"TMDB详情页\""))
    XCTAssertFalse(homeView.contains("getTMDBJumpTarget(for: info)"))
  }

  func testOtherTMDBJumpEntryPointsKeepDefaultNotification() throws {
    let contextMenu = try source("MoviePilot-TV/Views/Components/MediaContextMenu.swift")
    let detailView = try source("MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    for (name, source) in [("MediaContextMenu", contextMenu), ("MediaDetailView", detailView)] {
      XCTAssertTrue(source.contains("getTMDBJumpTarget("), "\(name) 应仍调用该方法")
      XCTAssertFalse(
        source.contains("notifyWhenUnrecognized: false"),
        "\(name) 是「TMDB详情页」动作，不得关闭无匹配提示"
      )
    }
  }
}

/// TMDB 详情入口在动作层防重入；识别期间按钮可按，按下后等识别结果，离开页面时取消。
final class TMDBJumpReentrancyCallSiteTests: XCTestCase {

  private func source(_ relativePath: String) throws -> String {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    return try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath))
  }

  func testDetailJumpGuardsReentrancyAndCancelsOnDisappearInSource() throws {
    let detailView = try source("MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    XCTAssertTrue(detailView.contains("@State private var tmdbJumpTask: Task<Void, Never>?"))
    XCTAssertTrue(detailView.contains("!isEntryLoading, tmdbJumpTask == nil else { return }"))
    XCTAssertTrue(detailView.contains("tmdbJumpTask = nil"))
    XCTAssertTrue(detailView.contains("mediaActionHandler.endRecognition(attempt)"))
    XCTAssertTrue(detailView.contains("tmdbJumpTask?.cancel()"))
    XCTAssertTrue(detailView.contains("await preloadTask.waitForTMDBIdentification()"))
    XCTAssertFalse(detailView.contains(".disabled(isButtonLoading)"))
  }
}

/// 所有请求都按网络断开失败。
private final class TMDBRecognitionFailureURLProtocol: URLProtocol {
  static let host = "tmdb-recognition-failure.local"

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == host
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
  }

  override func stopLoading() {}
}

/// 识别进度、未识别弹窗和跳转共用同一份动作归属：并发不误关，离页不误弹。
@MainActor
final class MediaActionAttemptTests: XCTestCase {
  func testOverlappingRecognitionKeepsProgressUntilLastFinishes() {
    let handler = MediaActionHandler()
    let first = handler.beginRecognition(source: nil)
    let second = handler.beginRecognition(source: nil)

    XCTAssertTrue(handler.isRecognizingTmdb)
    handler.endRecognition(first)
    XCTAssertTrue(handler.isRecognizingTmdb, "先结束的动作不能关掉后一个的进度")

    handler.endRecognition(second)
    XCTAssertFalse(handler.isRecognizingTmdb)
  }

  func testLeavingPageInvalidatesAttemptAndSuppressesAlert() async {
    let service = APIService.isolatedTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)
    let attempt = handler.beginRecognition(
      source: MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken()))

    coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    for _ in 0..<50 where handler.isRecognizingTmdb {
      try? await Task.sleep(for: .milliseconds(20))
    }

    XCTAssertFalse(attempt.canPublish)
    XCTAssertFalse(handler.isRecognizingTmdb, "离页后旧动作的进度必须撤下")

    _ = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "第二季", type: "电视剧"), attempt: attempt)
    XCTAssertFalse(handler.showTMDBNotFoundAlert, "旧动作不能再把弹窗补到新页面上")
  }
}
