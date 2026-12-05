import XCTest

@testable import MoviePilot_TV

/// 按片名认作品的共用规则、名称识别的反向缓存，以及跳到 TMDB 详情后的年份核对。
@MainActor
final class NameRecognitionMatchingTests: XCTestCase {
  // MARK: - 片名归一化

  func testNormalizationKeepsDecimalPointAndDropsPunctuation() {
    XCTAssertEqual(MediaTitleMatching.normalized("99.9：刑事专业律师"), "99.9刑事专业律师")
    XCTAssertEqual(
      MediaTitleMatching.normalized("99.9 -刑事专业律师-"),
      MediaTitleMatching.normalized("99.9：刑事专业律师"))
    // 数字之间的小数点保留：「9.9」「99」「999」是三部不同的作品。
    XCTAssertNotEqual(MediaTitleMatching.normalized("9.9"), MediaTitleMatching.normalized("99"))
    XCTAssertNotEqual(MediaTitleMatching.normalized("99.9"), MediaTitleMatching.normalized("999"))
    // 片名末尾或文字之间的点照常去掉。
    XCTAssertEqual(MediaTitleMatching.normalized("Mr. Robot"), "mrrobot")
    // 各种间隔点视为同一个符号。
    XCTAssertEqual(MediaTitleMatching.normalized("哈利·波特"), "哈利波特")
    XCTAssertEqual(MediaTitleMatching.normalized("哈利・波特"), "哈利波特")
    XCTAssertEqual(MediaTitleMatching.normalized("哈利•波特"), "哈利波特")
    // 全角字母、数字和空格换成半角，大小写统一。
    XCTAssertEqual(MediaTitleMatching.normalized("ＡＢＣ　１２３"), "abc123")
    XCTAssertNil(MediaTitleMatching.normalized(" ：- "))
    XCTAssertNil(MediaTitleMatching.normalized(nil))
  }

  func testSeasonSuffixParsing() {
    XCTAssertEqual(
      MediaTitleMatching.form("99.9：刑事专业律师 第一季"),
      .init(base: "99.9刑事专业律师", season: 1))
    XCTAssertEqual(MediaTitleMatching.form("怪奇物语 第十二季"), .init(base: "怪奇物语", season: 12))
    XCTAssertEqual(MediaTitleMatching.form("怪奇物语第二十三季"), .init(base: "怪奇物语", season: 23))
    XCTAssertEqual(
      MediaTitleMatching.form("Stranger Things Season 2"), .init(base: "strangerthings", season: 2))
    XCTAssertEqual(MediaTitleMatching.form("Stranger Things S2"), .init(base: "strangerthings", season: 2))
    // 英文季号前没有空格时不拆，避免把片名尾巴当成季号。
    XCTAssertEqual(MediaTitleMatching.form("Mass2"), .init(base: "mass2", season: nil))
    // 原审查点名的反例：单词末尾的字母 + 数字不能被当成季号；`/` 归一化后同样不拆。
    XCTAssertEqual(MediaTitleMatching.form("Cars2"), .init(base: "cars2", season: nil))
    XCTAssertEqual(MediaTitleMatching.form("Jaws2"), .init(base: "jaws2", season: nil))
    XCTAssertEqual(MediaTitleMatching.form("Macross7"), .init(base: "macross7", season: nil))
    XCTAssertEqual(MediaTitleMatching.form("V/H/S2"), .init(base: "vhs2", season: nil))
    // 整个片名都是季号时没有基础片名。
    XCTAssertNil(MediaTitleMatching.form("第二季"))
    XCTAssertEqual(MediaTitleMatching.removingSeasonSuffix("99.9：刑事专业律师 第一季"), "99.9：刑事专业律师")
    XCTAssertEqual(MediaTitleMatching.removingSeasonSuffix("第二季"), "")
  }

  /// 豆瓣「片名2」式分季：只在已知片名本身对上时按尾部数字算季号。
  func testDoubanNumberedSeasonTitles() {
    let legalHigh = MediaTitleMatching.bases(["胜者即是正义", "リーガル・ハイ"])
    let second = MediaTitleMatching.matchedSeason(of: "胜者即是正义2", knownBases: legalHigh, allowsNumberedSeason: true)
    XCTAssertEqual(second?.season, 2)
    XCTAssertEqual(second?.fits(2), true)
    XCTAssertEqual(second?.fits(1), false)
    let first = MediaTitleMatching.matchedSeason(of: "胜者即是正义", knownBases: legalHigh, allowsNumberedSeason: true)
    XCTAssertEqual(first?.fits(1), true)
    XCTAssertEqual(first?.fits(2), false, "第 2 季不能拿第一季条目凑数")
    XCTAssertEqual(first?.fits(nil), true)
    // 尾部数字小于 2 不算季号。
    XCTAssertNil(MediaTitleMatching.matchedSeason(of: "胜者即是正义1", knownBases: legalHigh, allowsNumberedSeason: true))
    // 写明的季号照常解析。
    let hanzawa = MediaTitleMatching.bases(["半泽直树"])
    XCTAssertEqual(
      MediaTitleMatching.matchedSeason(of: "半泽直树 第二季", knownBases: hanzawa, allowsNumberedSeason: true)?.season, 2)
    XCTAssertEqual(MediaTitleMatching.matchedSeason(of: "半泽直树2", knownBases: hanzawa, allowsNumberedSeason: true)?.season, 2)
    // 不找第 2 季以后（电影、不分季）时不拆：电影续集「战狼2」不能对上「战狼」。
    XCTAssertNil(
      MediaTitleMatching.matchedSeason(
        of: "战狼2", knownBases: MediaTitleMatching.bases(["战狼"]), allowsNumberedSeason: false))

    // 片名本身以数字结尾的作品不受影响。
    for title in ["9号秘事", "1917", "请回答1988", "86"] {
      let match = MediaTitleMatching.matchedSeason(
        of: title, knownBases: MediaTitleMatching.bases([title]), allowsNumberedSeason: true)
      XCTAssertEqual(match, .init(season: nil), title)
    }
    XCTAssertNil(
      MediaTitleMatching.matchedSeason(
        of: "请回答1988", knownBases: MediaTitleMatching.bases(["请回答"]), allowsNumberedSeason: true),
      "四位数字不是季号")
    XCTAssertNil(MediaTitleMatching.matchedSeason(of: "另一部剧", knownBases: hanzawa, allowsNumberedSeason: true))
  }

  /// TMDB 识别时拆「片名2」：只拆尾部 2 以上的一到两位数字。
  func testRemovingSeasonNumberSuffix() {
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("胜者即是正义2"), "胜者即是正义")
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("半泽直树 2"), "半泽直树")
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("某部剧12"), "某部剧")
    for title in ["请回答1988", "1917", "86", "99.9", "胜者即是正义1", "胜者即是正义", "第9区"] {
      XCTAssertNil(MediaTitleMatching.removingSeasonNumberSuffix(title), title)
    }
  }

  /// 罗马数字尾号也是分季写法（只对剧集）：「灵能百分百 II」是第 2 季。单个 V、X 和前面紧贴英文字母的不拆。
  func testRomanNumeralSeasonSuffix() {
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("灵能百分百 II"), "灵能百分百")
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("灵能百分百II"), "灵能百分百")
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("モブサイコ100 III"), "モブサイコ100")
    XCTAssertEqual(MediaTitleMatching.removingSeasonNumberSuffix("灵能百分百Ⅲ"), "灵能百分百")
    for title in ["机动新世纪高达X", "Gundam X", "Mob Psycho 100", "BLEACH", "Final Fantasy XV", "MacGyverII", "Ⅰ"] {
      XCTAssertNil(MediaTitleMatching.removingSeasonNumberSuffix(title), title)
    }
    XCTAssertEqual(MediaTitleMatching.sourceSeason(title: "灵能百分百 II", season: nil, isTV: true, year: nil), 2)
    XCTAssertNil(MediaTitleMatching.sourceSeason(title: "冰雪奇缘 II", season: nil, isTV: false, year: nil), "电影续集不算季号")

    let mob = MediaTitleMatching.bases(["灵能百分百", "モブサイコ100"])
    XCTAssertEqual(
      MediaTitleMatching.matchedSeason(of: "灵能百分百 II", knownBases: mob, allowsNumberedSeason: true)?.season, 2)
    XCTAssertEqual(
      MediaTitleMatching.matchedSeason(of: "モブサイコ100 Ⅲ", knownBases: mob, allowsNumberedSeason: true)?.season, 3)
    XCTAssertNil(MediaTitleMatching.matchedSeason(of: "灵能百分百 II", knownBases: mob, allowsNumberedSeason: false))
  }

  /// TMDB 别名同时收录「片名」和「片名2」：找第 2 季时，和「片名2」完全对上的豆瓣条目也按第 2 季算。
  func testAliasWithSeasonNumberStillCountsAsThatSeason() {
    let known = MediaTitleMatching.bases(["胜者即是正义", "胜者即是正义2", "リーガル・ハイ"])
    let second = MediaTitleMatching.matchedSeason(of: "胜者即是正义2", knownBases: known, allowsNumberedSeason: true)
    XCTAssertEqual(second?.season, 2)
    XCTAssertEqual(second?.fits(2), true)
    // 找第 1 季时同样认出它是第 2 季，排除掉。
    XCTAssertEqual(second?.fits(1), false)
    // 不分季的请求（电影、整部）照旧按完全对上处理。
    XCTAssertEqual(
      MediaTitleMatching.matchedSeason(of: "胜者即是正义2", knownBases: known, allowsNumberedSeason: false),
      .init(season: nil))
  }

  func testSourceSeason() {
    XCTAssertEqual(MediaTitleMatching.sourceSeason(title: "任意", season: 3, isTV: true, year: nil), 3)
    XCTAssertEqual(MediaTitleMatching.sourceSeason(title: "99.9：刑事专业律师 第二季", season: nil, isTV: true, year: nil), 2)
    XCTAssertEqual(MediaTitleMatching.sourceSeason(title: "胜者即是正义2", season: nil, isTV: true, year: nil), 2)
    XCTAssertNil(MediaTitleMatching.sourceSeason(title: "玩具总动员2", season: nil, isTV: false, year: nil))
    XCTAssertNil(MediaTitleMatching.sourceSeason(title: "请回答1988", season: nil, isTV: true, year: nil))
    // 媒体库标题带年份：给了年份时先去掉再拆季号（识别和首页卡片核对用同一个规则）。
    XCTAssertEqual(
      MediaTitleMatching.sourceSeason(title: "某剧 第二季 (2018)", season: nil, isTV: true, year: "2018"), 2)
    XCTAssertEqual(
      MediaTitleMatching.sourceSeason(title: "胜者即是正义2 (2013)", season: nil, isTV: true, year: "2013"), 2)
    XCTAssertEqual(MediaTitleMatching.removingYear("某剧 (2018)", year: "2018"), "某剧")
    XCTAssertEqual(MediaTitleMatching.removingYear("2012", year: "2012"), "2012", "片名本身就是年份时不动")
  }

  func testYearRules() {
    // 《99》（2024）对不上豆瓣第一季（2016）。
    XCTAssertEqual(MediaTitleMatching.yearEvidence(originYear: 2016, targetYears: [2024]), .mismatch)
    // 《99.9》各季 2016 / 2018 / 2022，任意一季对上即可。
    XCTAssertEqual(
      MediaTitleMatching.yearEvidence(originYear: 2016, targetYears: [2016, 2016, 2018, 2022]), .match)
    XCTAssertEqual(
      MediaTitleMatching.yearEvidence(originYear: 2018, targetYears: [2016, 2016, 2018, 2022]), .match)
    // 允许相差一年。
    XCTAssertEqual(MediaTitleMatching.yearEvidence(originYear: 2017, targetYears: [2016]), .match)
    XCTAssertEqual(MediaTitleMatching.yearEvidence(originYear: 2018, targetYears: [2016]), .mismatch)
    XCTAssertEqual(MediaTitleMatching.yearEvidence(originYear: nil, targetYears: [2016]), .unknown)
    XCTAssertEqual(MediaTitleMatching.yearEvidence(originYear: 2016, targetYears: []), .unknown)

    // 识别当场：剧比这一季开播还晚一年以上不可能是它；更早开播的剧要等详情页核对。
    XCTAssertTrue(MediaTitleMatching.isImpossibleCandidate(originYear: 2016, candidateYear: 2024, isTV: true))
    XCTAssertFalse(MediaTitleMatching.isImpossibleCandidate(originYear: 2016, candidateYear: 2017, isTV: true))
    XCTAssertFalse(MediaTitleMatching.isImpossibleCandidate(originYear: 2018, candidateYear: 2016, isTV: true))
    XCTAssertTrue(MediaTitleMatching.isImpossibleCandidate(originYear: 2016, candidateYear: 2018, isTV: false))
    XCTAssertFalse(MediaTitleMatching.isImpossibleCandidate(originYear: 2016, candidateYear: 2015, isTV: false))
    XCTAssertFalse(MediaTitleMatching.isImpossibleCandidate(originYear: nil, candidateYear: 2024, isTV: true))
    XCTAssertTrue(
      MediaTitleMatching.isImpossibleCandidate(originYear: 2018, candidateYear: 1991, isTV: true, isFirstSeason: true),
      "明确是第 1 季时首播年就是来源年份")
    XCTAssertFalse(
      MediaTitleMatching.isImpossibleCandidate(originYear: 2018, candidateYear: 2017, isTV: true, isFirstSeason: true))
  }

  func testRecognitionOriginPrefersSourceIdentity() {
    let douban = MediaRecognitionOrigin(
      identity: MediaIdentity(source: "douban", mediaId: "26838327"), title: "99.9", year: "2016",
      type: "电视剧")
    XCTAssertEqual(douban?.key, "id|douban|26838327")
    // TMDB 身份不是名称识别的来源，按片名记。
    let library = MediaRecognitionOrigin(
      identity: MediaIdentity(source: "themoviedb", mediaId: "1"), title: "99.9 刑事专业律师", year: "2016",
      type: "tv")
    XCTAssertEqual(library?.key, "title|tv|2016|99.9刑事专业律师")
    XCTAssertEqual(
      MediaRecognitionOrigin(identity: nil, title: "99.9：刑事专业律师", year: "2016", type: "电视剧"),
      library)
    XCTAssertNil(MediaRecognitionOrigin(identity: nil, title: "  ", year: "2016", type: "tv"))
  }

  // MARK: - 跳转后的年份核对

  func testNameRecognitionCheckIsContradictedOnlyByClearYearMismatch() throws {
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧"))
    XCTAssertTrue(check.isContradicted(by: try show(tmdbID: 99, year: "2024", seasons: [(1, "2024-01-10")])))
    XCTAssertFalse(
      check.isContradicted(
        by: try show(
          tmdbID: 99, year: "2016",
          seasons: [(0, "2015-01-01"), (1, "2016-04-17"), (2, "2018-01-14"), (3, "2022-01-02")])))
    // 首播更早、某一季对得上：豆瓣第 2 季（2018）跳到首播 2016 的剧。
    let secondSeason = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2018", tmdbID: 99, tmdbType: "电视剧"))
    XCTAssertFalse(
      secondSeason.isContradicted(
        by: try show(tmdbID: 99, year: "2016", seasons: [(1, "2016-04-17"), (2, "2018-01-14")])))
    // 详情没有任何年份、或不是这次跳转的目标：不下结论。
    XCTAssertFalse(check.isContradicted(by: try show(tmdbID: 99, year: nil, seasons: [])))
    XCTAssertFalse(check.isContradicted(by: try show(tmdbID: 100, year: "2024", seasons: [])))
    // 来源没有年份时不带核对信息。
    XCTAssertNil(NameRecognitionCheck(origin: doubanOrigin, originYear: nil, tmdbID: 99, tmdbType: "电视剧"))
    XCTAssertNil(NameRecognitionCheck(origin: doubanOrigin, originYear: "2016", tmdbID: 99, tmdbType: "合集"))
  }

  /// 来源比所有已知年份都晚：TMDB 还没收录这一季或这一季没日期时不下结论，这一季有日期却对不上才算认错。
  func testLaterSeasonWithoutTMDBDateIsNotContradicted() throws {
    let thirdSeason = try XCTUnwrap(
      NameRecognitionCheck(
        origin: doubanOrigin, originYear: "2026", originSeason: 3, tmdbID: 99, tmdbType: "电视剧"))
    XCTAssertFalse(
      thirdSeason.isContradicted(
        by: try show(tmdbID: 99, year: "2016", seasons: [(1, "2016-04-17"), (2, "2023-01-14")])),
      "TMDB 还没有第 3 季")
    let undated = try JSONDecoder().decode(
      [TmdbSeason].self,
      from: Data(#"[{"season_number":1,"air_date":"2016-04-17"},{"season_number":3}]"#.utf8))
    XCTAssertFalse(
      thirdSeason.isContradicted(
        by: MediaInfo(
          tmdb_id: 99, source: "themoviedb", media_id: "99", title: "测试剧", type: "电视剧", year: "2016",
          season_info: undated)),
      "第 3 季还没有日期")
    XCTAssertTrue(
      thirdSeason.isContradicted(
        by: try show(tmdbID: 99, year: "2001", seasons: [(1, "2001-01-01"), (3, "2003-01-01")])),
      "第 3 季有日期却差得很远")
    // 来源这一季在 TMDB 上没写日期：前后两季夹着也不知道它哪年播的，不下结论。
    let secondSeason = try XCTUnwrap(
      NameRecognitionCheck(
        origin: doubanOrigin, originYear: "2020", originSeason: 2, tmdbID: 99, tmdbType: "电视剧"))
    let middleUndated = try JSONDecoder().decode(
      [TmdbSeason].self,
      from: Data(
        #"[{"season_number":1,"air_date":"2015-04-17"},{"season_number":2},{"season_number":3,"air_date":"2022-01-14"}]"#
          .utf8))
    XCTAssertFalse(
      secondSeason.isContradicted(
        by: MediaInfo(
          tmdb_id: 99, source: "themoviedb", media_id: "99", title: "测试剧", type: "电视剧", year: "2015",
          season_info: middleUndated)),
      "第 2 季没有日期")
    XCTAssertTrue(
      secondSeason.isContradicted(
        by: try show(tmdbID: 99, year: "2015", seasons: [(1, "2015-04-17"), (2, "2016-04-17"), (3, "2022-01-14")])),
      "第 2 季有日期、各季都对不上")
    // 季列表不完整（声明 3 季、只给了第 1、3 季）又缺来源这一季：不下结论；列表完整时缺这一季照样算对不上。
    let gapped = try show(tmdbID: 99, year: "2015", seasons: [(1, "2015-04-17"), (3, "2022-01-14")])
    let incomplete = MediaInfo(
      tmdb_id: 99, source: "themoviedb", media_id: "99", title: "测试剧", type: "电视剧", year: "2015",
      season_info: gapped.season_info, rawPayload: ["number_of_seasons": .int(3)])
    XCTAssertFalse(secondSeason.isContradicted(by: incomplete), "季列表不完整")
    let complete = MediaInfo(
      tmdb_id: 99, source: "themoviedb", media_id: "99", title: "测试剧", type: "电视剧", year: "2015",
      season_info: gapped.season_info, rawPayload: ["number_of_seasons": .int(2)])
    XCTAssertTrue(secondSeason.isContradicted(by: complete), "声明的季数都在列表里")
    // 季号错位：同号的第 2 季在列表里但年份不对，真正对应的第 3 季正好缺了。列表不完整就不下结论。
    let misaligned = try show(
      tmdbID: 99, year: "2015", seasons: [(1, "2015-04-17"), (2, "2016-04-17"), (4, "2023-01-14")])
    XCTAssertFalse(
      secondSeason.isContradicted(
        by: MediaInfo(
          tmdb_id: 99, source: "themoviedb", media_id: "99", title: "测试剧", type: "电视剧", year: "2015",
          season_info: misaligned.season_info, rawPayload: ["number_of_seasons": .int(4)])),
      "同号季在、但缺了别的季")
    // 来源是特别篇（第 0 季）：年份不算第 0 季，不下结论。
    let special = try XCTUnwrap(
      NameRecognitionCheck(
        origin: doubanOrigin, originYear: "2021", originSeason: 0, tmdbID: 99, tmdbType: "电视剧"))
    XCTAssertFalse(
      special.isContradicted(
        by: try show(tmdbID: 99, year: "2016", seasons: [(0, "2021-12-29"), (1, "2016-04-17"), (2, "2018-01-14")])))
    // 没有季号（媒体库条目、整部）按第 1 季：首播差得很远就是认错。
    let library = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2020", tmdbID: 99, tmdbType: "电视剧"))
    XCTAssertTrue(library.isContradicted(by: try show(tmdbID: 99, year: "1991", seasons: [(1, "1991-01-07")])))
  }

  /// 详情页第一次拿到完整详情时核对：年份明显对不上的记进反向缓存并发通知。
  func testDetailPageRecordsRejectionWhenYearsClearlyMismatch() async throws {
    let service = makeService()
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧"))
    var route = MediaInfo(tmdb_id: 99, source: "themoviedb", media_id: "99", title: "99", type: "电视剧")
    route.nameRecognitionCheck = check
    let viewModel = MediaDetailViewModel(detail: route, routeMedia: route, apiService: service)

    let notified = expectation(forNotification: .nameRecognitionRejected, object: service) { notification in
      NameRecognitionCheck(rejectionNotification: notification, from: service) == check
    }
    viewModel.applyFullDetail(try show(tmdbID: 99, year: "2024", seasons: [(1, "2024-01-10")]))
    await fulfillment(of: [notified], timeout: 2)

    let rejected = await service.rejectedRecognitionTargets(for: doubanOrigin)
    XCTAssertEqual(rejected, [TMDBRef(type: "tv", id: 99)])
  }

  /// 任意一季对得上就不记；没有核对信息（不是名称识别跳过来的）的页面也不记。
  func testDetailPageKeepsMatchingOrUncheckedRoutes() async throws {
    let service = makeService()
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2016", tmdbID: 101, tmdbType: "电视剧"))
    var route = MediaInfo(tmdb_id: 101, source: "themoviedb", media_id: "101", title: "99.9", type: "电视剧")
    route.nameRecognitionCheck = check
    let matching = MediaDetailViewModel(detail: route, routeMedia: route, apiService: service)
    matching.applyFullDetail(
      try show(tmdbID: 101, year: "2016", seasons: [(1, "2016-04-17"), (2, "2018-01-14"), (3, "2022-01-02")]))

    let plainRoute = MediaInfo(tmdb_id: 99, source: "themoviedb", media_id: "99", title: "99", type: "电视剧")
    let unchecked = MediaDetailViewModel(detail: plainRoute, routeMedia: plainRoute, apiService: service)
    unchecked.applyFullDetail(try show(tmdbID: 99, year: "2024", seasons: [(1, "2024-01-10")]))

    try await Task.sleep(for: .milliseconds(200))
    let rejected = await service.rejectedRecognitionTargets(for: doubanOrigin)
    XCTAssertTrue(rejected.isEmpty)
  }

  /// 记下认错后，来源页预载里按片名识别出的同一个结果作废；后端确认过的目标不动。
  func testPreloadTaskDropsRejectedNameRecognitionOnly() throws {
    let service = makeService()
    let source = MediaInfo(douban_id: "26838327", title: "99.9：刑事专业律师 第一季", type: "电视剧", year: "2016")
    let task = MediaPreloadTask(partialMedia: source, apiService: service)
    task.setTMDBResolutionForTesting(
      try XCTUnwrap(MediaActionHandler.recognizedTMDBTarget(for: source, tmdbId: 99, apiService: service)))
    task.tmdbId = 99
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧"))

    // 别的来源的结论不影响这个任务。
    let otherOrigin = try XCTUnwrap(
      MediaRecognitionOrigin(identity: MediaIdentity(source: "douban", mediaId: "1"), title: nil, year: nil, type: nil))
    task.discardRejectedNameRecognition(
      try XCTUnwrap(NameRecognitionCheck(origin: otherOrigin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧")))
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 99)

    task.discardRejectedNameRecognition(check)
    XCTAssertNil(task.tmdbTarget)
    XCTAssertNil(task.tmdbId)
  }

  /// 条目类型认不出时预载只记下了名称识别的编号、没有目标：认错后编号同样作废；条目自己带的编号不动。
  func testPreloadTaskDropsBareRecognizedTmdbID() throws {
    let service = makeService()
    let source = MediaInfo(douban_id: "26838327", title: "99.9：刑事专业律师 第一季", year: "2016")
    let task = MediaPreloadTask(partialMedia: source, apiService: service)
    task.tmdbId = 99
    XCTAssertNil(task.tmdbTarget)
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧"))
    task.discardRejectedNameRecognition(check)
    XCTAssertNil(task.tmdbId)

    let tmdbItem = MediaInfo(tmdb_id: 99, source: "themoviedb", media_id: "99", title: "99", year: "2024")
    let ownTask = MediaPreloadTask(partialMedia: tmdbItem, apiService: service)
    ownTask.tmdbId = 99
    let titleOrigin = try XCTUnwrap(MediaRecognitionOrigin(media: tmdbItem))
    ownTask.discardRejectedNameRecognition(
      try XCTUnwrap(NameRecognitionCheck(origin: titleOrigin, originYear: "2024", tmdbID: 99, tmdbType: "电视剧")))
    XCTAssertEqual(ownTask.tmdbId, 99, "条目自己带的编号不是识别来的")
  }

  /// 标题带年份的分季条目「某剧 第二季 (2018)」：跳转目标的核对信息按第 2 季，和识别时拆出的季号一致。
  func testRecognizedTargetCheckParsesSeasonBeforeYear() throws {
    let service = makeService()
    let source = MediaInfo(douban_id: "30000001", title: "某剧 第二季 (2018)", type: "电视剧", year: "2018")
    let resolution = try XCTUnwrap(
      MediaActionHandler.recognizedTMDBTarget(for: source, tmdbId: 31, apiService: service))
    XCTAssertEqual(resolution.target.nameRecognitionCheck?.originSeason, 2)
  }

  /// 名称识别得到的跳转目标带上核对信息，来源年份取自来源条目。
  func testRecognizedTargetCarriesCheck() throws {
    let service = makeService()
    let source = MediaInfo(douban_id: "26838327", title: "99.9：刑事专业律师 第一季", type: "电视剧", year: "2016")
    let target = try XCTUnwrap(
      MediaActionHandler.recognizedTMDBTarget(for: source, tmdbId: 99, apiService: service)
    ).target
    XCTAssertEqual(target.nameRecognitionCheck?.origin, doubanOrigin)
    XCTAssertEqual(target.nameRecognitionCheck?.originYear, 2016)
    XCTAssertEqual(target.nameRecognitionCheck?.target, TMDBRef(type: "tv", id: 99))
    XCTAssertNil(target.tmdbRouteOrigin, "名称识别的目标不当作来源条目使用")
  }

  // MARK: - 反向缓存

  func testRejectionStoreIsolatesServersAndExpires() async {
    let clock = TestClock()
    let store = MediaRecognitionRejectionStore(fileURL: nil, now: { clock.now })
    await store.reject(TMDBRef(type: "tv", id: 99), for: doubanOrigin, serverKey: "http://a")
    await store.reject(TMDBRef(type: "tv", id: 99), for: doubanOrigin, serverKey: "http://a")
    let sameServer = await store.rejectedTargets(for: doubanOrigin, serverKey: "http://a")
    let otherServer = await store.rejectedTargets(for: doubanOrigin, serverKey: "http://b")
    XCTAssertEqual(sameServer, [TMDBRef(type: "tv", id: 99)])
    XCTAssertTrue(otherServer.isEmpty)

    clock.now = clock.now.addingTimeInterval(MediaRecognitionRejectionStore.lifetime + 1)
    let expired = await store.rejectedTargets(for: doubanOrigin, serverKey: "http://a")
    XCTAssertTrue(expired.isEmpty)
  }

  func testRejectionStorePersistsAndTrimsOldestOrigins() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("rejections-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let clock = TestClock()
    let store = MediaRecognitionRejectionStore(fileURL: url, capacityPerServer: 2, now: { clock.now })
    for id in 1...3 {
      let origin = try XCTUnwrap(
        MediaRecognitionOrigin(identity: MediaIdentity(source: "douban", mediaId: "\(id)"), title: nil, year: nil, type: nil))
      await store.reject(TMDBRef(type: "movie", id: id), for: origin, serverKey: "http://a")
      clock.now = clock.now.addingTimeInterval(1)
    }
    await store.flush()

    let reloaded = MediaRecognitionRejectionStore(fileURL: url, capacityPerServer: 2, now: { clock.now })
    var kept: [Int] = []
    for id in 1...3 {
      let origin = try XCTUnwrap(
        MediaRecognitionOrigin(identity: MediaIdentity(source: "douban", mediaId: "\(id)"), title: nil, year: nil, type: nil))
      kept += await reloaded.rejectedTargets(for: origin, serverKey: "http://a").map(\.id)
    }
    XCTAssertEqual(kept.sorted(), [2, 3], "超出容量时先淘汰最早记下的来源")
  }

  // MARK: - 工具

  private var doubanOrigin: MediaRecognitionOrigin {
    MediaRecognitionOrigin(
      identity: MediaIdentity(source: "douban", mediaId: "26838327"), title: nil, year: nil, type: nil)!
  }

  private func show(tmdbID: Int, year: String?, seasons: [(Int, String)]) throws -> MediaInfo {
    let json = "[" + seasons.map { #"{"season_number":\#($0.0),"air_date":"\#($0.1)"}"# }
      .joined(separator: ",") + "]"
    let seasonInfo = try JSONDecoder().decode([TmdbSeason].self, from: Data(json.utf8))
    return MediaInfo(
      tmdb_id: tmdbID, source: "themoviedb", media_id: "\(tmdbID)", title: "测试剧", type: "电视剧",
      year: year, season_info: seasonInfo)
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    // 不挂任何接口替身：详情页加载演职员等辅助内容的请求直接失败，不影响核对。
    service.baseURLForTesting = "https://name-recognition-check.invalid"
    return service
  }
}

private final class TestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value = Date(timeIntervalSince1970: 1_800_000_000)
  var now: Date {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}
