import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// Sheet 设置面板里几处布局规则：按实际排版量尺寸，不靠源码字符串。
@MainActor
final class SheetSettingsLayoutTests: XCTestCase {
  private func fittingSize<V: View>(_ view: V) -> CGSize {
    UIHostingController(rootView: view)
      .sizeThatFits(in: CGSize(width: 1000, height: 1000))
  }

  /// 滚动区要铺满整个面板，往下翻时内容在面板边缘才被截断，不在中间留空带。
  func testScrollingSheetsReachPanelEdges() async throws {
    let blocks = (1...30).map { ReadingBlock("第 \($0) 段。" + String(repeating: "很长的正文。", count: 20)) }
    let sheets: [(String, AnyView)] = [
      ("阅读面板", AnyView(ReadingSheet(title: "标题", blocks: blocks))),
      ("整理预览", AnyView(ReorganizePreviewSheet(preview: ManualTransferPreviewData(
        summary: .init(total: 12, success: 12, failed: 0), items: previewItems, message: nil)))),
      ("高度跟着内容走", AnyView(
        ScrollView { Color.clear.frame(height: 2000) }.frame(width: 800).sheetPanelHugsHeight())),
    ]
    for (name, sheet) in sheets {
      let (panel, scroll) = try await presentedFrames(sheet)
      XCTAssertEqual(scroll.minY, panel.minY, accuracy: 0.5, name)
      XCTAssertEqual(scroll.maxY, panel.maxY, accuracy: 0.5, name)
      XCTAssertEqual(panel.height, 920, accuracy: 0.5, "\(name)：面板大小不变")
    }
  }

  /// 失败说明很长时，翻下去再翻回第一条，标题和统计也要回到屏内。它们不接焦点，没法单独翻过去。
  func testPreviewReturnsToTitleUnderLongMessage() async throws {
    let message = (1...5).map { "第 \($0) 行说明" }.joined(separator: "\n")
    let sheet = ReorganizePreviewSheet(preview: ManualTransferPreviewData(
      summary: .init(total: 12, success: 7, failed: 5), items: previewItems, message: message))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = CardFocusWindow(windowScene: scene)
    let host = FocusScrollHost(rootView: sheet.frame(height: 920))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      previous?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    for _ in 0..<60 where !host.appeared || system.focusedItem == nil { try await Task.sleep(for: .milliseconds(50)) }
    let scroll = try XCTUnwrap(scrollView(in: host.view))
    /// 焦点移到相邻的一条，等滚动停稳后返回停下的位置。滚出去的行会被回收，只能按当前焦点找相邻的行。
    func move(down: Bool) async throws -> CGFloat {
      let focused = try XCTUnwrap(system.focusedItem.flatMap { HorizontalFocusVisibility.frame(of: $0, in: scroll) })
      let all = rows(in: scroll)
      let next = down ? all.first { $0.y > focused.minY + 5 } : all.last { $0.y < focused.minY - 5 }
      window.focus(try XCTUnwrap(next).item)
      var (last, still) = (CGFloat.nan, 0)
      for _ in 0..<60 where still < 5 {
        try await Task.sleep(for: .milliseconds(50))
        still = scroll.contentOffset.y == last ? still + 1 : 0
        last = scroll.contentOffset.y
      }
      return last
    }
    var top: CGFloat = 0
    for _ in 1...7 { top = try await move(down: true) }
    XCTAssertGreaterThan(top, 400, "先翻到看不见顶部说明")
    for _ in 1...7 { top = try await move(down: false) }
    XCTAssertLessThan(top, 2)
  }

  private var previewItems: [ManualTransferPreviewItem] {
    (1...12).map {
      ManualTransferPreviewItem(
        source: "/downloads/\($0).mkv", target: "/media/\($0).mkv", target_dir: nil, success: true, message: nil,
        type: nil, title: nil, season: nil, episode: nil, episode_end: nil, part: nil, org_string: nil,
        apply_words: nil, resource_team: nil, customization: nil)
    }
  }

  /// 滚动区里能接焦点的行，从上到下。
  private func rows(in scroll: UIScrollView) -> [(item: any UIFocusItem, y: CGFloat)] {
    CardFocusWindow.cards(in: scroll).filter(\.canBecomeFocused)
      .compactMap { item in HorizontalFocusVisibility.frame(of: item, in: scroll).map { (item, $0.minY) } }
      .sorted { $0.y < $1.y }
  }

  private func scrollView(in view: UIView) -> UIScrollView? {
    (view as? UIScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
  }

  private func presentedFrames(_ sheet: AnyView) async throws -> (panel: CGRect, scroll: CGRect) {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let root = UIHostingController(rootView: Color.black.sheet(isPresented: .constant(true)) { sheet })
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer {
      root.dismiss(animated: false)
      window.isHidden = true
      previous?.makeKey()
    }
    for _ in 0..<100 {
      try await Task.sleep(for: .milliseconds(50))
      guard let presented = root.presentedViewController, !presented.isBeingPresented,
        let scroll = scrollView(in: presented.view) else { continue }
      return (presented.view.convert(presented.view.bounds, to: nil), scroll.convert(scroll.bounds, to: nil))
    }
    return try XCTUnwrap(nil, "面板没有打开")
  }

  /// 加载中插入的转圈图标不能把按钮撑高：有图标、没图标的按钮，加载前后高度都一样。
  func testActionButtonKeepsHeightWhileLoading() {
    for systemImage in [nil, AppSymbol.reorganize] {
      let idle = fittingSize(
        SheetActionButton(
          title: "预览整理结果", systemImage: systemImage, loadingTitle: "预览中", isLoading: false
        ) {}
        .frame(width: 440))
      let loading = fittingSize(
        SheetActionButton(
          title: "预览整理结果", systemImage: systemImage, loadingTitle: "预览中", isLoading: true
        ) {}
        .frame(width: 440))
      XCTAssertEqual(loading.height, idle.height, "systemImage: \(systemImage ?? "nil")")
    }
  }

  /// 图标位转圈只叠在图标上、不参与布局：加载前后槽位尺寸完全一致，不会撑高按钮或行。
  func testLoadingIconKeepsIconSlotSize() {
    for systemImage in [AppSymbol.subscribe, AppSymbol.link, AppSymbol.account] {
      let idle = fittingSize(LoadingIcon(systemImage: systemImage, isLoading: false))
      let loading = fittingSize(LoadingIcon(systemImage: systemImage, isLoading: true))
      XCTAssertEqual(loading, idle, "systemImage: \(systemImage)")
    }
  }

  /// 整行输入框：项名和内容在框里放得下才显示项名，放不下（长识别词）只显示内容；没填内容不显示。
  func testInlineTitleOnlyShowsWhenTitleAndTextFit() {
    let font = UIFont.preferredFont(forTextStyle: .body)
    let width: CGFloat = 488

    XCTAssertTrue(
      SheetInlineTextField.showsTitle(title: "总集数", text: "6", font: font, fieldWidth: width))
    XCTAssertFalse(
      SheetInlineTextField.showsTitle(title: "总集数", text: "", font: font, fieldWidth: width))
    XCTAssertFalse(
      SheetInlineTextField.showsTitle(
        title: "自定义识别词",
        text: "第(\\d+)集 => {[tmdbid=12345;type=tv;s=1;e=\\1]}",
        font: font, fieldWidth: width))
    // 宽度还没量出来时不显示，避免先叠在一起再消失。
    XCTAssertFalse(
      SheetInlineTextField.showsTitle(title: "总集数", text: "6", font: font, fieldWidth: 0))
  }

  /// 普通输入框（没有项名）保持 UIKit 默认的文字区域，只有整行输入框才改缩进。
  func testPlainNoBlurTextFieldKeepsDefaultTextRect() {
    let bounds = CGRect(x: 0, y: 0, width: 600, height: 66)
    let plain = NoBlurTextField(frame: bounds)
    let reference = UITextField(frame: bounds)
    XCTAssertEqual(plain.textRect(forBounds: bounds), reference.textRect(forBounds: bounds))
    XCTAssertEqual(
      plain.placeholderRect(forBounds: bounds), reference.placeholderRect(forBounds: bounds))

    let inline = NoBlurTextField(frame: bounds)
    inline.font = UIFont.systemFont(ofSize: 30, weight: .medium)
    inline.inlineTitle = "指定季"
    XCTAssertEqual(
      inline.textRect(forBounds: bounds).minX, SheetInlineTextField.horizontalInset)

    inline.text = "3"
    inline.refreshInlineTitle()
    // 显示项名时，内容从项名右边开始，不会压到项名上。
    XCTAssertGreaterThan(
      inline.textRect(forBounds: bounds).minX, SheetInlineTextField.horizontalInset)
  }

  // MARK: - 出错提示的保留规则

  /// 重试：ViewModel 先清掉原因、再进入忙碌；忙的时候继续显示原来的提示和「重试」，
  /// 忙完没有新的出错就消失。
  func testRetainedMessageStaysDuringRetryAndClearsAfterSuccess() {
    var retention = SheetMessageRetention()
    retention.update(current: "加载失败", hasRetry: true, isBusy: false)
    XCTAssertEqual(retention.shownMessage(current: "加载失败", isBusy: false), "加载失败")

    retention.update(current: nil, hasRetry: false, isBusy: true)
    XCTAssertEqual(retention.shownMessage(current: nil, isBusy: true), "加载失败")
    XCTAssertTrue(retention.showsRetry(current: nil, currentHasRetry: false))

    retention.update(current: nil, hasRetry: false, isBusy: false)
    XCTAssertNil(retention.shownMessage(current: nil, isBusy: false))
    XCTAssertNil(retention.retainedMessage)
  }

  /// 重试后又出错：显示新的原因。
  func testRetainedMessageIsReplacedByNewFailure() {
    var retention = SheetMessageRetention()
    retention.update(current: "加载失败", hasRetry: true, isBusy: false)
    retention.update(current: nil, hasRetry: false, isBusy: true)
    retention.update(current: "网络超时", hasRetry: true, isBusy: false)
    XCTAssertEqual(retention.shownMessage(current: "网络超时", isBusy: false), "网络超时")
  }

  /// 用户自己把问题改好（不在忙时提示变空），保留的旧提示一起忘掉；
  /// 之后按主按钮进入忙碌，不会把已经解决的提示翻出来。
  func testResolvedMessageIsNotShownAgainOnNextBusyPeriod() {
    var retention = SheetMessageRetention()
    retention.update(current: "请填写媒体 ID", hasRetry: false, isBusy: false)
    retention.update(current: nil, hasRetry: false, isBusy: false)
    XCTAssertNil(retention.retainedMessage)

    retention.update(current: nil, hasRetry: false, isBusy: true)
    XCTAssertNil(retention.shownMessage(current: nil, isBusy: true))
  }

  /// 不能重试的提示（如整理失败）在忙的时候保留，但不会凭空多出「重试」。
  func testRetainedMessageKeepsItsRetryAvailability() {
    var retention = SheetMessageRetention()
    retention.update(current: "整理没有开始", hasRetry: false, isBusy: false)
    retention.update(current: nil, hasRetry: false, isBusy: true)
    XCTAssertEqual(retention.shownMessage(current: nil, isBusy: true), "整理没有开始")
    XCTAssertFalse(retention.showsRetry(current: nil, currentHasRetry: false))
  }

  /// 搜索页「最佳结果」和查询媒体 ID 的卡片第二行用同一种写法：类型 · 年份 · 来源，缺的项跳过。
  func testBestResultCardSubtitleUsesTypeYearAndSource() throws {
    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from: Data(#"{"tmdb_id":1,"title":"七王国的骑士","year":"2026","type":"电视剧","source":"themoviedb"}"#.utf8))
    XCTAssertEqual(BestResultCard.mediaSubtitle(for: media), "电视剧 · 2026 · TMDB")

    let noYear = try JSONDecoder().decode(
      MediaInfo.self, from: Data(#"{"douban_id":"2","title":"无年份","type":"电影","source":"douban"}"#.utf8))
    XCTAssertEqual(BestResultCard.mediaSubtitle(for: noYear), "电影 · 豆瓣")
  }
}
