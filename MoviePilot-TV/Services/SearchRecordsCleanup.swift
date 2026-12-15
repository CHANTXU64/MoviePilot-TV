import Combine
import Foundation

/// 搜索页留下的两类本地记录：最近搜索与补全名字。
///
/// 设置页的「清除搜索记录」和登出都从这里清，避免两处各写一遍要清哪些东西。
@MainActor
enum SearchRecordsCleanup {
  /// - Returns: 是否已经把补全库清干净。最近搜索是内存态、必定成功；
  ///   补全库写盘失败或读不到原文件时返回 false，设置页据此提示用户还能再试一次。
  @discardableResult
  static func clear(profileKey: String?) async -> Bool {
    guard let profileKey else { return false }
    SearchHistoryStore.shared.clear(profileKey: profileKey)
    // 补全库要先读盘再清：没读过盘时直接落盘会漏删或多删别的账号。
    // 写盘失败时它保持内存不变，用户可以再点一次；这里至少要让失败留痕，不能静默当成已清干净。
    let written = await SearchSuggestionStore.shared.clear(profileKey: profileKey)
    if !written {
      Logger.warning("[Search] 补全记录未确认落盘，已保留内存中的记录，可再点一次清除")
    }
    return written
  }
}

/// 登出时删除该账号的搜索记录。
///
/// `APIService.logout()` 先把会话换成未登录状态再发 `.sessionDidLogout`，
/// 通知到达时 `apiService.profileKey` 已经是 nil，所以这里自己记住最后一个有效账号标识。
@MainActor
final class SearchRecordsLogoutObserver {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  static let shared = SearchRecordsLogoutObserver()

  private var lastProfileKey: String?
  private var cancellables = Set<AnyCancellable>()
  private var started = false

  func start(apiService: APIService = .shared) {
    guard !started else { return }
    started = true
    lastProfileKey = apiService.profileKey

    // `profileKey` 有 token-only 会话的持久化回退，比会话对象上的字段更稳；
    // `receive(on:)` 让读取发生在会话赋值之后，否则拿到的还是上一个账号。
    apiService.$session
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        guard let self, let key = apiService.profileKey else { return }
        self.lastProfileKey = key
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .sessionDidLogout)
      .sink { [weak self] _ in
        guard let self, let key = self.lastProfileKey else { return }
        self.lastProfileKey = nil
        Task { await SearchRecordsCleanup.clear(profileKey: key) }
      }
      .store(in: &cancellables)
  }
}
