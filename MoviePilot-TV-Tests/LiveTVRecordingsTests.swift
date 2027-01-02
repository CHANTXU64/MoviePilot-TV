import Foundation
import SwiftUI
import UIKit
import XCTest

@testable import MoviePilot_TV

/// 预约和录像列表：按下马上变，最后以服务器的列表为准。
@MainActor
final class LiveTVRecordingsTests: XCTestCase {
  nonisolated deinit {}

  @MainActor
  private final class FakeRecorder: LiveTVRecorder, LiveTVProvider {
    nonisolated deinit {}

    var recorder: (any LiveTVRecorder)? { self }
    func channels() async throws -> LiveTVPlaylist { LiveTVPlaylist(channels: [], guideURLs: []) }
    func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]? { nil }
    func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease { throw LiveTVSourceError.notFound }

    var items: [LiveTVRecording] = []
    var rules: [LiveTVSeriesRule] = []
    var failure: LiveTVSourceError?
    var rulesFailure: LiveTVSourceError?
    var rulesGate: SharedResult<Void>?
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
    func seriesRules() async throws -> [LiveTVSeriesRule] {
      if let rulesGate { try await rulesGate.wait().get() }
      if let rulesFailure { throw rulesFailure }
      return rules
    }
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

  private nonisolated static let start = Date().addingTimeInterval(3600)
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
    recordings.record(program, on: channel)
    XCTAssertTrue(recordings.isRecording(program, on: channel), "按下就变，不等服务器")
    recordings.record(program, on: channel)
    try await wait { !recorder.calls.isEmpty }
    recorder.release()
    try await wait { recordings.recording(of: program, on: channel) != nil }
    XCTAssertEqual(recorder.calls, ["record"], "还没有结果时再按一下不能又取消")

    try await wait { !recordings.isChanging(program, on: channel) }
    recordings.cancel(try XCTUnwrap(recordings.recording(of: program, on: channel)))
    XCTAssertFalse(recordings.isRecording(program, on: channel))
    try await wait { recorder.calls.last == "cancel new" }
    XCTAssertEqual(recordings.scheduled, [])
  }

  private var menu: [LiveTVRecordAction] {
    LiveTVRecordAction.actions(for: program, on: channel, recordings: recordings)
  }

  func testMenuNeverReversesOrStopsAnUnconfirmedRecording() async throws {
    await recordings.load()
    let add = menu
    XCTAssertEqual(add.map(\.title), ["录制", "录制整部剧"])
    let timer = Self.recording("one", .scheduled, program.title)
    recorder.items = [timer]
    recorder.rules = [LiveTVSeriesRule(id: "series", title: "狂飙", channelID: channel.id)]
    await recordings.load()
    let cancel = try XCTUnwrap(menu.first)
    XCTAssertEqual(cancel.title, "取消录制")
    for action in add { action.perform { _ in XCTFail("新增按钮不能变成停止") } }
    XCTAssertNotNil(recordings.changeError)
    recorder.items = [Self.recording("one", .recording, program.title)]
    await recordings.load()
    cancel.perform { _ in XCTFail("预约取消不能变成停录") }
    let stop = try XCTUnwrap(menu.first)
    var confirmation: LiveTVRecordingStop?
    stop.perform { confirmation = $0 }
    guard case .program(let target) = confirmation else { return XCTFail("正在录制必须确认") }
    XCTAssertEqual(target.id, timer.id)
    recorder.items = []
    await recordings.load()
    cancel.perform { _ in XCTFail() }
    recordings.cancel(target)
    await Task.yield()
    XCTAssertTrue(recorder.calls.isEmpty)
  }

  func testOverlappingBookingsCannotBeMistakenForNewOnes() async {
    recorder.items = ["a", "b"].map { Self.recording($0, .scheduled, program.title) }
    recorder.rules = ["x", "y"].map { LiveTVSeriesRule(id: $0, title: "狂飙", channelID: channel.id) }
    await recordings.load()
    XCTAssertTrue(recordings.isRecording(program, on: channel))
    XCTAssertTrue(recordings.isRecordingSeries(program, on: channel))
    XCTAssertEqual(menu.map(\.title), ["已预约", "已预约整部剧"])
    for action in menu { action.perform { _ in XCTFail() } }
    XCTAssertTrue(recorder.calls.isEmpty)
    XCTAssertEqual(recordings.scheduled.count, 2)
    XCTAssertEqual(recordings.rules.count, 2)
  }

  func testFailedRulesReadNeverPublishesHalfSnapshot() async {
    recorder.items = [Self.recording("old", .completed)]
    recorder.rules = [LiveTVSeriesRule(id: "rule", title: "狂飙", channelID: channel.id)]
    await recordings.load()
    recorder.items = [Self.recording("new", .completed)]
    recorder.rules = []
    recorder.rulesFailure = .unreachable
    await recordings.load()
    XCTAssertNotNil(recordings.loadError)
    XCTAssertEqual(recordings.library.map(\.id), ["old"])
    XCTAssertEqual(recordings.rules.map(\.id), ["rule"])
  }

  func testInvalidatedLoadCannotPublishSuccessOrFailure() async throws {
    for fails in [false, true] {
      let state = LiveTVRecordings(recorder: recorder)
      let gate = SharedResult<Void>()
      recorder.items = [Self.recording("late", .completed)]
      recorder.rulesGate = gate
      recorder.rulesFailure = fails ? .unreachable : nil
      let loading = Task { await state.load() }
      try await wait { gate.waiterCount == 1 }
      state.invalidate()
      gate.complete(with: .success(()))
      await loading.value
      XCTAssertFalse(state.hasLoaded)
      XCTAssertNil(state.loadError)
      XCTAssertTrue(state.library.isEmpty)
    }
  }

  func testSupersededReadDoesNotReportAnEarlierFailureAfterBooking() async throws {
    recorder.rulesFailure = .server("旧错误")
    await recordings.load()
    XCTAssertEqual(recordings.loadError, "旧错误")
    recorder.rulesFailure = nil
    let afterWrite = SharedResult<Void>()
    recorder.rulesGate = afterWrite
    recordings.record(program, on: channel)
    try await wait { afterWrite.waiterCount == 1 }
    let newer = SharedResult<Void>()
    recorder.rulesGate = newer
    let refresh = Task { await recordings.load() }
    try await wait { newer.waiterCount == 1 }
    afterWrite.complete(with: .success(()))
    try await wait { !recordings.isChanging(program, on: channel) }
    XCTAssertEqual(recordings.loadError, "旧错误", "较新的读取仍未结束")
    XCTAssertNil(recordings.changeError)
    XCTAssertTrue(recordings.isRecording(program, on: channel))
    newer.complete(with: .success(()))
    await refresh.value
    XCTAssertNil(recordings.loadError)
    XCTAssertNil(recordings.changeError)
    XCTAssertEqual(recordings.scheduled.map(\.id), ["new"])
  }

  func testRecordingPageKeepsFocusWhileStoppedFileIsBeingPrepared() async throws {
    let suite = "LiveTVStop-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = LiveTVStore(defaults: defaults, keychainService: suite, cacheURL: nil) { [recorder] _ in recorder }
    _ = try await store.connect(.emby(server: "家里"))
    let state = try XCTUnwrap(store.recordings)
    let active = Self.recording("active", .recording, "新闻")
    let other = Self.recording("other", .completed, "电影", start: Self.start.addingTimeInterval(-3600))
    recorder.items = [active, other]
    let api = APIService.isolatedTestingInstance()
    let page = LiveTVRecordingsView(store: store, isActive: true).environmentObject(api)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: page)
    window.makeKeyAndVisible()
    let gate = SharedResult<Void>()
    defer {
      if gate.result == nil { gate.complete(with: .failure(CancellationError())) }
      state.invalidate()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKeyAndVisible()
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    func list(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView { return scroll }
      for child in view.subviews { if let scroll = list(in: child) { return scroll } }
      return nil
    }
    func focusedRow() -> CGFloat? {
      guard let scroll = list(in: window), let item = focus.focusedItem,
        let frame = HorizontalFocusVisibility.frame(of: item, in: scroll),
        frame.width > 500, frame.height < 300 else { return nil }
      return frame.midY
    }
    try await wait { state.library.first?.id == active.id && focusedRow() != nil }
    let initialY = try XCTUnwrap(focusedRow())
    recorder.rulesGate = gate
    state.cancel(active)
    try await wait { gate.waiterCount == 1 }
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(gate.waiterCount, 1, "状态改变不应重发一次即时读取")
    XCTAssertEqual(state.library.first?.id, active.id)
    XCTAssertEqual(try XCTUnwrap(focusedRow()), initialY, accuracy: 5)
    recorder.items = [Self.recording("active", .completed, "新闻"), other]
    gate.complete(with: .success(()))
    try await wait { state.library.first?.status == .completed }
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(try XCTUnwrap(focusedRow()), initialY, accuracy: 5)
  }

  func testStopKeepsRowAcrossSlowAndFailedRefreshWithoutARecordingMark() async throws {
    let active = Self.recording("live", .recording, program.title)
    let other = Self.recording("other", .completed, start: Self.start.addingTimeInterval(-600))
    recorder.items = [active, other]
    await recordings.load()
    XCTAssertTrue(recordings.isRecording(program, on: channel))
    let gate = SharedResult<Void>()
    recorder.rulesGate = gate
    recordings.cancel(active)
    try await wait { gate.waiterCount == 1 }
    XCTAssertEqual(recordings.library.map(\.id), ["live", "other"])
    XCTAssertEqual(recordings.library.first?.status, .processing)
    XCTAssertFalse(recordings.isRecording(program, on: channel))
    gate.complete(with: .failure(LiveTVSourceError.unreachable))
    try await wait { recordings.changeError != nil }
    XCTAssertEqual(recordings.library.map(\.id), ["live", "other"])
    XCTAssertEqual(recordings.library.first?.status, .processing)
    recorder.rulesGate = nil
    recorder.items = [Self.recording("live", .completed, program.title), other]
    await recordings.load()
    XCTAssertEqual(recordings.library.map(\.id), ["live", "other"])
    XCTAssertEqual(recordings.library.first?.status, .completed)
    XCTAssertEqual(recorder.calls, ["cancel live"])
  }

  func testAcceptedWritesSurviveRefreshFailureUntilNextRead() async throws {
    let file = Self.recording("one", .completed)
    recorder.items = [file]
    await recordings.load()
    recorder.rulesFailure = .unreachable
    recordings.delete(file)
    try await wait { recordings.changeError != nil }
    XCTAssertTrue(recordings.library.isEmpty)
    recordings.changeError = nil
    recordings.record(program, on: channel)
    try await wait { recordings.changeError != nil && !recordings.isChanging(program, on: channel) }
    XCTAssertTrue(recordings.isRecording(program, on: channel))
    XCTAssertNil(recordings.recording(of: program, on: channel))
    recorder.rulesFailure = nil
    await recordings.load()
    XCTAssertEqual(recordings.recording(of: program, on: channel)?.id, "new")
    XCTAssertNil(recordings.loadError)
  }

  func testFailedChangeRevertsAndExplains() async throws {
    recorder.failure = .server("没有录制权限")
    recordings.record(program, on: channel)
    recordings.recordSeries(program, on: channel)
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
    recordings.recordSeries(program, on: channel)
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
    recordings.recordSeries(program, on: channel)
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
    recordings.record(program, on: channel)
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
