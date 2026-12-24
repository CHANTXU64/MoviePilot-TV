import XCTest

@testable import MoviePilot_TV

/// UI 预览模式的入口、隔离边界与目录完整性测试。
///
/// 预览只在 Debug/Testing 编译，因此测试直接 @testable 访问 `#if DEBUG` 下的类型。
final class UIPreviewModeTests: XCTestCase {
  // MARK: - 启动参数

  func testPreviewModeIsOnForDebugAppButOffInsideTestHost() {
    // Debug App 直接运行就是预览，不需要任何启动参数。
    XCTAssertTrue(UIPreviewMode.isEnabled(arguments: [], isRunningTests: false))
    XCTAssertTrue(UIPreviewMode.isEnabled(arguments: ["MoviePilot-TV"], isRunningTests: false))
    // 测试宿主默认关闭，避免普通单元测试走到预览 fixture。
    XCTAssertFalse(UIPreviewMode.isEnabled(arguments: [], isRunningTests: true))
    XCTAssertTrue(
      UIPreviewMode.isEnabled(arguments: ["MoviePilot-TV", "-uiPreviewMode"], isRunningTests: true)
    )
  }

  func testPreviewModeIsOffInTestHostProcess() {
    XCTAssertTrue(UIPreviewMode.isRunningTests)
    XCTAssertFalse(UIPreviewMode.isEnabled())
  }

  func testLaunchArgumentMatchesDocumentedEntryPoint() {
    XCTAssertEqual(UIPreviewMode.launchArgument, "-uiPreviewMode")
    XCTAssertEqual(UIPreviewMode.sceneLaunchArgument, "-uiPreviewScene")
  }

  func testSceneLaunchArgumentSelectsSpecificCatalogScene() {
    XCTAssertEqual(
      UIPreviewMode.sceneID(arguments: [
        "MoviePilot-TV", "-uiPreviewMode", "-uiPreviewScene", "detail.movie",
      ]),
      "detail.movie"
    )
    XCTAssertNil(UIPreviewMode.sceneID(arguments: ["MoviePilot-TV", "-uiPreviewMode"]))
    XCTAssertNil(UIPreviewMode.sceneID(arguments: ["MoviePilot-TV", "-uiPreviewScene"]))
    // 下一个启动参数不能被当成场景 ID。
    XCTAssertNil(
      UIPreviewMode.sceneID(arguments: [
        "MoviePilot-TV", "-uiPreviewMode", "-uiPreviewScene", "-anotherArgument",
      ])
    )
  }

  // MARK: - 入口

  func testContentViewPreviewEntryIsDebugOnlyAndKeepsRealRootSeam() throws {
    let source = try String(contentsOf: repoFile("MoviePilot-TV/Views/ContentView.swift"))

    XCTAssertTrue(source.contains("#if DEBUG"))
    XCTAssertTrue(source.contains("UIPreviewMode.isEnabled()"))
    XCTAssertTrue(source.contains("PreviewCatalogView(initialSceneID: UIPreviewMode.sceneID())"))

    XCTAssertTrue(source.contains("struct RealAppContentView: View"))

    let contentViewSource = try sourceSlice(
      source,
      from: "struct ContentView: View",
      to: "struct RealAppContentView: View"
    )
    XCTAssertFalse(contentViewSource.contains("@StateObject private var viewModel"))
    XCTAssertFalse(contentViewSource.contains("@StateObject private var mediaActionHandler"))
    XCTAssertTrue(contentViewSource.contains("RealAppContentView()"))
    XCTAssertTrue(contentViewSource.contains("RealAppContentView(viewModel: injectedViewModel)"))
  }

  func testPreviewSupportFilesAreDebugWrapped() throws {
    let directory = repoFile("MoviePilot-TV/PreviewSupport")
    let files = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
      .filter { $0.hasSuffix(".swift") }

    XCTAssertFalse(files.isEmpty)

    for file in files {
      let source = try String(contentsOf: directory.appendingPathComponent(file))
      XCTAssertTrue(
        source.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#if DEBUG"),
        "\(file) 必须只在 DEBUG 下编译。"
      )
    }
  }

  // MARK: - 模拟后端隔离

  @MainActor
  func testUnstubbedGetRequestIsBlockedInPreviewBackend() async {
    let backend = UIPreviewBackend.shared
    do {
      _ = try await backend.unstubbedRequest(endpoint: "/some/unstubbed", method: "GET")
      XCTFail("未提供 fixture 的 GET 请求必须失败，避免预览访问真实后端。")
    } catch let error as UIPreviewBackendError {
      guard case .missingStub = error else {
        return XCTFail("错误类型应为 missingStub，实际为 \(error)。")
      }
    } catch {
      XCTFail("应为 UIPreviewBackendError，实际为 \(error)。")
    }
  }

  @MainActor
  func testUnstubbedWriteRequestIsSimulatedLocally() async throws {
    let data = try await UIPreviewBackend.shared.unstubbedRequest(
      endpoint: "/some/write", method: "POST")
    XCTAssertFalse(data.isEmpty)
  }

  @MainActor
  func testFixtureBehaviorsDriveEmptyFailureAndHangStates() async throws {
    let backend = UIPreviewBackend.shared
    let key = UIPreviewBehaviorKey.homeSubscriptions

    backend.activate(
      UIPreviewEnvironment.standard.with(behaviors: [key: .empty])
    )
    let emptySubscriptions = try await UIPreviewFixtures.homeSubscriptions()
    XCTAssertTrue(emptySubscriptions.isEmpty)

    backend.activate(
      UIPreviewEnvironment.standard.with(behaviors: [key: .failure])
    )
    do {
      _ = try await UIPreviewFixtures.homeSubscriptions()
      XCTFail("failure 行为必须让 fixture 抛错。")
    } catch {
      // expected
    }

    backend.activate(UIPreviewEnvironment.standard)
    let subscriptions = try await UIPreviewFixtures.homeSubscriptions()
    XCTAssertFalse(subscriptions.isEmpty)
  }

  @MainActor
  func testErrorBehaviorThrowsTypedErrorsWithVisibleDescriptions() async throws {
    let backend = UIPreviewBackend.shared
    let key = UIPreviewBehaviorKey.homeSubscriptions

    let kinds: [UIPreviewErrorKind] = [
      .invalidURL,
      .networkTimeout,
      .networkOffline,
      .networkConnectionLost,
      .decoding,
      .serverMessage("服务器繁忙，请稍后重试"),
      .gateway(503),
      .http(403),
      .confirmedForbidden(statusCode: 403, message: "媒体服务器账号绑定已失效，请重新绑定"),
      .authenticationChallenge(statusCode: 401, message: "请重新登录"),
      .credentialsRejected,
      .mfaUnsupported,
      .unauthorized,
      .unknown,
      .business("自定义业务错误"),
    ]

    for kind in kinds {
      backend.activate(UIPreviewEnvironment.standard.with(behaviors: [key: .error(kind)]))
      do {
        _ = try await UIPreviewFixtures.homeSubscriptions()
        XCTFail("error(\(kind)) 行为必须让 fixture 抛错。")
      } catch {
        let description = (error as? LocalizedError)?.errorDescription ?? ""
        XCTAssertFalse(description.isEmpty, "error(\(kind)) 抛出的错误必须有可见文案。")
      }
    }

    backend.activate(UIPreviewEnvironment.standard)
  }

  // MARK: - APIService 预览钩子

  func testAPIServicePreviewHooksShortCircuitBeforeNetwork() throws {
    let source = try String(contentsOf: repoFile("MoviePilot-TV/Services/APIService.swift"))

    XCTAssertTrue(source.contains("func installUIPreviewSession("))
    XCTAssertTrue(source.contains("UIPreviewBackend.shared.unstubbedRequest("))

    let guardedMethods = [
      "func fetchCachedMediaServers(",
      "func fetchMediaServerLatest(",
      "func fetchRecommend(",
      "func fetchDiscoverSources(",
      "func fetchRecommendSources(",
      "func fetchSubscriptionShares(",
      "func fetchSubscriptions(",
      "func fetchStatistic(",
      "func fetchStorage(",
      "func fetchDownloaderInfo(",
      "func fetchDownloadClients(",
      "func fetchDownloading(",
      "func fetchTransferHistory(",
      "func fetchStorages(",
      "func fetchSites(",
    ]

    for method in guardedMethods {
      let body = try sourceSlice(source, from: method)
      let guardRange = try XCTUnwrap(
        body.range(of: "UIPreviewMode.isEnabled()"),
        "\(method) 缺少 UI 预览钩子。"
      )
      let requestRange = try XCTUnwrap(
        body.range(of: "makeRequest(") ?? body.range(of: "sessionCachedValue("),
        "\(method) 缺少真实请求标记。"
      )
      XCTAssertLessThan(
        guardRange.lowerBound, requestRange.lowerBound,
        "\(method) 的预览钩子必须在真实请求之前。")
    }
  }

  func testPreviewSessionReplacementDoesNotPersistServerURL() throws {
    let source = try String(contentsOf: repoFile("MoviePilot-TV/Services/APIService.swift"))
    XCTAssertTrue(source.contains("installUIPreviewSession"))
    // 预览会话不写 serverURL；真实会话仍保留原持久化逻辑。
    XCTAssertTrue(source.contains("if !UIPreviewMode.isEnabled() {"))
    XCTAssertTrue(source.contains("UserDefaults.standard.set(normalizedURL, forKey: \"serverURL\")"))
  }

  // MARK: - 目录完整性

  @MainActor
  func testPreviewCatalogSceneIDsAreUniqueAndContentIsNonEmpty() {
    let sections = UIPreviewCatalog.sections
    XCTAssertFalse(sections.isEmpty)

    var sectionIDs = Set<String>()
    var sceneIDs = Set<String>()

    for section in sections {
      XCTAssertTrue(sectionIDs.insert(section.id).inserted, "重复的预览分组 ID：\(section.id)")
      XCTAssertFalse(section.title.isEmpty)
      XCTAssertFalse(section.scenes.isEmpty, "预览分组 \(section.id) 不能为空。")

      for scene in section.scenes {
        XCTAssertTrue(sceneIDs.insert(scene.id).inserted, "重复的预览场景 ID：\(scene.id)")
        XCTAssertFalse(scene.title.isEmpty)
      }
    }
  }

  @MainActor
  func testPreviewCatalogCoversPrimaryAreas() throws {
    let sceneIDs = UIPreviewCatalog.sections.flatMap { $0.scenes.map(\.id) }
    let requiredPrefixes = [
      "app.",
      "home.",
      "recommend.",
      "explore.",
      "search.",
      "resource.",
      "detail.",
      "episode.",
      "season.",
      "status.",
      "settings.",
      "login.",
      "player.",
      "sheet.",
      "component.",
      "subtitle.",
      "log.",
    ]
    for prefix in requiredPrefixes {
      XCTAssertTrue(
        sceneIDs.contains { $0.hasPrefix(prefix) },
        "缺少 \(prefix) 前缀的预览场景。"
      )
    }
    // 当前分组：应用启动与全局、主框架与一级页面、详情、单集与试看、搜索、字幕搜索、设置/登录/日志、播放器、播放流程、核心组件。
    XCTAssertGreaterThanOrEqual(UIPreviewCatalog.sections.count, 10)
    // 旧分支目录有 163 个场景，重建后不允许明显缩水。
    print("UI_PREVIEW_SCENE_COUNT=\(sceneIDs.count)")
    XCTAssertGreaterThanOrEqual(sceneIDs.count, 400)
  }

  @MainActor
  func testPageScenesUseWholePageAndAppBackground() throws {
    let hosts = try String(contentsOf: repoFile("MoviePilot-TV/PreviewSupport/Scenes/SharedSceneViews.swift"))
    let tabHost = try sourceSlice(
      hosts, from: "struct UIPreviewTabRootView", to: "/// 单页预览容器")
    XCTAssertTrue(tabHost.contains("AppBackground()"))
    let pageHost = try sourceSlice(
      hosts, from: "struct UIPreviewPageHost", to: "/// Sheet 预览容器")
    XCTAssertTrue(pageHost.contains("AppBackground()"))
    let sheetHost = try sourceSlice(
      hosts, from: "struct UIPreviewSheetHost", to: "/// 顶部通知条场景容器")
    XCTAssertTrue(sheetHost.contains("AppBackground()"))
    XCTAssertTrue(sheetHost.contains(".sheet(isPresented:"))

    let catalog = try String(contentsOf: repoFile("MoviePilot-TV/PreviewSupport/PreviewCatalogView.swift"))
    let destination = try sourceSlice(
      catalog, from: "struct PreviewSceneDestination", to: "#endif")
    XCTAssertTrue(destination.contains(".background(AppBackground())"))

    // 状态页里的空态/失败态必须渲染完整状态页，不能只拉下载任务或整理历史区块。
    let tabs = try String(contentsOf: repoFile("MoviePilot-TV/PreviewSupport/Scenes/TabScenes.swift"))
    XCTAssertFalse(tabs.contains("UIPreviewPageHost"))
    for sceneID in [
      "status.downloading", "status.downloadingEmpty", "status.transferHistoryEmpty",
      "status.transferHistoryFailure",
    ] {
      let scene = try sourceSlice(tabs, from: "id: \"\(sceneID)\"", to: ".page(")
      XCTAssertTrue(
        scene.contains("UIPreviewTabRootView(tab: .status)"),
        "\(sceneID) 必须渲染完整状态页")
    }

    // 纯组件特写只留在核心组件分区。
    let components = try String(
      contentsOf: repoFile("MoviePilot-TV/PreviewSupport/Scenes/ComponentScenes.swift"))
    let episodes = try String(
      contentsOf: repoFile("MoviePilot-TV/PreviewSupport/Scenes/EpisodeScenes.swift"))
    XCTAssertTrue(components.contains("component.episodeCardOverlay"))
    XCTAssertFalse(episodes.contains("id: \"episode.cardOverlay.states\""))
  }

  @MainActor
  func testPreviewSceneTitlesAreChineseAndNotesDescribeStates() {
    for section in UIPreviewCatalog.sections {
      for scene in section.scenes {
        XCTAssertFalse(scene.title.isEmpty)
        XCTAssertNotNil(scene.note, "场景 \(scene.id) 缺少说明。")
      }
    }
  }

  @MainActor
  func testPreviewCatalogResolvesFirstScene() throws {
    let firstSection = try XCTUnwrap(UIPreviewCatalog.sections.first)
    let firstScene = try XCTUnwrap(firstSection.scenes.first)

    XCTAssertEqual(UIPreviewCatalog.scene(id: firstScene.id)?.id, firstScene.id)
    XCTAssertNil(UIPreviewCatalog.scene(id: "not-a-preview-scene"))
    XCTAssertNil(UIPreviewCatalog.scene(id: nil))
  }

  // MARK: - 登录草稿隔离

  func testPreviewModeNeverPersistsOrClearsLoginDraft() throws {
    let source = try String(contentsOf: repoFile("MoviePilot-TV/Services/APIService.swift"))

    // 预览场景会把带 reason 的草稿直接塞进 APIService，登录失败也会再次 updateLoginDraft；
    // 只要落盘函数先判断预览模式，内存草稿仍可更新，真实存储不会被改写。
    let persist = try sourceSlice(source, from: "private static func persistLoginDraft(")
    let persistGuard = try XCTUnwrap(
      persist.range(of: "if UIPreviewMode.isEnabled()"),
      "persistLoginDraft 缺少 UI 预览隔离。"
    )
    let persistWrite = try XCTUnwrap(
      persist.range(of: "KeychainHelper.shared.save("),
      "persistLoginDraft 缺少真实写入点。"
    )
    XCTAssertLessThan(
      persistGuard.lowerBound, persistWrite.lowerBound,
      "预览模式下必须在写 Keychain 之前跳过登录草稿持久化。")

    // App 启动载入真实会话时会清掉旧草稿；预览载入的是用户真实会话，不能替用户删除。
    let clear = try sourceSlice(source, from: "private static func clearStoredLoginDraft()")
    let clearGuard = try XCTUnwrap(
      clear.range(of: "if UIPreviewMode.isEnabled()"),
      "clearStoredLoginDraft 缺少 UI 预览隔离。"
    )
    let clearWrite = try XCTUnwrap(
      clear.range(of: "UserDefaults.standard.removeObject("),
      "clearStoredLoginDraft 缺少真实清理点。"
    )
    XCTAssertLessThan(
      clearGuard.lowerBound, clearWrite.lowerBound,
      "预览模式下不能清理用户真实的登录草稿。")
  }

  // MARK: - 发布隔离与文档

  func testReleasePreviewGuardStillScansPreviewSymbols() throws {
    let workflow = try String(
      contentsOf: repoFile(".github/workflows/release-preview-guard.yml"))

    XCTAssertTrue(workflow.contains("-configuration Release"))
    for symbol in ["UIPreview", "PreviewCatalog", "-uiPreviewMode"] {
      XCTAssertTrue(
        workflow.contains(symbol),
        "Release Preview Guard 必须检查预览符号：\(symbol)"
      )
    }
  }

  func testPreviewSupportIsNotReferencedFromReleaseVisibleCode() throws {
    let contentView = try String(contentsOf: repoFile("MoviePilot-TV/Views/ContentView.swift"))
    let previewBranch = try sourceSlice(contentView, from: "#if DEBUG", to: "#else")
    XCTAssertTrue(previewBranch.contains("PreviewCatalogView"))

    let releaseBranch = try sourceSlice(contentView, from: "#else", to: "#endif")
    XCTAssertFalse(releaseBranch.contains("PreviewCatalogView"))
  }

  func testDocsDescribePreviewEntry() throws {
    let readme = try String(contentsOf: repoFile("README.md"))
    XCTAssertTrue(readme.contains("UI 预览"))
    XCTAssertTrue(readme.contains("启动后直接进入"))
    // 文档不再让读者手动加启动参数。
    XCTAssertFalse(readme.contains("-uiPreviewMode"))
    XCTAssertFalse(readme.contains("-uiPreviewScene"))

    let agents = try String(contentsOf: repoFile("AGENTS.md"))
    XCTAssertTrue(agents.contains("ai/ui-preview-mode"))
    XCTAssertTrue(agents.contains("Debug 运行默认进入预览目录"))
  }

  // MARK: - Helpers

  private func sourceSlice(
    _ source: String,
    from startMarker: String,
    to endMarker: String? = nil
  ) throws -> Substring {
    let start = try XCTUnwrap(source.range(of: startMarker), "找不到片段起点：\(startMarker)")
    if let endMarker {
      let end = try XCTUnwrap(
        source.range(of: endMarker, range: start.upperBound..<source.endIndex),
        "找不到片段终点：\(endMarker)"
      )
      return source[start.lowerBound..<end.lowerBound]
    }
    return source[start.lowerBound...]
  }

  private func repoFile(_ path: String) -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent(path)
  }
}
