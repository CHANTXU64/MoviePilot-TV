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
    XCTAssertTrue(source.contains("ShelfRetryTail(height: 315)"), "演员行没有行尾重试")
    XCTAssertTrue(
      source.contains("viewModel.retryShelf(viewModel.actorsPaginator)"),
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
    XCTAssertTrue(source.contains("paginator?.startRetryAfterError()"))
    XCTAssertTrue(source.contains("viewModel.personPaginator?.startRetryAfterError()"))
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

  func testTabPagesGateScheduledRetryInSource() throws {
    for page in ["RecommendView", "ExploreView"] {
      let source = try Self.source(at: "MoviePilot-TV/Views/Pages/\(page).swift")
      XCTAssertTrue(
        source.contains("viewModel.setPageActive(isSelected)"),
        "\(page) 没有把页面活动状态传给分页器")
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
    let detail = try Self.source(at: "MoviePilot-TV/ViewModels/MediaDetailViewModel.swift")
    XCTAssertFalse(
      detail.contains("scheduledAutoRetryEnabled = true"),
      "详情页应保持手动重试，不启用定时自动重试")
  }

  private static func source(at path: String) throws -> String {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: repositoryRoot.appendingPathComponent(path))
  }
}
