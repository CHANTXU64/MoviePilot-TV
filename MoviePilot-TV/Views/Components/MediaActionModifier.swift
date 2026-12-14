import SwiftUI

struct MediaActionModifier: ViewModifier {
  @EnvironmentObject var handler: MediaActionHandler
  @EnvironmentObject var notificationManager: NotificationManager

  func body(content: Content) -> some View {
    content
      .alert("提示", isPresented: $handler.showTMDBNotFoundAlert) {
        Button("确定", role: .cancel) {}
      } message: {
        Text("未识别到此媒体的TMDB信息")
      }
      // 只在次数增加时提示：换成新的 handler（计数归零）不算失败。
      .onChange(of: handler.tmdbRecognitionFailureCount) { oldCount, newCount in
        guard newCount > oldCount else { return }
        notificationManager.show(message: MediaActionHandler.tmdbRecognitionFailureMessage, type: .error)
      }
      .overlay {
        // 次要识别入口仍原地等待，但不再用全屏压暗遮罩挡住页面：短等待不出现，超过延迟只在正中显示带说明的小卡片。
        DelayedProgressOverlay(isActive: handler.isRecognizingTmdb)
      }
  }
}

extension View {
  func mediaActionAlerts() -> some View {
    modifier(MediaActionModifier())
  }
}
