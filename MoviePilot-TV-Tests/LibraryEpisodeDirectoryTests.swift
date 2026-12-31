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
    let preview = LibraryEpisodeDirectory(series: series, read: .init(items: [
      file("a", 1, 1), file("c", 1, 3), file("d", 1, 4)
    ]), partial: true)
    XCTAssertNotNil(preview.file("c"))
    XCTAssertNil(try preview.neighbor(.next, of: "a"))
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

  func testContinuationUsesNativeSeasonAndListingOrderWithoutChangingPlaybackIdentity() throws {
    let a = LibraryEpisodeDirectory.Season(id: "a", number: 1)
    let b = LibraryEpisodeDirectory.Season(id: "b", number: 1)
    var first = file("a1", 1, 1, played: true)
    first.episodeSeasonID = "a"
    var other = file("b1", 1, 1)
    other.episodeSeasonID = "b"
    let second = file("a2", nil, 2)
    let read = ServerEpisodeRead(items: [first, second, other], seasonOrder: [a, b], seasonOverrides: ["a2": a])
    let list = LibraryEpisodeDirectory(series: series, read: read)
    XCTAssertEqual(list.continuation?.id, "a2")
    XCTAssertNil(list.continuation?.seasonNumber)
    XCTAssertEqual(try list.neighbor(.next, of: first.id)?.item.id, list.continuation?.id)

    let sameNumber = LibraryEpisodeDirectory(series: series, read: .init(items: [first, other]))
    XCTAssertEqual(sameNumber.continuation?.id, "b1")
    let unnumbered = LibraryEpisodeDirectory(series: series, read: .init(items: [
      file("one", 1, 1, played: true), file("middle", 1, nil), file("three", 1, 3)
    ]))
    XCTAssertEqual(unnumbered.continuation?.id, "middle")
  }

  @MainActor
  func testSeasonIdentityAndPagingAcrossTwoSeasonsWithTheSameNumber() async throws {
    var first = file("first", 1, 1)
    first.episodeSeasonID = "1"
    let second = file("second", 1, 1)
    let gap = ServerEpisodeRead.Gap(season: 1, reason: "可能有下一页", kind: .possibleNextPage)
    let list = LibraryEpisodeDirectory(series: series, read: .init(items: [first, second], gaps: [gap]))
    XCTAssertNil(try list.neighbor(.previous, of: first.id))
    XCTAssertThrowsError(try list.neighbor(.next, of: first.id))
    let one = try XCTUnwrap(BaseItemDto.library(first, in: list).seasonID)
    let two = try XCTUnwrap(BaseItemDto.library(second, in: list).seasonID)
    XCTAssertNotEqual(one, two)
  }

  func testOnlyTheSamePreviewFileCanAdvanceToACompleteDirectory() {
    func entry(_ owner: LibrarySeries, _ item: ServerMediaItem, preview: Bool = false) -> LibraryQueuedEpisode {
      let directory = LibraryEpisodeDirectory(series: owner, read: .init(items: [item]), partial: preview)
      return .init(directory: directory, id: item.id)
    }
    let original = file("e1", 1, 1)
    let preview = entry(series, original, preview: true)
    let full = entry(series, original)
    XCTAssertTrue(full.continuesSelection(preview))
    XCTAssertTrue(full.continuesSelection(full))
    XCTAssertFalse(entry(series, original).continuesSelection(full))
    XCTAssertFalse(entry(series, file("e2", 1, 1)).continuesSelection(preview))
    XCTAssertFalse(entry(series, file("e1", 1, 2)).continuesSelection(preview))
    let other = LibrarySeries(server: .init(name: "另一台", destination: .init()), id: series.id)
    XCTAssertFalse(entry(other, original).continuesSelection(preview))
  }

  func testEmptyUnnumberedSeasonsKeepServerOrder() {
    let order = ["empty", "second", "last"].map { LibraryEpisodeDirectory.Season(id: $0, number: nil) }
    var episode = file("e1", nil, nil)
    episode.episodeSeasonID = "second"
    let list = LibraryEpisodeDirectory(series: series, read: .init(items: [episode], seasonOrder: order))
    XCTAssertEqual(list.seasons, order)
    XCTAssertEqual(list.rows.first?.season, order[1])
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
