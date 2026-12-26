import AVFAudio
import Observation
import SwiftUI

/// 系统可能先撤下 Alert 再执行按钮。两处共享这次选择，退场完成时未明确继续就按取消处理。
@MainActor
final class PlaybackBindingPrompt {
  let id: UUID
  let message: String
  private var continuePlaying = false

  init(_ confirmation: PlaybackCoordinator.BindingConfirmation) {
    id = confirmation.id
    message = confirmation.message
  }

  nonisolated deinit {}

  func confirm() { continuePlaying = true }

  func finish(on coordinator: PlaybackCoordinator) {
    coordinator.respondToBindingWarning(id, continuePlaying: continuePlaying)
  }
}

/// 先把选择交给弹窗退场回调，外部跳转由全屏界面的 onDismiss 执行。
@MainActor
final class PlaybackFailurePrompt {
  let failure: PlaybackCoordinator.Failure
  private var opensLibrary = false

  init(_ failure: PlaybackCoordinator.Failure) { self.failure = failure }
  nonisolated deinit {}

  func selectLibrary() { opensLibrary = true }

  func finish(on coordinator: PlaybackCoordinator) {
    coordinator.dismissFailure(failure.id) { self.opensLibrary }
  }
}

/// 同一次请求从开始解析到播放结束或确认失败，只呈现一次全屏界面。
struct PlaybackPresentationModifier: ViewModifier {
  @ObservedObject var coordinator: PlaybackCoordinator
  @EnvironmentObject private var notificationManager: NotificationManager
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.openURL) private var openURL
  @State private var playbackEndedGeneration = 0
  @State private var focusHandoff = PlaybackFocusHandoff()

  func body(content: Content) -> some View {
    let presented = coordinator.presentation
    content
      .environment(\.playbackEndedGeneration, playbackEndedGeneration)
      .environment(\.playbackFocusHandoff, focusHandoff)
      .fullScreenCover(
        item: Binding(
          get: { coordinator.presentation },
          set: { next in
            if next == nil, let presented { coordinator.dismissPresentation(presented) }
          }),
        onDismiss: {
          guard let url = coordinator.takeLibraryURLAfterDismissal() else { return }
          openURL(url) { accepted in
            if !accepted {
              notificationManager.show(message: MediaLibraryAppLink.openFailureMessage, type: .error)
            }
          }
        }
      ) { request in
        InAppPlaybackScreen(coordinator: coordinator, request: request)
          .presentationBackground(.clear)
      }
      .transaction(value: presented?.id) { $0.disablesAnimations = true }
      .onChange(of: presented?.id) { previous, current in
        if previous != nil, current == nil { playbackEndedGeneration += 1 }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active { coordinator.saveProgressForBackground() }
        switch phase {
        case .background: coordinator.noteEnteredBackground()
        case .active: coordinator.refreshWatchStateAfterReturningToForeground()
        default: break
        }
      }
      .onChange(of: coordinator.failure) { _, failure in
        // 同步拒绝的请求没有全屏界面，仍从发起页提示。
        guard let failure, coordinator.presentation == nil else { return }
        notificationManager.show(message: failure.message, type: .error)
        coordinator.dismissFailure(failure.id)
      }
      .onChange(of: coordinator.notice) { _, notice in
        guard let notice else { return }
        notificationManager.show(message: notice.message, type: .info)
        coordinator.notice = nil
      }
  }
}

/// 绑定提示与最终错误都由当前全屏界面呈现，弹窗消失后再继续起播或退出。
struct PlaybackPrompts: ViewModifier {
  @ObservedObject var coordinator: PlaybackCoordinator
  let request: PlaybackCoordinator.Presentation
  @State private var alert: PlaybackAlert?
  @State private var dismissed: PlaybackAlert?

  /// 只读系统的音频活动标志，区分播放器停止后其他应用恢复音频的情况。
  private func logFailurePrompt(_ event: String) {
    let audio = AVAudioSession.sharedInstance()
    request.log("\(event)，其他应用音频=\(audio.isOtherAudioPlaying)，本次仍有播放会话=\(coordinator.session != nil)")
  }

  private enum PlaybackAlert {
    case binding(PlaybackBindingPrompt)
    case failure(PlaybackFailurePrompt)

    var title: String {
      switch self {
      case .binding: "Emby 账号绑定已失效"
      case .failure: "无法播放"
      }
    }

    var message: String {
      switch self {
      case .binding(let prompt): prompt.message
      case .failure(let prompt): prompt.failure.message
      }
    }
  }

  func body(content: Content) -> some View {
    content
      .disabled(alert != nil || dismissed != nil)
      .accessibilityHidden(alert != nil || dismissed != nil)
      .alert(
        alert?.title ?? "",
        isPresented: Binding(
          get: { alert != nil },
          set: { shown in
            guard !shown, let prompt = alert else { return }
            dismissed = prompt
            alert = nil
          }
        ),
        presenting: alert
      ) { presented in
        switch presented {
        case .binding(let prompt):
          Button("继续播放") { prompt.confirm() }
          Button("取消", role: .cancel) {}
        case .failure(let prompt):
          if prompt.failure.libraryAppURL != nil {
            Button {
              prompt.selectLibrary()
            } label: {
              Label("跳转媒体库", systemImage: AppSymbol.openInLibrary)
            }
          }
          Button("关闭", role: .cancel) {}
        }
      } message: { presented in
        Text(presented.message)
      }
      .background {
        // 准备失败可能早于全屏界面出现。等真正可呈现时再弹，也等弹窗收起后再处理选择。
        PresentationReadyAction(
          isEnabled: alert == nil && (dismissed != nil || coordinator.bindingConfirmation != nil || coordinator.failure != nil)
        ) {
          guard coordinator.presentation?.id == request.id else { return }
          if let selection = dismissed {
            dismissed = nil
            switch selection {
            case .binding(let prompt): prompt.finish(on: coordinator)
            case .failure(let prompt):
              logFailurePrompt("失败弹窗已收起")
              prompt.finish(on: coordinator)
            }
          } else if let confirmation = coordinator.bindingConfirmation {
            alert = .binding(PlaybackBindingPrompt(confirmation))
          } else if let failure = coordinator.failure {
            logFailurePrompt(failure.libraryAppURL == nil ? "呈现失败弹窗" : "呈现失败弹窗（可跳转媒体库）")
            alert = .failure(PlaybackFailurePrompt(failure))
          }
        }
      }
  }
}

/// 阶段提示放在转圈下方，不改变转圈的居中位置。
struct PlaybackLoadingScreen: View {
  let showsIndicator: Bool
  let message: String?
  let failureMessage: String?
  #if TESTING
    var didChangeMessageForTesting: ((String?) -> Void)?
  #endif

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if showsIndicator {
        Indicator(screen: self)
      }
    }
    .environment(\.colorScheme, .dark)
  }

  /// 计时与转圈同时开始、同时销毁。连续切换阶段共用一个起点，弹窗停留和上一集的时间不计入。
  private struct Indicator: View {
    private static let diameter: CGFloat = 100
    let screen: PlaybackLoadingScreen
    @State private var startedAt = ContinuousClock.now
    @State private var visibleStage: String?

    // 已经确定的失败原因立即可见，只有进度文字需要等待和防抖。
    private var stage: String? {
      if screen.failureMessage != nil { return "正在检查媒体库链接" }
      return screen.message
    }

    private var title: String? {
      guard stage != nil else { return nil }
      return screen.failureMessage ?? visibleStage
    }

    private var detail: String? {
      guard screen.failureMessage != nil, visibleStage == stage else { return nil }
      return visibleStage
    }

    var body: some View {
      SizedProgressView(diameter: Self.diameter)
        .overlay(alignment: .top) {
          if let title {
            VStack(spacing: 12) {
              Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
              if let detail {
                Text(detail)
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
            }
            .multilineTextAlignment(.center)
            .frame(width: 1080)
            .fixedSize(horizontal: false, vertical: true)
            .offset(y: Self.diameter + 32)
          }
        }
        .task(id: stage) {
          guard let stage else {
            visibleStage = nil
            return
          }
          let deadline = visibleStage == nil
            ? startedAt.advanced(by: .seconds(2))
            : ContinuousClock.now.advanced(by: .milliseconds(200))
          guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil, !Task.isCancelled else { return }
          visibleStage = stage
        }
        .accessibilityElement()
        .accessibilityLabel([title ?? AetherPlayer.preparingMessage, detail].compactMap { $0 }.joined(separator: "，"))
        #if TESTING
        .onChange(of: title, initial: true) { _, value in
          screen.didChangeMessageForTesting?(value)
        }
        #endif
    }
  }
}

extension View {
  func playbackPresentation(_ coordinator: PlaybackCoordinator) -> some View {
    modifier(PlaybackPresentationModifier(coordinator: coordinator))
  }
}

private struct PlaybackFocusHandoffKey: EnvironmentKey {
  static let defaultValue = PlaybackFocusHandoff()
}

extension EnvironmentValues {
  var playbackFocusHandoff: PlaybackFocusHandoff {
    get { self[PlaybackFocusHandoffKey.self] }
    set { self[PlaybackFocusHandoffKey.self] = newValue }
  }
}

/// 起播的控件：播放器盖上之后，退出播放时焦点要回到它。带上起播方身份，栈里还有别的详情页、
/// 或者货架行和展开的剧集页同时活着时，只有起播的那一个实例写焦点、回执、清目标。
enum PlaybackFocusTarget: Hashable {
  /// 详情页头部的「播放」。
  case detailHeader(routeID: UUID)
  /// 详情页的某一集。集 ID 只是本季列表里的位置，别的剧、同一部剧的另一行都会重复，所以带上行实例和剧。
  case episode(ownerID: UUID, seriesID: Int, id: MoviePilotEpisode.ID)
  /// 首页「最近添加」「继续观看」里直接起播的媒体卡（不经过详情页）。带上行实例身份，焦点只交回起播的那一个。
  case homeMedia(ownerID: UUID, itemID: String)
}

/// 记录起播控件。全屏呈现直接保留系统焦点，收起后按需恢复原控件。
@MainActor
@Observable
final class PlaybackFocusHandoff {
  // 与播放会话一起释放时，避开 tvOS 18 的隔离析构回部署问题。
  nonisolated deinit {}

  /// 起播控件在按下播放时登记的目标；`nil` 表示这次起播没有要交回的焦点。
  var target: PlaybackFocusTarget?

  /// 起播并登记退出后焦点要交回的控件。已有别的播放在准备或播放时这次会被拒绝，先不登记目标，
  /// 免得把焦点目标错改成这个控件；起播没被接受（没权限、后端太旧、设置关闭）时清掉目标，
  /// 不留给下一次播放。
  func play(
    returningTo focus: PlaybackFocusTarget, on coordinator: PlaybackCoordinator, start: () -> Void
  ) {
    guard !coordinator.isBusy else { return }
    target = focus
    start()
    if !coordinator.isBusy { target = nil }
  }
}

private struct PlaybackEndedGenerationKey: EnvironmentKey {
  static let defaultValue = 0
}

extension EnvironmentValues {
  /// 播放结束（含准备期取消）时自增。盖过播放器时系统会还原盖上那一刻的焦点项（见 `PlaybackFocusHandoff`），
  /// 页面收到这个信号后等焦点落定，没还原回来就补写一遍。
  var playbackEndedGeneration: Int {
    get { self[PlaybackEndedGenerationKey.self] }
    set { self[PlaybackEndedGenerationKey.self] = newValue }
  }
}

/// 起播控件一侧等着补写的焦点（见 `playbackFocusReturn`）。由页面持有，页面可以改写要补写的目标，
/// 比如那张卡被刷掉时换成相邻的卡。
struct PlaybackFocusRestore<Focus: Hashable> {
  /// 播放器收起有转场，同一次更新里写回会被丢掉，交给 `PresentationReadyAction` 等转场结束后补写。
  var pending: Focus?
  /// 每次开始补写自增，让上一轮的超时失效。
  fileprivate var generation = 0

  init() {}
}

extension View {
  /**
   起播控件一侧的焦点交接，详情页「播放」、集列表、首页卡片共用：
   - 播放结束或取消后等待系统还原焦点，若未回到原控件，等转场结束后补写，3 秒后放弃。

   - Parameters:
     - restore: 页面持有的补写状态。
     - focused: 页面当前的焦点值（`@FocusState` 的值）。
     - focus: 写焦点用的绑定。
     - isEnabled: 额外的补写条件（比如会话验证期间不写）。
     - canRestore: 开始补写和每次写之前确认目标还在页面上；不在就放弃，焦点交给系统。
     - match: 交接目标是不是本控件起播的；是就返回本控件的焦点值。
   */
  func playbackFocusReturn<Focus: Hashable>(
    _ restore: Binding<PlaybackFocusRestore<Focus>>,
    focused: Focus?,
    focus: FocusState<Focus?>.Binding,
    isEnabled: Bool = true,
    canRestore: @escaping (Focus) -> Bool = { _ in true },
    match: @escaping (PlaybackFocusTarget) -> Focus?
  ) -> some View {
    modifier(PlaybackFocusReturnModifier(
      restore: restore, focused: focused, focus: focus,
      isEnabled: isEnabled, canRestore: canRestore, match: match))
  }
}

private struct PlaybackFocusReturnModifier<Focus: Hashable>: ViewModifier {
  static var timeout: Duration { .seconds(3) }

  @Environment(\.playbackFocusHandoff) private var handoff
  @Environment(\.playbackEndedGeneration) private var endedGeneration
  @Binding var restore: PlaybackFocusRestore<Focus>
  let focused: Focus?
  let focus: FocusState<Focus?>.Binding
  let isEnabled: Bool
  let canRestore: (Focus) -> Bool
  let match: (PlaybackFocusTarget) -> Focus?

  /// 当前交接目标属于本控件时的焦点值。
  private var ownFocus: Focus? { handoff.target.flatMap(match) }

  func body(content: Content) -> some View {
    content
      .onChange(of: endedGeneration) { _, _ in
        guard let value = ownFocus else { return }
        handoff.target = nil
        guard canRestore(value) else { return }
        beginRestore(value)
      }
      .background(PresentationReadyAction(
        isEnabled: restore.pending != nil && isEnabled,
        requiresNavigationTop: true,
        contentFocusMatches: restore.pending.map { focused == $0 } ?? false,
        onContentFocus: {
          restore.pending = nil
          restore.generation += 1
        },
        action: {
          guard let value = restore.pending else { return }
          guard canRestore(value) else {
            restore.pending = nil
            return
          }
          // 值没变时 SwiftUI 不会重新请求焦点：先把绑定清空，下一帧再写回。
          focus.wrappedValue = focused == value ? nil : value
        }
      ))
  }

  private func beginRestore(_ value: Focus) {
    restore.generation += 1
    let generation = restore.generation
    restore.pending = value
    let restore = $restore
    Task { @MainActor in
      try? await Task.sleep(for: Self.timeout)
      guard restore.wrappedValue.generation == generation else { return }
      restore.wrappedValue.pending = nil
    }
  }
}
