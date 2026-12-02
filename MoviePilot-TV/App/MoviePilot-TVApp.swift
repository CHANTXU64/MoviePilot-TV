import SwiftUI

@main
struct MoviePilot_TVApp: App {
  /// 全局通知管理器，负责应用顶层的消息提示弹出
  @StateObject private var notificationManager = NotificationManager()
  @StateObject private var topShelfManager = TopShelfManager()
  @StateObject private var topShelfNavigationRouter = TopShelfNavigationRouter()

  init() {
    KingfisherCachePolicy.apply(memoryOptimizationEnabled: true)
    Self.bootstrapLogging()
    // 宿主单测会替换共享会话状态，不能让它触发真实的记录清理。
    guard NSClassFromString("XCTestCase") == nil else { return }
    // 登出后该账号的最近搜索与补全名字要一起删掉，不能留给下一个登录的人。
    SearchRecordsLogoutObserver.shared.start()
    // 补全库要在浏览页面之前读盘，否则先收集到的名字只留在内存、重启即丢。
    Task { await SearchSuggestionStore.shared.prepare() }
  }

  private static func bootstrapLogging() {
    guard NSClassFromString("XCTestCase") == nil else { return }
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
      // Hosted unit tests replace shared session state. Keep their host from
      // publishing those fixtures to the user's Home Screen or starting requests.
      if NSClassFromString("XCTestCase") == nil {
        ContentView()
          .environmentObject(notificationManager)
          .environmentObject(topShelfManager)
          .environmentObject(topShelfNavigationRouter)
      }
    }
  }
}
