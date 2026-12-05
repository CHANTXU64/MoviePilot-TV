import XCTest

@testable import MoviePilot_TV

/// 行插入动画的键只比较「哪些行存在」：顺序、重复不影响；行出现 / 消失必须改变键。
final class RowInsertionAnimationTests: XCTestCase {
  func testKeyIgnoresOrderAndRepeatedInserts() {
    var first = RowInsertionKey()
    first.insert("credits", if: true)
    first.insert("recommendations", if: true)

    var second = RowInsertionKey()
    second.insert("recommendations", if: true)
    second.insert("credits", if: true)
    second.insert("credits", if: true)

    XCTAssertEqual(first, second)
  }

  func testRowAppearingOrDisappearingChangesKey() {
    var before = RowInsertionKey()
    before.insert("credits", if: true)

    var afterAppearing = before
    afterAppearing.insert("doubanDiscussion", if: true)
    XCTAssertNotEqual(before, afterAppearing)

    // 行消失后，键由仍在的行重建（`insert(if: false)` 本身不写键，见下一个用例）。
    var afterDisappearing = RowInsertionKey()
    afterDisappearing.insert("doubanDiscussion", if: true)
    XCTAssertNotEqual(afterAppearing, afterDisappearing)
    XCTAssertNotEqual(before, afterDisappearing)
  }

  func testAbsentRowDoesNotEnterKey() {
    var key = RowInsertionKey()
    key.insert("similar", if: false)
    XCTAssertEqual(key, RowInsertionKey())
  }
}
