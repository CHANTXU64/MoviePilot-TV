import AetherEngine
import SwiftUI
import UIKit

/// 全屏看直播。上下键换台只能在 UIKit 里做：遥控器滑动不产生按键，SwiftUI 的 `onMoveCommand` 却分不清滑动和按键，
/// 手指碰一下触控板就会换台。
struct LiveTVPlayerScreen: UIViewControllerRepresentable {
  let model: LiveTVPlayerModel

  func makeUIViewController(context: UIViewControllerRepresentableContext<Self>) -> LiveTVPlayerController {
    LiveTVPlayerController(model: model, emphasizesFocus: context.environment.focusEmphasisEnabled)
  }

  func updateUIViewController(
    _ controller: LiveTVPlayerController, context: UIViewControllerRepresentableContext<Self>
  ) {}

  /// 切换账号等情况会直接撤掉整个页面，不经过退出。
  static func dismantleUIViewController(_ controller: LiveTVPlayerController, coordinator: ()) {
    controller.model.close()
  }
}

final class LiveTVPlayerController: UIViewController, UIGestureRecognizerDelegate {
  nonisolated deinit {}

  let model: LiveTVPlayerModel
  private let emphasizesFocus: Bool
  private lazy var content = UIHostingController(
    rootView: LiveTVPlayerContent(model: model, emphasizesFocus: emphasizesFocus))

  /// 画面上没有按钮时由它拿着焦点，按键才有地方送。
  private final class KeyCatcherView: UIView {
    nonisolated deinit {}
    let model: LiveTVPlayerModel

    init(model: LiveTVPlayerModel) {
      self.model = model
      super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var canBecomeFocused: Bool { !model.isInteractive }
  }

  init(model: LiveTVPlayerModel, emphasizesFocus: Bool) {
    self.model = model
    self.emphasizesFocus = emphasizesFocus
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func loadView() { view = KeyCatcherView(model: model) }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    addChild(content)
    content.view.backgroundColor = .clear
    content.view.frame = view.bounds
    content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(content.view)
    content.didMove(toParent: self)
    // 返回键用手势接：全屏页面自己也有一个返回手势，会直接把播放器关掉，里面的手势优先。
    let menu = UITapGestureRecognizer(target: self, action: #selector(handleMenu))
    menu.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
    menu.delegate = self
    view.addGestureRecognizer(menu)
    observeFocusOwner()
  }

  private func observeFocusOwner() {
    withObservationTracking {
      _ = model.isInteractive
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        // 先让按钮出现在画面上，焦点才有地方去。
        self.content.view.layoutIfNeeded()
        self.setNeedsFocusUpdate()
        self.updateFocusIfNeeded()
        self.observeFocusOwner()
      }
    }
  }

  override var preferredFocusEnvironments: [UIFocusEnvironment] {
    model.isInteractive ? [content] : [view]
  }

  // MARK: 按键

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    // 线路、音轨等系统菜单打开时，返回键留给上层处理。
    guard canHandlePresses else { return false }
    guard let focused = UIFocusSystem.focusSystem(for: view)?.focusedItem else { return true }
    return contains(focused)
  }

  @objc private func handleMenu() { _ = model.handle(.menu) }

  private static func key(for press: UIPress) -> LiveTVPlayerModel.Key? {
    // 键盘按键先原样交给系统，由系统转成遥控器按键再送来，否则一次按键会算两次。
    if VideoPlayer.UIContainerViewController.isKeyboardOnlyPress(press.type, hasKey: press.key != nil) { return nil }
    return switch press.type {
    case .upArrow: .up
    case .downArrow: .down
    case .leftArrow: .left
    case .rightArrow: .right
    case .pageUp: .pageUp
    case .pageDown: .pageDown
    case .select: .select
    case .playPause: .playPause
    default: nil
    }
  }

  private var canHandlePresses: Bool {
    presentedViewController == nil && content.presentedViewController == nil
  }

  private var handledPresses: Set<UIPress> = []

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    guard canHandlePresses else {
      super.pressesBegan(presses, with: event)
      return
    }
    var remaining = presses
    for press in presses {
      if let key = Self.key(for: press), model.handle(key) {
        handledPresses.insert(press)
        remaining.remove(press)
      }
    }
    if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
  }

  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    model.keyDidEnd()
    let remaining = presses.subtracting(handledPresses)
    handledPresses.subtract(presses)
    if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
  }

  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    model.keyDidEnd()
    let remaining = presses.subtracting(handledPresses)
    handledPresses.subtract(presses)
    if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
  }
}

// MARK: - 画面和界面

private struct LiveTVPlayerContent: View {
  let model: LiveTVPlayerModel
  /// 播放界面另起了一棵界面树，设置里的「聚焦增强显示」要自己带进来。
  let emphasizesFocus: Bool

  var body: some View {
    ZStack {
      if let engine = (model.playback as? LiveTVEnginePlayback)?.engine {
        AetherPlayerSurface(engine: engine).ignoresSafeArea()
      }
      if model.phase == .loading {
        PlaybackLoadingScreen(
          showsIndicator: true, message: model.notice ?? AetherPlayer.preparingMessage, failureMessage: nil
        )
        .transition(.asymmetric(insertion: .identity, removal: .opacity))
      }
      if case .failed(let message) = model.phase, model.overlay != .channels {
        LiveTVFailureView(model: model, message: message)
      }
      if model.overlay == .channels {
        // 压暗左边，频道名在亮画面上也看得清。
        LinearGradient(
          stops: [
            .init(color: .black.opacity(0.88), location: 0), .init(color: .black.opacity(0.72), location: 0.45),
            .init(color: .clear, location: 0.75),
          ], startPoint: .leading, endPoint: .trailing
        )
        .ignoresSafeArea()
        .transition(.opacity)
      }
      switch model.overlay {
      case .none:
        if model.isPaused {
          Image(systemName: AppSymbol.playbackPaused)
            .font(.system(size: 64))
            .playerOverlayText()
            .padding(.horizontal, ViewLayout.horizontalSafeInset)
            .padding(.bottom, ViewLayout.platformDefault.edgePadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .ignoresSafeArea()
            .accessibilityLabel("已暂停")
        }
      case .banner, .controls:
        LiveTVPlayerControls(model: model)
          .transition(.opacity)
      case .channels:
        LiveTVChannelPanel(model: model)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
          .padding(.horizontal, ViewLayout.horizontalSafeInset)
          .padding(.vertical, ViewLayout.platformDefault.edgePadding)
          .ignoresSafeArea()
          .transition(.identity)
      }
    }
    .animation(.easeOut(duration: 0.25), value: model.phase)
    .animation(.linear(duration: VideoPlayerDefaults.controlsFadeDuration), value: model.overlay)
    .environment(\.colorScheme, .dark)
    .environment(\.focusEmphasisEnabled, emphasizesFocus)
  }
}

/// 播不了时的说明。上下键仍然可以换台，所以按钮横着排。
private struct LiveTVFailureView: View {
  let model: LiveTVPlayerModel
  let message: String
  @FocusState private var isRetryFocused: Bool

  var body: some View {
    VStack(spacing: 28) {
      Image(systemName: AppSymbol.warning).font(.system(size: 64)).foregroundStyle(.secondary)
      Text(model.channel.name).font(.title3.weight(.semibold))
      Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
      HStack(spacing: 28) {
        Button("重试", systemImage: AppSymbol.retry) { model.retry() }
          .focused($isRetryFocused)
        Button("频道列表", systemImage: AppSymbol.channelList) { model.show(.channels) }
      }
      .buttonStyle(.playerGlass)
      .padding(.top, 12)
      Text("按上、下键换台").font(.caption).foregroundStyle(.secondary)
    }
    .frame(maxWidth: 1100)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .defaultFocus($isRetryFocused, true)
  }
}
