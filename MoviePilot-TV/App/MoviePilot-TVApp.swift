import SwiftUI

@main
struct MoviePilot_TVApp: App {
  private let sessions: SessionManager?

  init() {
    KingfisherCachePolicy.apply(memoryOptimizationEnabled: true)
    // 测试宿主不读取或迁移持久化会话，也不启动主屏同步。
    guard NSClassFromString("XCTestCase") == nil else {
      sessions = nil
      return
    }
    Self.bootstrapLogging()
    sessions = SessionManager(shelfStore: TopShelfSharedStore.appGroupStore())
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

  init(manager: SessionManager) {
    self.manager = manager
    _notifications = StateObject(wrappedValue: NotificationManager(manager: manager))
    _topShelf = StateObject(wrappedValue: TopShelfManager(manager: manager))
  }

  var body: some View {
    ContentView(viewModel: ContentViewModel(manager: manager))
      .environmentObject(notifications)
      .environmentObject(topShelf)
      .environmentObject(router)
  }
}
