import Foundation

/// 播放列表和节目单对同一个频道的叫法常常不一样（「CCTV-1综合」「CCTV1」「CCTV-1 高清」），这里把名字归一后再比。
nonisolated enum LiveTVNameMatching {
  struct Keys: Equatable {
    /// 只去掉空格、横线这类分隔，保留「高清」等差别。
    let exact: String
    /// 依次放宽的写法：去掉括号里的说明、去掉清晰度、央视频道只留台号。
    let loose: [String]

    var all: [String] { [exact] + loose }
  }

  static func keys(for name: String) -> Keys {
    let folded = fold(name)
    let exact = compact(folded)
    var loose: [String] = []
    func add(_ key: String) {
      if !key.isEmpty, key != exact, !loose.contains(key) { loose.append(key) }
    }
    if let channel = cctv(folded) {
      // 央视只按台号放宽：「CCTV4K」去掉「4K」就成了另一个名字。
      add(channel)
    } else {
      let plain = compact(folded.replacing(#/[(\[【{].*?[)\]】}]/#, with: ""))
      add(plain)
      add(trimmingQuality(plain))
      if let number = plain.wholeMatch(of: #/cetv([1-4])/#)?.1 {
        add("中国教育\(number)台")
      }
      if plain == "海南卫视" { add("旅游卫视") }
    }
    return Keys(exact: exact, loose: loose)
  }

  /// 央视频道的台号，如 `cctv1`、`cctv5+`、`cctv4k`；中文国际频道的欧洲、美洲版是另外的节目，保留在名字里。
  static func cctvNumber(_ name: String) -> String? { cctv(fold(name)) }

  private static func cctv(_ folded: String) -> String? {
    guard let match = folded.firstMatch(of: #/cctv[\s\-_]*(\d{1,2})(?:\s*(\+)|(k)(?![a-z]))?/#) else { return nil }
    let number = Int(match.1).map(String.init) ?? String(match.1)
    let region = ["欧洲", "美洲"].first { folded.contains($0) } ?? ""
    return "cctv\(number)\(match.2 ?? "")\(match.3 ?? "")\(region)"
  }

  /// 搜索频道时比较用的写法。不管大小写、空格、横线和繁简体：搜「cctv1」能找到「CCTV-1 综合」。
  static func searchKey(for text: String) -> String { compact(fold(text)) }

  /// 全角转半角、繁体转简体、小写，「plus」写成「+」。
  private static func fold(_ name: String) -> String {
    let half = name.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? name
    let simplified = half.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? half
    return simplified.lowercased().replacing("plus", with: "+")
  }

  private static func compact(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter {
      $0 == "+" || CharacterSet.alphanumerics.contains($0)
    }))
  }

  private static let qualities = [
    "超高清", "高清", "超清", "标清", "蓝光", "2160p", "1080p", "1080i", "720p", "576p", "576i", "480p",
    "hevc", "h265", "h264", "50fps", "60fps", "fhd", "uhd", "hdr", "hd", "sd", "4k", "8k",
  ]

  private static func trimmingQuality(_ key: String) -> String {
    var key = key[...]
    while let suffix = qualities.first(where: { key.hasSuffix($0) }), key.count > suffix.count {
      key = key.dropLast(suffix.count)
    }
    return String(key)
  }
}

/// 节目单里的一个频道。
nonisolated struct LiveTVGuideChannel: Hashable, Sendable {
  let id: String
  let names: [String]
}

/// 给播放列表的频道找节目单。先认编号，再认频道名，最后认播放列表里的 `tvg-name`。
nonisolated struct LiveTVGuideMatcher {
  private struct Target {
    let channelID: String
    let guideID: String?
    /// 按先后尝试的名字。
    let names: [LiveTVNameMatching.Keys]
  }

  private let targets: [Target]
  private let wantedIDs: Set<String>
  private let wantedNames: Set<String>

  init(channels: [LiveTVChannel]) {
    targets = channels.map { channel in
      let number = LiveTVNameMatching.cctvNumber(channel.name)
      // 有的播放列表把「CCTV-5+体育赛事」的 tvg-name 写成 CCTV5。频道名里的台号更可信，对不上的提示不用。
      let hints = [channel.guideID, channel.guideName].map { hint -> String? in
        guard let hint, let number, let hinted = LiveTVNameMatching.cctvNumber(hint), hinted != number else {
          return hint
        }
        return nil
      }
      let names = [channel.name, hints[1], hints[0]].compactMap { $0 }.map(LiveTVNameMatching.keys)
      return Target(channelID: channel.id, guideID: hints[0].map(Self.normalizedID), names: names)
    }
    wantedIDs = Set(targets.compactMap(\.guideID))
    wantedNames = Set(targets.flatMap { $0.names.flatMap(\.all) }).subtracting([""])
  }

  /// 节目单里的这个频道有没有可能用上。完整节目单常有几百个频道，用不上的不留在内存里。
  func wants(_ guide: LiveTVGuideChannel) -> Bool {
    if wantedIDs.contains(Self.normalizedID(guide.id)) { return true }
    return Self.keys(of: guide).contains { !wantedNames.isDisjoint(with: $0.all) }
  }

  /// 播放列表频道 → 节目单频道编号。
  func matches(in guides: [LiveTVGuideChannel]) -> [String: String] {
    var byID: [String: String] = [:]
    var exact: [String: String] = [:]
    var loose: [String: String] = [:]
    for guide in guides {
      let id = Self.normalizedID(guide.id)
      if byID[id] == nil { byID[id] = guide.id }
      for keys in Self.keys(of: guide) {
        if exact[keys.exact] == nil { exact[keys.exact] = guide.id }
        for key in keys.loose where loose[key] == nil { loose[key] = guide.id }
      }
    }
    var result: [String: String] = [:]
    for target in targets {
      result[target.channelID] = target.guideID.flatMap { byID[$0] }
        ?? target.names.lazy.flatMap(\.all).filter { !$0.isEmpty }.compactMap { exact[$0] ?? loose[$0] }.first
    }
    return result
  }

  private static func keys(of guide: LiveTVGuideChannel) -> [LiveTVNameMatching.Keys] {
    (guide.names + [guide.id]).map(LiveTVNameMatching.keys)
  }

  /// iptv-org 的编号带清晰度（`NingxiaSatelliteChannel.cn@SD`），节目单里没有这一段。
  private static func normalizedID(_ id: String) -> String {
    String(id.prefix { $0 != "@" }).lowercased().trimmingCharacters(in: .whitespaces)
  }
}
