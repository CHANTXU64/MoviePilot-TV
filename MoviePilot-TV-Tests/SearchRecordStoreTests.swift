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
    await store.persistNow()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", profileKey: "p"), ["流浪地球"],
      "补全名字要能在重启后读到")
  }

  /// 自动收集会淘汰并覆写磁盘，属于待核对期间不得触碰的那类持久化数据。
  func testAutomaticCollectionIsSkippedWhileOwnershipIsPending() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    var canMaintain = true
    // 待核对态只能从会话内部驱动，这里直接替换写入资格这一条规则。
    store.canCollectAutomatically = { _ in canMaintain }
    let service = APIService.isolatedTestingInstance()
    await store.prepare()

    store.record(["原账号有的"], using: service, profileKey: "p")
    await store.persistNow()

    canMaintain = false
    store.record(["待核对时读到的"], using: service, profileKey: "p")

    XCTAssertEqual(store.suggestions(for: "原账号", profileKey: "p"), ["原账号有的"])
    XCTAssertEqual(
      store.suggestions(for: "待核对", profileKey: "p"), [],
      "待核对期间的自动收集不能进库，更不能触发淘汰与覆写")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "待核对", profileKey: "p"), [],
      "盘上也不能出现待核对期间读到的名字")
  }

  /// 写入资格的默认实现必须跟着会话走，不能退化成一律放行。
  func testAutomaticCollectionDefaultFollowsSessionOwnership() {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertFalse(
      store.canCollectAutomatically(APIService.isolatedTestingInstance()),
      "没有 token 或账号的实例不得自动写补全库")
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

  /// 清除一个没有记录的账号，不能把别的账号排着的写盘一起取消掉。
  func testClearingEmptyProfileKeepsOtherProfilesPendingFlush() async throws {
    let store = SearchSuggestionStore(
      storageURL: temporaryFile, flushDelayNanoseconds: 100_000_000)
    await store.prepare()
    store.record(["乙片"], profileKey: "b")
    await store.clear(profileKey: "a")

    try await Task.sleep(nanoseconds: 400_000_000)
    await store.waitForPendingWrites()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "乙", profileKey: "b"), ["乙片"])
  }

  /// 单纯读盘不重写文件；读盘前收下的名字合并后也要守住上限。
  func testPrepareWithoutPendingNamesDoesNotRewriteAndPendingNamesAreTrimmed() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], profileKey: "p")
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
    store.record(names, profileKey: "q")
    await store.prepare()
    XCTAssertEqual(
      store.suggestions(
        for: "作品", profileKey: "q", limit: SearchSuggestionStore.maximumCount + 100
      ).count,
      SearchSuggestionStore.maximumCount)
  }

  /// 设置页按它显示「有补全记录」：清空后这个账号必须变回没有，别的账号不受影响。
  func testHasRecordsFollowsRecordAndClear() async {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertFalse(store.hasRecords(profileKey: "a"))
    store.record(["甲片"], profileKey: "a")
    XCTAssertTrue(store.hasRecords(profileKey: "a"), "还没读盘时先收下的名字也算")

    await store.prepare()
    store.record(["乙片"], profileKey: "b")
    await store.clear(profileKey: "a")

    XCTAssertFalse(store.hasRecords(profileKey: "a"))
    XCTAssertTrue(store.hasRecords(profileKey: "b"))
    XCTAssertFalse(store.hasRecords(profileKey: nil))
  }


  /// 本次启动没进过搜索页（补全库还没读盘）就清空：盘上该账号的记录必须真的被删掉。
  func testClearingBeforePrepareStillDeletesStoredRecords() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], profileKey: "p")
    await writer.persistNow()

    // 新实例模拟「这次启动还没读过盘」。
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.clear(profileKey: "p")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "流浪", profileKey: "p"), [],
      "没读过盘就清空，也必须在盘上真的删掉，否则下次进搜索页又被读回来")
  }

  /// 同时清除两个账号：两次都得真的删掉，不能各拿一份旧快照写回、互相把对方带回来。
  func testConcurrentClearsDoNotResurrectEachOther() async throws {
    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    store.record(["甲片"], profileKey: "a")
    store.record(["乙片"], profileKey: "b")
    await store.persistNow()

    async let clearedA = store.clear(profileKey: "a")
    async let clearedB = store.clear(profileKey: "b")
    let results = await (clearedA, clearedB)

    XCTAssertTrue(results.0, "第一次清除要确认落盘")
    XCTAssertTrue(results.1, "第二次清除要确认落盘")
    XCTAssertEqual(store.suggestions(for: "甲", profileKey: "a"), [], "内存里不能留下 a")
    XCTAssertEqual(store.suggestions(for: "乙", profileKey: "b"), [], "内存里不能留下 b")

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "甲", profileKey: "a"), [], "盘上不能留下 a")
    XCTAssertEqual(reopened.suggestions(for: "乙", profileKey: "b"), [], "盘上不能留下 b")
  }

  /// 清除 A 期间别的账号刚收进新名字：不能拿写盘前那份快照把内存整份盖回去。
  func testClearDoesNotDropRecordsAddedWhileWriting() async throws {
    let store = SearchSuggestionStore(
      storageURL: temporaryFile, flushDelayNanoseconds: 0, writeDelayNanoseconds: 200_000_000)
    await store.prepare()
    store.record(["甲片"], profileKey: "a")
    await store.persistNow()

    let clearTask = Task { await store.clear(profileKey: "a") }
    // 让清空走到写盘那一步（被 writeDelay 卡住），再把另一个账号的新名字塞进来。
    try await Task.sleep(nanoseconds: 50_000_000)
    store.record(["乙片"], profileKey: "b")

    let cleared = await clearTask.value
    XCTAssertTrue(cleared)
    XCTAssertEqual(store.suggestions(for: "甲", profileKey: "a"), [], "目标账号要清掉")
    XCTAssertEqual(
      store.suggestions(for: "乙", profileKey: "b"), ["乙片"],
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
    store.record(["甲片"], profileKey: "a")
    await store.persistNow()

    let clearTask = Task { await store.clear(profileKey: "a") }
    // 让清除走进写盘（被 writeDelay 卡住），此时再排一次普通写盘。
    try await Task.sleep(nanoseconds: 30_000_000)
    store.record(["丙片"], profileKey: "c")
    let cleared = await clearTask.value
    XCTAssertTrue(cleared)
    await store.waitForPendingWrites()

    let reopened = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(
      reopened.suggestions(for: "甲", profileKey: "a"), [],
      "重启后不能又读回已经清除的账号")
    XCTAssertEqual(reopened.suggestions(for: "丙", profileKey: "c"), ["丙片"])
  }

  /// 读失败期间收集的名字也要去重、守上限，不能无限堆积。
  func testPendingNamesAreBoundedWhileStoreIsUnreadable() async throws {
    try Data("not-json".utf8).write(to: temporaryFile)

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    XCTAssertFalse(store.hasRecords(profileKey: "p"))
    XCTAssertEqual(store.diskReadAttempts, 1, "第一次读盘失败")

    let names = (0..<(SearchSuggestionStore.maximumCount + 20)).map { "作品\($0)" }
    store.record(names, profileKey: "p")
    store.record(names, profileKey: "p")  // 重复收集同一批
    for index in 0..<3 { store.record(["作品额外\(index)"], profileKey: "p") }

    XCTAssertEqual(store.diskReadAttempts, 1, "读失败后不能每收集一批就重读坏文件")
    XCTAssertEqual(
      store.pendingNameCount(profileKey: "p"), SearchSuggestionStore.maximumCount,
      "待处理记录也要守每账号上限，重复名字只算一份")

    // 文件修好后重新读盘：并入内存的记录同样守住上限。
    try FileManager.default.removeItem(at: temporaryFile)
    await store.prepare()
    let suggestions = store.suggestions(
      for: "作品", profileKey: "p", limit: SearchSuggestionStore.maximumCount + 100)
    XCTAssertEqual(
      suggestions.count, SearchSuggestionStore.maximumCount,
      "读失败期间收集的名字也不能突破每账号上限")
  }

  /// 盘上文件读不出来：不能当成空库把原文件覆盖掉，也不能宣称清除成功。
  func testUnreadableStoreIsNotOverwrittenAndClearFails() async throws {
    try Data("not-json".utf8).write(to: temporaryFile)

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await store.prepare()
    let cleared = await store.clear(profileKey: "a")
    XCTAssertFalse(cleared, "读不到原文件时不能宣称清除成功")

    store.record(["新名字"], profileKey: "a")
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
    store.record(["流浪地球"], profileKey: "p")
    await store.persistNow()
    XCTAssertEqual(store.suggestions(for: "流浪", profileKey: "p"), ["流浪地球"])

    // 让写盘必然失败：把目录换成同名普通文件，下面再也写不出文件。
    try FileManager.default.removeItem(at: directory)
    try Data("blocked".utf8).write(to: directory)

    let firstAttempt = await store.clear(profileKey: "p")
    XCTAssertFalse(firstAttempt, "写盘失败不能当成已清除")
    XCTAssertEqual(
      store.suggestions(for: "流浪", profileKey: "p"), ["流浪地球"],
      "写盘失败时要保留内存记录，否则再点一次也没有东西可删")

    let secondAttempt = await store.clear(profileKey: "p")
    XCTAssertFalse(
      secondAttempt, "第二次仍要真的尝试写盘，不能因为内存已空就直接返回成功")

    // 恢复可写后重试成功，重启也读不回旧名字。
    try FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let thirdAttempt = await store.clear(profileKey: "p")
    XCTAssertTrue(thirdAttempt)
    XCTAssertEqual(store.suggestions(for: "流浪", profileKey: "p"), [])

    let reopened = SearchSuggestionStore(storageURL: url, flushDelayNanoseconds: 0)
    await reopened.prepare()
    XCTAssertEqual(reopened.suggestions(for: "流浪", profileKey: "p"), [])
  }

  /// 没读过盘时清空一个账号，不能把盘上其他账号的记录一起覆盖掉。
  func testClearingBeforePrepareKeepsOtherProfilesOnDisk() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["甲片"], profileKey: "a")
    writer.record(["乙片"], profileKey: "b")
    await writer.persistNow()

    let store = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    // 只缓冲了 a 的记录、还没读盘，此时清空 a。
    store.record(["丙片"], profileKey: "a")
    await store.clear(profileKey: "a")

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
    // record 会自己排一次读盘，读完后并入；这里等它真的写盘。
    await store.persistNow()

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

    store.recordMedia(
      [MediaInfo(tmdb_id: 7, title: "流浪地球", type: "电影")], using: service, profileKey: profileKey)

    XCTAssertEqual(store.suggestions(for: "流浪", profileKey: profileKey), ["流浪地球"])
    XCTAssertEqual(
      store.suggestions(for: "tmdb", profileKey: profileKey), [],
      "补全库不存编号、来源或类型")
  }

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

  /// 后台读盘完成后要递增 revision，设置页才会把「无记录」改成真实摘要。
  func testPrepareBumpsRevisionSoSettingsSummaryRefreshes() async throws {
    let writer = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    await writer.prepare()
    writer.record(["流浪地球"], profileKey: "p")
    await writer.persistNow()

    let reader = SearchSuggestionStore(storageURL: temporaryFile, flushDelayNanoseconds: 0)
    XCTAssertEqual(reader.revision, 0, "还没读盘时没有变化可通知")
    await reader.prepare()
    XCTAssertGreaterThan(reader.revision, 0, "读盘完成要让观察者重算一次")
  }
}
