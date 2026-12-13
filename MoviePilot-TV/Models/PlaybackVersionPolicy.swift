import Foundation

/// 只比较同一条目可播放的版本。片长差异可用于提示，改变播放和观看记录则需要明确标注。
nonisolated enum PlaybackVersionPolicy {
  enum Hint: Sendable {
    case ordinary, part, extra

    init(name: String?, container: String?, path: String? = nil) {
      // 只看文件名，不让上级目录、地址参数或服务器的条目 ID 参与识别。
      let file = path?.split(whereSeparator: { $0 == "?" || $0 == "#" }).first?
        .split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
      let labels = [name, file].compactMap { $0?.lowercased() }
      if ["iso", "bluray", "dvd"].contains(container?.lowercased() ?? "") || file?.lowercased().hasSuffix(".iso") == true
        || labels.contains(where: { $0.range(of: Self.partPattern, options: .regularExpression) != nil }) {
        self = .part
      } else if labels.contains(where: { $0.range(of: Self.extraPattern, options: .regularExpression) != nil }) {
        self = .extra
      } else {
        self = .ordinary
      }
    }

    private static let partPattern =
      #"(?:^|[^\p{L}\d])(?:disc|disk|cd|part|pt|vol(?:ume)?)[ ._-]*\d+|第[一二三四五六七八九十\d]+[碟盘部卷]|[上中下][集部篇卷]"#
    private static let extraPattern =
      #"(?:^|[^\p{L}\d])(?:trailers?|samples?|featurettes?|extras?)(?:$|[^\p{L}])|花絮|预告片?|预览片|样片"#
  }

  enum Role: Equatable {
    case regular
    /// 仅标注片长。保留顺序、选轨记忆和进度。
    case short
    /// 有明确的附加内容标记，且存在时长足够的其他可播版本。
    case extra
  }

  static func roles(_ versions: [(seconds: Double?, hint: Hint)]) -> [Role] {
    let reference = versions.compactMap { seconds, hint -> Double? in
      guard hint != .extra, let seconds, seconds.isFinite, seconds > 0 else { return nil }
      return seconds
    }.max()
    return versions.map { seconds, hint in
      guard let reference, let seconds, seconds.isFinite, seconds > 0, seconds < reference / 2 else {
        return .regular
      }
      return hint == .extra ? .extra : .short
    }
  }

  static func playable(_ sources: [ServerMediaSource]) -> [(source: ServerMediaSource, role: Role)] {
    let playable = sources.filter(\.isDirectlyPlayable)
    let roles = roles(playable.map { ($0.runtimeSeconds, $0.versionHint) })
    return Array(zip(playable, roles))
  }

  /// 即使同片长的普通版本不可播，条目时长也可能来自它。只有可播版本能作为判定花絮的参照。
  static func isExtraRuntime(_ seconds: Double, in versions: [(seconds: Double?, hint: Hint, playable: Bool)]) -> Bool {
    guard !versions.contains(where: { $0.seconds == seconds && $0.hint != .extra }) else { return false }
    let playable = versions.filter(\.playable).map { (seconds: $0.seconds, hint: $0.hint) }
    return zip(playable, roles(playable)).contains { version, role in version.seconds == seconds && role == .extra }
  }

  static func lengthText(seconds: Double) -> String {
    seconds < 60 ? "不到 1 分钟" : "\(Int((seconds / 60).rounded())) 分钟"
  }
}
