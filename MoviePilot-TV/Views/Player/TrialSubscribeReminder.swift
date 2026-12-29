import Combine
import Foundation
import Observation
import SwiftUI
import UIKit

/// 试看的那一集看过一半时，在播放器里提示可以连按两下播放键，打开这一季的订阅面板。
///
/// 提示不抢焦点、不暂停。片头片尾快捷键优先，正片里留不出空档就不提醒。
@MainActor
@Observable
final class TrialSubscribeReminder {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 倒计时几秒。
  static let countdownSeconds = 5
  private static let gapSeconds = 5
  /// 提示消失后，这段时间里按下的第一下仍算数：用户可能正好在它消失时按。
  static let grace: Duration = .milliseconds(500)

  struct Offer: Equatable, Identifiable {
    let episodeKey: String
    let seasonKey: String
    /// 交给订阅面板的草稿。
    let draft: Subscribe

    /// 「第 1 季」「特别篇」。
    var seasonTitle: String { draft.season == 0 ? "特别篇" : "第 \(draft.season ?? 1) 季" }

    var id: String { episodeKey }
    static func == (lhs: Offer, rhs: Offer) -> Bool { lhs.episodeKey == rhs.episodeKey }
  }

  private enum Phase {
    /// 还没到一半，或还不知道播的是哪一集。
    case waiting
    case checking
    /// 可以提醒，等播放器空出来再显示。
    case ready(Offer)
    case showing(Offer)
    /// 倒计时刚结束，提示已经收起。
    case closed(Offer, acceptsUntil: ContinuousClock.Instant)
    /// 这一集不用再管：不是试看来的、已经订阅，或用户已经打开过订阅面板。
    case finished
  }

  private var phase = Phase.waiting
  /// 订阅面板正开着的那一季，由 `InAppPlaybackScreen` 弹出。
  private(set) var editing: Offer?
  @ObservationIgnored private weak var screen: MediaSession?
  @ObservationIgnored private var episodeKey: String?
  @ObservationIgnored private var checkTask: Task<Void, Never>?
  @ObservationIgnored private var countdownTask: Task<Void, Never>?
  @ObservationIgnored private var accountChanges: AnyCancellable?

  /// 播放器现在能不能显示提示，由 `TrialSubscribeHint` 写入。
  @ObservationIgnored var canDisplay = false {
    didSet { if canDisplay != oldValue { updateDisplay() } }
  }

  var visibleOffer: Offer? {
    guard case .showing(let offer) = phase else { return nil }
    return offer
  }

  // MARK: 播放条目

  /// 换集时重新判断；同一集换版本、切段或重试时沿用已有结论。
  func prepare(_ screen: MediaSession) {
    self.screen = screen
    if let episodeKey, episodeKey == Self.keys(of: screen.session)?.episode { return }
    reset()
  }

  func stop() {
    reset()
    screen = nil
  }

  private func reset() {
    checkTask?.cancel()
    checkTask = nil
    episodeKey = nil
    editing = nil
    dismissOffer(.waiting)
  }

  private static func keys(of session: PlaybackSession) -> (episode: String, season: String)? {
    guard let queued = session.episode,
      let key = EpisodeTrialRequest.key(
        tmdbID: queued.context.tmdbID, episode: queued.episode, episodeGroup: queued.context.episodeGroup)
    else { return nil }
    return (key, EpisodeTrialRequest.seasonKey(
      tmdbID: queued.context.tmdbID, season: queued.episode.seasonNumber, episodeGroup: queued.context.episodeGroup))
  }

  /// 每次确认播放位置时调用。已有查询结果时只等合适的显示时机。
  func confirm(_ position: Double, playing: Bool) {
    guard playing, let screen else { return }
    if case .ready = phase { return updateDisplay(at: position) }
    guard case .waiting = phase, isPlaybackReady,
      // 从首页直接播的条目，是哪一集可能晚一点才查到。
      let queued = screen.session.episode, canStartCountdown(on: screen, at: position),
      let api = screen.session.scope.apiService
    else { return }
    guard let keys = Self.keys(of: screen.session), api.accessPolicy.canSubscribe(to: "电视剧"),
      api.sessionScope.episodeTrial.remindsSubscription(episodeKey: keys.episode, seasonKey: keys.season)
    else {
      phase = .finished
      return
    }
    episodeKey = keys.episode
    phase = .checking
    let offer = Offer(episodeKey: keys.episode, seasonKey: keys.season, draft: Self.draft(for: queued))
    checkTask = Task { [weak self, weak api] in
      guard let api else { return }
      let needed = await SessionOperation.$isBackground.withValue(true) { await Self.needsSubscription(offer.draft, api: api) }
      guard let self, !Task.isCancelled, case .checking = self.phase else { return }
      self.checkTask = nil
      self.phase = needed ? .ready(offer) : .finished
      self.updateDisplay()
    }
  }

  private static func draft(for queued: QueuedEpisode) -> Subscribe {
    let context = queued.context
    return Subscribe(
      id: nil, name: context.seriesName ?? "", year: context.seriesYear, type: "电视剧",
      season: queued.episode.seasonNumber, poster: context.seriesPosterPath, state: "N", last_update: nil,
      tmdbid: context.tmdbID, media_source: "themoviedb", media_id: String(context.tmdbID),
      episode_group: context.episodeGroup)
  }

  /// 这一季没有订阅、媒体库里也还缺集时才提醒。没查成时这次不提醒，下次播放再看。
  private static func needsSubscription(_ draft: Subscribe, api: APIService) async -> Bool {
    let media = draft.navigationMediaInfo()
    do {
      guard try await api.fetchSubscriptionLookup(media: media, season: draft.season) == nil else { return false }
      let missing = try await api.checkSeasonsNotExists(
        mediaInfo: MediaInfo(
          tmdb_id: draft.tmdbid, source: draft.media_source, media_id: draft.media_id, title: draft.name,
          type: draft.type, year: draft.year, season: draft.season, episode_group: draft.episode_group))
      return missing.contains { $0.season == draft.season }
    } catch {
      if !(error is CancellationError) {
        Logger.warning("[试看] 没能确认这一季要不要订阅，这次不提醒：\(error.localizedDescription)")
      }
      return false
    }
  }

  // MARK: 倒计时

  /// 查订阅和实际展示之间可能回跳。两次都按观看进度的跳转观察期判断，并给片头片尾快捷键留出空档。
  private func canStartCountdown(on screen: MediaSession, at position: Double) -> Bool {
    guard let total = screen.timelineRuntime, total > .zero,
      (screen.timeline?.elapsed(.seconds(position)) ?? .seconds(position)) * 2 >= total,
      screen.session.canAdoptPlayingPosition(position), let duration = screen.runtime?.seconds
    else { return false }
    let rate = screen.effectiveRate
    let through = position + Double(Self.countdownSeconds + Self.gapSeconds) * rate
    return through <= duration && screen.segments.visibleSegments.allSatisfy { segment in
      if let end = segment.introSkipTarget { return position >= end + Double(Self.gapSeconds) * rate }
      return through <= segment.start
    }
  }

  private func updateDisplay(at position: Double? = nil) {
    switch phase {
    case .ready(let offer) where canDisplay:
      guard let screen, isPlaybackReady, canStartCountdown(on: screen, at: position ?? screen.seconds.seconds),
        let api = screen.session.scope.apiService,
        api.sessionScope.episodeTrial.remindsSubscription(episodeKey: offer.episodeKey, seasonKey: offer.seasonKey)
      else { return }
      phase = .showing(offer)
      // 同账号换票不结束播放，但归属待核对时要同时撤掉提示和双击宽限。
      accountChanges = api.automaticWriteConditionsChanged.sink { [weak self, weak api] in
        if api?.session.canMaintainAccount != true { self?.dismissOffer(.finished) }
      }
      countdownTask = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(Self.countdownSeconds)) } catch { return }
        self?.countdownDidEnd()
      }
    case .showing(let offer) where !canDisplay:
      dismissOffer(.ready(offer))
    default: break
    }
  }

  private func dismissOffer(_ next: Phase) {
    countdownTask?.cancel()
    countdownTask = nil
    accountChanges = nil
    phase = next
  }

  func countdownDidEnd(at now: ContinuousClock.Instant = .now) {
    guard case .showing(let offer) = phase else { return }
    countdownTask?.cancel()
    countdownTask = nil
    phase = .closed(offer, acceptsUntil: now + Self.grace)
    markReminded(offer)
  }

  // MARK: 连按两下

  /// 单按仍要能暂停，所以只在正在播放、没有跳转时接管播放键。
  var isPlaybackReady: Bool {
    guard let screen else { return false }
    return screen.session.scope.isActive && !screen.session.isPlayingExtra && screen.state == .playback
      && !screen.isPlayerCovered && screen.activity == nil && screen.playbackRequestStatus == .playing
      && screen.enginePlayer.isPlaying
  }

  /// 第一下按下时能不能打开订阅面板。
  func offer(at now: ContinuousClock.Instant) -> Offer? {
    guard isPlaybackReady else { return nil }
    switch phase {
    case .showing(let offer): return offer
    case .closed(let offer, let deadline) where now < deadline: return offer
    default: return nil
    }
  }

  /// 第一下已经算数时，第二下不再受提示收起时间的限制。
  func accepts(_ offer: Offer) -> Bool {
    guard isPlaybackReady else { return false }
    switch phase {
    case .showing(let current), .closed(let current, _): return current == offer
    default: return false
    }
  }

  /// 暂停并打开订阅面板。打开过就算提醒过，关掉面板不再提醒。
  func perform(_ offer: Offer) {
    guard accepts(offer), let screen else { return }
    dismissOffer(.finished)
    markReminded(offer)
    // 先记下面板再暂停：控制条据此知道这次暂停不用露出来。
    editing = offer
    screen.setPlaybackRequestStatus(status: .paused)
  }

  /// 正常关闭时续播，中断面板接手时等用户重试。
  func endEditing(resumePlayback: Bool = true) {
    guard editing != nil else { return }
    editing = nil
    if resumePlayback { screen?.setPlaybackRequestStatus(status: .playing) }
  }

  private func markReminded(_ offer: Offer) {
    screen?.session.scope.apiService?.sessionScope.episodeTrial.finishSubscribeReminder(seasonKey: offer.seasonKey)
  }
}

extension VideoPlayer {
  /// 「连按两下播放键订阅第 1 季」，左边的圈显示还有几秒自动消失。只是文字，不能聚焦。
  struct TrialSubscribeHint: View {
    @ObservedObject var toast: ToastProxy
    @Environment(ViewState.self) private var viewState
    @Environment(MediaSession.self) private var mediaSession
    @EnvironmentObject private var focus: FocusCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canDisplay: Bool {
      let reminder = mediaSession.trialReminder
      return scenePhase == .active && !toast.isPresenting && viewState.allowsSkipShortcut && reminder.isPlaybackReady
        && mediaSession.segments.action == nil
    }

    var body: some View {
      let reminder = mediaSession.trialReminder
      let offer = reminder.visibleOffer
      ZStack {
        if let offer {
          HStack(spacing: 16) {
            CountdownRing(seconds: TrialSubscribeReminder.countdownSeconds)
            PlayPauseDoublePressHint(text: "订阅\(offer.seasonTitle)")
          }
          .font(.subheadline.bold())
          .foregroundStyle(.primary)
          .padding(.vertical, 16)
          .padding(.horizontal, 24)
          .playerGlass(in: Capsule())
          .transition(reduceMotion ? .identity : .opacity)
        }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: offer)
      .onChange(of: canDisplay, initial: true) { _, value in reminder.canDisplay = value }
      .onDisappear { reminder.canDisplay = false }
      .onChange(of: offer) { _, offer in
        guard let offer, UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: "连按两下播放键，订阅\(offer.seasonTitle)")
      }
    }
  }

  /// 逐渐走完的圈，中间是剩余秒数。减弱动态效果时每秒退一格。
  private struct CountdownRing: View {
    let seconds: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var remaining: Int
    @State private var fraction: CGFloat = 1

    init(seconds: Int) {
      self.seconds = seconds
      _remaining = State(initialValue: seconds)
    }

    var body: some View {
      ZStack {
        Circle().stroke(.primary.opacity(0.25), lineWidth: 4)
        Circle()
          .trim(from: 0, to: reduceMotion ? CGFloat(remaining) / CGFloat(seconds) : fraction)
          .stroke(.primary, style: StrokeStyle(lineWidth: 4, lineCap: .round))
          .rotationEffect(.degrees(-90))
        Text("\(remaining)")
          .font(.caption2.bold())
          .monospacedDigit()
      }
      .frame(width: 44, height: 44)
      .onAppear {
        withAnimation(.linear(duration: Double(seconds))) { fraction = 0 }
      }
      .task {
        while remaining > 1 {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          remaining -= 1
        }
      }
    }
  }
}
