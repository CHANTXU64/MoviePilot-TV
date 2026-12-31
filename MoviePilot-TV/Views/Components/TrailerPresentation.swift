import SwiftUI

/// 绑定到整个详情页，预告按钮尚未出现或来源变更时仍有稳定的加载和全屏呈现位置。
struct TrailerPresentation: ViewModifier {
  let api: APIService
  let request: TrailerRequest?
  @Binding var plan: TrailerPlan?
  @Binding var presented: TrailerPlan?
  let onResult: (TrailerPlan, TrailerPlan.Result) -> Void
  @State private var pending: (TrailerPlan, TrailerPlan.Result)?

  func body(content: Content) -> some View {
    content
      .task(id: request) {
        guard let request else { plan = nil; return }
        if plan?.request != request, let current = plan?.matching(request, using: api) {
          plan = current
          return
        }
        let found = await request.discover(using: api)
        guard !Task.isCancelled else { return }
        plan = found
      }
      .onReceive(api.navigationResets) { _ in pending = nil; presented = nil }
      .fullScreenCover(item: $presented, onDismiss: afterDismiss) { current in
        TrailerPlayerView(api: api, plan: current) { result in
          guard presented?.id == current.id else { return }
          pending = (current, result)
          presented = nil
        }
      }
  }

  private func afterDismiss() {
    defer { pending = nil }
    guard let (current, result) = pending else { return }
    onResult(current, result)
  }
}

extension TrailerPlan {
  /// 头部按钮上的短名称；提示里仍用 `title`。
  var buttonTitle: String { isExtra ? title : "预告" }

  var accessibilityHint: String {
    switch source {
    case .local: isExtra ? "在应用内播放制作花絮" : "本地预告片无法播放时会尝试打开 YouTube"
    case .youtube: externalOnlyURL == nil ? "在应用内播放，无法起播时尝试打开 YouTube" : "在 YouTube 中打开预告片"
    }
  }
}
