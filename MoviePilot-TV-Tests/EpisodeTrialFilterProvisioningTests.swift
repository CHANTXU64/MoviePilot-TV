import XCTest

@testable import MoviePilot_TV

/// 试看默认过滤规则：分层顺序、人数折算和规则引用的完整性。
final class EpisodeTrialFilterProvisioningTests: XCTestCase {
  private var layers: [String] {
    EpisodeTrialFilterProvisioning.ruleString.components(separatedBy: " > ")
  }

  /// 四档 11 层带人数的层 + 3 个只看分辨率的层 + 兜底。
  func testRuleStringIsLayeredFromFastestToFallback() {
    XCTAssertEqual(layers.count, 15)
    XCTAssertEqual(layers.first, "tvTrialSeeders70&1080P")
    XCTAssertEqual(Array(layers.suffix(4)), ["1080P", "720P", "4K", EpisodeTrialFilterProvisioning.fallbackRuleID])
  }

  /// 按预计下载时间排：200 人 4K（约 1 分钟）要排在 30 人 1080P（约 2.3 分钟）前面，
  /// 70 人 4K（约 3 分钟）排在 70 人 1080P（约 1 分钟）后面。
  func testLayersFollowEstimatedDownloadTime() throws {
    let fourK200 = try XCTUnwrap(layers.firstIndex(of: "tvTrialSeeders200&4K"))
    let fullHD30 = try XCTUnwrap(layers.firstIndex(of: "tvTrialSeeders30&1080P"))
    let fourK70 = try XCTUnwrap(layers.firstIndex(of: "tvTrialSeeders70&4K"))
    let fullHD70 = try XCTUnwrap(layers.firstIndex(of: "tvTrialSeeders70&1080P"))
    XCTAssertLessThan(fourK200, fullHD30)
    XCTAssertGreaterThan(fourK70, fullHD70)
  }

  /// 做种少时不能让 1 人的 1080P 排在 9 人的 720P、29 人的 4K 前面：
  /// 720P 9 人命中 5 人档，4K 29 人命中 10 人档，都在只按分辨率排的层之前。
  func testFewSeedersStillPreferFasterResources() throws {
    let hd5 = try XCTUnwrap(layers.firstIndex(of: "tvTrialSeeders5&720P"))
    let fourK10 = try XCTUnwrap(layers.firstIndex(of: "tvTrialSeeders10&4K"))
    let fullHDAny = try XCTUnwrap(layers.firstIndex(of: "1080P"))
    XCTAssertLessThan(hd5, fourK10)
    XCTAssertLessThan(fourK10, fullHDAny)
  }

  /// 人数门槛只用五个，三种分辨率共用，不为每个折算值单建规则。
  func testSeederRulesAreSharedAcrossResolutions() {
    let seederRules = EpisodeTrialFilterProvisioning.rules.compactMap(\.seeders)
    XCTAssertEqual(seederRules, ["5", "10", "30", "70", "200"])
    XCTAssertEqual(EpisodeTrialFilterProvisioning.rules.count, 6)
  }

  /// 每层引用的规则要么是 MoviePilot 内置分辨率规则，要么由同一份定义创建，否则后端会拒绝整组。
  func testRulesCoverEveryIDInRuleString() {
    let ids = Set(EpisodeTrialFilterProvisioning.rules.map(\.id))
      .union(EpisodeTrialFilterProvisioning.resolutionOrder)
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
