import SwiftUI
import Combine

extension Notification.Name {
  static let searchTargetUnavailable = Notification.Name("searchTargetUnavailable")
  static let searchSitesLoading = Notification.Name("searchSitesLoading")
  static let searchSitesUnavailable = Notification.Name("searchSitesUnavailable")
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
      return .primary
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
      AppSymbol.noticeInfo
    case .success:
      AppSymbol.noticeSuccess
    case .warning:
      AppSymbol.noticeWarning
    case .error:
      AppSymbol.noticeFailure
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

  func showDetailAccessDenied() {
    show(message: "当前账号没有查看详情的权限", type: .warning)
  }

  init(manager: SessionManager) {
    manager.sessions.map(\.instanceID).removeDuplicates().dropFirst()
      .sink { [weak self] _ in
        guard let self else { return }
        self.task?.cancel()
        self.isShowing = false
        self.pageSender = nil
      }
      .store(in: &cancellables)

    manager.accountOperationFailed
      .sink { [weak self] failure in
        let message = switch failure {
        case .switching: "未能切换账号，请重试。"
        case .removal: "账号未能完全移除，请在账号列表中重试。"
        case .logout: "退出登录未完成，请重试。"
        case .expiredCredentials: "登录已失效，本机登录信息未能清除。请重新登录或移除账号。"
        }
        self?.show(message: message, type: .error)
      }
      .store(in: &cancellables)

    manager.notifications(.searchTargetUnavailable)
      .sink { [weak self] _ in
        self?.show(message: "未能识别媒体，也没有可用于搜索的片名。", type: .warning)
      }
      .store(in: &cancellables)

    manager.notifications(.searchSitesLoading)
      .sink { [weak self] _ in
        self?.show(message: "正在加载站点，请稍后再按一次搜索。", type: .info, duration: 3)
      }
      .store(in: &cancellables)

    manager.notifications(.searchSitesUnavailable)
      .sink { [weak self] _ in
        self?.show(message: "指定的站点已停用或不可用，请重新选择搜索站点或修改默认站点。", type: .warning)
      }
      .store(in: &cancellables)

    manager.notifications(.detailAccessDenied)
      .sink { [weak self] _ in
        self?.showDetailAccessDenied()
      }
      .store(in: &cancellables)

    manager.notifications(.subscriptionSaveDidComplete, onMainQueue: true)
      .sink { [weak self] _ in
        self?.show(message: "订阅成功", type: .success)
      }
      .store(in: &cancellables)

    // 只接当前登录的试看服务发来的；用户可能在别的页面，停留久一点。
    manager.notifications(.episodeTrialDidBecomeReady, onMainQueue: true)
      .sink { [weak self] notification in
        guard let message = notification.userInfo?[EpisodeTrialReadyNotice.messageKey] as? String else { return }
        self?.show(message: message, type: .success, duration: 8)
      }
      .store(in: &cancellables)

    manager.notifications(.paginatorDidReachErrorLimit, onMainQueue: true)
      .sink { [weak self] notification in
        let reason = notification.userInfo?[PaginatorFailureNotice.reasonKey] as? String
        self?.show(message: reason ?? "加载数据失败，请重试。", type: .error)
      }
      .store(in: &cancellables)

    manager.notifications(.authenticationNeedsAttention, onMainQueue: true)
      .sink { [weak self] _ in
        self?.show(
          message: "登录状态多次验证失败，下次操作时会自动重试。若仍失败，请检查服务器连接或退出后重新登录。",
          type: .warning
        )
      }
      .store(in: &cancellables)

    manager.notifications(.sessionRecoveryBlocked, onMainQueue: true)
      .sink { [weak self] _ in
        self?.show(
          message: "服务器要求跳转，登录验证已暂停。请在设置中核对服务器地址。如需修改地址，请添加账号。修好后下次操作时会自动重试。",
          type: .warning, duration: 10
        )
      }
      .store(in: &cancellables)
  }

  /// 根节点负责显示，实例内的页面只拿到绑定本实例的发送端。
  /// 换票沿用同一发送端；页面任务晚于实例结束时，连根节点的计时器也不能碰。
  private var pageSender: (source: APIServiceSessionSnapshot, sender: NotificationManager)?
  private var forward: ((String, NotificationType, TimeInterval?) -> Void)?

  private init(forward: @escaping (String, NotificationType, TimeInterval?) -> Void) {
    self.forward = forward
  }

  func sender(for source: APIService) -> NotificationManager {
    let snapshot = source.sessionSnapshot()
    if let pageSender, pageSender.source == snapshot { return pageSender.sender }
    let sender = NotificationManager { [weak self, weak source] message, type, duration in
      guard source?.isSessionUnchanged(from: snapshot) == true, !Task.isCancelled else { return }
      self?.show(message: message, type: type, duration: duration)
    }
    pageSender = (snapshot, sender)
    return sender
  }

  /// 不给 `duration` 时按字数和类型停留。
  func show(message: String, type: NotificationType = .info, duration: TimeInterval? = nil) {
    if let forward { return forward(message, type, duration) }
    task?.cancel()
    self.message = message
    self.type = type
    isShowing = true
    NoticeStyle.announce(message)

    let duration = duration ?? NoticeStyle.duration(for: message, type: type)
    task = Task { [weak self] in
      try? await Task.sleep(for: .seconds(duration))
      guard !Task.isCancelled, let self else { return }
      self.isShowing = false
    }
  }
}
