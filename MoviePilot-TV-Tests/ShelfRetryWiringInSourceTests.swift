import XCTest

@testable import MoviePilot_TV

/// 接线守卫：行尾重试与网格自动重试没有可直接调用的 UI 入口，只能锁住源码里的接线。
/// 这些用例只证明接线存在、传的是哪个分页器，不证明焦点可达或实际渲染。
final class ShelfRetryWiringInSourceTests: XCTestCase {
  func testDetailShelvesPassTheirOwnPaginatorInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    for paginator in [
      "recommendPaginator", "doubanRecommendPaginator", "sourceRecommendPaginator", "similarPaginator",
    ] {
      XCTAssertTrue(
        source.contains("tail: viewModel.shelfTail(for: viewModel.\(paginator))"),
        "\(paginator) 没有把自己的行尾状态传给货架")
      XCTAssertTrue(
        source.contains("onRetry: { viewModel.retryShelf(viewModel.\(paginator)) }"),
        "\(paginator) 的重试没有接到自己的分页器")
    }
    let credits = try Self.source(at: "MoviePilot-TV/Views/Components/DetailCreditsRow.swift")
    XCTAssertTrue(credits.contains("ShelfRetryTail(height: 315)"), "演员行没有行尾重试")
    XCTAssertTrue(
      source.contains("castTail: viewModel.shelfTail(for: viewModel.actorsPaginator)")
        && source.contains("onRetryCast: { viewModel.retryShelf(viewModel.actorsPaginator) }"),
      "演员行的重试没有接到演员分页器")
    XCTAssertTrue(
      source.contains("RowLoadingTail(height: DoubanDiscussionCard.cardHeight, footerHeight: 0)"),
      "豆瓣讨论行的加载尾巴没有去掉文字槽")
    XCTAssertTrue(
      source.contains("ShelfRetryTail(height: DoubanDiscussionCard.cardHeight, footerHeight: 0)"),
      "豆瓣讨论行的行尾重试没有共用组件或没去掉文字槽")
    XCTAssertTrue(source.contains("viewModel.retryDoubanDiscussionNextPage()"))
  }

  func testSearchRowsRenderRetryTailInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SearchView.swift")
    XCTAssertTrue(source.contains("ShelfRetryTail(height: 384)"), "媒体结果行没有行尾重试")
    XCTAssertTrue(source.contains("ShelfRetryTail(height: 315)"), "人物结果行没有行尾重试")
    XCTAssertTrue(source.contains("viewModel.retryRow(paginator)"))
    XCTAssertTrue(source.contains("viewModel.retryRow(personPaginator)"))
  }

  func testGridsRetryAutomaticallyAtTailInSource() throws {
    let expectations: [(page: String, paginator: String)] = [
      ("RecommendView", "paginator"),
      ("ExploreView", "paginator"),
      ("CollectionDetailView", "viewModel.paginator"),
      ("PersonDetailView", "viewModel.paginator"),
    ]
    for item in expectations {
      let source = try Self.source(at: "MoviePilot-TV/Views/Pages/\(item.page).swift")
      XCTAssertTrue(
        source.contains("startLoadMoreOrRetryAfterError"),
        "\(item.page) 的网格触底没有走失败自动重试")
      XCTAssertTrue(
        source.contains("hasError: \(item.paginator).hasError"),
        "\(item.page) 没有把首屏失败传进网格")
      XCTAssertTrue(
        source.contains("\(item.paginator).startRefresh()"),
        "\(item.page) 的首屏重试没有重新加载")
    }
  }

  func testGridOnlyShowsRetryWhenFirstPageFailsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Components/MediaGridView.swift")
    XCTAssertTrue(source.contains("if hasError {"), "首屏失败没有和空数据分开")
    XCTAssertTrue(source.contains("Button(\"重试\", action: onRetry)"))
  }

  func testPageActivityWiringInSource() throws {
    for page in ["RecommendView", "ExploreView"] {
      let source = try Self.source(at: "MoviePilot-TV/Views/Pages/\(page).swift")
      XCTAssertTrue(
        source.contains(
          "viewModel.setPageActive(isSelected)\n      guard isSelected else { return }"),
        "\(page) 的页面活动状态没有在提前返回之前传下去")
    }
    for page in ["CollectionDetailView", "PersonDetailView"] {
      let source = try Self.source(at: "MoviePilot-TV/Views/Pages/\(page).swift")
      XCTAssertTrue(source.contains("viewModel.setPageActive(true)"), "\(page) 没有在出现时打开")
      XCTAssertTrue(source.contains("viewModel.setPageActive(false)"), "\(page) 没有在离场时关掉")
    }
    for viewModel in ["RecommendViewModel", "ExploreViewModel"] {
      let source = try Self.source(at: "MoviePilot-TV/ViewModels/\(viewModel).swift")
      XCTAssertTrue(
        source.contains("paginator?.isAutoRetryWakeUpAllowed = active"),
        "\(viewModel) 没有把活动状态写到当前分页器")
      XCTAssertTrue(
        source.contains("newPaginator.isAutoRetryWakeUpAllowed = isPageActive"),
        "\(viewModel) 重建分页器后没有恢复活动状态")
    }
    for viewModel in ["CollectionDetailViewModel", "PersonDetailViewModel"] {
      let source = try Self.source(at: "MoviePilot-TV/ViewModels/\(viewModel).swift")
      XCTAssertTrue(
        source.contains("isAutoRetryWakeUpAllowed = active"),
        "\(viewModel) 没有把活动状态写到分页器")
    }
  }

  func testOnlyGridsEnableScheduledAutoRetryInSource() throws {
    for viewModel in [
      "RecommendViewModel", "ExploreViewModel", "CollectionDetailViewModel", "PersonDetailViewModel",
    ] {
      let source = try Self.source(at: "MoviePilot-TV/ViewModels/\(viewModel).swift")
      XCTAssertTrue(
        source.contains("scheduledAutoRetryEnabled = true"),
        "\(viewModel) 没有显式启用定时自动重试")
    }
    for viewModel in ["MediaDetailViewModel", "SearchViewModel", "TransferHistoryViewModel"] {
      let source = try Self.source(at: "MoviePilot-TV/ViewModels/\(viewModel).swift")
      XCTAssertFalse(
        source.contains("scheduledAutoRetryEnabled = true"),
        "\(viewModel) 应保持原有分页行为，不启用定时自动重试")
    }
  }

  private static func source(at path: String) throws -> String {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: repositoryRoot.appendingPathComponent(path))
  }
}
