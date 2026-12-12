import AVKit
import UIKit

/// 电视显示模式（tvOS「匹配内容」）的状态；测试用替身实现。
@MainActor
protocol DisplayModeSwitching: AnyObject {
  var isDisplayCriteriaMatchingEnabled: Bool { get }
  var isDisplayModeSwitchInProgress: Bool { get }
}

extension AVDisplayManager: DisplayModeSwitching {}

/// 起播遮挡的样子（见 `PlaybackLoadingScreen`）。
enum StartupCover: Equatable {
  /// 黑底正中转圈：还在准备。
  case loading
  /// 纯黑：电视正在切换显示模式。切换时 HDMI 本来就黑屏，切完很快就绪时直接出画面，中间不再闪一下转圈。
  case blank
}

/// 起播时整屏盖住播放界面，首帧备好才揭开（Apple TV App 的做法）：准备期间黑底转圈，电视切换显示模式时纯黑。
/// 开了「匹配内容」时，播放器按读出的片源格式向电视申请帧率和动态范围，电视随即切换 HDMI 模式并黑屏几秒。
/// 何时揭开只看播放器：AetherEngine 在切换期间压住起播，切完（或认定电视没有真的切换）才开播。
/// 系统的「正在切换」标记只决定遮挡的样子，不决定何时揭开：电视已经是所需帧率的倍数时（如 59.94Hz 播 29.97 帧），
/// 标记照样会亮两三秒，电视却一直在出画面；等它清掉，声音会先播一两秒才见画面。
/// 取舍：引擎没等完电视真的切换就开播时（切换超过引擎的等待上限，或远端 HLS 直通这类不压起播的路线），
/// 遮挡也随之揭开，切换剩下的时间里电视本身黑屏，切完直接出画面和控制条。这是有意的，
/// 换来的是上面那种假切换不再多黑两三秒，不要改回等标记清掉。
@MainActor
enum DisplayModeGate {
  struct Timing {
    /// 切换结束后过了这么久还没就绪，纯黑换回转圈。切完通常马上就绪，这时直接揭开；远端慢时不让人对着纯黑干等。
    var loadingResumeDelay: Duration = .seconds(1)
    /// 「正在切换」最多按纯黑显示这么久，之后换回转圈：标记可能卡住不清，不能一直纯黑。
    /// 只管样子，不管何时揭开（揭开见 `wait`）。
    var blankLimit: Duration = .seconds(8)
    /// 播放器一直不就绪时最多盖这么久，之后交给播放器自己的界面。准备期间有转圈，正常的慢起播在这之前就绪或报错。
    var loadingTimeout: Duration = .seconds(30)
    var poll: Duration = .milliseconds(50)
  }

  /// 前台窗口的显示管理器，播放器也是向它申请显示模式。
  static var currentDisplay: (any DisplayModeSwitching)? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return (scene?.keyWindow ?? scene?.windows.first)?.avDisplayManager
  }

  /// 可以揭开遮挡的播放器状态：首帧已备好，且起播不再等电视切换显示模式。
  /// 出错或已结束也算，交给播放失败或播完的流程处理。
  static func isSettled(status: AetherPlayer.Status, hasFirstFrame: Bool, isAwaitingDisplaySwitch: Bool) -> Bool {
    switch status {
    case .idle, .loading:
      return false
    case .ended, .failed:
      return true
    case .playing, .paused, .seeking:
      return hasFirstFrame && !isAwaitingDisplaySwitch
    }
  }

  /// 等到可以揭开遮挡，期间遮挡样子有变就交给 `show`；调用方先按 `.loading` 盖上。
  /// 播放器就绪、播放器一直不就绪到超时，或任务被取消时返回。
  static func wait(
    for display: (any DisplayModeSwitching)?,
    timing: Timing = Timing(),
    show: (StartupCover) -> Void = { _ in },
    isPlayerSettled: () -> Bool
  ) async {
    let clock = ContinuousClock()
    let start = clock.now
    var cover = StartupCover.loading
    /// 正在进行的切换从何时开始。
    var switchStart: ContinuousClock.Instant?
    /// 最近一次切换何时结束。
    var lastSwitchEnd: ContinuousClock.Instant?

    func present(_ next: StartupCover) {
      guard next != cover else { return }
      cover = next
      show(next)
    }

    while !Task.isCancelled {
      if isPlayerSettled() { return }
      let now = clock.now
      if start.duration(to: now) >= timing.loadingTimeout { return }
      if display?.isDisplayModeSwitchInProgress == true {
        let began = switchStart ?? now
        switchStart = began
        present(began.duration(to: now) >= timing.blankLimit ? .loading : .blank)
      } else {
        if switchStart != nil {
          switchStart = nil
          lastSwitchEnd = now
        }
        if let end = lastSwitchEnd, end.duration(to: now) >= timing.loadingResumeDelay {
          present(.loading)
        }
      }
      guard (try? await Task.sleep(for: timing.poll)) != nil else { return }
    }
  }
}
