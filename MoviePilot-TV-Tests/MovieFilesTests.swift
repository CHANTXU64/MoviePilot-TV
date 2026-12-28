import XCTest

@testable import MoviePilot_TV

/// 同一部电影有几份文件时，首屏「播放」用哪一份，以及首选文件的保存。
@MainActor
final class MovieFilesTests: XCTestCase {
  private func file(
    _ id: String, position: Double = 0, played: Bool = false, playedAt: TimeInterval? = nil, preferred: Bool = false
  ) -> MovieFile {
    MovieFile(
      id: ServerFileRef(server: "emby", itemID: id), destination: .init(),
      item: ServerMediaItem(
        id: id, kind: .movie, runtimeSeconds: 7200, resumePositionSeconds: position, played: played,
        lastPlayedAt: playedAt.map(Date.init(timeIntervalSince1970:))),
      isPreferred: preferred)
  }

  func testDefaultFileFollowsPreferenceThenLatestUnfinishedThenOrder() {
    func choice(_ files: [MovieFile]) -> String? { MovieFile.defaultIndex(in: files).map { files[$0].id.itemID } }
    XCTAssertNil(choice([]))
    XCTAssertEqual(choice([file("a"), file("b")]), "a")
    XCTAssertEqual(choice([file("a"), file("b", position: 1800, playedAt: 10)]), "b", "看到一半的先播")
    XCTAssertEqual(
      choice([file("a", position: 3600, playedAt: 10), file("b", position: 1800, playedAt: 20)]), "b", "都看过一半时接着最近看的")
    XCTAssertEqual(choice([file("a", preferred: true), file("b", position: 1800, playedAt: 10)]), "a", "首选优先于看到一半的")
    XCTAssertEqual(
      choice([file("a", played: true, playedAt: 20), file("b", position: 1800, playedAt: 10)]), "a",
      "另一份后来看完了，不再接着更早的续播点")
    XCTAssertEqual(
      choice([file("a", played: true, playedAt: 10), file("b", position: 1800, playedAt: 20)]), "b", "看完以后又看的照常接着播")
    XCTAssertEqual(
      choice([file("a", position: 1800, playedAt: 10), file("b", played: true, playedAt: 20)]), "b", "过时的续播点排在前面也不接着播")
    XCTAssertEqual(
      choice([file("a", position: 1800), file("b", played: true, playedAt: 20)]), "a", "服务器没给时间，比不出先后，按原来的顺序")
    XCTAssertEqual(choice([file("a", played: true), file("b", position: 1800, playedAt: 20)]), "a")
  }

  func testRereadingKeepsFilesOfServersThatDidNotAnswer() {
    func option(_ server: String, _ id: String) -> MovieFileOption {
      MovieFileOption(
        file: MovieFile(
          id: ServerFileRef(server: server, itemID: id), destination: .init(), item: ServerMediaItem(id: id, kind: .movie)),
        details: nil)
    }
    let previous = [option("甲", "a1"), option("甲", "a2"), option("乙", "b1")]
    let list = MovieFileList(options: [option("甲", "a1")], unreadServers: ["乙"]).keepingUnread(from: previous)
    XCTAssertEqual(list.options.map(\.id.itemID), ["a1", "b1"], "读到了的服务器以新结果为准，没读到的保留")
  }

  func testPreferredFileIsKeptPerMovieAcrossItsExternalIDs() {
    let service = APIService.isolatedTestingInstance()
    service.tokenForTesting = "mp-token"
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil,
      user_id: 1, user_name: "movie-files", avatar: nil)
    let memory = MovieFileMemory(data: service.accountData)
    defer { _ = memory.clear() }
    func movie(_ ids: [String: String]) -> LibraryItemExpectation {
      LibraryItemExpectation(mediaType: "电影", externalIDs: ids)
    }
    let first = ServerFileRef(server: "emby", itemID: "a")
    let second = ServerFileRef(server: "nas", itemID: "b")

    XCTAssertFalse(memory.setPreferred(first, for: movie([:])), "没有外部编号认不出是哪部电影")
    XCTAssertTrue(memory.setPreferred(first, for: movie(["tmdb": "222", "imdb": "tt222"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["imdb": "TT222", "douban": "35"])), first, "豆瓣页也认得出同一部")
    XCTAssertNil(memory.preferredFile(for: movie(["tmdb": "333"])))

    XCTAssertTrue(memory.setPreferred(second, for: movie(["tmdb": "222"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["tmdb": "222"])), second, "每部电影只留最后设的一份")
    XCTAssertNil(memory.preferredFile(for: movie(["imdb": "tt222"])))

    XCTAssertTrue(memory.setPreferred(first, for: movie(["tmdb": "333"])))
    XCTAssertTrue(memory.setPreferred(nil, for: movie(["tmdb": "222"])))
    XCTAssertNil(memory.preferredFile(for: movie(["tmdb": "222"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["tmdb": "333"])), first, "只取消这一部")
  }
}
