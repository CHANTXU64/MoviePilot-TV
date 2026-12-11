import Foundation

/// 起播前交给引擎的语言偏好。不依赖服务器的轨道序号。
nonisolated struct LoadPreferences: Equatable, Sendable {
  var audioLanguages: [String] = []
  var subtitleLanguages: [String] = []
}

nonisolated enum TrackSelectionPolicy {
  /// 起播前：优先选中文字幕（简体在前）；没有中文字幕时由 `AetherPlayer.loadDidReturn` 按片源默认的字幕轨。
  static func loadPreferences() -> LoadPreferences {
    LoadPreferences(audioLanguages: [], subtitleLanguages: ["zh-Hans", "zh"])
  }
}
