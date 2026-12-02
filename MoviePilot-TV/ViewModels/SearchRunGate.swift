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
      && apiService.canAccess(permission)
      && !Task.isCancelled
  }

  /// 只按运行归属判断会话是否仍是发起时那一个，不检查权限和取消状态。
  /// 收尾时用来区分「保住结果但结束加载」与「连同结果一起作废」。
  func isSameSession(_ run: Run) -> Bool {
    apiService.isSessionUnchanged(from: run.session)
  }
}
