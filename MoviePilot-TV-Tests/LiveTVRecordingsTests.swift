import Foundation
import XCTest

@testable import MoviePilot_TV

/// 预约和录像列表：按下马上变，最后以服务器的列表为准。
@MainActor
final class LiveTVRecordingsTests: XCTestCase {
  nonisolated deinit {}

  @MainActor
  private final class FakeRecorder: LiveTVRecorder {
    nonisolated deinit {}

    var items: [LiveTVRecording] = []
    var rules: [LiveTVSeriesRule] = []
    var failure: LiveTVSourceError?
    private(set) var calls: [String] = []
    /// 改动停在半路，等测试放行。
    var holdsChanges = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func release() {
      holdsChanges = false
      waiting.forEach { $0.resume() }
      waiting = []
    }

    private func change(_ call: String, _ apply: () -> Void) async throws {
      calls.append(call)
      if holdsChanges { await withCheckedContinuation { waiting.append($0) } }
      if let failure { throw failure }
      apply()
    }

    func recordings() async throws -> [LiveTVRecording] { items }
    func seriesRules() async throws -> [LiveTVSeriesRule] { rules }
    func record(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
      try await change("record") {
        items.append(LiveTVRecordingsTests.recording("new", .scheduled, program.title, start: program.start, end: program.end))
      }
    }
    func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
      try await change("recordSeries") {
        rules.append(LiveTVSeriesRule(id: "rule", title: LiveTVSeriesTitle.name(in: program.title), channelID: channel.id))
      }
    }
    func open(_ recording: LiveTVRecording) async throws -> LiveTVFile { throw LiveTVSourceError.notFound }
    func cancel(_ recording: LiveTVRecording) async throws {
      try await change("cancel \(recording.id)") { items.removeAll { $0.id == recording.id } }
    }
    func delete(_ recording: LiveTVRecording) async throws {
      try await change("delete \(recording.id)") { items.removeAll { $0.id == recording.id } }
    }
    func cancelSeries(_ rule: LiveTVSeriesRule) async throws {
      try await change("cancelSeries \(rule.id)") { rules.removeAll { $0.id == rule.id } }
    }
  }

  private nonisolated static let start = Date(timeIntervalSince1970: 1_800_000_000)
  private let recorder = FakeRecorder()
  private lazy var recordings = LiveTVRecordings(recorder: recorder)
  private let channel = LiveTVChannel(
    id: "1", name: "央视", groups: [], logo: nil, guideID: nil, guideName: nil, streams: [])
  private let program = LiveTVProgram(
    title: "狂飙(9)", subtitle: nil, overview: nil, category: nil, start: start, end: start.addingTimeInterval(2400))

  fileprivate nonisolated static func recording(
    _ id: String, _ status: LiveTVRecording.Status, _ title: String = "节目", start: Date = start, end: Date? = nil
  ) -> LiveTVRecording {
    LiveTVRecording(
      id: id, status: status, title: title, subtitle: nil, overview: nil, channelID: "1", channelName: nil,
      start: start, end: end ?? start.addingTimeInterval(2400))
  }

  private func wait(_ message: String = "", until condition: () -> Bool) async throws {
    for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(condition(), message)
  }

  func testRecordTogglesImmediatelyAndFollowsServer() async throws {
    recorder.holdsChanges = true
    recordings.toggle(program, on: channel)
    XCTAssertTrue(recordings.isRecording(program, on: channel), "按下就变，不等服务器")
    recordings.toggle(program, on: channel)
    try await wait { !recorder.calls.isEmpty }
    recorder.release()
    try await wait { recordings.recording(of: program, on: channel) != nil }
    XCTAssertEqual(recorder.calls, ["record"], "还没有结果时再按一下不能又取消")

    try await wait {
      recordings.toggle(program, on: channel)
      return !recordings.isRecording(program, on: channel)
    }
    try await wait { recorder.calls.last == "cancel new" }
    XCTAssertEqual(recordings.scheduled, [])
  }

  func testFailedChangeRevertsAndExplains() async throws {
    recorder.failure = .server("没有录制权限")
    recordings.toggle(program, on: channel)
    recordings.toggleSeries(program, on: channel)
    XCTAssertTrue(recordings.isRecordingSeries(program, on: channel))
    try await wait { !recordings.isRecording(program, on: channel) && !recordings.isRecordingSeries(program, on: channel) }
    XCTAssertEqual(recordings.changeError, "没有录制权限")

    recorder.items = [Self.recording("a", .completed)]
    await recordings.load()
    recordings.delete(recordings.library[0])
    XCTAssertEqual(recordings.library, [], "先从列表里拿掉")
    try await wait("没删掉要放回来") { recordings.library.map(\.id) == ["a"] }
  }

  func testSeriesRuleCoversOtherEpisodesOnItsChannel() async throws {
    recordings.toggleSeries(program, on: channel)
    try await wait { recordings.rules.map(\.title) == ["狂飙"] }
    func episode(_ title: String) -> LiveTVProgram {
      LiveTVProgram(
        title: title, subtitle: nil, overview: nil, category: nil, start: Self.start.addingTimeInterval(86400),
        end: Self.start.addingTimeInterval(88800))
    }
    XCTAssertTrue(recordings.isRecordingSeries(episode("黄金剧场:狂飙(10)"), on: channel))
    XCTAssertFalse(recordings.isRecordingSeries(episode("新闻联播"), on: channel))
    XCTAssertTrue(LiveTVSeriesTitle.isEpisode(episode("狂飙(10)")))
    XCTAssertFalse(LiveTVSeriesTitle.isEpisode(episode("新闻联播")), "不是剧集就不给「录制整部剧」")

    recorder.holdsChanges = true
    recordings.cancel(recordings.rules[0])
    XCTAssertTrue(recordings.isChangingSeries(program, on: channel))
    recordings.toggleSeries(program, on: channel)
    XCTAssertEqual(recordings.rules, [])
    recorder.release()
    try await wait { recorder.calls.last == "cancelSeries rule" }
    XCTAssertEqual(recorder.calls, ["recordSeries", "cancelSeries rule"])
  }

  func testStopCoalescesAndCannotCreateNewTimerAfterExternalStop() async throws {
    recorder.items = [Self.recording("a", .recording)]
    await recordings.load()
    let active = try XCTUnwrap(recordings.library.first)
    recorder.holdsChanges = true
    recordings.cancel(active)
    recordings.cancel(active)
    try await wait { recorder.calls.count == 1 }
    recorder.release()
    try await wait { recordings.library.isEmpty }
    recordings.cancel(active)
    await Task.yield()
    XCTAssertEqual(recorder.calls, ["cancel a"])
  }

  func testOldSourceDoesNotStartQueuedWrites() async throws {
    recordings.toggle(program, on: channel)
    recordings.invalidate()
    for _ in 0..<6 { await Task.yield() }
    XCTAssertTrue(recorder.calls.isEmpty)
  }

  func testRuleWithoutChannelIsNotASingleChannelRule() async {
    recorder.rules = [LiveTVSeriesRule(id: "all", title: "狂飙", channelID: nil)]
    await recordings.load()
    XCTAssertFalse(recordings.isRecordingSeries(program, on: channel))
  }

  func testListsAreGroupedAndSorted() async throws {
    func at(_ hours: Double) -> Date { Self.start.addingTimeInterval(hours * 3600) }
    recorder.items = [
      Self.recording("旧", .completed, start: at(-48)), Self.recording("后天", .scheduled, start: at(48)),
      Self.recording("在录", .recording, start: at(-60)), Self.recording("昨天", .failed, start: at(-24)),
      Self.recording("明天", .scheduled, start: at(24)),
    ]
    XCTAssertFalse(recordings.hasLoaded)
    await recordings.load()
    XCTAssertEqual(recordings.library.map(\.id), ["在录", "昨天", "旧"])
    XCTAssertEqual(recordings.scheduled.map(\.id), ["明天", "后天"])

    // 停止后录下的部分还在，不从列表里拿掉。
    recorder.holdsChanges = true
    recordings.cancel(recordings.library[0])
    XCTAssertEqual(recordings.library.map(\.id), ["在录", "昨天", "旧"])
    try await wait { recorder.calls == ["cancel 在录"] }
    recorder.release()
    try await wait { recordings.library.count == 2 }
  }
}
