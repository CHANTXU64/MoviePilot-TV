import Combine
import SwiftUI

struct TrailerPlayerView: View {
  let api: APIService
  let plan: TrailerPlan
  var makePlayer: @MainActor () -> AetherPlayer = { AetherPlayer() }
  let finish: (TrailerPlan.Result) -> Void
  @Environment(\.scenePhase) private var scenePhase
  @State private var player: AetherPlayer?
  @State private var ready = false
  @State private var exited = false
  @State private var seeking: Task<Void, Never>?

  var body: some View {
    Button(action: toggle) {
      ZStack {
        Color.black
        if let player { player.surface.opacity(ready ? 1 : 0) }
        if !ready {
          ProgressView("正在准备\(plan.title)").foregroundStyle(.white)
        } else if player?.isPlaying == false {
          Image(systemName: AppSymbol.playbackPaused)
            .font(.system(size: 90)).foregroundStyle(.white).shadow(radius: 10)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focusEffectDisabled()
    .ignoresSafeArea()
    .accessibilityLabel(ready ? (player?.isPlaying == true ? "暂停\(plan.title)" : "播放\(plan.title)") : "正在准备\(plan.title)")
    .accessibilityHint("左右跳转十秒，按返回键退出")
    .onPlayPauseCommand(perform: toggle)
    .onMoveCommand { direction in
      guard ready, let player, player.isSeekable, direction == .left || direction == .right else { return }
      let target = min(player.duration, max(0, player.position + (direction == .left ? -10 : 10)))
      seeking?.cancel()
      seeking = Task { _ = await player.seek(to: target) }
    }
    .onExitCommand { end(.cancelled) }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { end(.cancelled) }
      else if phase == .inactive { player?.pause() }
    }
    .onReceive(api.sessionInvalidationPublisher(for: plan.snapshot)) { end(.cancelled) }
    .onReceive(api.navigationResets) { _ in end(.cancelled) }
    .onDisappear { stop() }
    .task {
      guard !exited, api.isSessionUnchanged(from: plan.snapshot) else { return }
      let result = await plan.play(using: api, playFile: play)
      guard !Task.isCancelled else { return }
      end(result)
    }
  }

  private func toggle() {
    guard let player, ready else { return }
    if player.isPlaying { player.pause() } else { player.play() }
  }

  private func stop() {
    seeking?.cancel()
    player?.stop()
    player = nil
    ready = false
  }

  private func end(_ result: TrailerPlan.Result) {
    guard !exited else { return }
    exited = true
    stop()
    finish(result)
  }

  private func play(_ route: PlaybackRoute, destination: PlaybackServer.Destination?) async -> TrailerPlan.FileResult {
    guard !exited else { return .cancelled }
    let coordinator = api.sessionScope.playbackCoordinator
    if let destination, !coordinator.isCurrentDestination(destination) { return .cancelled }
    let current = makePlayer()
    player = current
    let payload = route.payload
    let secrets = PlaybackEngineLog.register(secretsIn: payload, routeKind: route.kind, redactPath: destination == nil)
    let (events, continuation) = AsyncStream<AetherPlayer.Event>.makeStream()
    let observation = current.observe { [weak current] event, generation in
      guard current?.generation == generation else { return }
      continuation.yield(event)
    }
    let removal = destination.map { target in
      coordinator.destinationRemoved(target).sink { continuation.finish() }
    }
    #if MPTV_YOUTUBE_IN_APP
    // 远端清单可能一直停在打开阶段，尚未进入引擎的首帧等待。
    let openingTimeout: Task<Void, Never>? = destination == nil && plan.activeYouTubeResolver != nil ? Task {
      guard (try? await Task.sleep(for: .seconds(10))) != nil, !Task.isCancelled,
        !ready, current.firstFrameAt == nil else { return }
      continuation.yield(.failed(PlaybackFailure(kind: "timeout", message: "预告片起播超时")))
    } : nil
    #endif
    defer {
      #if MPTV_YOUTUBE_IN_APP
      openingTimeout?.cancel()
      #endif
      removal?.cancel()
      observation.cancel()
      continuation.finish()
      stop()
      PlaybackEngineLog.unregister(secrets)
    }
    current.load(payload, startTime: nil, selection: TrackSelectionPolicy())
    for await event in events {
      guard !Task.isCancelled, !exited else { return .cancelled }
      if !ready && DisplayModeGate.canRevealVideo(
        status: current.status, hasFirstFrame: current.hasFirstFrame, isAwaitingDisplaySwitch: current.isAwaitingDisplaySwitch
      ) { ready = true }
      switch event {
      case .failed: return ready || current.firstFrameAt != nil ? .interrupted : .failedToStart
      case .statusChanged(.ended): return ready || current.firstFrameAt != nil ? .finished : .failedToStart
      default: break
      }
    }
    return .cancelled
  }
}
