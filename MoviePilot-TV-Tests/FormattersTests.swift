import XCTest

@testable import MoviePilot_TV

@MainActor
final class FormattersTests: XCTestCase {
  func testFormattedBytesUsesEnglishByteUnitBelowOneKilobyte() {
    let cases: [(Int64, String)] = [
      (0, "0 B"),
      (1, "1 B"),
      (512, "512 B"),
      (1023, "1023 B"),
      (-1, "-1 B"),
      (-1023, "-1023 B"),
    ]

    for (input, expected) in cases {
      XCTAssertEqual(input.formattedBytes(), expected, "\(input)")
    }
  }

  func testFormattedBytesDelegatesKilobyteAndAboveToBinaryFormatter() {
    let cases: [(Int64, String)] = [
      (1024, "1 KB"),
      (1_048_576, "1 MB"),
      (-1024, "-1 KB"),
    ]

    for (input, expected) in cases {
      XCTAssertEqual(input.formattedBytes(), expected, "\(input)")
    }
  }

  func testFormattedSeasonEpisodePreservesSupportedOutputAndFallback() {
    let cases = [
      ("S01", "第 1 季"),
      ("S01E01", "第 1 季第 1 集"),
      ("S01 E28-E32", "第 1 季第 28-32 集"),
      ("S01-02 E03-04", "第 1-2 季第 3-4 集"),
      ("E01-E05", "第 1-5 集"),
      ("s02e03", "第 2 季第 3 集"),
      ("Season 1", "Season 1"),
    ]

    for (input, expected) in cases {
      XCTAssertEqual(input.formattedSeasonEpisode(), expected)
    }
  }

  /// 订阅补齐缺失集时后端 `format_ranges` 会产出顿号并列的多区间，须整串中文化。
  func testFormattedSeasonEpisodeLocalizesDiscontinuousEpisodeRanges() {
    let cases = [
      ("S01 E01、E03", "第 1 季第 1、3 集"),
      ("S01 E01-E03、E05", "第 1 季第 1-3、5 集"),
      ("S01E01、E03-E05、E09", "第 1 季第 1、3-5、9 集"),
      ("E02、E04", "第 2、4 集"),
      // 逗号并列同样认，输出统一用顿号。
      ("S01 E01,E03", "第 1 季第 1、3 集"),
      ("S01 E01-E03, E05", "第 1 季第 1-3、5 集"),
      // 段内空白不影响。
      ("S01 E01 、 E03", "第 1 季第 1、3 集"),
    ]

    for (input, expected) in cases {
      XCTAssertEqual(input.formattedSeasonEpisode(), expected, input)
    }
  }

  func testCompactSeasonEpisodeLeavesOutOrdinalPrefix() {
    let cases = [
      ("S01", "1季"),
      ("S01E02", "1季 2集"),
      ("S01-02 E01-E03、E05", "1-2季 1-3、5集"),
      ("E01-E05", "1-5集"),
      ("S01 E01、abc", "S01 E01、abc"),
    ]

    for (input, expected) in cases {
      XCTAssertEqual(input.formattedSeasonEpisode(compact: true), expected, input)
    }
  }

  /// 并列多区间里任一段畸形时整串原样返回，不能只翻译认得的部分。
  func testFormattedSeasonEpisodeKeepsMalformedListsVerbatim() {
    let cases = [
      "S01 E01、",
      "S01 、E03",
      "S01 E01、、E03",
      "S01 E01、abc",
      "E01、E03extra",
    ]

    for input in cases {
      XCTAssertEqual(input.formattedSeasonEpisode(), input, input)
    }
  }
}
