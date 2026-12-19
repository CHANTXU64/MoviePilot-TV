import SwiftUI

@main
struct MoviePilot_TVApp: App {
  private let sessions: SessionManager?

  init() {
    KingfisherCachePolicy.apply(memoryOptimizationEnabled: true)
    // 测试会自行布置登录记录。宿主不能抢先读取或迁移这些记录，也不能据此发起后台请求或同步主屏。
    guard NSClassFromString("XCTestCase") == nil else {
      sessions = nil
      return
    }
    Self.bootstrapLogging()
    let manager = SessionManager(shelfStore: TopShelfSharedStore.appGroupStore())
    sessions = manager
    // 补全库要在浏览页面之前读盘，否则先收集到的名字只留在内存、重启即丢。
    Task { await SearchSuggestionStore.shared.prepare() }
  }

  private static func bootstrapLogging() {
    Logger.bootstrap(
      handler: MultiplexLogHandler(handlers: [
        PrintLogHandler(),
        PersistentLogHandler(store: .shared),
      ]))
    PersistentLogStore.shared.pruneExpired()
  }

  /// 应用程序主入口，挂载全局根视图
  var body: some Scene {
    WindowGroup {
      if let sessions {
        ApplicationRoot(manager: sessions)
      }
    }
  }
}

private struct ApplicationRoot: View {
  let manager: SessionManager
  @StateObject private var notifications: NotificationManager
  @StateObject private var topShelf: TopShelfManager
  @StateObject private var router = TopShelfNavigationRouter()
  /// 登出后该账号的最近搜索与补全名字要一起删掉，不能留给下一个登录的人。
  @StateObject private var searchRecords: SearchRecordsLogoutObserver

  init(manager: SessionManager) {
    self.manager = manager
    _notifications = StateObject(wrappedValue: NotificationManager(manager: manager))
    _topShelf = StateObject(wrappedValue: TopShelfManager(manager: manager))
    _searchRecords = StateObject(wrappedValue: SearchRecordsLogoutObserver(manager: manager))
  }

  var body: some View {
    ContentView(viewModel: ContentViewModel(manager: manager))
      .environmentObject(notifications)
      .environmentObject(topShelf)
      .environmentObject(router)
  }
}
