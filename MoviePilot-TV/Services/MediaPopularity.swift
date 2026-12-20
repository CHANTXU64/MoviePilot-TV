import Foundation

/// 同一来源的搜索结果共用加分公式，收集关联候选时单独区分影片和人物的门槛。
nonisolated enum MediaPopularity {
  enum Scale: Hashable {
    case tmdb, anilist
  }

  static func scale(source: String?, person: Bool = false) -> Scale? {
    switch MediaIdentifier.normalizedString(source)?.lowercased() {
    case "themoviedb": .tmdb
    case "anilist" where !person: .anilist
    default: nil
    }
  }

  static func points(_ popularity: Double?, scale: Scale?) -> Int? {
    // nil 表示来源没有可比较的热度标准；已知来源缺值或零热度均不加分。
    guard let scale else { return nil }
    guard let value = popularity, value.isFinite, value > 0 else { return 0 }
    let base = scale == .anilist ? 6.0 : 3.0
    return Int((min(log10(1 + value) / base, 1) * 149).rounded())
  }

  /// 关联行仅取显著热门的一部分。人物指数通常小于影片指数。
  static func isPopular(_ points: Int, person: Bool) -> Bool {
    points >= (person ? 50 : 75)
  }
}
