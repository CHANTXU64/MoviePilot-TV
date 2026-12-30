import SwiftUI

/// 根据实际窗口、模态和导航转场状态交接呈现，不用固定延时猜测动画完成。
struct PresentationReadyAction: UIViewControllerRepresentable {
  let isEnabled: Bool
  var requiresNavigationTop = false
  var cancelsEditing = false
  /// 取消编辑前的动态门禁：返回 false 时保留键盘（订阅/Fork 弹窗登记期间键盘属于用户）。
  /// 逐帧轮询可能早于 SwiftUI 重算 `isEnabled`，所以门禁必须在真正 `endEditing` 之前生效。
  var canCancelEditing: (() -> Bool)? = nil
  /// 呈现就绪前的预检：在 `endEditing` 与模态/转场判定之前执行，用来处理"必须立即放弃"
  /// 的逻辑（例如贵弹窗已经开始呈现）。返回 false 表示本帧不再继续。
  var preflight: (() -> Bool)? = nil
  var contentFocusMatches = false
  var onContentFocus: (() -> Void)? = nil
  /// 只限制呈现就绪后实际执行的请求。关闭再启用时重新计数。
  var maximumAttempts: Int? = nil
  /// 给最后一次请求留出焦点回调的机会，下一次就绪时仍未完成才通知。
  var onAttemptsExhausted: (() -> Void)? = nil
  /// 变化时重置尝试计数和降频状态，用于目标直接切换而未经过关闭的场景。
  var resetID: AnyHashable? = nil
  let action: () -> Void

  func makeUIViewController(context: UIViewControllerRepresentableContext<Self>) -> Controller {
    Controller()
  }

  func updateUIViewController(
    _ controller: Controller, context: UIViewControllerRepresentableContext<Self>
  ) {
    controller.requiresNavigationTop = requiresNavigationTop
    controller.cancelsEditing = cancelsEditing
    controller.canCancelEditing = canCancelEditing
    controller.preflight = preflight
    controller.contentFocusMatches = contentFocusMatches
    controller.onContentFocus = onContentFocus
    controller.maximumAttempts = maximumAttempts
    controller.onAttemptsExhausted = onAttemptsExhausted
    controller.updateResetID(resetID)
    controller.action = action
    controller.setEnabled(isEnabled)
  }

  static func dismantleUIViewController(_ controller: Controller, coordinator: Void) {
    controller.setEnabled(false)
    controller.updateResetID(nil)
    controller.action = nil
    controller.onContentFocus = nil
    controller.onAttemptsExhausted = nil
    controller.preflight = nil
    controller.canCancelEditing = nil
  }

  final class Controller: UIViewController {
    var requiresNavigationTop = false
    var cancelsEditing = false
    var canCancelEditing: (() -> Bool)?
    var preflight: (() -> Bool)?
    var contentFocusMatches = false
    var action: (() -> Void)?
    var onContentFocus: (() -> Void)?
    var maximumAttempts: Int?
    var onAttemptsExhausted: (() -> Void)?
    private var attempts = 0
    private var blockedFrames = 0
    private var resetID: AnyHashable?
    private var displayLink: CADisplayLink?
    private var hasAppeared = false
    private weak var presentationWindow: UIWindow?
    var isCheckingPresentation: Bool { displayLink != nil }

    override func loadView() {
      view = UIView()
      view.isUserInteractionEnabled = false
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      hasAppeared = true
      presentationWindow = view.window
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      hasAppeared = false
    }

    func updateResetID(_ id: AnyHashable?) {
      guard resetID != id else { return }
      resetID = id
      attempts = 0
      blockedFrames = 0
      displayLink?.preferredFramesPerSecond = 30
    }

    func setEnabled(_ enabled: Bool) {
      if enabled, displayLink == nil {
        if let maximumAttempts, attempts >= maximumAttempts { return }
        let link = CADisplayLink(target: FrameObserver(self), selector: #selector(FrameObserver.tick))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        displayLink = link
      } else if !enabled {
        attempts = 0
        blockedFrames = 0
        stopChecking()
      }
    }

    private func stopChecking() {
      displayLink?.invalidate()
      displayLink = nil
    }

    func checkPresentation() {
      // 被模态长时间挡住时低频等待，恢复后再按正常帧率交接。
      if maximumAttempts != nil, blockedFrames < 30 {
        blockedFrames += 1
        if blockedFrames == 30 { displayLink?.preferredFramesPerSecond = 5 }
      }
      // 预检先于窗口守卫、endEditing 和模态/转场判定：取消交接不需要等弹窗关闭，
      // 也不该被"窗口暂时不是 key"挡住。
      if let preflight, !preflight() { return }
      if let window = viewIfLoaded?.window { presentationWindow = window }
      guard let window = presentationWindow, !window.isHidden, window.isKeyWindow
      else { return }
      // 原生键盘可能暂时覆盖根 controller；先结束输入，才等待根页再次出现。
      if PresentationReadyAction.shouldCancelEditing(
        cancelsEditing: cancelsEditing, canCancelEditing: canCancelEditing)
      {
        window.endEditing(true)
      }
      guard hasAppeared, let view = viewIfLoaded, !view.bounds.isEmpty,
        view.window === window
      else { return }
      var ancestor: UIViewController? = self
      var navigationTop: UIViewController?
      while let controller = ancestor {
        guard controller.presentedViewController == nil,
          controller.transitionCoordinator == nil,
          !controller.isBeingDismissed, !controller.isBeingPresented,
          controller.viewIfLoaded?.isHidden != true,
          (controller.viewIfLoaded?.alpha ?? 1) > 0
        else { return }
        if let navigation = controller as? UINavigationController {
          guard let top = navigation.topViewController,
            navigation.visibleViewController === top,
            top.viewIfLoaded?.window === window,
            view.isDescendant(of: top.view)
          else { return }
          navigationTop = top
        }
        ancestor = controller.parent
      }
      guard !requiresNavigationTop || navigationTop != nil else { return }
      if blockedFrames == 30 { displayLink?.preferredFramesPerSecond = 30 }
      blockedFrames = 0
      if contentFocusMatches, let onContentFocus, let navigationTop,
        let focusedItem = UIFocusSystem.focusSystem(for: window)?.focusedItem,
        navigationTop.contains(focusedItem)
      {
        onContentFocus()
      } else if let action {
        if let maximumAttempts {
          guard attempts < maximumAttempts else {
            guard isCheckingPresentation else { return }
            stopChecking()
            onAttemptsExhausted?()
            return
          }
          // 最后一次写入也要等下一次就绪时确认结果，不能在 action 之前停表。
          attempts += 1
        }
        action()
      }
    }

    // 显式非隔离析构。tvOS 18 的隔离析构回部署会在 TaskLocal 里释放未分配指针。
    nonisolated deinit { displayLink?.invalidate() }
  }

  private final class FrameObserver: NSObject {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    weak var controller: Controller?
    init(_ controller: Controller) { self.controller = controller }
    @objc func tick() { controller?.checkPresentation() }
  }
}

private struct TopShelfPresentationKey: EnvironmentKey {
  static let defaultValue = TopShelfOpeningContext()
}

/// 订阅编辑、复用订阅这类"关闭即取消用户正在进行工作"的贵弹窗呈现登记。
/// 这类弹窗开着时收到的 Top Shelf 入口直接放弃，不强制关闭弹窗，避免打断订阅或 Fork。
/// 用弱引用绑定弹窗实例生命周期：令牌由弹窗视图 @State 持有，视图因会话失效/权限变化/
/// 树拆除被销毁时令牌释放、弱引用置空，即使 isPresented 注销回调未触发也不会残留登记
/// 卡死 Top Shelf；读取时清理已释放令牌。不依赖窗口扫描，后台未激活时也准确。
@MainActor
enum CostlyModalPresentation {
  private final class WeakOwner {
    weak var value: AnyObject?
    init(_ value: AnyObject) { self.value = value }
    nonisolated deinit {}
  }
  private static var owners: [WeakOwner] = []
  static var isPresenting: Bool {
    owners.removeAll { $0.value == nil }
    return !owners.isEmpty
  }
  static func register(_ owner: AnyObject) {
    owners.removeAll { $0.value == nil || $0.value === owner }
    owners.append(WeakOwner(owner))
  }
  static func unregister(_ owner: AnyObject) {
    owners.removeAll { $0.value == nil || $0.value === owner }
  }
  /// 仅供测试隔离清理。
  static func reset() { owners.removeAll() }
}

/// 每个贵弹窗视图持有的身份令牌；视图销毁即释放，登记随之失效。
/// 析构必须 nonisolated：默认主线程隔离的析构在 tvOS 18.4–26.2 运行时上于主线程同步释放时会崩溃。
final class CostlyModalToken {
  nonisolated deinit {}
}

extension PresentationReadyAction {
  /// 取消编辑前的统一判定。门禁必须在调用点生效：轮询已在跑时，弹窗登记的变化不会触发
  /// SwiftUI 重算 `isEnabled`，只有这里能挡住逐帧 `endEditing`。
  static func shouldCancelEditing(
    cancelsEditing: Bool, canCancelEditing: (() -> Bool)?
  ) -> Bool {
    guard cancelsEditing else { return false }
    return canCancelEditing?() ?? true
  }

  /// 已呈现模态的定位结果：在哪个窗口、哪个控制器被 present。
  struct PresentedModal {
    let windowIndex: Int
    let controller: UIViewController
  }

  /// 同步查询可见窗口是否有模态正在呈现（含关闭转场中）。
  /// 用可见窗口（!isHidden）而非 key window：后台窗口非 key 但仍可见，安全弹窗也能命中；
  /// 隐藏的测试窗口被排除，避免误延迟冷启动交接。贵弹窗另由 CostlyModalPresentation 标记兜底。
  @MainActor static var isModalPresenting: Bool { firstPresentedModal() != nil }

  /// 唯一的模态查找口径：只看未隐藏窗口，深度不设上限。
  /// 交接判定与日志共用这一份结果，避免两套口径给出相反结论。
  @MainActor static func firstPresentedModal() -> PresentedModal? {
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      for (index, window) in windowScene.windows.enumerated() where !window.isHidden {
        guard let controller = firstPresentedController(in: window.rootViewController) else {
          continue
        }
        return PresentedModal(windowIndex: index, controller: controller)
      }
    }
    return nil
  }

  /// 控制器树里第一个被 present 的控制器。用访问集合防重复、不按深度截断：
  /// 截断会让「判定说有模态」和「日志写无模态」同时成立。
  /// 搜索页的 `UISearchController` 由系统一直 present 着，离开搜索页也不收起，它本身不算弹窗；
  /// 从搜索页弹出的弹窗挂在它上面，所以仍要继续往里找。
  @MainActor static func firstPresentedController(in root: UIViewController?) -> UIViewController? {
    var visited: Set<ObjectIdentifier> = []
    var stack: [UIViewController] = root.map { [$0] } ?? []
    while let controller = stack.popLast() {
      guard visited.insert(ObjectIdentifier(controller)).inserted else { continue }
      if let presented = controller.presentedViewController {
        guard presented is UISearchController else { return presented }
        stack.append(presented)
      }
      stack.append(contentsOf: controller.children)
    }
    return nil
  }

  /// 交接日志用的一句话描述，与判定共用同一份查找结果。
  /// 未加载的视图和非法尺寸（含 NaN、无穷大或超出 Int 范围）都不能直接转 `Int`，否则会触发运行时陷阱。
  @MainActor static func describing(_ modal: PresentedModal?) -> String {
    guard let modal else { return "无" }
    let size: String
    if let view = modal.controller.viewIfLoaded {
      if let width = Int(exactly: view.bounds.width.rounded(.towardZero)),
        let height = Int(exactly: view.bounds.height.rounded(.towardZero))
      {
        size = "\(width)x\(height)"
      } else {
        size = "无效尺寸"
      }
    } else {
      size = "未加载"
    }
    return "窗口[\(modal.windowIndex)] \(type(of: modal.controller)) \(size)"
  }
}

struct TopShelfOpeningContext {
  var routeID: UUID?
  var blocksInteraction = false
  var didPresent: (UUID) -> Void = { _ in }
}

extension EnvironmentValues {
  var topShelfPresentation: TopShelfOpeningContext {
    get { self[TopShelfPresentationKey.self] }
    set { self[TopShelfPresentationKey.self] = newValue }
  }
}

extension View {
  /// 等键盘或弹窗完全收起后再把焦点移到 `pending`；确认实际获焦、目标不可聚焦或达到上限后停止。
  func deferredFocus<Field: Hashable>(
    _ pending: Binding<Field?>,
    focused: FocusState<Field?>.Binding,
    maximumAttempts: Int = 30,
    canFocus: @escaping (Field) -> Bool = { _ in true }
  ) -> some View {
    modifier(DeferredFocusModifier(
      pending: pending, focused: focused, maximumAttempts: maximumAttempts, canFocus: canFocus))
  }
}

private struct DeferredFocusModifier<Field: Hashable>: ViewModifier {
  @Environment(\.scenePhase) private var scenePhase
  @Binding var pending: Field?
  let focused: FocusState<Field?>.Binding
  let maximumAttempts: Int
  let canFocus: (Field) -> Bool

  private var activeTarget: Field? {
    guard let target = pending, canFocus(target) else { return nil }
    return target
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: focused.wrappedValue) { _, current in
        if let target = pending, current == target {
          pending = nil
        }
      }
      .onChange(of: pending) { _, target in
        if let target, !canFocus(target) {
          pending = nil
        }
      }
      .onChange(of: activeTarget == nil) { _, invalid in
        if invalid, pending != nil {
          pending = nil
        }
      }
      .background(PresentationReadyAction(
        isEnabled: activeTarget != nil && scenePhase == .active,
        preflight: {
          guard let target = pending else { return false }
          guard canFocus(target) else {
            pending = nil
            return false
          }
          return true
        },
        maximumAttempts: maximumAttempts,
        onAttemptsExhausted: { pending = nil },
        resetID: activeTarget.map(AnyHashable.init),
        action: {
          guard let target = pending else { return }
          guard canFocus(target) else {
            pending = nil
            return
          }
          if focused.wrappedValue == target {
            pending = nil
            return
          }
          focused.wrappedValue = target
        }
      ))
  }
}
