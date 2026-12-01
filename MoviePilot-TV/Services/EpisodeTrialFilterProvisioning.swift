import Foundation

/// 试看默认过滤规则：在 MoviePilot 上自动创建一个按「多久能下完」排序的规则组。
///
/// MoviePilot 的规则组用 `>` 分层，种子命中第一个层级时写入优先级（100 起递减），没有命中任何层级的种子会被丢弃。
/// 所以层级从「最快下完」排到「最慢」，并以一条无条件规则兜底，避免漏掉任何资源。
///
/// 估算口径：下行 1000Mbps（约 110MB/s）；做种的多是家庭宽带，上传还要分给别人，按每人给 0.5MB/s 算，
/// 约 220 人才跑满。单集 1080P 约 2GB，720P 约一半，4K 约 3 倍。
/// 三种分辨率共用 10/30/70/200 四个人数门槛：4K 比 1080P 多要一级，720P 少要一级。
/// 分辨率用 MoviePilot 内置规则（1080P、720P、4K），只自建人数和兜底规则。
nonisolated enum EpisodeTrialFilterProvisioning {
  /// 规则组名；订阅的 `filter_groups` 引用它，也是设置页规则组选项里显示的名字。
  static let groupName = "TV试看优先"

  /// 按预计下载时间分档，从快到慢；同一档里按 1080P、720P、4K 排。
  static let tiers: [[(resolution: String, seeders: Int)]] = [
    // 约 1 分钟
    [("1080P", 70), ("720P", 30), ("4K", 200)],
    // 约 2～3 分钟
    [("1080P", 30), ("720P", 10), ("4K", 70)],
    // 约 7 分钟；720P 不到 10 人时归到下面只按分辨率排的层
    [("1080P", 10), ("4K", 30)],
  ]

  /// 人数不够任何一档时，仍按分辨率排，最后兜底。
  static let resolutionOrder = ["1080P", "720P", "4K"]

  static let seederThresholds = [10, 30, 70, 200]

  static func seederRuleID(_ threshold: Int) -> String { "tvTrialSeeders\(threshold)" }

  /// 兜底规则的 ID：没有任何条件，接住没标分辨率的资源（含 2K）。
  static let fallbackRuleID = "tvTrialAny"

  /// 规则串，从最高优先级层级排到兜底。
  static var ruleString: String {
    let layers =
      tiers.flatMap { tier in tier.map { "\(seederRuleID($0.seeders))&\($0.resolution)" } }
      + resolutionOrder + [fallbackRuleID]
    return layers.joined(separator: " > ")
  }

  /// 需要保证存在的自定义规则。
  struct Rule: Equatable, Sendable {
    let id: String
    let name: String
    let include: String?
    let seeders: String?
  }

  static var rules: [Rule] {
    seederThresholds.map {
      Rule(id: seederRuleID($0), name: "TV试看-做种\($0)人以上", include: nil, seeders: String($0))
    } + [Rule(id: fallbackRuleID, name: "TV试看-兜底", include: nil, seeders: nil)]
  }

  /// 规则组内容。媒体类型限定电视剧，试看只针对剧集。
  static var group: FilterRuleGroup {
    FilterRuleGroup(name: groupName, rule_string: ruleString, media_type: "电视剧", category: nil)
  }

  /// 服务器上的同名组是否就是这里定义的内容。
  static func isCurrent(_ group: FilterRuleGroup) -> Bool {
    group.rule_string == ruleString && group.media_type == "电视剧"
  }
}
