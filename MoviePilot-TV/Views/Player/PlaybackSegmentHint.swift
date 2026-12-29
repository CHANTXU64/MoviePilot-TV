import SwiftUI
import UIKit

extension VideoPlayer {
  /// 焦点暂时离开只隐藏提示。主动重新呼出控制条可再看一次，同一文件每种提示只播报一次。
  struct SegmentHintHistory {
    private(set) var hasShown = false
    private var announced: [PlaybackSkipKind: UInt64] = [:]

    mutating func enterSegment() {
      hasShown = false
    }

    mutating func changePresentation(from old: ViewState.Presentation, to new: ViewState.Presentation) {
      if new == .controls && (old == .hidden || old == .progress) { hasShown = false }
    }

    mutating func show(_ action: MediaSegmentObserver.Action, voiceOver: Bool) -> Bool {
      hasShown = true
      let kind = action.segment.kind
      guard voiceOver, announced[kind] != action.generation else { return false }
      announced[kind] = action.generation
      return true
    }
  }

  /// 仅显示快捷键，不参与播放器焦点和字幕布局。
  struct SegmentHint: View {
    @ObservedObject var toast: ToastProxy
    @Environment(ViewState.self) private var viewState
    @Environment(MediaSession.self) private var mediaSession
    @EnvironmentObject private var focus: FocusCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var history = SegmentHintHistory()
    @State private var visible: MediaSegmentObserver.Action?

    private var action: MediaSegmentObserver.Action? {
      guard scenePhase == .active, !toast.isPresenting, viewState.allowsSkipShortcut,
        mediaSession.trialReminder.visibleOffer == nil else { return nil }
      return mediaSession.segments.action
    }

    var body: some View {
      let action = action
      let pending = history.hasShown ? nil : action
      ZStack {
        if let action, visible == action {
          PlayPauseDoublePressHint(text: action.segment.kind.actionTitle)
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
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: visible)
      .onChange(of: mediaSession.segments.current) { history.enterSegment() }
      .onChange(of: viewState.presentation) { old, new in
        history.changePresentation(from: old, to: new)
      }
      .onChange(of: action) { visible = nil }
      .task(id: pending) {
        guard let pending else { return }
        // 自动动作在位置确认后的下一轮执行，成功时不闪出快捷键。
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard pending == self.action else { return }
        visible = pending
        if history.show(pending, voiceOver: UIAccessibility.isVoiceOverRunning) {
          UIAccessibility.post(notification: .announcement, argument: "连按两下播放键，" + pending.segment.kind.actionTitle)
        }
      }
      .task(id: visible) {
        guard visible != nil else { return }
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        visible = nil
      }
    }
  }
}
