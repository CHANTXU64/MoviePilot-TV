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
    private var opening: Task<Void, Never>?

    struct Sheet: Identifiable {
      let id = UUID()
      let content: AnyView
    }

    init(_ scene: UIPreviewScene) async throws {
      self.scene = scene
      Self.resetPreferences()
      let keychain = UIPreviewKeychain(isBroken: scene.isKeychainBroken)
      UIPreviewBackend.use([])
      let signIn = Self.makeManager(keychain)
      // 每个账号登录后，头像由账号列表存进本机，重新打开时才像平时那样都有。
      let accountList = SessionAccountBook(manager: signIn)
      for account in scene.accounts {
        _ = try await signIn.login(username: account, password: "preview", serverURL: UIPreviewBackend.serverURL)
        for _ in 0..<40 where accountList.accounts.contains(where: { $0.loginName == account && $0.avatar == nil }) {
          try await Task.sleep(for: .milliseconds(50))
        }
        if scene.signedOut.contains(account) { signIn.logout() }
      }
      scene.prepare(signIn.current.accountData)
      UIPreviewBackend.use(scene.overrides)
      manager = Self.makeManager(keychain)
      accountBook = SessionAccountBook(manager: manager)
      manager.accountData.searchSuggestions.activate(manager.current.accountData.searchAccount?.key)
      viewModel = ContentViewModel(manager: manager)
      selectTab(for: scene.opening)
    }

    private func selectTab(for opening: UIPreviewScene.Opening) {
      switch opening {
      case .tab(let tab): viewModel.selectedTab = tab
      case .page: viewModel.selectedTab = .recommend
      case .sheet(let page, _): selectTab(for: page)
      default: break
      }
    }

    /// tvOS 18 的面板是全屏的，弹出和关掉时底下的界面也算消失和出现；每个场景只打开一次，中途不能停。
    func openOnce() {
      guard opening == nil else { return }
      opening = Task { await open() }
    }

    func close() { opening?.cancel() }

    /// 界面出来以后再打开二级页和面板、替用户点几步，和用户自己点进去的顺序一致。
    private func open() async {
      let start = ContinuousClock.now
      while viewModel.isPreparingStartupSession, !Task.isCancelled {
        // 停在第一个画面的场景可能就是要看核对账号时的等待。App 最多等五秒，所以马上就截。
        if case .launch = scene.opening, scene.steps.isEmpty, start.duration(to: .now) > .seconds(1.2) { return UIPreviewReport.finish() }
        try? await Task.sleep(for: .milliseconds(50))
      }
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled else { return }
      await open(scene.opening)
      try? await Task.sleep(for: .seconds(1))
      await UIPreviewHand.perform(scene.steps, in: viewModel)
      if !Task.isCancelled { UIPreviewReport.finish() }
    }

    private func open(_ opening: UIPreviewScene.Opening) async {
      switch opening {
      case .launch: break
      // 服务器版本和登录时不同等情况下 App 会重建会话、回到首页。
      case .tab(let tab): viewModel.selectedTab = tab
      case .page(let push):
        push(viewModel.recommendNavigation)
        await UIPreviewHand.waitForPageFocus()
      case .accountForm(let mode): viewModel.accountForm = AccountFormRequest(mode: mode)
      case .play(let start): start(manager.current.sessionScope.playbackCoordinator)
      case .sheet(let page, let content):
        await open(page)
        try? await Task.sleep(for: .seconds(1))
        sheet = Sheet(content: content(manager.current))
      }
    }

    private static func makeManager(_ keychain: UIPreviewKeychain) -> SessionManager {
      SessionManager(
        store: SessionStore(keychain: keychain), shelfStore: { try TopShelfSharedStore.openAppGroupStore() },
        searchSuggestionURL: SearchSuggestionStore.defaultStorageURL, retainsAccounts: true)
    }

    /// 只清预览 App 自己的偏好，每个场景都从刚装好的样子开始。存在 Caches 里的在 App 打开时清。
    private static func resetPreferences() {
      guard UIPreviewMode.isEnabled, let identifier = Bundle.main.bundleIdentifier else { return }
      UserDefaults.standard.removePersistentDomain(forName: identifier)
      // 更新说明只在自己的场景里弹，不挡住其他设置页。
      UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: AppChangelog.presentedVersionKey)
    }
  }

  /// 登录信息只留在内存里，换场景就没有了。
  private final class UIPreviewKeychain: SessionKeychain {
    private let isBroken: Bool
    private var values: [String: String] = [:]
    init(isBroken: Bool) { self.isBroken = isBroken }
    func save(_ value: String, service: String, account: String) -> Bool {
      guard !isBroken else { return false }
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
        .onAppear { stage.openOnce() }
    }
  }
#endif
