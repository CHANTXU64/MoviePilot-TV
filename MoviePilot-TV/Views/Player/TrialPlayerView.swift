import SwiftUI

/// 独立于媒体库播放队列。不会上报已看、续播、自动连播或触发播放订阅。
struct TrialPlayerView: View {
  let api: APIService
  let service: EpisodeTrialService
  let offer: TrialStreamClient.Offer
  let finish: (Bool) -> Void
  @Environment(\.scenePhase) private var phase
  @State private var playback: TrialPlayback?
  @State private var exited = false
  @State private var renewal: Task<Void, Never>?
  @State private var tickets: TrialTicketSession?

  var body: some View {
    Button(action: toggle) {
      ZStack {
        Color.black
        if let playback { playback.surface }
        if playback?.paused == true {
          Image(systemName: AppSymbol.playbackPaused)
            .font(.system(size: 90)).foregroundStyle(.white).shadow(radius: 10)
        } else if let playback, playback.state != .playing, playback.relocation != nil {
          ProgressView("正在等待文件整理").foregroundStyle(.white)
        } else if playback?.state == .waiting {
          ProgressView(playback?.waitingForNetwork == true ? "正在等待网络恢复" : "正在等待下载").foregroundStyle(.white)
        } else if playback?.state != .playing {
          ProgressView("正在准备试看").foregroundStyle(.white)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focusEffectDisabled()
    .ignoresSafeArea()
    .accessibilityLabel(playback?.paused == true ? "继续试看" : "暂停试看")
    .accessibilityHint("长按选择音轨和字幕，按返回键退出")
    .contextMenu {
      if let playback, playback.state == .playing {
        let player = playback.player
        if player.audioTracks.count > 1 {
          Menu("音轨") {
            ForEach(player.audioTracks) { track in
              Button(trackTitle(track, selected: player.selectedAudioTrackID)) {
                if playback.state == .playing { _ = player.selectAudioTrack(track.id) }
              }
            }
          }
        }
        if !player.subtitleTracks.isEmpty {
          Menu("字幕") {
            Button("关闭字幕") { player.selectSubtitleTrack(nil) }
            ForEach(player.subtitleTracks) { track in
              Button(trackTitle(track, selected: player.selectedSubtitleTrackID)) {
                if playback.state == .playing { player.selectSubtitleTrack(track.id) }
              }
            }
          }
        }
      }
    }
    .onPlayPauseCommand(perform: toggle)
    .onExitCommand { end() }
    .onChange(of: playback?.state) { _, state in
      if state == .playing { service.timing.mark(offer.key, .streamFirstFrame) }
    }
    .onChange(of: phase) { _, next in
      if next == .background { end() }
      else if next == .inactive { playback?.setPaused(true) }
    }
    .onReceive(api.sessionInvalidationPublisher(for: offer.snapshot)) { end() }
    .onReceive(api.navigationResets) { _ in end() }
    .onDisappear { end() }
    .task { await start() }
  }

  private func trackTitle(_ track: PlayerTrack, selected: Int?) -> String {
    let name = track.title ?? track.language ?? track.codec
    return "\(selected == track.id ? "✓ " : "")\(track.id) · \(name)"
  }

  private func toggle() {
    guard let playback, !exited else { return }
    playback.setPaused(!playback.paused)
  }

  private func end(failed: Bool = false) {
    guard !exited else { return }
    exited = true
    renewal?.cancel()
    tickets?.cancel()
    playback?.stop()
    service.endStreaming(offer, failed: failed)
    finish(failed)
  }

  private func start() async {
    guard !exited, service.beginStreaming(offer) else { end(); return }
    do {
      let first = try await TrialStreamClient.open(api, offer: offer)
      try Task.checkCancellation()
      guard !exited, service.streamOffer(offer.key) == offer, phase == .active else { end(); return }
      let current = TrialPlayback(stream: first.stream, trackStore: TrackMemoryStore(accountData: api.accountData))
      playback = current
      let session = TrialTicketSession(api: api, offer: offer, lease: first)
      tickets = session
      current.player.trialRenewal = { [weak current, weak session] sent in
        guard let current, let session, sent["X-Trial-Ticket"] == session.lease.stream.ticket else { return }
        try? await session.refresh(current)
      }
      renewal = Task {
        do {
          while !Task.isCancelled, !exited {
            try await Task.sleep(for: .seconds(1))
            guard service.streamingEnabled, TrialStreamClient.eligible(api),
              api.session.credentialID == offer.credential else { end(); return }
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
