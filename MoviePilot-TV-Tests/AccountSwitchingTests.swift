import struct AetherEngine.LoadOptions
import Combine
import Observation
import SwiftUI
import UIKit
import XCTest

@testable import MoviePilot_TV

private final class RemovalDefaults: UserDefaults {
  var blocked: String?
  var blockedWrite: String?
  var blockIndexWrite = false
  override func set(_ value: Any?, forKey key: String) {
    if blockIndexWrite && key == SessionStore.indexKey { return }
    if key != blockedWrite { super.set(value, forKey: key) }
  }
  override func removeObject(forKey key: String) {
    if key != blocked { super.removeObject(forKey: key) }
  }
}

@MainActor
private final class AccountPickerHost<Content: View>: UIHostingController<Content> {
  nonisolated deinit {}
  private(set) var appeared = false

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    appeared = true
  }
}

@MainActor
final class AccountSwitchingTests: XCTestCase {
  private let server = "https://session-refresh-tests.local"
  private let stub = SessionRefreshURLProtocol.stub
  private let keychain = TestKeychain()
  private let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private lazy var shelf = TopShelfSharedStore(containerURL: root)
  private lazy var defaults: RemovalDefaults = {
    let suite = "AccountSwitchingTests.\(UUID())"
    let directory = root
    addTeardownBlock {
      UserDefaults().removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    keychain.canWrite = true
    return RemovalDefaults(suiteName: suite)!
  }()

  private func launch(
    shelfStore: (() throws -> TopShelfSharedStore?)? = nil, notifyShelfChange: @escaping () -> Void = {}
  ) -> SessionManager {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    return SessionManager(store: SessionStore(defaults: defaults, keychain: keychain),
      sessionConfiguration: configuration, shelfStore: shelfStore ?? { [shelf] in shelf },
      notifyShelfChange: notifyShelfChange,
      searchSuggestionURL: root.appendingPathComponent("suggestions"), retainsAccounts: true)
  }

  private func book(_ manager: SessionManager) -> SessionAccountBook {
    SessionAccountBook(manager: manager, avatars: AccountAvatarCache(root: root.appendingPathComponent("avatars")))
  }

  @discardableResult
  private func login(_ manager: SessionManager, id: Int, base: String? = nil,
    owner: String? = "a", name: String = "same", avatar: String? = nil,
    source: SessionManager.SessionUpdate = .login, administrator: Bool = false,
    backendVersion: String = "v3.3.5", permissions: [String: Bool] = ["discovery": true, "search": true]) throws -> StoredAccount {
    let token = "token-\(id)"
    let user = Token(access_token: token, token_type: "bearer", super_user: FlexibleBool(id == 1 || administrator),
      permissions: permissions, user_id: id, user_name: name, avatar: avatar)
    manager.replaceSession(baseURL: base ?? server, token: token, currentUser: user, username: name,
      password: "pw-\(id)", persist: true, verifiedPermissions: true, source: source,
      check: AccountCheck(owner: owner.map { .owner(String(repeating: $0, count: 32)) } ?? .unavailable,
        settings: GlobalSettings(BACKEND_VERSION: backendVersion)))
    return try XCTUnwrap(manager.store.index.account(manager.recordID))
  }

  func testFirstUseGuideAppearsInRootQueueAndYieldsFocusOnDismissal() async throws {
    preserveGuideSettings()
    await stub.reset()
    await stub.respond("/mediaserver/clients", json: #"[{"name":"客厅","type":"emby"},{"name":"书房","type":"plex"}]"#)
    let manager = launch()
    let root = ContentViewModel(manager: manager,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry(extraVersions: ["v3.3.5"]))
    let content = Button("首页") {}.modifier(SessionAlerts(viewModel: root)).environment(\.scenePhase, .active)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = AccountPickerHost(rootView: content)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitFor { host.appeared && focus.focusedItem != nil }
    XCTAssertNil(root.firstUseGuide)
    try login(manager, id: 2, permissions: ["discovery": true, "subscribe": true, "manage": true])
    try await waitFor {
      guard let item = focus.focusedItem, let sheet = host.presentedViewController else { return false }
      return root.firstUseGuide?.serverState == .loaded && sheet.transitionCoordinator == nil && sheet.contains(item)
    }
    let guide = try XCTUnwrap(root.firstUseGuide)
    XCTAssertTrue(CostlyModalPresentation.isPresenting)
    XCTAssertEqual(guide.step, .account)
    XCTAssertEqual(guide.servers.count, 2)
    root.acknowledgeGuideNotices(guide)
    guide.advance()
    XCTAssertEqual(guide.step, .servers)
    guide.advance()
    XCTAssertEqual(guide.step, .disc)
    guide.advance()
    XCTAssertEqual(guide.step, .detail)
    guide.advance()
    XCTAssertEqual(guide.step, .done)
    root.firstUseGuide = nil
    try await waitFor {
      guard let item = focus.focusedItem else { return false }
      return host.presentedViewController == nil && host.contains(item) && !CostlyModalPresentation.isPresenting
    }
    XCTAssertFalse(root.offersFirstUseGuide)
  }

  func testFirstUseGuideScrollsToLastServerAndBack() async throws {
    preserveGuideSettings()
    await stub.reset()
    let entries = (1...18).map { #"{"name":"媒体库\#($0)","type":"plex"}"# }
    await stub.respond("/mediaserver/clients", json: "[\(entries.joined(separator: ","))]")
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 2)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    guide.advance()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = CardFocusWindow(windowScene: scene)
    let host = AccountPickerHost(rootView: FirstUseGuideSheet(guide: guide, root: root))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitFor { host.appeared && window.detailScroll != nil && focus.focusedItem != nil }
    let scroll = try XCTUnwrap(window.detailScroll)
    let action = try XCTUnwrap(focus.focusedItem)
    XCTAssertFalse(scroll.contains(action))
    let controls = CardFocusWindow.cards(in: scroll).filter {
      $0.canBecomeFocused && $0.frame.width > scroll.bounds.width * 0.8 && $0.frame.height > 50
    }.sorted { $0.frame.midY < $1.frame.midY }
    XCTAssertEqual(controls.count, entries.count, "\(CardFocusWindow.cards(in: scroll).map(\.frame))")
    let last = try XCTUnwrap(controls.last)
    let first = try XCTUnwrap(controls.first)
    let start = scroll.contentOffset.y
    window.focus(last)
    try await waitFor { focus.focusedItem === last && window.detailFocusIsVisible }
    XCTAssertGreaterThan(scroll.contentOffset.y, start + scroll.bounds.height)
    window.focus(first)
    try await waitFor { focus.focusedItem === first && window.detailFocusIsVisible }
    window.focus(action)
    try await waitFor { focus.focusedItem === action }
  }

  func testFirstUseGuideOnlyAfterLoginAndOnceAcrossServers() async throws {
    preserveGuideSettings()
    await stub.reset()
    await stub.respond("/system/global", json: #"{"data":{"BACKEND_VERSION":"unknown"}}"#)
    await stub.respond("/mediaserver/clients", status: 503)
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    root.openGuide(automatic: true)
    XCTAssertNil(root.firstUseGuide)
    // 后端版本尚未确认时也可以提前弹出第一页；后续按实际确认结果收紧能力。
    try login(manager, id: 2, backendVersion: "unknown")
    XCTAssertTrue(root.offersFirstUseGuide)
    XCTAssertTrue(root.defersHomeForFirstUseGuide)
    root.openGuide(automatic: true)
    let early = try XCTUnwrap(root.firstUseGuide)
    XCTAssertEqual(early.step, .account)
    XCTAssertFalse(early.hasStableStepCount)
    XCTAssertTrue(early.isCheckingEnvironment)
    await early.loadServers()
    XCTAssertFalse(early.isCheckingEnvironment)
    XCTAssertTrue(early.hasStableStepCount)
    XCTAssertFalse(early.canChooseServers)
    root.firstUseGuide = nil

    try login(manager, id: 2)
    XCTAssertTrue(root.offersFirstUseGuide)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    XCTAssertEqual(guide.step, .account)
    root.remindsServerBinding = true
    XCTAssertNotNil(root.accountPermissionWarning)
    root.acknowledgeGuideNotices(guide)
    XCTAssertNil(root.accountPermissionWarning)
    XCTAssertFalse(root.remindsServerBinding)
    guide.advance()
    await guide.loadServers()
    XCTAssertNotNil(guide.serverState.failureMessage)
    guide.advance()
    XCTAssertEqual(guide.step, .detail)
    guide.advance()
    XCTAssertEqual(guide.step, .done)
    root.remindsServerBinding = true
    root.acknowledgeGuideNotices(guide)
    XCTAssertFalse(root.remindsServerBinding)
    root.firstUseGuide = nil
    XCTAssertFalse(root.defersHomeForFirstUseGuide)
    try login(manager, id: 1, base: server + "/other")
    XCTAssertFalse(root.offersFirstUseGuide)
    root.openGuide(automatic: false)
    XCTAssertEqual(root.firstUseGuide?.step, .servers)
    XCTAssertFalse(root.defersHomeForFirstUseGuide, "手动从设置重开引导不能卸载底层页面")
    let relaunch = launch()
    let restored = ContentViewModel(manager: relaunch)
    restored.isPreparingStartupSession = false
    try login(relaunch, id: 3)
    XCTAssertTrue(restored.canOpenGuide)
    XCTAssertFalse(restored.offersFirstUseGuide)
  }

  func testFirstUseGuideShowsForUpgradedUsersAndKeepsFocusWhileLoading() async throws {
    preserveGuideSettings()
    await stub.reset()
    // 模拟老版本升级：已有历史账号，且持久化完成标记为 nil。
    let prior = launch()
    try login(prior, id: 1)
    defaults.removeObject(forKey: FirstUseGuide.completedVersionKey)
    let upgraded = launch()
    let root = ContentViewModel(manager: upgraded)
    root.isPreparingStartupSession = false
    XCTAssertTrue(root.offersFirstUseGuide)
    XCTAssertTrue(root.defersHomeForFirstUseGuide)

    await stub.respond("/system/setting/MediaServers", json: """
      {"value":[{"name":"客厅","type":"emby","enabled":true},{"name":"书房","type":"plex","enabled":true}]}
      """)
    await stub.holdNext("/system/setting/MediaServers")
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    XCTAssertEqual(guide.step, .servers)
    XCTAssertFalse(guide.hasStableStepCount)

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = CardFocusWindow(windowScene: scene)
    let host = AccountPickerHost(rootView: FirstUseGuideSheet(guide: guide, root: root))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    await stub.waitForRequest(path: "/api/v1/system/setting/MediaServers")
    try await waitFor { host.appeared && guide.isLoadingServers && focus.focusedItem != nil }
    let loadingAction = try XCTUnwrap(focus.focusedItem)
    guide.advance()
    XCTAssertEqual(guide.step, .servers, "加载中不能提前跳到下一步")

    await stub.resumeHeld()
    try await waitFor { guide.serverState == .loaded && guide.hasStableStepCount }
    XCTAssertTrue(focus.focusedItem === loadingAction, "加载完成后焦点仍停留在下一步按钮上")
    guide.clearAllServers()
    XCTAssertTrue(guide.selected.isEmpty)
    guide.setServer("书房", enabled: true)
    XCTAssertEqual(guide.selection, .only(["书房"]))
    guide.selectAllServers()
    XCTAssertEqual(guide.selection, .all)
  }

  func testFirstUseGuideLoadsServersWhenVersionArrivesLate() async throws {
    preserveGuideSettings()
    await stub.reset()
    await stub.respond("/system/global", status: 503)
    await stub.respond("/mediaserver/clients", json: #"[{"name":"客厅","type":"plex"},{"name":"书房","type":"plex"}]"#)
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 2, backendVersion: "unknown")
    manager.current.authRecovery.delaysForTesting = []
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = AccountPickerHost(rootView: FirstUseGuideSheet(guide: guide, root: root))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitFor { host.appeared && guide.isVersionUnread }
    guide.advance()
    XCTAssertEqual(guide.step, .servers)
    XCTAssertFalse(guide.canChooseServers)
    XCTAssertFalse(guide.isLoadingServers, "没读到版本时可以重试或继续，不能一直转圈")

    // 后台稍后补读到版本，引导没有参与这次请求。
    await stub.respond("/system/global", json: #"{"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    _ = try await manager.current.fetchSettings()
    try await waitFor { guide.serverState == .loaded }
    XCTAssertTrue(root.firstUseGuide === guide)
    XCTAssertFalse(guide.isVersionUnread)
    XCTAssertEqual(guide.servers.map(\.name), ["客厅", "书房"])
    guide.advance()
    XCTAssertNotEqual(guide.step, .servers)
  }

  func testFirstUseGuideSkipKeepsSettingsAndStopsPrompting() async throws {
    preserveGuideSettings()
    await stub.reset()
    await stub.respond("/mediaserver/clients", json: #"[{"name":"A","type":"plex"},{"name":"B","type":"plex"}]"#)
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 2)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    await guide.loadServers()
    guide.advance()
    guide.setServer("B", enabled: false)
    guide.skip()
    XCTAssertTrue(root.defersHomeForFirstUseGuide, "面板关掉之前不加载首页")
    root.firstUseGuide = nil
    XCTAssertEqual(SystemViewModel(apiService: manager.current).mediaServerSelection, .all)
    XCTAssertFalse(root.offersFirstUseGuide)
    XCTAssertFalse(root.defersHomeForFirstUseGuide)
    try login(manager, id: 3)
    XCTAssertFalse(root.offersFirstUseGuide)

    // 手动打开时只是取消，不改完成记录。
    defaults.removeObject(forKey: FirstUseGuide.completedVersionKey)
    root.openGuide(automatic: false)
    try XCTUnwrap(root.firstUseGuide).skip()
    XCTAssertFalse(FirstUseGuide.isCompleted(in: defaults))
  }

  private func preserveGuideSettings() {
    let saved = [PlaybackPreferences.inAppPlaybackKey, PlaybackPreferences.moviePilotOnlyKey,
      PlaybackPreferences.discSearchModeKey, SystemViewModel.defaultOpenTMDBDetailKey,
      "preloadTMDBDetails", "defaultOpenLibraryDetail"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
    addTeardownBlock {
      for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
    }
    for (key, _) in saved { UserDefaults.standard.removeObject(forKey: key) }
  }

  func testFirstUseGuideDraftDirectEmbyAndDetailPresets() async throws {
    preserveGuideSettings()
    await stub.reset()
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 1)
    let current = SystemViewModel(apiService: manager.current)
    XCTAssertTrue(current.selectMediaServers(.excluding(["其他账号的库"])))
    await stub.respond("/system/setting/MediaServers", json: """
      {"value":[{"name":"A","type":"emby","enabled":true,"config":{"host":"https://example.invalid","apikey":"fixture"}},
        {"name":"B","type":"plex","enabled":true},{"name":"C","type":"emby","enabled":false}]}
      """)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    await guide.loadServers()
    XCTAssertEqual(guide.servers.map(\.name), ["A", "B"])
    XCTAssertEqual(guide.steps, [.servers, .disc, .detail])
    guide.setServer("B", enabled: false)
    XCTAssertTrue(guide.onlyDirectEmby)
    guide.advance()
    XCTAssertEqual(guide.step, .detail)
    XCTAssertFalse(guide.explainsLibraryDiscSearch)
    guide.chooseDetail(.original)
    XCTAssertTrue(current.defaultOpenTMDBDetail)
    XCTAssertEqual(current.mediaServerSelection, .excluding(["其他账号的库"]))
    guide.back()
    guide.setServer("B", enabled: true)
    guide.setServer("A", enabled: false)
    guide.advance()
    XCTAssertEqual(guide.step, .disc)
    guide.chooseDisc(.hide)
    guide.advance()
    XCTAssertEqual(guide.detail, .original)
    XCTAssertFalse(guide.explainsLibraryDiscSearch)
    XCTAssertEqual(PlaybackPreferences.discSearchMode, .automatic)
    guide.advance()
    XCTAssertEqual(guide.step, .done)
    XCTAssertEqual(current.mediaServerSelection, .excluding(["其他账号的库", "A"]))
    XCTAssertEqual(PlaybackPreferences.discSearchMode, .hide)
    XCTAssertTrue(LibraryMoviePreferences.shared.opensLibraryDetail)
    XCTAssertFalse(current.defaultOpenTMDBDetail)
    XCTAssertFalse(current.preloadTMDBDetails)
    XCTAssertFalse(current.doubanCommentsInDetail)
    XCTAssertFalse(current.doubanRecommendationsInDetail)
    root.firstUseGuide = nil
    root.openGuide(automatic: false)
    let reopened = try XCTUnwrap(root.firstUseGuide)
    XCTAssertEqual(reopened.detail, .original)
    await reopened.loadServers()
    reopened.advance()
    reopened.chooseDisc(.automatic)
    reopened.advance()
    XCTAssertTrue(reopened.explainsLibraryDiscSearch)
    XCTAssertEqual(PlaybackPreferences.discSearchMode, .hide)
    reopened.chooseDetail(.unified)
    reopened.advance()
    XCTAssertEqual(reopened.step, .done)
    XCTAssertEqual(PlaybackPreferences.discSearchMode, .automatic)
    XCTAssertFalse(LibraryMoviePreferences.shared.opensLibraryDetail)
    XCTAssertTrue(current.defaultOpenTMDBDetail)
    XCTAssertTrue(current.preloadTMDBDetails)
    XCTAssertTrue(current.doubanCommentsInDetail)
    XCTAssertTrue(current.doubanRecommendationsInDetail)
  }

  func testFirstUseGuideEmbyRoutesAndHiddenDiscChoice() async throws {
    preserveGuideSettings()
    await stub.reset()
    await stub.respond("/system/setting/MediaServers", json: """
      {"value":[{"name":"A","type":"emby","enabled":true,"config":{"host":"https://example.invalid","apikey":"fixture"}},
        {"name":"B","type":"plex","enabled":true}]}
      """)
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 1)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    await guide.loadServers()
    guide.advance()
    guide.chooseDisc(.hide)
    guide.back()
    guide.setServer("A", enabled: false)
    guide.setServer("B", enabled: false)
    XCTAssertTrue(guide.selected.isEmpty)
    XCTAssertFalse(guide.onlyDirectEmby)
    XCTAssertFalse(guide.offersDisc)
    guide.setServer("A", enabled: true)
    XCTAssertTrue(guide.onlyDirectEmby)
    guide.advance()
    XCTAssertEqual(guide.step, .detail)
    guide.advance()
    XCTAssertEqual(guide.step, .done)
    XCTAssertEqual(PlaybackPreferences.discSearchMode, .automatic, "返回后不再显示的选择不能写入")

    root.firstUseGuide = nil
    UserDefaults.standard.set("show", forKey: PlaybackPreferences.discSearchModeKey)
    root.openGuide(automatic: false)
    let direct = try XCTUnwrap(root.firstUseGuide)
    await direct.loadServers()
    direct.advance()
    XCTAssertEqual(direct.step, .detail)
    XCTAssertTrue(direct.explainsLibraryDiscSearch)

    root.firstUseGuide = nil
    UserDefaults.standard.set(true, forKey: PlaybackPreferences.moviePilotOnlyKey)
    root.openGuide(automatic: false)
    let viaMP = try XCTUnwrap(root.firstUseGuide)
    await viaMP.loadServers()
    XCTAssertFalse(viaMP.onlyDirectEmby)
    viaMP.advance()
    XCTAssertEqual(viaMP.step, .disc)
  }

  func testFirstUseGuideRetryAndInterruptionKeepCustomSettings() async throws {
    preserveGuideSettings()
    await stub.reset()
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 2, permissions: ["discovery": true, "subscribe": true, "manage": true])
    let settings = SystemViewModel(apiService: manager.current)
    settings.doubanCommentsInDetail = false
    await stub.respond("/mediaserver/clients", status: 503)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    XCTAssertNil(guide.detail)
    guide.advance()
    await guide.loadServers()
    XCTAssertNotNil(guide.serverState.failureMessage)
    await stub.respond("/mediaserver/clients", json: #"[{"name":"A","type":"emby"},{"name":"B","type":"plex"}]"#)
    await guide.loadServers(retry: true)
    XCTAssertEqual(guide.serverState, .loaded)
    guide.setServer("B", enabled: false)
    XCTAssertFalse(guide.onlyDirectEmby)
    guide.advance()
    XCTAssertEqual(guide.step, .disc)
    guide.chooseDisc(.hide)
    guide.advance()
    guide.chooseDetail(.unified)
    root.firstUseGuide = nil
    XCTAssertTrue(root.offersFirstUseGuide)
    XCTAssertFalse(settings.doubanCommentsInDetail)
    XCTAssertEqual(settings.mediaServerSelection, .all)
    XCTAssertEqual(PlaybackPreferences.discSearchMode, .automatic)
  }

  func testFirstUseGuideIgnoresStaleLoadAndSaveAfterSwitch() async throws {
    await stub.reset()
    let manager = launch()
    let root = ContentViewModel(manager: manager)
    try login(manager, id: 2)
    root.openGuide(automatic: true)
    let guide = try XCTUnwrap(root.firstUseGuide)
    guide.advance()
    await stub.respond("/mediaserver/clients", json: #"[{"name":"A","type":"emby"}]"#)
    await stub.holdNext("/mediaserver/clients")
    let load = Task { await guide.loadServers() }
    await stub.waitForRequest(path: "/api/v1/mediaserver/clients")
    try login(manager, id: 1)
    await stub.resumeHeld()
    await load.value
    guide.advance()
    XCTAssertNil(root.firstUseGuide)
    XCTAssertTrue(guide.servers.isEmpty)
    XCTAssertTrue(root.offersFirstUseGuide)
  }

  func testRoundTripReplacesClientsAndRestoresOnlySelectedCredentials() throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let first = manager.current
    let priorPlayback = first.sessionScope.playbackCoordinator
    first.accountData.recordSearch("甲")
    first.accountData.setBool(false, for: .focusEmphasis)
    let b = try login(manager, id: 2)
    let second = manager.current
    XCTAssertFalse(first.isValid)
    XCTAssertNil(accounts.switchAccount(to: b.id))
    XCTAssertTrue(second === manager.current)
    XCTAssertNil(accounts.switchAccount(to: a.id))
    let third = manager.current
    XCTAssertFalse(second.isValid)
    XCTAssertFalse(third === first)
    XCTAssertFalse(priorPlayback.reporterForTesting.scope.canContinue)
    XCTAssertFalse(priorPlayback === third.sessionScope.playbackCoordinator)
    XCTAssertNotEqual(third.session.imageNamespace, a.imageNamespace)
    XCTAssertEqual(manager.storedPassword, "pw-1")
    XCTAssertEqual(third.token, "token-1")
    XCTAssertEqual(third.accountData.recentSearches, ["甲"])
    XCTAssertFalse(manager.focusEmphasisEnabled)
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertFalse(manager.session.canMaintainAccount)
    XCTAssertEqual(accounts.accounts.map(\.id), [a.id, b.id])
    XCTAssertEqual(launch().recordID, a.id)
    manager.finishAccountRestoration()
    XCTAssertNil(accounts.switchAccount(to: b.id))
    XCTAssertFalse(third.isValid)
    XCTAssertEqual(manager.current.token, "token-2")
    XCTAssertFalse(manager.current.currentUser?.canRequestSuperUserEndpoints == true)
    XCTAssertTrue(manager.current.accountData.recentSearches.isEmpty)
    XCTAssertTrue(manager.focusEmphasisEnabled)
  }

  func testPermissionWarningIsShownOncePerAccountUntilMissingPermissionsChange() throws {
    let manager = launch()
    let accounts = book(manager)
    let admin = try login(manager, id: 1)
    let limited = try login(manager, id: 2)
    let model = ContentViewModel(manager: manager)
    let warning = try XCTUnwrap(model.accountPermissionWarning)
    XCTAssertEqual(warning.missingPermissions, [.subscribe])
    model.acknowledgeAccountPermissionWarning(warning)
    XCTAssertNil(model.accountPermissionWarning)
    for id in [admin.id, limited.id] {
      XCTAssertNil(accounts.switchAccount(to: id))
      XCTAssertEqual(manager.recordID, id)
      XCTAssertNil(model.accountPermissionWarning)
      manager.finishAccountRestoration()
    }
    XCTAssertNil(ContentViewModel(manager: launch()).accountPermissionWarning, "重启后不再重复提示")

    try login(manager, id: 3)
    XCTAssertNotNil(model.accountPermissionWarning, "另一个受限账号仍要提示")
    model.acknowledgeAccountPermissionWarning(warning)
    XCTAssertNotNil(model.accountPermissionWarning, "旧弹窗的关闭回调不能确认别的账号")

    XCTAssertNil(accounts.switchAccount(to: limited.id))
    func refresh(_ permissions: [String: Bool]) throws -> [UserPermissionKey]? {
      let user = Token(access_token: "token-2", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: permissions, user_id: 2, user_name: "same", avatar: nil)
      try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: user,
        check: AccountCheck(owner: .owner(String(repeating: "a", count: 32)),
          settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
      let warning = model.accountPermissionWarning
      warning.map(model.acknowledgeAccountPermissionWarning)
      return warning?.missingPermissions
    }
    XCTAssertEqual(try refresh(["discovery": true]), [.search, .subscribe])
    XCTAssertNil(try refresh(["discovery": true, "search": true, "subscribe": true]))
    XCTAssertEqual(try refresh(["discovery": true]), [.search, .subscribe], "权限恢复后再次撤销应重新提示")

    XCTAssertEqual(try refresh(["discovery": true, "search": true]), [.subscribe])
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    try login(manager, id: 2)
    XCTAssertEqual(model.accountPermissionWarning?.missingPermissions, [.subscribe], "移除后重新添加按新账号提示")
  }

  func testIndexWriteFailureDoesNotPromptForPasswordOrStopCurrentAccount() throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let b = try login(manager, id: 2)
    let original = manager.current
    let notifications = NotificationManager(manager: manager)
    defaults.blockedWrite = SessionStore.indexKey
    XCTAssertNil(accounts.switchAccount(to: a.id))
    XCTAssertTrue(notifications.isShowing)
    XCTAssertTrue(notifications.message.contains("切换"))
    XCTAssertTrue(original.isValid && manager.current === original)
    XCTAssertEqual(manager.store.index.restoreID, b.id)
    XCTAssertEqual(accounts.account(a.id)?.credential, .keychain)
    defaults.blockedWrite = nil
    XCTAssertNil(accounts.switchAccount(to: a.id))
    XCTAssertEqual(manager.recordID, a.id)
  }

  private func configureLogin(id: Int, name: String) async {
    await stub.reset()
    await stub.respond("/login/access-token", json:
      #"{"access_token":"fresh","token_type":"bearer","user_id":\#(id),"user_name":"\#(name)","super_user":true}"#)
    await stub.respond("/user/current", json: #"{"id":\#(id),"name":"\#(name)","is_superuser":true}"#)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
  }

  private func familySession(status: String = "bound", secondServer: Bool = false) async -> URLSession {
    await configureLogin(id: 1, name: "same")
    let names = secondServer ? ["Living", "Bedroom"] : ["Living"]
    let clients = names.map { #"{"name":"\#($0)","type":"emby"}"# }.joined(separator: ",")
    await stub.respond("/mediaserver/clients", json: "[\(clients)]")
    let config = #"{"host":"\#(server)/api/v1","apikey":"test-key","username":"Admin"}"#
    let settings = names.map { #"{"name":"\#($0)","type":"emby","enabled":true,"config":\#(config)}"# }.joined(separator: ",")
    await stub.respond("/system/setting/MediaServers", json: #"{"data":{"value":[\#(settings)]}}"#)
    let bindings = names.map {
      #"{"server":"\#($0)","server_type":"emby","status":"\#(status)","remote_username":"same"}"#
    }.joined(separator: ",")
    await stub.respond("/mediaserver/account-bindings", json: "[\(bindings)]")
    await stub.respond("/System/Info/Public", json: #"{"Id":"living-room"}"#)
    await stub.respond("/Users", json: #"[{"Id":"admin","Name":"Admin"},{"Id":"personal","Name":"same"}]"#)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    let session = URLSession(configuration: configuration)
    addTeardownBlock { session.invalidateAndCancel() }
    return session
  }

  private func familyPool(_ manager: SessionManager, status: String = "bound") async throws -> PlaybackServerPool {
    PlaybackServerPool(apiService: manager.current, mediaServerSession: await familySession(status: status))
  }

  func testLibraryCardUsesCurrentFamilyConnectionBeforeHomePoll() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
    }
    await stub.respond("/mediaserver/latest", json: "[]")
    await stub.respond("/mediaserver/playing", json: "[]")
    await stub.respond("/Users/personal/Items", json:
      #"{"Items":[{"Id":"42","Type":"Movie","Name":"新片","ProviderIds":{"Tmdb":"123"}}],"TotalRecordCount":1}"#)
    let home = HomeViewModel(apiService: api)
    await home.refreshData()
    let original = try XCTUnwrap(home.mediaServerDestination(named: "Living"))
    let library = MediaLibraryServer(name: "Living", destination: original)
    let before = try XCTUnwrap(home.playableServer(for: library))
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
    let direct = try XCTUnwrap(catalog.playableServer(named: "Living"))
    XCTAssertEqual(direct.access, .embyDirect)
    XCTAssertEqual(direct.destination, before.destination)
    XCTAssertNotEqual(direct.identity, before.identity)
    let card = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(
      #"{"id":"42","item_id":"42","title":"新片","type":"电影","server_type":"emby"}"#.utf8))
    let handler = MediaActionHandler(apiService: api)
    guard case .detail(let target) = await home.cardDestination(
      for: card, server: "Living", origin: original, using: handler, source: nil)
    else { return XCTFail("切换到个人直连后，不等首页轮询也能打开卡片") }
    XCTAssertEqual(target.tmdb_id, 123)
    XCTAssertNil(target.nameRecognitionCheck)
    await home.loadLibraryLinks(for: [card], on: before)
    XCTAssertTrue(home.hasConfirmedLink(for: card, server: "Living"))
    let reads = await stub.calls(under: "/Users/personal/Items")
    XCTAssertEqual(reads.count, 2)
    await stub.respond("/mediaserver/clients", json: #"[{"name":"Living","type":"jellyfin"}]"#)
    _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(forceRefresh: true)
    let old = await home.cardDestination(for: card, server: "Living", origin: original, using: handler, source: nil)
    XCTAssertNil(old, "同名服务器真的换了，旧编号不能复用")
  }

  func testHomeKeepsBothRowsWhenSwitchingToDirectUntilTheDestinationChanges() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = { PlaybackCoordinator(apiService: $0, mediaServerSession: session) }
    await stub.respond("/mediaserver/latest",
      json: #"[{"id":"11","title":"新片","type":"电影","server_type":"emby"}]"#)
    await stub.respond("/mediaserver/playing",
      json: #"[{"id":"22","item_id":"22","title":"在看","type":"电影","server_type":"emby"}]"#)
    let home = HomeViewModel(apiService: api)
    await home.refreshData()
    XCTAssertEqual(home.latestMedia.map(\.title), ["新片"])
    XCTAssertEqual(home.continueWatching.map(\.title), ["在看"])
    let original = try XCTUnwrap(home.mediaServerDestination(named: "Living"))
    let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
    let direct = try XCTUnwrap(catalog.playableServer(named: "Living"))
    XCTAssertEqual(direct.access, .embyDirect)
    XCTAssertEqual(direct.destination, original)

    await stub.respond("/mediaserver/latest", status: 400)
    await stub.respond("/mediaserver/playing", status: 400)
    await stub.holdNext("/mediaserver/latest")
    let poll = Task { await home.refreshData(includeContinueWatching: false) }
    await stub.waitForRequest(path: "/api/v1/mediaserver/latest", count: 2)
    XCTAssertEqual(home.latestMedia.map(\.title), ["新片"])
    XCTAssertEqual(home.continueWatching.map(\.title), ["在看"])
    await stub.resumeHeld()
    await poll.value
    XCTAssertTrue(home.latestLoadFailed)
    XCTAssertTrue(home.continueWatchingLoadFailed)
    XCTAssertEqual(home.latestMedia.map(\.title), ["新片"])
    XCTAssertEqual(home.continueWatching.map(\.title), ["在看"])

    await stub.respond("/mediaserver/clients", json: #"[{"name":"Living","type":"jellyfin"}]"#)
    api.mediaServerCacheTimeForTesting = Date().addingTimeInterval(301)
    await home.refreshData(includeContinueWatching: false)
    XCTAssertNotEqual(home.mediaServerDestination(named: "Living"), original)
    XCTAssertTrue(home.latestMedia.isEmpty)
    XCTAssertTrue(home.continueWatching.isEmpty)
  }

  func testDelegatedHistoryRechecksOnlyNewCoverageUnderTheMembersSession() async throws {
    let manager = launch()
    try login(manager, id: 1)
    let member = try login(manager, id: 2)
    let pool = try await familyPool(manager)
    _ = try await pool.catalog()
    XCTAssertFalse(manager.current.accessPolicy.canViewHistory)
    await stub.respond("/history/transfer", json:
      #"{"list":[{"id":1,"media_source":"themoviedb","media_id":"100","type":"电视剧","seasons":"S01","episodes":"E01","dest":"/show/one.mkv","status":true}],"total":1}"#)
    let targets: Set<TransferRecordQuery.Target> = [
      .init(server: "Living", itemID: "one", path: "/show/one.mkv"),
      .init(server: "Living", itemID: "two", path: "/show/two.mkv", needsRecord: false, coverageKey: "second"),
    ]
    let first = try await pool.scope.transferRecords(
      queries: ["剧名*", "Original*"], tmdbID: 100, previous: [:],
      pageSize: 500, budget: .init(10), targets: targets, checkedCoverage: [])
    XCTAssertEqual(first.order, ["剧名*", "Original*"])
    XCTAssertTrue(first.complete)
    let again = try await pool.scope.transferRecords(
      queries: ["剧名*", "Original*"], tmdbID: 100, previous: first.queries,
      pageSize: 500, budget: .init(10), targets: targets, checkedCoverage: ["second"])
    XCTAssertEqual(again.order, ["剧名*"])
    XCTAssertEqual(again.records, first.records)
    let authorization = await stub.header(named: "Authorization", forPath: "/api/v1/history/transfer")
    XCTAssertEqual(authorization, "Bearer token-1")
    XCTAssertEqual(manager.recordID, member.id)
    XCTAssertFalse(manager.current.accessPolicy.canViewHistory)
  }

  func testFamilyDirectUsesOnlyMembersInvalidBindingAndRevokesOnRemoval() async throws {
    let manager = launch()
    let admin = try login(manager, id: 1)
    let adminCache = try XCTUnwrap(manager.current.accountData.transferRecords(for: "100|show"))
    let member = try login(manager, id: 2)
    let index = manager.store.index
    let pool = try await familyPool(manager, status: "invalid")
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    let first = try await pool.catalog(waitForConnections: false)
    let mp = try XCTUnwrap(first.playable.first)
    XCTAssertEqual(mp.access, .moviePilot)
    let catalog = try await pool.catalog()
    let direct = try XCTUnwrap(catalog.playable.first)
    XCTAssertEqual(direct.access, .embyDirect)
    XCTAssertEqual(direct.destination, mp.destination)
    XCTAssertNotEqual(direct.identity, mp.identity)
    let connection = try await pool.withConnection(to: direct) { $0 }
    XCTAssertEqual(connection.userID, "personal")
    XCTAssertTrue(connection.usesUserData)
    XCTAssertEqual(pool.takeBindingWarning(for: connection), direct)
    XCTAssertNil(pool.takeBindingWarning(for: connection))
    let configs = await stub.header(named: "Authorization", forPath: "/api/v1/system/setting/MediaServers")
    let bindings = await stub.header(named: "Authorization", forPath: "/api/v1/mediaserver/account-bindings")
    XCTAssertEqual(configs, "Bearer token-1")
    XCTAssertEqual(bindings, "Bearer token-2")
    XCTAssertEqual(index, manager.store.index)
    XCTAssertFalse(proxy.createdSessionScope)
    XCTAssertEqual(manager.recordID, member.id)
    let playing = try XCTUnwrap(connection as? EmbyServerConnection).forPlayback()
    pool.activeConnection = { playing }
    XCTAssertFalse(manager.current.accessPolicy.canViewHistory)
    let memberCache = try XCTUnwrap(manager.current.accountData.transferRecords(for: "100|show"))
    XCTAssertNotEqual(memberCache.url, adminCache.url)
    XCTAssertTrue(manager.removeAccount(admin))
    XCTAssertNil(manager.current.accountData.transferRecords(for: "100|show"))
    XCTAssertFalse(proxy.isReady)
    XCTAssertTrue(manager.current.isValid)
    XCTAssertEqual(manager.current.token, "token-2")
    let fallback = try XCTUnwrap(pool.currentServer(named: "Living"))
    XCTAssertEqual(fallback.access, .moviePilot)
    XCTAssertEqual(fallback.destination, mp.destination)
    XCTAssertNotEqual(fallback.identity, mp.identity)
    XCTAssertThrowsError(try connection.validateForReading())
    try playing.validateForReading()
    do {
      try await playing.refreshLibrary(.all)
      XCTFail("已移除的管理员不能再触发扫描")
    } catch is PlaybackServerPool.CatalogChange {}
    let scans = await stub.calls(under: "/Library/Refresh")
    XCTAssertTrue(scans.isEmpty)
  }

  func testFamilyUsesNoFallbackUserOrStaleBinding() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let pool = try await familyPool(manager)
    let initial = try await pool.catalog()
    let original = try XCTUnwrap(initial.playable.first)
    XCTAssertEqual(original.access, .embyDirect)
    await stub.respond("/Users", json: #"[{"Id":"replacement","Name":"same"},{"Id":"admin","Name":"Admin"}]"#)
    let conflict = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(conflict.playable.first?.access, .moviePilot)
    await stub.respond("/Users", json: #"[{"Id":"personal","Name":"same"}]"#)
    for status in ["builtin", "unsupported", "unreadable"] {
      await stub.respond("/mediaserver/account-bindings",
        json: #"[{"server":"Living","server_type":"emby","status":"\#(status)","remote_username":"same"}]"#)
      let refreshed = try await pool.catalog(forceRefresh: true)
      XCTAssertEqual(refreshed.playable.first?.access, .moviePilot)
    }
    await stub.respond("/mediaserver/account-bindings", status: -1)
    let failed = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(failed.playable.first?.access, .moviePilot)
  }

  func testFamilyUnboundLiveTVUsesSelectedEmbyUsersDVRPermissions() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession(status: "unbound")
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
    }
    await stub.respond("/Users", json: #"[{"Id":"admin","Name":"Admin"}]"#)
    await stub.respond("/Users/admin", json: #"{"Policy":{"EnableLiveTvAccess":true,"EnableLiveTvManagement":true}}"#)
    await stub.respond("/LiveTv/Timers", json: """
      {"Items":[{"Id":"later","Name":"待录","Status":"New","StartDate":"2099-01-01T08:00:00Z"},
      {"Id":"now","Name":"在录","Status":"InProgress"}]}
      """)
    await stub.respond("/LiveTv/Recordings", json: #"{"Items":[{"Id":"file","Name":"录好的"}]}"#)
    await stub.respond("/LiveTv/SeriesTimers", json: #"{"Items":[{"Id":"series","Name":"剧集","ChannelId":"301"}]}"#)
    let paths = ["/LiveTv/Timers/later", "/LiveTv/Timers/now", "/LiveTv/Recordings/file", "/LiveTv/SeriesTimers/series"]
    for path in paths { await stub.respond(path, status: 204, json: "") }
    let provider = EmbyLiveTVProvider(access: AccountEmbyLiveTVAccess(service: api, serverName: "Living"))
    let recorder = try XCTUnwrap(provider.recorder)
    let items = try await recorder.recordings()
    let rules = try await recorder.seriesRules()
    let timer = try XCTUnwrap(items.first { $0.status == .scheduled })
    let running = try XCTUnwrap(items.first { $0.status == .recording })
    let file = try XCTUnwrap(items.first { $0.status == .completed })
    XCTAssertTrue(file.canDelete)
    try await recorder.cancel(timer)
    try await recorder.cancel(running)
    try await recorder.delete(file)
    try await recorder.cancelSeries(XCTUnwrap(rules.first))
    let deletes = await stub.calls(under: "/LiveTv").filter { $0.hasPrefix("DELETE ") }
    XCTAssertEqual(deletes, paths.map { "DELETE /api/v1" + $0 })

    await stub.respond("/LiveTv/Timers", json: #"{"Items":[]}"#)
    await stub.respond("/LiveTv/Timers/Defaults", json: #"{"ProgramId":"p1","ChannelId":"301","Name":"新闻"}"#)
    await stub.holdNext("/LiveTv/Timers/Defaults")
    let program = LiveTVProgram(id: "p1", title: "新闻", subtitle: nil, overview: nil, category: nil,
      start: Date().addingTimeInterval(60), end: Date().addingTimeInterval(3600))
    let channel = LiveTVChannel(id: "301", name: "一台", groups: [], logo: nil, guideID: nil, guideName: nil, streams: [])
    let booking = Task { try await recorder.record(program, on: channel) }
    await stub.waitForRequest(path: "/api/v1/LiveTv/Timers/Defaults")
    await stub.respond("/LiveTv/Timers", status: 204, json: "")
    await stub.resumeHeld()
    try await booking.value
    let writes = await stub.calls(under: "/LiveTv").filter { $0.hasPrefix("POST ") }
    XCTAssertEqual(writes, ["POST /api/v1/LiveTv/Timers"])

    await stub.respond("/Users/admin", json: #"{"Policy":{"EnableLiveTvAccess":true,"EnableLiveTvManagement":false}}"#)
    do { try await recorder.delete(file); XCTFail("不能沿用操作前的权限") } catch {
      XCTAssertEqual(error as? LiveTVSourceError, .server("当前 Emby 用户没有管理录制的权限"))
    }
    let after = await stub.calls(under: "/LiveTv").filter { $0.hasPrefix("DELETE ") }
    XCTAssertEqual(after, deletes)
  }

  func testFamilyUnboundAccountUsesSameEmbyUserAsMoviePilot() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let pool = try await familyPool(manager, status: "unbound")
    func connect() async throws -> (PlaybackServer, any MediaServerConnection) {
      let catalog = try await pool.catalog(forceRefresh: true)
      let server = try XCTUnwrap(catalog.playable.first)
      XCTAssertEqual(server.access, .embyDirect)
      let connection = try await pool.withConnection(to: server) { $0 }
      XCTAssertTrue(connection.usesUserData, "进度照常读写")
      XCTAssertNil(pool.takeBindingWarning(for: connection))
      return (server, connection)
    }
    let permissions = try JSONDecoder().decode(EmbyLiveTVPermissions.self, from: Data(
      #"{"Policy":{"EnableLiveTvAccess":true,"EnableLiveTvManagement":true}}"#.utf8))
    let (sameName, personal) = try await connect()
    XCTAssertTrue(EmbyLiveTVRecorder.canManage(try XCTUnwrap(personal as? EmbyServerConnection), permissions))
    XCTAssertEqual(personal.userID, "personal", "先用与 MP 账号同名的 Emby 用户")
    let (repeated, _) = try await connect()
    XCTAssertEqual(repeated.destination, sameName.destination, "人没变，已有卡片继续有效")

    await stub.respond("/Users", json: #"[{"Id":"root","Name":"Root","Policy":{"IsAdministrator":true}},{"Id":"admin","Name":"Admin"}]"#)
    let (configured, shared) = try await connect()
    XCTAssertEqual(shared.userID, "admin", "没有同名用户时用服务器配置里的用户")
    XCTAssertTrue(EmbyLiveTVRecorder.canManage(try XCTUnwrap(shared as? EmbyServerConnection), permissions))
    XCTAssertNotEqual(configured.destination, sameName.destination, "换了人，旧卡片不能沿用")

    await stub.respond("/Users", json: #"[{"Id":"root","Name":"Root","Policy":{"IsAdministrator":true}}]"#)
    let (_, fallback) = try await connect()
    XCTAssertEqual(fallback.userID, "root", "最后用 Emby 管理员")
    XCTAssertTrue(EmbyLiveTVRecorder.canManage(try XCTUnwrap(fallback as? EmbyServerConnection), permissions))

    await stub.respond("/mediaserver/account-bindings",
      json: #"[{"server":"Living","server_type":"emby","status":"bound","remote_username":"Mom","updated_at":5}]"#)
    await stub.respond("/Users", json: #"[{"Id":"root","Name":"Root","Policy":{"IsAdministrator":true}},{"Id":"mom","Name":"Mom"}]"#)
    let (_, bound) = try await connect()
    XCTAssertEqual(bound.userID, "mom", "绑定后改用本人")
    XCTAssertTrue(EmbyLiveTVRecorder.canManage(try XCTUnwrap(bound as? EmbyServerConnection), permissions))
  }

  func testBindingReminderShowsOnceAfterOrdinaryLoginOnly() async throws {
    let unbound = #"{"server":"Living","server_type":"emby","status":"unbound"}"#
    let bound = #"{"server":"Bedroom","server_type":"plex","status":"bound","remote_username":"A"}"#
    let builtin = #"{"server":"NAS","server_type":"zspace","status":"builtin"}"#
    for (admin, entries, expected) in [
      (false, [unbound, builtin], true), (false, [unbound, bound], false), (false, [builtin], false), (true, [unbound], false),
    ] {
      let manager = launch()
      defer { manager.current.invalidate() }
      let model = ContentViewModel(manager: manager)
      await configureLogin(id: 2, name: "same")
      await stub.respond("/login/access-token", json:
        #"{"access_token":"fresh","token_type":"bearer","user_id":2,"user_name":"same","super_user":\#(admin)}"#)
      await stub.respond("/user/current", json: #"{"id":2,"name":"same","is_superuser":\#(admin)}"#)
      await stub.respond("/mediaserver/account-bindings", json: "[\(entries.joined(separator: ","))]")
      _ = try await manager.login(username: "same", password: "test", serverURL: server, fromLoginPage: true)
      await model.bindingReminderTaskForTesting?.value
      XCTAssertEqual(model.remindsServerBinding, expected, "\(admin) \(entries)")
      guard expected else { continue }
      let own = try XCTUnwrap(manager.recordID)
      try login(manager, id: 1)
      XCTAssertFalse(model.remindsServerBinding, "换了账号，旧提示要收起")
      XCTAssertNil(book(manager).switchAccount(to: own))
      await model.bindingReminderTaskForTesting?.value
      XCTAssertFalse(model.remindsServerBinding, "切换账号不再提醒")
    }
  }

  func testFamilyRenewalDoesNotUpdateStoredLoginOrStartScope() async throws {
    let manager = launch()
    let admin = try login(manager, id: 1)
    try login(manager, id: 2)
    await configureLogin(id: 1, name: "same")
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    await proxy.prepare()
    XCTAssertTrue(proxy.isReady)
    XCTAssertFalse(proxy.createdSessionScope)
    XCTAssertEqual(manager.store.readAccount(admin)?.state.token, "token-1")
    XCTAssertEqual(manager.current.token, "token-2")
    let logins = await stub.calls(under: "/login/")
    XCTAssertEqual(logins.count, 1)
  }

  func testFamilyRejectsWrongIdentityAndDoesNotSwitchAfterSelection() async throws {
    let manager = launch()
    try login(manager, id: 3, administrator: true)
    let admin = try login(manager, id: 1)
    try login(manager, id: 2)
    await configureLogin(id: 1, name: "same")
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    await proxy.prepare()
    XCTAssertTrue(proxy.isReady)
    let probes = await stub.calls(under: "/user/current")
    XCTAssertEqual(probes.count, 2)
    let selected = await stub.header(named: "Authorization", forPath: "/api/v1/user/current")
    XCTAssertEqual(selected, "Bearer token-1")
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}"#)
    proxy.resume()
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .signInRequired)
    proxy.resume()
    await proxy.prepare()
    let all = await stub.calls(under: "/user/current")
    XCTAssertEqual(all.count, 3)
    XCTAssertTrue(manager.current.isValid)
    XCTAssertEqual(manager.current.token, "token-2")
    XCTAssertTrue(manager.removeAccount(admin))
    XCTAssertTrue(proxy.removed)
    XCTAssertEqual(proxy.availability, .absent)
  }

  func testFamilyBrokenMarkerCannotLoadOrRepairCredentials() throws {
    let manager = launch()
    let admin = try login(manager, id: 1)
    try login(manager, id: 2)
    XCTAssertNotNil(manager.store.readAccount(admin))
    let key = SessionStore.markerKey(admin.id)
    for storage in [StoredSessionMarker.Storage.tombstone, .keychain, .userDefaults] {
      let marker = StoredSessionMarker(revision: 5000, storage: storage)
      let encoded = try JSONEncoder().encode(marker)
      defaults.set(encoded, forKey: key)
      XCTAssertNil(manager.store.readAccount(admin))
      XCTAssertEqual(defaults.data(forKey: key), encoded)
    }
  }

  func testFamilyFailedKeyIsNotRetriedUntilForeground() async throws {
    try await verifyForegroundRetry(rotatingKey: false)
  }

  func testRemovingOnlyAdministratorBeforeFirstProbeShowsMissingAccount() async throws {
    let manager = launch()
    let admin = try login(manager, id: 1)
    try login(manager, id: 2)
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    XCTAssertEqual(proxy.status, .checking)
    XCTAssertTrue(manager.removeAccount(admin))
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .absent)
  }

  func testMemberRecoveryWakesUnavailableAdminAndExplicitRetryCanProbeAgain() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let api = manager.current
    defer { api.invalidate() }
    let pool = try await familyPool(manager)
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    await stub.respond("/user/current", status: 503)
    _ = try await pool.catalog()
    XCTAssertEqual(proxy.status, .unavailable)
    await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":true}"#)
    let retried = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(retried.playable.first?.access, .embyDirect)
    await stub.respond("/system/global", status: -1)
    proxy.resume()
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .unavailable)
    XCTAssertEqual(pool.currentServer(named: "Living")?.access, .moviePilot)
    try manager.acceptBaseSettings(nil, from: api, credential: api.session.credentialID,
      failure: VerificationFailure(reason: .timeout, underlying: URLError(.timedOut)))
    proxy.resume()
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.5"), from: api, credential: api.session.credentialID)
    await proxy.prepare()
    XCTAssertTrue(proxy.isReady)
  }

  func testAdminRetryUsesCatalogUpdatedWhileWaitingForLogin() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let pool = try await familyPool(manager)
    defer { pool.tearDown(); manager.current.invalidate() }
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    await stub.respond("/user/current", status: 503)
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .unavailable)

    await stub.respond("/mediaserver/clients", json: #"[{"name":"Old","type":"emby"}]"#)
    await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":true}"#)
    await stub.holdNext("/user/current")
    let retry = Task { try await pool.catalog(forceRefresh: true) }
    await stub.waitForRequest(path: "/api/v1/user/current", count: 2)
    XCTAssertNotNil(pool.currentServer(named: "Old"))
    await stub.respond("/mediaserver/clients", json: #"[{"name":"Living","type":"emby"}]"#)
    let latest = try? await pool.catalog(forceRefresh: true, waitForConnections: false)
    await stub.resumeHeld()
    let refreshed = try await retry.value
    XCTAssertEqual(latest?.playable.first?.access, .moviePilot)
    XCTAssertEqual(refreshed.playable.map(\.name), ["Living"])
    XCTAssertEqual(refreshed.playable.first?.destination, latest?.playable.first?.destination)
    XCTAssertEqual(refreshed.playable.first?.access, .embyDirect)
  }

  func testTemporaryEmbyProbeFailureRetriesWithUnchangedConfiguration() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    var now = Date()
    let pool = PlaybackServerPool(apiService: manager.current, mediaServerSession: session, now: { now })
    defer { pool.tearDown(); manager.current.invalidate() }
    await stub.respond("/System/Info/Public", status: -1)
    let offline = try await pool.catalog()
    XCTAssertEqual(offline.playable.first?.access, .moviePilot)
    await stub.respond("/System/Info/Public", json: #"{"Id":"living-room"}"#)
    await stub.respond("/Users", status: 503)
    now.addTimeInterval(10)
    _ = try await pool.catalog()
    let probes = await stub.calls(under: "/System/Info/Public")
    XCTAssertEqual(probes.count, 1)
    now.addTimeInterval(20)
    let unavailable = try await pool.catalog()
    XCTAssertEqual(unavailable.playable.first?.access, .moviePilot)
    let users = await stub.calls(under: "/Users")
    XCTAssertEqual(users.count, 1)
    await stub.respond("/Users", json: #"[{"Id":"personal","Name":"same"}]"#)
    now.addTimeInterval(30)
    let restored = try await pool.catalog()
    XCTAssertEqual(restored.playable.first?.access, .embyDirect)
    XCTAssertEqual(restored.playable.first?.destination, offline.playable.first?.destination)
  }

  func testEmbyTimeoutWithStaleConfigurationHonorsMoviePilotRetryAfter() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    var now = Date()
    let pool = PlaybackServerPool(apiService: manager.current, mediaServerSession: session, now: { now })
    defer { pool.tearDown(); manager.current.invalidate() }
    let first = try await pool.catalog()
    XCTAssertEqual(first.playable.first?.access, .embyDirect)
    await stub.respond("/system/setting/MediaServers", status: 429, headers: ["Retry-After": "90"])
    await stub.respond("/System/Info/Public", status: -1)
    let failed = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(failed.playable.first?.access, .moviePilot)
    let config = #"{"host":"\#(server)/api/v1","apikey":"test-key","username":"Admin"}"#
    await stub.respond("/system/setting/MediaServers",
      json: #"{"data":{"value":[{"name":"Living","type":"emby","enabled":true,"config":\#(config)}]}}"#)
    await stub.respond("/System/Info/Public", json: #"{"Id":"living-room"}"#)
    now.addTimeInterval(60)
    let throttled = try await pool.catalog()
    XCTAssertEqual(throttled.playable.first?.access, .moviePilot)
    let reads = await stub.calls(under: "/system/setting/MediaServers")
    XCTAssertEqual(reads.count, 2)
    now.addTimeInterval(60)
    let recovered = try await pool.catalog()
    XCTAssertEqual(recovered.playable.first?.access, .embyDirect)
  }

  func testTemporaryEmbyReadFailureShortensNextConnectionCheck() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    var now = Date()
    let pool = PlaybackServerPool(apiService: manager.current, mediaServerSession: session, now: { now })
    defer { pool.tearDown(); manager.current.invalidate() }
    let catalog = try await pool.catalog()
    let server = try XCTUnwrap(catalog.playable.first)
    XCTAssertEqual(server.access, .embyDirect)
    await stub.respond("/Users/personal/Items/42", status: -1)
    do {
      _ = try await pool.withConnection(to: server) { try await $0.item(id: "42", timeout: nil) }
      XCTFail("超时后应改用本人连接")
    } catch PlaybackServerPool.CatalogChange.superseded {}
    await stub.respond("/Users/personal/Items/42", json: #"{"Id":"42","Type":"Movie"}"#)
    now.addTimeInterval(10)
    let delayed = try await pool.catalog()
    XCTAssertEqual(delayed.playable.first?.access, .moviePilot)
    now.addTimeInterval(20)
    let restored = try await pool.catalog()
    let current = try XCTUnwrap(restored.playable.first)
    guard current.access == .embyDirect else { return XCTFail("读取超时后未恢复 Emby 直连") }
    XCTAssertEqual(current.destination, server.destination)
    let item = try await pool.withConnection(to: current) { try await $0.item(id: "42", timeout: nil) }
    XCTAssertEqual(item?.id, "42")
  }

  func testTemporaryBindingFailureRetriesAfterShortDelayWithoutPollingEveryTenSeconds() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    var now = Date()
    let pool = PlaybackServerPool(apiService: manager.current, mediaServerSession: session, now: { now })
    defer { pool.tearDown(); manager.current.invalidate() }
    await stub.respond("/mediaserver/account-bindings", status: -1)
    let failed = try await pool.catalog()
    XCTAssertEqual(failed.playable.first?.access, .moviePilot)
    await stub.respond("/mediaserver/account-bindings",
      json: #"[{"server":"Living","server_type":"emby","status":"bound","remote_username":"same"}]"#)
    now.addTimeInterval(10)
    _ = try await pool.catalog(forceRefresh: true, waitForConnections: false)
    let delayed = try await pool.catalog()
    XCTAssertEqual(delayed.playable.first?.access, .moviePilot)
    now.addTimeInterval(50)
    let restored = try await pool.catalog()
    XCTAssertEqual(restored.playable.first?.access, .embyDirect)
  }

  func testTemporaryConfigurationFailureReusesConnectionButRechecksBeforeExpiry() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    var now = Date()
    let pool = PlaybackServerPool(apiService: manager.current, mediaServerSession: session, now: { now })
    defer { pool.tearDown(); manager.current.invalidate() }
    let initial = try await pool.catalog()
    let first = try XCTUnwrap(initial.playable.first)
    let connection = try await pool.withConnection(to: first) { $0 }
    await stub.respond("/system/setting/MediaServers", status: -1)
    let stale = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(stale.playable.first, first)
    try connection.validateForReading()
    let config = #"{"host":"\#(server)/api/v1","apikey":"rotated"}"#
    await stub.respond("/system/setting/MediaServers",
      json: #"{"data":{"value":[{"name":"Living","type":"emby","enabled":true,"config":\#(config)}]}}"#)
    now.addTimeInterval(60)
    let fresh = try await pool.catalog()
    XCTAssertEqual(fresh.playable.first?.destination, first.destination)
    XCTAssertThrowsError(try connection.validateForReading())
    let key = await stub.header(named: "X-Emby-Token", forPath: "/api/v1/Users")
    XCTAssertEqual(key, "rotated")
  }

  func testDirectConnectionAdoptsReachableAddressAndRetiresPreviousConnection() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let pool = try await familyPool(manager)
    defer { pool.tearDown(); manager.current.invalidate() }
    let config = #"{"host":"\#(server)/api/v1","play_host":"\#(server)/api/v1/wan","apikey":"test-key"}"#
    await stub.respond("/system/setting/MediaServers",
      json: #"{"data":{"value":[{"name":"Living","type":"emby","enabled":true,"config":\#(config)}]}}"#)
    await stub.respond("/wan/System/Info/Public", status: -1)
    let initial = try await pool.catalog()
    let old = try XCTUnwrap(initial.playable.first)
    let connection = try await pool.withConnection(to: old) { try XCTUnwrap($0 as? EmbyServerConnection) }
    await stub.respond("/System/Info/Public", status: -1)
    await stub.respond("/wan/System/Info/Public", json: #"{"Id":"living-room"}"#)
    await stub.respond("/wan/Users", json: #"[{"Id":"personal","Name":"same"}]"#)
    let refreshed = try await pool.catalog(forceRefresh: true)
    let new = try XCTUnwrap(refreshed.playable.first)
    XCTAssertEqual(new.destination, old.destination)
    let updated = try await pool.withConnection(to: new) { try XCTUnwrap($0 as? EmbyServerConnection) }
    XCTAssertTrue(updated.client.baseURL.path.hasSuffix("/wan"))
    XCTAssertThrowsError(try connection.validateForReading())
    await stub.respond("/mediaserver/account-bindings", status: -1)
    _ = try await pool.catalog(forceRefresh: true)
    XCTAssertThrowsError(try updated.validateForReading())
  }

  func testForegroundRetryUsesUpdatedKeyBeforeConfigurationCacheExpires() async throws {
    try await verifyForegroundRetry(rotatingKey: true)
  }

  private func verifyForegroundRetry(rotatingKey: Bool) async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = { PlaybackCoordinator(apiService: $0, mediaServerSession: session) }
    let coordinator = api.sessionScope.playbackCoordinator
    let pool = coordinator.serverPoolForTesting
    await stub.respond("/Users", status: 401)
    for _ in 0..<2 {
      let servers = try await pool.catalog(forceRefresh: true)
      XCTAssertEqual(servers.playable.first?.access, .moviePilot)
    }
    let probes = await stub.calls(under: "/Users")
    XCTAssertEqual(probes.count, 1)
    coordinator.noteEnteredBackground()
    if rotatingKey {
      let config = #"{"host":"\#(server)/api/v1","apikey":"rotated","username":"Admin"}"#
      await stub.respond("/system/setting/MediaServers",
        json: #"{"data":{"value":[{"name":"Living","type":"emby","enabled":true,"config":\#(config)}]}}"#)
    }
    await stub.respond("/Users", json: #"[{"Id":"personal","Name":"same"}]"#)
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    proxy.resume()
    await proxy.prepare()
    coordinator.refreshWatchStateAfterReturningToForeground()
    let restored = try await pool.catalog()
    XCTAssertEqual(restored.playable.first?.access, .embyDirect)
    let key = await stub.header(named: "X-Emby-Token", forPath: "/api/v1/Users")
    XCTAssertEqual(key, rotatingKey ? "rotated" : "test-key")
    _ = try await pool.catalog(forceRefresh: true, waitForConnections: false)
    _ = try await pool.catalog()
    let reads = await stub.calls(under: "/system/setting/MediaServers")
    XCTAssertEqual(reads.count, 3)
  }

  func testMoviePilotOnlyGroupRecoveryPreparesAdministratorWithoutTrialPermission() async throws {
    let previous = PlaybackPreferences.moviePilotOnly
    PlaybackPreferences.setMoviePilotOnly(true)
    defer { PlaybackPreferences.setMoviePilotOnly(previous) }
    let manager = launch()
    try login(manager, id: 1)
    let member = try login(manager, id: 2)
    let api = manager.current
    defer { api.invalidate() }
    let session = await familySession()
    let coordinator = PlaybackCoordinator(apiService: api, mediaServerSession: session, isEnabledInSettings: { true })
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    XCTAssertEqual(proxy.availability, .checking)
    XCTAssertFalse(api.accessPolicy.canViewHistory)
    XCTAssertFalse(api.accessPolicy.canSubscribe(to: "电视剧"))
    let context = try XCTUnwrap(EpisodePlaybackContext(
      media: MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "测试剧集", type: "电视剧"),
      episodeGroup: "split", seasons: [4], libraryItem: MediaServerItemRef(itemID: "s1", server: "Living")))
    let episode = MoviePilotEpisode(TmdbEpisode(id: 401, episodeNumber: 1), season: 4, index: 0)
    await stub.respond("/mediaserver/detail", json: #"{"item_id":"s1","item_type":"Series","title":"测试剧集","tmdb_id":"100"}"#)
    await stub.respond("/mediaserver/seasons",
      json: #"[{"item_id":"s04","item_type":"Season","title":"第四季","season_number":4,"series_id":"s1"}]"#)
    await stub.respond("/mediaserver/season-episodes",
      json: #"[{"item_id":"e1","item_type":"Episode","title":"第一集","season_number":4,"episode_number":1,"series_id":"s1"}]"#)
    await stub.respond("/tmdb/100/4", json: "[]")
    await stub.respond("/mediaserver/episodes/s1/4", json: #"{"1":"e1"}"#)
    await stub.respond("/media/seasons", json: #"[{"season_number":1}]"#)
    await stub.respond("/media/groups/100", json: #"[{"id":"split","name":"分季","group_count":1,"episode_count":1}]"#)
    await stub.respond("/media/group/seasons/split", json: #"[{"season_number":4,"episode_count":1}]"#)
    await stub.respond("/history/transfer", json: #"{"list":[],"total":0}"#)
    _ = await coordinator.episodePlaybackLookup(for: [episode], context: context)
    let groups = await stub.calls(under: "/media/groups/100")
    XCTAssertFalse(groups.isEmpty)
    await stub.waitForRequest(path: "/api/v1/history/transfer")
    let authorization = await stub.header(named: "Authorization", forPath: "/api/v1/history/transfer")
    XCTAssertEqual(authorization, "Bearer token-1")
    XCTAssertEqual(manager.recordID, member.id)
    let settings = await stub.calls(under: "/system/setting/MediaServers")
    XCTAssertTrue(settings.isEmpty)
  }

  func testFamilyMoviePilotOnlyDoesNotRequestAdminConfiguration() async throws {
    let preference = PlaybackPreferences.moviePilotOnly
    PlaybackPreferences.setMoviePilotOnly(true)
    defer { PlaybackPreferences.setMoviePilotOnly(preference) }
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let pool = try await familyPool(manager)
    let catalog = try await pool.catalog()
    XCTAssertEqual(catalog.playable.first?.access, .moviePilot)
    let calls = await stub.calls(under: "/system/setting/MediaServers")
    XCTAssertTrue(calls.isEmpty)
  }

  func testProbeCannotReplaceOtherAccountsPlaintextLogin() async throws {
    try await verifyMismatchedUser(renew: false)
  }

  func testRenewalCannotReplaceOtherAccountsPlaintextLogin() async throws {
    try await verifyMismatchedUser(renew: true)
  }

  private func verifyMismatchedUser(renew: Bool) async throws {
    await configureLogin(id: 2, name: "other")
    let manager = launch()
    let accounts = book(manager)
    keychain.canWrite = false
    let other = try login(manager, id: 2, name: "other")
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
    let row = try XCTUnwrap(manager.store.index.account(other.id))
    let consent = manager.store.consent(for: row.profileKey)
    let raw = try XCTUnwrap(defaults.string(forKey: SessionStore.recordKey(row.id)))
    keychain.canWrite = true
    let original = try login(manager, id: 1, name: "original")
    keychain.canWrite = false
    if renew {
      do {
        _ = try await manager.reloginStoredSession()
        XCTFail("自动续期不能切换账号")
      } catch APIError.credentialsRejected {} catch is CancellationError {}
    } else {
      await manager.current.verifyAccount(.foreground)
    }
    XCTAssertNil(manager.session.token)
    XCTAssertEqual(accounts.signInTarget?.id, original.id)
    XCTAssertNil(manager.store.restoreAccount(original.id))
    XCTAssertEqual(manager.store.index.account(row.id), row)
    XCTAssertEqual(manager.store.consent(for: row.profileKey), consent)
    XCTAssertEqual(defaults.string(forKey: SessionStore.recordKey(row.id)), raw)
    XCTAssertEqual(launch().store.restoreAccount(row.id)?.password, "pw-2")
  }

  func testRenameFollowsProfileForRenewalAndAllowsCorrectionAtSignIn() async throws {
    await configureLogin(id: 1, name: "renamed")
    let manager = launch()
    let accounts = book(manager)
    let original = try login(manager, id: 1, name: "original")
    await manager.current.verifyAccount(.foreground)
    XCTAssertEqual(accounts.currentAccount?.loginName, "renamed")
    XCTAssertEqual(manager.store.restoreAccount(original.id)?.username, "renamed")
    _ = try await manager.reloginStoredSession()
    let automatic = await stub.lastLoginName
    XCTAssertEqual(automatic, "renamed")
    manager.logout()
    let target = try XCTUnwrap(accounts.signInTarget)
    XCTAssertEqual(target.loginName, "renamed")
    try await accounts.relogin(target, username: "auth+alias", password: "new")
    let manual = await stub.lastLoginName
    XCTAssertEqual(manual, "auth+alias")
    await configureLogin(id: 1, name: "newDisplay")
    await manager.current.verifyAccount(.foreground)
    XCTAssertEqual(accounts.currentAccount?.id, original.id)
    XCTAssertEqual(accounts.currentAccount?.username, "newDisplay")
    XCTAssertEqual(accounts.currentAccount?.loginName, "auth+alias")
    XCTAssertEqual(launch().storedUsername, "auth+alias")
  }

  func testAddAccountRejectsQueryAndFragmentWithoutReplacingCurrentAccount() async throws {
    let manager = launch()
    let accounts = book(manager)
    let original = try login(manager, id: 1)
    let client = manager.current
    await stub.reset()
    for suffix in ["/mp?lang=zh", "/mp/#/dashboard", "/mp?lang=%FF", "/mp#%FF"] {
      do {
        try await accounts.addAccount(serverURL: server + suffix, username: "other", password: "pw")
        XCTFail("不应向网页地址发送登录请求")
      } catch APIError.invalidURL {}
      XCTAssertTrue(manager.current === client && client.isValid)
      XCTAssertEqual(accounts.currentAccountID, original.id)
    }
    let logins = await stub.calls(under: "/login/")
    XCTAssertTrue(logins.isEmpty)
  }

  func testFailedAddLeavesCurrentAccountAndItsSaveDecisionInPlace() async throws {
    await configureLogin(id: 2, name: "new")
    let manager = launch()
    let accounts = book(manager)
    keychain.canWrite = false
    let original = try login(manager, id: 1)
    let request = try XCTUnwrap(manager.pendingPlaintextConsent)
    let client = manager.current
    keychain.canWrite = true
    defaults.blockedWrite = SessionStore.indexKey
    do {
      try await accounts.addAccount(serverURL: server, username: "new", password: "secret")
      XCTFail("无法写入索引时应留在原账号")
    } catch APIError.serverMessage(let message) {
      XCTAssertTrue(message.contains("账号列表"))
    }
    XCTAssertTrue(manager.current === client && client.isValid)
    XCTAssertEqual(manager.pendingPlaintextConsent, request)
    XCTAssertEqual(accounts.currentAccountID, original.id)
    XCTAssertEqual(accounts.accounts.map(\.id), [original.id])
    defaults.blockedWrite = nil
    manager.respondToPlaintextConsent(request, allow: true)
    XCTAssertEqual(launch().session.token, "token-1")
  }

  func testFailedAddPreservesRestorableCredentialsEvenForDuplicateProfile() async throws {
    let manager = launch()
    let accounts = book(manager)
    let row = try login(manager, id: 1, name: "original")
    let client = manager.current
    defaults.blockedWrite = SessionStore.indexKey
    for id in [2, 1] {
      await configureLogin(id: id, name: "candidate")
      do {
        try await accounts.addAccount(serverURL: server, username: "candidate", password: "new")
        XCTFail("索引未保存时不应切换")
      } catch APIError.serverMessage {}
      XCTAssertTrue(manager.current === client && client.isValid)
      XCTAssertEqual(accounts.currentAccount?.loginID, row.loginID)
      let restarted = launch()
      XCTAssertEqual(restarted.session.token, "token-1")
      XCTAssertEqual(restarted.storedUsername, "original")
      XCTAssertEqual(restarted.storedPassword, "pw-1")
    }
  }

  func testStandaloneSettingsRefreshPublishesBothStorageTransitions() throws {
    let manager = launch()
    let accounts = book(manager)
    keychain.canWrite = false
    let row = try login(manager, id: 1)
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
    for (canWrite, version) in [(true, "v3.3.6"), (false, "v3.3.7")] {
      keychain.canWrite = canWrite
      try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: version),
        from: manager.current, credential: manager.session.credentialID)
      XCTAssertEqual(manager.store.savedStorage(for: row.id), canWrite ? .keychain : .userDefaults)
      XCTAssertEqual(accounts.currentAccount?.credential, canWrite ? .keychain : .plaintext)
      XCTAssertEqual(accounts.currentAccount?.backendVersion, manager.session.backendVersion.readable?.description)
    }
  }

  func testUnreadableRecordKeepsCurrentClientAndOffersOnlyTargetSignIn() throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let b = try login(manager, id: 2)
    let active = manager.current
    keychain.canRead = false
    let target = try XCTUnwrap(accounts.switchAccount(to: a.id))
    XCTAssertEqual(target.id, a.id)
    XCTAssertTrue(target.needsSignIn)
    XCTAssertTrue(manager.current === active && active.isValid)
    XCTAssertEqual(manager.recordID, b.id)
    XCTAssertEqual(manager.store.index.restoreID, b.id)
    XCTAssertNil(accounts.signInTarget)
    XCTAssertTrue(accounts.remove(target))
    XCTAssertEqual(accounts.accounts.map(\.id), [b.id])
  }

  func testOnlyOneSignInPresentationAfterLogoutAndMFA() throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    accounts.logout(try XCTUnwrap(accounts.currentAccount))
    XCTAssertEqual(accounts.signInTarget?.id, a.id)
    XCTAssertEqual(accounts.signInTarget?.credential, .needsSignIn(.signedOut))
    accounts.consumeSignInTarget()
    XCTAssertNil(accounts.signInTarget)
    XCTAssertEqual(book(launch()).signInTarget?.credential, .needsSignIn(.signedOut))
    let b = try login(manager, id: 2)
    manager.requireReauthentication(reason: .mfaUnsupported)
    XCTAssertEqual(accounts.signInTarget?.id, b.id)
    XCTAssertEqual(accounts.signInTarget?.credential, .needsSignIn(.mfaUnsupported))
    XCTAssertNil(manager.loginDraft)
    try login(manager, id: 2)
    manager.logout()
    XCTAssertNil(accounts.signInTarget)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(b.id))))
    XCTAssertNil(accounts.signInTarget)
    XCTAssertEqual(accounts.accounts.map(\.id), [a.id])
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(a.id))))
    XCTAssertTrue(accounts.accounts.isEmpty)
    XCTAssertNil(launch().session.token)
  }

  func testUnreadableAutomaticRestoreStillPromptsForOnlyThatAccount() throws {
    let manager = launch()
    let a = try login(manager, id: 1)
    let b = try login(manager, id: 2)
    keychain.canRead = false
    let restarted = launch()
    let accounts = book(restarted)
    XCTAssertEqual(accounts.signInTarget?.id, b.id)
    XCTAssertEqual(accounts.signInTarget?.credential, .needsSignIn(.expired))
    XCTAssertEqual(accounts.account(a.id)?.credential, .keychain)
    keychain.canRead = true
    XCTAssertNil(accounts.switchAccount(to: a.id))
    XCTAssertEqual(restarted.recordID, a.id)
  }

  func testRetainedRowsHaveIndependentConsentAndUnsavedAccountDoesNotTravel() throws {
    let manager = launch()
    keychain.canWrite = false
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let pending = try XCTUnwrap(manager.pendingPlaintextConsent)
    let b = try login(manager, id: 2)
    manager.respondToPlaintextConsent(pending, allow: true)
    XCTAssertEqual(accounts.account(a.id)?.credential, .needsSignIn(.notSaved))
    XCTAssertEqual(accounts.account(b.id)?.credential, .sessionOnly)
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
    XCTAssertEqual(accounts.account(b.id)?.credential, .plaintext)
    XCTAssertEqual(accounts.switchAccount(to: a.id)?.id, a.id)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(a.id))))
    XCTAssertEqual(launch().recordID, b.id)
    XCTAssertEqual(manager.store.restoreAccount(b.id)?.state.token, "token-2")
  }

  func testConfirmationAllowsFirstOwnerButRejectsReplacedLoginOrRemovedRow() throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1, owner: nil)
    let pending = try XCTUnwrap(accounts.account(a.id))
    try login(manager, id: 1, source: .probe)
    XCTAssertTrue(accounts.remove(pending))
    let replacement = try login(manager, id: 1)
    XCTAssertNotEqual(replacement.id, a.id)
    XCTAssertFalse(accounts.remove(pending))
    let confirmed = try XCTUnwrap(accounts.currentAccount)
    let renamed = try login(manager, id: 1, owner: "b", name: "renamed")
    XCTAssertEqual(renamed.id, replacement.id)
    XCTAssertFalse(accounts.remove(confirmed))
    accounts.logout(confirmed)
    XCTAssertEqual(manager.recordID, renamed.id)
    try login(manager, id: 1, base: server + "/other")
    try login(manager, id: 1, base: "https://another.local")
    XCTAssertEqual(accounts.accounts.count, 3)
    XCTAssertEqual(accounts.accounts.first?.username, "renamed")
  }

  private func cardLink() throws -> URL {
    try TopShelfDeepLink.url(for: TopShelfRoutePayload(
      entryOrigin: .recommend, source: "themoviedb", mediaID: nil, mediaIDPrefix: nil, tmdbID: 42, doubanID: nil, bangumiID: nil,
      anilistID: nil, imdbID: nil, tvdbID: nil, title: "电影", type: "电影", year: "2026",
      season: nil, posterPath: nil, collectionID: nil, overview: nil, voteAverage: nil))
  }

  private func seedPicker(base: String? = nil) throws -> (StoredAccount, StoredAccount) {
    let manager = launch()
    let a = try login(manager, id: 1, base: base)
    let b = try login(manager, id: 2, base: base)
    book(manager).selectsAccountAtLaunch = true
    try shelf.saveState(TopShelfSharedState(schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: b.imageNamespace, selection: TopShelfSelection(shelfID: "plugin/test", title: "榜单"),
      snapshot: nil))
    return (a, b)
  }

  /// 卡片不说明该用谁的账号：先等电视前的人选好，再用他的账号打开那部片。
  func testCardWaitsForAccountChoiceAndOpensWithWhoeverIsChosen() async throws {
    for choosesLast in [true, false] {
      // 桩由各用例共用，别处晚到的请求也会记进来；用专属路径只看这一轮的。
      let path = "/picker-\(choosesLast)"
      let (a, b) = try seedPicker(base: server + path)
      let manager = launch()
      let accounts = book(manager)
      let content = ContentViewModel(manager: manager)
      content.scenePhaseDidChange(.active)
      let top = TopShelfManager(manager: manager, store: shelf)
      top.start()
      await content.prepareStartupIfNeeded()
      XCTAssertTrue(accounts.awaitsLaunchSelection)
      XCTAssertEqual(
        content.handleTopShelfURL(try cardLink(), router: TopShelfNavigationRouter(store: shelf)), .accepted)
      XCTAssertTrue(accounts.awaitsLaunchSelection, "收到卡片也不替用户选账号")
      XCTAssertNil(manager.session.token)
      XCTAssertEqual(try shelf.loadState()?.activeSessionID, b.imageNamespace)
      try await Task.sleep(for: .milliseconds(200))
      let paths = await stub.requestPaths().filter { $0.hasPrefix(path) }
      XCTAssertEqual(paths, [], "选好账号之前不发请求")
      XCTAssertTrue(content.isOpeningTopShelf)

      let chosen = choosesLast ? b : a
      XCTAssertNil(accounts.switchAccount(to: chosen.id))
      XCTAssertEqual(manager.recordID, chosen.id)
      try await waitFor {
        content.topShelfRoute.map { content.recommendNavigation.topEntryID == $0.id } == true
      }
      XCTAssertEqual(content.topShelfRoute?.media.tmdb_id, 42)
      XCTAssertEqual(content.selectedTab, .recommend)
      content.cancelTopShelfOpening()
    }
  }

  /// 选中的账号要重新登录：那部片一直等到登录成功。
  func testCardWaitsThroughSignInWhenChosenAccountNeedsIt() async throws {
    let (_, b) = try seedPicker()
    let manager = launch()
    let accounts = book(manager)
    let content = ContentViewModel(manager: manager)
    content.scenePhaseDidChange(.active)
    XCTAssertEqual(
      content.handleTopShelfURL(try cardLink(), router: TopShelfNavigationRouter(store: shelf)), .accepted)
    keychain.canRead = false
    XCTAssertEqual(accounts.switchAccount(to: b.id)?.id, b.id)
    XCTAssertNil(manager.session.token)
    XCTAssertTrue(content.isOpeningTopShelf)
    keychain.canRead = true
    try login(manager, id: 2)
    try await waitFor {
      content.topShelfRoute.map { content.recommendNavigation.topEntryID == $0.id } == true
    }
    XCTAssertEqual(content.topShelfRoute?.media.tmdb_id, 42)
    content.cancelTopShelfOpening()
  }

  /// 服务器不认保存的登录：详情页不论有没有先显示出来，都等重新登录后接着打开，登录花多久都不算打不开。
  func testCardWaitsThroughSignInWhenServerRejectsSavedLogin() async throws {
    for wasPresented in [false, true] {
      await stub.reset()
      try login(launch(), id: 2)
      await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
      await stub.setLoginFailure(statusCode: 401)
      await stub.holdNext("/user/current")
      let manager = launch()
      let content = ContentViewModel(manager: manager)
      content.scenePhaseDidChange(.active)
      XCTAssertEqual(
        content.handleTopShelfURL(try cardLink(), router: TopShelfNavigationRouter(store: shelf)), .accepted)
      let opened = try XCTUnwrap(content.topShelfRoute?.id)
      XCTAssertEqual(content.recommendNavigation.topEntryID, opened)
      let startup = Task { await content.prepareStartupIfNeeded() }
      await stub.waitForRequest(path: "/api/v1/user/current")
      if wasPresented { content.finishTopShelfOpening(id: opened) }
      await stub.resumeHeld()
      await startup.value

      XCTAssertNil(manager.session.token)
      XCTAssertFalse(content.canPresentContent)
      try await Task.sleep(for: ContentViewModel.topShelfOpeningTimeout + .milliseconds(300))
      XCTAssertTrue(content.isOpeningTopShelf, "详情页先显示过：\(wasPresented)")
      XCTAssertNil(content.topShelfRejection)

      await stub.reset()
      try login(manager, id: 2)
      try await waitFor {
        content.topShelfRoute.map { content.recommendNavigation.topEntryID == $0.id } == true
      }
      XCTAssertEqual(content.topShelfRoute?.media.tmdb_id, 42)
      XCTAssertEqual(content.selectedTab, .recommend)
      content.cancelTopShelfOpening()
    }
  }

  /// 停在选账号页时离开 App，等着打开的片作废。冷启动最初的后台阶段不算离开，卡片可能刚送到。
  func testLeavingAccountPickerForgetsTheCardButColdLaunchPhaseDoesNot() throws {
    let (_, b) = try seedPicker()
    let manager = launch()
    let accounts = book(manager)
    let content = ContentViewModel(manager: manager)
    let router = TopShelfNavigationRouter(store: shelf)
    XCTAssertEqual(content.handleTopShelfURL(try cardLink(), router: router), .accepted)
    content.scenePhaseDidChange(.background)
    content.scenePhaseDidChange(.inactive)
    content.scenePhaseDidChange(.active)
    XCTAssertTrue(content.isOpeningTopShelf)
    content.scenePhaseDidChange(.inactive)
    XCTAssertTrue(content.isOpeningTopShelf, "只是失去焦点还没离开")
    content.scenePhaseDidChange(.background)
    XCTAssertFalse(content.isOpeningTopShelf)
    XCTAssertNil(content.topShelfRoute)
    content.scenePhaseDidChange(.active)
    XCTAssertNil(accounts.switchAccount(to: b.id))
    XCTAssertNil(content.topShelfRoute)
    XCTAssertEqual(content.selectedTab, .home)
    XCTAssertNil(content.topShelfRejection)
  }

  func testColdShelfUsesNewlySupportedTMDBTargetWithoutLoadingDoubanFirst() async throws {
    try await checkColdShelfDetail(previous: "v3.2.8", current: "v3.2.9", tmdbID: 456)
  }

  func testColdShelfKeepsDoubanWhenTMDBDefaultIsNoLongerSupported() async throws {
    try await checkColdShelfDetail(previous: "v3.2.9", current: "v3.2.8", tmdbID: 456)
  }

  func testColdShelfCanConfirmMissingTMDBIDAfterUpgrade() async throws {
    try await checkColdShelfDetail(previous: "v3.2.8", current: "v3.2.9", tmdbID: nil)
  }

  private func checkColdShelfDetail(previous: String, current: String, tmdbID: Int?) async throws {
    let key = SystemViewModel.defaultOpenTMDBDetailKey
    let oldValue = UserDefaults.standard.object(forKey: key)
    UserDefaults.standard.set(true, forKey: key)
    defer { UserDefaults.standard.set(oldValue, forKey: key) }
    try login(launch(), id: 1, backendVersion: previous)
    await configureLogin(id: 1, name: "same")
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"\#(current)"}"#)
    await stub.respond("/system/global/user", json: "{}")
    await stub.respond("/media/123", json: #"{"title":"电影","douban_id":"123","type":"电影","source":"douban"}"#)
    await stub.respond("/media/456", json: #"{"title":"电影","tmdb_id":456,"type":"电影","source":"themoviedb"}"#)
    await stub.respond("/media/mapping", json:
      #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#)
    let manager = launch()
    let model = ContentViewModel(manager: manager)
    let stack = model.recommendNavigation
    defer { stack.retire() }
    stack.setStackForeground(true)
    let url = try TopShelfDeepLink.url(for: TopShelfRoutePayload(
      entryOrigin: .recommend, source: "douban", mediaID: nil, mediaIDPrefix: nil, tmdbID: tmdbID,
      doubanID: "123", bangumiID: nil, anilistID: nil, imdbID: nil, tvdbID: nil,
      title: "电影", type: "电影", year: "2026", season: nil, posterPath: nil, collectionID: nil))
    XCTAssertEqual(manager.session.backendVersion, BackendVersion(previous).pending)
    XCTAssertTrue(model.isPreparingStartupSession)
    XCTAssertEqual(model.handleTopShelfURL(url, router: TopShelfNavigationRouter(store: shelf)), .accepted)
    let entry = try XCTUnwrap(model.topShelfRoute?.navigationEntry)
    let lifecycle = stack.lifecycle(for: entry)
    XCTAssertEqual(stack.detailTarget(for: entry)?.identity?.source, "douban")
    model.finishTopShelfOpening(id: entry.id)
    // 冷启动转场可能短暂切走 Tab，不能因此提前开始加载来源页或丢掉待确认的目标。
    stack.setStackForeground(false)
    await model.prepareStartupIfNeeded()
    XCTAssertTrue(model.recommendNavigation === stack)
    XCTAssertEqual(manager.session.backendVersion, BackendVersion(current))
    let beforeLoad = await stub.requestPaths()
    XCTAssertFalse(beforeLoad.contains { $0.hasPrefix("/api/v1/media/") })

    stack.startDeferredMediaLoads()
    stack.startDeferredMediaLoads()
    stack.setStackForeground(true)
    let opensTMDB = current == "v3.2.9"
    try await waitFor { !stack.isResolvingDetailTarget(entryID: entry.id) }
    XCTAssertEqual(stack.detailTarget(for: entry)?.identity?.source, opensTMDB ? "themoviedb" : "douban")
    XCTAssertEqual(stack.path.count, 1)
    XCTAssertEqual(stack.topEntryID, entry.id)
    XCTAssertTrue(stack.lifecycle(for: entry) === lifecycle)
    try await waitFor { stack.preloadTask(for: entry)?.fullDetail != nil }
    let paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/456" }.count, opensTMDB ? 1 : 0)
    if tmdbID != nil {
      XCTAssertEqual(paths.filter { $0 == "/api/v1/media/123" }.count, opensTMDB ? 0 : 1)
    }
    stack.path.removeLast()
    XCTAssertEqual(stack.path.count, 0)
  }

  func testColdLaunchRenewsShelfTokenWithoutRebuildingFreshCards() async throws {
    try await checkFreshShelfOnStartup(chooseLastAccount: false, expired: true)
  }

  func testChoosingLastAccountRenewsShelfTokenWithoutRebuildingFreshCards() async throws {
    try await checkFreshShelfOnStartup(chooseLastAccount: true, expired: true)
  }

  func testColdLaunchReturnsFreshShelfToReadyWithoutTokenRenewal() async throws {
    try await checkFreshShelfOnStartup(chooseLastAccount: false, expired: false)
  }

  private func checkFreshShelfOnStartup(chooseLastAccount: Bool, expired: Bool) async throws {
    let seed = launch()
    if chooseLastAccount { try login(seed, id: 2) }
    let last = try login(seed, id: 1)
    book(seed).selectsAccountAtLaunch = chooseLastAccount
    let namespace = last.imageNamespace
    defer { TopShelfCredentials.delete(namespace) }
    let publisher = TopShelfManager(
      manager: seed, store: shelf, fetchSources: { [] },
      fetchRecommendations: { _ in
        (1...6).map { (id: Int) in
          MediaInfo(tmdb_id: id, source: "themoviedb", title: "卡片\(id)", type: "电影",
            backdrop_path: "https://images.local/\(id).jpg")
        }
      }, fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      notifyChange: {})
    await publisher.refreshNow()
    let published = try XCTUnwrap(shelf.loadState())
    let configuration = try XCTUnwrap(published.refreshConfiguration)
    XCTAssertTrue(shelf.isFresh(published, configuration: configuration, at: Date()))
    XCTAssertEqual(TopShelfCredentials.read(namespace), "token-1")

    await configureLogin(id: 1, name: "same")
    await stub.respond("/system/global/user", json: "{}")
    let manager = launch()
    let content = ContentViewModel(manager: manager)
    let top = TopShelfManager(
      manager: manager, store: shelf, fetchSources: { [] },
      fetchRecommendations: { _ in XCTFail("启动时不应重取仍有效的榜单"); return [] },
      notifyChange: {})
    if chooseLastAccount {
      await content.prepareStartupIfNeeded()
      let accounts = book(manager)
      XCTAssertTrue(accounts.awaitsLaunchSelection)
      XCTAssertNil(accounts.switchAccount(to: last.id))
    }
    // 与前台启动时的 ContentView 一样，账号校验结束就允许同步，不手动触发刷新。
    let priority = content.$isPreparingStartupSession.sink { top.setSynchronizationDeferred($0) }
    defer { priority.cancel() }
    top.start()
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertNil(manager.current.loadedSettings)
    XCTAssertEqual(top.status, .waitingForSession)
    XCTAssertNil(try shelf.loadState()?.refreshConfiguration)
    XCTAssertNil(TopShelfCredentials.read(namespace))
    XCTAssertEqual(try shelf.loadState()?.snapshot, published.snapshot)

    if expired {
      await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
      await stub.holdNext("/user/current")
      let startup = Task { await content.prepareStartupIfNeeded() }
      await stub.waitForRequest(path: "/api/v1/user/current")
      await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":true}"#)
      await stub.resumeHeld()
      await startup.value
    } else {
      await content.prepareStartupIfNeeded()
    }
    let expectedToken = expired ? "fresh" : "token-1"
    XCTAssertEqual(manager.session.token, expectedToken)
    XCTAssertEqual(manager.session.imageNamespace, namespace)
    try await waitFor { top.status == .ready }
    XCTAssertEqual(TopShelfCredentials.read(namespace), expectedToken)
    let restored = try XCTUnwrap(shelf.loadState())
    XCTAssertEqual(restored.refreshConfiguration, configuration)
    XCTAssertEqual(restored.snapshot, published.snapshot)
  }

  func testChoosingLastAccountOfflineKeepsSnapshotAndOpensCard() async throws {
    await stub.reset()
    for path in ["/user/current", "/system/global", "/widget/context"] {
      await stub.respond(path, status: -1)
    }
    let (_, last) = try seedPicker()
    let manager = launch()
    let accounts = book(manager)
    let content = ContentViewModel(manager: manager)
    let top = TopShelfManager(manager: manager, store: shelf)
    let selection = try XCTUnwrap(top.selection)
    let key = try XCTUnwrap(last.cleanupIdentity?.shelfKey)
    let link = try cardLink()
    let configuration = TopShelfRefreshConfiguration(
      sessionID: last.imageNamespace, accountKey: key, baseURL: server,
      useImageCache: false, bangumiProxyEnabled: false, bangumiImageDomain: nil)
    let snapshot = TopShelfSnapshot(
      sessionID: last.imageNamespace, selection: selection, generatedAt: Date(),
      items: [TopShelfSnapshotItem(identifier: "themoviedb:42", title: "离线快照",
        imageRelativePath: "images/old.jpg", displayURL: link)], refreshConfiguration: configuration)
    try shelf.saveState(TopShelfSharedState(schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: last.imageNamespace, selection: selection, snapshot: snapshot,
      refreshConfiguration: configuration))
    await content.prepareStartupIfNeeded()
    XCTAssertTrue(accounts.awaitsLaunchSelection)
    XCTAssertNil(accounts.switchAccount(to: last.id))
    XCTAssertEqual(manager.session.imageNamespace, last.imageNamespace)
    XCTAssertEqual(try shelf.loadState()?.snapshot, snapshot)
    XCTAssertEqual(content.handleTopShelfURL(link, router: TopShelfNavigationRouter(store: shelf)), .accepted)
    XCTAssertEqual(content.recommendNavigation.topEntryID, content.topShelfRoute?.id)
    top.start()
    XCTAssertNil(try shelf.loadState()?.refreshConfiguration)
    await content.prepareStartupIfNeeded()
    XCTAssertTrue(content.canPresentContent)
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertEqual(try shelf.loadState()?.snapshot, snapshot)
    XCTAssertNil(try shelf.loadState()?.refreshConfiguration)
  }

  func testChoosingOtherAccountWithdrawsOldShelfButItsCardStillOpens() throws {
    let (a, _) = try seedPicker()
    let manager = launch()
    let accounts = book(manager)
    let content = ContentViewModel(manager: manager)
    XCTAssertNil(accounts.switchAccount(to: a.id))
    XCTAssertEqual(manager.recordID, a.id)
    XCTAssertNotEqual(manager.session.imageNamespace, a.imageNamespace)
    XCTAssertNil(try shelf.loadState()?.activeSessionID)
    XCTAssertTrue(content.isPreparingStartupSession)
    XCTAssertEqual(
      content.handleTopShelfURL(try cardLink(), router: TopShelfNavigationRouter(store: shelf)), .accepted)
    XCTAssertEqual(content.recommendNavigation.topEntryID, content.topShelfRoute?.id)
    content.cancelTopShelfOpening()
  }

  func testRemoveLastUsedRowWhileWaitingClearsFocusButDoesNotEnterRemainingAccount() throws {
    let (a, b) = try seedPicker()
    let key = AccountPreferenceID.focusEmphasis.storageKey(profileKey: b.profileKey)
    defaults.set(false, forKey: key)
    let manager = launch()
    let content = ContentViewModel(manager: manager)
    let accounts = book(manager)
    var updates = 0
    let observation = content.objectWillChange.sink { updates += 1 }
    defer { observation.cancel() }
    XCTAssertFalse(content.focusEmphasisEnabled)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(b.id))))
    XCTAssertGreaterThan(updates, 0)
    XCTAssertTrue(content.focusEmphasisEnabled)
    XCTAssertNil(manager.recordID)
    XCTAssertNil(accounts.signInTarget)
    XCTAssertNil(try shelf.loadState()?.activeSessionID)
    XCTAssertEqual(accounts.accounts.map(\.id), [a.id])
    let restarted = launch()
    let remaining = book(restarted)
    XCTAssertFalse(restarted.awaitsLaunchSelection)
    XCTAssertNil(remaining.signInTarget)
    XCTAssertNil(restarted.session.token)
    XCTAssertEqual(remaining.account(a.id)?.credential, .keychain)
    XCTAssertNil(remaining.switchAccount(to: a.id))
    XCTAssertEqual(restarted.session.token, "token-1")
  }

  func testRemovalMustRevokePlaintextBeforeForgettingAnAccount() throws {
    let manager = launch()
    let accounts = book(manager)
    let notifications = NotificationManager(manager: manager)
    keychain.canWrite = false
    let a = try login(manager, id: 1)
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
    let b = try login(manager, id: 2)
    manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
    let target = try XCTUnwrap(accounts.account(a.id))
    defaults.blocked = SessionStore.consentPrefix + a.profileKey
    XCTAssertFalse(accounts.remove(target))
    XCTAssertTrue(notifications.isShowing)
    XCTAssertTrue(notifications.message.contains("重试"))
    XCTAssertEqual(accounts.account(a.id)?.credential, .plaintext)
    XCTAssertEqual(manager.recordID, b.id)
    defaults.blocked = nil
    XCTAssertTrue(accounts.remove(target))
    let restarted = launch()
    XCTAssertEqual(restarted.recordID, b.id)
    XCTAssertEqual(restarted.storageLocation, .userDefaults)
    let added = try login(restarted, id: 1)
    XCTAssertNotEqual(a.id, added.id)
    XCTAssertNotNil(restarted.pendingPlaintextConsent)
    XCTAssertTrue(defaults.object(forKey: SessionStore.recordKey(added.id)) == nil)
    XCTAssertEqual(restarted.store.restoreAccount(b.id)?.state.token, "token-2")
  }

  func testSignOutCanRetryWhenMarkerIndexAndKeychainDeleteAllFail() throws {
    try checkSignOutRetry(plaintext: false)
  }

  func testPlaintextSignOutCannotRelyOnDeletionOfAnEmptyKeychainSlot() throws {
    try checkSignOutRetry(plaintext: true)
  }

  private func checkSignOutRetry(plaintext: Bool) throws {
    let manager = launch()
    let accounts = book(manager)
    let notifications = NotificationManager(manager: manager)
    keychain.canWrite = !plaintext
    let row = try login(manager, id: 1)
    if plaintext {
      manager.respondToPlaintextConsent(try XCTUnwrap(manager.pendingPlaintextConsent), allow: true)
    }
    let client = manager.current
    client.accountData.recordSearch("保留到退出成功")
    let target = try XCTUnwrap(accounts.currentAccount)
    XCTAssertEqual(target.credential, plaintext ? .plaintext : .keychain)
    defaults.blockedWrite = SessionStore.markerKey(row.id)
    defaults.blockIndexWrite = true
    defaults.blocked = plaintext ? SessionStore.recordKey(row.id) : nil
    keychain.canDelete = plaintext
    accounts.logout(target)
    XCTAssertTrue(notifications.isShowing)
    XCTAssertEqual(notifications.message, "退出登录未完成，请重试。")
    XCTAssertTrue(client.isValid && manager.current === client)
    XCTAssertEqual(accounts.currentAccount?.credential, target.credential)
    XCTAssertEqual(client.accountData.recentSearches, ["保留到退出成功"])
    XCTAssertEqual(manager.store.restoreAccount(row.id)?.state.token, "token-1")

    // 只有原存储的删除恢复，标记和索引仍不可写。
    defaults.blocked = nil
    keychain.canDelete = true
    accounts.logout(target)
    XCTAssertNil(manager.session.token)
    XCTAssertFalse(client.isValid)
    XCTAssertFalse(notifications.isShowing)
    XCTAssertTrue(try XCTUnwrap(accounts.account(row.id)).needsSignIn)
    let restarted = launch()
    XCTAssertNil(restarted.session.token)
    XCTAssertNil(restarted.store.restoreAccount(row.id))
  }

  func testRejectedSessionCannotStayActiveOrBeReselectedAfterFailedInvalidation() throws {
    let manager = launch()
    let accounts = book(manager)
    let notifications = NotificationManager(manager: manager)
    let row = try login(manager, id: 1)
    let client = manager.current
    defaults.blockedWrite = SessionStore.markerKey(row.id)
    defaults.blockIndexWrite = true
    keychain.canDelete = false
    manager.requireReauthentication(reason: .credentialsRejected)
    XCTAssertNil(manager.session.token)
    XCTAssertFalse(client.isValid)
    XCTAssertTrue(notifications.isShowing)
    XCTAssertTrue(notifications.message.contains("未能清除"))
    XCTAssertEqual(accounts.switchAccount(to: row.id)?.credential, .needsSignIn(.expired))
    XCTAssertFalse(manager.activateAccount(row.id))

    XCTAssertFalse(accounts.remove(try XCTUnwrap(accounts.account(row.id))))
    XCTAssertEqual(accounts.switchAccount(to: row.id)?.credential, .needsSignIn(.expired))
    XCTAssertFalse(manager.activateAccount(row.id))
    XCTAssertNil(manager.session.token)

    defaults.blockIndexWrite = false
    defaults.blockedWrite = nil
    keychain.canDelete = true
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(row.id))))
    XCTAssertNil(accounts.account(row.id))
    XCTAssertNil(launch().session.token)
  }

  func testSignOutRejectsOldKeychainRecordEvenWhenBothInvalidationWritesFail() throws {
    let manager = launch()
    let other = try login(manager, id: 2)
    let row = try login(manager, id: 1)
    defaults.blockedWrite = SessionStore.markerKey(row.id)
    keychain.canDelete = false
    manager.logout()
    let restarted = launch()
    let accounts = book(restarted)
    XCTAssertEqual(restarted.store.index.account(row.id)?.reason, .signedOut)
    XCTAssertEqual(restarted.store.marker(for: row.id)?.storage, .keychain)
    XCTAssertNotNil(keychain.items[SessionStore.recordKey(row.id)])
    XCTAssertNil(restarted.store.savedStorage(for: row.id))
    XCTAssertNil(restarted.store.restoreAccount(row.id))
    XCTAssertEqual(accounts.switchAccount(to: row.id)?.credential, .needsSignIn(.signedOut))
    XCTAssertNil(restarted.current.token)
    XCTAssertNil(accounts.switchAccount(to: other.id))
    XCTAssertEqual(restarted.current.token, "token-2")
  }

  func testPreferenceDeleteFailureKeepsRowForRetryBeforeReadding() throws {
    let manager = launch()
    let accounts = book(manager)
    let notifications = NotificationManager(manager: manager)
    let row = try login(manager, id: 1)
    let key = AccountPreferenceID.focusEmphasis.storageKey(profileKey: row.profileKey)
    manager.current.accountData.setBool(false, for: .focusEmphasis)
    defaults.blocked = key
    XCTAssertFalse(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertTrue(notifications.isShowing)
    XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
    XCTAssertNil(manager.session.token)
    let restarted = launch()
    let rows = book(restarted)
    let target = try XCTUnwrap(rows.account(row.id))
    XCTAssertEqual(target.credential, .needsSignIn(.signedOut))
    defaults.blocked = nil
    XCTAssertTrue(rows.remove(target))
    XCTAssertNil(defaults.object(forKey: key))
    let replacement = try login(restarted, id: 1)
    XCTAssertNotEqual(row.id, replacement.id)
    XCTAssertTrue(restarted.focusEmphasisEnabled)
  }

  func testLegacyMemoryDeleteFailureCannotFinishAccountRemovalOrResurrectChoices() throws {
    let initial = launch()
    let row = try login(initial, id: 1)
    let key = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: row.profileKey)
    let old = Data(#"[{"file":{"server":"Emby","itemID":"1"},"sourceID":"old"}]"#.utf8)
    defaults.set(old, forKey: key)
    defaults.blocked = key
    let manager = launch()
    let accounts = book(manager)
    let file = ServerFileRef(server: "Emby", itemID: "1")
    XCTAssertEqual(PlaybackVersionStore(accountData: manager.current.accountData).preference(for: file), .remembered("old"))
    XCTAssertFalse(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertEqual(defaults.data(forKey: key), old)
    defaults.blocked = nil
    let retry = launch()
    let rows = book(retry)
    XCTAssertNil(defaults.data(forKey: key))
    XCTAssertTrue(rows.remove(try XCTUnwrap(rows.account(row.id))))
    try login(retry, id: 1)
    XCTAssertEqual(PlaybackVersionStore(accountData: retry.current.accountData).preference(for: file), .automatic)
  }

  func testLossDateWriteFailureLeavesEvidenceForNextLaunch() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let tracks = TrackMemoryStore(accountData: manager.current.accountData)
    tracks.remember(.subtitle(nil), for: .server(name: "Emby", type: "movie", id: "1"))
    try FileManager.default.removeItem(at: manager.accountData.playbackMemory.directory)
    let key = AccountPreferenceID.trackMemory.storageKey(profileKey: row.profileKey)
    defaults.blockedWrite = "missing." + key
    let settings = SystemViewModel(apiService: manager.current)
    settings.reloadPlaybackSettings()
    XCTAssertNil(defaults.object(forKey: "missing." + key))
    XCTAssertTrue(defaults.bool(forKey: "saved." + key))
    defaults.blockedWrite = nil
    let restarted = launch()
    let next = SystemViewModel(apiService: restarted.current)
    next.reloadPlaybackSettings()
    XCTAssertTrue(try XCTUnwrap(next.playbackMemoryStatusLine).contains("部分影片的音轨字幕选择已丢失"))
    XCTAssertFalse(defaults.bool(forKey: "saved." + key))
  }

  func testBlockedMemoryMarkerDeleteReportsFailureAndRetriesFromPlaybackSettings() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let settings = SystemViewModel(apiService: manager.current)
    let tracks = TrackMemoryStore(accountData: manager.current.accountData)
    let key = TrackMemoryStore.Key.server(name: "Emby", type: "movie", id: "1")
    tracks.remember(.subtitle(nil), for: key)
    let versions = PlaybackVersionStore(accountData: manager.current.accountData)
    let file = ServerFileRef(server: "Emby", itemID: "1")
    versions.remember("original", for: file)
    defaults.blocked = "saved." + AccountPreferenceID.trackMemory.storageKey(profileKey: row.profileKey)
    let snapshot = manager.current.sessionSnapshot()
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertEqual(settings.playbackMemoryStatusLine, "清除选轨记忆未完成，请重试")
    XCTAssertEqual(tracks.memory(for: key).subtitle, .off)
    XCTAssertEqual(versions.preference(for: file), .automatic, "选轨记忆清除失败时仍应清除其他记忆")
    defaults.blocked = nil
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertEqual(tracks.memory(for: key), TrackMemory())
  }

  func testFailedMemoryFileDeletionPreservesLossHistoryAndReportsFailure() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let settings = SystemViewModel(apiService: manager.current)
    let versions = PlaybackVersionStore(accountData: manager.current.accountData)
    let file = ServerFileRef(server: "Emby", itemID: "1")
    let url = manager.accountData.playbackMemory.file(.playbackVersionMemory, profile: row.profileKey)
    versions.remember("old", for: file)
    try FileManager.default.removeItem(at: url)
    versions.remember("new", for: file)
    let date = try XCTUnwrap(manager.current.accountData.playbackMemoryLossDates()[.playbackVersionMemory])
    let folder = url.deletingLastPathComponent().path
    let snapshot = manager.current.sessionSnapshot()
    do {
      try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
      settings.clearPlaybackMemory(for: snapshot)
      XCTAssertEqual(settings.playbackMemoryStatusLine, "清除选版记忆未完成，请重试")
      XCTAssertEqual(versions.preference(for: file), .remembered("new"))
      XCTAssertEqual(manager.current.accountData.playbackMemoryLossDates()[.playbackVersionMemory], date)
    }
    settings.clearPlaybackMemory(for: snapshot)
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertEqual(versions.preference(for: file), .automatic)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
  }

  func testEvictingLastChoiceDoesNotFlagCacheLossOrEraseEarlierLossDate() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let settings = SystemViewModel(apiService: manager.current)
    let tracks = TrackMemoryStore(accountData: manager.current.accountData)
    let versions = PlaybackVersionStore(accountData: manager.current.accountData)
    let key = TrackMemoryStore.Key.server(name: "Emby", type: "movie", id: "1")
    let file = ServerFileRef(server: "Emby", itemID: "1")
    let files = manager.accountData.playbackMemory
    tracks.remember(.audio(PlayerTrack(id: 1, language: "en", codec: "aac")), for: key)
    versions.remember("gone", for: file)
    XCTAssertTrue(tracks.forgetAudio(for: key))
    XCTAssertTrue(versions.forget("gone", for: file))
    for kind in PlaybackMemoryFiles.kinds {
      XCTAssertFalse(FileManager.default.fileExists(atPath: files.file(kind, profile: row.profileKey).path))
    }
    try FileManager.default.removeItem(at: files.directory)
    settings.reloadPlaybackSettings()
    XCTAssertNil(settings.playbackMemoryStatusLine)

    versions.remember("first", for: file)
    try FileManager.default.removeItem(at: files.directory)
    settings.reloadPlaybackSettings()
    let notice = try XCTUnwrap(settings.playbackMemoryStatusLine)
    versions.remember("second", for: file)
    XCTAssertTrue(versions.forget("second", for: file))
    settings.reloadPlaybackSettings()
    XCTAssertEqual(settings.playbackMemoryStatusLine, notice)
  }

  func testPlaybackSettingsKeepLossDateThroughNewChoicesAndClearAllPlaybackHistoryNotices() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let settings = SystemViewModel(apiService: manager.current)
    settings.reloadPlaybackSettings()
    XCTAssertNil(settings.playbackMemoryStatusLine)
    let tracks = TrackMemoryStore(accountData: manager.current.accountData)
    let versions = PlaybackVersionStore(accountData: manager.current.accountData)
    let key = TrackMemoryStore.Key.server(name: "Emby", type: "movie", id: "1")
    let file = ServerFileRef(server: "Emby", itemID: "1")
    tracks.remember(.subtitle(nil), for: key)
    versions.remember("original", for: file)
    settings.reloadPlaybackSettings()
    XCTAssertNil(settings.playbackMemoryStatusLine)
    let files = manager.accountData.playbackMemory
    try FileManager.default.removeItem(at: files.file(.playbackVersionMemory, profile: row.profileKey))
    versions.remember("new", for: file)
    let date = try XCTUnwrap(manager.current.accountData.playbackMemoryLossDates()[.playbackVersionMemory])
    let restarted = launch()
    let restored = SystemViewModel(apiService: restarted.current)
    restored.reloadPlaybackSettings()
    XCTAssertTrue(try XCTUnwrap(restored.playbackMemoryStatusLine).contains("部分影片的版本选择已丢失"))
    XCTAssertEqual(restarted.current.accountData.playbackMemoryLossDates()[.playbackVersionMemory], date)
    try FileManager.default.removeItem(at: files.directory)
    restored.reloadPlaybackSettings()
    XCTAssertTrue(try XCTUnwrap(restored.playbackMemoryStatusLine).contains("部分影片的音轨字幕和版本选择已丢失"))
    let snapshot = restarted.current.sessionSnapshot()
    restored.clearPlaybackMemory(for: snapshot)
    XCTAssertNil(restored.playbackMemoryStatusLine)
    XCTAssertTrue(restarted.current.accountData.playbackMemoryLossDates().isEmpty)
    PlaybackVersionStore(accountData: restarted.current.accountData).remember("ok", for: file)
    restored.clearPlaybackMemory(for: snapshot)
    restored.reloadPlaybackSettings()
    XCTAssertNil(restored.playbackMemoryStatusLine)
  }

  func testMissingMemoryNoticeIsScopedToTheAccountAndClearedOnRemoval() throws {
    let manager = launch()
    let accounts = book(manager)
    let first = try login(manager, id: 1)
    let file = ServerFileRef(server: "Emby", itemID: "1")
    PlaybackVersionStore(accountData: manager.current.accountData).remember("a", for: file)
    try FileManager.default.removeItem(at: manager.accountData.playbackMemory.directory)
    let firstSettings = SystemViewModel(apiService: manager.current)
    firstSettings.reloadPlaybackSettings()
    XCTAssertNotNil(firstSettings.playbackMemoryStatusLine)
    try login(manager, id: 2)
    XCTAssertNil(firstSettings.playbackMemoryStatusLine)
    let secondSettings = SystemViewModel(apiService: manager.current)
    secondSettings.reloadPlaybackSettings()
    XCTAssertNil(secondSettings.playbackMemoryStatusLine)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(first.id))))
    try login(manager, id: 1)
    let newSettings = SystemViewModel(apiService: manager.current)
    newSettings.reloadPlaybackSettings()
    XCTAssertNil(newSettings.playbackMemoryStatusLine)
  }

  func testSeriesSkipMemorySharesSeasonsButKeepsSeriesAndAccountsSeparate() throws {
    let manager = launch()
    let first = try login(manager, id: 1)
    let store = SeriesSkipStore(accountData: manager.current.accountData)
    func series(_ number: Int = 1, server: String = "Emby", tmdb: Int? = 10) throws -> TrackMemoryStore.Identity {
      let item = ServerMediaItem(id: "e", kind: .episode, seasonNumber: number, externalIDs: ["tmdb": "999"], seriesID: "s")
      return try XCTUnwrap(TrackMemoryStore.Identity(item: item, server: server, workTMDBID: tmdb))
    }
    let local = try series(tmdb: nil)
    let main = try series()
    XCTAssertTrue(store.setMode(.off, for: local))
    XCTAssertNil(try store.selection(for: series(server: "Other", tmdb: nil)).mode)
    XCTAssertEqual(try store.selection(for: main).mode, .off)
    XCTAssertEqual(try store.selection(for: series(2, server: "Other")).mode, .off)
    XCTAssertTrue(store.setMode(.manual, for: try series(2)))
    XCTAssertEqual(try store.selection(for: local).mode, .manual)
    XCTAssertTrue(store.setMode(.afterFirst, for: local))
    XCTAssertEqual(try store.selection(for: main).mode, .afterFirst)
    XCTAssertNil(try store.selection(for: series(tmdb: 11)).mode)
    XCTAssertNil(try store.selection(for: local).mode, "服务器编号改绑后不能沿用上一部剧的设置")
    XCTAssertEqual(try store.selection(for: main).mode, .afterFirst)

    try login(manager, id: 2)
    XCTAssertFalse(store.setMode(.manual, for: main))
    XCTAssertNil(try SeriesSkipStore(accountData: manager.current.accountData).selection(for: main).mode)
    let restarted = launch()
    XCTAssertNil(book(restarted).switchAccount(to: first.id))
    restarted.finishAccountRestoration()
    let restored = SeriesSkipStore(accountData: restarted.current.accountData)
    XCTAssertEqual(try restored.selection(for: local).mode, .afterFirst)
    XCTAssertTrue(restored.setMode(nil, for: main))
    XCTAssertNil(try restored.selection(for: local).mode)
    XCTAssertNil(try restored.selection(for: series(server: "Other", tmdb: nil)).mode)
  }

  func testSeriesSkipFollowingPresetsRetainsLossHistoryUntilExplicitClear() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let account = manager.current.accountData
    let settings = SystemViewModel(apiService: manager.current)
    let store = SeriesSkipStore(accountData: account)
    let series = try XCTUnwrap(TrackMemoryStore.Identity(
      item: ServerMediaItem(id: "e", kind: .episode, seriesID: "s"), server: "Emby", workTMDBID: nil))
    let url = manager.accountData.playbackMemory.file(.seriesSkipMemory, profile: row.profileKey)
    XCTAssertTrue(store.setMode(.manual, for: series))
    try FileManager.default.removeItem(at: url)
    XCTAssertTrue(store.setMode(nil, for: series))
    let date = try XCTUnwrap(account.playbackMemoryLossDates()[.seriesSkipMemory], "空操作不能掩盖尚未发现的丢失")
    XCTAssertTrue(store.setMode(.off, for: series))
    XCTAssertTrue(store.setMode(nil, for: series))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertEqual(account.playbackMemoryLossDates()[.seriesSkipMemory], date)
    settings.reloadPlaybackSettings()
    XCTAssertTrue(try XCTUnwrap(settings.playbackMemoryStatusLine).contains("片头片尾选择已丢失"))
    settings.clearPlaybackMemory(for: manager.current.sessionSnapshot())
    XCTAssertNil(account.playbackMemoryLossDates()[.seriesSkipMemory])
    XCTAssertNil(settings.playbackMemoryStatusLine)
  }

  func testSeriesSkipMemoryLossAndClearPreservePresets() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let service = manager.current
    let account = service.accountData
    let settings = SystemViewModel(apiService: service)
    XCTAssertTrue(settings.setSkipMode(.off, for: .intro))
    let series = try XCTUnwrap(TrackMemoryStore.Identity(
      item: ServerMediaItem(id: "e", kind: .episode, seriesID: "s"), server: "Emby", workTMDBID: nil))
    let store = SeriesSkipStore(accountData: account)
    XCTAssertTrue(store.setMode(.manual, for: series))
    try FileManager.default.removeItem(at: manager.accountData.playbackMemory.file(.seriesSkipMemory, profile: row.profileKey))
    settings.reloadPlaybackSettings()
    XCTAssertTrue(try XCTUnwrap(settings.playbackMemoryStatusLine).contains("部分影片的片头片尾选择已丢失"))
    for corrupt in [PlaybackMemoryCodec.header, Data("invalid".utf8), try PlaybackMemoryCodec.packed(Data("{}".utf8))] {
      XCTAssertTrue(account.setData(corrupt, for: .seriesSkipMemory))
      XCTAssertNil(try store.selection(for: series).mode)
      XCTAssertTrue(store.setMode(nil, for: series))
      XCTAssertEqual(try account.readData(for: .seriesSkipMemory), corrupt, "读取和跟随预设都不改写损坏的文件")
      XCTAssertTrue(store.setMode(.manual, for: series))
      XCTAssertEqual(try store.selection(for: series).mode, .manual)
      XCTAssertNotNil(account.playbackMemoryLossDates()[.seriesSkipMemory])
    }
    settings.clearPlaybackMemory(for: service.sessionSnapshot())
    XCTAssertNil(settings.playbackMemoryStatusLine)
    XCTAssertNil(try account.readData(for: .seriesSkipMemory))
    XCTAssertEqual(settings.skipMode(.intro), .off)
    XCTAssertTrue(store.setMode(.afterFirst, for: series))
  }

  func testClearEpisodeFilePreferencesIsBoundToTheConfirmedAccount() throws {
    let manager = launch()
    let first = try login(manager, id: 1)
    let previous = SystemViewModel(apiService: manager.current)
    previous.reloadPlaybackSettings()
    let snapshot = manager.current.sessionSnapshot()
    let firstFile = manager.accountData.playbackMemory.file(.episodeFileMemory, profile: first.profileKey)
    let firstData = Data("unreadable first account".utf8)
    XCTAssertTrue(manager.current.accountData.setData(firstData, for: .episodeFileMemory))
    try login(manager, id: 2)
    let secondData = Data("unreadable second account".utf8)
    XCTAssertTrue(manager.current.accountData.setData(secondData, for: .episodeFileMemory))

    previous.clearPlaybackMemory(for: snapshot)
    XCTAssertEqual(try Data(contentsOf: firstFile), firstData)
    XCTAssertEqual(manager.current.accountData.data(for: .episodeFileMemory), secondData)
    let current = SystemViewModel(apiService: manager.current)
    current.reloadPlaybackSettings()
    current.clearPlaybackMemory(for: manager.current.sessionSnapshot())
    XCTAssertNil(manager.current.accountData.data(for: .episodeFileMemory))
    XCTAssertEqual(try Data(contentsOf: firstFile), firstData)
  }

  func testClearPlaybackMemoryForgetsDiscChoicesButKeepsSearchesMappingsAndResume() throws {
    let manager = launch()
    try login(manager, id: 1)
    let api = manager.current
    let account = api.accountData
    let search = api.sessionScope.playbackCoordinator.discSearch
    let work = try XCTUnwrap(DiscWork(MediaInfo(tmdb_id: 42, title: "剧", type: "电视剧"), season: 4))
    let episode = try XCTUnwrap(MoviePilotEpisode.list([TmdbEpisode(id: 516, episodeNumber: 16)], season: 4).first)
    let root = try XCTUnwrap(DiscPath("/library/Show/S04E16-E19"))
    let range = try XCTUnwrap(DiscEpisodeRange.parse(root.name, season: 4))
    let entry = DiscInventory.Entry(root: root, range: range, verified: false)
    let inventory = DiscInventory(work: work, entries: [entry], partial: false)
    search.remember(inventory, api: api)
    search.confirm(work: work, entry: entry, discID: "disc")
    XCTAssertTrue(search.saveChoice(in: inventory, episode: episode, entry: entry, discID: "disc", api: api))
    XCTAssertEqual(search.candidates(work, api: api, hints: [])?.confirmedDiscs[root], "disc")
    XCTAssertEqual(DiscSearchStore().preferred(in: inventory, episode: episode, api: api)?.entry, entry)
    let key = DiscMemory.Key(server: "mp", type: "plex", item: "42", source: "disc", instance: nil, owner: nil)
    let memory = DiscMemory(key: key, ids: ["tmdb": "42"], location: DiscMemory.digest([root.value]), fingerprint: Data())
    XCTAssertTrue(account.save([memory], for: .bluRayMemory))
    XCTAssertTrue(account.save(["disc": "00001.mpls"], for: .bluRayPlaylists))
    let mapping = DiscMapping(server: "mp", source: "/media", destination: "/library")
    let settings = DiscSettings(account: api.discAccount, mappings: [mapping])
    XCTAssertTrue(account.save(settings, for: .bluRaySettings))
    let positions = LocalWatchPositions(account: account, server: "local")
    XCTAssertTrue(positions.record(.init(itemID: "disc", completed: false, positionSeconds: 420,
      durationSeconds: 1440, playedAt: Date())))
    let bookmarkKey = Data(repeating: 7, count: 32)
    XCTAssertTrue(account.save(bookmarkKey, for: .bluRayBookmarkKey))

    let model = SystemViewModel(apiService: api)
    model.clearPlaybackMemory(for: api.sessionSnapshot())
    XCTAssertNil(model.playbackMemoryStatusLine)
    XCTAssertNil(account.data(for: .bluRayMemory))
    XCTAssertNil(account.data(for: .bluRayPlaylists))
    for store in [search, DiscSearchStore()] {
      XCTAssertNil(store.preferred(in: inventory, episode: episode, api: api))
      let found = try XCTUnwrap(store.candidates(work, api: api, hints: []))
      XCTAssertEqual(found.entries, [entry])
      XCTAssertTrue(found.confirmedDiscs.isEmpty)
    }
    XCTAssertEqual(api.verifiedDiscSettings, settings)
    XCTAssertEqual(positions.all["disc"]?.seconds, 420)
    XCTAssertEqual(account.decoded(Data.self, for: .bluRayBookmarkKey), bookmarkKey)
  }

  func testClearPlaybackMemoryRemovesDamagedDiscChoicesWithoutDecodingThem() throws {
    let manager = launch()
    try login(manager, id: 1)
    let api = manager.current
    let settings = SystemViewModel(apiService: api)
    for kind in [AccountPreferenceID.bluRayMemory, .bluRayPlaylists] {
      XCTAssertTrue(api.accountData.setData(Data("invalid".utf8), for: kind))
      settings.clearPlaybackMemory(for: api.sessionSnapshot())
      XCTAssertNil(settings.playbackMemoryStatusLine)
      XCTAssertNil(try api.accountData.readData(for: kind))
    }
  }

  func testClearDiscChoicesRespectsAccountSwitchAndReportsUnreadableSearchArchive() throws {
    let manager = launch()
    let first = try login(manager, id: 1)
    let previous = SystemViewModel(apiService: manager.current)
    let snapshot = manager.current.sessionSnapshot()
    let playlists = ["first": "00001.mpls"]
    XCTAssertTrue(manager.current.accountData.save(playlists, for: .bluRayPlaylists))
    try login(manager, id: 2)
    let api = manager.current
    XCTAssertFalse(api.canReadLocalDisc)
    let account = api.accountData
    XCTAssertTrue(account.save(["second": "00002.mpls"], for: .bluRayPlaylists))
    previous.clearPlaybackMemory(for: snapshot)
    XCTAssertNotNil(account.data(for: .bluRayPlaylists))

    let damaged = Data("unreadable archive".utf8)
    XCTAssertTrue(account.setData(damaged, for: .discSearchResults))
    let current = SystemViewModel(apiService: api)
    current.clearPlaybackMemory(for: api.sessionSnapshot())
    XCTAssertEqual(current.playbackMemoryStatusLine, "清除选盘记忆未完成，请重试")
    XCTAssertEqual(account.data(for: .discSearchResults), damaged)
    XCTAssertNil(account.data(for: .bluRayPlaylists))
    let saved = try XCTUnwrap(manager.accountData.playbackMemory.read(.bluRayPlaylists, profile: first.profileKey))
    XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: saved), playlists)
  }

  func testDiscPositionMigrationBoundsAndCorruptionPreserveAccountData() throws {
    let manager = launch()
    let admin = try login(manager, id: 1)
    let kind = AccountPreferenceID.localWatchPositions
    let key = kind.storageKey(profileKey: admin.profileKey)
    let files = manager.accountData.playbackMemory
    let store = LocalWatchPositions(account: manager.current.accountData, server: "local")
    var entries: [String: LocalWatchPositions.Position] = [:]
    for i in 0..<LocalWatchPositions.maximumPositions {
      entries[String(i)] = .init(seconds: 120, duration: 3600, updatedAt: Date(timeIntervalSince1970: Double(i)))
    }
    let data = try JSONEncoder().encode(["local": entries])
    defaults.set(data, forKey: key)
    files.migrateLegacy()
    XCTAssertNil(defaults.object(forKey: key))
    XCTAssertEqual(try files.read(kind, profile: admin.profileKey), data)
    let progress = WatchProgress(itemID: "new", completed: false, positionSeconds: 200,
      durationSeconds: 3600, playedAt: Date())
    XCTAssertTrue(store.record(progress))
    XCTAssertNil(store.all["0"])
    XCTAssertEqual(store.all["new"]?.seconds, 200)
    XCTAssertEqual(store.all.count, LocalWatchPositions.maximumPositions)
    XCTAssertNil(defaults.object(forKey: key))
    let url = files.file(kind, profile: admin.profileKey)
    let bad = Data([0, 1])
    try bad.write(to: url, options: .atomic)
    XCTAssertFalse(store.record(progress))
    XCTAssertEqual(try Data(contentsOf: url), bad)
    try login(manager, id: 2)
    XCTAssertTrue(LocalWatchPositions(account: manager.current.accountData, server: "local").all.isEmpty)
    XCTAssertTrue(manager.removeAccount(admin))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
  }

  func testPlaybackMemoryFilesStayIsolatedAcrossSwitchClearAndRemoval() throws {
    let manager = launch()
    let key = TrackMemoryStore.Key.server(name: "Emby", type: "movie", id: "1")
    let file = ServerFileRef(server: "Emby", itemID: "1")
    let audio = PlayerTrack(id: 1, language: "en", codec: "aac")
    let first = try login(manager, id: 1)
    TrackMemoryStore(accountData: manager.current.accountData).remember(.audio(audio), for: key)
    PlaybackVersionStore(accountData: manager.current.accountData).remember("a", for: file)
    let second = try login(manager, id: 2)
    XCTAssertEqual(TrackMemoryStore(accountData: manager.current.accountData).memory(for: key), TrackMemory())
    let versions = PlaybackVersionStore(accountData: manager.current.accountData)
    XCTAssertEqual(versions.preference(for: file), .automatic)
    versions.remember("b", for: file)
    let restarted = launch()
    let accounts = book(restarted)
    XCTAssertNil(accounts.switchAccount(to: first.id))
    restarted.finishAccountRestoration()
    let tracks = TrackMemoryStore(accountData: restarted.current.accountData)
    XCTAssertEqual(tracks.memory(for: key).audio, TrackFeatures(audio))
    tracks.clear()
    XCTAssertEqual(tracks.memory(for: key), TrackMemory())
    XCTAssertEqual(PlaybackVersionStore(accountData: restarted.current.accountData).preference(for: file), .remembered("a"))
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertNil(accounts.switchAccount(to: second.id))
    restarted.finishAccountRestoration()
    XCTAssertEqual(PlaybackVersionStore(accountData: restarted.current.accountData).preference(for: file), .remembered("b"))
    try login(restarted, id: 1)
    XCTAssertEqual(PlaybackVersionStore(accountData: restarted.current.accountData).preference(for: file), .automatic)
  }

  func testTrialIntentWriteFailureKeepsRemovalRetriable() throws {
    let manager = launch()
    let accounts = book(manager)
    let notifications = NotificationManager(manager: manager)
    let a = try login(manager, id: 1)
    let flag = try XCTUnwrap(a.cleanupIdentity).trialKey + ".filterGroupSeen"
    defaults.set(true, forKey: flag)
    defaults.blockedWrite = "episodeTrial.pendingDeletions.v1"
    XCTAssertFalse(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertTrue(notifications.isShowing)
    XCTAssertNil(manager.session.token)
    let restarted = launch()
    let rows = book(restarted)
    let target = try XCTUnwrap(rows.account(a.id))
    XCTAssertTrue(defaults.bool(forKey: flag))
    defaults.blockedWrite = nil
    XCTAssertTrue(rows.remove(target))
    let next = try login(restarted, id: 1)
    XCTAssertNotEqual(a.id, next.id)
    XCTAssertFalse(defaults.bool(forKey: flag))
  }

  func testStaleTrialDeletionCannotEraseNewRecordsAfterRestart() throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let identity = try XCTUnwrap(a.cleanupIdentity)
    let flag = identity.trialKey + ".filterGroupSeen"
    defaults.set(true, forKey: flag)
    defaults.blocked = "episodeTrial.pendingDeletions.v1"
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    try login(manager, id: 1)
    let scope = manager.current.accountData
    XCTAssertFalse(defaults.bool(forKey: flag))
    XCTAssertNil(scope.openTrialPartition())
    XCTAssertFalse(scope.setTrialFlag(true, for: .filterGroupSeen, account: identity))
    defaults.blocked = nil
    try login(manager, id: 1, source: .probe)
    XCTAssertNotNil(scope.openTrialPartition())
    XCTAssertTrue(scope.setTrialFlag(true, for: .filterGroupSeen, account: identity))
    let restarted = launch()
    XCTAssertTrue(restarted.current.accountData.readTrialFlag(.filterGroupSeen, for: identity))
  }

  func testUnavailableShelfCanBeReopenedToRetryRemovalWithoutRestart() throws {
    let (_, row) = try seedPicker()
    let namespace = row.imageNamespace
    defer { TopShelfCredentials.delete(namespace) }
    XCTAssertTrue(TopShelfCredentials.save("temporary", sessionID: namespace))
    var accessible = false
    let manager = launch(shelfStore: { [shelf] in
      guard accessible else { throw CocoaError(.fileReadUnknown) }
      return shelf
    })
    let accounts = book(manager)
    let target = try XCTUnwrap(accounts.account(row.id))
    XCTAssertTrue(accounts.awaitsLaunchSelection)
    XCTAssertFalse(accounts.remove(target))
    XCTAssertNotNil(manager.store.restoreAccount(row.id))
    XCTAssertNotNil(accounts.account(row.id))
    XCTAssertEqual(try shelf.loadState()?.activeSessionID, namespace)
    XCTAssertNotNil(TopShelfCredentials.read(namespace))
    accessible = true
    XCTAssertTrue(accounts.remove(target))
    XCTAssertNil(accounts.account(row.id))
    XCTAssertNil(TopShelfCredentials.read(namespace))
    XCTAssertEqual(try shelf.loadState(), .disabled(selection: nil))
  }

  func testRemovalNotifiesWhenOldShelfWasMovedButWritingDisabledStateFailed() throws {
    let (_, row) = try seedPicker()
    let broken = TopShelfSharedStore(containerURL: root, writeData: { _, _ in throw CocoaError(.fileWriteUnknown) })
    var refreshes = 0
    let manager = launch(shelfStore: { broken }, notifyShelfChange: { refreshes += 1 })
    let accounts = book(manager)
    let target = try XCTUnwrap(accounts.account(row.id))
    XCTAssertFalse(accounts.remove(target))
    XCTAssertNil(try shelf.loadState())
    XCTAssertEqual(refreshes, 1)
    XCTAssertNotNil(accounts.account(row.id))
    XCTAssertTrue(accounts.remove(target))
    XCTAssertNil(accounts.account(row.id))
    XCTAssertEqual(refreshes, 1)
  }

  func testUnavailablePublicationLockKeepsAccountRemovableAfterRestart() throws {
    let (_, removed) = try seedPicker()
    let namespace = removed.imageNamespace
    defer { TopShelfCredentials.delete(namespace) }
    let configuration = TopShelfRefreshConfiguration(
      sessionID: namespace, accountKey: removed.cleanupIdentity?.shelfKey, baseURL: server,
      useImageCache: false, bangumiProxyEnabled: false, bangumiImageDomain: nil)
    try shelf.saveState(TopShelfSharedState(schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: namespace, selection: TopShelfSelection(shelfID: "plugin/test", title: "榜单"),
      snapshot: nil, refreshConfiguration: configuration))
    XCTAssertTrue(TopShelfCredentials.save("temporary", sessionID: namespace))
    let lock = shelf.stateFileURL.deletingLastPathComponent().appendingPathComponent("publication.lock")
    try FileManager.default.removeItem(at: lock)
    try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
    let manager = launch()
    let accounts = book(manager)
    let notifications = NotificationManager(manager: manager)
    XCTAssertTrue(accounts.awaitsLaunchSelection)
    XCTAssertFalse(accounts.remove(try XCTUnwrap(accounts.account(removed.id))))
    XCTAssertTrue(notifications.isShowing)
    XCTAssertNotNil(accounts.account(removed.id))
    XCTAssertNotNil(manager.store.restoreAccount(removed.id))
    try FileManager.default.removeItem(at: lock)
    let restarted = launch()
    let rows = book(restarted)
    XCTAssertTrue(rows.remove(try XCTUnwrap(rows.account(removed.id))))
    XCTAssertNil(rows.account(removed.id))
    XCTAssertNil(TopShelfCredentials.read(namespace))
    XCTAssertNil(try shelf.loadState()?.refreshConfiguration)
    XCTAssertNil(try shelf.loadState()?.activeSessionID)
  }

  func testShelfDoesNotShareTokenUntilCleanupNamespaceIsPersisted() async throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    try login(manager, id: 1)
    let next = manager.session.imageNamespace
    XCTAssertNotEqual(next, row.imageNamespace)
    var shared: [String] = []
    let publisher = TopShelfManager(manager: manager, store: shelf,
      fetchSources: { [] }, fetchRecommendations: { _ in [] },
      storeToken: { _, id in shared.append(id); return true }, notifyChange: {})
    defaults.blockedWrite = SessionStore.indexKey
    await publisher.refreshNow()
    XCTAssertTrue(shared.isEmpty)
    XCTAssertNil(try shelf.loadState()?.refreshConfiguration)
    XCTAssertEqual(manager.store.index.account(row.id)?.imageNamespace, row.imageNamespace)
    defaults.blockedWrite = nil
    await publisher.refreshNow()
    XCTAssertEqual(shared.last, next)
    XCTAssertEqual(manager.store.index.account(row.id)?.imageNamespace, next)
  }

  func testCorruptShelfFileDoesNotLeaveRemovedAccountRefreshable() throws {
    shelf = TopShelfSharedStore(containerURL: root, persistentDefaults: defaults)
    let (other, removed) = try seedPicker()
    let namespace = removed.imageNamespace
    defer { TopShelfCredentials.delete(namespace) }
    let configuration = TopShelfRefreshConfiguration(
      sessionID: namespace, accountKey: removed.cleanupIdentity?.shelfKey, baseURL: server,
      useImageCache: false, bangumiProxyEnabled: false, bangumiImageDomain: nil)
    let selection = TopShelfSelection(shelfID: "plugin/test", title: "榜单")
    try shelf.saveState(TopShelfSharedState(schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: namespace, selection: selection, snapshot: nil, refreshConfiguration: configuration))
    XCTAssertTrue(TopShelfCredentials.save("temporary", sessionID: namespace))
    try Data("invalid".utf8).write(to: shelf.stateFileURL)
    let manager = launch()
    let accounts = book(manager)
    XCTAssertTrue(accounts.awaitsLaunchSelection)
    XCTAssertFalse(try manager.accountData.withdrawShelf(for: other))
    XCTAssertNotNil(TopShelfCredentials.read(namespace))
    try FileManager.default.removeItem(at: shelf.stateFileURL)
    XCTAssertEqual(try shelf.loadState()?.refreshConfiguration, configuration)
    try Data("invalid".utf8).write(to: shelf.stateFileURL)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(removed.id))))
    XCTAssertNil(TopShelfCredentials.read(namespace))
    XCTAssertEqual(try shelf.loadState(), .disabled(selection: nil))
    if FileManager.default.fileExists(atPath: shelf.stateFileURL.path) {
      try FileManager.default.removeItem(at: shelf.stateFileURL)
    }
    XCTAssertNil(try shelf.loadState()?.refreshConfiguration)
    XCTAssertNil(try shelf.loadState()?.selection)
  }

  func testManualRestoreChecksSavedUserAndReturnsToLibraryAfterOfflineCheck() async throws {
    await stub.reset()
    await stub.respond("/user/current", status: -1)
    await stub.respond("/system/global", status: -1)
    await stub.respond("/widget/context", status: -1)
    let (a, _) = try seedPicker()
    let manager = launch()
    let accounts = book(manager)
    let content = ContentViewModel(manager: manager)
    await content.prepareStartupIfNeeded()
    XCTAssertNil(accounts.switchAccount(to: a.id))
    XCTAssertFalse(content.canPresentContent)
    await content.prepareStartupIfNeeded()
    XCTAssertTrue(content.canPresentContent)
    XCTAssertEqual(manager.recordID, a.id)
    XCTAssertTrue(manager.session.ownership.pending)
    XCTAssertNil(accounts.signInTarget)
    let bearer = await stub.header(named: "Authorization", forPath: "/api/v1/user/current")
    XCTAssertEqual(bearer, "Bearer token-1")
  }

  func testRemovedReloginTargetReportsSameErrorBeforeAndAfterRequest() async throws {
    await stub.reset()
    await stub.respond("/login/access-token", json: #"{"access_token":"new","token_type":"bearer","user_id":1,"user_name":"same","super_user":true}"#)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    manager.logout()
    let b = try login(manager, id: 2)
    let target = try XCTUnwrap(accounts.account(a.id))
    let original = manager.current
    await stub.setHoldLoginResponses(true)
    let request = Task { try await accounts.relogin(target, username: target.loginName, password: "pw") }
    await stub.waitForRequest(path: "/api/v1/login/access-token")
    XCTAssertTrue(accounts.remove(target))
    await stub.releaseLoginResponses()
    for attempt in [request, Task { try await accounts.relogin(target, username: target.loginName, password: "pw") }] {
      do {
        try await attempt.value
        XCTFail("不能重新添加已移除的账号")
      } catch APIError.serverMessage(let message) {
        XCTAssertEqual(message, "账号已更改，请返回重新选择。")
      }
    }
    XCTAssertTrue(manager.current === original && original.isValid)
    XCTAssertEqual(accounts.accounts.map(\.id), [b.id])
  }

  func testReloginCannotCommitAnotherUserAndAddCancellationKeepsCurrent() async throws {
    await stub.reset()
    await stub.respond("/login/access-token", json: #"{"access_token":"third","token_type":"bearer","user_id":3,"user_name":"same","super_user":false,"permissions":{"discovery":true}}"#)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    manager.logout()
    let b = try login(manager, id: 2)
    let original = manager.current
    do {
      try await accounts.relogin(XCTUnwrap(accounts.account(a.id)), username: "third", password: "bad")
      XCTFail("指定重登不能把新编号写入原行")
    } catch APIError.serverMessage(let message) {
      XCTAssertTrue(message.contains("添加账号"))
    }
    XCTAssertTrue(manager.current === original)
    XCTAssertEqual(manager.recordID, b.id)
    await stub.setHoldLoginResponses(true)
    let task = Task { try await accounts.addAccount(serverURL: server, username: "same", password: "pw") }
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    task.cancel()
    await stub.releaseLoginResponses()
    do {
      try await task.value
      XCTFail("已放弃的候选不能提交")
    } catch is CancellationError {}
    XCTAssertTrue(manager.current === original)
    XCTAssertEqual(accounts.accounts.map(\.id), [a.id, b.id])
    try await accounts.addAccount(serverURL: server, username: "same", password: "pw")
    XCTAssertFalse(original.isValid)
    XCTAssertEqual(accounts.accounts.count, 3)
    XCTAssertEqual(manager.session.token, "third")
  }

  func testLoginTrimsUsernameSoServerCannotCreateAnotherUser() async throws {
    await configureLogin(id: 1, name: "home")
    let manager = launch()
    let accounts = book(manager)
    try await accounts.addAccount(serverURL: server, username: " home ", password: " pw ")
    let added = try XCTUnwrap(accounts.accounts.first)
    XCTAssertEqual(added.loginName, "home")
    var sentName = await stub.lastLoginName
    var sentPassword = await stub.lastLoginPassword
    XCTAssertEqual(sentName, "home")
    XCTAssertEqual(sentPassword, " pw ")

    manager.logout()
    await configureLogin(id: 1, name: "home")
    try await accounts.relogin(XCTUnwrap(accounts.account(added.id)), username: " home", password: " pw ")
    sentName = await stub.lastLoginName
    sentPassword = await stub.lastLoginPassword
    XCTAssertEqual(sentName, "home")
    XCTAssertEqual(sentPassword, " pw ")
    XCTAssertEqual(accounts.accounts.map(\.id), [added.id])
  }

  func testRemovalAfterOwnerDenialCleansBothOpenedPartitionsAcrossRestart() async throws {
    await configureLogin(id: 1, name: "same")
    let manager = launch()
    let original = try login(manager, id: 1)
    let verified = try XCTUnwrap(original.cleanupIdentity)
    let unrelated = AccountIdentity(profileKey: original.profileKey, owner: .verified(String(repeating: "b", count: 32)))
    defaults.set(true, forKey: unrelated.trialKey + ".filterGroupSeen")
    let target = EpisodeTrialTarget(identity: MediaIdentity(source: "themoviedb", mediaId: "101"),
      season: 1, episodeGroup: nil, seasonKey: "101-1", episodeKey: "101-1-2", episodeNumber: 2, title: "剧集")
    var credential = EpisodeTrialCredential(marker: "saved-trial", target: target, owner: "same")
    credential.subscriptionID = 55
    let key = verified.trialKey + ".credentials"
    defaults.set(try JSONEncoder().encode([credential]), forKey: key)
    manager.current.accountData.recordSearch("原分区")
    await stub.respond("/widget/context", status: 403)
    _ = try await manager.reloginStoredSession()
    let fallback = try XCTUnwrap(manager.session.account)
    XCTAssertEqual(fallback.owner, .unsupported)
    manager.current.accountData.recordSearch("备用分区")
    defaults.set(true, forKey: fallback.trialKey + ".filterGroupSeen")
    let restored = launch()
    let accounts = book(restored)
    defaults.blocked = key
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    let readded = try login(restored, id: 1)
    XCTAssertNotEqual(readded.id, original.id)
    let scope = restored.current.accountData
    XCTAssertTrue(scope.recentSearches.isEmpty)
    XCTAssertNil(scope.openTrialPartition())
    XCTAssertNil(defaults.object(forKey: fallback.trialKey + ".filterGroupSeen"))
    defaults.blocked = nil
    try login(restored, id: 1, source: .probe)
    XCTAssertTrue(try XCTUnwrap(scope.openTrialPartition()).credentials.isEmpty)
    XCTAssertTrue(defaults.bool(forKey: unrelated.trialKey + ".filterGroupSeen"))
    _ = try await restored.reloginStoredSession()
    XCTAssertEqual(restored.session.account, fallback)
    XCTAssertTrue(restored.current.accountData.recentSearches.isEmpty)
  }

  private func openVerifiedAndFallbackPartitions(_ manager: SessionManager) async throws -> (String, String) {
    await configureLogin(id: 1, name: "same")
    let row = try login(manager, id: 1)
    let original = try XCTUnwrap(row.cleanupIdentity)
    let fallback = AccountIdentity(profileKey: row.profileKey, owner: .unsupported)
    let originalKey = original.trialKey + ".filterGroupSeen"
    let fallbackKey = fallback.trialKey + ".filterGroupSeen"
    // 已有记录的备用分区不能自动迁给后来核实的用户。
    defaults.set(true, forKey: originalKey)
    defaults.set(true, forKey: fallbackKey)
    await stub.respond("/widget/context", status: 403)
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(manager.session.account, fallback)
    manager.current.accountData.recordSearch("备用分区")
    return (originalKey, fallbackKey)
  }

  func testLogoutFromFallbackThenVerifiedReloginClearsBothPartitionsOnRemoval() async throws {
    let manager = launch()
    let accounts = book(manager)
    let (original, fallback) = try await openVerifiedAndFallbackPartitions(manager)
    manager.logout()
    await configureLogin(id: 1, name: "same")
    let target = try XCTUnwrap(accounts.signInTarget)
    try await accounts.relogin(target, username: target.loginName, password: "pw")
    XCTAssertNotEqual(accounts.currentAccount?.loginID, target.loginID)
    XCTAssertTrue(defaults.bool(forKey: original) && defaults.bool(forKey: fallback))
    let restarted = launch()
    let restored = book(restarted)
    XCTAssertTrue(restored.remove(try XCTUnwrap(restored.currentAccount)))
    restarted.accountData.retryTrialDeletions()
    XCTAssertNil(defaults.object(forKey: original))
    XCTAssertNil(defaults.object(forKey: fallback))
  }

  func testExpiredVerifiedLoginKeepsFallbackCleanupAfterDelayedOwnerCheck() async throws {
    let manager = launch()
    let accounts = book(manager)
    let (original, fallback) = try await openVerifiedAndFallbackPartitions(manager)
    await configureLogin(id: 1, name: "same")
    _ = try await manager.reloginStoredSession()
    XCTAssertEqual(manager.session.account?.owner, .verified(String(repeating: "a", count: 32)))
    manager.requireReauthentication(reason: .credentialsRejected)
    await stub.respond("/widget/context", status: -1)
    let target = try XCTUnwrap(accounts.signInTarget)
    try await accounts.relogin(target, username: target.loginName, password: "pw")
    XCTAssertNil(manager.session.account)
    await configureLogin(id: 1, name: "same")
    await manager.current.verifyAccount(.foreground)
    XCTAssertEqual(manager.session.account?.owner, target.owner)
    XCTAssertTrue(defaults.bool(forKey: original) && defaults.bool(forKey: fallback))
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    manager.accountData.retryTrialDeletions()
    XCTAssertNil(defaults.object(forKey: original))
    XCTAssertNil(defaults.object(forKey: fallback))
    await stub.respond("/widget/context", status: 403)
    try await accounts.addAccount(serverURL: server, username: "same", password: "pw")
    XCTAssertEqual(manager.session.account?.owner, .unsupported)
    XCTAssertTrue(manager.current.accountData.recentSearches.isEmpty)
  }

  func testFallbackReloginCannotClearPreviousVerifiedOwner() async throws {
    let manager = launch()
    let accounts = book(manager)
    let (original, fallback) = try await openVerifiedAndFallbackPartitions(manager)
    manager.logout()
    let target = try XCTUnwrap(accounts.signInTarget)
    try await accounts.relogin(target, username: target.loginName, password: "pw")
    XCTAssertEqual(manager.session.account?.owner, .unsupported)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    manager.accountData.retryTrialDeletions()
    XCTAssertTrue(defaults.bool(forKey: original))
    XCTAssertNil(defaults.object(forKey: fallback))
  }

  func testRemovalAfterVerifiedOwnerReplacementDoesNotClearOriginalPartition() throws {
    let manager = launch()
    let accounts = book(manager)
    let original = try login(manager, id: 1, owner: "a")
    let identity = try XCTUnwrap(original.cleanupIdentity)
    let key = identity.trialKey + ".filterGroupSeen"
    defaults.set(true, forKey: key)
    manager.current.accountData.recordSearch("原用户")
    let replacement = try login(manager, id: 1, owner: "b", source: .probe)
    XCTAssertEqual(replacement.id, original.id)
    XCTAssertNotEqual(replacement.loginID, original.loginID)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    manager.accountData.retryTrialDeletions()
    try login(manager, id: 1, owner: "a")
    XCTAssertEqual(manager.current.accountData.recentSearches, ["原用户"])
    XCTAssertTrue(defaults.bool(forKey: key))
  }

  func testRemovalBeforeLazyMigrationDoesNotResurrectOrStealLegacyPreferences() throws {
    let home = "home.latestMedia.selectedServer.v1"
    let prefixes = ["defaultSearchSites", "defaultSubtitleSearchSites", "defaultMediaSearchSource",
      "selectedCustomFilterRuleId", "selectedSoftFilterRuleId"]
    defaults.set("old", forKey: home)
    for name in ["first", "other"] {
      for prefix in prefixes { defaults.set([7], forKey: "\(prefix)_\(server)_\(name)") }
    }
    let manager = launch()
    let accounts = book(manager)
    let first = try login(manager, id: 1, owner: nil, name: "first")
    try login(manager, id: 2, name: "other")
    XCTAssertNil(manager.current.accountData.string(for: .homeLatestMediaServer))
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertEqual(defaults.string(forKey: home), "old")
    XCTAssertNotNil(defaults.object(forKey: "defaultSearchSites_\(server)_first"))
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(first.id))))
    for prefix in prefixes {
      XCTAssertNil(defaults.object(forKey: "\(prefix)_\(server)_first"))
    }
    try login(manager, id: 1, name: "first")
    XCTAssertTrue(manager.current.accountData.intSet(for: .defaultSearchSites).isEmpty)
    XCTAssertNil(manager.current.accountData.string(for: .homeLatestMediaServer))
  }

  func testInterruptedTrialRemovalBlocksOnlyOldPartitionUntilRecheck() async throws {
    let manager = launch()
    let accounts = book(manager)
    let row = try login(manager, id: 1)
    let identity = try XCTUnwrap(row.cleanupIdentity)
    let flag = identity.trialKey + ".filterGroupSeen"
    defaults.set(true, forKey: flag)
    defaults.blocked = flag
    manager.current.accountData.recordSearch("旧")
    manager.current.accountData.setBool(false, for: .focusEmphasis)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertNil(manager.session.token)
    XCTAssertNil(manager.store.restoreAccount(row.id))
    let replacement = try login(manager, id: 1)
    XCTAssertNotEqual(row.id, replacement.id)
    let scope = manager.current.accountData
    XCTAssertTrue(scope.focusEmphasisEnabled)
    XCTAssertTrue(scope.recentSearches.isEmpty)
    scope.recordSearch("新")
    scope.setBool(false, for: .focusEmphasis)
    XCTAssertNil(scope.openTrialPartition())
    XCTAssertFalse(scope.canMaintainTrial(for: identity))
    XCTAssertFalse(scope.readTrialFlag(.filterGroupSeen, for: identity))
    await Task.yield()
    XCTAssertNil(scope.openTrialPartition())
    defaults.blocked = nil
    try login(manager, id: 1, source: .probe)
    XCTAssertNotNil(scope.openTrialPartition())
    XCTAssertNil(defaults.object(forKey: flag))
    XCTAssertEqual(scope.recentSearches, ["新"])
    XCTAssertFalse(scope.focusEmphasisEnabled)
    XCTAssertTrue(scope.setTrialFlag(true, for: .filterGroupSeen, account: identity))
    await Task.yield()
    XCTAssertTrue(defaults.bool(forKey: flag))
  }

  func testRestartRetriesTrialDeletionAndStaleShelfClearDoesNotRemoveReplacement() throws {
    let manager = launch()
    let accounts = book(manager)
    let row = try login(manager, id: 1)
    let identity = try XCTUnwrap(row.cleanupIdentity)
    let flag = identity.trialKey + ".filterGroupSeen"
    defaults.set(true, forKey: flag)
    defaults.blocked = flag
    keychain.canDelete = false
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertNotNil(keychain.items[SessionStore.recordKey(row.id)])
    XCTAssertEqual(manager.store.marker(for: row.id)?.storage, .tombstone)
    let pending = launch()
    XCTAssertNil(pending.session.token)
    XCTAssertTrue(pending.accountData.hasPendingTrialJournal(for: identity))
    defaults.blocked = nil
    let fresh = launch()
    XCTAssertFalse(fresh.accountData.hasPendingTrialJournal(for: identity))
    XCTAssertFalse(defaults.bool(forKey: flag))
    let replacement = try login(fresh, id: 1)
    try shelf.saveState(TopShelfSharedState(schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: replacement.imageNamespace, selection: nil, snapshot: nil))
    XCTAssertFalse(try fresh.accountData.withdrawShelf(for: row))
    XCTAssertEqual(try shelf.loadState()?.activeSessionID, replacement.imageNamespace)
    XCTAssertTrue(try fresh.accountData.withdrawShelf(for: replacement))
    XCTAssertNil(try shelf.loadState()?.activeSessionID)
  }

  private func waitFor(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
    XCTAssertTrue(predicate())
  }

  func testMissingAvatarDoesNotRepeatedlyNotifyTheBook() throws {
    let manager = launch()
    let row = try login(manager, id: 1)
    let cache = AccountAvatarCache(root: root.appendingPathComponent("avatars"))
    var changes = 0
    for value: String? in [nil, "", "   "] {
      cache.update(value, for: row, using: manager.current) { changes += 1 }
    }
    XCTAssertEqual(changes, 0)
    XCTAssertNil(cache.updateTaskForTesting)
  }

  func testEmbeddedAvatarReplacementAndRemovalAreLocalAndOwnerScoped() async throws {
    let manager = launch()
    let accounts = book(manager)
    func avatar(_ color: UIColor) throws -> String {
      let size = CGSize(width: 700, height: 700)
      let data = UIGraphicsImageRenderer(size: size).image { context in
        color.setFill()
        context.fill(CGRect(origin: .zero, size: size))
      }.pngData()
      return "data:image/png;base64," + (try XCTUnwrap(data)).base64EncodedString()
    }
    let row = try login(manager, id: 1, avatar: avatar(.red))
    try await waitFor { accounts.currentAccount?.avatar != nil }
    let url = try XCTUnwrap(accounts.currentAccount?.avatar)
    XCTAssertTrue(url.isFileURL)
    XCTAssertLessThanOrEqual(try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage?.width), 520)
    let old = keychain.items[SessionStore.recordKey(row.id)]
    let green = try avatar(.green)
    try login(manager, id: 1, avatar: green, source: .probe)
    try await waitFor { accounts.currentAccount?.avatar != nil && accounts.currentAccount?.avatar != url }
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertEqual(keychain.items[SessionStore.recordKey(row.id)], old)
    let latest = try XCTUnwrap(accounts.currentAccount?.avatar)
    let restarted = launch()
    let cache = AccountAvatarCache(root: root.appendingPathComponent("avatars"))
    let cold = SessionAccountBook(manager: restarted, avatars: cache)
    XCTAssertEqual(cold.currentAccount?.avatar, latest)
    try login(restarted, id: 1, avatar: green, source: .probe)
    XCTAssertNil(cache.updateTaskForTesting)
    XCTAssertEqual(cold.currentAccount?.avatar, latest)
    try FileManager.default.removeItem(at: latest)
    XCTAssertNil(book(launch()).currentAccount?.avatar)
    try login(manager, id: 1, avatar: green, source: .probe)
    try await waitFor { FileManager.default.fileExists(atPath: latest.path) }
    try login(manager, id: 1, owner: "b", avatar: nil, source: .probe)
    XCTAssertNil(accounts.currentAccount?.avatar)
    XCTAssertFalse(FileManager.default.fileExists(atPath: latest.path))
    try login(manager, id: 1, owner: "b", avatar: avatar(.blue))
    try await waitFor { accounts.currentAccount?.avatar != nil }
    let last = try XCTUnwrap(accounts.currentAccount?.avatar)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    XCTAssertFalse(FileManager.default.fileExists(atPath: last.path))
  }

  func testOwnerOnlyVerificationKeepsAvatarOfThisLogin() async throws {
    let manager = launch()
    let accounts = book(manager)
    let avatar = "data:image/gif;base64," + TopShelfTestArtwork.data.base64EncodedString()
    let row = try login(manager, id: 1, owner: nil, avatar: avatar)
    try await waitFor { accounts.currentAccount?.avatar != nil }
    try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: nil,
      check: AccountCheck(owner: .owner(String(repeating: "a", count: 32)),
        settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    XCTAssertEqual(manager.loginID, row.loginID)
    XCTAssertNotNil(manager.session.account)
    try await waitFor { accounts.currentAccount?.avatar != nil }
    let cached = try XCTUnwrap(accounts.currentAccount?.avatar)
    XCTAssertEqual(book(launch()).currentAccount?.avatar, cached)
    try login(manager, id: 1, owner: nil, avatar: "bad-image")
    XCTAssertNil(accounts.currentAccount?.avatar)
  }

  func testInvalidAvatarClearsOldImageButTemporaryRemoteFailurePreservesIt() async throws {
    await stub.reset()
    let manager = launch()
    let cache = AccountAvatarCache(root: root.appendingPathComponent("avatars"))
    let accounts = SessionAccountBook(manager: manager, avatars: cache)
    let image = "data:image/gif;base64," + TopShelfTestArtwork.data.base64EncodedString()
    let path = "/system/img/0"
    await stub.respond(path, status: -1)
    for invalid in ["bad-image", "data:image/png;base64,AAAA"] {
      try login(manager, id: 1, avatar: image)
      await cache.updateTaskForTesting?.value
      let current = try XCTUnwrap(accounts.currentAccount?.avatar)
      try login(manager, id: 1, avatar: server + "/api/v1" + path, source: .probe)
      await cache.updateTaskForTesting?.value
      XCTAssertEqual(accounts.currentAccount?.avatar, current)
      try login(manager, id: 1, avatar: invalid, source: .probe)
      await cache.updateTaskForTesting?.value
      XCTAssertNil(accounts.currentAccount?.avatar)
      XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))
    }
  }

  func testRemoteAvatarCoalescesProbesAndRechecksAfterEvictionAndRestart() async throws {
    await stub.reset()
    let path = "/system/img/0"
    let url = server + "/api/v1" + path
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    let manager = launch()
    let dir = root.appendingPathComponent("avatars")
    let cache = AccountAvatarCache(root: dir)
    let accounts = SessionAccountBook(manager: manager, avatars: cache)
    await stub.holdNext(path)
    try login(manager, id: 1, avatar: url)
    await stub.waitForRequest(path: "/api/v1" + path)
    try login(manager, id: 1, avatar: url, source: .probe)
    await stub.resumeHeld()
    await cache.updateTaskForTesting?.value
    let first = try XCTUnwrap(accounts.currentAccount?.avatar)
    try login(manager, id: 1, avatar: url, source: .probe)
    await cache.updateTaskForTesting?.value
    let requests = await stub.calls(under: path)
    XCTAssertEqual(requests.count, 1)
    try FileManager.default.removeItem(at: first)
    try login(manager, id: 1, avatar: url, source: .probe)
    await cache.updateTaskForTesting?.value
    XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
    let restarted = launch()
    let freshCache = AccountAvatarCache(root: dir)
    let rows = SessionAccountBook(manager: restarted, avatars: freshCache)
    XCTAssertEqual(rows.currentAccount?.avatar, first)
    await stub.respond(path, data: TopShelfTestArtwork.landscapeData(), headers: ["Content-Type": "image/jpeg"])
    try login(restarted, id: 1, avatar: url, source: .probe)
    await freshCache.updateTaskForTesting?.value
    let refreshed = try XCTUnwrap(rows.currentAccount?.avatar)
    XCTAssertNotEqual(first, refreshed)
    let total = await stub.calls(under: path)
    XCTAssertEqual(total.count, 3)
  }

  func testRemoteAvatarUsesCurrentSessionOnlyAndCannotReturnAfterRemoval() async throws {
    await stub.reset()
    let path = "/system/img/0"
    let url = server + "/api/v1" + path
    await stub.respond(path, data: TopShelfTestArtwork.data, headers: ["Content-Type": "image/gif"])
    let manager = launch()
    let accounts = book(manager)
    await stub.holdNext(path)
    try login(manager, id: 1, owner: nil, avatar: url)
    await stub.waitForRequest(path: "/api/v1" + path, count: 1)
    try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: nil,
      check: AccountCheck(owner: .owner(String(repeating: "a", count: 32)),
        settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    await stub.resumeHeld()
    try await waitFor { accounts.currentAccount?.avatar != nil }
    let cached = try XCTUnwrap(accounts.currentAccount?.avatar)
    XCTAssertTrue(cached.isFileURL)
    let header = await stub.header(named: "Authorization", forPath: "/api/v1" + path)
    XCTAssertEqual(header, "Bearer token-1")
    await stub.holdNext(path)
    let old = try login(manager, id: 1, avatar: url + "?new", source: .probe)
    await stub.waitForRequest(path: "/api/v1" + path, count: 2)
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    let next = try login(manager, id: 1)
    await stub.resumeHeld()
    XCTAssertNotEqual(next.id, old.id)
    XCTAssertNil(accounts.currentAccount?.avatar)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cached.path))
  }

  func testSuggestionDeletionRetryDoesNotDeleteSearchHistoryAfterReadding() async throws {
    let manager = launch()
    let accounts = book(manager)
    let row = try login(manager, id: 1)
    let key = try XCTUnwrap(row.cleanupIdentity?.key)
    let suggestions = manager.accountData.searchSuggestions
    let file = try XCTUnwrap(suggestions.fileURL(for: key))
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    manager.current.accountData.recordSearch("原来的搜索")
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.currentAccount)))
    try login(manager, id: 1)
    let scope = manager.current.accountData
    XCTAssertTrue(scope.recentSearches.isEmpty)
    scope.recordSearch("重新添加后的搜索")
    await suggestions.prepare(accountKey: key)
    XCTAssertFalse(scope.hasSearchSuggestions)
    try FileManager.default.removeItem(at: file)
    await suggestions.prepare(accountKey: key)
    scope.collectSearchNames(["新电影"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("新", limit: 10), ["新电影"])
    XCTAssertEqual(scope.recentSearches, ["重新添加后的搜索"])
  }

  func testCardOpenedOnSignInPageOpensAfterSigningIn() async throws {
    let manager = launch()
    try login(manager, id: 1)
    manager.logout()
    let accounts = book(manager)
    let model = ContentViewModel(manager: manager)
    let router = TopShelfNavigationRouter(store: shelf)
    let root = ContentView(viewModel: model)
      .environment(\.accountBook, accounts)
      .environment(\.scenePhase, .active)
      .environmentObject(router)
      .environmentObject(TopShelfManager(manager: manager, store: nil))
      .environmentObject(NotificationManager(manager: manager))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = AccountPickerHost(rootView: root)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitFor { host.appeared && accounts.signInTarget == nil }
    XCTAssertFalse(CostlyModalPresentation.isPresenting, "登录页没有盖住正在编辑的内容")
    XCTAssertEqual(model.handleTopShelfURL(try cardLink(), router: router), .accepted)
    XCTAssertNil(router.pendingRoute)
    XCTAssertTrue(model.isOpeningTopShelf)
    try login(manager, id: 1)
    try await waitFor {
      model.topShelfRoute.map { model.recommendNavigation.topEntryID == $0.id } == true
    }
    XCTAssertEqual(model.topShelfRoute?.media.tmdb_id, 42)
    XCTAssertEqual(model.selectedTab, .recommend)
    XCTAssertNil(model.topShelfRejection)
  }

  /// 核对账号时转圈在按下的头像上。留住的画面不能妨碍新的主界面拿到焦点，否则遥控器会没有反应。
  func testChoosingAccountSpinsOnItsAvatarThenFocusesMainTabBar() async throws {
    let seed = launch()
    let account = try login(seed, id: 1, administrator: true)
    _ = try login(seed, id: 2, administrator: true)
    book(seed).selectsAccountAtLaunch = true
    try await assertLaunchFocusesLibrary(selecting: account, delayVerification: true)
  }

  func testColdLaunchFocusesLibraryWithSearchFirst() async throws {
    try login(launch(), id: 1)
    try await assertLaunchFocusesLibrary(delayVerification: false)
  }

  func testColdLaunchFocusesLibraryAfterDelayedAccountCheck() async throws {
    try login(launch(), id: 1)
    try await assertLaunchFocusesLibrary(delayVerification: true)
  }

  private func assertLaunchFocusesLibrary(
    selecting account: StoredAccount? = nil, delayVerification: Bool
  ) async throws {
    FirstUseGuide.markCompleted(in: self.defaults)
    let defaults = UserDefaults.standard
    let presentedVersion = defaults.string(forKey: AppChangelog.presentedVersionKey)
    defaults.set("99.0.0", forKey: AppChangelog.presentedVersionKey)
    defer { defaults.set(presentedVersion, forKey: AppChangelog.presentedVersionKey) }
    await configureLogin(id: 1, name: "same")
    await stub.respond("/system/setting/MediaServers", json: #"{"data":{"value":[]}}"#)
    if delayVerification { await stub.holdNext("/user/current") }
    let manager = launch()
    let accounts = book(manager)
    let model = ContentViewModel(
      manager: manager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry(extraVersions: ["v3.3.5"]))
    if account == nil {
      XCTAssertFalse(accounts.awaitsLaunchSelection)
      XCTAssertTrue(model.isAwaitingRoot)
    }
    let root = ContentView(viewModel: model)
      .environment(\.accountBook, accounts)
      .environment(\.scenePhase, .active)
      .environmentObject(TopShelfNavigationRouter(store: shelf))
      .environmentObject(TopShelfManager(manager: manager, store: nil))
      .environmentObject(NotificationManager(manager: manager))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = AccountPickerHost(rootView: root)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    var spinner: UIView? { window.subviews.first { $0.subviews.first is UIActivityIndicatorView } }
    if let account {
      try await waitFor { host.appeared && accounts.awaitsLaunchSelection && focus.focusedItem != nil }
      XCTAssertNil(accounts.switchAccount(to: account.id))
      try await waitFor { spinner != nil }
      XCTAssertGreaterThanOrEqual(try XCTUnwrap(spinner).frame.width, 240)
    }
    await stub.waitForRequest(path: "/api/v1/user/current")
    if delayVerification {
      XCTAssertFalse(model.canPresentContent)
      await stub.resumeHeld()
    }

    try await waitFor { model.canPresentContent && spinner == nil && isInTabBar(focus.focusedItem) }
    XCTAssertEqual(model.visibleTabs.first, .search)
    XCTAssertEqual(model.selectedTab, .home)
    let focused = try XCTUnwrap(focus.focusedItem as? UIView)
    XCTAssertEqual(focused.accessibilityLabel, "媒体库")
  }

  private func isInTabBar(_ item: (any UIFocusItem)?) -> Bool {
    sequence(first: item as? UIView, next: { $0?.superview }).contains { $0 is UITabBar }
  }

  func testLateLoginFromPreviousInstanceCannotWinAfterSwitchingBack() async throws {
    await stub.reset()
    await stub.setHoldLoginResponses(true)
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let b = try login(manager, id: 2)
    let old = manager.current
    let attempt = Task { try await accounts.addAccount(serverURL: server, username: "late", password: "pw") }
    await stub.waitForLoginRequest()
    XCTAssertNil(accounts.switchAccount(to: a.id))
    XCTAssertNil(accounts.switchAccount(to: b.id))
    await stub.releaseLoginResponses()
    do {
      try await attempt.value
      XCTFail("迟到的登录不应覆盖新实例")
    } catch is CancellationError {}
    XCTAssertFalse(old.isValid)
    XCTAssertEqual(manager.recordID, b.id)
    XCTAssertEqual(manager.session.token, "token-2")
    XCTAssertEqual(accounts.accounts.map(\.id), [a.id, b.id])
  }

  func testOrdinaryProbeDoesNotRepeatAnotherAccountsFailedRemoval() async throws {
    let manager = launch()
    let accounts = book(manager)
    let a = try login(manager, id: 1)
    let identity = try XCTUnwrap(a.cleanupIdentity)
    let flag = identity.trialKey + ".filterGroupSeen"
    defaults.set(true, forKey: flag)
    defaults.blocked = flag
    let b = try login(manager, id: 2)
    let client = manager.current
    XCTAssertTrue(accounts.remove(try XCTUnwrap(accounts.account(a.id))))
    await Task.yield()
    let before = manager.store.marker(for: b.id)?.revision
    try login(manager, id: 2, source: .probe)
    XCTAssertEqual(manager.store.marker(for: b.id)?.revision, before)
    XCTAssertTrue(manager.current === client)
    XCTAssertTrue(manager.accountData.hasPendingTrialJournal(for: identity))
    XCTAssertNotNil(client.accountData.openTrialPartition())
  }
}

extension AccountSwitchingTests {
  private var movieVersion: PlaybackVersion {
    PlaybackVersion(item: ServerMediaItem(id: "42", kind: .movie),
      sources: [ServerMediaSource(id: "v42", container: "mkv")],
      choice: .init(index: 0, role: .regular, reason: .serverOrder), preference: .automatic, firstFile: .primary)
  }

  private func movieStream(_ reporting: PlaybackReporting) -> PreparedStream {
    PreparedStream(version: movieVersion, reporting: reporting,
      primary: PlaybackRoute(payload: PlaybackPayload(media: .url(URL(string: "https://session-refresh-tests.local/v.mp4")!))),
      fallbacks: [])
  }

  private func watchPosition(_ seconds: Double) -> WatchProgress {
    WatchProgress(itemID: "42", completed: false, positionSeconds: seconds, durationSeconds: 3600, playedAt: Date())
  }

  func testForegroundDirectProgressWhenMemberIsRejectedFirst() async throws {
    try await verifyConcurrentRenewal(memberFirst: true)
  }

  func testForegroundDirectProgressWhenAdminIsRejectedFirst() async throws {
    try await verifyConcurrentRenewal(memberFirst: false)
  }

  private func memberPlayback(
    _ manager: SessionManager, secondServer: Bool = false,
    permissions: [String: Bool] = ["discovery": true, "search": true], prepareAdmin: ((APIService) throws -> Void)? = nil
  ) async throws -> (PlaybackCoordinator, PlaybackServer, EmbyServerConnection) {
    try login(manager, id: 1)
    try prepareAdmin?(manager.current)
    try login(manager, id: 2, name: "viewer", permissions: permissions)
    let session = await familySession(secondServer: secondServer)
    let api = manager.current
    api.makePlaybackCoordinatorForTesting = { PlaybackCoordinator(apiService: $0, mediaServerSession: session) }
    let coordinator = api.sessionScope.playbackCoordinator
    let pool = coordinator.serverPoolForTesting
    let catalog = try await pool.catalog()
    let server = try XCTUnwrap(catalog.playable.first)
    XCTAssertEqual(server.access, .embyDirect)
    let connection = try await pool.withConnection(to: server) { try XCTUnwrap($0 as? EmbyServerConnection) }
    pool.activeConnection = { connection }
    await stub.respondToLogin(username: "viewer", json: """
      {"access_token":"renewed-member","token_type":"bearer","user_id":2,"user_name":"viewer",
       "super_user":false,"permissions":{"discovery":true,"search":true}}
      """)
    await stub.respond("/Users/personal/Items/42", json: #"{"Id":"42","Type":"Movie","UserData":{"Played":false}}"#)
    await stub.respond("/Users/personal/Items/42/UserData")
    await stub.respond("/Sessions/Playing/Stopped")
    return (coordinator, server, connection)
  }

  func testTVServerSelectionSurvivesSwitchAndRemovalButStaysWithMoviePilot() throws {
    let manager = launch()
    let accounts = book(manager)
    let admin = try login(manager, id: 1)
    let first = manager.current
    XCTAssertTrue(SystemViewModel(apiService: first).selectMediaServers(.only(["Living"])))
    let member = try login(manager, id: 2)
    let settings = SystemViewModel(apiService: manager.current)
    XCTAssertEqual(settings.mediaServerSelection, .only(["Living"]))
    XCTAssertFalse(first.accountData.setMediaServerSelection(.all), "切换前的旧会话不能修改共用选择")
    XCTAssertTrue(settings.selectMediaServers(.disabled))
    XCTAssertNil(accounts.switchAccount(to: admin.id))
    XCTAssertEqual(manager.current.accountData.mediaServerSelection, .disabled)
    XCTAssertTrue(manager.removeAccount(member))
    XCTAssertEqual(manager.current.accountData.mediaServerSelection, .disabled)
    XCTAssertTrue(manager.current.accountData.setMediaServerSelection(.only(["Bedroom"])))
    try login(manager, id: 1, base: server + "/other")
    XCTAssertEqual(manager.current.accountData.mediaServerSelection, .all)
    XCTAssertTrue(manager.current.accountData.setMediaServerSelection(.only(["Living"])))
    XCTAssertNil(accounts.switchAccount(to: admin.id))
    XCTAssertEqual(manager.current.accountData.mediaServerSelection, .only(["Bedroom"]))
    let restored = launch()
    XCTAssertEqual(restored.current.accountData.mediaServerSelection, .only(["Bedroom"]))
  }

  func testMemberExclusionPreservesAdminOnlyLocalLibraryAndNewServers() async throws {
    await stub.reset()
    let manager = launch()
    defer { manager.current.invalidate() }
    try login(manager, id: 1, backendVersion: "v3.4.0")
    try login(manager, id: 2, backendVersion: "v3.4.0")
    await stub.respond("/mediaserver/clients", json: #"[{"name":"A","type":"emby"},{"name":"B","type":"emby"}]"#)
    let member = SystemViewModel(apiService: manager.current)
    await member.loadMediaServerOptions()
    XCTAssertEqual(member.mediaServerOptions.map(\.name), ["A", "B"])
    XCTAssertTrue(member.setMediaServer("A", enabled: false))
    XCTAssertEqual(member.mediaServerSelection, .excluding(["A"]))
    XCTAssertEqual(member.mediaServerSummary, "已排除 1 台")
    let adminReads = await stub.calls(under: "/system/setting/MediaServers")
    XCTAssertTrue(adminReads.isEmpty, "改动筛选不需要借用管理员的名单")

    try login(manager, id: 1, backendVersion: "v3.4.0")
    await stub.respond("/system/setting/MediaServers", json: """
      {"value":[{"name":"A","type":"emby","enabled":true},{"name":"B","type":"emby","enabled":true},
        {"name":"C","type":"emby","enabled":true}]}
      """)
    await stub.respond("/mediaserver/clients", json: #"[{"name":"MoviePilot Local","type":"local"}]"#)
    let api = manager.current
    let admin = SystemViewModel(apiService: api)
    await admin.loadMediaServerOptions()
    let coordinator = api.sessionScope.playbackCoordinator
    let catalog = try await coordinator.playbackServerCatalog(waitForConnections: false)
    XCTAssertEqual(catalog.readableServerNames, ["B", "C", PlaybackServer.localName])
    XCTAssertTrue(admin.setMediaServer("A", enabled: true))
    XCTAssertEqual(admin.mediaServerSelection, .all)
    XCTAssertTrue(admin.selectMediaServers(.disabled))
    XCTAssertTrue(admin.setMediaServer("B", enabled: true))
    XCTAssertEqual(admin.mediaServerSelection, .only(["B"]))
    let limited = try await coordinator.playbackServerCatalog(waitForConnections: false)
    XCTAssertEqual(limited.readableServerNames, ["B"])
  }

  func testMemberAndBorrowedDiscReaderUseTheSameTVServerSelection() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, server, _) = try await memberPlayback(manager, secondServer: true) { admin in
      XCTAssertTrue(admin.accountData.setMediaServerSelection(.only(["Bedroom"])))
    }
    XCTAssertEqual(server.name, "Bedroom")
    XCTAssertEqual(coordinator.favoriteCatalog?.readableServerNames, ["Bedroom"])
    let member = manager.current
    try await member.readingDiscs { reader in
      XCTAssertTrue(reader.canRequestSuperUserEndpoints)
      XCTAssertFalse(member.canRequestSuperUserEndpoints)
      XCTAssertEqual(reader.accountData.mediaServerSelection, .only(["Bedroom"]))
      XCTAssertTrue(SystemViewModel(apiService: member).selectMediaServers(.only(["Living"])))
      XCTAssertEqual(reader.accountData.mediaServerSelection, .only(["Living"]))
      XCTAssertFalse(reader.usesMediaServer("Bedroom"))
    }
    let catalog = try await coordinator.playbackServerCatalog()
    XCTAssertEqual(catalog.readableServerNames, ["Living"])
    XCTAssertEqual(catalog.playable.first?.access, .embyDirect)
  }

  func testGrowingSelectionWhileCheckingConnectionReturnsCurrentCatalog() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession(secondServer: true)
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = { PlaybackCoordinator(apiService: $0, mediaServerSession: session) }
    let coordinator = api.sessionScope.playbackCoordinator
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["Living"])))
    await stub.holdNext("/system/setting/MediaServers")
    let read = Task { try await coordinator.playbackServerCatalog() }
    await stub.waitForRequest(path: "/api/v1/system/setting/MediaServers")
    let kept = coordinator.favoriteCatalog?.server(named: "Living")?.destination
    XCTAssertTrue(api.accountData.setMediaServerSelection(.all))
    await stub.resumeHeld()
    let current = try await read.value
    XCTAssertEqual(current.readableServerNames, ["Living", "Bedroom"])
    XCTAssertEqual(current.server(named: "Living")?.destination, kept)
    XCTAssertEqual(current.server(named: "Bedroom")?.access, .embyDirect)
    XCTAssertEqual(current, coordinator.selectedServerCatalog)
  }

  func testSelectionWaitsForDelegatedProgressAndCancelledSettingsCanReopen() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, _, connection) = try await memberPlayback(manager)
    let playing = connection.forPlayback()
    let stream = movieStream(.independent(sessionID: "ongoing", capabilities: .all))
    let ending = PlaybackEnd(stream: stream, positionSeconds: 85, progress: watchPosition(85), tracks: .init())
    let settings = SystemViewModel(apiService: manager.current)
    await stub.holdNext("/Users/personal/Items/42")
    coordinator.reporterForTesting.enqueue(.finish, for: .file("42", on: playing), reports: stream.reporting) {
      await playing.finish(ending)
    }
    await stub.waitForRequest(path: "/api/v1/Users/personal/Items/42")
    let readsBeforeCancel = await stub.calls(under: "/mediaserver/clients")
    let cancelled = Task { await settings.loadMediaServerOptions() }
    try await waitFor { settings.waitingForPlaybackFinish }
    cancelled.cancel()
    await cancelled.value
    XCTAssertFalse(settings.waitingForPlaybackFinish)
    let readsAfterCancel = await stub.calls(under: "/mediaserver/clients")
    XCTAssertEqual(readsAfterCancel.count, readsBeforeCancel.count)
    let reopened = Task { await settings.loadMediaServerOptions() }
    try await waitFor { settings.waitingForPlaybackFinish }
    XCTAssertFalse(settings.selectMediaServers(.disabled))
    await stub.resumeHeld()
    await reopened.value
    let stops = await stub.calls(under: "/Sessions/Playing/Stopped")
    let writes = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(stops.count, 1)
    XCTAssertEqual(writes.count, 1)
    XCTAssertTrue(settings.selectMediaServers(.disabled))
  }

  func testUnselectedDelegatedConnectionCannotRetryLegacyFoldersAfter404() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (_, _, connection) = try await memberPlayback(manager)
    await stub.respond("/Library/VirtualFolders/Query", status: 404)
    await stub.respond("/Library/VirtualFolders", json: "[]")
    await stub.holdNext("/Library/VirtualFolders/Query")
    let lookup = Task { try await connection.libraryProfiles() }
    await stub.waitForRequest(path: "/api/v1/Library/VirtualFolders/Query")
    XCTAssertTrue(manager.current.accountData.setMediaServerSelection(.disabled))
    await stub.resumeHeld()
    do {
      _ = try await lookup.value
      XCTFail("服务器已停用")
    } catch is PlaybackServerPool.CatalogChange {}
    let requests = await stub.requestPaths()
    XCTAssertFalse(requests.contains("/api/v1/Library/VirtualFolders"))
  }

  func testAdministratorRemovalKeepsProgressOnlyWhileMemberVersionSupportsPlayback() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (_, _, connection) = try await memberPlayback(manager)
    let api = manager.current
    let playing = connection.forPlayback()
    let stream = movieStream(.independent(sessionID: "ongoing", capabilities: .all))
    let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
    XCTAssertTrue(manager.removeAccount(admin))
    try playing.validateForReading()
    await playing.saveProgress(stream, progress: watchPosition(100))
    let initial = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(initial.count, 1)

    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.1"),
      from: api, credential: api.session.credentialID)
    XCTAssertTrue(manager.current === api)
    XCTAssertThrowsError(try playing.validateForReading())
    await playing.saveProgress(stream, progress: watchPosition(120))
    let afterDowngrade = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(afterDowngrade.count, initial.count)
  }

  func testQueueAndNextEpisodeReadMoviePilotAfterAdministratorRemoval() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, _, connection) = try await memberPlayback(manager)
    let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
    let context = try XCTUnwrap(EpisodePlaybackContext(
      media: MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "测试", type: "电视剧"),
      episodeGroup: nil, seasons: [1], libraryItem: MediaServerItemRef(itemID: "s1", server: "Living")))
    let episodes = #"[{"id":11,"season_number":1,"episode_number":1},{"id":12,"season_number":1,"episode_number":2}]"#
    let list = MoviePilotEpisode.list(try JSONDecoder().decode([TmdbEpisode].self, from: Data(episodes.utf8)), season: 1)
    let queued = QueuedEpisode(context: context, episode: list[0], seasonEpisodes: list)
    let playback = PreparedPlayback(connection: connection, stream: movieStream(.independent(sessionID: nil, capabilities: .all)),
      episode: queued).forPlayback()
    await stub.respond("/tmdb/100/1", json: episodes)
    await stub.respond("/mediaserver/detail", json: #"{"item_id":"s1","item_type":"Series","title":"测试","tmdb_id":"100"}"#)
    await stub.respond("/mediaserver/seasons",
      json: #"[{"item_id":"s01","item_type":"Season","title":"第一季","season_number":1,"series_id":"s1"}]"#)
    await stub.respond("/mediaserver/season-episodes", json: """
      [{"item_id":"42","item_type":"Episode","title":"第一集","season_number":1,"episode_number":1,"series_id":"s1"},
       {"item_id":"43","item_type":"Episode","title":"第二集","season_number":1,"episode_number":2,"series_id":"s1"}]
      """)
    XCTAssertTrue(manager.removeAccount(admin))
    try playback.connection.validateForReading()
    let entries = try await coordinator.playableEpisodes(inSeason: 1, from: playback)
    XCTAssertEqual(entries.map(\.item.id), ["42", "43"])
    let next = try await coordinator.adjacentEpisode(.next, from: playback, refresh: true)
    guard case .play(let entry, _) = next else { return XCTFail("应能接下一集，实际 \(next)") }
    XCTAssertEqual(entry.item.id, "43")
    let header = await stub.header(named: "Authorization", forPath: "/api/v1/mediaserver/season-episodes")
    XCTAssertEqual(header, "Bearer token-2")
    let reads = await stub.calls(under: "/Users/personal")
    XCTAssertTrue(reads.isEmpty)
  }

  private func verifyConcurrentRenewal(memberFirst: Bool) async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, _, connection) = try await memberPlayback(manager)
    let playing = connection.forPlayback()
    let api = manager.current
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    let stream = movieStream(.independent(sessionID: "ongoing", capabilities: .all))
    coordinator.noteEnteredBackground()
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.holdNext("/user/current", authorization: memberFirst ? "Bearer token-1" : "Bearer token-2")
    await stub.setHoldLoginResponses(true)
    coordinator.refreshWatchStateAfterReturningToForeground()
    let verification = Task { await api.verifyAccount(.foreground) }
    await stub.waitForLoginRequest()
    XCTAssertEqual(api.session.ownership.credentialRejected == true, memberFirst)
    XCTAssertEqual(proxy.status, memberFirst ? .ready : .unavailable)
    await stub.resumeHeld()
    await stub.waitForRequest(path: "/api/v1/login/access-token", count: 2)
    XCTAssertEqual(api.session.ownership.credentialRejected, true)
    XCTAssertEqual(proxy.status, .unavailable)
    XCTAssertFalse(proxy.isReady)
    XCTAssertThrowsError(try connection.validateForReading())
    await playing.saveProgress(stream, progress: watchPosition(150))
    await stub.releaseLoginResponses()
    await verification.value
    await proxy.prepare()
    XCTAssertTrue(manager.current === api)
    XCTAssertEqual(api.token, "renewed-member")
    XCTAssertTrue(proxy.isReady)
    let restored = try await coordinator.serverPoolForTesting.catalog()
    XCTAssertEqual(restored.playable.first?.access, .embyDirect)
    await playing.finish(PlaybackEnd(stream: stream, positionSeconds: 200, progress: watchPosition(200), tracks: .init()))
    let writes = await stub.calls(under: "/Users/personal/Items/42/UserData")
    let stops = await stub.calls(under: "/Sessions/Playing/Stopped")
    XCTAssertEqual(writes.count, 2)
    XCTAssertEqual(stops.count, 1)
    manager.logout()
    XCTAssertFalse(api.isValid)
    XCTAssertThrowsError(try playing.validateForReading())
  }

  func testMemberRenewalWithoutVersionKeepsDirectProgressOnlyUntilAccountChanges() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, _, connection) = try await memberPlayback(manager)
    let playing = connection.forPlayback()
    let api = manager.current
    let stream = movieStream(.independent(sessionID: "ongoing", capabilities: .all))
    api.authRecovery.delaysForTesting = []
    await stub.respond("/system/global", status: -1)
    _ = try await manager.reloginStoredSession()
    XCTAssertTrue(manager.current === api)
    XCTAssertEqual(api.token, "renewed-member")
    XCTAssertNil(api.backendVersion.lastConfirmedForCredential)
    XCTAssertEqual(api.adminSessionProxy?.status, .ready)
    let fallback = try await coordinator.serverPoolForTesting.catalog(forceRefresh: true)
    XCTAssertEqual(fallback.playable.first?.access, .moviePilot)
    XCTAssertThrowsError(try connection.validateForReading())
    await playing.saveProgress(stream, progress: watchPosition(150))
    let during = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(during.count, 1)
    try login(manager, id: 3, name: "other")
    XCTAssertFalse(api.isValid)
    await playing.saveProgress(stream, progress: watchPosition(200))
    let after = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(after.count, during.count)
  }

  func testDirectProgressSurvivesMemberVersionTimeout() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, server, connection) = try await memberPlayback(manager)
    let playing = connection.forPlayback()
    let pool = coordinator.serverPoolForTesting
    let api = manager.current
    let stream = movieStream(.independent(sessionID: "ongoing", capabilities: .all))
    try manager.acceptBaseSettings(nil, from: api, credential: api.session.credentialID,
      failure: VerificationFailure(reason: .timeout, underlying: URLError(.timedOut)))
    XCTAssertEqual(api.adminSessionProxy?.status, .ready)
    XCTAssertEqual(api.adminSessionProxy?.isReady, false)
    XCTAssertThrowsError(try connection.validateForReading())
    XCTAssertEqual(pool.currentServer(named: "Living")?.access, .moviePilot)
    let fallback = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(fallback.playable.first?.access, .moviePilot)
    XCTAssertEqual(fallback.playable.first?.destination, server.destination)
    XCTAssertThrowsError(try connection.validateForReading())
    await playing.saveProgress(stream, progress: watchPosition(111))

    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.5"), from: api, credential: api.session.credentialID)
    let restored = try await pool.catalog()
    XCTAssertEqual(restored.playable.first?.access, .embyDirect)
    await playing.saveProgress(stream, progress: watchPosition(125))
    let writes = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(writes.count, 2)
  }

  func testMemberDiscReopensRememberedFolderWithoutQueryingHistoryAgain() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let secret = Data(repeating: 2, count: 32)
    var admin: String?
    let (app, _, connection) = try await memberPlayback(manager) { api in
      admin = try XCTUnwrap(api.discAccount)
      XCTAssertTrue(api.accountData.save(secret, for: .bluRayBookmarkKey))
    }
    let api = manager.current
    let scope = app.serverPoolForTesting.scope
    await stub.respond("/Users/personal/Items/42", json: #"{"Id":"42","Name":"Film","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#)
    await stub.respond("/Items/42/PlaybackInfo", json: #"{"MediaSources":[{"Id":"file","Name":"DISC2","Container":"mkv","Protocol":"File"}]}"#)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    await stub.respond("/storage/list", status: 403)
    await stub.respond("/history/transfer", json: #"""
      {"success":true,"data":{"list":[{"status":true,"type":"电影","media_source":"themoviedb","media_id":42,
        "dest_storage":"local","dest":"/data/movies/Other/DISC2/"}],"total":1}}
      """#)
    let fresh = try await connection.item(id: "42", timeout: nil)
    let item = try XCTUnwrap(fresh)
    let versions = try await connection.playbackVersions(for: item, isPlayback: true)
    let version = try versions.select(.automatic).version
    let root = try XCTUnwrap(DiscPath("/data/movies/Other/DISC2"))
    let key = DiscMemory.Key(server: connection.serverName, type: "emby", item: "42", source: "file",
      instance: connection.serverID.map { LibraryRecognitionHistory.digest([$0]) },
      owner: LibraryRecognitionHistory.digest(["direct", connection.reportingIdentity.userID]))
    var saved = DiscMemory(key: key, ids: ["tmdb": "42"], location: DiscMemory.digest([root.value]), fingerprint: Data())
    // 旧版本给普通用户记的锚点，不能让已经记住的盘失效。
    saved.nfo = .history
    let profile = LibraryRecognitionHistory.digest([try XCTUnwrap(api.discAccount), try XCTUnwrap(admin)])
    try saved.seal(root, secret: secret, profile: profile, edition: DiscMemory.editionKey(for: version.source, additionalIDs: [:]))
    XCTAssertTrue(api.accountData.save([saved], for: .bluRayMemory))
    let result = try await VerifiedPlaybackTarget.resolve(version, connection: connection, scope: scope,
      explicit: false, pickerHost: .player, expected: nil)
    XCTAssertNil(result)
    let queries = await stub.queries("/history/transfer")
    XCTAssertTrue(queries.isEmpty)
    let reads = await stub.calls(under: "/storage/list")
    XCTAssertFalse(reads.isEmpty)
    XCTAssertNil(app.discPicker.request)
  }

  func testMemberDiscAcceptsSameMountSuffixWithoutNFOButRejectsConflict() async throws {
    try await checkMemberMount(disc: "DISC1", conflictingTag: false)
  }

  func testMemberDiscRejectsConflictingRootTagDespiteParentNFO() async throws {
    try await checkMemberMount(disc: "DISC1 {tmdb-99}", conflictingTag: true)
  }

  func testMemberDiscRejectsMoviePilotStyleTagConflict() async throws {
    try await checkMemberMount(disc: "DISC1 [tmdbid=99]", conflictingTag: true)
  }

  func testMemberExactDiscWithTitleOnlyNFO() async throws {
    try await checkMemberMount(disc: "DISC1", conflictingTag: false, exact: true, titleOnly: true)
  }

  func testMemberExactDiscWithoutNFO() async throws {
    try await checkMemberMount(disc: "DISC1", conflictingTag: false, exact: true)
  }

  private func stubMemberDisc(_ root: DiscPath) async throws -> DiscPath {
    let folder = try XCTUnwrap(root.child("BDMV"))
    try await stub.respondToDiscList(root.value + "/", items: [.directory(folder)])
    var layout = try ["PLAYLIST", "CLIPINF", "STREAM"].map { name in
      DiscFileItem.directory(try XCTUnwrap(folder.child(name)))
    }
    for marker in ["index.bdmv", "MovieObject.bdmv"] {
      layout.append(DiscFileItem(storage: "local", path: folder.value + "/" + marker, type: "file", name: marker, size: 40))
    }
    try await stub.respondToDiscList(folder.value + "/", items: layout)
    return folder
  }

  func testMemberDiscOnlyCheckingVisibilityDoesNotProbeAdministratorOnForeground() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    try login(manager, id: 1)
    try login(manager, id: 2, name: "viewer")
    await configureLogin(id: 2, name: "viewer")
    await stub.respond("/user/current", json: #"{"id":2,"name":"viewer","is_superuser":false,"permissions":{"discovery":true,"search":true}}"#)
    let api = manager.current
    XCTAssertTrue(api.canOfferDiscSearch)
    await api.verifyAccount(.foreground)
    let calls = await stub.calls(under: "/user/current")
    XCTAssertEqual(calls.count, 1)
    XCTAssertEqual(api.adminSessionProxy?.status, .checking)
  }

  func testMemberDiscForcedMoviePilotStartsOrJoinsUnavailableAdminRetry() async throws {
    let previous = PlaybackPreferences.moviePilotOnly
    PlaybackPreferences.setMoviePilotOnly(true)
    defer { PlaybackPreferences.setMoviePilotOnly(previous) }
    for inFlight in [false, true] {
      let manager = launch()
      defer { manager.current.invalidate() }
      try login(manager, id: 1)
      try login(manager, id: 2)
      let session = await familySession()
      let api = manager.current
      api.makePlaybackCoordinatorForTesting = {
        PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
      }
      let app = api.sessionScope.playbackCoordinator
      defer { app.cancelResolving() }
      let proxy = try XCTUnwrap(api.adminSessionProxy)
      await stub.respond("/user/current", status: 503)
      await proxy.prepare()
      XCTAssertEqual(proxy.status, .unavailable)
      await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":true}"#)
      await stub.respond("/mediaserver/detail", json:
        #"{"success":true,"data":{"item_id":"42","title":"Film","item_type":"Movie","tmdb_id":"42","media_sources":[{"id":"one","container":"bluray"}]}}"#)
      await stub.respond("/storage/directories", json: "[]")
      await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
      await stub.holdNext("/user/current")
      if inFlight { proxy.resume() }
      app.findDisc(for: .serverItem(serverName: "Living", itemID: "42"))
      await stub.waitForRequest(path: "/api/v1/user/current", count: 2)
      await stub.waitForRequest(path: "/api/v1/mediaserver/detail")
      let waiting = app.isResolving
      await stub.resumeHeld()
      await app.resolvingTask?.value
      XCTAssertTrue(waiting)
      XCTAssertTrue(proxy.isReady)
      let probes = await stub.calls(under: "/user/current")
      XCTAssertEqual(probes.count, 2)
      let reads = await stub.calls(under: "/storage/directories")
      XCTAssertFalse(reads.isEmpty, "管理员恢复后应继续本次找盘")
    }
  }

  func testMemberMovieDiscSearchRetriesUnavailableAdministrator() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    api.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
    }
    let app = api.sessionScope.playbackCoordinator
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    let movie = MediaInfo(tmdb_id: 42, title: "Film", type: "电影")
    func search() async -> DiscError? {
      do { _ = try await app.searchDiscs(for: movie) } catch { return error as? DiscError }
      return nil
    }
    await stub.respond("/storage/directories", json: "[]")
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    await stub.respond("/user/current", status: 503)
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .unavailable)
    XCTAssertTrue(api.canOfferDiscSearch)
    let offline = await search()
    XCTAssertEqual(offline, .adminLogin("暂时无法核实本机管理员登录，请稍后再试"), "说明是管理员登录的问题")
    let probes = await stub.calls(under: "/user/current")
    XCTAssertEqual(probes.count, 2, "主动查找要重新核实一次")
    await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":true}"#)
    let recovered = await search()
    XCTAssertEqual(recovered, .missing, "管理员恢复后照常查找")
    XCTAssertTrue(proxy.isReady)
  }

  private func playableMemberDisc(_ manager: SessionManager, stream: Data? = nil) async throws -> BluRayDisc {
    let (app, _, connection) = try await memberPlayback(manager)
    let scope = app.serverPoolForTesting.scope
    await stub.respond("/Users/personal/Items/42", json: #"{"Id":"42","Name":"Film","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#)
    await stub.respond("/Items/42/PlaybackInfo", json:
      #"{"MediaSources":[{"Id":"one","Name":"Film/Bluray","Container":"bluray","Path":"/data/movies/Film"}]}"#)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    try await stubPlayableDisc(XCTUnwrap(DiscPath("/data/movies/Film")), stream: stream)
    let fresh = try await connection.item(id: "42", timeout: nil)
    let versions = try await connection.playbackVersions(for: XCTUnwrap(fresh), isPlayback: true)
    let result = try await VerifiedPlaybackTarget.resolve(versions.select(.automatic).version, connection: connection,
      scope: scope, explicit: false, pickerHost: .player, expected: nil)
    let disc = try XCTUnwrap(result)
    disc.beginPlayback()
    return disc
  }

  private func stubPlayableDisc(_ root: DiscPath, stream: Data? = nil) async throws {
    let base = try await stubMemberDisc(root).value + "/"
    let sample = try BluRayPlaybackTests.sampleDiscFiles()
    for (folder, name, data) in [
      ("PLAYLIST/", "00001.mpls", try XCTUnwrap(sample["bdmv/playlist/00001.mpls"]?.bytes)),
      ("CLIPINF/", "00001.clpi", BluRayPlaybackTests.clipInfo(start: 63_000, end: 63_000 + 24 * 45_000)),
      ("STREAM/", "00001.m2ts", try XCTUnwrap(stream ?? sample["bdmv/stream/00001.m2ts"]?.bytes)),
      ("", "index.bdmv", Data("INDX".utf8) + Data(count: 36)),
      ("", "MovieObject.bdmv", Data("MOBJ".utf8) + Data(count: 36))
    ] {
      let file = DiscFileItem(storage: "local", path: base + folder + name, type: "file", name: name, size: Int64(data.count))
      if !folder.isEmpty { try await stub.respondToDiscList(base + folder, items: [file]) }
      try await stub.respondToDiscDownload(file, bytes: data)
    }
  }

  private func memberDiscPicker(_ manager: SessionManager) async throws -> PlaybackCoordinator {
    let previous = PlaybackPreferences.moviePilotOnly
    PlaybackPreferences.setMoviePilotOnly(true)
    addTeardownBlock { @MainActor in PlaybackPreferences.setMoviePilotOnly(previous) }
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    api.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
    }
    let app = api.sessionScope.playbackCoordinator
    await stub.respond("/mediaserver/detail", json:
      #"{"success":true,"data":{"item_id":"42","title":"Film","item_type":"Movie","tmdb_id":"42","media_sources":[{"id":"one","container":"bluray"}]}}"#)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    let root = try XCTUnwrap(DiscPath("/data/movies/Film"))
    try await stub.respondToDiscList("/data/movies/", items: [.directory(root)])
    try await stubPlayableDisc(root)
    app.findDisc(for: .serverItem(serverName: "Living", itemID: "42"))
    for _ in 0..<200 where app.discPicker.request == nil && app.failure == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    let request = try XCTUnwrap(app.discPicker.request, app.failure?.message ?? "")
    app.discPicker.pick(try XCTUnwrap(request.options.first), for: request.id)
    return app
  }

  func testMemberDiscChosenDuringMemberVersionRefreshFailureStillStarts() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let app = try await memberDiscPicker(manager)
    defer { app.tearDown() }
    let api = manager.current
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    api.authRecovery.delaysForTesting = []
    try manager.acceptBaseSettings(nil, from: api, credential: api.session.credentialID,
      failure: VerificationFailure(reason: .timeout, underlying: URLError(.timedOut)))
    XCTAssertFalse(proxy.isReady)
    XCTAssertEqual(proxy.discAuthorization, .valid)
    app.discPicker.finish(try XCTUnwrap(app.discPicker.request).id)
    await app.resolvingTask?.value
    let disc = try XCTUnwrap(app.session?.playback.stream.primary.payload.disc, app.failure?.message ?? "选完盘后静默退出")
    try await readMemberDisc(disc)
  }

  func testMemberDiscRecheckUsesExistingScopeDuringReaderVersionRefreshFailure() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let app = try await memberDiscPicker(manager)
    defer { app.tearDown() }
    app.discPicker.finish(try XCTUnwrap(app.discPicker.request).id)
    await app.resolvingTask?.value
    let disc = try XCTUnwrap(app.session?.playback.stream.primary.payload.disc, app.failure?.message ?? "")
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    proxy.setVerificationTimingForTesting(delays: [], now: Date.init)
    await stub.respond("/system/global", status: -1)
    proxy.resume()
    await proxy.prepare()
    XCTAssertFalse(proxy.isReady)
    XCTAssertEqual(proxy.discAuthorization, .valid)
    try await disc.recheck()
    try await readMemberDisc(disc, offset: 188)
    await stub.respond("/storage/directories", json: "[]")
    do {
      try await disc.recheck()
      XCTFail("原目录已经移出媒体库，不能继续使用")
    } catch { XCTAssertEqual(error as? DiscError, .changed) }
  }

  func testLocalDiscRetryAfterVersionTimeoutKeepsInterruptedPositionWithoutGrantingNewAccess() async throws {
    let manager = launch()
    try login(manager, id: 1)
    let api = manager.current
    defer { api.invalidate() }
    let session = await familySession()
    let app = PlaybackCoordinator(apiService: api, mediaServerSession: session, isEnabledInSettings: { true })
    defer { app.tearDown() }
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    let root = try XCTUnwrap(DiscPath("/data/movies/Film"))
    try await stubPlayableDisc(root)
    let work = try XCTUnwrap(DiscWork(MediaInfo(tmdb_id: 42, title: "Film", type: "电影")))
    let inventory = DiscInventory(work: work, entries: [.init(root: root, range: nil, verified: true)], partial: false)
    app.play(.localDisc(inventory, nil))
    await app.resolvingTask?.value
    let playback = try XCTUnwrap(app.session?.playback, app.failure?.message ?? "")
    let disc = try XCTUnwrap(playback.stream.primary.payload.disc)
    let localReads = await stub.calls(under: "/storage/list")
    XCTAssertFalse(localReads.isEmpty)
    api.authRecovery.delaysForTesting = []
    try manager.acceptBaseSettings(nil, from: api, credential: api.session.credentialID,
      failure: VerificationFailure(reason: .timeout, underlying: URLError(.timedOut)))
    XCTAssertFalse(api.canReadLocalDisc)
    XCTAssertThrowsError(try DiscLibraryConnection(scope: app.serverPoolForTesting.scope, inventory: inventory))
    let origin = PlaybackSwitch.Origin(playback: playback, position: 12, retained: nil,
      restartPosition: .interrupted(at: 12), interruptedAt: 12)
    let retry = try await PlaybackSwitch.restart(versionID: nil).prepare(from: origin,
      read: app.reporterForTesting.progressRead, resolver: app.episodeResolverForTesting)
    XCTAssertTrue(retry.stream.primary.payload.disc === disc)
    XCTAssertEqual(retry.transition.resolve(in: retry).seconds, 12)
    try await readMemberDisc(disc, offset: 188)
  }

  func testMemberDiscRecheckWaitsForAdminCredentialAndCanBeCancelled() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let app = try await memberDiscPicker(manager)
    defer { app.tearDown() }
    app.discPicker.finish(try XCTUnwrap(app.discPicker.request).id)
    await app.resolvingTask?.value
    let disc = try XCTUnwrap(app.session?.playback.stream.primary.payload.disc, app.failure?.message ?? "")
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setHoldLoginResponses(true)
    proxy.resume()
    await stub.waitForLoginRequest()
    XCTAssertEqual(proxy.discAuthorization, .waiting)
    let started = expectation(description: "两个重试均已启动")
    started.expectedFulfillmentCount = 2
    let cancelled = Task { started.fulfill(); try await disc.recheck() }
    let retry = Task { started.fulfill(); try await disc.recheck() }
    await fulfillment(of: [started], timeout: 2)
    cancelled.cancel()
    do {
      try await cancelled.value
      XCTFail("取消的重试不再交付原盘")
    } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    XCTAssertEqual(proxy.discAuthorization, .waiting)
    await stub.releaseLoginResponses()
    await proxy.prepare()
    try await retry.value
    try await readMemberDisc(disc, offset: 188)
    XCTAssertTrue(proxy.isReady)
  }

  private func readMemberDisc(_ disc: BluRayDisc, offset: Int = 0) async throws {
    let directory = disc.makeReader()
    defer { directory.close() }
    let reader = try XCTUnwrap(directory.openDiscFile("BDMV/STREAM/00001.m2ts") as? MPStorageRangeReader)
    let result = await Task.detached {
      var buffer = [UInt8](repeating: 0, count: 188)
      _ = reader.seek(offset: Int64(offset), whence: SEEK_SET)
      let count = buffer.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 188) }
      return Data(buffer.prefix(max(0, Int(count))))
    }.value
    let sample = try XCTUnwrap(BluRayPlaybackTests.sampleDiscFiles()["bdmv/stream/00001.m2ts"]?.bytes)
    XCTAssertEqual(result, sample.subdata(in: offset..<(offset + 188)), "\(String(describing: directory.failure.error))")
  }

  func testNetworkReadAheadForMoviePilotDiscDirectory() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let disc = try await playableMemberDisc(manager)
    defer { disc.revoke() }
    let payload = PlaybackPayload(media: .discDirectory(disc), origin: .library(container: "bluray"))
    XCTAssertNil(payload.url)
    XCTAssertTrue(payload.isNetworkSource)
    for (setting, expected): (PlaybackTuning.ReadAhead, Int?) in [(.automatic, nil), (.tenMinutes, 150)] {
      let options = AetherPlayer.makeLoadOptions(payload: payload, preferences: .init(), matchContentEnabled: false,
        tuning: .init(readAhead: setting))
      XCTAssertEqual(options.forwardBufferSegments, expected)
      XCTAssertTrue(options.vodStartsPromptly)
      XCTAssertNil(options.sessionCacheByteBudget)
    }
  }

  func testMemberDiscFullWindowContinuesWithOneValidationAndSeekChecksAgain() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let sample = try XCTUnwrap(BluRayPlaybackTests.sampleDiscFiles()["bdmv/stream/00001.m2ts"]?.bytes)
    var data = Data()
    for _ in 0..<24 { data.append(sample) }
    let disc = try await playableMemberDisc(manager, stream: data)
    let directory = disc.makeReader()
    defer { directory.close() }
    let reader = try XCTUnwrap(directory.openDiscFile("BDMV/STREAM/00001.m2ts") as? MPStorageRangeReader)
    let start = await stub.calls(under: "/storage/").count
    let bytes = await Task.detached {
      var bytes = Data()
      var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
      while true {
        let count = buffer.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
        if count <= 0 { break }
        bytes.append(contentsOf: buffer.prefix(Int(count)))
      }
      return bytes
    }.value
    XCTAssertNil(directory.failure.error)
    XCTAssertEqual(bytes, data)
    let requests = await stub.calls(under: "/storage/").dropFirst(start)
    XCTAssertEqual(requests.filter { $0.hasSuffix("/directories") }.count, 0)
    XCTAssertEqual(requests.filter { $0.hasSuffix("/storage/list") }.count, 1)
    XCTAssertEqual(requests.filter { $0.hasSuffix("/download") }.count, 3)
    let ifRange = await stub.header(named: "If-Range", forPath: "/api/v1/storage/download")
    let range = await stub.header(named: "Range", forPath: "/api/v1/storage/download")
    XCTAssertNil(ifRange)
    XCTAssertEqual(range, "bytes=8388608-\(data.count - 1)")
    // 跳回已退窗的位置要重新核对文件。和管理员自己播放一样，媒体库目录改了不影响正在播的盘。
    await stub.respond("/storage/directories", json: "[]")
    let count = await Task.detached {
      var byte: UInt8 = 0
      _ = reader.seek(offset: 0, whence: SEEK_SET)
      return reader.read(&byte, size: 1)
    }.value
    XCTAssertEqual(count, 1)
    XCTAssertFalse(disc.revoked)
    let last = await stub.calls(under: "/storage/").dropFirst(start + requests.count)
    XCTAssertEqual(Array(last), ["POST /api/v1/storage/list", "POST /api/v1/storage/download"])
  }

  func testMemberDiscVersionRefreshFailurePreservesAuthorizedReaderButNotNewAccess() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let disc = try await playableMemberDisc(manager)
    let api = manager.current
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    api.authRecovery.delaysForTesting = []
    try manager.acceptBaseSettings(nil, from: api, credential: api.session.credentialID,
      failure: VerificationFailure(reason: .timeout, underlying: URLError(.timedOut)))
    XCTAssertFalse(proxy.isReady)
    XCTAssertFalse(disc.revoked)
    try await readMemberDisc(disc, offset: 188)
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.5"), from: api, credential: api.session.credentialID)
    proxy.setVerificationTimingForTesting(delays: [], now: Date.init)
    await stub.respond("/system/global", status: -1)
    proxy.resume()
    await proxy.prepare()
    XCTAssertFalse(proxy.isReady)
    XCTAssertFalse(disc.revoked)
    try await readMemberDisc(disc, offset: 376)
    let admin = try XCTUnwrap(manager.store.index.accounts.first(where: \.isAdministrator))
    XCTAssertTrue(manager.removeAccount(admin))
    XCTAssertTrue(disc.revoked)
  }

  func testMemberDiscRecoveryDeadlineRevokesOnlyThisPlayback() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let disc = try await DiscAccess.$recoveryWindowForTesting.withValue(.milliseconds(70)) {
      try await playableMemberDisc(manager)
    }
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setHoldLoginResponses(true)
    proxy.resume()
    await stub.waitForLoginRequest()
    for _ in 0..<100 where !disc.revoked { try await Task.sleep(for: .milliseconds(10)) }
    await stub.releaseLoginResponses()
    await proxy.prepare()
    XCTAssertTrue(proxy.isReady, "播放超时不应取消共享续登")
    XCTAssertTrue(disc.revoked)
  }

  func testMemberDiscPlaylistMemoryWaitsForAuthorizationBeforeReplacingChoice() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let disc = try await DiscAccess.$recoveryWindowForTesting.withValue(.milliseconds(150)) {
      try await playableMemberDisc(manager)
    }
    let api = manager.current
    let proxy = try XCTUnwrap(api.adminSessionProxy)
    let choice = DiscEpisodeSelector.Choice(title: disc.main, remember: "episode")
    let damaged = Data([1, 2, 3])
    XCTAssertTrue(api.accountData.setData(damaged, for: .bluRayPlaylists))
    do {
      try await choice.save(using: disc.accessForTesting)
      XCTFail("不能覆盖无法解码的选集记忆")
    } catch { XCTAssertEqual(error as? DiscError, .memory) }
    XCTAssertEqual(api.accountData.data(for: .bluRayPlaylists), damaged)
    XCTAssertTrue(api.accountData.setData(nil, for: .bluRayPlaylists))
    try await choice.save(using: disc.accessForTesting)
    XCTAssertEqual(api.accountData.decoded([String: String].self, for: .bluRayPlaylists)?["episode"]?.lowercased(), "00001.mpls")
    let previous = ["episode": "previous.mpls"]
    XCTAssertTrue(api.accountData.save(previous, for: .bluRayPlaylists))
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setHoldLoginResponses(true)
    proxy.resume()
    await stub.waitForLoginRequest()
    XCTAssertEqual(proxy.discAuthorization, .waiting)
    do {
      try await choice.save(using: disc.accessForTesting)
      XCTFail("管理员续登未完成时不能覆盖已确认的播放列表")
    } catch { XCTAssertEqual(error as? DiscError, .scope) }
    await stub.releaseLoginResponses()
    await proxy.prepare()
    XCTAssertTrue(disc.revoked)
    XCTAssertEqual(api.accountData.decoded([String: String].self, for: .bluRayPlaylists), previous)
  }

  func testMemberDiscWaitsPastFirstFailedRenewalAndReadsWithNewCredential() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let disc = try await playableMemberDisc(manager)
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    proxy.setVerificationTimingForTesting(delays: [0.25], now: Date.init)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 502)
    proxy.resume()
    await proxy.prepare()
    XCTAssertFalse(proxy.isReady)
    XCTAssertTrue(proxy.verificationPendingForTesting)
    XCTAssertFalse(disc.revoked)
    await stub.respond("/login/access-token", json: #"{"access_token":"new-reader","token_type":"bearer","user_id":1,"user_name":"same","super_user":true}"#)
    try await readMemberDisc(disc, offset: 752)
    let attempts = await stub.calls(under: "/login/")
    XCTAssertEqual(attempts.count, 2)
    let token = await stub.header(named: "Authorization", forPath: "/api/v1/storage/download")
    XCTAssertEqual(token, "Bearer new-reader")
    XCTAssertTrue(proxy.isReady)
    XCTAssertFalse(disc.revoked)
  }

  func testMemberDiscEpisodeOnlyReadsExactSourceAndChecksSeriesSidecar() async throws {
    try await checkMemberEpisodeDisc(tvdbOnly: false)
  }

  func testMemberDiscEpisodeUsesKnownTMDBToVetoWhenSeriesOnlyHasTVDB() async throws {
    try await checkMemberEpisodeDisc(tvdbOnly: true)
  }

  func testMemberDiscEpisodeResolvesDifferentMountWithoutRequiringNFO() async throws {
    try await checkMemberEpisodeDisc(tvdbOnly: false, remapped: true)
  }

  private func checkMemberEpisodeDisc(tvdbOnly: Bool, remapped: Bool = false) async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (app, _, connection) = try await memberPlayback(manager)
    let scope = app.serverPoolForTesting.scope
    let suffix = tvdbOnly ? "" : " {tmdb-100}"
    let show = try XCTUnwrap(DiscPath("/data/shows/Example (2016)" + suffix))
    let season = try XCTUnwrap(show.child("Season 04 (2026)"))
    let root = try XCTUnwrap(season.child("DISC1"))
    let other = try XCTUnwrap(season.child("DISC2"))
    let bdmv = try await stubMemberDisc(root)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/shows"}]"#)
    await stub.respond("/storage/list", status: 403)
    let provider = tvdbOnly ? #"{"Tvdb":"321"}"# : #"{"Tmdb":"100"}"#
    await stub.respond("/Users/personal/Items/s1", json:
      #"{"Id":"s1","Name":"Example","Type":"Series","PremiereDate":"2016-04-01","ProviderIds":\#(provider)}"#)
    await stub.respond("/Users/personal/Items/e1", json:
      #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":4,"IndexNumber":6,"ProviderIds":{"Tmdb":"777"}}"#)
    let sourcePath = remapped ? root.value.replacingOccurrences(of: "/data/", with: "/mount/") : root.value
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    await stub.respond("/Items/e1/PlaybackInfo", json:
      #"{"MediaSources":[{"Id":"disc","Name":"DISC1/Bluray","Container":"bluray","Path":"\#(sourcePath)"}]}"#)
    let fresh = try await connection.item(id: "e1", timeout: nil)
    let versions = try await connection.playbackVersions(for: XCTUnwrap(fresh), isPlayback: true)
    let version = try versions.select(.automatic).version
    let context = try XCTUnwrap(EpisodePlaybackContext(
      media: MediaInfo(tmdb_id: 100, tvdb_id: 321, source: "themoviedb", media_id: "100", title: "Example", type: "电视剧"),
      episodeGroup: nil, seasons: [4], libraryItem: MediaServerItemRef(itemID: "s1", server: "Living")))
    let episode = MoviePilotEpisode(TmdbEpisode(id: 777, episodeNumber: 6), season: 4, index: 5)
    let queued = QueuedEpisode(context: context, episode: episode, seasonEpisodes: [episode])
    let item = try await connection.item(id: "s1", timeout: nil)
    XCTAssertEqual(context.verifiesCopy(try XCTUnwrap(item)), true)
    let movie = DiscFileItem(storage: "local", path: show.value + "/movie.nfo", type: "file", name: "movie.nfo", size: 8)
    let cases: [(String?, Bool)] = [
      (nil, true), ("<title>Example</title>", true), ("<tmdbid>100</tmdbid>", true),
      ("<tmdbid>777</tmdbid>", false), ("<imdbid>0</imdbid><tmdbid>999</tmdbid>", false),
      ("<tvdbid>999</tvdbid>", !tvdbOnly), ("<tmdbid>999</tmdbid>", false)
    ]
    for (metadata, shouldRead) in cases {
      let xml = Data("<tvshow>\(metadata ?? "")</tvshow>".utf8)
      let file = DiscFileItem(storage: "local", path: show.value + "/tvshow.nfo", type: "file",
        name: "tvshow.nfo", size: Int64(xml.count))
      try await stub.respondToDiscList(season.value + "/", items: [.directory(root), .directory(other)])
      try await stub.respondToDiscList(show.value + "/", items: [.directory(season), movie] + (metadata == nil ? [] : [file]))
      try await stub.respondToDiscList(file.path, items: [file])
      await stub.respond("/storage/download", data: xml, headers: ["Content-Length": String(xml.count)])
      let start = await stub.discRequests.count
      let before = await stub.calls(under: "/storage/download").count
      // 模拟服务器在打开播放列表时返回 403，身份冲突必须更早停止。
      _ = try? await VerifiedPlaybackTarget.episodeDisc(version, connection: connection, scope: scope,
        queued: tvdbOnly ? queued : nil, host: .player, fromQueue: false)
      let paths = await stub.discRequests.dropFirst(start)
      let downloads = await stub.calls(under: "/storage/download").count
      XCTAssertTrue(paths.contains(show.value + "/"))
      XCTAssertEqual(downloads - before, metadata == nil ? 0 : 1)
      XCTAssertEqual(paths.contains(file.path), metadata != nil)
      XCTAssertEqual(paths.contains { $0.hasPrefix(bdmv.value + "/") && $0 != bdmv.value + "/" }, shouldRead, "metadata=\(metadata ?? "-"), paths=\(paths)")
      XCTAssertFalse(paths.contains { $0.hasPrefix(other.value) || $0 == movie.path || $0 == "/data/shows/" })
    }
    XCTAssertNil(app.discPicker.request)
  }

  func testMemberDiscTitleOnlySidecarAllowsMatchingMount() async throws {
    try await checkMemberMount(disc: "DISC1", conflictingTag: false, titleOnly: true)
  }

  private func checkMemberMount(disc: String, conflictingTag: Bool, exact: Bool = false,
    titleOnly: Bool = false) async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (app, _, connection) = try await memberPlayback(manager)
    let scope = app.serverPoolForTesting.scope
    let movie = #"{"Id":"42","Name":"Film","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#
    let base = exact ? "/data" : "/mount"
    let sources = #"{"MediaSources":[{"Id":"one","Name":"DISC1/Bluray","Container":"bluray","Path":"\#(base)/movies/Film/\#(disc)"}]}"#
    await stub.respond("/Users/personal/Items/42", json: movie)
    await stub.respond("/Items/42/PlaybackInfo", json: sources)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    await stub.respond("/storage/list", status: 403)
    let fresh = try await connection.item(id: "42", timeout: nil)
    let item = try XCTUnwrap(fresh)
    let versions = try await connection.playbackVersions(for: item, isPlayback: true)
    let version = try versions.select(.automatic).version
    let root = try XCTUnwrap(DiscPath("/data/movies/Film/\(disc)"))
    let folder = try await stubMemberDisc(root)
    let parentIDs: [String?] = titleOnly ? ["title"] : (exact ? [nil] : (conflictingTag ? ["42"] : [nil, "99", "42"]))
    for id in parentIDs {
      let start = await stub.discRequests.count
      let xml = titleOnly ? Data("<movie><title>Film</title></movie>".utf8)
        : Data("<movie><uniqueid type=\"tmdb\">\(id ?? "")</uniqueid></movie>".utf8)
      let nfo = DiscFileItem(storage: "local", path: "/data/movies/Film/movie.nfo", type: "file",
        name: "movie.nfo", size: Int64(xml.count))
      try await stub.respondToDiscList("/data/movies/Film/", items: id == nil ? [] : [nfo])
      try await stub.respondToDiscList(nfo.path, items: [nfo])
      await stub.respond("/storage/download", data: xml, headers: ["Content-Length": String(xml.count)])
      let lookup = Task {
        try await VerifiedPlaybackTarget.resolve(version, connection: connection, scope: scope,
          explicit: false, pickerHost: .player, expected: nil)
      }
      for _ in 0..<120 {
        let paths = await stub.discRequests.dropFirst(start)
        if app.discPicker.request != nil || paths.contains(where: { $0.hasPrefix(folder.value + "/") && $0 != folder.value + "/" }) { break }
        try await Task.sleep(for: .milliseconds(5))
      }
      if let request = app.discPicker.request {
        XCTAssertTrue(request.options.isEmpty)
        app.discPicker.finish(request.id, cancelled: true)
      }
      lookup.cancel()
      _ = try? await lookup.value
      let paths = await stub.discRequests.dropFirst(start)
      let readContents = paths.contains { $0.hasPrefix(folder.value + "/") && $0 != folder.value + "/" }
      if exact || titleOnly {
        XCTAssertTrue(paths.contains("/data/movies/Film/"))
        let downloads = await stub.calls(under: "/storage/download")
        XCTAssertEqual(downloads.count, titleOnly ? 1 : 0)
        XCTAssertTrue(readContents, "只有片名也不影响同盘的播放")
        continue
      }
      if conflictingTag {
        let lookups = await stub.calls(under: "/storage/directories")
        XCTAssertFalse(lookups.isEmpty)
        XCTAssertFalse(readContents, "不应代读冲突目录 \(paths)")
        continue
      }
      XCTAssertTrue(paths.contains("/data/movies/Film/"))
      XCTAssertEqual(readContents, id != "99", "id=\(id ?? "-") paths=\(paths)")
      let downloads = await stub.calls(under: "/storage/download")
      XCTAssertEqual(downloads.count, id == nil ? 0 : (id == "99" ? 1 : 2))
    }
  }

  func testMemberDiscMoviePilotSearchUsesServerSeasonAndPreservesDisplayedEpisode() async throws {
    let previous = PlaybackPreferences.moviePilotOnly
    PlaybackPreferences.setMoviePilotOnly(true)
    defer { PlaybackPreferences.setMoviePilotOnly(previous) }
    let manager = launch()
    defer { manager.current.invalidate() }
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let app = PlaybackCoordinator(apiService: manager.current, mediaServerSession: session, isEnabledInSettings: { true })
    defer { app.tearDown() }
    let pool = app.serverPoolForTesting
    let catalog = try await pool.catalog()
    let server = try XCTUnwrap(catalog.playable.first)
    let connection = try await pool.withConnection(to: server) { try XCTUnwrap($0 as? MoviePilotServerConnection) }
    await stub.respond("/mediaserver/detail", json:
      #"{"success":true,"data":{"item_id":"s1","item_type":"Series","title":"Example","tmdb_id":"100"}}"#)
    _ = try await connection.item(id: "s1", timeout: nil)
    await stub.respond("/mediaserver/detail", json:
      #"{"success":true,"data":{"item_id":"e16","item_type":"Episode","series_id":"s1","title":"Episode","tmdb_id":"416","season_number":4,"episode_number":16,"media_sources":[{"id":"disc","container":"bluray","name":"S04E16-E19"}]}}"#)
    let fresh = try await connection.item(id: "e16", timeout: nil)
    let versions = try await connection.playbackVersions(for: XCTUnwrap(fresh), isPlayback: true)
    let version = try versions.select(.automatic).version
    let media = MediaInfo(tmdb_id: 100, title: "Example", type: "电视剧")
    let context = try XCTUnwrap(EpisodePlaybackContext(media: media, episodeGroup: nil, seasons: [1],
      libraryItem: MediaServerItemRef(itemID: "s1", server: server.name)))
    let display = MoviePilotEpisode(TmdbEpisode(id: 416, episodeNumber: 82), season: 1, index: 81)
    let queued = QueuedEpisode(context: context, episode: display, seasonEpisodes: [display])
    let show = try XCTUnwrap(DiscPath("/data/shows/Example {tmdb-100}"))
    let season = try XCTUnwrap(show.child("Season 04"))
    let root = try XCTUnwrap(season.child("S04E16-E19"))
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/shows"}]"#)
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    try await stub.respondToDiscList("/data/shows/", items: [.directory(show)])
    try await stub.respondToDiscList(show.value + "/", items: [.directory(season)])
    try await stub.respondToDiscList(season.value + "/", items: [.directory(root)])
    try await stubPlayableDisc(root)
    do {
      _ = try await VerifiedPlaybackTarget.episodeDisc(version, connection: connection, scope: pool.scope,
        queued: queued, host: .player, fromQueue: false)
      XCTFail("没有路径和整理记录时应等待手动查找")
    } catch is DiscLookupMiss {}
    let before = await stub.discRequests
    XCTAssertTrue(before.isEmpty, "普通播放不能扫描媒体库")
    let lookup = Task {
      try await VerifiedPlaybackTarget.episodeDisc(version, connection: connection, scope: pool.scope,
        queued: queued, host: .player, fromQueue: false, searchLibrary: true)
    }
    defer { lookup.cancel() }
    for _ in 0..<250 where app.discPicker.request == nil { try await Task.sleep(for: .milliseconds(10)) }
    let request = try XCTUnwrap(app.discPicker.request)
    XCTAssertTrue(request.playlist)
    XCTAssertEqual(request.episodeNumber, 82)
    app.discPicker.pick(try XCTUnwrap(request.options.first), for: request.id)
    app.discPicker.finish(request.id)
    let result = try await lookup.value
    let disc = try XCTUnwrap(result)
    XCTAssertNil(disc.program(for: version))
    try await readMemberDisc(disc)
    let paths = await stub.discRequests
    XCTAssertTrue(paths.contains(root.value + "/BDMV/PLAYLIST/"))
  }

  func testMemberDiscManualEpisodeLookupFindsNamedFolderOnlyWhenRequested() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (app, _, connection) = try await memberPlayback(manager)
    let scope = app.serverPoolForTesting.scope
    let show = try XCTUnwrap(DiscPath("/data/shows/Example {tmdb-100}"))
    let season = try XCTUnwrap(show.child("Season 04"))
    let disc = try XCTUnwrap(season.child("S04E06"))
    await stub.respond("/Users/personal/Items/s1", json:
      #"{"Id":"s1","Name":"Example","Type":"Series","ProviderIds":{"Tmdb":"100"}}"#)
    await stub.respond("/Users/personal/Items/e1", json:
      #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":4,"IndexNumber":6,"ProviderIds":{"Tmdb":"777"}}"#)
    await stub.respond("/Items/e1/PlaybackInfo", json:
      #"{"MediaSources":[{"Id":"file","Name":"1080p","Container":"mkv","Protocol":"File"}]}"#)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/shows"}]"#)
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    await stub.respond("/storage/list", status: 403)
    try await stub.respondToDiscList("/data/shows/", items: [.directory(show)])
    try await stub.respondToDiscList(show.value + "/", items: [.directory(season)])
    try await stub.respondToDiscList(season.value + "/", items: [.directory(disc)])
    let folder = try await stubMemberDisc(disc)
    let fresh = try await connection.item(id: "e1", timeout: nil)
    let versions = try await connection.playbackVersions(for: XCTUnwrap(fresh), isPlayback: true)
    let version = try versions.select(.automatic).version
    let normal = try await VerifiedPlaybackTarget.episodeDisc(version, connection: connection, scope: scope,
      queued: nil, host: .player, fromQueue: false)
    XCTAssertNil(normal)
    let before = await stub.discRequests
    XCTAssertTrue(before.isEmpty)
    // 模拟盘内文件列表被拒，验证已找到正确的盘根并尝试打开。
    _ = try? await DiscInteraction.$current.withValue(.silent) {
      try await VerifiedPlaybackTarget.episodeDisc(version, connection: connection, scope: scope,
        queued: nil, host: .player, fromQueue: false, searchLibrary: true)
    }
    let paths = await stub.discRequests
    XCTAssertTrue(paths.contains { $0.hasPrefix(folder.value + "/") && $0 != folder.value + "/" }, "\(paths)")
    XCTAssertNil(app.discPicker.request)
  }

  func testMemberDiscManualSearchThroughMoviePilotRequiresVisibleItemAndDoesNotScanWhenBrowsing() async throws {
    let previous = PlaybackPreferences.moviePilotOnly
    let defaults = UserDefaults.standard
    let key = PlaybackPreferences.discSearchModeKey
    let old = defaults.object(forKey: key)
    defer {
      PlaybackPreferences.setMoviePilotOnly(previous)
      defaults.set(old, forKey: key)
    }
    PlaybackPreferences.setMoviePilotOnly(true)
    defaults.set("automatic", forKey: key)
    let manager = launch()
    try login(manager, id: 1)
    XCTAssertTrue(manager.current.accountData.setMediaServerSelection(.only(["Bedroom"])))
    try login(manager, id: 2)
    let session = await familySession(secondServer: true)
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
    }
    let app = api.sessionScope.playbackCoordinator
    defer { app.cancelResolving() }
    let catalog = try await app.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.playable.first)
    XCTAssertEqual(catalog.readableServerNames, ["Bedroom"])
    XCTAssertEqual(server.access, .moviePilot)
    XCTAssertFalse(api.canReadLocalDisc)
    let media = MediaInfo(tmdb_id: 42, title: "Film", type: "电影")
    let target = PlaybackTarget.serverItem(serverName: server.name, itemID: "42", destination: server.destination)
    XCTAssertNil(DiscSearch(api, media: media, known: nil, serverTarget: nil))
    let search = try XCTUnwrap(DiscSearch(api, media: media, known: nil, serverTarget: target))
    XCTAssertTrue(search.canSearch)
    XCTAssertNil(search.known)
    let shortcuts = try await app.movieDiscDirectories()
    XCTAssertTrue(shortcuts.isEmpty, "借用管理员读盘不能向普通用户公开管理员的媒体库根目录")
    await stub.respond("/mediaserver/detail", status: 404)
    app.findDisc(for: target)
    await app.resolvingTask?.value
    let reads = await stub.calls(under: "/storage/")
    XCTAssertTrue(reads.isEmpty, "本人条目已经失效，不能查找原盘")
    XCTAssertNil(app.discPicker.request)
    app.dismissFailure(try XCTUnwrap(app.failure).id)

    await stub.respond("/mediaserver/detail", json: """
      {"success":true,"data":{"item_id":"42","title":"Film","item_type":"Movie","tmdb_id":"42",
        "media_sources":[{"id":"one","container":"bluray"}]}}
      """)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    let root = try XCTUnwrap(DiscPath("/data/movies/Film"))
    try await stub.respondToDiscList("/data/movies/", items: [.directory(root)])
    _ = try await stubMemberDisc(root)
    let found = try await search.find()
    XCTAssertEqual(found.entries.map(\.root), [root], "普通用户和管理员一样，先列出找到的盘")
    XCTAssertFalse(app.isResolving)
    XCTAssertNil(app.discPicker.request)
    app.findDisc(for: target)
    for _ in 0..<200 where app.discPicker.request == nil && app.failure == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    let request = try XCTUnwrap(app.discPicker.request, "\(String(describing: app.failure))")
    XCTAssertEqual(request.options.count, 1)
    XCTAssertFalse(request.options.contains { $0.detail?.contains("/data") == true })
    let paths = await stub.discRequests
    XCTAssertTrue(paths.contains("/data/movies/"))
    XCTAssertTrue(paths.contains("/data/movies/Film/BDMV/"))
    let detailToken = await stub.header(named: "Authorization", forPath: "/api/v1/mediaserver/detail")
    let discToken = await stub.header(named: "Authorization", forPath: "/api/v1/storage/list")
    XCTAssertEqual(detailToken, "Bearer token-2")
    XCTAssertNotEqual(discToken, detailToken)
    app.discPicker.finish(request.id, cancelled: true)
    await app.resolvingTask?.value
    XCTAssertNil(app.session)
    let manual = try await app.checkMovieDisc(root, for: media)
    var selected = DiscPanelSelection()
    selected.includeFolder(manual, in: search)
    selected.choose(root)
    await stub.respond("/mediaserver/detail", status: 404)
    app.invalidateItemDetails()
    try XCTUnwrap(selected.playback(in: search, hasFile: false, movieFilesUnavailable: true)).start()
    await app.resolvingTask?.value
    XCTAssertNil(app.session, "手动指定目录也必须核实本人媒体库的电影")
    XCTAssertNotNil(app.failure)
    defaults.set("hide", forKey: key)
    XCTAssertNil(DiscSearch(api, media: media, known: nil, serverTarget: target))
  }

  func testMemberDiscLookupUsesOnlyMatchingMountWithoutSharingSetup() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (app, _, connection) = try await memberPlayback(manager)
    let scope = app.serverPoolForTesting.scope
    let movie = #"{"Id":"42","Name":"Film","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#
    let sources = #"{"MediaSources":[{"Id":"one","Name":"DISC1/Bluray","Container":"bluray","Path":"/mount/movies/Film/DISC1"}]}"#
    await stub.respond("/Users/personal/Items/42", json: movie)
    await stub.respond("/Items/42/PlaybackInfo", json: sources)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    await stub.respond("/history/transfer", json: #"{"success":true,"data":{"list":[],"total":0}}"#)
    await stub.respond("/storage/list", status: 403)
    try await stub.respondToDiscList("/unused/", items: [])
    let fresh = try await connection.item(id: "42", timeout: nil)
    let item = try XCTUnwrap(fresh)
    let versions = try await connection.playbackVersions(for: item, isPlayback: true)
    let version = try versions.select(.automatic).version
    XCTAssertFalse(manager.current.canReadLocalDisc)
    do {
      _ = try await VerifiedPlaybackTarget.resolve(version, connection: connection,
        scope: scope, explicit: false, pickerHost: .player, expected: nil)
      XCTFail("已拒绝的目录不能播放")
    } catch let miss as DiscLookupMiss {
      XCTAssertEqual(miss.reason, .incompleteSearch)
    }
    let tried = await stub.discRequests
    XCTAssertTrue(tried.contains("/data/movies/Film/DISC1/"))
    XCTAssertFalse(tried.contains("/data/movies/"), "普通播放不枚举整库 \(tried)")
    let token = await stub.header(named: "Authorization", forPath: "/api/v1/storage/list")
    XCTAssertTrue(["Bearer token-1", "Bearer fresh"].contains(token ?? ""))
    XCTAssertNil(app.discPicker.request)
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/other"}]"#)
    await stub.respond("/history/transfer", json: #"""
      {"success":true,"data":{"list":[{"status":true,"type":"电影","media_source":"themoviedb","media_id":42,
       "dest_storage":"local","dest":"/data/other/Film/DISC2/"}],"total":1}}
      """#)
    let candidate = try XCTUnwrap(DiscPath("/data/other/Film/DISC1"))
    _ = try await stubMemberDisc(candidate)
    try await stub.respondToDiscList("/data/other/Film/", items: [.directory(candidate)])
    let lookup = Task {
      try await VerifiedPlaybackTarget.resolve(version, connection: connection, scope: scope,
        explicit: false, pickerHost: .player, expected: nil)
    }
    defer { lookup.cancel() }
    for _ in 0..<150 where app.discPicker.request == nil { try await Task.sleep(for: .milliseconds(5)) }
    let request = try XCTUnwrap(app.discPicker.request)
    XCTAssertEqual(request.options.count, 1)
    app.discPicker.finish(request.id, cancelled: true)
    _ = try? await lookup.value
    let paths = await stub.discRequests
    XCTAssertTrue(paths.contains(candidate.value + "/"))
    XCTAssertFalse(paths.contains { $0.contains("DISC2") || $0 == "/data/other/" })
  }

  func testMemberUsesAdministratorMappingAndAnyMappedFolderWhateverTheirOwnFileAccess() async throws {
    let viewer = ["discovery": true, "search": true]
    for (permissions, lite) in [(viewer, false), (viewer, true), (viewer.merging(["manage": true]) { $1 }, false)] {
      let manager = launch()
      defer { manager.current.invalidate() }
      let (app, server, connection) = try await memberPlayback(manager, permissions: permissions) { admin in
        // 只有管理员能设映射，目标也可以不在 MP 媒体库目录里。
        XCTAssertTrue(admin.accountData.save(DiscSettings(account: admin.discAccount,
          mappings: [.init(server: "Living", source: "/emby", destination: "/nas/films")]), for: .bluRaySettings))
      }
      let api = manager.current
      if lite { api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite") }
      let ownAccess = permissions["manage"] == true
      XCTAssertEqual(api.canReadLocalDisc, ownAccess)
      XCTAssertTrue(api.canOfferDiscSearch, "读盘用的是管理员也在用的接口，Lite 也有")
      let pool = app.serverPoolForTesting
      await stub.respond("/Users/personal/Items/42", json: #"{"Id":"42","Name":"Film","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#)
      await stub.respond("/Items/42/PlaybackInfo", json:
        #"{"MediaSources":[{"Id":"one","Name":"Film/Bluray","Container":"bluray","Path":"/emby/Film"}]}"#)
      await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
      try await stubPlayableDisc(XCTUnwrap(DiscPath("/nas/films/Film")))
      let item = try await connection.item(id: "42", timeout: nil)
      let versions = try await connection.playbackVersions(for: XCTUnwrap(item), isPlayback: true)
      let result = try await VerifiedPlaybackTarget.resolve(versions.select(.automatic).version, connection: connection,
        scope: pool.scope, explicit: false, pickerHost: .player, expected: nil)
      XCTAssertNotNil(result)
      XCTAssertNil(app.discPicker.request)
      for path in ["/api/v1/storage/list", "/api/v1/storage/download"] {
        let token = await stub.header(named: "Authorization", forPath: path)
        XCTAssertTrue(["Bearer token-1", "Bearer fresh"].contains(token ?? ""), "\(path) \(token ?? "-")")
      }
      // 借用的直连也能记住文件和设首选，按本人的 Emby 用户归属。
      XCTAssertEqual(pool.memoryUser(on: connection), "personal")
      XCTAssertNotNil(pool.playbackMemoryOwner(on: connection, destination: server.destination, since: .now))
      // 管理员移除后，有权限的人退回自己的权限，没有的人不能再读。
      api.adminSessionProxy?.stop(removed: true)
      if ownAccess {
        let usesOwnLogin = try await api.readingDiscs { $0 === api }
        XCTAssertTrue(usesOwnLogin)
      } else {
        do {
          _ = try await api.readingDiscs { _ in true }
          XCTFail("没有可用的读盘账号")
        } catch { XCTAssertEqual(error as? DiscError, .adminLogin("请先在这台 Apple TV 登录同一台 MoviePilot 的管理员账号")) }
      }
    }
  }

  func testMemberReusesFoundMovieDiscOnlyForVisibleItem() async throws {
    let previous = PlaybackPreferences.moviePilotOnly
    let defaults = UserDefaults.standard
    let key = PlaybackPreferences.discSearchModeKey
    let old = defaults.object(forKey: key)
    defer {
      PlaybackPreferences.setMoviePilotOnly(previous)
      defaults.set(old, forKey: key)
    }
    PlaybackPreferences.setMoviePilotOnly(true)
    defaults.set("automatic", forKey: key)
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: session, isEnabledInSettings: { true })
    }
    let app = api.sessionScope.playbackCoordinator
    defer { app.cancelResolving() }
    let catalog = try await app.playbackServerCatalog()
    let server = try XCTUnwrap(catalog.playable.first)
    let media = MediaInfo(tmdb_id: 42, title: "Film", type: "电影")
    let root = try XCTUnwrap(DiscPath("/data/movies/Film"))
    await stub.respond("/storage/directories", json: #"[{"library_storage":"local","library_path":"/data/movies"}]"#)
    await stub.respond("/history/transfer", json: #"""
      {"success":true,"data":{"list":[{"id":1,"status":true,"type":"电影","media_source":"themoviedb","media_id":42,
       "title":"Film","dest_storage":"local","dest":"/data/movies/Film/"}],"total":1}}
      """#)
    try await stub.respondToDiscList("/data/movies/", items: [.directory(root)])
    try await stubPlayableDisc(root)

    await app.loadDiscHints(for: media)
    let historyToken = await stub.header(named: "Authorization", forPath: "/api/v1/history/transfer")
    XCTAssertTrue(["Bearer token-1", "Bearer fresh"].contains(historyToken ?? ""), historyToken ?? "-")
    let browsing = await stub.calls(under: "/storage/")
    XCTAssertTrue(browsing.isEmpty, "浏览时只查整理记录")
    let hinted = try XCTUnwrap(app.cachedDiscs(for: media))
    XCTAssertEqual(hinted.entries.map(\.root), [root])
    let target = PlaybackTarget.serverItem(serverName: server.name, itemID: "42", destination: server.destination)
    XCTAssertNil(DiscSearch(api, media: media, known: hinted, serverTarget: nil), "本人看不到的电影不给入口")
    let search = try XCTUnwrap(DiscSearch(api, media: media, known: hinted, serverTarget: target))
    XCTAssertEqual(search.known?.inventory, hinted)

    let found = try await app.searchDiscs(for: media)
    XCTAssertEqual(found.entries.map(\.root), [root])
    XCTAssertEqual(app.cachedDiscs(for: media)?.entries.map(\.root), [root], "查找结果要留在本人账号里")

    let searched = await stub.calls(under: "/storage/").count
    await stub.respond("/mediaserver/detail", status: 404)
    app.findDisc(for: target, media: media, inventory: found)
    await app.resolvingTask?.value
    app.dismissFailure(try XCTUnwrap(app.failure).id)
    app.play(try XCTUnwrap(found.target()), media: media)
    await app.resolvingTask?.value
    app.dismissFailure(try XCTUnwrap(app.failure).id)
    let refused = await stub.calls(under: "/storage/").count
    XCTAssertEqual(refused, searched, "条目看不到时，不能凭找到的盘直接播放")

    await stub.respond("/mediaserver/detail", json: """
      {"success":true,"data":{"item_id":"42","title":"Film","item_type":"Movie","tmdb_id":"42",
        "media_sources":[{"id":"one","container":"bluray"}]}}
      """)
    app.findDisc(for: target, media: media, inventory: found)
    for _ in 0..<200 where app.discPicker.request == nil && app.failure == nil && app.session == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(app.failure, app.failure?.message ?? "")
    let downloads = await stub.calls(under: "/storage/download")
    XCTAssertFalse(downloads.isEmpty, "看得到的条目直接打开已找到的盘")
    if let request = app.discPicker.request { app.discPicker.finish(request.id, cancelled: true) }
  }

  func testDiscPreparationPausesDelegatedReadsDuringAdminRenewal() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, server, connection) = try await memberPlayback(manager, secondServer: true)
    let pool = coordinator.serverPoolForTesting
    let other = try XCTUnwrap(pool.currentServer(named: server.name == "Living" ? "Bedroom" : "Living"))
    XCTAssertEqual(other.access, .embyDirect)
    let second = try await pool.withConnection(to: other) { try XCTUnwrap($0 as? EmbyServerConnection) }
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    let authorization = try XCTUnwrap(connection.delegatedAuthorization)
    try await authorization.duringDiscPreparation {
      await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
      await stub.setHoldLoginResponses(true)
      proxy.resume()
      await stub.waitForLoginRequest()
      XCTAssertFalse(authorization.permitsNewPlayback)
      XCTAssertThrowsError(try connection.validateForReading())
      XCTAssertThrowsError(try second.validateForReading())
      await stub.releaseLoginResponses()
      await proxy.prepare()
      XCTAssertTrue(proxy.isReady)
      try connection.validateForReading()
      XCTAssertEqual(pool.currentServer(named: server.name), server)
      XCTAssertEqual(pool.currentServer(named: other.name), other)
      try second.validateForReading()
    }
    try connection.validateForReading()
    await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":false}"#)
    proxy.resume()
    await proxy.prepare()
    XCTAssertThrowsError(try connection.validateForReading())
  }

  func testRemovingAdministratorInvalidatesMovieDiscAction() async throws {
    let manager = launch()
    let admin = try login(manager, id: 1)
    try login(manager, id: 2)
    let member = manager.current
    defer { member.invalidate() }
    let removed = expectation(description: "重算蓝光查找入口")
    let offered = withObservationTracking {
      member.canOfferDiscSearch
    } onChange: { removed.fulfill() }
    XCTAssertTrue(offered)
    XCTAssertTrue(manager.removeAccount(admin))
    await fulfillment(of: [removed], timeout: 1)
    XCTAssertFalse(member.canOfferDiscSearch)
  }

  func testPlaybackPreparationDuringAdminRenewalOnlyRetriesSameDestination() async throws {
    for replaced in [false, true] {
      let manager = launch()
      try login(manager, id: 1)
      try login(manager, id: 2)
      let session = await familySession()
      let api = manager.current
      let coordinator = PlaybackCoordinator(apiService: api, mediaServerSession: session, isEnabledInSettings: { true })
      defer { api.invalidate(); coordinator.tearDown() }
      let pool = coordinator.serverPoolForTesting
      let catalog = try await pool.catalog()
      let server = try XCTUnwrap(catalog.playable.first)
      XCTAssertEqual(server.access, .embyDirect)
      await stub.respond("/Users/personal/Items/42", json: #"{"Id":"42","Type":"Movie","Name":"原片"}"#)
      await stub.respond("/mediaserver/detail", json: """
        {"success":true,"data":{"item_id":"42","title":"原片","item_type":"Movie","media_sources":[{"id":"v42"}]}}
        """)
      await stub.respond("/mediaserver/stream-info", json: """
        {"success":true,"data":{"item_id":"42","server":"Living","media_source_id":"v42",
         "content_url":"http://internal/api/v1/mediaserver/stream?server=Living&itemid=42&media_source_id=v42"}}
        """)
      await stub.holdNext("/Users/personal/Items/42")
      coordinator.play(.serverItem(serverName: server.name, itemID: "42", destination: server.destination))
      let task = try XCTUnwrap(coordinator.resolvingTask)
      await stub.waitForRequest(path: "/api/v1/Users/personal/Items/42")
      let proxy = try XCTUnwrap(api.adminSessionProxy)
      await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
      proxy.resume()
      await proxy.prepare()
      XCTAssertTrue(proxy.isReady)
      if replaced {
        await stub.respond("/mediaserver/clients", json: #"[{"name":"Living","type":"jellyfin"}]"#)
        _ = try await pool.catalog(forceRefresh: true)
      }
      await stub.resumeHeld()
      await task.value
      let reads = await stub.calls(under: "/mediaserver/detail")
      let streams = await stub.calls(under: "/mediaserver/stream-info")
      XCTAssertEqual(reads.count, replaced ? 0 : 1)
      XCTAssertEqual(streams.count, replaced ? 0 : 1)
      if replaced {
        XCTAssertNil(coordinator.session)
        XCTAssertNotNil(coordinator.failure)
      } else {
        XCTAssertNil(coordinator.failure)
        XCTAssertEqual(coordinator.session?.item.id, "42")
      }
    }
  }

  func testAdminDemotionDuringProgressReadPreventsSubsequentWrite() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (_, _, connection) = try await memberPlayback(manager)
    let playing = connection.forPlayback()
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    let stream = movieStream(.independent(sessionID: "ongoing", capabilities: .all))
    let path = "/Users/personal/Items/42"
    await stub.holdNext(path, method: "GET")
    let save = Task { await playing.saveProgress(stream, progress: watchPosition(120)) }
    await stub.waitForRequest(path: "/api/v1" + path)
    await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":false}"#)
    proxy.resume()
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .signInRequired)
    await stub.resumeHeld()
    await save.value
    let calls = await stub.calls(under: path)
    XCTAssertEqual(calls, ["GET /api/v1" + path])
  }

  func testDelegatedEpisodeSwitchAfterKeyRotationKeepsManualMarkWaitingForRetry() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2, name: "viewer")
    let transport = await familySession()
    let api = manager.current
    let coordinator = PlaybackCoordinator(apiService: api, mediaServerSession: transport, isEnabledInSettings: { true })
    defer { coordinator.tearDown(); api.invalidate() }
    let catalog = try await coordinator.playbackServerCatalog()
    let target = try XCTUnwrap(catalog.playableServer(named: "Living"))
    XCTAssertEqual(target.access, .embyDirect)
    for number in 1...2 {
      await stub.respond("/Users/personal/Items/e\(number)", json:
        #"{"Id":"e\#(number)","Type":"Episode","ParentIndexNumber":1,"IndexNumber":\#(number),"UserData":{"Played":false}}"#)
      await stub.respond("/Items/e\(number)/PlaybackInfo", json:
        #"{"PlaySessionId":"ps\#(number)","MediaSources":[{"Id":"v\#(number)","Container":"mkv","Protocol":"File","RunTimeTicks":36000000000}]}"#)
    }
    await stub.respond("/Sessions/Playing")
    await stub.respond("/Sessions/Playing/Stopped")
    coordinator.play(.serverItem(serverName: target.name, itemID: "e1", destination: target.destination))
    await coordinator.resolvingTask?.value
    let session = try XCTUnwrap(coordinator.session, coordinator.failure?.message ?? "未能起播")
    let original = session.connection
    XCTAssertEqual(original.delegatedAuthorization?.destination, target.destination)
    let config = #"{"host":"\#(server)/api/v1","apikey":"rotated","username":"Admin"}"#
    await stub.respond("/system/setting/MediaServers",
      json: #"{"data":{"value":[{"name":"Living","type":"emby","enabled":true,"config":\#(config)}]}}"#)
    let refreshed = try await coordinator.playbackServerCatalog(forceRefresh: true)
    XCTAssertEqual(refreshed.playableServer(named: target.name)?.destination, target.destination)
    coordinator.switchItem(.item("e2", sourceID: nil, position: 0, episode: nil), in: session) { _ in }
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.id, "e2")
    XCTAssertNotEqual(session.connection.cacheIdentity, original.cacheIdentity)
    XCTAssertEqual(session.connection.delegatedAuthorization?.destination, target.destination)
    XCTAssertEqual(session.connection.reportingIdentity, original.reportingIdentity)
    session.itemDidLoadForTesting()
    session.handle(.positionConfirmed(60, isPlaying: true), generation: session.makePlayer().generation)
    let reporter = coordinator.reporterForTesting
    await reporter.waitForQueued()
    let path = "/Users/personal/Items/e2/UserData"
    await stub.respond(path, status: URLError.Code.cannotConnectToHost.rawValue)
    await stub.holdNext(path)
    coordinator.endSession(session)
    await stub.waitForRequest(path: "/api/v1" + path)
    await stub.respond(path)
    await stub.resumeHeld(holdingNext: path)
    await stub.waitForRequest(path: "/api/v1" + path, count: 2)
    XCTAssertTrue(reporter.hasReports(for: target.destination))
    XCTAssertThrowsError(try coordinator.beginWatchMark(.unknown, on: target.destination))
    await stub.resumeHeld()
    await coordinator.waitForReports(beforeMarking: target.destination)
    XCTAssertFalse(reporter.hasReports(for: target.destination))
    let mark = try coordinator.beginWatchMark(.unknown, on: target.destination)
    coordinator.finishWatchMark(mark)
    let writes = await stub.calls(under: path)
    XCTAssertEqual(writes.count, 2)
  }

  func testDirectProgressSurvivesAdminRenewalButStopsOnDemotion() async throws {
    let manager = launch()
    defer { manager.current.invalidate() }
    let (coordinator, server, connection) = try await memberPlayback(manager)
    let playing = connection.forPlayback()
    let pool = coordinator.serverPoolForTesting
    let stream = movieStream(.independent(sessionID: "only-session", capabilities: .all))
    await stub.respond("/Sessions/Playing/Progress")
    try await playing.report(.progress(.pause), for: stream, position: .clock(50), isPaused: true, tracks: .init())
    await playing.saveProgress(stream, progress: watchPosition(50))
    let initialWrites = await stub.calls(under: "/Users/personal/Items/42/UserData")
    let initialEvents = await stub.calls(under: "/Sessions/Playing")
    XCTAssertEqual(initialWrites.count, 1)
    XCTAssertEqual(initialEvents.count, 1)
    let proxy = try XCTUnwrap(manager.current.adminSessionProxy)
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.setHoldLoginResponses(true)
    proxy.resume()
    await stub.waitForLoginRequest()
    XCTAssertEqual(proxy.status, .unavailable)
    let duringRenewal = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(duringRenewal.playable.first?.access, .moviePilot)
    XCTAssertEqual(duringRenewal.playable.first?.destination, server.destination)
    XCTAssertThrowsError(try connection.validateForReading())
    await playing.saveProgress(stream, progress: watchPosition(100))
    await stub.releaseLoginResponses()
    await proxy.prepare()
    let logins = await stub.calls(under: "/login/")
    XCTAssertEqual(logins.count, 1)
    XCTAssertTrue(proxy.isReady)
    let restored = try await pool.catalog()
    XCTAssertEqual(restored.playable.first?.access, .embyDirect)
    await playing.saveProgress(stream, progress: watchPosition(175))
    await playing.finish(PlaybackEnd(stream: stream, positionSeconds: 192, progress: watchPosition(192), tracks: .init()))
    let finalWrites = await stub.calls(under: "/Users/personal/Items/42/UserData")
    let finalEvents = await stub.calls(under: "/Sessions/Playing")
    XCTAssertEqual(finalWrites.count, initialWrites.count + 3)
    XCTAssertEqual(finalEvents.count, initialEvents.count + 1)

    await stub.respond("/user/current", json: #"{"id":1,"name":"same","is_superuser":false}"#)
    proxy.resume()
    await proxy.prepare()
    XCTAssertEqual(proxy.status, .signInRequired)
    await playing.saveProgress(stream, progress: watchPosition(210))
    let afterDemotion = await stub.calls(under: "/Users/personal/Items/42/UserData")
    XCTAssertEqual(afterDemotion.count, finalWrites.count)
  }

  func testMoviePilotConnectionStaysThroughPlaybackAndFinalProgressBeforeDirectAccess() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    defer { api.invalidate() }
    api.makePlaybackCoordinatorForTesting = { PlaybackCoordinator(apiService: $0, mediaServerSession: session) }
    let coordinator = api.sessionScope.playbackCoordinator
    let pool = coordinator.serverPoolForTesting
    let reporter = coordinator.reporterForTesting
    await stub.holdNext("/system/setting/MediaServers")
    await stub.respond("/mediaserver/progress", json: #"{"success":true,"data":{"reported":true}}"#)
    let catalog = try await pool.catalog(waitForConnections: false)
    let mp = try XCTUnwrap(catalog.playable.first)
    XCTAssertEqual(mp.access, .moviePilot)
    await stub.waitForRequest(path: "/api/v1/system/setting/MediaServers")
    let connection = try await pool.withConnection(to: mp) { try XCTUnwrap($0 as? MoviePilotServerConnection) }
    let status = await pool.scope.personalBindingStatus(for: mp)
    XCTAssertEqual(status, .bound)
    let info = try JSONDecoder().decode(MoviePilotStreamInfo.self,
      from: Data(#"{"item_id":"42","content_url":"/file","progress_sync_mode":"session","play_session_id":"only-session"}"#.utf8))
    let reports = MoviePilotServerConnection.ProgressReports(client: connection.client, info: info, version: movieVersion)
    let stream = movieStream(.withProgress(reports))
    var notices: [String] = []
    let observer = reports.progressNotices.compactMap { $0 }.sink { value in notices.append(value) }
    await connection.saveProgress(stream, progress: watchPosition(43), tracks: .init())
    let before = await stub.calls(under: "/mediaserver/progress")
    XCTAssertEqual(before.count, 1)
    pool.activeConnection = { connection }
    await stub.resumeHeld()
    let duringPlayback = try await pool.catalog()
    XCTAssertEqual(duringPlayback.playable.first, mp)
    XCTAssertNoThrow(try connection.validateForReading())
    await connection.saveProgress(stream, progress: watchPosition(60), tracks: .init())
    let ending = PlaybackEnd(stream: stream, positionSeconds: 85, progress: watchPosition(85), tracks: .init())
    await stub.holdNext("/mediaserver/progress")
    // 前一条上报尚未完成，播放器已经退出，停止上报还在排队。
    let (gate, release) = AsyncStream.makeStream(of: Void.self)
    defer { release.finish() }
    let other = PlaybackReportingIdentity(server: connection.reportingIdentity.server, userID: "other")
    reporter.enqueue(.start, for: .init(identity: other, itemID: "other")) {
      for await _ in gate { break }
    }
    pool.activeConnection = nil
    reporter.enqueue(.finish, for: .file("42", on: connection), reports: stream.reporting) {
      await connection.finish(ending)
    }
    let queued = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(queued.playable.first, mp)
    release.finish()
    await stub.waitForRequest(path: "/api/v1/mediaserver/progress", count: 3)
    let writing = try await pool.catalog(forceRefresh: true)
    XCTAssertEqual(writing.playable.first, mp)
    let settings = SystemViewModel(apiService: api)
    let options = Task { await settings.loadMediaServerOptions() }
    try await waitFor { settings.waitingForPlaybackFinish }
    XCTAssertFalse(settings.selectMediaServers(.disabled))
    await stub.resumeHeld()
    await reporter.waitForQueued()
    await options.value
    XCTAssertFalse(settings.waitingForPlaybackFinish)
    let after = await stub.calls(under: "/mediaserver/progress")
    XCTAssertEqual(after.count, 3)
    XCTAssertTrue(notices.isEmpty, "\(notices)")
    observer.cancel()

    let updated = try await pool.catalog()
    let direct = try XCTUnwrap(updated.playable.first)
    XCTAssertEqual(direct.destination, mp.destination)
    XCTAssertEqual(direct.access, .embyDirect)
    XCTAssertThrowsError(try connection.validateForReading())
    XCTAssertTrue(settings.selectMediaServers(.disabled))
  }

  func testHomePollingReusesServerListAndChecksDirectConnectionOnItsOwnSchedule() async throws {
    let manager = launch()
    try login(manager, id: 1)
    try login(manager, id: 2)
    let session = await familySession()
    let api = manager.current
    defer { api.invalidate() }
    var now = Date()
    api.makePlaybackCoordinatorForTesting = { PlaybackCoordinator(apiService: $0, mediaServerSession: session, now: { now }) }
    await stub.respond("/mediaserver/latest", json: "[]")
    await stub.respond("/mediaserver/playing", json: "[]")
    let home = HomeViewModel(apiService: api)
    let pool = api.sessionScope.playbackCoordinator.serverPoolForTesting
    for _ in 0..<4 {
      await SessionOperation.$isBackground.withValue(true) { await home.refreshData(includeContinueWatching: false) }
      let current = try await pool.catalog()
      XCTAssertEqual(current.playable.first?.access, .embyDirect)
      now.addTimeInterval(10)
    }
    let lists = await stub.calls(under: "/mediaserver/clients")
    XCTAssertEqual(lists.count, 1)
    let latestReads = await stub.calls(under: "/mediaserver/latest")
    XCTAssertEqual(latestReads.count, 4)
    for path in ["/system/setting/MediaServers", "/mediaserver/account-bindings", "/System/Info/Public", "/Users"] {
      let calls = await stub.calls(under: path)
      XCTAssertEqual(calls.count, 1, path)
    }

    now.addTimeInterval(PlaybackServerPool.connectionTTL - 40)
    await home.refreshData(includeContinueWatching: false)
    _ = try await pool.catalog()
    let probes = await stub.calls(under: "/System/Info/Public")
    XCTAssertEqual(probes.count, 2)
  }
}
