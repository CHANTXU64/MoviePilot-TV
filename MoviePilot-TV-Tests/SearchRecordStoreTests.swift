import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SearchRecordStoreTests: XCTestCase {
  private var defaults: UserDefaults!
  private var suiteName: String!

  override func setUp() async throws {
    try await super.setUp()
    suiteName = "SearchRecordStoreTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
  }

  override func tearDown() async throws {
    defaults.removePersistentDomain(forName: suiteName)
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

}
