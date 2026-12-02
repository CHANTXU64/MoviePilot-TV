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
      store.record(term, profileKey: "server|user:1")
    }

    XCTAssertEqual(store.terms(for: "server|user:1"), ["六", "五", "四", "三", "二"])

    store.record("四", profileKey: "server|user:1")
    XCTAssertEqual(
      store.terms(for: "server|user:1"), ["四", "六", "五", "三", "二"],
      "重复的词要移到最前，而不是再存一条")
    XCTAssertEqual(store.terms(for: "server|user:1").count, 5)
  }

  func testRecentSearchesTrimAndIgnoreDuplicatesByCase() {
    let store = SearchHistoryStore(defaults: defaults)
    store.record("  Hamilton  ", profileKey: "p")
    XCTAssertEqual(store.terms(for: "p"), ["Hamilton"], "记录前必须去掉首尾空白")

    store.record("hamilton", profileKey: "p")
    XCTAssertEqual(store.terms(for: "p"), ["hamilton"], "大小写不同也算同一个词")
  }

  func testRecentSearchesAreSeparatedByProfileAndIgnoreMissingProfile() {
    let store = SearchHistoryStore(defaults: defaults)
    store.record("甲", profileKey: "a")
    store.record("乙", profileKey: "b")
    store.record("丙", profileKey: nil)

    XCTAssertEqual(store.terms(for: "a"), ["甲"])
    XCTAssertEqual(store.terms(for: "b"), ["乙"])
    XCTAssertEqual(store.terms(for: nil), [], "profileKey 为 nil 时不记录也不显示")
  }

  func testClearingRecentSearchesEmptiesOnlyThatProfile() {
    let store = SearchHistoryStore(defaults: defaults)
    store.record("甲", profileKey: "a")
    store.record("乙", profileKey: "b")

    store.clear(profileKey: "a")

    XCTAssertEqual(store.terms(for: "a"), [])
    XCTAssertEqual(store.terms(for: "b"), ["乙"], "清除只影响当前账号")
  }

  func testRecentSearchesSurviveARestart() {
    SearchHistoryStore(defaults: defaults).record("持久", profileKey: "a")
    XCTAssertEqual(
      SearchHistoryStore(defaults: defaults).terms(for: "a"), ["持久"],
      "最近搜索要能在重启后读到")
  }

  // MARK: - 搜索补全

  func testSuggestionsPreferPrefixMatchesThenMostRecent() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["流浪地球", "地球往事", "流浪者"], profileKey: "p")

    let suggestions = store.suggestions(for: "地球", profileKey: "p")
    XCTAssertEqual(
      suggestions, ["地球往事", "流浪地球"],
      "开头匹配排在包含匹配前面")

    store.record(["流浪地球"], profileKey: "p")
    XCTAssertEqual(
      store.suggestions(for: "流浪", profileKey: "p"),
      ["流浪地球", "流浪者"],
      "同一档内按最近一次出现时间从新到旧排")
  }

  func testSuggestionsDeduplicateByCaseAndKeepLatestSpelling() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["Hamilton"], profileKey: "p")
    store.record(["HAMILTON"], profileKey: "p")

    XCTAssertEqual(store.suggestions(for: "ham", profileKey: "p"), ["HAMILTON"])
    XCTAssertEqual(
      store.suggestions(for: "HAM", profileKey: "p"), ["HAMILTON"],
      "匹配不分大小写")
  }

  func testSuggestionsAreSeparatedByProfileAndIgnoreMissingProfile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["甲片"], profileKey: "a")
    store.record(["乙片"], profileKey: "b")
    store.record(["匿名"], profileKey: nil)

    XCTAssertEqual(store.suggestions(for: "片", profileKey: "a"), ["甲片"])
    XCTAssertEqual(store.suggestions(for: "片", profileKey: "b"), ["乙片"])
    XCTAssertEqual(store.suggestions(for: "匿", profileKey: nil), [])
  }

  func testSuggestionsAreEmptyWithoutAQuery() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["流浪地球"], profileKey: "p")
    XCTAssertEqual(store.suggestions(for: "   ", profileKey: "p"), [])
  }

  func testSuggestionsEvictLeastRecentlySeenBeyondCapacity() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()

    var names: [String] = []
    for index in 0..<(SearchSuggestionStore.maximumCount + 5) {
      names.append("作品\(index)")
    }
    store.record(names, profileKey: "p")

    // 超出上限后只保留 maximumCount 条；用足够大的 limit 把全部留存条目读回来数。
    XCTAssertEqual(
      store.suggestions(
        for: "作品", profileKey: "p", limit: SearchSuggestionStore.maximumCount + 100
      ).count,
      SearchSuggestionStore.maximumCount
    )

    // 重新出现一次的名字必须被保住，哪怕它原本是最早被淘汰的候选。
    store.record(["作品0"], profileKey: "p")
    XCTAssertEqual(store.suggestions(for: "作品0", profileKey: "p"), ["作品0"])
  }

  func testSuggestionsSurviveARestart() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["流浪地球"], profileKey: "p")
    // 攒批写盘是异步的；等一小会儿再读。
    try await Task.sleep(nanoseconds: 200_000_000)

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", profileKey: "p"), ["流浪地球"],
      "补全名字要能在重启后读到")
  }

  func testRecordBeforePrepareIsNotLost() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    // 还没读完盘就收到名字：读完后要并入，不能用空库覆盖。
    store.record(["流浪地球"], profileKey: "p")
    await store.prepare()

    XCTAssertEqual(store.suggestions(for: "流浪", profileKey: "p"), ["流浪地球"])
  }

  func testClearingSuggestionsEmptiesThatProfile() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["甲片"], profileKey: "a")
    store.record(["乙片"], profileKey: "b")

    await store.clear(profileKey: "a")

    XCTAssertEqual(store.suggestions(for: "片", profileKey: "a"), [])
    XCTAssertEqual(store.suggestions(for: "片", profileKey: "b"), ["乙片"])
  }


  /// 本次启动没进过搜索页（补全库还没读盘）就清空：盘上该账号的记录必须真的被删掉。
  func testClearingBeforePrepareStillDeletesStoredRecords() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], profileKey: "p")
    try await Task.sleep(nanoseconds: 200_000_000)

    // 新实例模拟「这次启动还没读过盘」。
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.clear(profileKey: "p")
    try await Task.sleep(nanoseconds: 200_000_000)

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", profileKey: "p"), [],
      "没读过盘就清空，也必须在盘上真的删掉，否则下次进搜索页又被读回来")
  }

  /// 没读过盘时清空一个账号，不能把盘上其他账号的记录一起覆盖掉。
  func testClearingBeforePrepareKeepsOtherProfilesOnDisk() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["甲片"], profileKey: "a")
    writer.record(["乙片"], profileKey: "b")
    try await Task.sleep(nanoseconds: 200_000_000)

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    // 只缓冲了 a 的记录、还没读盘，此时清空 a。
    store.record(["丙片"], profileKey: "a")
    await store.clear(profileKey: "a")
    try await Task.sleep(nanoseconds: 200_000_000)

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "甲", profileKey: "a"), [])
    XCTAssertEqual(reopened.suggestions(for: "丙", profileKey: "a"), [])
    XCTAssertEqual(
      reopened.suggestions(for: "乙", profileKey: "b"), ["乙片"],
      "清空一个账号不得动到盘上其他账号的记录")
  }

  /// 浏览页面时收集到的名字，即使没进过搜索页，也要在收集后就落下。
  func testNamesRecordedBeforePrepareArePersisted() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    store.record(["流浪地球"], profileKey: "p")
    // record 会自己排一次读盘，读完后并入并写盘。
    try await Task.sleep(nanoseconds: 400_000_000)

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "流浪", profileKey: "p"), ["流浪地球"])
  }

  func testMediaCollectionUsesCleanedTitleOnly() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-records.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true], user_id: 7, user_name: "u", avatar: nil)
    guard let profileKey = service.profileKey else {
      return XCTFail("测试会话必须有 profileKey")
    }

    store.recordMedia([MediaInfo(tmdb_id: 7, title: "流浪地球", type: "电影")], profileKey: profileKey)

    XCTAssertEqual(store.suggestions(for: "流浪", profileKey: profileKey), ["流浪地球"])
    XCTAssertEqual(
      store.suggestions(for: "tmdb", profileKey: profileKey), [],
      "补全库不存编号、来源或类型")
  }

  /// 「清除搜索记录」要同时清掉最近搜索与补全名字，且只清当前账号。
  func testCleanupClearsBothStoresForOneProfile() async {
    let profileKey = "cleanup-\(UUID().uuidString)"
    let otherProfileKey = "\(profileKey)-other"

    SearchHistoryStore.shared.record("我的词", profileKey: profileKey)
    SearchHistoryStore.shared.record("别人的词", profileKey: otherProfileKey)
    await SearchSuggestionStore.shared.prepare()
    SearchSuggestionStore.shared.record(["我的片"], profileKey: profileKey)
    SearchSuggestionStore.shared.record(["别人的片"], profileKey: otherProfileKey)

    await SearchRecordsCleanup.clear(profileKey: profileKey)

    XCTAssertEqual(SearchHistoryStore.shared.terms(for: profileKey), [])
    XCTAssertEqual(
      SearchSuggestionStore.shared.suggestions(for: "我的", profileKey: profileKey), [])
    XCTAssertEqual(
      SearchHistoryStore.shared.terms(for: otherProfileKey), ["别人的词"], "不得串号")
    XCTAssertEqual(
      SearchSuggestionStore.shared.suggestions(for: "别人的", profileKey: otherProfileKey),
      ["别人的片"], "不得串号")

    // 收尾：别把测试宿主里的这份记录留下来。
    await SearchRecordsCleanup.clear(profileKey: otherProfileKey)
  }
}
