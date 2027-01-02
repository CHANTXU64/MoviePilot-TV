import SwiftUI

/// 独立于媒体库播放队列。不会上报已看、续播、自动连播或触发播放订阅。
struct TrialPlayerView: View {
  let api: APIService
  let service: EpisodeTrialService
  let offer: TrialStreamClient.Offer
  let metadata: PlaybackMetadata
  let finish: (Bool) -> Void
  @Environment(\.scenePhase) private var phase
  @State private var playback: TrialPlayback?
  @State private var exited = false
  @State private var active = false
  @State private var renewal: Task<Void, Never>?
  @State private var tickets: TrialTicketSession?
  @State private var controls: MediaSession?

  var body: some View {
    ZStack {
      if !exited { TrialPlaybackScreen(api: api, controls: controls) { end() } }
    }
    .onChange(of: playback?.state) { _, state in
      if state == .playing { service.timing.mark(offer.key, .streamFirstFrame) }
    }
    .onChange(of: phase, initial: true) { _, next in
      active = next == .active
      if next == .background { end() }
      else if next == .inactive { controls?.setPlaybackRequestStatus(status: .paused) }
    }
    .onReceive(api.sessionInvalidationPublisher(for: offer.snapshot)) { end() }
    .onReceive(api.navigationResets) { _ in end() }
    .onDisappear { end() }
    .task { await start() }
  }

  private func end(failed: Bool = false) {
    guard !exited else { return }
    exited = true
    renewal?.cancel()
    tickets?.cancel()
    playback?.stop(failed: failed)
    controls?.stop()
    controls = nil
    service.endStreaming(offer, failed: failed)
    finish(failed)
  }

  private func start() async {
    guard !exited else { return }
    guard service.beginStreaming(offer) else { end(failed: true); return }
    do {
      let first = try await TrialStreamClient.open(api, offer: offer)
      try Task.checkCancellation()
      // 控制中心或系统弹窗盖住时先等它关闭。票据快到期还没回来就放弃。
      while !active, !exited, first.expires.timeIntervalSinceNow > TrialStream.renewalLead {
        try await Task.sleep(for: .milliseconds(200))
      }
      guard !exited else { return }
      guard active, service.isOpening(offer) else { end(failed: true); return }
      let current = TrialPlayback(stream: first.stream, trackStore: TrackMemoryStore(accountData: api.accountData))
      playback = current
      controls = MediaSession(trial: current, metadata: metadata) { _ in end() }
      let session = TrialTicketSession(api: api, offer: offer, lease: first)
      tickets = session
      session.bind(current)
      renewal = Task {
        do {
          while !Task.isCancelled, !exited {
            try await Task.sleep(for: .seconds(1))
            try await session.maintain(current)
          }
        } catch {
          if !Task.isCancelled { end(failed: true) }
        }
      }
      await current.run()
      end(failed: current.state == .failed)
    } catch {
      end(failed: !Task.isCancelled)
    }
  }
}

/// 和正式播放一样只在首次出画前盖住控制层，重载期间保留同一个焦点树。
struct TrialPlaybackScreen: View {
  let api: APIService
  let controls: MediaSession?
  let cancel: () -> Void
  @FocusState private var loadingFocused: Bool

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let controls {
        VideoPlayer(mediaSession: controls)
          .environmentObject(api)
          .disabled(controls.isPlayerCovered)
          .accessibilityHidden(controls.isPlayerCovered)
      }
      if controls?.isWaitingForFirstFrame != false {
        PlaybackLoadingScreen(showsIndicator: true, message: "正在准备试看", failureMessage: nil)
          .focusable()
          .focusEffectDisabled()
          .focused($loadingFocused)
          .onAppear { loadingFocused = true }
          .onExitCommand(perform: cancel)
      }
    }
  }
}
