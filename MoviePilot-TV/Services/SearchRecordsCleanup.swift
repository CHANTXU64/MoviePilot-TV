import Combine
import Foundation

/// 搜索页留下的两类本地记录：最近搜索与补全名字。
///
/// 设置页的「清除搜索记录」和登出都从这里清，避免两处各写一遍要清哪些东西。
@MainActor
enum SearchRecordsCleanup {
  static func clear(profileKey: String?) {
    guard let profileKey else { return }
    SearchHistoryStore.shared.clear(profileKey: profileKey)
    SearchSuggestionStore.shared.clear(profileKey: profileKey)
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

    apiService.$session
      .sink { [weak self] state in
        guard let self, let key = state.profileKey else { return }
        self.lastProfileKey = key
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .sessionDidLogout)
      .sink { [weak self] _ in
        guard let self, let key = self.lastProfileKey else { return }
        self.lastProfileKey = nil
        SearchRecordsCleanup.clear(profileKey: key)
      }
      .store(in: &cancellables)
  }
}
