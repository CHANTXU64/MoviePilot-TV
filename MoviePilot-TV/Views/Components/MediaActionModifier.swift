import SwiftUI

struct MediaActionModifier: ViewModifier {
  @EnvironmentObject var handler: MediaActionHandler

  func body(content: Content) -> some View {
    content
      .alert("提示", isPresented: $handler.showTMDBNotFoundAlert) {
        Button("确定", role: .cancel) {}
      } message: {
        Text("未识别到此媒体的TMDB信息")
      }
      .overlay {
        // 次要识别入口仍原地等待，但不再用全屏压暗遮罩挡住页面：短等待不出现，超过延迟只给一个轻量转圈。
        DelayedProgressOverlay(isActive: handler.isRecognizingTmdb)
      }
  }
}

extension View {
  func mediaActionAlerts() -> some View {
    modifier(MediaActionModifier())
  }
}
