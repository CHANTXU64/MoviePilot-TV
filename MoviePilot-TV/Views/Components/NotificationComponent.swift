import SwiftUI
import UIKit

/// 右上角提示条的位置、动画和停留时间。普通页面的通知、播放器的消息和快捷键提示都用这一套。
enum NoticeStyle {
  static let maxWidth: CGFloat = 720
  /// 单行高度的一半：一行是胶囊，折行后是同样圆角的方块。
  static let cornerRadius: CGFloat = 36
  static let animation = Animation.easeInOut(duration: 0.2)

  /// 出现时淡入并轻微下移，消失时原地淡出。减弱动态效果时只有淡入淡出。
  static func transition(reduceMotion: Bool) -> AnyTransition {
    reduceMotion ? .opacity : .asymmetric(insertion: .offset(y: -20).combined(with: .opacity), removal: .opacity)
  }

  /// 按字数给够读完的时间。警告和失败再短也多留一会儿，免得错过。
  static func duration(for message: String, type: NotificationType) -> TimeInterval {
    switch message.count {
    case ...12: type == .warning || type == .error ? 5 : 3
    case ...30: 5
    case ...50: 8
    default: 12
    }
  }

  /// 提示条不能聚焦，开着旁白时要主动念出来。
  @MainActor
  static func announce(_ message: String) {
    guard UIAccessibility.isVoiceOverRunning else { return }
    UIAccessibility.post(notification: .announcement, argument: message)
  }
}

/// 提示条的外观：左边放图标或倒计时，右边是文字，超出宽度就折行。只是文字，不能聚焦。
struct NoticeBanner<Leading: View, Label: View>: View {
  @ViewBuilder let leading: Leading
  @ViewBuilder let label: Label

  var body: some View {
    HStack(spacing: 16) {
      leading
      label.fixedSize(horizontal: false, vertical: true)
    }
    .font(.body.weight(.semibold))
    .foregroundStyle(.primary)
    .padding(.horizontal, 28)
    .padding(.vertical, 18)
    .frame(minHeight: NoticeStyle.cornerRadius * 2)
    .playerGlass(in: RoundedRectangle(cornerRadius: NoticeStyle.cornerRadius, style: .continuous))
    .frame(maxWidth: NoticeStyle.maxWidth, alignment: .trailing)
    // 页面底色固定是暗的，浅色外观下也按深色画，字才看得清。
    .environment(\.colorScheme, .dark)
    .allowsHitTesting(false)
  }
}

/// 一句话的提示：图标说明是成功、警告、失败还是普通消息。
struct NoticeMessage: View {
  let message: String
  let type: NotificationType

  var body: some View {
    NoticeBanner {
      Image(systemName: type.icon)
        .foregroundStyle(type.tintColor)
        .accessibilityHidden(true)
    } label: {
      Text(message)
    }
  }
}

/// 叠在一起的提示：新的固定出现在最上面，旧的往下让；上面的先消失时，下面的移回原位。
struct NoticeStackView: View {
  @ObservedObject var stack: NoticeStack
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .trailing, spacing: 16) {
      ForEach(stack.notices) { notice in
        NoticeMessage(message: notice.message, type: notice.type)
          // 减弱动态效果时只给淡入淡出加动画，位置直接换。
          .transition(NoticeStyle.transition(reduceMotion: reduceMotion).animation(NoticeStyle.animation))
      }
    }
    .animation(reduceMotion ? nil : NoticeStyle.animation, value: stack.notices.map(\.id))
  }
}

struct NotificationModifier: ViewModifier {
  @EnvironmentObject var notificationManager: NotificationManager

  func body(content: Content) -> some View {
    content.overlay(alignment: .topTrailing) {
      NoticeStackView(stack: notificationManager.stack)
    }
  }
}

extension View {
  func withNotification() -> some View {
    self.modifier(NotificationModifier())
  }
}
