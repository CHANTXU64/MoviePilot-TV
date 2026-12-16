import SwiftUI
import Combine

extension Notification.Name {
  static let detailAccessDenied = Notification.Name("detailAccessDenied")
}

extension APIService {
  func requireDetailAccess() -> Bool {
    guard accessPolicy.canViewDetails else {
      NotificationCenter.default.post(name: .detailAccessDenied, object: self)
      return false
    }
    return true
  }
}

enum NotificationType {
  case info
  case success
  case warning
  case error

  var tintColor: Color {
    switch self {
    case .info:
      return .blue
    case .success:
      return .green
    case .warning:
      return .orange
    case .error:
      return .red
    }
  }

  var icon: String {
    switch self {
    case .info:
      AppSymbol.info
    case .success:
      AppSymbol.success
    case .warning:
      AppSymbol.warning
    case .error:
      AppSymbol.failure
    }
  }
}

@MainActor
class NotificationManager: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published private(set) var isShowing: Bool = false
  @Published private(set) var message: String = ""
  @Published private(set) var type: NotificationType = .info

  private var task: Task<Void, Never>?
  private var cancellables = Set<AnyCancellable>()
  private var observedSessionUIIdentity: String

  func showDetailAccessDenied() {
    show(message: "当前账号没有查看详情的权限", type: .warning)
  }

  init() {
    observedSessionUIIdentity = APIService.shared.uiIdentity
    APIService.shared.sessionManager.$session
      .dropFirst()
      .sink { [weak self] session in
        guard let self else { return }
        let shouldHide = session.token == nil
          || session.uiIdentity != self.observedSessionUIIdentity
        self.observedSessionUIIdentity = session.uiIdentity
        guard shouldHide else { return }
        self.task?.cancel()
        self.isShowing = false
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .detailAccessDenied, object: APIService.shared)
      .sink { [weak self] _ in
        self?.showDetailAccessDenied()
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .subscriptionSaveDidComplete)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.show(message: "订阅成功", type: .success)
      }
      .store(in: &cancellables)

    // 只接当前登录的试看服务发来的；用户可能在别的页面，停留久一点。
    NotificationCenter.default.publisher(for: .episodeTrialDidBecomeReady, object: APIService.shared)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] notification in
        guard let message = notification.userInfo?[EpisodeTrialReadyNotice.messageKey] as? String else { return }
        self?.show(message: message, type: .success, duration: 8)
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .paginatorDidReachErrorLimit)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.show(message: "加载数据失败，请重试。", type: .error)
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .authenticationNeedsAttention)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.show(
          message: "登录状态反复验证失败，请前往设置的连接信息，选择“刷新登录凭据”。",
          type: .warning
        )
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .sessionRecoveryBlocked)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.show(
          message: "服务器要求跳转，已停止自动验证登录状态。请在设置的“连接”中核对服务器地址。如需修改，请退出登录后重新填写。",
          type: .warning
        )
      }
      .store(in: &cancellables)
  }

  func show(message: String, type: NotificationType = .info, duration: TimeInterval = 5) {
    task?.cancel()
    self.message = message
    self.type = type
    withAnimation(.spring()) {
      self.isShowing = true
    }

    task = Task { [weak self] in
      let nanoseconds = UInt64(max(0, duration) * 1_000_000_000)
      try? await Task.sleep(nanoseconds: nanoseconds)
      guard !Task.isCancelled, let self else { return }
      withAnimation(.spring()) {
        self.isShowing = false
      }
    }
  }
}
