import Foundation

/// 搜索运行的发布门禁。每次运行冻结发起时的会话；被新运行取代、显式结束、
/// 会话变化、失去所需权限或所在任务取消后，旧运行不得再发布结果或状态。
@MainActor
final class SearchRunGate {
  final class Run {
    fileprivate let session: APIServiceSessionSnapshot

    fileprivate init(session: APIServiceSessionSnapshot) {
      self.session = session
    }

    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}
  }

  private let apiService: APIService
  private let permission: UserPermissionKey
  private var current: Run?

  /// `permission` 是这类搜索成立所需的权限：资源与字幕搜索用 `.search`，
  /// 聚合搜索用 `.discovery`。
  init(apiService: APIService, permission: UserPermissionKey = .search) {
    self.apiService = apiService
    self.permission = permission
  }

  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 功能被拒时普通搜索也没有权限。只在可恢复的流失败时沿用原有回退路径。
  static func allowsFallback(after error: Error) -> Bool {
    if case APIError.confirmedForbidden = error { return false }
    return true
  }

  func begin() -> Run {
    let run = Run(session: apiService.sessionSnapshot())
    current = run
    return run
  }

  /// 不传 run 时结束任意当前运行；传入时只结束仍属于它的运行，旧收尾不清理新运行。
  func end(_ run: Run? = nil) {
    guard run == nil || current === run else { return }
    current = nil
  }

  func owns(_ run: Run) -> Bool {
    current === run
  }

  func isCurrent(_ run: Run) -> Bool {
    current === run
      && apiService.isSessionUnchanged(from: run.session)
      && canAccess(permission)
      && !Task.isCancelled
  }

  /// 把搜索用的权限键折算成账号的功能访问策略：聚合搜索要媒体搜索权限，
  /// 资源与字幕搜索要资源搜索权限。其余键不参与搜索门禁，按无权限处理。
  private func canAccess(_ permission: UserPermissionKey) -> Bool {
    switch permission {
    case .discovery:
      return apiService.accessPolicy.canSearchMedia
    case .search:
      return apiService.accessPolicy.canSearchResources
    case .subscribe, .manage:
      return false
    }
  }

  /// 只按运行归属判断会话是否仍是发起时那一个，不检查权限和取消状态。
  /// 收尾时用来区分「保住结果但结束加载」与「连同结果一起作废」。
  func isSameSession(_ run: Run) -> Bool {
    apiService.isSessionUnchanged(from: run.session)
  }
}
