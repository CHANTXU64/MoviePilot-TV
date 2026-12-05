import XCTest

@testable import MoviePilot_TV

@MainActor
final class TmdbRecognitionPositiveIDTests: XCTestCase {
  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(TmdbRecognitionURLProtocol.self))
    TmdbRecognitionURLProtocol.stub.reset()
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(TmdbRecognitionURLProtocol.self)
    TmdbRecognitionURLProtocol.stub.reset()
    super.tearDown()
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://tmdb-recognition-tests.local"
    service.tokenForTesting = "recognition-token"
    service.currentUserForTesting = Token(
      access_token: "recognition-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_name: "recognition-admin",
      avatar: nil
    )
    return service
  }

  func testSearchSkipsZeroCandidateAndPicksPositiveCandidate() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      """
      [
        {"tmdb_id":0,"title":"测试电影","original_title":null,"original_name":null,"type":"电影","year":"2025"},
        {"tmdb_id":42,"title":"测试电影","original_title":null,"original_name":null,"type":"电影","year":"2025"}
      ]
      """
    )

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "测试电影", year: "2025", type: "电影")

    XCTAssertEqual(recognized, 42)
  }

  func testSearchSkipsNegativeCandidateAndPicksPositiveCandidate() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      """
      [
        {"tmdb_id":-1,"title":"测试电影","original_title":null,"original_name":null,"type":"电影","year":"2025"},
        {"tmdb_id":42,"title":"测试电影","original_title":null,"original_name":null,"type":"电影","year":"2025"}
      ]
      """
    )

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "测试电影", year: "2025", type: "电影")

    XCTAssertEqual(recognized, 42)
  }

  func testRecognizeFallbackZeroResultIsRejected() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":0,"title":"测试电影","type":"电影"}}"#
    )

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "测试电影", year: "2025", type: "电影")

    XCTAssertNil(recognized)
  }

  func testRecognizeFallbackPositiveResultIsAccepted() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":42,"title":"测试电影","type":"电影"}}"#
    )

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "测试电影", year: "2025", type: "电影")

    XCTAssertEqual(recognized, 42)
  }

  func testSearchFailureThrowsInsteadOfReturningNil() async {
    TmdbRecognitionURLProtocol.stub.setSearchStatusCode(500)
    TmdbRecognitionURLProtocol.stub.setRecognizeStatusCode(500)

    let service = makeService()

    do {
      _ = try await service.recognizeTmdbId(title: "测试电影", year: "2025", type: "电影")
      XCTFail("搜索与兜底都失败时应抛出错误，而不是伪装 no-match")
    } catch is CancellationError {
      XCTFail("不应将后端错误折叠为取消")
    } catch {
      // 期望：抛出后端错误
    }
  }

  func testSearchFailureThenFallbackSuccessReturnsId() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchStatusCode(500)
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":42,"title":"测试电影","type":"电影"}}"#
    )

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "测试电影",
      year: "2025",
      type: "电影"
    )

    XCTAssertEqual(recognized, 42)
  }

  func testBothStagesNoMatchStillReturnsNil() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(#"{"media_info":null}"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "测试电影",
      year: "2025",
      type: "电影"
    )

    XCTAssertNil(recognized)
  }

  /// F-122：首段搜索失败、兜底请求成功但无匹配时，不得把「查询没做完」伪装成「真无匹配」。
  func testSearchFailureThenFallbackNoMatchThrowsInsteadOfReturningNil() async {
    TmdbRecognitionURLProtocol.stub.setSearchStatusCode(500)
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(#"{"media_info":null}"#)

    let service = makeService()

    do {
      let recognized = try await service.recognizeTmdbId(
        title: "测试电影",
        year: "2025",
        type: "电影"
      )
      XCTFail("首段失败 + 兜底无匹配时应抛出首段错误，而不是返回 nil（会被弹成「媒体不存在」），实际返回 \(String(describing: recognized))")
    } catch is CancellationError {
      XCTFail("不应将后端错误折叠为取消")
    } catch {
      // 期望：抛出首段后端错误
    }
  }

  /// 与上一条配对：兜底**给出了结果但没有可用 ID** 时同样不得伪装 no-match。
  func testSearchFailureThenFallbackMissingIdThrowsInsteadOfReturningNil() async {
    TmdbRecognitionURLProtocol.stub.setSearchStatusCode(500)
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":0,"title":"测试电影","type":"电影"}}"#
    )

    let service = makeService()

    do {
      let recognized = try await service.recognizeTmdbId(
        title: "测试电影",
        year: "2025",
        type: "电影"
      )
      XCTFail("兜底只给出 0 号 ID（无效）时应抛出首段错误，实际返回 \(String(describing: recognized))")
    } catch is CancellationError {
      XCTFail("不应将后端错误折叠为取消")
    } catch {
      // 期望：抛出首段后端错误
    }
  }

  /// F-122 的另一条漏网路径：兜底**成功但类型不符**时原先是直接 `return nil`，走不到方法
  /// 尾部的 `throw firstStageError`。首段（超时/500）其实从没查完，nil 却会被
  /// `getTMDBJumpTarget` 当成「媒体不存在」并弹出误导提示。
  func testSearchFailureThenFallbackTypeMismatchThrowsInsteadOfReturningNil() async {
    TmdbRecognitionURLProtocol.stub.setSearchStatusCode(500)
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":42,"title":"测试电影","type":"电视剧"}}"#
    )

    let service = makeService()

    do {
      let recognized = try await service.recognizeTmdbId(
        title: "测试电影",
        year: "2025",
        type: "电影"
      )
      XCTFail("首段失败 + 兜底类型不符时应抛出首段错误，实际返回 \(String(describing: recognized))")
    } catch is CancellationError {
      XCTFail("不应将后端错误折叠为取消")
    } catch {
      // 期望：抛出首段后端错误
    }
  }

  /// **阴性对照**：两段都成功、兜底明确认成另一种类型时，`nil`（= 不是这部媒体）仍然是对的 ——
  /// 不能因为上面那条把「类型不符」一律当成错误抛出去。修复前后都通过，
  /// 它守的是上一条的 `firstStageError` 条件别被放宽成无条件 throw。
  func testBothStagesSuccessThenFallbackTypeMismatchStillReturnsNil() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":42,"title":"测试电影","type":"电视剧"}}"#
    )

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "测试电影",
      year: "2025",
      type: "电影"
    )

    XCTAssertNil(recognized, "首段查完且无匹配、兜底认成另一类型 —— 这才是真的不属于这部媒体")
  }

  // MARK: - 片名比对与年份核对

  /// 标点不同、豆瓣片名带「第一季」：去掉季号后缀查询，按归一化片名对上 TMDB 的写法。
  func testSearchMatchesTitleIgnoringPunctuationAndSeasonSuffix() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":101,"title":"99.9 -刑事专业律师-","type":"电视剧","year":"2016"}]"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "99.9：刑事专业律师 第一季", year: "2016", type: "电视剧")

    XCTAssertEqual(recognized, 101)
    XCTAssertEqual(TmdbRecognitionURLProtocol.stub.recordedSearchQueries(), ["99.9：刑事专业律师"])
  }

  /// 豆瓣第二季（2018）对首播 2016 的剧：同年、差一年都对不上时，电视剧接受首播更早的同名剧，
  /// 有多部时选年份最近的；跳过去后由详情页按各季首播年核对。
  func testLaterSeasonMatchesShowThatPremieredEarlier() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      """
      [
        {"tmdb_id":7,"title":"99.9 -刑事专业律师-","type":"电视剧","year":"1991"},
        {"tmdb_id":101,"title":"99.9 -刑事专业律师-","type":"电视剧","year":"2016"},
        {"tmdb_id":102,"title":"99.9 -刑事专业律师-","type":"电视剧","year":"2024"}
      ]
      """)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "99.9：刑事专业律师 第二季", year: "2018", type: "电视剧")

    XCTAssertEqual(recognized, 101)
  }

  /// 第一季、不分季和媒体库剧集不放宽「首播更早」：来源年份就是首播年，更老的同名剧只会是翻拍。
  func testFirstSeasonDoesNotAcceptEarlierPremiere() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":5,"title":"倚天屠龙记","type":"电视剧","year":"2009"}]"#)

    let service = makeService()
    let library = try await service.recognizeTmdbId(title: "倚天屠龙记", year: "2019", type: "电视剧")
    let firstSeason = try await service.recognizeTmdbId(
      title: "倚天屠龙记", year: "2019", type: "电视剧", season: 1)

    XCTAssertNil(library)
    XCTAssertNil(firstSeason)
  }

  /// 年份按档挑：排在前面但没写年份的候选不能抢过同年的；片名查到的不同年时，还要看原名查到的有没有同年。
  func testExactYearWinsAcrossQueries() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":1,"title":"王牌大律师","type":"电视剧"}]"#, forQuery: "王牌大律师")
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":2,"title":"王牌大律师","original_name":"リーガル・ハイ","type":"电视剧","year":"2012"}]"#,
      forQuery: "リーガル・ハイ")

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "王牌大律师", year: "2012", type: "电视剧", originalTitle: "リーガル・ハイ")

    XCTAssertEqual(recognized, 2)
  }

  /// 相差一年的候选排在没写年份的前面：豆瓣和 TMDB 差一年很常见，没写年份的多是未定档的同名新作。
  func testOneYearOffWinsOverUndatedCandidate() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":1,"title":"同名电影","type":"电影"},{"tmdb_id":2,"title":"同名电影","type":"电影","year":"2017"}]"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "同名电影", year: "2018", type: "电影")

    XCTAssertEqual(recognized, 2)
  }

  /// 电影不按「首播更早」放宽：上映年差一年以上就不是同一部。
  func testMovieDoesNotAcceptEarlierRelease() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":5,"title":"同名电影","type":"电影","year":"2010"}]"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "同名电影", year: "2018", type: "电影")

    XCTAssertNil(recognized)
  }

  /// 豆瓣「片名2」式分季：电视剧再用去掉季号的片名查，对上整剧。
  func testNumberedSeasonTitleFindsShow() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":54,"title":"胜者即是正义","original_name":"リーガル・ハイ","type":"电视剧","year":"2012"}]"#,
      forQuery: "胜者即是正义")

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "胜者即是正义2", year: "2013", type: "电视剧")

    XCTAssertEqual(recognized, 54)
    XCTAssertEqual(TmdbRecognitionURLProtocol.stub.recordedSearchQueries(), ["胜者即是正义2", "胜者即是正义"])
  }

  /// 电影不拆尾部数字：「玩具总动员2」不能认成第一部。
  func testMovieTitleWithNumberIsNotSplit() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":862,"title":"玩具总动员","type":"电影","year":"1999"}]"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "玩具总动员2", year: "1999", type: "电影")

    XCTAssertNil(recognized)
    XCTAssertEqual(TmdbRecognitionURLProtocol.stub.recordedSearchQueries(), ["玩具总动员2"])
  }

  /// 后端识别把片名解析坏、给出一部比这一季还晚开播的剧（《99》2024）：拒绝，不跳过去。
  func testRecognizeFallbackRejectsShowThatStartedAfterSourceSeason() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":99,"title":"99","type":"电视剧","year":"2024"}}"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "99.9：刑事专业律师 第一季", year: "2016", type: "电视剧")

    XCTAssertNil(recognized)
  }

  /// 罗马数字分季「灵能百分百 II」（2019）：去掉尾号补搜，按第 2 季接受 2016 年开播的整剧。
  func testRomanNumeralSeasonTitleFindsShow() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":67075,"title":"灵能百分百","original_name":"モブサイコ100","type":"电视剧","year":"2016"}]"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "灵能百分百 II", year: "2019", type: "电视剧", originalTitle: "モブサイコ100 II")

    XCTAssertEqual(recognized, 67075)
  }

  /// 媒体库标题「某剧 第二季 (2018)」：先剥掉年份再拆季号，按第 2 季接受首播更早的整剧。
  func testSeasonSuffixBeforeYearIsParsed() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":31,"title":"某剧","type":"电视剧","year":"2015"}]"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "某剧 第二季 (2018)", year: "2018", type: "电视剧")

    XCTAssertEqual(recognized, 31)
  }

  /// 来源明确是第 1 季：后端识别回退给出首播早得多的同名剧（翻拍前的旧版）也拒绝，和搜索阶段一致；
  /// 没有季号的来源（媒体库条目、没写季号的后续季）照旧接受，留给详情页核对。
  func testRecognizeFallbackRejectsEarlierPremiereForFirstSeason() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":7,"title":"白色巨塔","type":"电视剧","year":"1991"}}"#)

    let service = makeService()
    let firstSeason = try await service.recognizeTmdbId(
      title: "白色巨塔 第一季", year: "2018", type: "电视剧")
    let unseasoned = try await service.recognizeTmdbId(title: "白色巨塔", year: "2018", type: "电视剧")

    XCTAssertNil(firstSeason)
    XCTAssertEqual(unseasoned, 7)
  }

  /// 后端识别给出同年、片名只是被包含的《99》：片名或别名对不上就拒绝，不靠年份兜底。
  func testRecognizeFallbackRejectsContainedTitleOfSameYear() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":99,"title":"99","type":"电视剧","year":"2016"}}"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "99.9：刑事专业律师 第一季", year: "2016", type: "电视剧")

    XCTAssertNil(recognized)
  }

  /// 后端识别给出片名完全不相干的作品：拒绝。
  func testRecognizeFallbackRejectsUnrelatedTitle() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":42,"title":"另一部电影","type":"电影","year":"2025"}}"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "测试电影", year: "2025", type: "电影")

    XCTAssertNil(recognized)
  }

  /// 后端识别给出的别名对得上（媒体库英文标题、TMDB 中文标题）时照常接受。
  func testRecognizeFallbackAcceptsMatchingAlias() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":54,"title":"胜者即是正义","original_name":"リーガル・ハイ","names":["Legal High"],"type":"电视剧","year":"2012"}}"#)

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(title: "Legal High", year: "2012", type: "电视剧")

    XCTAssertEqual(recognized, 54)
  }

  /// 片名查不到时再用原名查一次。
  func testSearchFallsBackToOriginalTitle() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":54,"title":"胜者即是正义","original_name":"リーガル・ハイ","type":"电视剧","year":"2012"}]"#,
      forQuery: "リーガル・ハイ")

    let service = makeService()
    let recognized = try await service.recognizeTmdbId(
      title: "王牌大律师", year: "2012", type: "电视剧", originalTitle: "リーガル・ハイ")

    XCTAssertEqual(recognized, 54)
    XCTAssertEqual(TmdbRecognitionURLProtocol.stub.recordedSearchQueries(), ["王牌大律师", "リーガル・ハイ"])
  }

  /// 反向缓存排除的条目：搜索跳过它挑下一个，后端识别给出它时按「不是这部」处理。
  func testExcludedCandidatesAreSkipped() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      """
      [
        {"tmdb_id":99,"title":"同名剧","type":"电视剧","year":"2016"},
        {"tmdb_id":101,"title":"同名剧","type":"电视剧","year":"2016"}
      ]
      """)
    let service = makeService()
    let excluded: Set<TMDBRef> = [TMDBRef(type: "tv", id: 99)]

    let fromSearch = try await service.recognizeTmdbId(
      title: "同名剧", year: "2016", type: "电视剧", excluding: excluded)
    XCTAssertEqual(fromSearch, 101)

    TmdbRecognitionURLProtocol.stub.setSearchResults("[]")
    TmdbRecognitionURLProtocol.stub.setRecognizeResult(
      #"{"media_info":{"tmdb_id":99,"title":"同名剧","type":"电视剧","year":"2016"}}"#)
    let fromRecognize = try await service.recognizeTmdbId(
      title: "同名剧", year: "2016", type: "电视剧", excluding: excluded)
    XCTAssertNil(fromRecognize)
  }

  /// 生产入口：记下认错后，同一个来源再识别时不再给出那个编号（会话缓存不会挡住）。
  func testCachedRecognitionSkipsRejectedTargetForSameOrigin() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      """
      [
        {"tmdb_id":99,"title":"同名剧","type":"电视剧","year":"2016"},
        {"tmdb_id":101,"title":"同名剧","type":"电视剧","year":"2016"}
      ]
      """)
    let service = makeService()
    let origin = try XCTUnwrap(
      MediaRecognitionOrigin(
        identity: MediaIdentity(source: "douban", mediaId: "123"), title: nil, year: nil, type: nil))

    let first = try await service.cachedRecognizedTmdbId(
      title: "同名剧", year: "2016", type: "电视剧", origin: origin)
    XCTAssertEqual(first, 99)

    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: origin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧"))
    await service.rejectNameRecognition(check, serverKey: service.baseURL)

    let second = try await service.cachedRecognizedTmdbId(
      title: "同名剧", year: "2016", type: "电视剧", origin: origin)
    XCTAssertEqual(second, 101)
    // 别的来源不受影响，仍沿用会话里记住的结果。
    let other = try await service.cachedRecognizedTmdbId(title: "同名剧", year: "2016", type: "电视剧")
    XCTAssertEqual(other, 99)
  }

  /// 来源没有类型时复查只能比编号：只排除了电影 101，识别出剧集 101 是合法结果，直接返回，不反复重来。
  func testUntypedRecognitionWithSameIDOfOtherTypeDoesNotRetryForever() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      #"[{"tmdb_id":101,"title":"撞号作品","type":"电视剧","year":"2016"}]"#)
    let service = makeService()
    let origin = try XCTUnwrap(
      MediaRecognitionOrigin(
        identity: MediaIdentity(source: "douban", mediaId: "456"), title: nil, year: nil, type: nil))
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: origin, originYear: "2016", tmdbID: 101, tmdbType: "电影"))
    await service.rejectNameRecognition(check, serverKey: service.baseURL)

    let lookup = Task {
      try await service.cachedRecognizedTmdbId(title: "撞号作品", year: "2016", type: nil, origin: origin)
    }
    let watchdog = Task {
      try await Task.sleep(for: .seconds(5))
      lookup.cancel()
    }
    defer { watchdog.cancel() }
    let recognized = try await lookup.value
    XCTAssertEqual(recognized, 101)
    XCTAssertEqual(TmdbRecognitionURLProtocol.stub.recordedSearchQueries().count, 1, "只识别一次")
  }

  /// 识别在核对出认错之前发出、之后才返回：返回前按最新排除记录再看一次，不交出已被排除的编号，改为重新识别。
  func testRecognitionFinishingAfterRejectionReRecognizes() async throws {
    TmdbRecognitionURLProtocol.stub.setSearchResults(
      """
      [
        {"tmdb_id":99,"title":"同名剧","type":"电视剧","year":"2016"},
        {"tmdb_id":101,"title":"同名剧","type":"电视剧","year":"2016"}
      ]
      """)
    let gate = DispatchSemaphore(value: 0)
    TmdbRecognitionURLProtocol.stub.setSearchGate(gate)
    defer { gate.signal() }
    let service = makeService()
    let origin = try XCTUnwrap(
      MediaRecognitionOrigin(
        identity: MediaIdentity(source: "douban", mediaId: "123"), title: nil, year: nil, type: nil))

    let pending = Task {
      try await service.cachedRecognizedTmdbId(title: "同名剧", year: "2016", type: "电视剧", origin: origin)
    }
    for _ in 0..<400 where TmdbRecognitionURLProtocol.stub.recordedSearchQueries().isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(TmdbRecognitionURLProtocol.stub.recordedSearchQueries().isEmpty, "搜索已经发出")

    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: origin, originYear: "2016", tmdbID: 99, tmdbType: "电视剧"))
    await service.rejectNameRecognition(check, serverKey: service.baseURL)
    gate.signal()

    let recognized = try await pending.value
    XCTAssertEqual(recognized, 101)
  }
}

private final class TmdbRecognitionURLProtocolStub: @unchecked Sendable {
  private let lock = NSLock()
  private var searchResults = "[]"
  private var searchResultsByQuery: [String: String] = [:]
  private var searchQueries: [String] = []
  private var recognizeResult = #"{"media_info":null}"#
  private var searchStatusCode = 200
  private var recognizeStatusCode = 200
  private var searchGate: DispatchSemaphore?

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    searchResults = "[]"
    searchResultsByQuery = [:]
    searchQueries = []
    recognizeResult = #"{"media_info":null}"#
    searchStatusCode = 200
    recognizeStatusCode = 200
    searchGate = nil
  }

  /// 下一次搜索卡在这里，直到测试放行；只卡一次。
  func setSearchGate(_ gate: DispatchSemaphore) {
    lock.lock()
    defer { lock.unlock() }
    searchGate = gate
  }

  func takeSearchGate() -> DispatchSemaphore? {
    lock.lock()
    defer { lock.unlock() }
    defer { searchGate = nil }
    return searchGate
  }

  func setSearchResults(_ json: String) {
    lock.lock()
    defer { lock.unlock() }
    searchResults = json
  }

  func setRecognizeResult(_ json: String) {
    lock.lock()
    defer { lock.unlock() }
    recognizeResult = json
  }

  func setSearchStatusCode(_ statusCode: Int) {
    lock.lock()
    defer { lock.unlock() }
    searchStatusCode = statusCode
  }

  func setRecognizeStatusCode(_ statusCode: Int) {
    lock.lock()
    defer { lock.unlock() }
    recognizeStatusCode = statusCode
  }

  func setSearchResults(_ json: String, forQuery query: String) {
    lock.lock()
    defer { lock.unlock() }
    searchResultsByQuery[query] = json
  }

  func searchResultsValue(query: String?) -> String {
    lock.lock()
    defer { lock.unlock() }
    if let query { searchQueries.append(query) }
    return query.flatMap { searchResultsByQuery[$0] } ?? searchResults
  }

  func recordedSearchQueries() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return searchQueries
  }

  func recognizeResultValue() -> String {
    lock.lock()
    defer { lock.unlock() }
    return recognizeResult
  }

  func searchStatusCodeValue() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return searchStatusCode
  }

  func recognizeStatusCodeValue() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return recognizeStatusCode
  }
}

private final class TmdbRecognitionURLProtocol: URLProtocol {
  static let stub = TmdbRecognitionURLProtocolStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "tmdb-recognition-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    switch url.path {
    case "/api/v1/media/search":
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "title" }?.value
      let body = Self.stub.searchResultsValue(query: query)
      Self.stub.takeSearchGate()?.wait()
      respond(statusCode: Self.stub.searchStatusCodeValue(), body: body)
    case "/api/v1/media/recognize":
      respond(
        statusCode: Self.stub.recognizeStatusCodeValue(),
        body: Self.stub.recognizeResultValue()
      )
    default:
      respond(statusCode: 200, body: "[]")
    }
  }

  override func stopLoading() {}

  private func respond(statusCode: Int, body: String) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
