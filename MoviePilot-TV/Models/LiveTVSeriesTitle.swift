import Foundation

/// 从节目名里取出剧名。国内的节目单把集数写在节目名里，每一集的名字都不同，要按剧名才能录到整部剧。
nonisolated enum LiveTVSeriesTitle {
  /// 节目名带集数，或者另有单集名。
  static func isEpisode(_ program: LiveTVProgram) -> Bool {
    program.subtitle != nil || name(in: program.title) != program.title
  }

  static func name(in title: String) -> String {
    var rest = title.trimmingCharacters(in: .whitespacesAndNewlines)[...]
    // 「黄金剧场:」「经典剧场46集：」「综艺喜乐汇-2026-1354 」是栏目，后面才是剧名。
    while let match = rest.firstMatch(of: /^(?:[^:：]*(?:剧|影院|动画)[^:：]*[:：]|\S+[-—]\d+\s)\s*(?=\S)/) {
      rest = rest[match.range.upperBound...]
    }
    // 「(9)」「[46]」「34/40」「第12集」以及后面的内容。
    if let episode = rest.firstMatch(
      of: /\s*(?:[\(（\[【]\s*第?\d+\s*[集回期]?\s*[\)）\]】]|第\s*\d+\s*[集回期]|\d+\s*[\/／]\s*\d+)/),
      episode.range.lowerBound > rest.startIndex
    {
      rest = rest[..<episode.range.lowerBound]
    }
    let name = rest.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：-—")))
    return name.isEmpty ? title : name
  }
}
