import Combine
import SwiftUI

struct TrailerPlayerView: View {
  let api: APIService
  let plan: TrailerPlan
  #if TESTING
  var makePlayer: @MainActor () -> AetherPlayer = { AetherPlayer() }
  #endif
  let finish: (TrailerPlan.Result) -> Void
  @Environment(\.scenePhase) private var scenePhase
  @State private var mediaSession: MediaSession?
  @State private var exited = false
  @FocusState private var loadingFocused: Bool

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let mediaSession {
        VideoPlayer(mediaSession: mediaSession)
          .environmentObject(api)
          .id(mediaSession.librarySession?.id)
          .disabled(mediaSession.isPlayerCovered)
          .accessibilityHidden(mediaSession.isPlayerCovered)
      }
      if mediaSession?.isWaitingForFirstFrame != false {
        PlaybackLoadingScreen(showsIndicator: true, message: "正在准备\(plan.title)", failureMessage: nil)
          .focusable()
          .focusEffectDisabled()
          .focused($loadingFocused)
          .onAppear { loadingFocused = true }
          .onExitCommand { end(.cancelled) }
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { end(.cancelled) }
      else if phase == .inactive { mediaSession?.setPlaybackRequestStatus(status: .paused) }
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

  private func stop() {
    mediaSession?.trailerCaptions?.stop()
    mediaSession?.stop()
    mediaSession?.librarySession?.stop()
    mediaSession = nil
  }

  private func end(_ result: TrailerPlan.Result) {
    guard !exited else { return }
    exited = true
    stop()
    finish(result)
  }

  private func play(_ route: PlaybackRoute, origin: TrailerPlan.Origin) async -> TrailerPlan.FileResult {
    guard !exited else { return .cancelled }
    let coordinator = api.sessionScope.playbackCoordinator
    if let destination = origin.destination, !coordinator.isCurrentDestination(destination) { return .cancelled }
    let session = coordinator.trailerSession(for: plan, route: route, origin: origin)
    #if TESTING
    session.usePlayerForTesting(makePlayer())
    #endif
    let player = session.makePlayer()
    let (results, continuation) = AsyncStream<TrailerPlan.FileResult>.makeStream()
    session.onFailure = { [weak player] _ in
      continuation.yield(player?.firstFrameAt == nil ? .failedToStart : .interrupted)
    }
    let screen = MediaSession(
      session: session,
      onExit: { [weak player] _ in
        guard let player, player.status == .ended else {
          continuation.yield(.cancelled)
          return
        }
        continuation.yield(player.firstFrameAt == nil ? .failedToStart : .finished)
      },
      onSwitchItem: { _, completion in completion(.discarded) })
    let removal = origin.destination.map { target in
      coordinator.destinationRemoved(target).sink { continuation.finish() }
    }
    #if MPTV_YOUTUBE_IN_APP
    var openingTimeout: Task<Void, Never>?
    if case .youtube(let stream) = origin {
      screen.trailerCaptions?.start(stream, session: session)
      // 远端清单可能一直停在打开阶段，尚未进入引擎的首帧等待。
      openingTimeout = Task {
        guard (try? await Task.sleep(for: .seconds(10))) != nil, !Task.isCancelled,
          screen.isWaitingForFirstFrame, player.firstFrameAt == nil else { return }
        continuation.yield(.failedToStart)
      }
    }
    #endif
    defer {
      #if MPTV_YOUTUBE_IN_APP
      openingTimeout?.cancel()
      #endif
      removal?.cancel()
      continuation.finish()
      stop()
    }
    mediaSession = screen
    for await result in results {
      guard !Task.isCancelled, !exited else { return .cancelled }
      return result
    }
    return .cancelled
  }
}
