import XCTest

@testable import MoviePilot_TV

/// 试看默认过滤规则：分层顺序、人数折算和规则引用的完整性。
final class EpisodeTrialFilterProvisioningTests: XCTestCase {
  private var layers: [String] {
    EpisodeTrialFilterProvisioning.ruleString.components(separatedBy: " > ")
  }

  /// 5 档人数 × 4 分辨率 + 每分辨率无人数层 + 兜底。
  func testRuleStringIsLayeredFromFastestToFallback() {
    XCTAssertEqual(layers.count, 25)
    XCTAssertEqual(layers.first, "tvTrialAutoV1Seed400&tvTrialAutoV1Res1080p")
    XCTAssertEqual(layers.last, EpisodeTrialFilterProvisioning.fallbackRuleID)
  }

  /// 4K 文件约 3 倍大，要 3 倍做种人数才和 1080P 打平；720P 约一半，2K 约 1.5 倍。
  func testEquivalentSeedersFollowFileSize() {
    XCTAssertEqual(EpisodeTrialFilterProvisioning.seeders(tier: 400, resolution: .p1080), 400)
    XCTAssertEqual(EpisodeTrialFilterProvisioning.seeders(tier: 400, resolution: .p720), 200)
    XCTAssertEqual(EpisodeTrialFilterProvisioning.seeders(tier: 400, resolution: .p1440), 600)
    XCTAssertEqual(EpisodeTrialFilterProvisioning.seeders(tier: 400, resolution: .p2160), 1200)
    XCTAssertEqual(EpisodeTrialFilterProvisioning.seeders(tier: 20, resolution: .p2160), 60)
  }

  /// 100 人 4K 等效 33 人，应排在 50 人 1080P（等效 50）后面。
  func testHundredSeeders4KIsRankedBelowFiftySeeders1080p() throws {
    let fourK = try XCTUnwrap(layers.firstIndex(of: "tvTrialAutoV1Seed60&tvTrialAutoV1Res2160p"))
    let fullHD = try XCTUnwrap(layers.firstIndex(of: "tvTrialAutoV1Seed50&tvTrialAutoV1Res1080p"))
    XCTAssertGreaterThan(fourK, fullHD)
  }

  /// 每层引用的规则都必须由同一份定义创建出来，否则后端会因引用不存在而拒绝整组。
  func testRulesCoverEveryIDInRuleString() {
    let ids = Set(EpisodeTrialFilterProvisioning.rules.map(\.id))
    for layer in layers {
      for term in layer.components(separatedBy: "&") {
        XCTAssertTrue(ids.contains(term), "规则串引用了未定义的规则 \(term)")
      }
    }
  }

  /// MoviePilot 拒绝重名的规则 ID 和名称，自动创建必须保证唯一。
  func testRulesHaveUniqueIDsAndNames() {
    let rules = EpisodeTrialFilterProvisioning.rules
    XCTAssertEqual(Set(rules.map(\.id)).count, rules.count)
    XCTAssertEqual(Set(rules.map(\.name)).count, rules.count)
  }

  func testGroupTargetsDramaAndUsesSameRuleString() {
    let group = EpisodeTrialFilterProvisioning.group
    XCTAssertEqual(group.name, EpisodeTrialRule.defaultFilterGroups.first)
    XCTAssertEqual(group.media_type, "电视剧")
    XCTAssertEqual(group.rule_string, EpisodeTrialFilterProvisioning.ruleString)
  }

  /// 旧版本保存的规则没有过滤组：读取时补上默认组。
  func testLegacyRuleWithoutFilterGroupsGainsDefault() throws {
    let rule = try JSONDecoder().decode(
      EpisodeTrialRule.self, from: Data(#"{"sites":[1],"searchByIMDb":true}"#.utf8))
    XCTAssertEqual(rule.filterGroups, EpisodeTrialRule.defaultFilterGroups)
  }

  /// 旧版本里用户自己选过规则组：迁移保留，不覆盖用户设置。
  func testLegacyRuleKeepsChosenFilterGroups() throws {
    let rule = try JSONDecoder().decode(
      EpisodeTrialRule.self, from: Data(#"{"filterGroups":["自定义组"]}"#.utf8))
    XCTAssertEqual(rule.filterGroups, ["自定义组"])
  }

  /// 用户清空规则组后，重新读取仍然为空，不会被补回默认组。
  func testClearedFilterGroupsStayEmptyAfterRoundTrip() throws {
    var rule = EpisodeTrialRule()
    rule.filterGroups = nil
    let data = try JSONEncoder().encode(rule)
    let decoded = try JSONDecoder().decode(EpisodeTrialRule.self, from: data)
    XCTAssertNil(decoded.filterGroups)
  }

  /// 质量、分辨率、特效不再由试看规则写入，避免在规则组之前硬过滤掉候选。
  func testRemovedFieldsAreNotAppliedToDraft() {
    var draft = Subscribe(id: nil, name: "试看规则", type: "电视剧")
    EpisodeTrialRule().apply(to: &draft, includeFallback: "全匹配")
    XCTAssertEqual(draft.include, "全匹配")
    XCTAssertNil(draft.resolution)
    XCTAssertNil(draft.quality)
    XCTAssertNil(draft.effect)
  }

  /// 设置页只保留选种和下载相关的项。
  @MainActor
  func testSettingsFieldsDropFiltersThatConflictWithPriorityRules() {
    let fields = EpisodeTrialRuleViewModel.fields
    XCTAssertFalse(fields.contains(.resolution))
    XCTAssertFalse(fields.contains(.quality))
    XCTAssertFalse(fields.contains(.effect))
    XCTAssertFalse(fields.contains(.keyword))
    XCTAssertFalse(fields.contains(.customWords))
    XCTAssertTrue(fields.contains(.filterGroups))
  }
}
