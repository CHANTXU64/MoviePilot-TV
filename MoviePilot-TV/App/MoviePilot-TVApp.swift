import SwiftUI

@main
struct MoviePilot_TVApp: App {
  private let sessions: SessionManager?
  private let accountBook: SessionAccountBook?

  init() {
    #if DEBUG
      if UIPreviewMode.isEnabled { UIPreviewBackend.install() }
    #endif
    KingfisherCachePolicy.apply(memoryOptimizationEnabled: true)
    // 测试会自行布置登录记录。宿主不能抢先读取或迁移这些记录，也不能据此发起后台请求或同步主屏。
    guard NSClassFromString("XCTestCase") == nil else {
      sessions = nil
      accountBook = nil
      return
    }
    Self.bootstrapLogging()
    #if DEBUG
      guard !UIPreviewMode.isEnabled else {
        sessions = nil
        accountBook = nil
        return
      }
    #endif
    let manager = SessionManager(
      shelfStore: { try TopShelfSharedStore.openAppGroupStore() },
      searchSuggestionURL: SearchSuggestionStore.defaultStorageURL, retainsAccounts: true)
    sessions = manager
    accountBook = SessionAccountBook(manager: manager)
    manager.accountData.searchSuggestions.activate(manager.current.accountData.searchAccount?.key)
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
      if let sessions, let accountBook {
        ApplicationRoot(manager: sessions, accountBook: accountBook)
      }
      #if DEBUG
        if UIPreviewMode.isEnabled { UIPreviewRoot() }
      #endif
    }
  }
}

struct ApplicationRoot: View {
  let manager: SessionManager
  let accountBook: SessionAccountBook
  private let makeViewModel: () -> ContentViewModel
  @StateObject private var notifications: NotificationManager
  @StateObject private var topShelf: TopShelfManager
  @StateObject private var router = TopShelfNavigationRouter()

  init(
    manager: SessionManager, accountBook: SessionAccountBook, viewModel: ContentViewModel? = nil
  ) {
    self.manager = manager
    self.accountBook = accountBook
    makeViewModel = { viewModel ?? ContentViewModel(manager: manager) }
    _notifications = StateObject(wrappedValue: NotificationManager(manager: manager))
    _topShelf = StateObject(wrappedValue: TopShelfManager(manager: manager))
  }

  var body: some View {
    ContentView(viewModel: makeViewModel())
      .environment(\.accountBook, accountBook)
      .environmentObject(notifications)
      .environmentObject(topShelf)
      .environmentObject(router)
  }
}
