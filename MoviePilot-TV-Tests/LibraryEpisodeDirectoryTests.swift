import XCTest

@testable import MoviePilot_TV

final class LibraryEpisodeDirectoryTests: XCTestCase {
  private let series = LibrarySeries(server: .init(name: "本地", destination: .init()), id: "show")
  private func file(_ id: String, _ season: Int?, _ number: Int?, end: Int? = nil, played: Bool = false,
    position: Double = 0, owner: String? = "show") -> ServerMediaItem {
    ServerMediaItem(id: id, kind: .episode, seasonNumber: season, episodeNumber: number, episodeNumberEnd: end,
      runtimeSeconds: 2100, resumePositionSeconds: position, played: played, seriesID: owner)
  }

  func testResumeAndCrossSeasonKeepActualCopiesWithoutTMDB() throws {
    let list = LibraryEpisodeDirectory(series: series, read: .init(items: [
      file("special", 0, 1), file("b", 2, 1), file("two", 1, 2), file("one", 1, 1, played: true),
      file("resumed", 1, 2, position: 400), file("last", 1, 3)
    ]))
    XCTAssertEqual(list.rows.map(\.item.id), ["one", "resumed", "last", "b", "special"])
    XCTAssertEqual(list.continuation?.id, "resumed")
    XCTAssertEqual(list.row(containing: "two")?.copies.count, 2)
    XCTAssertEqual(try list.neighbor(.next, of: "two")?.item.id, "last")
    XCTAssertEqual(try list.neighbor(.previous, of: "b")?.item.id, "last")
    XCTAssertEqual(try list.neighbor(.next, of: "last")?.item.id, "b")
    XCTAssertNil(try list.neighbor(.next, of: "b"))
    XCTAssertNil(try list.neighbor(.previous, of: "special"))
  }

  func testCombinedAndMissingFilesAreDifferent() throws {
    let list = LibraryEpisodeDirectory(series: series, read: .init(items: [
      file("a", 1, 1, end: 3, played: true), file("c", 1, 3), file("d", 1, 4), file("f", 1, 6)
    ]))
    XCTAssertEqual(list.continuation?.id, "d")
    XCTAssertEqual(try list.neighbor(.next, of: "a")?.item.id, "d")
    XCTAssertEqual(try list.neighbor(.next, of: "a")?.recheck, false)
    XCTAssertEqual(try list.neighbor(.next, of: "d")?.recheck, true)
  }

  func testUnreadSeasonDoesNotRestartOrSkipAhead() throws {
    let gap = ServerEpisodeRead.Gap(season: 2, reason: "未读全")
    let list = LibraryEpisodeDirectory(series: series, read: .init(items: [
      file("a", 1, 1, played: true), file("c", 3, 1)
    ], gaps: [gap]))
    XCTAssertNil(list.continuation)
    XCTAssertNotNil(list.file("c"))
    XCTAssertThrowsError(try list.neighbor(.next, of: "a"))
    XCTAssertThrowsError(try list.neighbor(.previous, of: "c"))
  }

  func testUnnumberedItemsKeepListingOrderAndConflictsCannotQueue() throws {
    let files = [file("z", nil, nil, owner: nil), file("a", nil, nil), file("q", nil, nil)]
    let list = LibraryEpisodeDirectory(series: series, read: .init(items: files))
    XCTAssertEqual(list.continuation?.seriesID, "show")
    XCTAssertEqual(try list.neighbor(.next, of: "z")?.item.id, "a")
    let bad = LibraryEpisodeDirectory(series: series, read: .init(items: files + [file("x", 2, 1, owner: "else")]))
    XCTAssertNil(bad.file("x"))
    XCTAssertNil(bad.continuation)
  }
}
