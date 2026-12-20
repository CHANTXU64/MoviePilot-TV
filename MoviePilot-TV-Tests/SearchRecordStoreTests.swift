import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SearchRecordStoreTests: XCTestCase {
  private var defaults: UserDefaults!
  private var suiteName: String!
  private var temporaryFile: URL!

  override func setUp() async throws {
    try await super.setUp()
    suiteName = "SearchRecordStoreTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
    temporaryFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("SearchSuggestions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temporaryFile, withIntermediateDirectories: true)
  }

  override func tearDown() async throws {
    defaults.removePersistentDomain(forName: suiteName)
    try? FileManager.default.removeItem(at: temporaryFile)
    try await super.tearDown()
  }

  // MARK: - 最近搜索

  func testRecentSearchesKeepFiveAndMoveDuplicatesToFront() {
    let store = SearchHistoryStore(defaults: defaults)
    for term in ["一", "二", "三", "四", "五", "六"] {
      store.record(term, accountKey: "server|user:1")
    }

    XCTAssertEqual(store.terms(for: "server|user:1"), ["六", "五", "四", "三", "二"])

    store.record("四", accountKey: "server|user:1")
    XCTAssertEqual(
      store.terms(for: "server|user:1"), ["四", "六", "五", "三", "二"],
      "重复的词要移到最前，而不是再存一条")
    XCTAssertEqual(store.terms(for: "server|user:1").count, 5)
  }

  func testRecentSearchesTrimAndIgnoreDuplicatesByCase() {
    let store = SearchHistoryStore(defaults: defaults)
    store.record("  Hamilton  ", accountKey: "p")
    XCTAssertEqual(store.terms(for: "p"), ["Hamilton"], "记录前必须去掉首尾空白")

    store.record("hamilton", accountKey: "p")
    XCTAssertEqual(store.terms(for: "p"), ["hamilton"], "大小写不同也算同一个词")
  }

  func testRecentSearchesAreSeparatedByProfileAndIgnoreMissingProfile() {
    let store = SearchHistoryStore(defaults: defaults)
    store.record("甲", accountKey: "a")
    store.record("乙", accountKey: "b")
    store.record("丙", accountKey: nil)

    XCTAssertEqual(store.terms(for: "a"), ["甲"])
    XCTAssertEqual(store.terms(for: "b"), ["乙"])
    XCTAssertEqual(store.terms(for: nil), [], "账号未确定时不记录也不显示")
  }

  func testClearingRecentSearchesEmptiesOnlyThatProfile() {
    let store = SearchHistoryStore(defaults: defaults)
    store.record("甲", accountKey: "a")
    store.record("乙", accountKey: "b")

    store.clear(accountKey: "a")

    XCTAssertEqual(store.terms(for: "a"), [])
    XCTAssertEqual(store.terms(for: "b"), ["乙"], "清除只影响当前账号")
  }

  func testRecentSearchesSurviveARestart() {
    SearchHistoryStore(defaults: defaults).record("持久", accountKey: "a")
    XCTAssertEqual(
      SearchHistoryStore(defaults: defaults).terms(for: "a"), ["持久"],
      "最近搜索要能在重启后读到")
  }

  // MARK: - 搜索补全

  func testSuggestionsPreferPrefixMatchesThenMostRecent() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")
    store.record(["流浪地球", "地球往事", "流浪者"], accountKey: "p")

    let suggestions = store.suggestions(for: "地球", accountKey: "p")
    XCTAssertEqual(
      suggestions, ["地球往事", "流浪地球"],
      "开头匹配排在包含匹配前面")

    store.record(["流浪地球"], accountKey: "p")
    XCTAssertEqual(
      store.suggestions(for: "流浪", accountKey: "p"),
      ["流浪地球", "流浪者"],
      "同一档内按最近一次出现时间从新到旧排")
  }

  func testSuggestionsDeduplicateByCaseAndKeepLatestSpelling() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")
    store.record(["Hamilton"], accountKey: "p")
    store.record(["HAMILTON"], accountKey: "p")

    XCTAssertEqual(store.suggestions(for: "ham", accountKey: "p"), ["HAMILTON"])
    XCTAssertEqual(
      store.suggestions(for: "HAM", accountKey: "p"), ["HAMILTON"],
      "匹配不分大小写")
  }

  func testSuggestionsAreSeparatedByProfileAndIgnoreMissingProfile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["甲片"], accountKey: "a")
    store.record(["乙片"], accountKey: "b")
    store.record(["匿名"], accountKey: nil)

    XCTAssertEqual(store.suggestions(for: "片", accountKey: "a"), ["甲片"])
    XCTAssertEqual(store.suggestions(for: "片", accountKey: "b"), ["乙片"])
    XCTAssertEqual(store.suggestions(for: "匿", accountKey: nil), [])
  }

  func testSuggestionsAreEmptyWithoutAQuery() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")
    store.record(["流浪地球"], accountKey: "p")
    XCTAssertEqual(store.suggestions(for: "   ", accountKey: "p"), [])
  }

  func testSuggestionsEvictLeastRecentlySeenBeyondCapacity() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")

    var names: [String] = []
    for index in 0..<(SuggestionTier.discovery.capacity + 5) {
      names.append("作品\(index)")
    }
    store.record(names, accountKey: "p")

    // 使用足够大的 limit，核实这一档独立遵守容量。
    XCTAssertEqual(
      store.suggestions(
        for: "作品", accountKey: "p", limit: SuggestionTier.discovery.capacity + 100
      ).count,
      SuggestionTier.discovery.capacity
    )

    // 重新出现一次的名字必须被保住，哪怕它原本是最早被淘汰的候选。
    store.record(["作品0"], accountKey: "p")
    XCTAssertEqual(store.suggestions(for: "作品", accountKey: "p").first, "作品0")
  }

  func testSuggestionsSurviveARestart() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")
    store.record(["流浪地球"], accountKey: "p")
    await store.persistNow()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "p")
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"],
      "补全名字要能在重启后读到")
  }

  private let server = "https://session-refresh-tests.local"

  private func makeManager() async -> SessionManager {
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    let keychain = TestKeychain()
    keychain.canWrite = true
    let store = SessionStore(defaults: defaults, keychain: keychain)
    return SessionManager(
      store: store, sessionConfiguration: configuration, searchSuggestionURL: temporaryFile)
  }

  func testAutomaticCollectionIsSkippedWhileOwnershipIsPending() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let account = try XCTUnwrap(scope.searchAccount)
    let store = manager.accountData.searchSuggestions
    await store.prepare(accountKey: account.key)
    scope.collectSearchNames(["原账号有的"])
    await store.persistNow()

    manager.rejectCredential(from: manager.current)
    XCTAssertTrue(manager.session.ownership.pending)
    scope.collectSearchNames(["待核对时读到的"])
    scope.recordSearch("主动搜索")
    XCTAssertEqual(scope.recentSearches, ["主动搜索"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("原账号"), ["原账号有的"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("待核对"), [])

    await store.persistNow()
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare(accountKey: account.key)
    XCTAssertEqual(reopened.suggestions(for: "原账号", accountKey: account.key), ["原账号有的"])
    XCTAssertEqual(reopened.suggestions(for: "待核对", accountKey: account.key), [])
  }

  func testFailedRenewalAndReconnectionKeepAccountCompletions() async throws {
    let manager = await makeManager()
    let stub = SessionRefreshURLProtocol.stub
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let service = manager.current
    service.authenticationRetryDelaysForTesting = []
    let scope = service.accountData
    let key = try XCTUnwrap(scope.searchAccount?.key)
    let store = manager.accountData.searchSuggestions
    await store.prepare(accountKey: key)
    scope.collectSearchNames(["已有片名"])
    scope.recordSearch("已有搜索")
    await store.persistNow()
    let file = try XCTUnwrap(store.fileURL(for: key))
    let saved = try Data(contentsOf: file)

    manager.rejectCredential(from: service)
    for code in [URLError.Code.notConnectedToInternet, .timedOut] {
      await stub.setLoginTransportError(code)
      do {
        _ = try await manager.reloginStoredSession()
        XCTFail("离线换票不应成功")
      } catch APIError.networkError(let error) {
        XCTAssertEqual((error as? URLError)?.code, code)
      }
      XCTAssertEqual(manager.current.accountData.searchAccount?.key, key)
      XCTAssertEqual(scope.suggestionSnapshot.matches("已有"), ["已有片名"])
      XCTAssertEqual(scope.recentSearches, ["已有搜索"])
      XCTAssertEqual(try Data(contentsOf: file), saved)
    }

    await stub.setLoginTransportError(nil)
    _ = try await manager.reloginStoredSession()
    let restored = manager.current.accountData
    XCTAssertEqual(restored.searchAccount?.key, key)
    await store.prepare(accountKey: key)
    XCTAssertEqual(restored.suggestionSnapshot.matches("已有"), ["已有片名"])
    XCTAssertEqual(restored.recentSearches, ["已有搜索"])
    XCTAssertEqual(try Data(contentsOf: file), saved)
    let reopened = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await reopened.prepare(accountKey: key)
    XCTAssertEqual(reopened.suggestions(for: "已有", accountKey: key), ["已有片名"])
  }

  func testForcedReauthenticationSavesPendingNamesAndDoesNotClearTheAccount() async throws {
    let manager = await makeManager()
    let stub = SessionRefreshURLProtocol.stub
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let key = try XCTUnwrap(scope.searchAccount?.key)
    let store = manager.accountData.searchSuggestions
    await store.prepare(accountKey: key)
    scope.collectSearchNames(["尚未写盘的电影"])
    scope.recordSearch("最近的搜索")
    await stub.setLoginFailure(statusCode: 401)
    _ = try? await manager.reloginStoredSession()
    XCTAssertEqual(manager.loginDraft?.reason, .credentialsRejected)
    XCTAssertNil(manager.current.accountData.searchAccount)
    try await store.waitForReleaseInTests(key)

    await stub.setLoginFailure(statusCode: nil)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let restored = manager.current.accountData
    XCTAssertEqual(restored.searchAccount?.key, key)
    await store.prepare(accountKey: key)
    XCTAssertEqual(restored.suggestionSnapshot.matches("尚未"), ["尚未写盘的电影"])
    XCTAssertEqual(restored.recentSearches, ["最近的搜索"])
  }

  func testAutomaticCollectionDefaultFollowsSessionOwnership() async throws {
    let manager = await makeManager()
    let scope = manager.current.accountData
    XCTAssertNil(scope.searchAccount)
    scope.collectSearchNames(["未登录"])
    XCTAssertFalse(scope.hasSearchSuggestions)
    let stub = SessionRefreshURLProtocol.stub
    await stub.respond("/widget/context", status: 503)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let current = manager.current
    let legacyKey = try XCTUnwrap(current.profileKey)
    let store = manager.accountData
    await store.searchSuggestions.prepare(accountKey: legacyKey)
    store.searchHistory.record("旧记录", accountKey: legacyKey)
    store.searchSuggestions.record(["旧片"], accountKey: legacyKey)
    XCTAssertNil(current.accountData.searchAccount)
    XCTAssertEqual(current.accountData.recentSearches, [])
    XCTAssertFalse(current.accountData.hasSearchSuggestions)
    current.accountData.collectSearchNames(["未确认"])
    current.accountData.recordSearch("新记录")
    let cleared = await current.accountData.clearSearchRecords()
    XCTAssertFalse(cleared)
    XCTAssertEqual(store.searchHistory.terms(for: legacyKey), ["旧记录"])
    XCTAssertEqual(store.searchSuggestions.suggestions(for: "未确认", accountKey: legacyKey), [])
    XCTAssertEqual(store.searchSuggestions.suggestions(for: "旧", accountKey: legacyKey), ["旧片"])
  }

  func testFailureToClearSuggestionsIsReportedToSettingsAndAccountRemoval() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let account = try XCTUnwrap(scope.searchAccount)
    let partitionFile = try XCTUnwrap(manager.accountData.searchSuggestions.fileURL(for: account.key))
    // 用同名目录模拟实际删除失败，损坏的 JSON 文件本身可以被删除。
    try FileManager.default.createDirectory(at: partitionFile, withIntermediateDirectories: true)
    let reopened = await makeManager()
    _ = try await reopened.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(reopened.current.accountData.searchAccount, account)
    let cleared = await reopened.current.accountData.clearSearchRecords()
    XCTAssertFalse(cleared)
    do {
      try await reopened.clearAccountData(account)
      XCTFail("补全库未能清除时，不能把移除账号判为全部完成")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileWriteUnknown)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: partitionFile.path))
  }

  func testOwnerReplacementAtSameProfileIsolatesAllSearchRecords() async throws {
    let manager = await makeManager()
    let stub = SessionRefreshURLProtocol.stub
    let a = String(repeating: "a", count: 32)
    let b = String(repeating: "b", count: 32)
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(a)"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    await stub.respond("/user/current", json: #"{"id":1,"name":"test-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let first = manager.current
    let account = try XCTUnwrap(first.accountData.searchAccount)
    XCTAssertEqual(account.owner, .verified(a))
    let storage = manager.accountData
    await storage.searchSuggestions.prepare(accountKey: account.key)
    first.accountData.collectSearchNames(["独有片名"])
    first.accountData.recordSearch("甲的词")
    await storage.searchSuggestions.persistNow()
    let original = SearchViewModel(apiService: first)
    original.searchType = .resource
    original.query = "独有"
    await original.waitForSuggestions()
    XCTAssertEqual(original.suggestions, ["独有片名"])
    // 保证这行在切换完成前一直排队，不依赖登录请求的耗时。
    let gate = AsyncStream<Void>.makeStream()
    storage.searchSuggestions.collectRelated(accountKey: account.key) {
      for await _ in gate.stream {}
    }
    first.accountData.relatedMediaCollector()([MediaInfo(source: "douban", title: "独有关联电影")])

    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(b)"}}"#)
    await first.refreshCurrentUserForStartup()
    gate.continuation.finish()
    XCTAssertFalse(first.isValid)
    let second = manager.current
    XCTAssertEqual(second.profileKey, account.profileKey)
    XCTAssertEqual(second.session.account?.owner, .verified(b))
    let model = SearchViewModel(apiService: second)
    model.searchType = .resource
    model.query = "独有"
    await model.waitForSuggestions()
    XCTAssertEqual(model.suggestions, [])
    XCTAssertEqual(second.accountData.recentSearches, [])
    XCTAssertNil(first.accountData.searchAccount)
    await storage.searchSuggestions.persistNow()
    let previous = SearchSuggestionStore(storageURL: temporaryFile)
    await previous.prepare(accountKey: account.key)
    XCTAssertEqual(previous.suggestions(for: "独有", accountKey: account.key), ["独有片名"])
    first.accountData.recordSearch("迟到")
    first.accountData.collectSearchNames(["迟到"])
    let staleClear = await first.accountData.clearSearchRecords()
    XCTAssertFalse(staleClear)
    XCTAssertEqual(storage.searchHistory.terms(for: account.key), ["甲的词"])
    XCTAssertEqual(storage.searchSuggestions.suggestions(for: "迟到", accountKey: account.key), [])

    second.accountData.collectSearchNames(["乙片"])
    second.accountData.recordSearch("乙的词")
    try await manager.clearAccountData(account)
    XCTAssertEqual(second.accountData.recentSearches, ["乙的词"])
    await storage.searchSuggestions.prepare(accountKey: second.session.account?.key)
    XCTAssertEqual(second.accountData.suggestionSnapshot.matches("乙"), ["乙片"])
    await storage.searchSuggestions.persistNow()
    XCTAssertEqual(storage.searchHistory.terms(for: account.key), [])
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare(accountKey: account.key)
    await reopened.prepare(accountKey: second.accountData.searchAccount?.key)
    XCTAssertFalse(reopened.hasRecords(accountKey: account.key))
    XCTAssertTrue(reopened.hasRecords(accountKey: second.session.account?.key))
  }

  func testLogoutWithoutStableIDDoesNotClearPreviousLogin() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let key = try XCTUnwrap(manager.current.accountData.searchAccount?.key)
    let store = manager.accountData
    await store.searchSuggestions.prepare(accountKey: key)
    manager.current.accountData.recordSearch("甲的记录")
    manager.current.accountData.collectSearchNames(["甲片"])
    manager.requireReauthentication(reason: .credentialsRejected)
    let stub = SessionRefreshURLProtocol.stub
    await stub.respond("/login/access-token", json: #"{"access_token":"different","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true},"user_name":"b","avatar":null}"#)
    await stub.respond("/user/current", status: 503)
    _ = try await manager.login(username: "b", password: "secret", serverURL: server)
    XCTAssertNil(manager.current.profileKey)
    XCTAssertEqual(manager.session.currentUser?.user_name, "b")
    manager.logout()
    await store.searchSuggestions.persistNow()
    XCTAssertEqual(store.searchHistory.terms(for: key), ["甲的记录"])
    // 原账号已退出内存，重新打开磁盘分区核实登录切换没有误删它。
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: key)
    XCTAssertEqual(disk.suggestions(for: "甲", accountKey: key), ["甲片"])
  }

  func testLogoutClearsTheExitingAccount() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let key = try XCTUnwrap(manager.current.accountData.searchAccount?.key)
    let store = manager.accountData
    await store.searchSuggestions.prepare(accountKey: key)
    manager.current.accountData.recordSearch("甲的记录")
    manager.current.accountData.collectSearchNames(["甲片"])
    await store.searchSuggestions.persistNow()
    manager.logout()
    XCTAssertEqual(store.searchHistory.terms(for: key), [])
    XCTAssertFalse(store.searchSuggestions.hasRecords(accountKey: key))
    XCTAssertEqual(store.searchSuggestions.suggestions(for: "甲", accountKey: key), [])
    await store.searchSuggestions.prepare(accountKey: key)
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare(accountKey: key)
    XCTAssertFalse(reopened.hasRecords(accountKey: key))
  }

  func testRelaunchBeforeLogoutWriteCleansOnlyMarkedAccount() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["甲片"], accountKey: "a")
    store.record(["乙片"], accountKey: "b")
    await store.persistNow()
    store.markForLogoutDeletion(accountKey: "a")

    let restarted = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await restarted.prepare(accountKey: "a")
    await restarted.prepare(accountKey: "b")
    XCTAssertFalse(restarted.hasRecords(accountKey: "a"))
    XCTAssertEqual(restarted.suggestions(for: "乙", accountKey: "b"), ["乙片"])
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: "a")
    await disk.prepare(accountKey: "b")
    XCTAssertFalse(disk.hasRecords(accountKey: "a"))
    XCTAssertTrue(disk.hasRecords(accountKey: "b"))
    restarted.record(["甲的新片"], accountKey: "a")
    await restarted.persistNow()
    let next = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await next.prepare(accountKey: "a")
    await next.prepare(accountKey: "b")
    XCTAssertEqual(next.suggestions(for: "甲", accountKey: "a"), ["甲的新片"])
  }

  func testFailedLogoutWriteHidesSuggestionsOnReloginAndRetriesOnLaunch() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let key = try XCTUnwrap(manager.current.accountData.searchAccount?.key)
    let store = manager.accountData.searchSuggestions
    await store.prepare(accountKey: key)
    manager.current.accountData.collectSearchNames(["甲片"])
    await store.persistNow()
    XCTAssertEqual(manager.current.accountData.suggestionSnapshot.matches("甲"), ["甲片"])
    let partitionFile = try XCTUnwrap(store.fileURL(for: key))
    let original = try Data(contentsOf: partitionFile)
    try FileManager.default.removeItem(at: partitionFile)
    try FileManager.default.createDirectory(at: partitionFile, withIntermediateDirectories: true)
    manager.logout()
    await store.prepare(accountKey: key)
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(manager.current.accountData.searchAccount?.key, key)
    XCTAssertEqual(manager.current.accountData.suggestionSnapshot.matches("甲"), [])
    await store.waitForPendingWrites()

    try FileManager.default.removeItem(at: partitionFile)
    try original.write(to: partitionFile)
    let restarted = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await restarted.prepare(accountKey: key)
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: key)
    XCTAssertFalse(disk.hasRecords(accountKey: key))
  }

  func testLogoutBeforeLoadingDropsUnwrittenNamesWithoutCreatingFile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    store.record(["甲片"], accountKey: "a")
    XCTAssertEqual(store.pendingNameCount(accountKey: "a"), 1)
    store.markForLogoutDeletion(accountKey: "a")
    XCTAssertEqual(store.pendingNameCount(accountKey: "a"), 0)
    await store.prepare(accountKey: "a")
    XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: temporaryFile.path), [])
    store.record(["新片"], accountKey: "a")
    XCTAssertEqual(store.suggestions(for: "片", accountKey: "a"), ["新片"])
    await store.persistNow()
  }

  func testReloginResumesFailedLogoutDeletionWithoutOpeningSearch() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let store = manager.accountData.searchSuggestions
    await store.prepare(accountKey: manager.current.accountData.searchAccount?.key)
    await store.prepare(accountKey: "other")
    manager.current.accountData.collectSearchNames(["旧片"])
    store.record(["乙片"], accountKey: "other")
    await store.persistNow()
    let partitionFile = try XCTUnwrap(store.fileURL(for: XCTUnwrap(manager.current.accountData.searchAccount?.key)))
    let original = try Data(contentsOf: partitionFile)
    try FileManager.default.removeItem(at: partitionFile)
    try FileManager.default.createDirectory(at: partitionFile, withIntermediateDirectories: true)
    manager.logout()
    await store.prepare(accountKey: nil)
    await store.waitForPendingWrites()
    try FileManager.default.removeItem(at: partitionFile)
    try original.write(to: partitionFile)

    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let deadline = Date().addingTimeInterval(2)
    while !scope.hasSearchSuggestions, Date() < deadline {
      try await Task.sleep(for: .milliseconds(5))
      scope.collectSearchNames(["新片"])
    }
    XCTAssertEqual(scope.suggestionSnapshot.matches("片"), ["新片"])
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: scope.searchAccount?.key)
    await disk.prepare(accountKey: "other")
    XCTAssertFalse(disk.hasRecords(accountKey: scope.searchAccount?.key))
    XCTAssertEqual(disk.suggestions(for: "片", accountKey: "other"), ["乙片"])
    await store.persistNow()
  }

  func testSettingsClearExcludesDuplicateClicksAndCanRetryAfterFailure() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let model = SystemViewModel(apiService: manager.current)
    let scope = manager.current.accountData
    await manager.accountData.searchSuggestions.prepare(accountKey: scope.searchAccount?.key)
    scope.collectSearchNames(["之前的电影"])
    await manager.accountData.searchSuggestions.persistNow()
    let partitionFile = try XCTUnwrap(manager.accountData.searchSuggestions.fileURL(for: XCTUnwrap(scope.searchAccount?.key)))
    try FileManager.default.removeItem(at: partitionFile)
    try FileManager.default.createDirectory(at: partitionFile, withIntermediateDirectories: true)

    let clearing = try XCTUnwrap(model.startClearingSearchRecords())
    XCTAssertTrue(model.isClearingSearchRecords)
    XCTAssertNil(model.startClearingSearchRecords())
    let success = await clearing.value
    XCTAssertFalse(success)
    XCTAssertFalse(model.isClearingSearchRecords)
    XCTAssertTrue(scope.hasSearchSuggestions)
    try FileManager.default.removeItem(at: partitionFile)
    let retry = try XCTUnwrap(model.startClearingSearchRecords())
    let retried = await retry.value
    XCTAssertTrue(retried)
    XCTAssertFalse(model.isClearingSearchRecords)
    XCTAssertFalse(scope.hasSearchSuggestions)
    manager.logout()
    XCTAssertNil(model.startClearingSearchRecords())
  }

  func testRecordBeforePrepareIsNotLost() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    // 还没读完盘就收到名字：读完后要并入，不能用空库覆盖。
    store.record(["流浪地球"], accountKey: "p")
    await store.prepare(accountKey: "p")

    XCTAssertEqual(store.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"])
  }

  func testClearingSuggestionsEmptiesThatProfile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["甲片"], accountKey: "a")
    store.record(["乙片"], accountKey: "b")

    await store.clear(accountKey: "a")

    XCTAssertEqual(store.suggestions(for: "片", accountKey: "a"), [])
    XCTAssertEqual(store.suggestions(for: "片", accountKey: "b"), ["乙片"])
  }

  /// 清除一个没有记录的账号，不能把别的账号排着的写盘一起取消掉。
  func testClearingEmptyProfileKeepsOtherProfilesPendingFlush() async throws {
    let store = SearchSuggestionStore(
      storageURL: temporaryFile, flushDelayNanoseconds: 100_000_000)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["乙片"], accountKey: "b")
    await store.clear(accountKey: "a")

    try await Task.sleep(nanoseconds: 400_000_000)
    await store.waitForPendingWrites()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "a")
    await reopened.prepare(accountKey: "b")
    XCTAssertEqual(reopened.suggestions(for: "乙", accountKey: "b"), ["乙片"])
  }

  /// 单纯读盘不重写文件；读盘前收下的名字合并后也要守住上限。
  func testPrepareWithoutPendingNamesDoesNotRewriteAndPendingNamesAreTrimmed() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare(accountKey: "p")
    writer.record(["流浪地球"], accountKey: "p")
    await writer.persistNow()

    let reader = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reader.prepare(accountKey: "p")
    let partitionFile = try XCTUnwrap(reader.fileURL(for: "p"))
    try FileManager.default.removeItem(at: partitionFile)
    try await Task.sleep(nanoseconds: 100_000_000)
    await reader.waitForPendingWrites()
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: partitionFile.path), "读盘后没有新名字不该写盘")

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    let names = (0..<(SuggestionTier.discovery.capacity + 5)).map { "作品\($0)" }
    store.record(names, accountKey: "q")
    await store.prepare(accountKey: "q")
    XCTAssertEqual(
      store.suggestions(
        for: "作品", accountKey: "q", limit: SuggestionTier.discovery.capacity + 100
      ).count,
      SuggestionTier.discovery.capacity)
  }

  /// 设置页按它显示「有补全记录」：清空后这个账号必须变回没有，别的账号不受影响。
  func testHasRecordsFollowsRecordAndClear() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertFalse(store.hasRecords(accountKey: "a"))
    store.record(["甲片"], accountKey: "a")
    XCTAssertTrue(store.hasRecords(accountKey: "a"), "还没读盘时先收下的名字也算")

    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["乙片"], accountKey: "b")
    await store.clear(accountKey: "a")

    XCTAssertFalse(store.hasRecords(accountKey: "a"))
    XCTAssertTrue(store.hasRecords(accountKey: "b"))
    XCTAssertFalse(store.hasRecords(accountKey: nil))
  }

  func testRepeatedBatchRetriesPendingWriteAfterStorageRecovers() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "a")
    let file = try XCTUnwrap(store.fileURL(for: "a"))
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    store.record(["星际旅行"], accountKey: "a")
    await store.persistNow()
    try FileManager.default.removeItem(at: file)
    // 本次名称完全相同，仍应通过正常延迟写盘补上失败的那次，不能依赖强制保存。
    store.record(["星际旅行"], accountKey: "a")
    let deadline = ContinuousClock.now + .seconds(2)
    while !FileManager.default.fileExists(atPath: file.path), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare(accountKey: "a")
    XCTAssertEqual(reopened.suggestions(for: "星际", accountKey: "a"), ["星际旅行"])
  }

  func testLeavingDuringDetailCompletionSavesAndReleasesOldPartition() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile)
    store.activate("a")
    await store.prepare(accountKey: "a")
    let finish = try XCTUnwrap(store.beginDetailLoad(accountKey: "a"))
    store.record(["甲的电影"], accountKey: "a")
    store.activate(nil)
    // 让离场回调排在 release 之后，与它另行排队的写盘交错。
    await Task { @MainActor in finish() }.value
    try await store.waitForReleaseInTests("a")
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: "a")
    XCTAssertEqual(disk.suggestions(for: "甲", accountKey: "a"), ["甲的电影"])
  }

  func testQuickReturnResumesPendingSaveWithoutAnotherCollection() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 50_000_000)
    store.activate("a")
    await store.prepare(accountKey: "a")
    store.record(["待保存片名"], accountKey: "a")
    store.activate("b")
    store.activate("a")
    try await Task.sleep(for: .milliseconds(300))
    await store.waitForPendingWrites()
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: "a")
    XCTAssertEqual(disk.suggestions(for: "待保", accountKey: "a"), ["待保存片名"])
  }

  func testQuickReturnDoesNotInheritOldDetailWork() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 50_000_000)
    store.activate("a")
    await store.prepare(accountKey: "a")
    let finishOld = try XCTUnwrap(store.beginDetailLoad(accountKey: "a"))
    store.record(["甲的旧片"], accountKey: "a")
    store.collectRelated(accountKey: "a") { XCTFail("切换前排队的关联行不应继续运行") }
    store.activate("b")
    store.activate("a")
    let finishNew = try XCTUnwrap(store.beginDetailLoad(accountKey: "a"))
    store.record(["甲的新片"], accountKey: "a")
    try await Task.sleep(for: .milliseconds(150))
    let before = SearchSuggestionStore(storageURL: temporaryFile)
    await before.prepare(accountKey: "a")
    XCTAssertTrue(before.suggestions(for: "甲的新", accountKey: "a").isEmpty)
    finishNew()
    // 旧详情可能比新详情更晚离场；新一轮保存不应受它阻塞。
    try await Task.sleep(for: .milliseconds(500))
    await store.waitForPendingWrites()
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: "a")
    XCTAssertEqual(disk.suggestions(for: "甲", accountKey: "a"), ["甲的新片", "甲的旧片"])
    finishOld()
    XCTAssertTrue(store.hasRecords(accountKey: "a"))
  }

  func testSwitchingAwayAfterFailedWriteReleasesMemoryAndPreservesLastFile() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 60_000_000_000)
    store.activate("a")
    await store.prepare(accountKey: "a")
    store.record(["原有片名"], accountKey: "a")
    await store.persistNow()
    let file = try XCTUnwrap(store.fileURL(for: "a"))
    let backup = temporaryFile.appendingPathComponent("backup")
    try FileManager.default.moveItem(at: file, to: backup)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    let finish = try XCTUnwrap(store.beginDetailLoad(accountKey: "a"))
    store.record(["新片名"], accountKey: "a")
    store.activate("b")
    await Task { @MainActor in finish() }.value
    await store.prepare(accountKey: "b")
    try await store.waitForReleaseInTests("a")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: backup, to: file)
    store.activate("a")
    await store.prepare(accountKey: "a")
    XCTAssertEqual(store.suggestions(for: "片名", accountKey: "a"), ["原有片名"])
  }

  func testClearingBeforePrepareStillDeletesStoredRecords() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare(accountKey: "p")
    writer.record(["流浪地球"], accountKey: "p")
    await writer.persistNow()

    // 新实例模拟「这次启动还没读过盘」。
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.clear(accountKey: "p")
    XCTAssertEqual(store.diskReadAttempts, 0, "单独清除不需要解码整份补全库")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "p")
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", accountKey: "p"), [],
      "没读过盘就清空，也必须在盘上真的删掉，否则下次进搜索页又被读回来")
  }

  /// 同时清除两个账号：两次都得真的删掉，不能各拿一份旧快照写回、互相把对方带回来。
  func testConcurrentClearsDoNotResurrectEachOther() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["甲片"], accountKey: "a")
    store.record(["乙片"], accountKey: "b")
    await store.persistNow()

    async let clearedA = store.clear(accountKey: "a")
    async let clearedB = store.clear(accountKey: "b")
    let results = await (clearedA, clearedB)

    XCTAssertTrue(results.0, "第一次清除要确认落盘")
    XCTAssertTrue(results.1, "第二次清除要确认落盘")
    XCTAssertEqual(store.suggestions(for: "甲", accountKey: "a"), [], "内存里不能留下 a")
    XCTAssertEqual(store.suggestions(for: "乙", accountKey: "b"), [], "内存里不能留下 b")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "a")
    await reopened.prepare(accountKey: "b")
    XCTAssertEqual(reopened.suggestions(for: "甲", accountKey: "a"), [], "盘上不能留下 a")
    XCTAssertEqual(reopened.suggestions(for: "乙", accountKey: "b"), [], "盘上不能留下 b")
  }

  /// 清除 A 期间别的账号刚收进新名字：不能拿写盘前那份快照把内存整份盖回去。
  func testClearDoesNotDropRecordsAddedWhileWriting() async throws {
    let store = SearchSuggestionStore(
      storageURL: temporaryFile, flushDelayNanoseconds: 0, writeDelayNanoseconds: 200_000_000)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["甲片"], accountKey: "a")
    await store.persistNow()

    let clearTask = Task { await store.clear(accountKey: "a") }
    // 让清空走到写盘那一步（被 writeDelay 卡住），再把另一个账号的新名字塞进来。
    try await Task.sleep(nanoseconds: 50_000_000)
    store.record(["乙片"], accountKey: "b")

    let cleared = await clearTask.value
    XCTAssertTrue(cleared)
    XCTAssertEqual(store.suggestions(for: "甲", accountKey: "a"), [], "目标账号要清掉")
    XCTAssertEqual(
      store.suggestions(for: "乙", accountKey: "b"), ["乙片"],
      "写盘期间新增的其他账号记录不能被写盘前的快照盖掉")
  }

  /// 排队的普通写盘不能把刚清掉的账号写回盘上。
  ///
  /// 普通写盘如果入队时就取快照，清除还在路上时取到的那份仍然含 A；
  /// 轮到它执行时清除早已完成，它再把旧快照写下去，重启就会读到 A。
  func testQueuedFlushDoesNotRestoreTheClearedProfileOnDisk() async throws {
    let store = SearchSuggestionStore(
      storageURL: temporaryFile, flushDelayNanoseconds: 0, writeDelayNanoseconds: 150_000_000)
    await store.prepare(accountKey: "a")
    await store.prepare(accountKey: "b")
    store.record(["甲片"], accountKey: "a")
    await store.persistNow()

    let clearTask = Task { await store.clear(accountKey: "a") }
    // 让清除走进写盘（被 writeDelay 卡住），此时再排一次普通写盘。
    try await Task.sleep(nanoseconds: 30_000_000)
    store.record(["丙片"], accountKey: "c")
    let cleared = await clearTask.value
    XCTAssertTrue(cleared)
    await store.waitForPendingWrites()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "a")
    await reopened.prepare(accountKey: "c")
    XCTAssertEqual(
      reopened.suggestions(for: "甲", accountKey: "a"), [],
      "重启后不能又读回已经清除的账号")
    XCTAssertEqual(reopened.suggestions(for: "丙", accountKey: "c"), ["丙片"])
  }

  /// 读失败期间收集的名字也要去重、守上限，不能无限堆积。
  func testPendingNamesAreBoundedWhileStoreIsUnreadable() async throws {
    let partitionFile = try XCTUnwrap(SearchSuggestionStore(storageURL: temporaryFile).fileURL(for: "p"))
    try Data("not-json".utf8).write(to: partitionFile)

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")
    XCTAssertFalse(store.hasRecords(accountKey: "p"))
    XCTAssertEqual(store.diskReadAttempts, 1, "第一次读盘失败")

    let names = (0..<(SuggestionTier.discovery.capacity + 20)).map { "作品\($0)" }
    store.record(names, accountKey: "p")
    store.record(names, accountKey: "p")  // 重复收集同一批
    for index in 0..<3 { store.record(["作品额外\(index)"], accountKey: "p") }

    XCTAssertEqual(store.diskReadAttempts, 1, "读失败后不能每收集一批就重读坏文件")
    XCTAssertEqual(
      store.pendingNameCount(accountKey: "p"), SuggestionTier.discovery.capacity,
      "待处理记录也要守每账号上限，重复名字只算一份")

    // 文件修好后重新读盘：并入内存的记录同样守住上限。
    try FileManager.default.removeItem(at: partitionFile)
    await store.prepare(accountKey: "p")
    let suggestions = store.suggestions(
      for: "作品", accountKey: "p", limit: SuggestionTier.discovery.capacity + 100)
    XCTAssertEqual(
      suggestions.count, SuggestionTier.discovery.capacity,
      "读失败期间收集的名字也不能突破每账号上限")
  }

  func testUnreadableStoreIsNotOverwrittenBeforeExplicitClearAndCanRecover() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    let file = try XCTUnwrap(store.fileURL(for: "a"))
    try Data("not-json".utf8).write(to: file)
    await store.prepare(accountKey: "a")
    store.record(["清除前"], accountKey: "a")
    await store.persistNow()
    XCTAssertEqual(try Data(contentsOf: file), Data("not-json".utf8))

    let cleared = await store.clear(accountKey: "a")
    XCTAssertTrue(cleared)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    store.record(["清除后"], accountKey: "a")
    XCTAssertEqual(store.suggestions(for: "清除", accountKey: "a"), ["清除后"])
    await store.persistNow()
    let reader = SearchSuggestionStore(storageURL: temporaryFile)
    await reader.prepare(accountKey: "a")
    XCTAssertEqual(reader.suggestions(for: "清除", accountKey: "a"), ["清除后"])
  }

  func testPendingLogoutCanDeleteCorruptPartitionWithoutReadingItOrTouchingAnotherAccount() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    let file = try XCTUnwrap(writer.fileURL(for: "a"))
    try Data("not-json".utf8).write(to: file)
    writer.record(["乙片"], accountKey: "b")
    await writer.persistNow()
    writer.markForLogoutDeletion(accountKey: "a")
    let reader = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await reader.prepare(accountKey: "b")
    XCTAssertEqual(reader.diskReadAttempts, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertEqual(reader.suggestions(for: "乙", accountKey: "b"), ["乙片"])
    await reader.prepare(accountKey: "a")
    reader.record(["新片"], accountKey: "a")
    XCTAssertEqual(reader.suggestions(for: "新", accountKey: "a"), ["新片"])
    await reader.persistNow()
  }

  /// 写盘失败时不能把内存里的记录先删掉，否则再点一次清除也无从重试。
  func testClearKeepsRecordsWhenWriteFailsSoRetryWorks() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("SearchSuggestions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("SearchSuggestions.json")

    let store = SearchSuggestionStore(storageURL: url, flushDelayNanoseconds: 0)
    await store.prepare(accountKey: "p")
    store.record(["流浪地球"], accountKey: "p")
    await store.persistNow()
    XCTAssertEqual(store.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"])

    // 让写盘必然失败：把目录换成同名普通文件，下面再也写不出文件。
    try FileManager.default.removeItem(at: directory)
    try Data("blocked".utf8).write(to: directory)

    let firstAttempt = await store.clear(accountKey: "p")
    XCTAssertFalse(firstAttempt, "写盘失败不能当成已清除")
    XCTAssertEqual(
      store.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"],
      "写盘失败时要保留内存记录，否则再点一次也没有东西可删")

    let secondAttempt = await store.clear(accountKey: "p")
    XCTAssertFalse(
      secondAttempt, "第二次仍要真的尝试写盘，不能因为内存已空就直接返回成功")

    // 恢复可写后重试成功，重启也读不回旧名字。
    try FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let thirdAttempt = await store.clear(accountKey: "p")
    XCTAssertTrue(thirdAttempt)
    XCTAssertEqual(store.suggestions(for: "流浪", accountKey: "p"), [])

    let reopened = SearchSuggestionStore(storageURL: url, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "p")
    XCTAssertEqual(reopened.suggestions(for: "流浪", accountKey: "p"), [])
  }

  /// 没读过盘时清空一个账号，不能把盘上其他账号的记录一起覆盖掉。
  func testClearingBeforePrepareKeepsOtherProfilesOnDisk() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare(accountKey: "a")
    await writer.prepare(accountKey: "b")
    writer.record(["甲片"], accountKey: "a")
    writer.record(["乙片"], accountKey: "b")
    await writer.persistNow()

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    // 只缓冲了 a 的记录、还没读盘，此时清空 a。
    store.record(["丙片"], accountKey: "a")
    await store.clear(accountKey: "a")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "a")
    await reopened.prepare(accountKey: "b")
    XCTAssertEqual(reopened.suggestions(for: "甲", accountKey: "a"), [])
    XCTAssertEqual(reopened.suggestions(for: "丙", accountKey: "a"), [])
    XCTAssertEqual(
      reopened.suggestions(for: "乙", accountKey: "b"), ["乙片"],
      "清空一个账号不得动到盘上其他账号的记录")
  }

  /// 浏览页面时收集到的名字，即使没进过搜索页，也要在收集后就落下。
  func testNamesRecordedBeforePrepareArePersisted() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    store.record(["流浪地球"], accountKey: "p")
    // record 会自己排一次读盘，读完后并入；这里等它真的写盘。
    await store.persistNow()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare(accountKey: "p")
    XCTAssertEqual(reopened.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"])
  }

  func testTierOrderingPromotionAndScopeSurviveDisk() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile)
    func add(_ values: [String], _ tier: SuggestionTier) {
      store.collect(values.compactMap { SuggestionName($0) }, tier: tier, accountKey: "p")
    }
    add(["星际四", "星际五", "星际六", "星际七"], .related)
    add(["星际三"], .popular)
    add(["星际二"], .discovery)
    add(["星际一"], .personal)
    add(["星际四"], .personal)
    add(["星际一"], .related)
    await store.persistNow()
    let reader = SearchSuggestionStore(storageURL: temporaryFile)
    await reader.prepare(accountKey: "p")
    XCTAssertEqual(reader.suggestions(for: "星", accountKey: "p"), ["星际四", "星际一", "星际二", "星际三"])
    XCTAssertEqual(reader.suggestions(for: "星际", accountKey: "p"),
                   ["星际四", "星际一", "星际二", "星际三", "星际五", "星际六"])
    XCTAssertEqual(reader.suggestions(for: "星际一", accountKey: "p"), [])
    XCTAssertEqual(reader.suggestions(for: "星际七", accountKey: "p"), [])
    XCTAssertTrue(reader.suggestions(for: "际七", accountKey: "p").contains("星际七"))
  }

  func testRepeatedBatchSkipsOnlyIfOrderTierAndNamesAreCurrent() throws {
    var index = SearchSuggestionIndex()
    let movie = try XCTUnwrap(SuggestionName("星际旅行"))
    let actor = try XCTUnwrap(SuggestionName("星际旅行", person: true))
    let alias = try XCTUnwrap(SuggestionName("星际旅行", aliases: ["星際迷航"]))
    let other = try XCTUnwrap(SuggestionName("星际穿越"))
    XCTAssertTrue(index.add([movie, other, actor], tier: .discovery))
    XCTAssertFalse(index.add([movie, other, actor], tier: .discovery))
    XCTAssertTrue(index.add([other], tier: .personal))
    XCTAssertFalse(index.add([movie, other, actor, movie], tier: .discovery))
    XCTAssertTrue(index.add([alias], tier: .discovery))
    XCTAssertFalse(index.add([movie, other, actor], tier: .discovery))
    XCTAssertEqual(index.snapshot.matches("星際"), ["星際迷航"])
    XCTAssertTrue(index.add([actor, movie], tier: .discovery))
    XCTAssertTrue(index.add([movie], tier: .personal))
    XCTAssertFalse(index.add([movie], tier: .personal))
    XCTAssertEqual(index.snapshot.matches("星际", people: false), ["星际旅行", "星际穿越"])
  }

  func testShortRelatedQuotaPrefersPrefixesAndPreservesUnicodeMatches() {
    var index = SearchSuggestionIndex()
    let names = ["旧银河", "新银河", "银河列车", "Cafe\u{301} Noir"]
    index.add(names.compactMap { SuggestionName($0) }, tier: .related)
    XCTAssertEqual(index.snapshot.matches("银河"), ["银河列车", "旧银河"])
    XCTAssertEqual(index.snapshot.matches("Café"), ["Café Noir"])
  }

  func testDetailOpeningWaitsForSlowRelatedRowBeforeAutomaticWrite() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let service = manager.current
    let scope = service.accountData
    let store = scope.store.searchSuggestions
    let key = try XCTUnwrap(scope.searchAccount?.key)
    let file = try XCTUnwrap(store.fileURL(for: key))
    await store.prepare(accountKey: key)
    let measure = ProcessInfo.processInfo.environment["MEASURE_SEARCH_JSON"] == "1"
    XCTAssertEqual(store.flushDelayNanoseconds, 30_000_000_000)
    // 日常回归缩短计时，性能复测用真实静默期。
    if !measure { store.flushDelayNanoseconds = 200_000_000 }
    let quietPeriod = Duration.nanoseconds(store.flushDelayNanoseconds)
    let stub = SessionRefreshURLProtocol.stub
    await stub.respond("/tmdb/credits/221/movie", json: #"[{"id":1,"name":"热门演员","popularity":30}]"#)
    await stub.respond("/tmdb/recommend/221/movie", json:
      #"[{"tmdb_id":222,"title":"推荐电影","source":"themoviedb","popularity":80}]"#)
    let path = "/tmdb/similar/221/movie"
    await stub.respond(path, json:
      #"[{"tmdb_id":223,"title":"相似电影","source":"themoviedb","popularity":80}]"#)
    await stub.holdNext(path)
    let item = MediaInfo(tmdb_id: 221, source: "themoviedb", title: "当前电影", type: "movie")
    let model = MediaDetailViewModel(detail: item, apiService: service)
    defer { model.cancelForPop() }
    scope.collectSearchNames(["上一页的片名"])
    model.applyFullDetail(item)
    XCTAssertEqual(scope.suggestionSnapshot.matches("当前"), ["当前电影"])
    await stub.waitForRequest(path: "/api/v1" + path)
    try await Task.sleep(for: .seconds(measure ? 5 : 1))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    let start = ContinuousClock.now
    await stub.resumeHeld()
    let deadline = start + quietPeriod + .seconds(4)
    while !FileManager.default.fileExists(atPath: file.path), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
    }
    await store.waitForPendingWrites()
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    if measure { print("JSON_PERF detail_flush_after_last_response=\(start.duration(to: .now))") }
    XCTAssertGreaterThanOrEqual(start.duration(to: .now), quietPeriod)
    // 原子替换会改变文件编号。再等一个静默窗口，检查没有第二次写入。
    func fileNumber() throws -> NSNumber {
      let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
      return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
    }
    let first = try fileNumber()
    try await Task.sleep(for: quietPeriod + .milliseconds(100))
    await store.waitForPendingWrites()
    XCTAssertEqual(try fileNumber(), first)
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: key)
    for title in ["上一页的片名", "当前电影", "热门演员", "推荐电影", "相似电影"] {
      XCTAssertEqual(disk.suggestions(for: String(title.prefix(2)), accountKey: key), [title])
    }
  }

  func testNestedDetailLoadsHoldPendingFlushAndAllowExplicitClear() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 40_000_000)
    await store.prepare(accountKey: "a")
    let file = try XCTUnwrap(store.fileURL(for: "a"))
    store.record(["首页片名"], accountKey: "a")
    let finishFirst = try XCTUnwrap(store.beginDetailLoad(accountKey: "a"))
    let finishSecond = try XCTUnwrap(store.beginDetailLoad(accountKey: "a"))
    finishFirst()
    store.record(["第二页片名"], accountKey: "a")
    try await Task.sleep(for: .milliseconds(120))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    let cleared = await store.clear(accountKey: "a")
    XCTAssertTrue(cleared)
    store.record(["新片名"], accountKey: "a")
    finishSecond()
    let deadline = ContinuousClock.now + .seconds(2)
    while !FileManager.default.fileExists(atPath: file.path), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    await store.waitForPendingWrites()
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: "a")
    XCTAssertEqual(disk.suggestions(for: "片名", accountKey: "a"), ["新片名"])
  }

  func testDeferredRelatedNamesRespectClearAndPendingOwnership() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let store = scope.store.searchSuggestions
    await store.prepare(accountKey: scope.searchAccount?.key)
    let collect = scope.relatedMediaCollector()
    collect([MediaInfo(source: "douban", title: "片名清除前")])
    let cleared = await scope.clearSearchRecords()
    XCTAssertTrue(cleared)
    await store.persistNow()
    XCTAssertTrue(scope.suggestionSnapshot.matches("片名").isEmpty)
    scope.collectSearchNames(["片名清除后"])
    collect([MediaInfo(source: "douban", title: "片名待确认")])
    manager.rejectCredential(from: manager.current)
    await store.persistNow()
    XCTAssertEqual(scope.suggestionSnapshot.matches("片名"), ["片名清除后"])
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: scope.searchAccount?.key)
    XCTAssertEqual(disk.suggestions(for: "片名", accountKey: scope.searchAccount?.key), ["片名清除后"])
  }

  func testDetailBatchKeepsThePopularGuestAndLimitsRelatedRows() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let store = scope.store.searchSuggestions
    await store.prepare(accountKey: scope.searchAccount?.key)
    let cast = try (0..<300).map { i in
      let json = #"{"id":\#(i),"name":"演员第\#(i)","also_known_as":["Actor \#(i)","别名第\#(i)"],"popularity":\#(i == 299 ? 100 : 1)}"#
      return try JSONDecoder().decode(Person.self, from: Data(json.utf8))
    }
    let related = (0..<30).map { MediaInfo(source: "themoviedb", title: "推荐电影\($0)", popularity: 70) }
    let similar = (0..<30).map { MediaInfo(source: "themoviedb", title: "相似电影\($0)", popularity: 3) }
    let measure = ProcessInfo.processInfo.environment["MEASURE_SEARCH_JSON"] == "1"
    var times: [Double] = []
    for _ in 0..<(measure ? 10 : 1) {
      let people = RelatedSuggestions(scope: scope, people: true)
      let recommend = scope.relatedMediaCollector()
      let other = scope.relatedMediaCollector()
      let start = ContinuousClock.now
      people.collectPersons(cast, source: "themoviedb")
      scope.collectSearchNames(["主片名"], tier: .personal)
      recommend(related)
      other(similar)
      let elapsed = start.duration(to: .now).components
      times.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
    }
    if measure { print("JSON_PERF detail_callback_ms=\(times.sorted())") }
    XCTAssertEqual(scope.suggestionSnapshot.matches("主片"), ["主片名"])
    XCTAssertTrue(scope.suggestionSnapshot.matches("演").isEmpty)
    await store.persistNow()
    XCTAssertEqual(scope.suggestionSnapshot.matches("演"), ["演员第299"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("推荐电影").count, 8)
    XCTAssertEqual(scope.suggestionSnapshot.matches("相似电影").count, 3)
  }

  func testRelatedRowsUsePopularityAndKeepSourceOrderAcrossPages() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    await scope.store.searchSuggestions.prepare(accountKey: scope.searchAccount?.key)
    let collect = scope.relatedMediaCollector()
    collect((0..<12).map { MediaInfo(source: "douban", title: "剧集第\($0)") })
    collect([MediaInfo(source: "douban", title: "剧集第12")])
    await scope.store.searchSuggestions.persistNow()
    XCTAssertEqual(scope.suggestionSnapshot.matches("剧"), (0..<5).map { "剧集第\($0)" })
    XCTAssertEqual(scope.suggestionSnapshot.matches("剧集第"), (0..<8).map { "剧集第\($0)" })
    let people = try (0..<10).map { i in
      let json = #"{"id":\#(i),"source":"themoviedb","name":"演员第\#(i)","popularity":\#(i == 9 ? 50 : 1)}"#
      return try JSONDecoder().decode(Person.self, from: Data(json.utf8))
    }
    RelatedSuggestions(scope: scope, people: true).collectPersons(people)
    await scope.store.searchSuggestions.persistNow()
    XCTAssertEqual(scope.suggestionSnapshot.matches("演"), ["演员第9"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("演员第"), ["演员第9", "演员第0", "演员第1"])
    XCTAssertTrue(scope.suggestionSnapshot.matches("演员第", people: false).isEmpty)
    let others = scope.relatedMediaCollector()
    others((0..<10).map { MediaInfo(source: "themoviedb", title: "冷门影片\($0)", popularity: 1) })
    others([MediaInfo(source: "themoviedb", title: "冷门影片外传", popularity: 100)])
    await scope.store.searchSuggestions.persistNow()
    XCTAssertEqual(scope.suggestionSnapshot.matches("冷"), ["冷门影片外传"])
  }

  func testMissingAndZeroPopularityStayOrdinaryOnlyForSourcesWithAScale() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    await scope.store.searchSuggestions.prepare(accountKey: scope.searchAccount?.key)
    for (source, label) in [("themoviedb", "甲"), ("anilist", "乙")] {
      let collect = scope.relatedMediaCollector()
      collect([MediaInfo(source: source, title: label + "冷门片", popularity: 0),
               MediaInfo(source: source, title: label + "未知片"),
               MediaInfo(source: source, title: label + "热门片", popularity: 10_000)])
      await scope.store.searchSuggestions.persistNow()
      XCTAssertEqual(scope.suggestionSnapshot.matches(label), [label + "热门片"])
      XCTAssertEqual(scope.suggestionSnapshot.matches(label + "冷"), [label + "冷门片"])
      XCTAssertEqual(scope.suggestionSnapshot.matches(label + "未"), [label + "未知片"])
    }
    let others = scope.relatedMediaCollector()
    others([MediaInfo(source: "douban", title: "丙豆瓣"),
            MediaInfo(source: "plugin", title: "丙插件", popularity: 0)])
    await scope.store.searchSuggestions.persistNow()
    XCTAssertEqual(scope.suggestionSnapshot.matches("丙"), ["丙豆瓣", "丙插件"])
  }

  func testPreparedCollectionReentryKeepsExistingFlush() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let key = try XCTUnwrap(scope.searchAccount?.key)
    let store = scope.store.searchSuggestions
    await store.prepare(accountKey: key)
    let member = MediaInfo(tmdb_id: 42, title: "合集成员", type: "电影")
    let model = CollectionDetailViewModel(
      collectionId: 7, title: "合集", apiService: manager.current, preparedItems: [member])
    defer { model.paginator.cancel() }
    await store.persistNow()
    XCTAssertEqual(model.paginator.items.first?.title, member.title)
    store.flushDelayNanoseconds = 50_000_000
    scope.collectSearchNames(["等待保存的电影"])
    // 已排队的任务仍用原来的延迟；只有重置计时才会等 30 秒。
    store.flushDelayNanoseconds = 30_000_000_000
    await model.loadInitialData()
    try await Task.sleep(for: .milliseconds(300))
    await store.waitForPendingWrites()
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare(accountKey: key)
    XCTAssertEqual(disk.suggestions(for: "等待", accountKey: key), ["等待保存的电影"])
  }

  func testCollectionUsesCleanNamesWithoutRecordingThePlaceholder() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    await scope.store.searchSuggestions.prepare(accountKey: scope.searchAccount?.key)
    for media in [
      MediaInfo(title: "银河（系列）", original_name: "銀河列車 Collection", collection_id: 99),
      MediaInfo(collection_id: 100),
    ] {
      let model = CollectionDetailViewModel(
        collectionId: try XCTUnwrap(media.collection_id), title: media.title ?? "合集详情",
        apiService: manager.current, suggestionName: media.suggestionName, preparedItems: [])
      model.paginator.cancel()
    }
    XCTAssertEqual(scope.suggestionSnapshot.matches("银"), ["银河"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("銀"), ["銀河列車"])
    XCTAssertTrue(scope.suggestionSnapshot.matches("合集").isEmpty)
    XCTAssertEqual(scope.suggestionSnapshot.rows.first?.compactMap { $0 }.count, 1)
  }

  func testAliasesRequireHanAndCannotBypassNameFiltering() throws {
    let media = MediaInfo(title: "Interstellar", original_title: "INTERSTELLAR",
                          original_name: "星際穿越 IMAX")
    XCTAssertEqual(media.suggestionName?.name, "Interstellar")
    XCTAssertEqual(media.suggestionName?.original, "星際穿越 IMAX")
    XCTAssertNil(MediaInfo(title: "星际穿越", original_title: "Interstellar").suggestionName?.original)
    let names = MediaInfo(title: "星际穿越", names: ["星际穿越", "Interstellar", "星際效應", "星际启示录"])
    XCTAssertEqual(names.suggestionName?.original, "星際效應")
    XCTAssertNil(MediaInfo(title: "星际穿越", original_name: "インターステラー").suggestionName?.original)
    XCTAssertNil(MediaInfo(title: "MOV2356", original_title: "视频.mp4").suggestionName)
    XCTAssertNil(MediaInfo(title: "MOV2356", original_title: "Movie").suggestionName)
    XCTAssertEqual(MediaInfo(title: "MOV2356", original_title: "备用片名").suggestionName?.name, "备用片名")
    XCTAssertEqual(MediaInfo(title: "合法名", original_title: "视频.mp4").suggestionName?.name, "合法名")
    XCTAssertNil(MediaInfo(title: "合法名", original_title: "视频.mp4").suggestionName?.original)
    let person = try JSONDecoder().decode(Person.self, from:
      Data(#"{"name":"Christopher Nolan","original_name":"Nolan","also_known_as":["Nolan","诺兰"]}"#.utf8))
    XCTAssertEqual(person.suggestionName?.name, "Christopher Nolan")
    XCTAssertEqual(person.suggestionName?.original, "诺兰")
    XCTAssertNil(try JSONDecoder().decode(Person.self, from:
      Data(#"{"name":"MOV2356","latin_name":"Nolan"}"#.utf8)).suggestionName)
  }

  func testCachedForeignAliasIsExcludedWhileForeignMainTitleRemains() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile)
    let url = try XCTUnwrap(store.fileURL(for: "p"))
    let json = """
      {"version":2,"tiers":[[
        {"name":"星际穿越","original":"Interstellar","person":false},
        {"name":"Arrival","original":"降临","person":false}
      ],[],[],[]]}
      """
    try Data(json.utf8).write(to: url)
    await store.prepare(accountKey: "p")
    XCTAssertEqual(store.suggestions(for: "Inter", accountKey: "p"), [])
    XCTAssertEqual(store.suggestions(for: "星际", accountKey: "p"), ["星际穿越"])
    XCTAssertEqual(store.suggestions(for: "arr", accountKey: "p"), ["Arrival"])
    XCTAssertEqual(store.suggestions(for: "降", accountKey: "p"), ["降临"])
  }

  func testLowerTierFillsOnlyMissingAliasInEitherOrderAndAfterDiskMerge() async throws {
    let primary = try XCTUnwrap(MediaInfo(title: "星际穿越").suggestionName)
    let other = try XCTUnwrap(MediaInfo(title: "星际旅行").suggestionName)
    let alias = try XCTUnwrap(MediaInfo(title: "星际穿越", original_name: "星際效應").suggestionName)
    for earlyAlias in [true, false] {
      let store = SearchSuggestionStore(storageURL: temporaryFile)
      let key = earlyAlias ? "early" : "late"
      if earlyAlias {
        store.collect([alias], tier: .discovery, accountKey: key)
      } else {
        store.collect([other, primary], tier: .personal, accountKey: key)
      }
      await store.persistNow()
      let reader = SearchSuggestionStore(storageURL: temporaryFile)
      if earlyAlias {
        reader.collect([other, primary], tier: .personal, accountKey: key)
      } else {
        reader.collect([alias], tier: .discovery, accountKey: key)
      }
      await reader.prepare(accountKey: key)
      XCTAssertEqual(reader.suggestions(for: "星际", accountKey: key), ["星际旅行", "星际穿越"])
      XCTAssertEqual(reader.suggestions(for: "星際", accountKey: key), ["星際效應"])
      reader.collect([try XCTUnwrap(SuggestionName("星际穿越", aliases: ["无关原名"]))],
                     tier: .related, accountKey: key)
      await reader.persistNow()
      let reopened = SearchSuggestionStore(storageURL: temporaryFile)
      await reopened.prepare(accountKey: key)
      XCTAssertEqual(reopened.suggestions(for: "星際", accountKey: key), ["星際效應"])
      XCTAssertEqual(reopened.suggestions(for: "星际", accountKey: key), ["星际旅行", "星际穿越"])
      XCTAssertEqual(reopened.snapshot(accountKey: key).rows.first?.compactMap { $0 }.count, 2)
    }
  }

  func testFilesAndShareTitlesDoNotBecomeMediaNames() throws {
    for name in ["MOV2356", "IMG_20261220_123456", "VID_20251201_001.mp4", "20261220163522",
                 "录制视频_0001", "/home/video", "Movie.mkv", "https://example.test"] {
      XCTAssertNil(SuggestionName(name))
    }
    for name in ["1917", "2046", "生日快乐", "Fate/stay night"] {
      XCTAssertEqual(SuggestionName(name)?.name, name)
    }
    let share = try JSONDecoder().decode(SubscribeShare.self, from:
      Data(#"{"name":"银河列车","share_title":"原盘收藏版","tmdbid":1,"type":"电影"}"#.utf8))
    XCTAssertEqual(share.toMediaInfo().suggestionName?.name, "银河列车")
  }


  func testMediaCollectionExcludesIdentifiers() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    await manager.accountData.searchSuggestions.prepare(accountKey: manager.current.accountData.searchAccount?.key)
    let scope = manager.current.accountData
    scope.collectSearchMedia([MediaInfo(tmdb_id: 7, title: "流浪地球", type: "电影")])
    XCTAssertEqual(scope.suggestionSnapshot.matches("流浪"), ["流浪地球"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("tmdb"), [], "补全匹配范围不包含来源和编号")
  }

  func testCleanupClearsBothStoresForOneProfile() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let store = manager.accountData
    let scope = manager.current.accountData
    let account = try XCTUnwrap(scope.searchAccount)
    let other = AccountIdentity(profileKey: account.profileKey, owner: .verified(String(repeating: "a", count: 32)))
    await store.searchSuggestions.prepare(accountKey: account.key)
    await store.searchSuggestions.prepare(accountKey: other.key)
    scope.recordSearch("我的词")
    scope.collectSearchNames(["我的片"])
    store.searchHistory.record("别人的词", accountKey: other.key)
    store.searchSuggestions.record(["别人的片"], accountKey: other.key)
    let cleared = await scope.clearSearchRecords()
    XCTAssertTrue(cleared)
    XCTAssertEqual(scope.recentSearches, [])
    XCTAssertEqual(scope.suggestionSnapshot.matches("我的"), [])
    XCTAssertEqual(store.searchHistory.terms(for: other.key), ["别人的词"])
    XCTAssertEqual(store.searchSuggestions.suggestions(for: "别人的", accountKey: other.key), ["别人的片"])
  }

  /// 后台读盘完成后要递增 revision，设置页才会把「无记录」改成真实摘要。
  func testPrepareBumpsRevisionSoSettingsSummaryRefreshes() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare(accountKey: "p")
    writer.record(["流浪地球"], accountKey: "p")
    await writer.persistNow()

    let reader = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertEqual(reader.revision, 0, "还没读盘时没有变化可通知")
    await reader.prepare(accountKey: "p")
    XCTAssertGreaterThan(reader.revision, 0, "读盘完成要让观察者重算一次")
  }
}

@MainActor
extension SearchSuggestionStore {
  func waitForReleaseInTests(_ key: String) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while hasRecords(accountKey: key), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertFalse(hasRecords(accountKey: key), "离开的账号应当释放内存")
  }
}

@MainActor
private extension SearchSuggestionStore {
  func record(_ names: [String], accountKey: String?) {
    collect(names.compactMap { SuggestionName($0) }, tier: .discovery, accountKey: accountKey)
  }

  func suggestions(for query: String, accountKey: String?, limit: Int = 10) -> [String] {
    snapshot(accountKey: accountKey).matches(query, limit: limit)
  }
}
