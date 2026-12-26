import AVKit
import UIKit

/// 引擎负责与电视协商显示模式。只有首帧可见且引擎已放行时才揭开起播界面。
@MainActor
enum DisplayModeGate {
  static var matchContentEnabled: Bool {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return (scene?.keyWindow ?? scene?.windows.first)?.avDisplayManager.isDisplayCriteriaMatchingEnabled ?? true
  }

  static func canRevealVideo(
    status: AetherPlayer.Status, hasFirstFrame: Bool, isAwaitingDisplaySwitch: Bool
  ) -> Bool {
    switch status {
    case .playing, .paused, .seeking:
      return hasFirstFrame && !isAwaitingDisplaySwitch
    case .idle, .loading, .ended, .failed:
      // 首帧前失败仍可自动换版，只有最终失败才由全屏界面显示错误。
      return false
    }
  }
}
