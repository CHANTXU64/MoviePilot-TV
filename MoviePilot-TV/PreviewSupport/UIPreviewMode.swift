#if DEBUG
  import Foundation

  /// UI 预览：每个场景都是完整的真实 App，只换掉网络回包、登录账号和打开的位置。
  /// 只在预览分支的 Debug App 里启用，靠独立 Bundle ID 识别。测试宿主用 `.Testing`，不会进来。
  nonisolated enum UIPreviewMode {
    static let isEnabled = Bundle.main.bundleIdentifier?.hasSuffix(".Preview") == true

    /// `-uiPreviewScene <id>` 直接打开一个场景，供截图和自动驱动使用。
    static let launchSceneID = UserDefaults.standard.string(forKey: "uiPreviewScene")
  }
#endif
