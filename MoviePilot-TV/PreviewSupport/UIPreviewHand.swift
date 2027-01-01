#if DEBUG
  import SwiftUI

  /// 场景打开后替用户做的一步，用来到达首屏以外的画面：菜单、面板、确认框、播放控制条。
  /// 按画面上的名字找控件，和 VoiceOver 读到的一样，正式代码不用留入口。
  enum UIPreviewStep {
    /// 按下名字里有这段文字的按钮。
    case press(String)
    /// 切换分段控件或搜索范围。
    case segment(String)
    /// 切到标签栏的另一页。
    case tab(ContentViewModel.Tab)
    /// 打开卡片的长按菜单，或点开下拉菜单。
    case menu(String)
    /// 在写着这个提示的输入框里输入；不写提示就是系统搜索框。
    case type(String, into: String? = nil)
    /// 像遥控器那样把焦点移几下。
    case move(UIFocusHeading, times: Int = 1)
    /// 在焦点所在的控件上按遥控器的确定键。只给用手势接按键、`press` 按不动的控件用。
    case select
    /// 叫出播放控制条；带名字时打开那个面板。
    case player(String? = nil)
    /// 等影片播到这一秒。
    case played(Double)
    /// 跳到这一秒接着播。
    case seek(Double)
    /// 在进度条上拖这么多秒，负数往回，停住不松手。只有刚播过的位置有预览小图。
    case scrub(Double)
    /// 等画面上出现这段文字，最多一分钟。用来等重试完、播放中断这类要过一阵才有的画面。
    case see(String)
    case wait(Double)
  }

  @MainActor
  enum UIPreviewHand {
    static func perform(_ steps: [UIPreviewStep], in viewModel: ContentViewModel) async {
      guard !steps.isEmpty else { return }
      let wasEnabled = accessibilityTree(isEnabled: true)
      defer { _ = accessibilityTree(isEnabled: wasEnabled) }
      for step in steps {
        if case .tab(let tab) = step { viewModel.selectedTab = tab }
        guard await waitUntilDone(step) else {
          guard !Task.isCancelled else { return }
          let names = buttons().compactMap(\.accessibilityLabel).filter { !$0.isEmpty }
          UIPreviewReport.problem("这一步没做成：\(step)。画面上有：\(names.joined(separator: "｜"))")
          return
        }
        // 等转场做完，下一步才点得到新画面。
        try? await Task.sleep(for: .milliseconds(900))
      }
    }

    /// 刚打开的二级页还没有能停的控件时，焦点留在标签栏上；这时往下移会落到别处。
    static func waitForPageFocus() async {
      for _ in 0..<20 {
        if let focused = focusedItem, !(focused is UITabBar), !NSStringFromClass(Swift.type(of: focused)).contains("TabBar") { return }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }

    private static var focusedItem: (any UIFocusItem)? {
      windows.lazy.compactMap { UIFocusSystem.focusSystem(for: $0)?.focusedItem }.first
    }

    /// 内容或系统的辅助功能可能还在加载，默认最多等十秒。画面还在切换时按下去，App 可能不理会，所以也等它切完。
    private static func retry(for seconds: Int = 10, _ action: () -> Bool) async -> Bool {
      for _ in 0..<(seconds * 4) {
        if !controllers().contains(where: { $0.transitionCoordinator != nil }), action() { return true }
        try? await Task.sleep(for: .milliseconds(250))
        if Task.isCancelled { return false }
      }
      return false
    }

    private static func waitUntilDone(_ step: UIPreviewStep) async -> Bool {
      switch step {
      case .wait(let seconds):
        try? await Task.sleep(for: .seconds(seconds))
        return true
      case .move(let heading, let times):
        let start = focusedItem
        for index in 0..<times {
          // 页面刚出来时那个方向可能还没有能停的控件，第一下没动就再按。
          for _ in 0..<(index == 0 ? 10 : 1) {
            guard await retry({ moveFocus(heading) }) else { return false }
            try? await Task.sleep(for: .milliseconds(450))
            if focusedItem !== start { break }
          }
        }
        return focusedItem !== start
      case .menu(let name):
        // 卡片刚出来时系统可能不理会，没弹出来就再按一次。
        for _ in 0..<4 {
          guard await retry({ element(name).map(openMenu) ?? false }) else { return false }
          if await retry(for: 2, { !menus.isEmpty }) { return true }
        }
        return false
      case .see(let text):
        return await retry(for: 60) { elements().contains { $0.accessibilityLabel?.contains(text) == true } }
      case .played(let seconds):
        return await retry(for: 60) { (player?.mediaSession?.seconds.seconds ?? 0) >= seconds }
      case .select:
        guard pressSelect(isDown: true) else { return false }
        try? await Task.sleep(for: .milliseconds(80))
        return pressSelect(isDown: false)
      case .seek(let seconds):
        return await retry { player?.mediaSession?.seek(to: .seconds(seconds)) == true }
      case .scrub(let seconds):
        guard await retry(showPlayerControls), await retry({
          player?.beginScrub()
          return player?.isScrubbing == true
        }) else { return false }
        player?.moveScrub(by: .seconds(seconds))
        return true
      case .player(let panel):
        guard await retry(showPlayerControls) else { return false }
        guard let panel else { return true }
        return await openPlayerPanel(panel)
      default: return await retry { perform(step) }
      }
    }

    private static func perform(_ step: UIPreviewStep) -> Bool {
      switch step {
      case .press(let name): chooseMenuItem(name) ?? answerAlert(name) ?? button(name)?.accessibilityActivate() ?? false
      case .segment(let name): selectSegment(name)
      case .type(let text, let prompt): type(text, into: prompt)
      case .tab, .menu, .move, .player, .played, .select, .seek, .scrub, .see, .wait: true
      }
    }

    // MARK: - 找控件

    /// SwiftUI 只在有辅助功能在用时才生成辅助功能树。返回原来的状态，用完要还原。
    private static func accessibilityTree(isEnabled: Bool) -> Bool {
      let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
      guard let get = dlsym(library, "_AXSAutomationEnabled"), let set = dlsym(library, "_AXSSetAutomationEnabled") else {
        UIPreviewReport.problem("系统没有自动化开关，场景里的步骤不会执行")
        return false
      }
      let previous = unsafeBitCast(get, to: (@convention(c) () -> Int32).self)() != 0
      unsafeBitCast(set, to: (@convention(c) (Int32) -> Void).self)(isEnabled ? 1 : 0)
      return previous
    }

    private static var windows: [UIWindow] {
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).filter { !$0.isHidden }
    }

    private static func elements(in roots: [UIView] = windows) -> [NSObject] {
      var found: [NSObject] = []
      var seen: Set<ObjectIdentifier> = []
      func walk(_ object: NSObject) {
        // 标签栏只能靠移动焦点切换，它的「搜索」「订阅」又常和页面里的按钮同名。
        guard !(object is UITabBar), seen.insert(ObjectIdentifier(object)).inserted else { return }
        found.append(object)
        // 有的容器只报出一部分元素，搜索页的结果和弹出的菜单要从子视图里找。
        (object.accessibilityElements as? [NSObject])?.forEach(walk)
        (object as? UIView)?.subviews.forEach(walk)
      }
      roots.forEach(walk)
      return found
    }

    private static func buttons(in roots: [UIView] = windows) -> [NSObject] {
      elements(in: roots).filter { $0.accessibilityTraits.contains(.button) && !$0.accessibilityTraits.contains(.notEnabled) }
    }

    /// 面板和弹窗底下的页面也有同名按钮，开着时只在它们里面找。
    private static func button(_ name: String) -> NSObject? { first(name, in: buttons(in: reachable)) }

    /// 下拉菜单不一定报成按钮，按钮里没有就在所有元素里找。
    private static func element(_ name: String) -> NSObject? {
      button(name) ?? first(name, in: elements(in: reachable))
    }

    /// 用户这时够得到的画面：最上面的面板或弹窗，没有就是整个界面。
    private static var reachable: [UIView] {
      let top = topmostControllers.compactMap(\.view)
      return top.isEmpty ? windows : top
    }

    private static var topmostControllers: [UIViewController] {
      windows.compactMap { window in
        var top = window.rootViewController?.presentedViewController
        while let next = top?.presentedViewController { top = next }
        // 搜索页的系统搜索框一直这样挂着，不是面板。
        return top is UISearchController ? nil : top
      }
    }

    /// 名字完全相同的优先，再找包含的。
    private static func first(_ name: String, in all: [NSObject]) -> NSObject? {
      all.first { $0.accessibilityLabel == name } ?? all.first { $0.accessibilityLabel?.contains(name) == true }
    }

    private static func views<View: UIView>(_: View.Type, in roots: [UIView] = windows) -> [View] {
      func walk(_ view: UIView) -> [View] { [view as? View].compactMap(\.self) + view.subviews.flatMap(walk) }
      return roots.flatMap(walk)
    }

    private static func controllers() -> [UIViewController] {
      func walk(_ controller: UIViewController?) -> [UIViewController] {
        guard let controller else { return [] }
        return [controller] + controller.children.flatMap(walk) + walk(controller.presentedViewController)
      }
      return windows.flatMap { walk($0.rootViewController) }
    }

    // MARK: - 动作

    private static func selectSegment(_ name: String) -> Bool {
      for control in views(UISegmentedControl.self) {
        // 带图标的分段是画成一张图的，名字写在图上。
        guard let index = (0..<control.numberOfSegments).first(where: {
          (control.titleForSegment(at: $0) ?? control.imageForSegment(at: $0)?.accessibilityLabel) == name
        }) else { continue }
        control.selectedSegmentIndex = index
        control.sendActions(for: .valueChanged)
        return true
      }
      return false
    }

    private static func openMenu(at target: NSObject) -> Bool {
      let selector = NSSelectorFromString("_presentMenuAtLocation:")
      let center = CGPoint(x: target.accessibilityFrame.midX, y: target.accessibilityFrame.midY)
      func menu(in roots: [UIView]) -> (UIView, UIContextMenuInteraction)? {
        let menus = views(UIView.self, in: roots).flatMap { view in
          view.interactions.compactMap { $0 as? UIContextMenuInteraction }.map { (view, $0) }
        }
        // 下拉菜单装在控件自己身上，卡片的长按菜单装在整页的容器上；先试小的。
        return menus.filter { view, menu in
          view.bounds.contains(view.convert(center, from: nil)) && menu.responds(to: selector)
        }.min { $0.0.bounds.width < $1.0.bounds.width }
      }
      guard let (view, menu) = menu(in: reachable) else { return false }
      typealias Present = @convention(c) (AnyObject, Selector, CGPoint) -> Void
      unsafeBitCast(menu.method(for: selector), to: Present.self)(menu, selector, view.convert(center, from: nil))
      return true
    }

    private static var menus: [UIView] {
      views(UIView.self).filter { NSStringFromClass(Swift.type(of: $0)) == "_UIContextMenuView" }
    }

    /// 菜单开着时按的是菜单里的一项；没有菜单时返回 nil。
    private static func chooseMenuItem(_ name: String) -> Bool? {
      let menus = menus
      guard !menus.isEmpty else { return nil }
      let visible = NSSelectorFromString("visibleMenus")
      let choose = NSSelectorFromString("_handleSelectionForElement:")
      for view in menus where view.responds(to: visible) && view.responds(to: choose) {
        // 打开了子菜单时，最后一个是最上面的。
        let opened = view.perform(visible)?.takeUnretainedValue() as? [UIMenu] ?? []
        guard let item = opened.reversed().lazy.compactMap({ menuItem(name, in: $0) }).first else { continue }
        view.perform(choose, with: item)
        return true
      }
      return false
    }

    /// 弹窗开着时按的是弹窗里的按钮；没有弹窗时返回 nil。
    private static func answerAlert(_ name: String) -> Bool? {
      let choose = NSSelectorFromString("_dismissWithAction:")
      guard let alert = topmostControllers.lazy.compactMap({ $0 as? UIAlertController }).first, alert.responds(to: choose) else { return nil }
      guard let action = alert.actions.first(where: { $0.title == name }) else { return false }
      alert.perform(choose, with: action)
      return true
    }

    private static func menuItem(_ name: String, in menu: UIMenu) -> UIMenuElement? {
      for child in menu.children {
        if child.title == name { return child }
        // 分隔线隔开的几组也是子菜单，直接显示在同一层。
        if let group = child as? UIMenu, group.options.contains(.displayInline), let item = menuItem(name, in: group) { return item }
      }
      return nil
    }

    /// 走辅助功能的移动焦点，和按方向键一样由焦点引擎决定落点。
    private static func moveFocus(_ heading: UIFocusHeading) -> Bool {
      let selector = NSSelectorFromString("_accessibilityMoveFocusWithHeading:byGroup:")
      let application = UIApplication.shared
      guard application.responds(to: selector) else { return false }
      typealias Move = @convention(c) (AnyObject, Selector, UInt, Bool) -> Bool
      _ = unsafeBitCast(application.method(for: selector), to: Move.self)(application, selector, heading.rawValue, false)
      return true
    }

    /// 键盘的回车在 tvOS 上就是确定键，事件从系统收按键的入口进来。
    private static func pressSelect(isDown: Bool) -> Bool {
      typealias Create = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, Bool, UInt32) -> Unmanaged<AnyObject>?
      typealias Address = @convention(c) (AnyObject, UInt32, Bool, Bool, CFString?, Double, Float) -> Void
      let enqueue = NSSelectorFromString("_enqueueHIDEvent:"), context = NSSelectorFromString("_contextId")
      let input = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
      let routing = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW)
      guard let create = dlsym(input, "IOHIDEventCreateKeyboardEvent"), let address = dlsym(routing, "BKSHIDEventSetDigitizerInfo"),
        let window = windows.first(where: \.isKeyWindow), window.responds(to: context), UIApplication.shared.responds(to: enqueue),
        let event = unsafeBitCast(create, to: Create.self)(nil, mach_absolute_time(), 7, 0x28, isDown, 0)?.takeRetainedValue()
      else { return false }
      let id = unsafeBitCast(window.method(for: context), to: (@convention(c) (AnyObject, Selector) -> UInt32).self)(window, context)
      unsafeBitCast(address, to: Address.self)(event, id, false, false, nil, 0, 0)
      UIApplication.shared.perform(enqueue, with: event)
      return true
    }

    private static func type(_ text: String, into prompt: String?) -> Bool {
      if let prompt {
        let fields = views(UITextField.self)
        guard let field = fields.first(where: { $0.placeholder == prompt || $0.accessibilityLabel == prompt }) else { return false }
        field.text = text
        field.sendActions(for: .editingChanged)
        return true
      }
      let search = controllers().lazy.compactMap {
        $0 as? UISearchController ?? ($0 as? UISearchContainerViewController)?.searchController
      }.first
      guard let search else { return false }
      search.searchBar.text = text
      return true
    }

    private static var player: VideoPlayer.ViewState? {
      controllers().lazy.compactMap { $0 as? VideoPlayer.UIContainerViewController }.first?.viewState
    }

    private static func showPlayerControls() -> Bool {
      player?.showControls()
      return player?.isPresentingControls == true
    }

    /// 和遥控器一样：从进度条往下到面板标签，再往右移到那一个；焦点停住半秒才换面板。
    private static func openPlayerPanel(_ title: String) async -> Bool {
      guard await retry({ player?.supplements.contains { $0.displayTitle == title } == true }) else { return false }
      for _ in 0..<12 {
        guard let state = player, !Task.isCancelled else { return false }
        if state.selectedSupplement?.displayTitle == title { return true }
        _ = moveFocus(state.isPresentingSupplement ? .right : .down)
        try? await Task.sleep(for: .milliseconds(900))
      }
      return false
    }
  }
#endif
