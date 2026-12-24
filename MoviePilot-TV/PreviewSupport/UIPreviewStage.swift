#if DEBUG
  import SwiftUI

  /// 一个场景的舞台：用假账号真的登录一遍，再像重新打开 App 那样恢复登录，然后打开到指定位置。
  @MainActor
  @Observable
  final class UIPreviewStage {
    let scene: UIPreviewScene
    let manager: SessionManager
    let accountBook: SessionAccountBook
    let viewModel: ContentViewModel
    var sheet: Sheet?

    struct Sheet: Identifiable {
      let id = UUID()
      let content: AnyView
    }

    init(_ scene: UIPreviewScene) async throws {
      self.scene = scene
      Self.resetPreferences()
      let keychain = UIPreviewKeychain()
      UIPreviewBackend.use([])
      let signIn = Self.makeManager(keychain)
      for account in scene.accounts {
        _ = try await signIn.login(username: account, password: "preview", serverURL: UIPreviewBackend.serverURL)
      }
      scene.prepare()
      UIPreviewBackend.use(scene.overrides)
      manager = Self.makeManager(keychain)
      accountBook = SessionAccountBook(manager: manager)
      manager.accountData.searchSuggestions.activate(manager.current.accountData.searchAccount?.key)
      viewModel = ContentViewModel(manager: manager)
      switch scene.opening {
      case .tab(let tab): viewModel.selectedTab = tab
      case .page: viewModel.selectedTab = .recommend
      case .settings: viewModel.selectedTab = .system
      default: break
      }
    }

    /// 界面出来以后再打开二级页和面板，和用户自己点进去的顺序一致。
    func open() async {
      while viewModel.isPreparingStartupSession { try? await Task.sleep(for: .milliseconds(50)) }
      try? await Task.sleep(for: .milliseconds(300))
      switch scene.opening {
      case .launch, .tab: break
      case .settings(let page): viewModel.openSettings(page)
      case .page(let push): push(viewModel.recommendNavigation)
      case .accountForm(let mode): viewModel.accountForm = AccountFormRequest(mode: mode)
      case .play(let start): start(manager.current.sessionScope.playbackCoordinator)
      case .sheet(let content):
        try? await Task.sleep(for: .seconds(1))
        sheet = Sheet(content: content(manager.current))
      }
    }

    private static func makeManager(_ keychain: UIPreviewKeychain) -> SessionManager {
      SessionManager(
        store: SessionStore(keychain: keychain), shelfStore: { try TopShelfSharedStore.openAppGroupStore() },
        searchSuggestionURL: SearchSuggestionStore.defaultStorageURL, retainsAccounts: true)
    }

    /// 只清预览 App 自己的偏好，每个场景都从刚装好的样子开始。
    private static func resetPreferences() {
      guard UIPreviewMode.isEnabled, let identifier = Bundle.main.bundleIdentifier else { return }
      UserDefaults.standard.removePersistentDomain(forName: identifier)
      // 更新说明只在自己的场景里弹，不挡住其他设置页。
      UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: AppChangelog.presentedVersionKey)
    }
  }

  /// 登录信息只留在内存里，换场景就没有了。
  private final class UIPreviewKeychain: SessionKeychain {
    private var values: [String: String] = [:]
    func save(_ value: String, service: String, account: String) -> Bool {
      values[service + account] = value
      return true
    }
    func read(service: String, account: String) -> String? { values[service + account] }
    func delete(service: String, account: String) -> Bool {
      values[service + account] = nil
      return true
    }
  }

  struct UIPreviewStageView: View {
    @State var stage: UIPreviewStage

    var body: some View {
      ApplicationRoot(manager: stage.manager, accountBook: stage.accountBook, viewModel: stage.viewModel)
        .sheet(item: $stage.sheet) { $0.content.environmentObject(stage.manager.current) }
        .task { await stage.open() }
    }
  }
#endif
