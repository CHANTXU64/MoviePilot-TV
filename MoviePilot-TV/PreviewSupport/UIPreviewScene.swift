#if DEBUG
  import SwiftUI

  /// 一个预览场景：在默认的假服务器上，哪些回包不同、用谁登录、打开到哪里、再替用户点几步。
  /// 不在这里拼界面；要看的画面必须由正式代码自己走到。场景清单在 `UIPreviewScenes.swift`。
  struct UIPreviewScene: Identifiable {
    enum Group: String, CaseIterable {
      case account = "打开与账号"
      case home = "媒体库"
      case subscriptions = "订阅"
      case browse = "推荐与探索"
      case search = "搜索"
      case detail = "详情"
      case episodes = "单集与试看"
      case playback = "播放"
      case status = "状态"
      case settings = "设置"
      case sheets = "面板"
      /// 截图脚本按这个名字找，清单在 `UIPreviewDocs.swift`。
      case docs = "文档配图"
    }

    indirect enum Opening {
      /// 停在 App 自己决定的第一个画面。
      case launch
      case tab(ContentViewModel.Tab)
      case page((ImageNavigationCoordinator) -> Void)
      case accountForm(AccountSignInView.Mode)
      case play((PlaybackCoordinator) -> Void)
      /// 面板和它底下的画面。
      case sheet(over: Opening = .tab(.home), (APIService) -> AnyView)
    }

    private(set) var id: String
    private(set) var group: Group
    private(set) var title: String
    /// 文档配图属于文档的哪一章。
    private(set) var chapter = ""
    let opening: Opening
    /// 依次登录，最后一个是当前账号。
    let accounts: [String]
    let overrides: [UIPreviewOverride]
    /// 打开以后再替用户点的几步。
    private(set) var steps: [UIPreviewStep]
    /// 登录之后、重新打开之前要改的本机设置。
    let prepare: (AccountDataScope) -> Void
    /// 登录后又退出的账号，打开时要重新输入密码。
    var signedOut: Set<String> = []
    /// 钥匙串不能用，登录信息存不进去。
    var isKeychainBroken = false

    init(
      _ id: String, _ group: Group, _ title: String, _ opening: Opening, accounts: [String] = ["admin"],
      _ overrides: KeyValuePairs<String, UIPreviewReply> = [:], steps: [UIPreviewStep] = [], prepare: @escaping (AccountDataScope) -> Void = { _ in }
    ) {
      self.id = id
      self.group = group
      self.title = title
      self.opening = opening
      self.accounts = accounts
      self.overrides = overrides.map { UIPreviewOverride(pattern: $0.key, reply: $0.value) }
      self.steps = steps
      self.prepare = prepare
    }

    func signedOut(_ names: String...) -> Self {
      var scene = self
      scene.signedOut = Set(names)
      return scene
    }

    func withBrokenKeychain() -> Self {
      var scene = self
      scene.isKeychainBroken = true
      return scene
    }

    /// 同一个画面换个编号，给文档配图用。
    func figure(_ name: String, _ caption: String, chapter: String, then more: [UIPreviewStep]) -> Self {
      var scene = self
      (scene.id, scene.group, scene.title, scene.chapter) = ("doc." + name, .docs, caption, chapter)
      scene.steps += more
      return scene
    }

    /// 用正式模型解码夹具，字段写错时直接停在这里。
    static func decode<Value: Decodable>(_ json: Any) -> Value {
      try! JSONDecoder().decode(Value.self, from: UIPreviewReply.encoded(json))
    }

    static func media(_ id: Int) -> MediaInfo { decode(UIPreviewMoviePilot.media(UIPreviewLibrary.title(id)!)) }

    static func detail(_ id: Int) -> Opening { .page { $0.push(media(id)) } }
  }
#endif
