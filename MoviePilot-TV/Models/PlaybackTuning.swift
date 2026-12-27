import Foundation

/// 与 1080P 超分、无损环绕声一样，按这台 Apple TV 的显示与音响环境保存。
nonisolated struct PlaybackTuning: Equatable, Sendable {
  enum Animation: String, CaseIterable {
    case off, restore, soft, denoise, upscaleOnly

    var title: String {
      switch self {
      case .off: "关闭"
      case .restore: "修复线条"
      case .soft: "柔和修复"
      case .denoise: "降噪"
      case .upscaleOnly: "仅放大"
      }
    }
  }

  enum ModelSize: String, CaseIterable {
    case small, medium, large

    var title: String {
      switch self {
      case .small: "小"
      case .medium: "中"
      case .large: "大"
      }
    }
  }

  var animeMode: Animation = .off
  var modelSize: ModelSize = .small
  var preferAtmos = false
  var fastStart = true
  var trueHD = false

  private static let key = "playbackTuning"

  static func read(from defaults: UserDefaults = .standard) -> Self {
    let values = defaults.dictionary(forKey: key) ?? [:]
    var tuning = Self()
    tuning.animeMode = Animation(rawValue: values["animation"] as? String ?? "") ?? .off
    tuning.modelSize = ModelSize(rawValue: values["size"] as? String ?? "") ?? .small
    tuning.preferAtmos = values["preferAtmos"] as? Bool ?? tuning.preferAtmos
    tuning.fastStart = values["fastStart"] as? Bool ?? tuning.fastStart
    tuning.trueHD = values["trueHD"] as? Bool ?? tuning.trueHD
    return tuning
  }

  func save(to defaults: UserDefaults = .standard) {
    defaults.set([
      "animation": animeMode.rawValue, "size": modelSize.rawValue,
      "preferAtmos": preferAtmos, "fastStart": fastStart,
      "trueHD": trueHD,
    ] as [String: Any], forKey: Self.key)
  }
}
