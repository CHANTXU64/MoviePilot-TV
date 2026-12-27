import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfHandoffDiagnosticsTests: XCTestCase {
  /// 测试里没有窗口，用可注入的 `presentedViewController` 覆盖替代真实 present。
  private final class StubPresentingController: UIViewController {
    var stubPresented: UIViewController?
    override var presentedViewController: UIViewController? { stubPresented }
  }

  /// UIKit 会拦截/归一化直接写入 `UIView.bounds` 的非法矩形，用只读覆写直接验证描述函数的防陷阱路径。
  private final class StubBoundsView: UIView {
    var stubBounds: CGRect?
    override var bounds: CGRect {
      get { stubBounds ?? super.bounds }
      set { super.bounds = newValue }
    }
  }

  func testFirstPresentedControllerIgnoresCleanTree() {
    let root = UIViewController()
    root.addChild(UIViewController())
    XCTAssertNil(PresentationReadyAction.firstPresentedController(in: root))
  }

  /// 旧日志实现按 depth <= 8 截断，深层子控制器上的模态会“判有又说无”。
  /// 逐层嵌套 12 层后必须仍能命中。
  func testFirstPresentedControllerFindsModalDeeperThanEightLevels() {
    let root = UIViewController()
    var current = root
    for _ in 0..<12 {
      let child = UIViewController()
      current.addChild(child)
      current = child
    }
    let host = StubPresentingController()
    host.stubPresented = UIViewController()
    current.addChild(host)
    XCTAssertNotNil(PresentationReadyAction.firstPresentedController(in: root))
  }

  func testFirstPresentedControllerReturnsPresentedControllerNotHost() {
    let root = StubPresentingController()
    let presented = UIViewController()
    root.stubPresented = presented
    XCTAssertTrue(PresentationReadyAction.firstPresentedController(in: root) === presented)
  }

  private final class StubSearchController: UISearchController {
    var stubPresented: UIViewController?
    override var presentedViewController: UIViewController? { stubPresented }
  }

  /// 搜索页的搜索控制器离开后仍被 present 着，不能当成弹窗，否则设置返回键和主屏卡片一直被挡住。
  func testFirstPresentedControllerIgnoresSearchController() {
    let root = UIViewController()
    let searchPage = StubPresentingController()
    searchPage.stubPresented = StubSearchController(searchResultsController: UIViewController())
    root.addChild(searchPage)
    root.addChild(UIViewController())
    XCTAssertNil(PresentationReadyAction.firstPresentedController(in: root))
  }

  /// 搜索控制器之后和之上的真弹窗仍要找到。
  func testFirstPresentedControllerFindsModalBesideOrAboveSearchController() {
    let root = UIViewController()
    let settingsPage = StubPresentingController()
    let searchPage = StubPresentingController()
    let search = StubSearchController(searchResultsController: UIViewController())
    searchPage.stubPresented = search
    root.addChild(settingsPage)
    root.addChild(searchPage)

    let modal = UIViewController()
    settingsPage.stubPresented = modal
    XCTAssertTrue(PresentationReadyAction.firstPresentedController(in: root) === modal)

    settingsPage.stubPresented = nil
    search.stubPresented = modal
    XCTAssertTrue(PresentationReadyAction.firstPresentedController(in: root) === modal)
  }

  func testDescribingReportsWindowIndexAndUnloadedState() {
    let modal = PresentationReadyAction.PresentedModal(
      windowIndex: 3, controller: UIViewController())
    let text = PresentationReadyAction.describing(modal)
    XCTAssertTrue(text.contains("窗口[3]"), text)
    XCTAssertTrue(text.contains("未加载"), text)
  }

  func testDescribingReportsLoadedBoundsDimensions() {
    let controller = UIViewController()
    controller.loadViewIfNeeded()
    controller.view.bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let modal = PresentationReadyAction.PresentedModal(windowIndex: 0, controller: controller)
    let text = PresentationReadyAction.describing(modal)
    XCTAssertTrue(text.contains("窗口[0]"), text)
    XCTAssertTrue(text.contains("1920x1080"), text)
  }

  /// NaN、无穷大以及 `CGRect.infinite`（greatestFiniteMagnitude，超出 Int.max）
  /// 都不能直接强转 Int，必须安全降级为“无效尺寸”。
  func testDescribingSafelyHandlesInvalidAndOutOfRangeBounds() {
    let invalidRects = [
      CGRect(x: 0, y: 0, width: CGFloat.nan, height: 100),
      CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 100),
      CGRect.infinite,
    ]
    for invalidBounds in invalidRects {
      let controller = UIViewController()
      let view = StubBoundsView()
      controller.view = view
      view.stubBounds = invalidBounds
      let modal = PresentationReadyAction.PresentedModal(windowIndex: 1, controller: controller)
      let text = PresentationReadyAction.describing(modal)
      XCTAssertTrue(text.contains("窗口[1]"), text)
      XCTAssertTrue(text.contains("无效尺寸"), text)
    }
  }

  func testDescribingWithoutModalSaysNone() {
    XCTAssertEqual(PresentationReadyAction.describing(nil), "无")
  }
}
