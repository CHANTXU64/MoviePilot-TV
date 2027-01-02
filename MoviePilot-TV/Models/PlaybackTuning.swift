import Foundation

/// 按这台 Apple TV 的播放环境保存，所有账号共用。
nonisolated struct PlaybackTuning: Equatable, Sendable {
  enum Animation: String, CaseIterable {
    case off, restore, soft, denoise, upscaleOnly

    var title: String {
      switch self {
      case .off: "标准"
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

  enum ReadAhead: String, CaseIterable {
    case automatic, oneMinute, fiveMinutes, tenMinutes, maximum

    var title: String {
      switch self {
      case .automatic: "自动"
      case .oneMinute: "约 1 分钟"
      case .fiveMinutes: "约 5 分钟"
      case .tenMinutes: "约 10 分钟"
      case .maximum: "尽可能多"
      }
    }

    /// 引擎按每段约 4 秒计算预读窗口，并按可用空间限制实际缓存量。
    var forwardBufferSegments: Int? {
      switch self {
      case .automatic: nil
      case .oneMinute: 15
      case .fiveMinutes: 75
      case .tenMinutes: 150
      case .maximum: .max
      }
    }
  }

  var upscaling = false
  var animeMode: Animation = .off
  var modelSize: ModelSize = .small
  var preferAtmos = false
  var convertsHDR10PlusToDolbyVision = false
  var foldsDolbyVisionFEL = false
  var nativeVideoFrameRecovery = false
  var fastStart = true
  var readAhead: ReadAhead = .automatic

  var dolbyVisionSummary: String {
    switch (convertsHDR10PlusToDolbyVision, foldsDolbyVisionFEL) {
    case (false, false): "默认"
    case (true, false): "HDR10+ 转换"
    case (false, true): "FEL 曲线增强"
    case (true, true): "HDR10+ 转换和 FEL 增强"
    }
  }

  private static let key = "playbackTuning"

  static func read(from defaults: UserDefaults = .standard) -> Self {
    let values = defaults.dictionary(forKey: key) ?? [:]
    var tuning = Self()
    tuning.animeMode = Animation(rawValue: values["animation"] as? String ?? "") ?? .off
    // 旧版普通超分与 Anime4K 可以独立启用。保存过总开关后，关闭时仍保留算法和模型选择。
    tuning.upscaling = values["upscaling"] as? Bool
      ?? (tuning.animeMode != .off || defaults.object(forKey: "upscalesFullHDVideo") as? Bool == true)
    tuning.modelSize = ModelSize(rawValue: values["size"] as? String ?? "") ?? .small
    tuning.preferAtmos = values["preferAtmos"] as? Bool ?? tuning.preferAtmos
    tuning.convertsHDR10PlusToDolbyVision = values["convertsHDR10PlusToDolbyVision"] as? Bool ?? false
    tuning.foldsDolbyVisionFEL = values["foldsDolbyVisionFEL"] as? Bool ?? false
    tuning.nativeVideoFrameRecovery = values["nativeVideoFrameRecovery"] as? Bool ?? false
    tuning.fastStart = values["fastStart"] as? Bool ?? tuning.fastStart
    tuning.readAhead = ReadAhead(rawValue: values["readAhead"] as? String ?? "") ?? .automatic
    return tuning
  }

  func save(to defaults: UserDefaults = .standard) {
    defaults.set([
      "upscaling": upscaling, "animation": animeMode.rawValue, "size": modelSize.rawValue,
      "preferAtmos": preferAtmos, "fastStart": fastStart, "readAhead": readAhead.rawValue,
      "convertsHDR10PlusToDolbyVision": convertsHDR10PlusToDolbyVision,
      "foldsDolbyVisionFEL": foldsDolbyVisionFEL,
      "nativeVideoFrameRecovery": nativeVideoFrameRecovery,
    ] as [String: Any], forKey: Self.key)
  }
}
