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
      memoryOwner: .init(key: "owner", instance: nil), isPreferred: preferred)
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

  func testLateCompletionOnlyReplacesAnExplicitlyOlderResume() {
    let current = file("a", position: 1800, playedAt: 10)
    let finished = file("b", played: true, playedAt: 20)
    let later = file("c", position: 900, playedAt: 30)
    XCTAssertEqual(current.improvedResume(in: [current, finished]), finished)
    XCTAssertNil(finished.improvedResume(in: [finished, current]))
    XCTAssertNil(finished.improvedResume(in: [current]), "同服分卷未返回也不能用过期续播点覆盖已看完的当前文件")
    XCTAssertEqual(finished.improvedResume(in: [later]), later)
    XCTAssertNil(later.improvedResume(in: [later, finished]))
    XCTAssertEqual(current.improvedResume(in: [current, finished, later]), later)
    XCTAssertNil(current.improvedResume(in: [current, file("b", played: true, playedAt: 10)]))
    XCTAssertNil(current.improvedResume(in: [current, file("b", played: true)]))
    XCTAssertNil(file("a", position: 1800).improvedResume(in: [finished]))
    XCTAssertNil(file("a").improvedResume(in: [finished]))
  }

  func testRereadingKeepsFilesOfServersThatDidNotAnswer() {
    let a = PlaybackServer.Destination()
    let b = PlaybackServer.Destination()
    func option(_ server: String, _ id: String) -> MovieFileOption {
      MovieFileOption(
        file: MovieFile(
          id: ServerFileRef(server: server, itemID: id), destination: server == "甲" ? a : b,
          item: ServerMediaItem(id: id, kind: .movie), memoryOwner: .init(key: server, instance: nil)),
        details: nil)
    }
    let first = MovieFileList.ServerRead(name: "甲", destination: a, options: [option("甲", "a1"), option("甲", "a2")], incomplete: false)
    let second = MovieFileList.ServerRead(name: "乙", destination: b, options: [option("乙", "b1")], incomplete: false)
    let previous = MovieFileList(servers: [first, second], preferred: nil)
    let list = MovieFileList(servers: [
      .init(name: "甲", destination: a, options: [option("甲", "a1")], incomplete: false),
      .init(name: "乙", destination: b, options: [], incomplete: true),
    ], preferred: nil)
    XCTAssertEqual(list.keepingUnread(from: previous.options).map(\.id.itemID), ["a1", "b1"])
    let retry = MovieFileList(servers: [.init(name: "甲", destination: a, options: [], incomplete: true), second], preferred: nil)
    var panel = MoviePlaybackPanel()
    panel.load(previous)
    panel.load(retry)
    XCTAssertEqual(panel.options.map(\.id.itemID), ["a1", "a2", "b1"])
    XCTAssertEqual(panel.current?.id.itemID, "a1")
    var old = previous.options
    old[0].file.isPreferred = true
    let changed = MovieFileList(servers: retry.servers, preferred: second.options[0].file.preference)
    let merged = changed.keepingUnread(from: old)
    XCTAssertEqual(merged.filter(\.file.isPreferred).map(\.id.itemID), ["b1"])
    panel.load(.init(servers: [.init(name: "甲", destination: .init(), options: [], incomplete: true), second], preferred: nil))
    XCTAssertEqual(panel.options.map(\.id.itemID), ["b1"], "同名服务器换址后不能沿用旧选项")
  }

  func testRecoveredLastPlayedFileTakesPriorityOverRetainedUnreadServer() {
    let first = file("a")
    let last = MovieFile(
      id: .init(server: "乙", itemID: "b"), destination: .init(), item: .init(id: "b", kind: .movie),
      memoryOwner: .init(key: "second", instance: nil))
    func read(_ file: MovieFile, online: Bool) -> MovieFileList.ServerRead {
      .init(name: file.id.server, destination: file.destination,
            options: online ? [.init(file: file, details: nil)] : [], incomplete: !online)
    }
    var panel = MoviePlaybackPanel()
    panel.load(.init(servers: [read(first, online: true), read(last, online: false)], lastPlayed: last.preference,
                     firstServer: first.id.server))
    XCTAssertEqual(panel.current?.id, first.id)
    var manual = panel
    manual.choose(first)
    let retry = MovieFileList(servers: [read(first, online: false), read(last, online: true)],
                              lastPlayed: last.preference, firstServer: last.id.server)
    panel.beginRefresh()
    panel.load(retry)
    manual.beginRefresh()
    manual.load(retry)
    XCTAssertEqual(panel.options.count, 2)
    XCTAssertEqual(panel.current?.id, last.id)
    XCTAssertEqual(manual.current?.id, first.id)
  }

  private func list(_ options: [MovieFileOption], unread: [String] = []) -> MovieFileList {
    var servers = unread.map { MovieFileList.ServerRead(name: $0, destination: .init(), options: [], incomplete: true) }
    if let first = options.first {
      servers.append(.init(name: first.id.server, destination: first.file.destination, options: options, incomplete: false))
    }
    return .init(servers: servers, preferred: options.first(where: \.file.isPreferred)?.file.preference)
  }

  func testHeaderHintCannotRestoreUnverifiedHistoryAndLatePreferenceCannotOverrideManualChoice() throws {
    var panel = MoviePlaybackPanel()
    let a = file("a", position: 30)
    let b = file("b")
    let header = b.target(expected: .init(mediaType: "电影", externalIDs: ["tmdb": "222"]))
    var pending = b
    pending.memoryOwner = nil
    var files = list([.init(file: a, details: nil), .init(file: pending, details: nil)])
    files.lastPlayed = b.preference
    panel.load(files, header: header, partial: true)
    XCTAssertEqual(panel.current?.id, a.id, "首屏上次核对的结果不能代替本轮归属检查")
    panel.choose(a)
    files.servers[0].options[1].file = b
    files.preferred = b.preference
    panel.load(files, header: header)
    XCTAssertEqual(panel.choice?.file.id, a.id)
    XCTAssertTrue(panel.options[1].file.isPreferred)
    XCTAssertEqual(files.automatic(in: files.options)?.id, b.id)
  }

  func testMoviePanelWaitsOnlyForHigherPriorityFilesAndPreservesManualChoice() {
    let first = file("a")
    let second = MovieFile(
      id: .init(server: "乙", itemID: "b"), destination: .init(), item: .init(id: "b", kind: .movie),
      memoryOwner: .init(key: "second", instance: nil))
    let header = second.target(expected: .init(mediaType: "电影", externalIDs: ["tmdb": "222"]))
    var files = MovieFileList(
      servers: [
        .init(name: first.id.server, destination: first.destination, options: [.init(file: first, details: nil)], incomplete: false),
        .init(name: "乙", destination: second.destination, options: [], incomplete: true),
      ], preferred: nil, firstServer: first.id.server, searching: [second.destination])
    var panel = MoviePlaybackPanel()
    panel.load(files, header: header, partial: true)
    XCTAssertNil(panel.current, "首屏选中的文件仍在查找")
    files.preferred = first.preference
    files.lastPlayed = second.preference
    panel.load(files, partial: true)
    XCTAssertEqual(panel.current?.id, first.id, "已确认首选，不用等上次播放")
    files.searching.insert(first.destination)
    panel.load(files, partial: true)
    XCTAssertEqual(panel.current?.id, first.id, "同服还在补查其他条目，也能用本轮已核实的首选")
    files.searching.remove(first.destination)

    files.preferred = second.preference
    files.lastPlayed = first.preference
    panel.load(files, partial: true)
    XCTAssertNil(panel.choice, "上次播放不能抢在首选前面")
    var pending = second
    pending.memoryOwner = nil
    files.servers[1] = .init(name: "乙", destination: second.destination, options: [.init(file: pending, details: nil)], incomplete: false)
    files.searching = []
    files.verifying = ["乙"]
    panel.load(files, partial: true)
    XCTAssertNil(panel.current, "文件找到了，归属还没核实")
    XCTAssertNil(panel.missingPreferred)
    var manual = panel
    manual.choose(first)
    XCTAssertEqual(manual.choice?.file.id, first.id)
    files.verifying = []
    files.servers[1].options[0].file = second
    manual.load(files)
    panel.load(files)
    XCTAssertEqual(manual.choice?.file.id, first.id)
    XCTAssertEqual(panel.choice?.file.id, second.id)
  }

  func testWatchMarkWaitsForMovieVersionWithoutBlockingPlayback() throws {
    let movie = MediaInfo(tmdb_id: 12, title: "影片", type: "电影")
    let primary = file("primary")
    let reading = MovieFileOption(file: primary, details: nil, isReadingDetails: true)
    var panel = MoviePlaybackPanel()
    panel.load(list([reading]), partial: true)
    XCTAssertNotNil(panel.choice)
    XCTAssertNil(panel.watchMarkTarget(for: movie))
    let details = EpisodeFileDetails(
      file: primary.id, sources: [ServerMediaSource(id: "source", itemID: "other")],
      defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder), settings: .init(), memory: .init())
    panel.load(list([.init(file: primary, details: details)]))
    XCTAssertEqual(panel.watchMarkTarget(for: movie)?.item.itemID, "other")
    panel.beginRefresh()
    XCTAssertNil(panel.watchMarkTarget(for: movie))
    panel.load(nil)
    XCTAssertNil(panel.watchMarkTarget(for: movie), "重新读取失败后不能沿用上次已核对的版本")
    XCTAssertNotNil(panel.choice)
    panel.beginRefresh()
    panel.load(list([.init(file: primary, details: nil)]))
    XCTAssertNil(panel.watchMarkTarget(for: movie))
    XCTAssertNotNil(panel.choice, "版本读取失败仍可播放")
  }

  func testMoviePanelFinishesPendingRowsAndConfirmsOnlyTheSameFile() throws {
    var panel = MoviePlaybackPanel()
    let a = file("a")
    let pending = MovieFileOption(file: a, details: nil, isReadingDetails: true)
    let other = MovieFileOption(file: file("b"), details: nil)
    panel.load(list([pending, other]), partial: true)
    let selected = try XCTUnwrap(panel.current)
    XCTAssertFalse(panel.canConfirmPreference(selected, previous: nil))
    let track = ServerTrack(kind: .audio, serverStreamIndex: 2, position: 1, language: "chi")
    let details = EpisodeFileDetails(
      file: a.id, sources: [ServerMediaSource(id: "v", tracks: [track])],
      defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder), settings: .init(), memory: .init())
    panel.load(list([.init(file: a, details: details), other]), partial: true)
    XCTAssertTrue(panel.canConfirmPreference(selected, previous: nil))
    panel.choose(other.file)
    XCTAssertFalse(panel.canConfirmPreference(selected, previous: nil))
    panel.choose(a)
    var selection = try XCTUnwrap(panel.selection)
    selection.selectAudio(track.id)
    panel.update(selection, for: a)
    panel.beginRefresh()
    panel.load(list([pending, other]), partial: true)
    XCTAssertFalse(panel.canPlay)
    XCTAssertEqual(panel.selection?.details, details)
    panel.load(nil)
    XCTAssertFalse(try XCTUnwrap(panel.current).isReadingDetails)
    XCTAssertEqual(panel.selection?.details, details, "整轮失败恢复刷新前已确认的文件信息")
    XCTAssertEqual(panel.choice?.pick?.tracks.audio, track)
    XCTAssertTrue(panel.offersRetry)
  }

  func testMoviePanelWaitsForDetailsAndReloadsEditedPreference() throws {
    var panel = MoviePlaybackPanel()
    let first = MovieFileOption(file: file("a"), details: nil, isReadingDetails: true)
    let second = MovieFileOption(file: file("b"), details: nil)
    panel.load(list([first, second]), partial: true)
    XCTAssertFalse(panel.canConfirmPreference(first, previous: nil), "读取版本期间先不更改首选")
    panel.choose(second.file)
    panel.setPreferred(second.file, enabled: true)
    panel.load(list([first, second]), partial: true)
    XCTAssertTrue(try XCTUnwrap(panel.current).file.isPreferred)
    panel.beginRefresh()
    panel.load(list([first, second]))
    XCTAssertNil(panel.preferred)
    XCTAssertFalse(try XCTUnwrap(panel.current).file.isPreferred)
  }

  func testMovieRetryLetsUserSwitchReadyFilesWhileOtherServerIsPending() throws {
    let a = file("a")
    let b = file("b")
    func ready(_ file: MovieFile) -> MovieFileOption {
      let details = EpisodeFileDetails(
        file: file.id, sources: [ServerMediaSource(id: "v")],
        defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder), settings: .init(), memory: .init())
      return MovieFileOption(file: file, details: details)
    }
    var panel = MoviePlaybackPanel()
    panel.load(list([ready(a), .init(file: b, details: nil)]))
    XCTAssertTrue(panel.offersRetry)
    panel.beginRefresh()
    var partial = list([ready(a), ready(b)], unread: ["乙"])
    partial.searching = [try XCTUnwrap(partial.servers.first?.destination)]
    panel.load(partial, partial: true)
    XCTAssertTrue(panel.searching)
    XCTAssertTrue(panel.canPlay)
    XCTAssertTrue(panel.canChooseDisc, "有文件完成核对后就可选盘，不必等待其他服务器")
    XCTAssertTrue(panel.offersRetry)
    XCTAssertTrue(panel.isRefreshing)
    panel.choose(b)
    XCTAssertEqual(panel.choice?.file.id, b.id)
    panel.load(list([ready(a), ready(b)]))
    XCTAssertEqual(panel.current?.id, b.id)
    XCTAssertFalse(panel.offersRetry)
  }

  func testDiscSelectionCanProceedWhileMovieFilesLoadOrFail() {
    var panel = MoviePlaybackPanel()
    XCTAssertTrue(panel.prefersFile(afterSearch: false))
    XCTAssertFalse(panel.prefersFile(afterSearch: true))
    XCTAssertTrue(panel.filesUnavailable)
    panel.load(nil)
    XCTAssertFalse(panel.prefersFile(afterSearch: false))
    XCTAssertTrue(panel.canPlay, "无盘时仍可从原来的入口重试")
    panel.load(list([], unread: ["offline"]))
    XCTAssertFalse(panel.prefersFile(afterSearch: true))
    XCTAssertTrue(panel.filesUnavailable)
    panel.beginRefresh()
    XCTAssertTrue(panel.canChooseDisc, "没有旧文件时重新读取也不阻塞手动读盘")
    panel.load(list([]))
    XCTAssertFalse(panel.filesUnavailable, "已核实没有普通文件的媒体库仍可关联原盘")
    panel.load(list([MovieFileOption(file: file("42"), details: nil)]))
    XCTAssertTrue(panel.prefersFile(afterSearch: true))
    XCTAssertFalse(panel.filesUnavailable)
  }

  func testMoviePanelDistinguishesMissingFilesFromUnavailableDetails() {
    var panel = MoviePlaybackPanel()
    XCTAssertTrue(panel.canPlay)
    XCTAssertNotNil(panel.unreadMessage)
    panel.load(nil)
    XCTAssertTrue(panel.unreadMessage?.contains("未能读取") == true)
    let first = MovieFileOption(file: file("a"), details: nil)
    panel.load(list([first], unread: ["乙"]))
    XCTAssertTrue(panel.unreadMessage?.contains("乙") == true)
    XCTAssertTrue(panel.unreadMessage?.contains("文件信息") == true)
    XCTAssertTrue(panel.canPlay)
    panel.beginRefresh()
    XCTAssertFalse(panel.canPlay)
    XCTAssertNil(panel.choice)
    panel.choose(first.file)
    panel.load(nil)
    XCTAssertEqual(panel.choice?.isFileChosen, false)
    XCTAssertTrue(panel.unreadMessage?.contains("重新读取失败") == true)
    panel.load(list([]))
    XCTAssertFalse(panel.canPlay)
    XCTAssertFalse(panel.unreadMessage?.contains("仍可直接播放") == true)
  }

  func testEmptyMovieListOffersNoReselectionAndKeepsManualChoice() {
    var panel = MoviePlaybackPanel()
    let first = MovieFileOption(file: file("a"), details: nil)
    let chosen = MovieFileOption(file: file("b"), details: nil)
    panel.load(list([first, chosen]))
    panel.choose(chosen.file)

    panel.load(list([]))
    XCTAssertEqual(panel.unreadMessage, "未找到这部电影的可播放文件")
    XCTAssertFalse(panel.needsReselection, "没有候选文件时不提示重新选择")
    XCTAssertFalse(panel.canPlay)
    panel.load(nil)
    XCTAssertFalse(panel.canPlay, "再次读取失败也不能改用首屏自动选择")

    panel.load(list([first]))
    XCTAssertTrue(panel.needsReselection)
    XCTAssertNil(panel.choice)
    panel.load(list([first, chosen]))
    XCTAssertEqual(panel.choice?.file.id, chosen.id)
    XCTAssertEqual(panel.choice?.isFileChosen, true)
  }

  func testMissingManualChoiceRequiresReselectionEvenWithOneFileLeft() {
    var panel = MoviePlaybackPanel()
    let first = MovieFileOption(file: file("a"), details: nil)
    let second = MovieFileOption(file: file("b"), details: nil)
    panel.load(list([first, second], unread: ["另一台"]))
    panel.choose(second.file)
    XCTAssertEqual(panel.choice?.file.id.itemID, "b")
    panel.load(list([first]))
    XCTAssertTrue(panel.needsReselection)
    XCTAssertNil(panel.choice)
    XCTAssertFalse(panel.canPlay)
    panel.choose(first.file)
    XCTAssertTrue(panel.canPlay)
    XCTAssertEqual(panel.choice?.file.id.itemID, "a")
    XCTAssertEqual(panel.choice?.isFileChosen, true)
  }

  func testTrackChoicePinsItsFileThroughRetryAndRejectsReplacedServer() throws {
    var panel = MoviePlaybackPanel()
    let a = file("a")
    let track = ServerTrack(kind: .audio, serverStreamIndex: 2, position: 1, language: "chi")
    let details = EpisodeFileDetails(
      file: a.id, sources: [ServerMediaSource(id: "v", tracks: [track])],
      defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder), settings: .init(), memory: .init())
    let first = MovieFileOption(file: a, details: details)
    panel.load(list([first], unread: ["另一台"]))
    var selection = try XCTUnwrap(panel.selection)
    selection.selectAudio(track.id)
    panel.update(selection, for: a)
    let other = MovieFileOption(file: file("b", preferred: true), details: nil)
    panel.load(list([other, first]))
    XCTAssertEqual(panel.choice?.file.id, a.id)
    XCTAssertEqual(panel.choice?.pick?.tracks.audio, track)
    panel.load(.init(servers: [.init(name: "emby", destination: a.destination, options: [], incomplete: true)], preferred: nil))
    XCTAssertEqual(panel.choice?.pick?.tracks.audio, track, "服务器没响应，沿用上次读到的完整文件")
    panel.load(list([MovieFileOption(file: a, details: nil)]))
    XCTAssertNil(panel.selection)
    XCTAssertNil(panel.choice?.pick, "已经读到了文件，但不能再确认轨道")
    XCTAssertEqual(panel.choice?.isFileChosen, true)
    panel.load(list([first]))
    panel.update(selection, for: a)
    let replacement = MovieFileOption(file: file("a"), details: details)
    panel.load(list([replacement]))
    XCTAssertFalse(panel.canPlay)
    panel.choose(replacement.file)
    panel.update(selection, for: a)
    XCTAssertTrue(panel.canPlay)
    XCTAssertNil(panel.choice?.pick, "同名服务器换地址后，旧菜单不能把选择交给新文件")
  }

  func testUnreadMoviePanelNamesAllServersAndStillOffersHeaderPlayback() {
    var panel = MoviePlaybackPanel()
    panel.load(list([], unread: ["甲", "乙"]))
    XCTAssertEqual(panel.unreadMessage, "没有读到“甲”、“乙”上的文件")
    XCTAssertTrue(panel.canPlay)
    XCTAssertNil(panel.choice)
  }

  func testMoviePreferenceRequiresSameServerUserAndKnownInstance() {
    var candidate = file("a")
    candidate.memoryOwner = .init(key: "user1", instance: "server1")
    let preference = candidate.preference
    XCTAssertEqual(preference?.matches(candidate), true)
    candidate.memoryOwner = .init(key: "user2", instance: "server1")
    XCTAssertEqual(preference?.matches(candidate), false)
    candidate.memoryOwner = .init(key: "user1", instance: nil)
    XCTAssertEqual(preference?.matches(candidate), false)
    candidate.memoryOwner = .init(key: "user1", instance: "server2")
    XCTAssertEqual(preference?.matches(candidate), false)
    XCTAssertFalse(MovieFilePreference(file: candidate.id, owner: nil).matches(candidate))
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
    let first = MovieFilePreference(file: .init(server: "emby", itemID: "a"), owner: .init(key: "owner", instance: nil))
    let second = MovieFilePreference(file: .init(server: "nas", itemID: "b"), owner: .init(key: "other", instance: nil))

    XCTAssertFalse(memory.setPreferred(first, for: movie([:])), "没有外部编号认不出是哪部电影")
    XCTAssertTrue(memory.setPreferred(first, for: movie(["tmdb": "222", "imdb": "tt222"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["imdb": "TT222", "douban": "35"])), first, "豆瓣页也认得出同一部")
    XCTAssertNil(memory.preferredFile(for: movie(["tmdb": "333"])))

    XCTAssertTrue(memory.setPreferred(second, for: movie(["tmdb": "222"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["tmdb": "222"])), second, "每部电影只留最后设的一份")
    XCTAssertEqual(memory.preferredFile(for: movie(["imdb": "tt222"])), second, "稀疏详情应保留已确认的其他编号")

    let conflict = movie(["tmdb": "333", "imdb": "tt222"])
    XCTAssertNil(memory.preferredFile(for: conflict))
    XCTAssertTrue(memory.setPreferred(first, for: conflict))
    XCTAssertEqual(memory.preferredFile(for: movie(["tmdb": "222"])), second)
    XCTAssertNil(memory.preferredFile(for: movie(["imdb": "tt222"])), "有歧义的别名不能决定首选")
    XCTAssertTrue(memory.setPreferred(nil, for: conflict))
    XCTAssertEqual(memory.preferredFile(for: movie(["tmdb": "222"])), second)

    XCTAssertTrue(memory.setPreferred(first, for: movie(["tmdb": "333"])))
    XCTAssertTrue(memory.setPreferred(nil, for: movie(["tmdb": "222"])))
    XCTAssertNil(memory.preferredFile(for: movie(["tmdb": "222"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["tmdb": "333"])), first, "只取消这一部")

    func tmdb(_ imdb: String) -> LibraryItemExpectation {
      LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "444", "imdb": imdb], primarySource: "tmdb")
    }
    XCTAssertTrue(memory.setPreferred(first, for: tmdb("tt444")))
    XCTAssertEqual(memory.preferredFile(for: tmdb("tt445")), first)
    XCTAssertTrue(memory.setPreferred(second, for: tmdb("tt445")))
    XCTAssertNil(memory.preferredFile(for: movie(["imdb": "tt444"])))
    XCTAssertEqual(memory.preferredFile(for: movie(["imdb": "tt445"])), second)
  }
}
