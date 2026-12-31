import Combine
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
    let handler = MediaActionHandler(apiService: APIService.isolatedTestingInstance())
    XCTAssertFalse(handler.showTMDBNotFoundAlert)

    let target = await handler.getTMDBJumpTarget(for: unrecognizableItem())

    XCTAssertNil(target)
    XCTAssertTrue(handler.showTMDBNotFoundAlert, "「TMDB详情页」这类调用方默认应弹提示")
  }

  func testUnrecognizedMediaCanSkipNotification() async throws {
    let handler = MediaActionHandler(apiService: APIService.isolatedTestingInstance())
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
    let feedback = NotificationManager(manager: service.fixtureManager)

    let request = await handler.searchResourcesTargetUsingDefaultSites(
      for: MediaInfo(title: "这个杀手不太冷", type: "电影", year: "1994"),
      recognizeIfNeeded: true, resolveIdentity: { nil }, source: nil)

    XCTAssertEqual(request?.keyword, "这个杀手不太冷")
    XCTAssertNil(request?.mediaInfo)
    XCTAssertFalse(feedback.isShowing)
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

  /// 已知 TMDB ID 时根本不走识别（即使传入 source），两条路径都不该弹，也不应触发 isRecognizingTmdb 抖动。
  func testResolvedIdNeverNotifies() async throws {
    let service = APIService.isolatedTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)
    let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())
    var recognizingHistory: [Bool] = []
    let cancellable = handler.$isRecognizingTmdb.sink { recognizingHistory.append($0) }
    defer { cancellable.cancel() }

    let target = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "这个杀手不太冷", type: "电影"), targetTmdbId: 101, source: source)

    XCTAssertEqual(target?.tmdb_id, 101)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    XCTAssertEqual(recognizingHistory, [false], "同步快速路径不应触发 isRecognizingTmdb 状态抖动")
    XCTAssertEqual(handler.activeCoordinatorObservationCountForTesting, 0, "未启动识别时不应挂协调器监听")
  }

  /// 「继续观看」/「最近添加」搜索拿到现成编号后应立即结束识别进度，后续站点接口慢时不再显示「正在识别媒体信息」。
  func testMediaServerSearchEndsRecognitionBeforeFetchingSites() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }

    let service = makeGatedService()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)
    let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())

    // 1. 搜索资源（继续观看场景）：resolveIdentity 返回已有 tmdb_id，在读取站点前识别进度必须已经撤下。
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
    let resourceSiteTask = Task {
      await handler.searchResourcesTargetUsingDefaultSites(
        for: MediaInfo(title: "黑客帝国", type: "电影"), recognizeIfNeeded: true,
        resolveIdentity: { MediaInfo(tmdb_id: 603, type: "电影") }, source: source)
    }
    for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)
    XCTAssertFalse(handler.isRecognizingTmdb, "站点接口慢时不该继续显示「正在识别媒体信息」")
    TMDBRecognitionGatedURLProtocol.stub.release()
    let resourceRequest = await resourceSiteTask.value
    XCTAssertEqual(resourceRequest?.keyword, "tmdb:603")

    // 2. 搜索字幕（继续观看场景）：resolveIdentity 返回已有 tmdb_id，等待字幕站点接口期间识别进度必须已关闭。
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
    let subtitleTask = Task {
      await handler.subtitleSearchRequestUsingDefaultSites(
        for: MediaInfo(title: "黑客帝国", type: "电影"),
        recognizeIfNeeded: true,
        resolveIdentity: {
          MediaInfo(tmdb_id: 603, source: "themoviedb", media_id: "603", title: "黑客帝国", type: "电影")
        },
        source: source
      )
    }
    for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)
    XCTAssertFalse(handler.isRecognizingTmdb, "字幕搜索等待站点接口期间不应继续持有识别进度")
    TMDBRecognitionGatedURLProtocol.stub.release()
    let subtitleRequest = await subtitleTask.value
    XCTAssertNotNil(subtitleRequest)
  }

  /// 外部身份查询（继续观看）挂起期间切换 Tab：旧动作不再继续发 TMDB 名称识别或默认站点请求。
  func testSwitchingTabDuringIdentityResolutionSkipsTMDBRecognitionAndSiteFetch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
    TMDBRecognitionGatedURLProtocol.stub.release()

    let service = makeGatedService()
    let handler = MediaActionHandler(apiService: service)

    // 1. 搜索资源
    do {
      let coordinator = ImageNavigationCoordinator(apiService: service)
      coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
      defer { coordinator.retire() }
      let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())

      var resumeIdentity: CheckedContinuation<MediaInfo?, Never>?
      let task = Task {
        await handler.searchResourcesTargetUsingDefaultSites(
          for: MediaInfo(title: "未命中片名", type: "电影"), recognizeIfNeeded: true,
          resolveIdentity: {
            await withCheckedContinuation { continuation in
              resumeIdentity = continuation
            }
          },
          source: source
        )
      }
      for _ in 0..<100 where resumeIdentity == nil {
        try? await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertNotNil(resumeIdentity)
      XCTAssertTrue(handler.isRecognizingTmdb)

      coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
      for _ in 0..<50 where handler.isRecognizingTmdb {
        try? await Task.sleep(for: .milliseconds(20))
      }
      XCTAssertFalse(handler.isRecognizingTmdb)

      resumeIdentity?.resume(returning: MediaInfo(title: "未命中片名", type: "电影"))
      let target = await task.value
      XCTAssertNil(target)
      XCTAssertTrue(
        TMDBRecognitionGatedURLProtocol.stub.requestedPaths.isEmpty,
        "身份查询期间切走页面后不能再继续发起 TMDB 识别请求"
      )
    }

    // 2. 搜索字幕（subtitleSearchRequestUsingDefaultSites）
    do {
      TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
      TMDBRecognitionGatedURLProtocol.stub.release()
      let coordinator = ImageNavigationCoordinator(apiService: service)
      coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
      defer { coordinator.retire() }
      let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())

      var resumeIdentity: CheckedContinuation<MediaInfo?, Never>?
      let task = Task {
        await handler.subtitleSearchRequestUsingDefaultSites(
          for: MediaInfo(title: "未命中片名", type: "电影"),
          recognizeIfNeeded: true,
          resolveIdentity: {
            await withCheckedContinuation { continuation in
              resumeIdentity = continuation
            }
          },
          source: source
        )
      }
      for _ in 0..<100 where resumeIdentity == nil {
        try? await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertNotNil(resumeIdentity)

      coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
      for _ in 0..<50 where handler.isRecognizingTmdb {
        try? await Task.sleep(for: .milliseconds(20))
      }

      resumeIdentity?.resume(returning: MediaInfo(title: "未命中片名", type: "电影"))
      let request = await task.value
      XCTAssertNil(request)
      XCTAssertTrue(
        TMDBRecognitionGatedURLProtocol.stub.requestedPaths.isEmpty,
        "身份查询期间切走页面后不能继续发 TMDB 识别或默认字幕站点请求"
      )
    }
  }

  /// 识别完成后在读取默认站点期间离开页面：不应再发布旧导航请求。
  func testLeavingPageDuringSiteFetchDiscardsSearchRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }

    let service = makeGatedService()
    let handler = MediaActionHandler(apiService: service)

    // 1. 搜索资源
    do {
      TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
      let coordinator = ImageNavigationCoordinator(apiService: service)
      coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
      defer { coordinator.retire() }
      let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())
      let target = MediaInfo(tmdb_id: 603, source: "themoviedb", media_id: "603", title: "黑客帝国", type: "电影")

      let task = Task {
        await handler.searchResourcesTargetUsingDefaultSites(for: target, source: source)
      }
      for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
        try? await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)

      coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
      TMDBRecognitionGatedURLProtocol.stub.release()
      let request = await task.value
      XCTAssertNil(request, "读默认搜索站点期间离页后不应返回旧导航目标")
    }

    // 2. 搜索字幕
    do {
      TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
      let coordinator = ImageNavigationCoordinator(apiService: service)
      coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
      defer { coordinator.retire() }
      let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())

      let task = Task {
        await handler.subtitleSearchRequestUsingDefaultSites(
          for: MediaInfo(title: "黑客帝国", type: "电影"),
          recognizeIfNeeded: true,
          resolveIdentity: {
            MediaInfo(tmdb_id: 603, source: "themoviedb", media_id: "603", title: "黑客帝国", type: "电影")
          },
          source: source
        )
      }
      for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
        try? await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)
      XCTAssertFalse(handler.isRecognizingTmdb)

      coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
      TMDBRecognitionGatedURLProtocol.stub.release()
      let request = await task.value
      XCTAssertNil(request, "读默认字幕站点期间离页后不应返回旧导航目标")
    }
  }

  func testMissingShortcutTargetNotifiesOnceOnlyWhileCurrent() async throws {
    let service = makeGatedService()
    let handler = MediaActionHandler(apiService: service)
    let feedback = NotificationManager(manager: service.fixtureManager)
    // 正在显示的同一句话会合并，次数要数发出的通知。
    var sent = 0
    let observer = service.fixtureManager.notifications(.searchTargetUnavailable).sink { _ in sent += 1 }
    defer { observer.cancel() }
    for leave in [false, true] {
      for subtitle in [false, true] {
        let coordinator = ImageNavigationCoordinator(apiService: service)
        coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
        defer { coordinator.retire() }
        let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())
        let item = MediaInfo(title: " ", type: "电影")
        let resolve: @MainActor () async -> MediaInfo? = {
          if leave { coordinator.setStackPresentation(isSelected: false, scenePhase: .active) }
          return nil
        }
        feedback.stack.clear()
        let before = sent
        if subtitle {
          let request = await handler.subtitleSearchRequestUsingDefaultSites(
            for: item, recognizeIfNeeded: true, resolveIdentity: resolve, source: source)
          XCTAssertNil(request)
        } else {
          let request = await handler.searchResourcesTargetUsingDefaultSites(
            for: item, recognizeIfNeeded: true, resolveIdentity: resolve, source: source)
          XCTAssertNil(request)
        }
        XCTAssertEqual(sent - before, leave ? 0 : 1)
        XCTAssertEqual(feedback.message.contains("没有可用于搜索的片名"), !leave)
        XCTAssertFalse(handler.isRecognizingTmdb)
        XCTAssertFalse(handler.showTMDBNotFoundAlert)
      }
    }
  }

  func testUnavailableSiteWarningOnlyAppearsOnOriginatingPage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }
    let service = makeGatedService()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let settings = SystemViewModel(apiService: service)
    let previous = (settings.defaultSearchSites, settings.defaultSubtitleSearchSites)
    defer { (settings.defaultSearchSites, settings.defaultSubtitleSearchSites) = previous }
    settings.defaultSearchSites = [9]
    settings.defaultSubtitleSearchSites = [9]
    let handler = MediaActionHandler(apiService: service)
    let media = MediaInfo(tmdb_id: 603, title: "黑客帝国", type: "电影")
    var warnings = 0
    let missing = service.fixtureManager.notifications(.searchTargetUnavailable).sink { _ in
      XCTFail("站点不可用时不应提示缺少片名")
    }
    defer { missing.cancel() }
    let observer = service.fixtureManager.notifications(.searchSitesUnavailable).sink { _ in warnings += 1 }
    defer { observer.cancel() }

    for leavePage in [true, false] {
      for subtitle in [false, true] {
        TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
        let coordinator = ImageNavigationCoordinator(apiService: service)
        coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
        defer { coordinator.retire() }
        let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())
        let before = warnings
        let task = Task {
          if subtitle {
            return await handler.subtitleSearchRequestUsingDefaultSites(for: media, source: source) != nil
          }
          return await handler.searchResourcesTargetUsingDefaultSites(for: media, source: source) != nil
        }
        for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
          try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)
        if leavePage { coordinator.setStackPresentation(isSelected: false, scenePhase: .active) }
        TMDBRecognitionGatedURLProtocol.stub.release()
        let hasRequest = await task.value
        XCTAssertFalse(hasRequest)
        XCTAssertEqual(warnings - before, leavePage ? 0 : 1)
      }
    }
  }

  /// 发起识别时仍在当前页；在网络请求挂起期间切走页面，请求返回网络失败时不再弹提示。
  func testInFlightRecognitionFailureAfterLeavingPageDoesNotNotify() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .failure)

    let service = makeGatedService()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)
    let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())

    let jumpTask = Task {
      await handler.getTMDBJumpTarget(
        for: MediaInfo(title: "这个杀手不太冷", type: "电影", year: "1994"),
        useSharedMapping: false,
        source: source)
    }
    for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)
    XCTAssertTrue(handler.isRecognizingTmdb)

    // 请求在途期间切走 Tab，随后再放行失败响应。
    coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    for _ in 0..<50 where handler.isRecognizingTmdb {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertFalse(handler.isRecognizingTmdb)

    TMDBRecognitionGatedURLProtocol.stub.release()
    let target = await jumpTask.value
    XCTAssertNil(target)
    XCTAssertEqual(handler.tmdbRecognitionFailureCount, 0, "请求在途离页后返回失败不能弹提示")
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
  }

  /// 发起识别时仍在当前页；在网络请求挂起期间切走页面，请求返回有效空识别响应（无匹配）时不再弹「未识别」。
  func testInFlightRecognitionUnrecognizedAfterLeavingPageDoesNotNotify() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }

    // 先做正例对照：同款空响应在不离页时确实命中「未识别」而非解码失败。
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
    TMDBRecognitionGatedURLProtocol.stub.release()
    let controlService = makeGatedService()
    let controlHandler = MediaActionHandler(apiService: controlService)
    let controlTarget = await controlHandler.getTMDBJumpTarget(
      for: MediaInfo(title: "无匹配影片对照", type: "电影", year: "2026"),
      useSharedMapping: false)
    XCTAssertNil(controlTarget)
    XCTAssertTrue(controlHandler.showTMDBNotFoundAlert, "空识别响应必须走真正的无匹配分支")
    XCTAssertEqual(controlHandler.tmdbRecognitionFailureCount, 0, "空识别响应不能误走解码失败分支")

    // 再测在途离页：请求挂起期间切走页面，放行同样的空识别响应后不再弹「未识别」。
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
    let service = makeGatedService()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)
    let source = MediaActionSource(coordinator: coordinator, token: coordinator.sourceToken())

    let jumpTask = Task {
      await handler.getTMDBJumpTarget(
        for: MediaInfo(title: "无匹配影片", type: "电影", year: "2026"),
        useSharedMapping: false,
        source: source)
    }
    for _ in 0..<100 where !TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.hasInFlightRequest)
    XCTAssertTrue(handler.isRecognizingTmdb)

    coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    for _ in 0..<50 where handler.isRecognizingTmdb {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertFalse(handler.isRecognizingTmdb)

    TMDBRecognitionGatedURLProtocol.stub.release()
    let target = await jumpTask.value
    XCTAssertNil(target)
    XCTAssertFalse(handler.showTMDBNotFoundAlert, "请求在途离页后返回无匹配不能弹提示")
    XCTAssertEqual(handler.tmdbRecognitionFailureCount, 0)
  }

  private func makeGatedService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    let account = Token(
      access_token: "tmdb-recognition-gated-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 903,
      user_name: "tmdb-recognition-gated-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://\(TMDBRecognitionGatedURLProtocol.host)",
      token: account.access_token,
      currentUser: account
    )
    return service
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

  func testHomeSearchResourcesUsesPageSourceAndSharedRecognition() throws {
    let homeView = try source("MoviePilot-TV/Views/Pages/HomeView.swift")

    XCTAssertTrue(
      homeView.contains("source: actionSource"),
      "Home「搜索资源」的进度、弹窗和跳转必须绑定当前页面来源"
    )
    XCTAssertFalse(
      homeView.contains("mediaActionHandler.beginRecognition("),
      "Home 搜索菜单不应把识别进度拉长覆盖到后续读取默认站点阶段"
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
    XCTAssertFalse(
      contextMenu.contains("mediaActionHandler.beginRecognition("),
      "长按菜单在复用预载目标或已知 TMDB 编号前不应提前开启识别进度"
    )
    XCTAssertTrue(
      detailView.contains("let attempt = waitsForIdentification\n            ? mediaActionHandler.beginRecognition(source: actionSource)"),
      "详情页 TMDB 按钮只在等待预载识别时提前开启识别进度"
    )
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

/// 可门控的识别桩：测试请求在途期间离页后再放行失败或无匹配响应。
private final class TMDBRecognitionGatedStub: @unchecked Sendable {
  enum Mode {
    case failure
    case empty
  }

  private let lock = NSLock()
  private var mode: Mode = .failure
  private var gate = DispatchSemaphore(value: 0)
  private var isReleased = false
  private var waitingCount = 0
  private var recordedPaths: [String] = []

  var hasInFlightRequest: Bool {
    lock.withLock { waitingCount > 0 }
  }

  var requestedPaths: [String] {
    lock.withLock { recordedPaths }
  }

  func reset(mode: Mode) {
    lock.withLock {
      self.mode = mode
      self.gate = DispatchSemaphore(value: 0)
      self.isReleased = false
      self.waitingCount = 0
      self.recordedPaths.removeAll()
    }
  }

  func release() {
    let (semaphore, count) = lock.withLock {
      isReleased = true
      return (gate, max(waitingCount, 1))
    }
    for _ in 0..<count { semaphore.signal() }
  }

  func awaitOutcome(path: String) -> Mode {
    let (shouldWait, semaphore, currentMode) = lock.withLock { () -> (Bool, DispatchSemaphore, Mode) in
      recordedPaths.append(path)
      if isReleased { return (false, gate, mode) }
      waitingCount += 1
      return (true, gate, mode)
    }
    if shouldWait { semaphore.wait() }
    return currentMode
  }
}

private final class TMDBRecognitionGatedURLProtocol: URLProtocol {
  static let host = "tmdb-recognition-gated.local"
  static let stub = TMDBRecognitionGatedStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == host
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url else { return }
    DispatchQueue.global().async { [self] in
      switch Self.stub.awaitOutcome(path: url.path) {
      case .failure:
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      case .empty:
        let body = url.path.contains("/media/recognize") ? #"{"media_info":null}"# : "[]"
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: nil,
          headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
      }
    }
  }

  override func stopLoading() {}
}

/// 识别进度、未识别弹窗和跳转共用同一份动作归属：并发不误关，离页不误弹。
@MainActor
final class MediaActionAttemptTests: XCTestCase {
  func testOverlappingRecognitionKeepsProgressUntilLastFinishes() {
    let handler = MediaActionHandler(apiService: APIService.isolatedTestingInstance())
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

  /// 来源协调器在识别期间被释放时，必须立即撤下进度并回收观察订阅，不留僵尸条目。
  func testCoordinatorDeallocationInvalidatesAttemptAndPrunesObservation() async {
    let service = APIService.isolatedTestingInstance()
    let handler = MediaActionHandler(apiService: service)
    var coordinator: ImageNavigationCoordinator? = ImageNavigationCoordinator(apiService: service)
    coordinator?.setStackPresentation(isSelected: true, scenePhase: .active)

    let token = coordinator!.sourceToken()
    let attempt = handler.beginRecognition(
      source: MediaActionSource(coordinator: coordinator, token: token))
    XCTAssertTrue(handler.isRecognizingTmdb)
    XCTAssertEqual(handler.activeCoordinatorObservationCountForTesting, 1)

    coordinator = nil
    for _ in 0..<50 where handler.isRecognizingTmdb || handler.activeCoordinatorObservationCountForTesting > 0 {
      try? await Task.sleep(for: .milliseconds(20))
    }

    XCTAssertFalse(attempt.canPublish)
    XCTAssertFalse(handler.isRecognizingTmdb, "来源栈销毁后进度必须立即撤下")
    XCTAssertEqual(handler.activeCoordinatorObservationCountForTesting, 0, "观察订阅不能泄漏")
  }

  /// 动作开始前来源已经失效（未选中或协调器已释放）：不启动识别进度、不挂观察订阅，也不继续发识别请求。
  func testBeginRecognitionWithStaleOrDeallocatedSourceDoesNotActivateProgress() async {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TMDBRecognitionGatedURLProtocol.self) }
    TMDBRecognitionGatedURLProtocol.stub.reset(mode: .empty)
    TMDBRecognitionGatedURLProtocol.stub.release()

    let service = APIService.isolatedTestingInstance()
    let account = Token(
      access_token: "tmdb-stale-source-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 904,
      user_name: "tmdb-stale-source-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://\(TMDBRecognitionGatedURLProtocol.host)",
      token: account.access_token,
      currentUser: account
    )
    let handler = MediaActionHandler(apiService: service)

    // 1. 来源栈未选中（已离页）
    let unselectedCoordinator = ImageNavigationCoordinator(apiService: service)
    unselectedCoordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    defer { unselectedCoordinator.retire() }
    let staleSource = MediaActionSource(
      coordinator: unselectedCoordinator, token: unselectedCoordinator.sourceToken())
    let staleAttempt = handler.beginRecognition(source: staleSource)
    XCTAssertFalse(staleAttempt.canPublish)
    XCTAssertFalse(handler.isRecognizingTmdb, "已失效来源不得拉起识别进度")
    XCTAssertEqual(handler.activeCoordinatorObservationCountForTesting, 0)

    let target = await handler.getTMDBJumpTarget(
      for: MediaInfo(title: "已离页影片", type: "电影", year: "2026"),
      useSharedMapping: false,
      source: staleSource
    )
    XCTAssertNil(target)
    XCTAssertFalse(handler.isRecognizingTmdb)
    XCTAssertTrue(TMDBRecognitionGatedURLProtocol.stub.requestedPaths.isEmpty, "已失效来源不得发识别请求")

    // 2. 来源协调器在登记前已经释放
    var doomedCoordinator: ImageNavigationCoordinator? = ImageNavigationCoordinator(apiService: service)
    doomedCoordinator?.setStackPresentation(isSelected: true, scenePhase: .active)
    let doomedSource = MediaActionSource(
      coordinator: doomedCoordinator, token: doomedCoordinator!.sourceToken())
    doomedCoordinator = nil

    let deadAttempt = handler.beginRecognition(source: doomedSource)
    XCTAssertFalse(deadAttempt.canPublish)
    XCTAssertFalse(handler.isRecognizingTmdb, "已释放协调器不得拉起无法清理的识别进度")
    XCTAssertEqual(handler.activeCoordinatorObservationCountForTesting, 0)
  }
}
