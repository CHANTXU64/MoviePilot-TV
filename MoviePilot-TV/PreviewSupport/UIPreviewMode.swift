#if DEBUG
  import Foundation
  import Synchronization

  /// UI 预览：每个场景都是完整的真实 App，只换掉网络回包、登录账号和打开的位置。
  /// 只在预览分支的 Debug App 里启用，靠独立 Bundle ID 识别。测试宿主用 `.Testing`，不会进来。
  nonisolated enum UIPreviewMode {
    static let isEnabled = Bundle.main.bundleIdentifier?.hasSuffix(".Preview") == true

    /// `-uiPreviewScene <id>` 直接打开一个场景，供截图和自动驱动使用。
    static let launchSceneID = UserDefaults.standard.string(forKey: "uiPreviewScene")

    /// App 刚打开时清掉上次留在本机的日志、播放记忆、识别结果和图片，画面才不受之前看过的场景影响。
    static func clearCaches() {
      guard isEnabled else { return }
      for item in (try? FileManager.default.contentsOfDirectory(at: .cachesDirectory, includingPropertiesForKeys: nil)) ?? [] {
        try? FileManager.default.removeItem(at: item)
      }
    }
  }

  /// 场景走到哪一步了，写在 Caches 里给 `scripts/ui-preview-shots.py` 看：走完才截图，有问题的场景在电脑上列出来。
  nonisolated enum UIPreviewReport {
    private struct Content: Codable {
      var scene = ""
      var isFinished = false
      var problems: [String] = []
    }

    private static let content = Mutex(Content())

    static func begin(_ scene: String) { update { $0 = Content(scene: scene) } }
    static func finish() { update { $0.isFinished = true } }

    static func problem(_ text: String) {
      Logger.warning("[UI 预览] \(text)")
      update { if !$0.problems.contains(text) { $0.problems.append(text) } }
    }

    /// 全部场景的编号、分组和标题。
    static func writeCatalog(_ scenes: [[String: String]]) { write(scenes, to: "UIPreviewCatalog.json") }

    private static func update(_ change: (inout Content) -> Void) {
      content.withLock {
        change(&$0)
        write($0, to: "UIPreviewReport.json")
      }
    }

    private static func write(_ value: some Encodable, to name: String) {
      guard UIPreviewMode.isEnabled else { return }
      try? JSONEncoder().encode(value).write(to: .cachesDirectory.appending(path: name), options: .atomic)
    }
  }
#endif
