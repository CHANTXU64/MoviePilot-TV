import Observation
import SwiftUI
import UIKit

/// 片头片尾提示什么时候显示。连按两下只在提示显示时有效，提示收起后播放键只管暂停和播放，
/// 所以画面和播放键读同一份。
///
/// 同一个文件里每种提示只自动显示一次，共 5 秒。中途被跳转、缓冲或消息打断时，恢复后只补完剩下的时间。
@MainActor
@Observable
final class SegmentHintTimer {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  typealias Action = MediaSegmentObserver.Action

  static let displayTime: Duration = .seconds(5)
  /// 提示收起后，这段时间里按下的第一下仍算数：用户可能正好在它消失时按。
  static let grace: Duration = .milliseconds(500)
  /// 打断后剩得太少就不再补，免得一闪而过。
  private static let shortestDisplay: Duration = .seconds(1)

  private(set) var visible: Action?
  @ObservationIgnored private var offered: Action?
  @ObservationIgnored private var shownAt: ContinuousClock.Instant?
  @ObservationIgnored private var closed: (action: Action, acceptsUntil: ContinuousClock.Instant)?
  @ObservationIgnored private var generation: UInt64?
  /// 每种提示还能显示多久，没有记录就是还没显示过。
  @ObservationIgnored private var remaining: [PlaybackSkipKind: Duration] = [:]
  @ObservationIgnored private var announced = Set<PlaybackSkipKind>()
  @ObservationIgnored private var task: Task<Void, Never>?

  /// 画面现在能提示什么，由 `SegmentHint` 写入。
  func offer(_ action: Action?, at now: ContinuousClock.Instant = .now) {
    guard offered != action else { return }
    interrupt(at: now)
    closed = nil
    offered = action
    if let action, generation != action.generation {
      generation = action.generation
      remaining = [:]
      announced = []
    }
    schedule()
  }

  /// 呼出控制条只重新计时当前片段。正在显示时原位续满，不再等首次显示的延迟。
  func rearm(at now: ContinuousClock.Instant = .now) {
    guard let offered else { return }
    task?.cancel()
    task = nil
    closed = nil
    remaining[offered.segment.kind] = nil
    if visible == offered { shownAt = now }
    schedule()
  }

  private func schedule() {
    guard task == nil, let offered, timeLeft(offered) > .zero else { return }
    let start = shownAt
    task = Task { [weak self] in
      do {
        if start == nil {
          // 自动动作在位置确认后的下一轮执行，成功时不闪出快捷键。
          try await Task.sleep(for: .milliseconds(100))
          try Task.checkCancellation()
          self?.show(offered)
        }
        guard let shownAt = self?.shownAt, let left = self?.timeLeft(offered) else { return }
        try await Task.sleep(until: shownAt + left, clock: .continuous)
        try Task.checkCancellation()
        self?.expire()
      } catch { return }
    }
  }

  private func timeLeft(_ action: Action) -> Duration { remaining[action.segment.kind] ?? Self.displayTime }

  /// 返回这次要显示多久。
  @discardableResult
  func show(_ action: Action, at now: ContinuousClock.Instant = .now) -> Duration? {
    guard offered == action else { return nil }
    visible = action
    shownAt = now
    let kind = action.segment.kind
    if UIAccessibility.isVoiceOverRunning, announced.insert(kind).inserted {
      UIAccessibility.post(notification: .announcement, argument: "连按两下播放键，" + kind.actionTitle)
    }
    return timeLeft(action)
  }

  /// 显示满了，收起。
  func expire(at now: ContinuousClock.Instant = .now) {
    guard let action = visible else { return }
    closed = (action, now + Self.grace)
    remaining[action.segment.kind] = .zero
    hide()
  }

  private func interrupt(at now: ContinuousClock.Instant) {
    if let visible, let shownAt {
      let left = timeLeft(visible) - (now - shownAt)
      remaining[visible.segment.kind] = left < Self.shortestDisplay ? .zero : left
    }
    hide()
  }

  private func hide() {
    task?.cancel()
    task = nil
    shownAt = nil
    if visible != nil { visible = nil }
  }

  /// 第一下按下时能不能执行 `action`。
  func accepts(_ action: Action, at now: ContinuousClock.Instant) -> Bool {
    if visible == action { return true }
    guard let closed else { return false }
    return closed.action == action && now < closed.acceptsUntil
  }
}

extension VideoPlayer {
  /// 仅显示快捷键，不参与播放器焦点和字幕布局。
  struct SegmentHint: View {
    @ObservedObject var stack: NoticeStack
    @Environment(ViewState.self) private var viewState
    @Environment(MediaSession.self) private var mediaSession
    @EnvironmentObject private var focus: FocusCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var action: MediaSegmentObserver.Action? {
      guard scenePhase == .active, stack.notices.isEmpty, viewState.allowsSkipShortcut,
        mediaSession.trialReminder.visibleOffer == nil else { return nil }
      return mediaSession.segments.action
    }

    var body: some View {
      let hint = mediaSession.segments.hint
      let action = action
      let shown = hint.visible == action ? action : nil
      ZStack {
        if let shown {
          NoticeBanner {
          } label: {
            PlayPauseDoublePressHint(text: shown.segment.kind.actionTitle)
          }
          .transition(NoticeStyle.transition(reduceMotion: reduceMotion))
        }
      }
      .accessibilityHidden(true)
      .animation(NoticeStyle.animation, value: shown)
      .onChange(of: action, initial: true) { _, action in hint.offer(action) }
      .onChange(of: viewState.presentation) { old, new in
        if new == .controls, old == .hidden || old == .progress { hint.rearm() }
      }
      .onDisappear { hint.offer(nil) }
    }
  }
}
