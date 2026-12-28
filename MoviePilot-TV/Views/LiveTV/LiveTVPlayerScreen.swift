import AetherEngine
import SwiftUI
import UIKit

/// 全屏看直播。上下键换台只能在 UIKit 里做：遥控器滑动不产生按键，SwiftUI 的 `onMoveCommand` 却分不清滑动和按键，
/// 手指碰一下触控板就会换台。
struct LiveTVPlayerScreen: UIViewControllerRepresentable {
  let model: LiveTVPlayerModel

  func makeUIViewController(context: UIViewControllerRepresentableContext<Self>) -> LiveTVPlayerController {
    LiveTVPlayerController(model: model)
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
  private lazy var content = UIHostingController(rootView: LiveTVPlayerContent(model: model))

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

  init(model: LiveTVPlayerModel) {
    self.model = model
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
    guard presentedViewController == nil, content.presentedViewController == nil else { return false }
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

  private var handledPresses: Set<UIPress> = []

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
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

  /// 和点播播放界面相同的边距。
  static let edgePadding: CGFloat = 81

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
      overlay
    }
    .animation(.easeOut(duration: 0.25), value: model.phase)
    .animation(.easeOut(duration: 0.2), value: model.overlay)
    .environment(\.colorScheme, .dark)
  }

  @ViewBuilder
  private var overlay: some View {
    switch model.overlay {
    case .none:
      if model.isPaused {
        Image(systemName: AppSymbol.playbackPaused)
          .font(.system(size: 64))
          .padding(LiveTVPlayerContent.edgePadding)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
          .shadow(radius: 12)
          .ignoresSafeArea()
          .accessibilityLabel("已暂停")
      }
    case .banner, .controls:
      LiveTVInfoBar(model: model)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.horizontal, Self.edgePadding)
        .padding(.bottom, 60)
        .ignoresSafeArea()
        .transition(.opacity)
    case .channels:
      LiveTVChannelPanel(model: model)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, Self.edgePadding)
        .padding(.vertical, 60)
        .ignoresSafeArea()
        .transition(.move(edge: .leading).combined(with: .opacity))
    }
  }
}

/// 播不了时的说明。上下键仍然可以换台，所以按钮横着排。
private struct LiveTVFailureView: View {
  let model: LiveTVPlayerModel
  let message: String
  @FocusState private var isRetryFocused: Bool

  var body: some View {
    VStack(spacing: 28) {
      Image(systemName: AppSymbol.playbackError).font(.system(size: 64)).foregroundStyle(.secondary)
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

/// 屏幕底部的频道和节目。换台时只看信息，按确认键呼出时上面多一排按钮，下面多一条进度条。
private struct LiveTVInfoBar: View {
  let model: LiveTVPlayerModel

  private enum Control: Hashable { case channels, favorite, stream, audio, live, timeline }
  @FocusState private var focused: Control?

  var body: some View {
    VStack(alignment: .leading, spacing: 28) {
      if model.overlay == .controls {
        controls.focusSection().transition(.opacity)
      }
      TimelineView(.periodic(from: .now, by: model.overlay == .controls ? 1 : 30)) { context in
        let position = model.pendingChannel == nil ? model.position(at: context.date) : context.date
        VStack(spacing: 24) {
          info(now: context.date, position: position)
          if model.overlay == .controls { timeline(now: context.date, position: position) }
        }
        .padding(28)
        .playerGlass(in: RoundedRectangle(cornerRadius: 40, style: .continuous))
      }
    }
    .defaultFocus($focused, .timeline)
    .onChange(of: focused) { _, item in
      model.controlsFocusDidChange(isOnControls: item != nil, isOnTimeline: item == .timeline)
    }
  }

  /// `position` 是画面上的内容播出的时刻，倒退之后显示那时的节目。
  private func info(now: Date, position: Date) -> some View {
    let channel = model.displayedChannel
    let store = model.guide.store
    let program = store.program(on: channel.id, at: position)
    let next = store.nextProgram(on: channel.id, after: position)
    return HStack(spacing: 32) {
      if model.zapDirection != 0 {
        Image(systemName: model.zapDirection > 0 ? AppSymbol.sortAscending : AppSymbol.sortDescending)
          .font(.title3.weight(.bold))
      }
      LiveTVLogo(url: channel.logo, size: CGSize(width: 176, height: 110), name: channel.name)
      VStack(alignment: .leading, spacing: 8) {
        Text(channel.name).font(.headline).lineLimit(1)
        Text(program?.title ?? "暂无节目信息")
          .font(.body)
          .foregroundStyle(program == nil ? .secondary : .primary)
          .lineLimit(1)
        HStack(spacing: 20) {
          if let program { Text(LiveTVTimeText.range(program, now: now)).monospacedDigit() }
          if model.overlay == .controls {
            status(behind: now.timeIntervalSince(position))
          } else if let program {
            LiveTVProgressBar(program: program, now: position).frame(width: 280)
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer(minLength: 24)
      if let next {
        VStack(alignment: .trailing, spacing: 8) {
          Text("接下来").font(.caption).foregroundStyle(.secondary)
          Text(next.title).font(.callout).lineLimit(1)
          Text(LiveTVTimeText.range(next, now: now)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(maxWidth: 480, alignment: .trailing)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private func status(behind: TimeInterval) -> some View {
    HStack(spacing: 12) {
      if model.isPaused { Image(systemName: AppSymbol.playbackPaused).accessibilityLabel("已暂停") }
      if behind >= 1 {
        Text("比直播晚 \(Duration.seconds(behind).formatted(.time(pattern: .minuteSecond)))").monospacedDigit()
      } else {
        Text("直播")
          .fontWeight(.semibold)
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 2)
          .background(.red, in: Capsule())
      }
    }
  }

  private func timeline(now: Date, position: Date) -> some View {
    let rail = LiveTVRail(
      programs: model.guide.store.programs[model.channel.id] ?? [], position: position,
      depth: model.timeshift?.depth ?? 0, now: now)
    return VStack(spacing: 8) {
      // 和点播一样，暂停后才能用手指滑动。
      SliderContainer(
        value: Binding(get: { rail.playhead * 100 }, set: { model.seek(to: rail.date(at: $0 / 100)) }), total: 100,
        isScrollingEnabled: model.isPaused && model.timeshift != nil
      )
      .sliderContainerStyle(LiveTVRailStyle(rail: rail))
      .frame(height: 30)
      .focused($focused, equals: .timeline)
      .accessibilityLabel("直播进度")
      HStack {
        Text(LiveTVTimeText.clock(rail.start))
        Spacer()
        Text(LiveTVTimeText.clock(rail.end))
      }
      .font(.caption)
      .monospacedDigit()
      .foregroundStyle(.secondary)
    }
  }

  private var controls: some View {
    let channel = model.channel
    let favorites = model.guide.favorites
    let isFavorite = favorites.contains(channel)
    return HStack(spacing: 24) {
      Button("频道列表", systemImage: AppSymbol.channelList) { model.show(.channels) }
        .focused($focused, equals: .channels)
      Button(
        isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? AppSymbol.unfavorite : AppSymbol.favorite
      ) { favorites.toggle(channel) }
        .focused($focused, equals: .favorite)
      if channel.streams.count > 1 {
        Menu {
          Picker("线路", selection: Binding(get: { model.streamIndex }, set: model.selectStream)) {
            ForEach(channel.streams.indices, id: \.self) { Text(channel.streamTitle(at: $0)).tag($0) }
          }
        } label: {
          Label(channel.streamTitle(at: model.streamIndex), systemImage: AppSymbol.liveStream)
        }
        .buttonStyle(PlayerGlassCapsuleButtonStyle(isFocused: focused == .stream))
        .focused($focused, equals: .stream)
      }
      if model.audioTracks.count > 1 {
        Menu {
          Picker(
            "音轨", selection: Binding(get: { model.selectedAudioID }, set: { if let id = $0 { model.selectAudio(id) } })
          ) {
            ForEach(model.audioTracks) { Text($0.title).tag(Optional($0.id)) }
          }
        } label: {
          Label("音轨", systemImage: AppSymbol.audioTrack)
        }
        .buttonStyle(PlayerGlassCapsuleButtonStyle(isFocused: focused == .audio))
        .focused($focused, equals: .audio)
      }
      Spacer()
      if model.isBehindLive {
        Button("回到直播", systemImage: AppSymbol.returnToLive) {
          // 回到直播后这个按钮就没有了，焦点先回进度条。
          focused = .timeline
          model.returnToLive()
        }
        .focused($focused, equals: .live)
      }
    }
    .menuStyle(.button)
    .buttonStyle(.playerGlass)
  }
}

/// 播放时的频道列表：左边分类、右边频道，和节目单页的顺序一样。
private struct LiveTVChannelPanel: View {
  let model: LiveTVPlayerModel

  private enum Item: Hashable {
    case category(LiveTVCategory)
    case channel(String)
  }

  @State private var category: LiveTVCategory
  @State private var didFocusCurrentChannel = false
  @FocusState private var focused: Item?

  init(model: LiveTVPlayerModel) {
    self.model = model
    let isListed = model.guide.channels(in: model.category).contains { $0.id == model.channel.id }
    _category = State(initialValue: isListed ? model.category : .all)
  }

  private var isInCategories: Bool { if case .category = focused { true } else { false } }

  var body: some View {
    HStack(alignment: .top, spacing: 24) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 4) {
            ForEach(model.guide.categories, id: \.self) { item in
              Button { category = item } label: {
                Text(item.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
              }
              .buttonStyle(LiveTVPanelRowStyle(isCurrent: item == category))
              .focused($focused, equals: .category(item))
              // 从频道往左要回到当前分类。不拦的话会落在同一高度的分类上，频道列表跟着换掉。
              .disabled(!isInCategories && item != category)
            }
          }
          .padding(8)
        }
        .onChange(of: category, initial: true) { _, target in
          if !isInCategories { proxy.scrollTo(target, anchor: .center) }
        }
      }
      .frame(width: 270)
      .focusSection()

      channelList
        .focusSection()
    }
    .scrollIndicators(.hidden)
    .padding(24)
    .frame(width: 980)
    .frame(maxHeight: .infinity)
    .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 40, style: .continuous))
    .playerGlass(in: RoundedRectangle(cornerRadius: 40, style: .continuous))
    .onChange(of: model.guide.categories) { _, items in
      if !items.contains(category) { category = .all }
    }
    .onChange(of: focused) { previous, item in
      if item == .channel(model.channel.id) || (previous != nil && item != nil) { didFocusCurrentChannel = true }
      if case .category(let item) = item { category = item }
    }
  }

  private var channelList: some View {
    let channels = model.guide.channels(in: category)
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(channels) { channel in
            Button { model.tune(to: channel, category: category) } label: {
              TimelineView(.everyMinute) { context in
                ChannelRow(channel: channel, program: model.guide.store.program(on: channel.id, at: context.date))
              }
            }
            .buttonStyle(LiveTVPanelRowStyle(isCurrent: channel.id == model.channel.id))
            .focused($focused, equals: .channel(channel.id))
            .onAppear {
              // 长列表滚动后这一行才会创建。用户已经移过焦点时不再把它拉回来。
              guard !didFocusCurrentChannel, channel.id == model.channel.id, model.overlay == .channels else { return }
              focused = .channel(channel.id)
            }
          }
        }
        .padding(8)
      }
      .id(category)
      .onAppear {
        if channels.contains(where: { $0.id == model.channel.id }) { proxy.scrollTo(model.channel.id, anchor: .center) }
      }
    }
  }

  private struct ChannelRow: View {
    let channel: LiveTVChannel
    let program: LiveTVProgram?

    var body: some View {
      HStack(spacing: 20) {
        LiveTVLogo(url: channel.logo, size: CGSize(width: 96, height: 60), name: channel.name)
        VStack(alignment: .leading, spacing: 2) {
          Text(channel.name).font(.callout.weight(.medium))
          if let program { Text(program.title).font(.caption).opacity(0.65) }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
      }
    }
  }
}

private struct LiveTVPanelRowStyle: ButtonStyle {
  let isCurrent: Bool

  func makeBody(configuration: Configuration) -> some View {
    Row(configuration: configuration, isCurrent: isCurrent)
  }

  private struct Row: View {
    let configuration: Configuration
    let isCurrent: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
      configuration.label
        .foregroundStyle(isFocused ? AnyShapeStyle(.black) : AnyShapeStyle(.primary))
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(
          .white.opacity(isFocused ? 1 : isCurrent ? 0.2 : 0),
          in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(configuration.isPressed ? 0.8 : 1)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
  }
}
