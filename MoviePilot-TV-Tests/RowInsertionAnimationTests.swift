import XCTest

@testable import MoviePilot_TV

/// 行插入动画的键只比较「哪些行存在」：顺序、重复不影响；行出现 / 消失必须改变键。
/// 插入前 40% 保持透明等下方行让开再淡入；移除前 40% 快速淡出并立刻退出焦点与无障碍。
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
    XCTAssertTrue(key.isEmpty)
    key.insert("similar", if: false)
    XCTAssertTrue(key.isEmpty)
    XCTAssertEqual(key, RowInsertionKey())

    key.insert("credits", if: true)
    XCTAssertFalse(key.isEmpty)
  }

  func testInsertionOpacityWaitsDuringLeadWindowThenFadesLinearly() {
    let start = RowInsertionAnimation.fadeStartFraction
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: -0.2), 0, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: 0), 0, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: start / 2), 0, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: start), 0, accuracy: 0.0001)

    let quarter = start + (1 - start) * 0.25
    let midpoint = start + (1 - start) * 0.5
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: quarter), 0.25, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: midpoint), 0.5, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: 1), 1, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.insertionOpacity(for: 1.25), 1, accuracy: 0.0001)
  }

  func testHiddenFromInteractionOnlyDuringInvisibleLeadWindow() {
    let start = RowInsertionAnimation.fadeStartFraction
    XCTAssertTrue(RowInsertionAnimation.isHiddenFromInteraction(for: -0.1))
    XCTAssertTrue(RowInsertionAnimation.isHiddenFromInteraction(for: 0))
    XCTAssertTrue(RowInsertionAnimation.isHiddenFromInteraction(for: start / 2))
    XCTAssertTrue(RowInsertionAnimation.isHiddenFromInteraction(for: start))

    XCTAssertFalse(RowInsertionAnimation.isHiddenFromInteraction(for: start + 0.001))
    XCTAssertFalse(RowInsertionAnimation.isHiddenFromInteraction(for: 0.7))
    XCTAssertFalse(RowInsertionAnimation.isHiddenFromInteraction(for: 1))
    XCTAssertFalse(RowInsertionAnimation.isHiddenFromInteraction(for: 1.2))
  }

  func testRemovalOpacityFadesOutQuicklyThenStaysInvisible() {
    let fade = RowInsertionAnimation.removalFadeFraction
    let invisibleThreshold = 1 - fade

    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: 1.25), 1, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: 1), 1, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: 1 - fade * 0.25), 0.75, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: 1 - fade * 0.5), 0.5, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: invisibleThreshold), 0, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: invisibleThreshold / 2), 0, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: 0), 0, accuracy: 0.0001)
    XCTAssertEqual(RowInsertionAnimation.removalOpacity(for: -0.2), 0, accuracy: 0.0001)
  }

  func testRemovalHiddenFromInteractionImmediatelyOnceRemovalStarts() {
    XCTAssertFalse(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: 1.2))
    XCTAssertFalse(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: 1))

    XCTAssertTrue(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: 0.999))
    XCTAssertTrue(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: 0.8))
    XCTAssertTrue(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: 0.6))
    XCTAssertTrue(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: 0))
    XCTAssertTrue(RowInsertionAnimation.isRemovalHiddenFromInteraction(for: -0.1))
  }

  @MainActor
  func testDetailMediaShelfShowsMatchesNonEmptyItems() async {
    let paginator = Paginator<MediaInfo>(
      apiService: APIService.isolatedTestingInstance(),
      threshold: 10,
      fetcher: { _ in [MediaInfo(title: "测试影片", type: "电影", year: "2026")] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )
    XCTAssertFalse(DetailMediaShelf.shows(paginator))

    await paginator.refresh()
    XCTAssertTrue(DetailMediaShelf.shows(paginator))

    paginator.clear()
    XCTAssertFalse(DetailMediaShelf.shows(paginator))
  }
}
