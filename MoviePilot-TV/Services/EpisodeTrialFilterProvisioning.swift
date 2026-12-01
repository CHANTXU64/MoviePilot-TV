import Foundation

/// 试看默认过滤规则：在 MoviePilot 上自动创建一组按「做种人数 × 分辨率」分层的优先级规则和规则组。
///
/// MoviePilot 的规则组用 `>` 分层，种子命中第一个层级时写入优先级（100 起递减），没有命中任何层级的种子会被丢弃。
/// 所以这里的层级必须从「最快下完」排到「最慢」，并以一条无条件规则兜底，避免漏掉任何资源。
///
/// 排序依据是预计耗时 `单集大小 ÷ 有效下载速度`：做种人数决定可用速度，分辨率决定文件大小，两者都不能单独定序。
/// 人数先按 1080P 折算成等效人数再分层：720P 文件约一半，2K 约 1.5 倍，4K 约 3 倍，同一档里分辨率高的需要更多人才能打平。
/// 人数超过下载器的每种子连接上限后不再增加速度，所以最高档只到 400 等效人数。
nonisolated enum EpisodeTrialFilterProvisioning {
  /// 规则组名；规则串和订阅的 `filter_groups` 都引用它。
  static let groupName = "tvTrialAutoPriorityGroup"

  /// PT 站主流 WEB-DL 的单集相对大小（1080P = 1）。折算等效人数时使用。
  static let relativeSize: [Resolution: Double] = [
    .p720: 0.5, .p1080: 1, .p1440: 1.5, .p2160: 3,
  ]

  /// 等效 1080P 人数档，从高到低。人数超过每种子连接上限后速度不再提升，所以最高只到 400。
  static let tiers = [400, 200, 100, 50, 20]

  /// 每档里的分辨率次序：同档内 1080P 优先；720P 文件更小，但画质低于 1080P，排在它后面；
  /// 2K/4K 文件大，放在同一档的最后。
  static let resolutionOrder: [Resolution] = [.p1080, .p720, .p1440, .p2160]

  enum Resolution: String, CaseIterable, Sendable {
    case p720 = "720p"
    case p1080 = "1080p"
    case p1440 = "1440p"
    case p2160 = "2160p"

    var ruleID: String {
      switch self {
      case .p720: "tvTrialAutoRes720p"
      case .p1080: "tvTrialAutoRes1080p"
      case .p1440: "tvTrialAutoRes1440p"
      case .p2160: "tvTrialAutoRes2160p"
      }
    }

    /// 只用种子标题/描述里常见的写法；命中不了的分辨率会落到兜底层，不会丢资源。
    var include: String {
      switch self {
      case .p720: "720[pi]"
      case .p1080: "1080[pi]"
      case .p1440: "1440[pi]"
      case .p2160: "2160[pi]|4K|UHD"
      }
    }
  }

  /// 兜底规则的 ID：没有任何条件，匹配所有还没被前面层级接住的资源。
  static let fallbackRuleID = "tvTrialAutoFallback"

  /// 折算后该档该分辨率至少需要多少做种人。
  static func seeders(tier: Int, resolution: Resolution) -> Int {
    let ratio = relativeSize[resolution] ?? 1
    return Int((Double(tier) * ratio).rounded(.up))
  }

  /// 用到的全部人数阈值，升序。
  static var seederThresholds: [Int] {
    Set(tiers.flatMap { tier in Resolution.allCases.map { seeders(tier: tier, resolution: $0) } }).sorted()
  }

  static func seederRuleID(_ threshold: Int) -> String { "tvTrialAutoSeed\(threshold)" }

  /// 规则串，从最高优先级层级排到兜底。
  static var ruleString: String {
    var layers: [String] = []
    for tier in tiers {
      for resolution in resolutionOrder {
        layers.append("\(seederRuleID(seeders(tier: tier, resolution: resolution)))&\(resolution.ruleID)")
      }
    }
    // 低于最低人数档的资源：每个分辨率单独一层，保证「人多优先」之后仍按文件大小排。
    for resolution in resolutionOrder {
      layers.append(resolution.ruleID)
    }
    layers.append(fallbackRuleID)
    return layers.joined(separator: " > ")
  }

  /// 需要保证存在的自定义规则：人数阈值、分辨率、兜底。
  struct Rule: Equatable, Sendable {
    let id: String
    let name: String
    let include: String?
    let seeders: String?
  }

  static var rules: [Rule] {
    var result: [Rule] = []
    for threshold in seederThresholds {
      result.append(
        Rule(
          id: seederRuleID(threshold), name: "试看-自动-做种\(threshold)人", include: nil,
          seeders: String(threshold)))
    }
    for resolution in Resolution.allCases {
      result.append(
        Rule(id: resolution.ruleID, name: "试看-自动-\(resolution.rawValue)", include: resolution.include, seeders: nil))
    }
    result.append(Rule(id: fallbackRuleID, name: "试看-自动-兜底", include: nil, seeders: nil))
    return result
  }

  /// 规则组内容。媒体类型限定电视剧，试看只针对剧集。
  static var group: FilterRuleGroup {
    FilterRuleGroup(name: groupName, rule_string: ruleString, media_type: "电视剧", category: nil)
  }

  /// 服务器上的规则是否已经和当前定义一致。
  ///
  /// 只把名字、包含和做种人数拉回试看定义；用户在这几条规则上补的排除、大小和发布时间保留。
  /// 空串和后端一样按未配置处理，避免每次会话都因为空值反复写一次。
  static func isCurrent(_ rule: CustomRule, expected: Rule) -> Bool {
    let actualInclude = (rule.include ?? []).filter { !$0.isEmpty }
    let expectedInclude = expected.include.map { [$0] } ?? []
    return rule.name == expected.name && rule.seeders == expected.seeders
      && actualInclude == expectedInclude
  }

  /// 规则组是否已经和当前定义一致。
  static func isCurrent(_ group: FilterRuleGroup) -> Bool {
    group.rule_string == ruleString && group.media_type == "电视剧"
  }
}
