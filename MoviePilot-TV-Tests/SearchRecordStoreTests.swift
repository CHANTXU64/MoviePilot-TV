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
      .appendingPathComponent("SearchSuggestions-\(UUID().uuidString).json")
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
    await store.prepare()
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
    await store.prepare()
    store.record(["Hamilton"], accountKey: "p")
    store.record(["HAMILTON"], accountKey: "p")

    XCTAssertEqual(store.suggestions(for: "ham", accountKey: "p"), ["HAMILTON"])
    XCTAssertEqual(
      store.suggestions(for: "HAM", accountKey: "p"), ["HAMILTON"],
      "匹配不分大小写")
  }

  func testSuggestionsAreSeparatedByProfileAndIgnoreMissingProfile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["甲片"], accountKey: "a")
    store.record(["乙片"], accountKey: "b")
    store.record(["匿名"], accountKey: nil)

    XCTAssertEqual(store.suggestions(for: "片", accountKey: "a"), ["甲片"])
    XCTAssertEqual(store.suggestions(for: "片", accountKey: "b"), ["乙片"])
    XCTAssertEqual(store.suggestions(for: "匿", accountKey: nil), [])
  }

  func testSuggestionsAreEmptyWithoutAQuery() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["流浪地球"], accountKey: "p")
    XCTAssertEqual(store.suggestions(for: "   ", accountKey: "p"), [])
  }

  func testSuggestionsEvictLeastRecentlySeenBeyondCapacity() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()

    var names: [String] = []
    for index in 0..<(SearchSuggestionStore.maximumCount + 5) {
      names.append("作品\(index)")
    }
    store.record(names, accountKey: "p")

    // 超出上限后只保留 maximumCount 条；用足够大的 limit 把全部留存条目读回来数。
    XCTAssertEqual(
      store.suggestions(
        for: "作品", accountKey: "p", limit: SearchSuggestionStore.maximumCount + 100
      ).count,
      SearchSuggestionStore.maximumCount
    )

    // 重新出现一次的名字必须被保住，哪怕它原本是最早被淘汰的候选。
    store.record(["作品0"], accountKey: "p")
    XCTAssertEqual(store.suggestions(for: "作品0", accountKey: "p"), ["作品0"])
  }

  func testSuggestionsSurviveARestart() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["流浪地球"], accountKey: "p")
    await store.persistNow()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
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
    await store.prepare()
    scope.collectSearchNames(["原账号有的"])
    await store.persistNow()

    manager.rejectCredential(from: manager.current)
    XCTAssertTrue(manager.session.ownership.pending)
    scope.collectSearchNames(["待核对时读到的"])
    scope.recordSearch("主动搜索")
    XCTAssertEqual(scope.recentSearches, ["主动搜索"])
    XCTAssertEqual(scope.suggestions(for: "原账号"), ["原账号有的"])
    XCTAssertEqual(scope.suggestions(for: "待核对"), [])

    await store.persistNow()
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "原账号", accountKey: account.key), ["原账号有的"])
    XCTAssertEqual(reopened.suggestions(for: "待核对", accountKey: account.key), [])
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
    await store.searchSuggestions.prepare()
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
    try Data("invalid".utf8).write(to: temporaryFile)
    let cleared = await scope.clearSearchRecords()
    XCTAssertFalse(cleared)
    do {
      try await manager.clearAccountData(account)
      XCTFail("补全库未能清除时，不能把移除账号判为全部完成")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileWriteUnknown)
    }
    XCTAssertEqual(try Data(contentsOf: temporaryFile), Data("invalid".utf8))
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
    await storage.searchSuggestions.prepare()
    first.accountData.collectSearchNames(["独有片名"])
    first.accountData.recordSearch("甲的词")
    await storage.searchSuggestions.persistNow()
    let original = SearchViewModel(apiService: first)
    original.searchType = .resource
    original.query = "独有"
    XCTAssertEqual(original.suggestions, ["独有片名"])

    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"\#(b)"}}"#)
    await first.refreshCurrentUserForStartup()
    XCTAssertFalse(first.isValid)
    let second = manager.current
    XCTAssertEqual(second.profileKey, account.profileKey)
    XCTAssertEqual(second.session.account?.owner, .verified(b))
    let model = SearchViewModel(apiService: second)
    model.searchType = .resource
    model.query = "独有"
    XCTAssertEqual(model.suggestions, [])
    XCTAssertEqual(second.accountData.recentSearches, [])
    XCTAssertNil(first.accountData.searchAccount)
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
    XCTAssertEqual(second.accountData.suggestions(for: "乙"), ["乙片"])
    XCTAssertEqual(storage.searchHistory.terms(for: account.key), [])
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare()
    XCTAssertFalse(reopened.hasRecords(accountKey: account.key))
    XCTAssertTrue(reopened.hasRecords(accountKey: second.session.account?.key))
  }

  func testLogoutWithoutStableIDDoesNotClearPreviousLogin() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let key = try XCTUnwrap(manager.current.accountData.searchAccount?.key)
    let store = manager.accountData
    await store.searchSuggestions.prepare()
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
    XCTAssertTrue(store.searchSuggestions.hasRecords(accountKey: key))
  }

  func testLogoutClearsTheExitingAccount() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let key = try XCTUnwrap(manager.current.accountData.searchAccount?.key)
    let store = manager.accountData
    await store.searchSuggestions.prepare()
    manager.current.accountData.recordSearch("甲的记录")
    manager.current.accountData.collectSearchNames(["甲片"])
    await store.searchSuggestions.persistNow()
    manager.logout()
    XCTAssertEqual(store.searchHistory.terms(for: key), [])
    XCTAssertFalse(store.searchSuggestions.hasRecords(accountKey: key))
    XCTAssertEqual(store.searchSuggestions.suggestions(for: "甲", accountKey: key), [])
    await store.searchSuggestions.prepare()
    let reopened = SearchSuggestionStore(storageURL: temporaryFile)
    await reopened.prepare()
    XCTAssertFalse(reopened.hasRecords(accountKey: key))
  }

  func testRelaunchBeforeLogoutWriteCleansOnlyMarkedAccount() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await store.prepare()
    store.record(["甲片"], accountKey: "a")
    store.record(["乙片"], accountKey: "b")
    await store.persistNow()
    store.markForLogoutDeletion(accountKey: "a")

    let restarted = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await restarted.prepare()
    XCTAssertFalse(restarted.hasRecords(accountKey: "a"))
    XCTAssertEqual(restarted.suggestions(for: "乙", accountKey: "b"), ["乙片"])
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare()
    XCTAssertFalse(disk.hasRecords(accountKey: "a"))
    XCTAssertTrue(disk.hasRecords(accountKey: "b"))
    restarted.record(["甲的新片"], accountKey: "a")
    await restarted.persistNow()
    let next = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await next.prepare()
    XCTAssertEqual(next.suggestions(for: "甲", accountKey: "a"), ["甲的新片"])
  }

  func testFailedLogoutWriteHidesSuggestionsOnReloginAndRetriesOnLaunch() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let key = try XCTUnwrap(manager.current.accountData.searchAccount?.key)
    let store = manager.accountData.searchSuggestions
    await store.prepare()
    manager.current.accountData.collectSearchNames(["甲片"])
    await store.persistNow()
    XCTAssertEqual(manager.current.accountData.suggestions(for: "甲"), ["甲片"])
    let original = try Data(contentsOf: temporaryFile)
    try FileManager.default.removeItem(at: temporaryFile)
    try FileManager.default.createDirectory(at: temporaryFile, withIntermediateDirectories: true)
    manager.logout()
    await store.prepare()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    XCTAssertEqual(manager.current.accountData.searchAccount?.key, key)
    XCTAssertEqual(manager.current.accountData.suggestions(for: "甲"), [])
    await store.waitForPendingWrites()

    try FileManager.default.removeItem(at: temporaryFile)
    try original.write(to: temporaryFile)
    let restarted = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    await restarted.prepare()
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare()
    XCTAssertFalse(disk.hasRecords(accountKey: key))
  }

  func testLogoutBeforeLoadingDropsUnwrittenNamesWithoutCreatingFile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, deletionDefaults: defaults)
    store.record(["甲片"], accountKey: "a")
    XCTAssertEqual(store.pendingNameCount(accountKey: "a"), 1)
    store.markForLogoutDeletion(accountKey: "a")
    XCTAssertEqual(store.pendingNameCount(accountKey: "a"), 0)
    await store.prepare()
    XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryFile.path))
    store.record(["新片"], accountKey: "a")
    XCTAssertEqual(store.suggestions(for: "片", accountKey: "a"), ["新片"])
    await store.persistNow()
  }

  func testReloginResumesFailedLogoutDeletionWithoutOpeningSearch() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let store = manager.accountData.searchSuggestions
    await store.prepare()
    manager.current.accountData.collectSearchNames(["旧片"])
    store.record(["乙片"], accountKey: "other")
    await store.persistNow()
    let original = try Data(contentsOf: temporaryFile)
    try FileManager.default.removeItem(at: temporaryFile)
    try FileManager.default.createDirectory(at: temporaryFile, withIntermediateDirectories: true)
    manager.logout()
    await store.prepare()
    await store.waitForPendingWrites()
    try FileManager.default.removeItem(at: temporaryFile)
    try original.write(to: temporaryFile)

    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let scope = manager.current.accountData
    let deadline = Date().addingTimeInterval(2)
    while !scope.hasSearchSuggestions, Date() < deadline {
      try await Task.sleep(for: .milliseconds(5))
      scope.collectSearchNames(["新片"])
    }
    XCTAssertEqual(scope.suggestions(for: "片"), ["新片"])
    let disk = SearchSuggestionStore(storageURL: temporaryFile)
    await disk.prepare()
    XCTAssertFalse(disk.hasRecords(accountKey: scope.searchAccount?.key))
    XCTAssertEqual(disk.suggestions(for: "片", accountKey: "other"), ["乙片"])
    await store.persistNow()
  }

  func testSettingsClearExcludesDuplicateClicksAndCanRetryAfterFailure() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let model = SystemViewModel(apiService: manager.current)
    let scope = manager.current.accountData
    await manager.accountData.searchSuggestions.prepare()
    scope.collectSearchNames(["之前的电影"])
    await manager.accountData.searchSuggestions.persistNow()
    try FileManager.default.removeItem(at: temporaryFile)
    try FileManager.default.createDirectory(at: temporaryFile, withIntermediateDirectories: true)

    let clearing = try XCTUnwrap(model.startClearingSearchRecords())
    XCTAssertTrue(model.isClearingSearchRecords)
    XCTAssertNil(model.startClearingSearchRecords())
    let success = await clearing.value
    XCTAssertFalse(success)
    XCTAssertFalse(model.isClearingSearchRecords)
    XCTAssertTrue(scope.hasSearchSuggestions)
    try FileManager.default.removeItem(at: temporaryFile)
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
    await store.prepare()

    XCTAssertEqual(store.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"])
  }

  func testClearingSuggestionsEmptiesThatProfile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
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
    await store.prepare()
    store.record(["乙片"], accountKey: "b")
    await store.clear(accountKey: "a")

    try await Task.sleep(nanoseconds: 400_000_000)
    await store.waitForPendingWrites()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "乙", accountKey: "b"), ["乙片"])
  }

  /// 单纯读盘不重写文件；读盘前收下的名字合并后也要守住上限。
  func testPrepareWithoutPendingNamesDoesNotRewriteAndPendingNamesAreTrimmed() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], accountKey: "p")
    await writer.persistNow()

    let reader = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reader.prepare()
    try FileManager.default.removeItem(at: temporaryFile)
    try await Task.sleep(nanoseconds: 100_000_000)
    await reader.waitForPendingWrites()
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: temporaryFile.path), "读盘后没有新名字不该写盘")

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    let names = (0..<(SearchSuggestionStore.maximumCount + 5)).map { "作品\($0)" }
    store.record(names, accountKey: "q")
    await store.prepare()
    XCTAssertEqual(
      store.suggestions(
        for: "作品", accountKey: "q", limit: SearchSuggestionStore.maximumCount + 100
      ).count,
      SearchSuggestionStore.maximumCount)
  }

  /// 设置页按它显示「有补全记录」：清空后这个账号必须变回没有，别的账号不受影响。
  func testHasRecordsFollowsRecordAndClear() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertFalse(store.hasRecords(accountKey: "a"))
    store.record(["甲片"], accountKey: "a")
    XCTAssertTrue(store.hasRecords(accountKey: "a"), "还没读盘时先收下的名字也算")

    await store.prepare()
    store.record(["乙片"], accountKey: "b")
    await store.clear(accountKey: "a")

    XCTAssertFalse(store.hasRecords(accountKey: "a"))
    XCTAssertTrue(store.hasRecords(accountKey: "b"))
    XCTAssertFalse(store.hasRecords(accountKey: nil))
  }


  /// 本次启动没进过搜索页（补全库还没读盘）就清空：盘上该账号的记录必须真的被删掉。
  func testClearingBeforePrepareStillDeletesStoredRecords() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], accountKey: "p")
    await writer.persistNow()

    // 新实例模拟「这次启动还没读过盘」。
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.clear(accountKey: "p")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", accountKey: "p"), [],
      "没读过盘就清空，也必须在盘上真的删掉，否则下次进搜索页又被读回来")
  }

  /// 同时清除两个账号：两次都得真的删掉，不能各拿一份旧快照写回、互相把对方带回来。
  func testConcurrentClearsDoNotResurrectEachOther() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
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
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "甲", accountKey: "a"), [], "盘上不能留下 a")
    XCTAssertEqual(reopened.suggestions(for: "乙", accountKey: "b"), [], "盘上不能留下 b")
  }

  /// 清除 A 期间别的账号刚收进新名字：不能拿写盘前那份快照把内存整份盖回去。
  func testClearDoesNotDropRecordsAddedWhileWriting() async throws {
    let store = SearchSuggestionStore(
      storageURL: temporaryFile, flushDelayNanoseconds: 0, writeDelayNanoseconds: 200_000_000)
    await store.prepare()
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
    await store.prepare()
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
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "甲", accountKey: "a"), [],
      "重启后不能又读回已经清除的账号")
    XCTAssertEqual(reopened.suggestions(for: "丙", accountKey: "c"), ["丙片"])
  }

  /// 读失败期间收集的名字也要去重、守上限，不能无限堆积。
  func testPendingNamesAreBoundedWhileStoreIsUnreadable() async throws {
    try Data("not-json".utf8).write(to: temporaryFile)

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    XCTAssertFalse(store.hasRecords(accountKey: "p"))
    XCTAssertEqual(store.diskReadAttempts, 1, "第一次读盘失败")

    let names = (0..<(SearchSuggestionStore.maximumCount + 20)).map { "作品\($0)" }
    store.record(names, accountKey: "p")
    store.record(names, accountKey: "p")  // 重复收集同一批
    for index in 0..<3 { store.record(["作品额外\(index)"], accountKey: "p") }

    XCTAssertEqual(store.diskReadAttempts, 1, "读失败后不能每收集一批就重读坏文件")
    XCTAssertEqual(
      store.pendingNameCount(accountKey: "p"), SearchSuggestionStore.maximumCount,
      "待处理记录也要守每账号上限，重复名字只算一份")

    // 文件修好后重新读盘：并入内存的记录同样守住上限。
    try FileManager.default.removeItem(at: temporaryFile)
    await store.prepare()
    let suggestions = store.suggestions(
      for: "作品", accountKey: "p", limit: SearchSuggestionStore.maximumCount + 100)
    XCTAssertEqual(
      suggestions.count, SearchSuggestionStore.maximumCount,
      "读失败期间收集的名字也不能突破每账号上限")
  }

  /// 盘上文件读不出来：不能当成空库把原文件覆盖掉，也不能宣称清除成功。
  func testUnreadableStoreIsNotOverwrittenAndClearFails() async throws {
    try Data("not-json".utf8).write(to: temporaryFile)

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    let cleared = await store.clear(accountKey: "a")
    XCTAssertFalse(cleared, "读不到原文件时不能宣称清除成功")

    store.record(["新名字"], accountKey: "a")
    await store.waitForPendingWrites()

    let onDisk = try Data(contentsOf: temporaryFile)
    XCTAssertEqual(
      String(decoding: onDisk, as: UTF8.self), "not-json",
      "读失败时不能用内存里的新库覆盖原文件")
  }

  /// 写盘失败时不能把内存里的记录先删掉，否则再点一次清除也无从重试。
  func testClearKeepsRecordsWhenWriteFailsSoRetryWorks() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("SearchSuggestions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("SearchSuggestions.json")

    let store = SearchSuggestionStore(storageURL: url, flushDelayNanoseconds: 0)
    await store.prepare()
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
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "流浪", accountKey: "p"), [])
  }

  /// 没读过盘时清空一个账号，不能把盘上其他账号的记录一起覆盖掉。
  func testClearingBeforePrepareKeepsOtherProfilesOnDisk() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["甲片"], accountKey: "a")
    writer.record(["乙片"], accountKey: "b")
    await writer.persistNow()

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    // 只缓冲了 a 的记录、还没读盘，此时清空 a。
    store.record(["丙片"], accountKey: "a")
    await store.clear(accountKey: "a")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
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
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "流浪", accountKey: "p"), ["流浪地球"])
  }

  func testMediaCollectionUsesCleanedTitleOnly() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    await manager.accountData.searchSuggestions.prepare()
    let scope = manager.current.accountData
    scope.collectSearchMedia([MediaInfo(tmdb_id: 7, title: "流浪地球", type: "电影")])
    XCTAssertEqual(scope.suggestions(for: "流浪"), ["流浪地球"])
    XCTAssertEqual(scope.suggestions(for: "tmdb"), [], "补全库不存编号、来源或类型")
  }

  func testCleanupClearsBothStoresForOneProfile() async throws {
    let manager = await makeManager()
    _ = try await manager.login(username: "test-user", password: "secret", serverURL: server)
    let store = manager.accountData
    let scope = manager.current.accountData
    let account = try XCTUnwrap(scope.searchAccount)
    let other = AccountIdentity(profileKey: account.profileKey, owner: .verified(String(repeating: "a", count: 32)))
    await store.searchSuggestions.prepare()
    scope.recordSearch("我的词")
    scope.collectSearchNames(["我的片"])
    store.searchHistory.record("别人的词", accountKey: other.key)
    store.searchSuggestions.record(["别人的片"], accountKey: other.key)
    let cleared = await scope.clearSearchRecords()
    XCTAssertTrue(cleared)
    XCTAssertEqual(scope.recentSearches, [])
    XCTAssertEqual(scope.suggestions(for: "我的"), [])
    XCTAssertEqual(store.searchHistory.terms(for: other.key), ["别人的词"])
    XCTAssertEqual(store.searchSuggestions.suggestions(for: "别人的", accountKey: other.key), ["别人的片"])
  }

  /// 后台读盘完成后要递增 revision，设置页才会把「无记录」改成真实摘要。
  func testPrepareBumpsRevisionSoSettingsSummaryRefreshes() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], accountKey: "p")
    await writer.persistNow()

    let reader = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertEqual(reader.revision, 0, "还没读盘时没有变化可通知")
    await reader.prepare()
    XCTAssertGreaterThan(reader.revision, 0, "读盘完成要让观察者重算一次")
  }
}
