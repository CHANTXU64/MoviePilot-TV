import SwiftUI

/// 日历按两次触发计时，播放器按第一次松开到第二次按下计时。
struct PlayPauseDoublePressWindow {
  let first: ContinuousClock.Instant
  let interval: Duration

  var deadline: ContinuousClock.Instant { first + interval }

  func contains(_ instant: ContinuousClock.Instant) -> Bool {
    instant >= first && instant < deadline
  }
}

/// 播放键连按两下：给没有合适位置放按钮的页面级动作用（如日历回到今天）。
///
/// 挂在页面内容上，里面任何一个控件有焦点时都能收到。单按不响应。
/// 不要用在单按播放键已有动作的地方（如详情页的剧集卡片）：系统不等第二下，两个动作会一起执行。
private struct PlayPauseDoublePress: ViewModifier {
  let isEnabled: Bool
  let action: () -> Void

  /// 第二下最晚隔多久。
  private static let interval: Duration = .milliseconds(450)

  @State private var lastPress: PlayPauseDoublePressWindow?

  func body(content: Content) -> some View {
    let handler: (() -> Void)? = isEnabled ? { press() } : nil
    content.onPlayPauseCommand(perform: handler)
  }

  private func press() {
    let now = ContinuousClock.now
    if let lastPress, lastPress.contains(now) {
      self.lastPress = nil
      action()
    } else {
      lastPress = .init(first: now, interval: Self.interval)
    }
  }
}

extension View {
  func onPlayPauseDoublePress(isEnabled: Bool = true, perform action: @escaping () -> Void) -> some View {
    modifier(PlayPauseDoublePress(isEnabled: isEnabled, action: action))
  }
}

/// 告诉用户连按两下播放键能做什么，如「连按两下 ⏯ 回到今天」。只是文字，不能聚焦。
struct PlayPauseDoublePressHint: View {
  let text: String

  var body: some View {
    HStack(spacing: 8) {
      Text("连按两下")
      Image(systemName: AppSymbol.playPauseButton)
        .accessibilityLabel("播放键")
      Text(text)
    }
    .accessibilityElement(children: .combine)
  }
}
