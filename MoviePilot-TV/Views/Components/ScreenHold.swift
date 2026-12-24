import Combine
import SwiftUI

/// 登录、退出和换账号会把根视图整个换掉。这里留住换之前的画面，等新画面准备好再淡出。
/// 换账号要先核对账号，这段时间在刚按的那个账号头像上转圈。
/// 留下的只是一张截图，旧账号的页面照常立即拆除。
///
/// 自身不占位置。盖满屏幕的视图即使是空的，也会让下面的标签栏拿不到焦点，
/// 所以截图只作为图层挂在窗口上。
struct ScreenHold: UIViewRepresentable {
  @ObservedObject var viewModel: ContentViewModel
  let spinnerSpots: AccountSpinnerSpots

  func makeUIView(context: UIViewRepresentableContext<Self>) -> HoldView {
    HoldView(viewModel: viewModel, spinnerSpots: spinnerSpots)
  }

  func updateUIView(_ view: HoldView, context: UIViewRepresentableContext<Self>) {
    view.refresh()
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: HoldView, context: UIViewRepresentableContext<Self>) -> CGSize? {
    .zero
  }

  final class HoldView: UIView {
    nonisolated deinit {}

    private let viewModel: ContentViewModel
    private let spinnerSpots: AccountSpinnerSpots
    private var screenshot: UIView?
    private var spinner: UIView?
    private var subscription: AnyCancellable?

    init(viewModel: ContentViewModel, spinnerSpots: AccountSpinnerSpots) {
      self.viewModel = viewModel
      self.spinnerSpots = spinnerSpots
      super.init(frame: .zero)
      isUserInteractionEnabled = false
      subscription = viewModel.rootWillChange.sink { [weak self] in self?.hold() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func hold() {
      defer { refresh() }
      guard screenshot == nil, let window, window.windowScene?.activationState == .foregroundActive,
        let screenshot = window.snapshotView(afterScreenUpdates: false) else { return }
      screenshot.frame = window.bounds
      window.layer.addSublayer(screenshot.layer)
      self.screenshot = screenshot
    }

    /// 等这一轮更新把新画面放好，再决定继续等还是淡出。
    func refresh() {
      guard screenshot != nil else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if viewModel.isAwaitingRoot { showSpinner() } else { release() }
      }
    }

    private func showSpinner() {
      guard spinner == nil, screenshot != nil, let window else { return }
      let spot = viewModel.sessionManager.indexedAccountID.flatMap { spinnerSpots.frames[$0] }
        ?? CGRect(x: window.bounds.midX - 60, y: window.bounds.midY - 60, width: 120, height: 120)
      let spinner = UIView(frame: spot)
      spinner.isUserInteractionEnabled = false
      spinner.backgroundColor = .black.withAlphaComponent(0.6)
      spinner.layer.cornerRadius = spot.width / 2
      let indicator = UIActivityIndicatorView(style: .large)
      indicator.color = .white
      indicator.center = CGPoint(x: spot.width / 2, y: spot.height / 2)
      let scale = min(1, spot.width * 0.6 / indicator.bounds.width)
      indicator.transform = CGAffineTransform(scaleX: scale, y: scale)
      indicator.startAnimating()
      spinner.addSubview(indicator)
      spinner.alpha = 0
      window.addSubview(spinner)
      self.spinner = spinner
      UIView.animate(withDuration: 0.2) { spinner.alpha = 1 }
    }

    private func release() {
      guard let screenshot else { return }
      let spinner = spinner
      self.screenshot = nil
      self.spinner = nil
      UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
        screenshot.alpha = 0
        spinner?.alpha = 0
      } completion: { _ in
        screenshot.layer.removeFromSuperlayer()
        spinner?.removeFromSuperview()
      }
    }
  }
}

/// 各账号按钮上头像在窗口里的位置，换账号时转圈放在那里。
@MainActor
final class AccountSpinnerSpots {
  nonisolated deinit {}

  fileprivate(set) var frames: [AccountSummary.ID: CGRect] = [:]
}

extension EnvironmentValues {
  @Entry var accountSpinnerSpots: AccountSpinnerSpots? = nil
}

extension View {
  /// 标在能切换账号的按钮的头像上。
  func accountSpinnerSpot(_ id: AccountSummary.ID) -> some View {
    modifier(AccountSpinnerSpot(id: id))
  }
}

private struct AccountSpinnerSpot: ViewModifier {
  let id: AccountSummary.ID
  @Environment(\.accountSpinnerSpots) private var spots

  func body(content: Content) -> some View {
    content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { spots?.frames[id] = $0 }
  }
}
