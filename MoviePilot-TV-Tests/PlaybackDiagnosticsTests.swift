import AetherEngine
import Combine
import XCTest

@testable import MoviePilot_TV

@MainActor
final class PlaybackDiagnosticsTests: XCTestCase {
  private func payload() throws -> PlaybackPayload {
    let url = try XCTUnwrap(URL(string: "https://media.example/movie.mkv?api_key=secret"))
    return PlaybackPayload(media: .url(url))
  }

  func testNativeFrameDetailsAreBoundedNumericAndIgnorePeriodicSamples() {
    var lines: [String] = []
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
    func event(_ name: String, age: String = "0.450") -> String {
      "[NativeVideoFrames] event=\(name) sid=secret clock=41.830 frame=40.000 age=\(age) kind=decoded_output"
    }
    for name in ["attached", "sample", "observer_delay", "unavailable"] {
      diagnostics.recordNativeFrame(event(name))
    }
    for age in ["secret", "nan", "-1", "inf"] {
      diagnostics.recordNativeFrame(event("gap", age: age))
    }
    XCTAssertTrue(lines.isEmpty)
    for _ in 0..<100 {
      diagnostics.recordNativeFrame(event("gap"))
      diagnostics.recordNativeFrame(event("resumed"))
    }
    XCTAssertEqual(lines.count, 6)
    XCTAssertEqual(lines.filter { $0.contains("停顿") }.count, 3)
    XCTAssertEqual(lines.filter { $0.contains("恢复") }.count, 3)
    XCTAssertTrue(lines.allSatisfy { $0.contains("41.83 s") && $0.contains("0.45 s") && !$0.contains("secret") })
  }

  func testFailureKeepsLastCheckpointAfterEngineClearsProgress() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals) { _ in
      signals.startupProgress = .init(generation: 3, checkpoint: .dispatched)
      signals.startupProgress = .init(generation: 3, checkpoint: .containerOpened)
      signals.startupProgress = nil
      throw URLError(.timedOut)
    }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    player.load(try payload(), startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    player.stop()
    XCTAssertEqual(lines.count, 1)
    let line = try XCTUnwrap(lines.first)
    XCTAssertTrue(line.contains("起播 失败 2/8 analyzingStreams"), line)
    XCTAssertTrue(line.contains("containerOpened="))
    XCTAssertFalse(line.contains("sourceOpened="), "没有上报的阶段不能补造耗时")
  }

  func testEngineEventsAreDiagnosticOnlyAndStopWithLoad() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals) { _ in }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    player.load(try payload(), startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    signals.startupProgress = .init(generation: 1, checkpoint: .containerOpened)
    XCTAssertEqual(player.startupMessage, "正在分析音视频流")
    signals.attachmentReadState = .pending
    signals.softwarePathEscalations.send(.init(
      absorbedFailure: .init(kind: .nativeItemFailed, message: "secret", underlyingDomain: "secret", underlyingCode: -19602),
      positionSeconds: 42, duringStartup: true))
    signals.finishReading(chapters: [])
    signals.hasFirstFrame = true
    signals.startupProgress = .init(generation: 1, checkpoint: .presenting)
    signals.attachmentReadState = .finished(fonts: 3, bytes: 1234)
    signals.attachmentReadState = .finished(fonts: 3, bytes: 1234)
    signals.playbackPhase = .rebuffering
    signals.playbackPhase = .stalled(reconnecting: true)
    signals.playbackPhase = .stalled(reconnecting: true)
    signals.playbackPhase = .stalled(reconnecting: false)
    signals.playbackPhase = .error("secret")
    XCTAssertEqual(player.status, .playing)
    XCTAssertEqual(lines.count, 6, "\(lines)")
    XCTAssertTrue(lines.contains { $0.contains("尝试软件解码 起播中") && $0.contains("-19602") })
    XCTAssertTrue(lines.contains { $0.contains("起播 呈现") && $0.contains("presenting=") })
    XCTAssertTrue(lines.contains { $0.contains("3 个") && $0.contains("1234 字节") && $0.contains("首帧后") })
    XCTAssertTrue(lines.contains { $0.contains("正在重连") })
    XCTAssertTrue(lines.contains { $0.contains("用尽重试") })
    XCTAssertTrue(lines.contains { $0.contains("退出片源中断状态") })
    XCTAssertFalse(lines.joined().contains("secret"))
    player.stop()
    signals.playbackPhase = .stalled(reconnecting: true)
    signals.attachmentReadState = .failed
    XCTAssertEqual(lines.count, 6)
  }

  func testRepeatedStallsShareDetailLimitAcrossReloadAndFlushOnceAtHandover() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals) { _ in }
    defer { player.stop() }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    let media = try payload()
    player.load(media, startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    signals.startupProgress = .init(generation: 1, checkpoint: .presenting)
    for index in 1...100 {
      if index == 51 { signals.startupProgress = .init(generation: 2, checkpoint: .presenting) }
      for _ in 0..<3 {
        signals.playbackPhase = .stalled(reconnecting: true)
        signals.playbackPhase = .stalled(reconnecting: false)
      }
      if index != 100 { signals.playbackPhase = .playing }
    }
    player.handOverForItemReplacement()
    player.stop()
    XCTAssertEqual(lines.filter { $0.contains("正在重连") }.count, 3)
    XCTAssertEqual(lines.filter { $0.contains("用尽重试") }.count, 3)
    XCTAssertEqual(lines.filter { $0.contains("退出片源中断") }.count, 3)
    XCTAssertEqual(lines.count, 12, "两次起播、三轮明细和一条汇总")
    let summary = try XCTUnwrap(lines.last)
    XCTAssertTrue(summary.contains("片源中断共 100 次"), summary)
    XCTAssertTrue(summary.contains("累计") && summary.contains("最长"))

    player.load(media, startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    signals.playbackPhase = .stalled(reconnecting: true)
    XCTAssertTrue(lines.last?.contains("正在重连") == true, "新条目重新记录明细")
  }

  func testStallSummaryIncludesTheUnfinishedOutageAndExcludesHealthyTime() {
    var lines: [String] = []
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
    diagnostics.record(StartupProgress(generation: 1, checkpoint: .presenting))
    let start = ContinuousClock.now
    for index in 0..<3 {
      let time = start.advanced(by: .seconds(index))
      diagnostics.recordStall(.reconnecting, at: time)
      diagnostics.recordStall(.exhausted, at: time.advanced(by: .milliseconds(100)))
      diagnostics.recordStall(nil, at: time.advanced(by: .milliseconds(250)))
    }
    diagnostics.recordStall(.reconnecting, at: start.advanced(by: .seconds(3)))
    diagnostics.finishLoad("失败", at: start.advanced(by: .seconds(5)))
    XCTAssertTrue(lines.last?.contains("片源中断共 4 次，累计 2750 ms，最长 2000 ms") == true)
  }

  private func waitForNetworkLog() async {
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
  }

  func testPresentedLoadFlushesPendingNetworkLogBeforeStallSummary() async {
    var lines: [String] = []
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
    diagnostics.record(StartupProgress(generation: 1, checkpoint: .presenting))
    for _ in 0..<4 {
      diagnostics.recordStall(.reconnecting)
      diagnostics.recordStall(nil)
    }
    diagnostics.record(.init(context: diagnostics.context, requestID: UUID(), role: .persistentRead,
      phase: .response, elapsed: 10, status: 503))
    diagnostics.finishLoad("中止")
    XCTAssertTrue(lines.dropLast().last?.contains("HTTP 503") == true)
    XCTAssertTrue(lines.last?.contains("片源中断共 4 次") == true)
    await waitForNetworkLog()
    XCTAssertEqual(lines.filter { $0.contains("HTTP 503") }.count, 1)
  }

  func testFailedLoadKeepsLateNetworkDetailsWithinOriginalBudget() async throws {
    var lines: [String] = []
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
    let context = diagnostics.context
    let id = UUID()
    diagnostics.record(.init(context: context, requestID: id, role: .persistentRead, phase: .redirect,
      elapsed: 5, status: 302))
    diagnostics.record(.init(context: context, requestID: id, role: .persistentRead, phase: .response,
      elapsed: 10, status: 403))
    diagnostics.finishLoad("失败")
    XCTAssertTrue(lines.contains { $0.contains("起播 失败") && $0.contains("片源响应 1 次，重定向 1 次") })
    XCTAssertEqual(lines.filter { $0.contains("响应异常") }.count, 1)
    for _ in 0..<20 {
      diagnostics.record(.init(context: context, requestID: id, role: .persistentRead, phase: .metrics,
        elapsed: 20, status: 403, response: 8))
      diagnostics.record(.init(context: context, requestID: UUID(), role: .probe, phase: .completed,
        elapsed: 10000, errorCode: NSURLErrorTimedOut))
    }
    await waitForNetworkLog()
    XCTAssertEqual(lines.filter { $0.contains("起播 失败") }.count, 1)
    XCTAssertEqual(lines.filter { $0.contains("请求至响应=8") }.count, 4)
    XCTAssertEqual(lines.filter { $0.contains("-1001") && !$0.contains("起播中") }.count, 7)
  }

  func testNetworkLimitsAndLateRepliesBelongToLoadNotInternalReload() async throws {
    let signals = EngineSignalsStandIn()
    var context: SourceNetworkDiagnostics.Context?
    let player = AetherPlayer(signalsForTesting: signals.signals) { context = $0.sourceDiagnosticsContext }
    defer { player.stop() }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    player.load(try payload(), startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    let attempt = try XCTUnwrap(context)
    let oldRequest = UUID()
    signals.startupProgress = .init(generation: 1, checkpoint: .dispatched)
    player.recordSource(.init(context: attempt, requestID: oldRequest, role: .persistentRead, phase: .redirect,
      elapsed: 12, status: 302))
    func slowResponse(_ id: UUID) {
      player.recordSource(.init(context: attempt, requestID: id, role: .persistentRead, phase: .response,
        elapsed: 3200, status: 206))
      player.recordSource(.init(context: attempt, requestID: id, role: .persistentRead, phase: .metrics,
        elapsed: 4800, status: 206, response: 3100))
    }
    slowResponse(UUID())
    signals.startupProgress = .init(generation: 1, checkpoint: .presenting)
    XCTAssertTrue(lines.last?.contains("片源响应 1 次") == true)
    signals.startupProgress = .init(generation: 2, checkpoint: .dispatched)
    slowResponse(oldRequest)
    await waitForNetworkLog()
    let late = try XCTUnwrap(lines.first { $0.contains(oldRequest.uuidString.prefix(8)) })
    XCTAssertFalse(late.contains("起播中") || late.contains("呈现后"), late)
    for _ in 0..<20 { slowResponse(UUID()) }
    signals.startupProgress = .init(generation: 2, checkpoint: .presenting)
    XCTAssertFalse(lines.last?.contains("片源响应") == true)
    XCTAssertEqual(lines.filter { $0.contains("响应较慢") }.count, 8)
    XCTAssertEqual(lines.filter { $0.contains("请求至响应") }.count, 4)
  }

  func testSTRMIndependentProbeTimeoutPreservesFirstByteDefault() throws {
    var request = try payload()
    let defaults = AetherPlayer.makeLoadOptions(payload: request, preferences: .init(), matchContentEnabled: false)
    request.sizeProbeTimeout = 2
    let options = AetherPlayer.makeLoadOptions(payload: request, preferences: .init(), matchContentEnabled: false)
    XCTAssertEqual(options.sourceOpenPolicy.firstByteTimeout, defaults.sourceOpenPolicy.firstByteTimeout)
    XCTAssertEqual(options.sourceOpenPolicy.sizeProbeTimeout, 2)
  }

  func testSTRMReadErrorTakesPrecedenceOverSyntheticConnectionFailure() {
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, _ in }
    let wrapped = PlaybackFailure(kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain,
      underlyingCode: NSURLErrorCannotConnectToHost, message: "")
    XCTAssertEqual(diagnostics.initialConnectionError(for: wrapped), NSURLErrorCannotConnectToHost)
    for _ in 0..<2 {
      diagnostics.record(.init(context: diagnostics.context, requestID: UUID(), role: .persistentRead,
        phase: .completed, elapsed: 100, errorCode: NSURLErrorNetworkConnectionLost))
    }
    diagnostics.finishLoad("失败")
    XCTAssertEqual(diagnostics.initialConnectionError(for: wrapped), NSURLErrorNetworkConnectionLost)
    let timeout = PlaybackFailure(kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain,
      underlyingCode: NSURLErrorTimedOut, message: "")
    XCTAssertEqual(diagnostics.initialConnectionError(for: timeout), NSURLErrorTimedOut)
  }

  func testDirectSTRMConnectEvidenceIgnoresPrefetchAndRedirects() {
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, _ in }
    let failure = PlaybackFailure(kind: "sourceOpenFailed", message: "")
    let request = UUID()
    diagnostics.record(.init(context: diagnostics.context, requestID: UUID(), role: .tailPrefetch,
      phase: .completed, elapsed: 40, errorCode: NSURLErrorCannotFindHost))
    XCTAssertNil(diagnostics.initialConnectionError(for: failure))
    diagnostics.record(.init(context: diagnostics.context, requestID: request, role: .persistentRead,
      phase: .completed, elapsed: 50, errorCode: NSURLErrorCannotFindHost))
    XCTAssertEqual(diagnostics.initialConnectionError(for: failure), NSURLErrorCannotFindHost)
    diagnostics.record(.init(context: diagnostics.context, requestID: UUID(), role: .persistentRead,
      phase: .redirect, elapsed: 60, status: 302))
    XCTAssertNil(diagnostics.initialConnectionError(for: failure))
    XCTAssertNil(diagnostics.initialConnectionError(for: .init(
      kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: NSURLErrorCannotFindHost, message: "")))
  }

  func testNetworkTimingFollowsAttemptAcrossRetryAndRejectsLateEvents() async throws {
    let signals = EngineSignalsStandIn()
    var contexts: [SourceNetworkDiagnostics.Context] = []
    let player = AetherPlayer(signalsForTesting: signals.signals) { options in
      contexts.append(try XCTUnwrap(options.sourceDiagnosticsContext))
      XCTAssertFalse(options.generatesBackgroundScrubPreviews)
    }
    defer { player.stop() }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    let payload = try payload()
    player.load(payload, startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    let old = try XCTUnwrap(contexts.first)
    player.retryRoute(payload)
    signals.attachmentReadState = .failed
    try await signals.waitUntilEngineTakesOver(player)
    let current = try XCTUnwrap(contexts.last)
    XCTAssertEqual(current.playbackID, old.playbackID)
    XCTAssertNotEqual(current.attemptID, old.attemptID)
    player.recordSource(.init(context: old, requestID: UUID(), role: .probe, phase: .response, elapsed: 9999, status: 503))
    player.recordSource(.init(context: current, requestID: UUID(), role: .persistentRead, phase: .completed,
      elapsed: 10000, errorCode: NSURLErrorCancelled))
    let request = UUID()
    player.recordSource(.init(context: current, requestID: request, role: .persistentRead, phase: .redirect, elapsed: 30, status: 302))
    player.recordSource(.init(context: current, requestID: request, role: .persistentRead, phase: .response, elapsed: 5083, status: 206))
    signals.startupProgress = .init(generation: 2, checkpoint: .presenting)
    player.recordSource(.init(context: current, requestID: request, role: .persistentRead, phase: .metrics,
      elapsed: 25000, status: 206, dns: 3, connect: 50, tls: 20, response: 5000, reused: false))
    await waitForNetworkLog()
    XCTAssertFalse(lines.joined().contains("503"))
    XCTAssertFalse(lines.joined().contains("附件"))
    XCTAssertTrue(lines.contains { $0.contains("无响应") && $0.contains("10000 ms") && $0.contains("-999") })
    XCTAssertTrue(lines.contains { $0.contains("响应 1 次") && $0.contains("重定向 1 次") && $0.contains("206 5083 ms") })
    XCTAssertTrue(lines.contains { $0.contains("DNS=3 建连=50 TLS=20 请求至响应=5000") })
  }

  func testInternalReloadStartsANewTimelineAndLimitsNoisyNetworkEvents() async throws {
    let signals = EngineSignalsStandIn()
    var context: SourceNetworkDiagnostics.Context?
    let player = AetherPlayer(signalsForTesting: signals.signals) { context = $0.sourceDiagnosticsContext }
    defer { player.stop() }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    player.load(try payload(), startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    let attempt = try XCTUnwrap(context)
    signals.startupProgress = .init(generation: 1, checkpoint: .streamsProbed)
    for _ in 0..<100 {
      player.recordSource(.init(context: attempt, requestID: UUID(), role: .init(rawValue: "secret"),
        phase: .response, elapsed: 10, status: 503))
    }
    signals.startupProgress = .init(generation: 1, checkpoint: .presenting)
    XCTAssertTrue(lines.contains { $0.contains("片源响应 100 次") })
    XCTAssertFalse(lines.joined().contains("secret"))
    XCTAssertLessThan(lines.count, 20, "重复失败不能逐个占用日志")
    signals.startupProgress = nil
    signals.startupProgress = .init(generation: 2, checkpoint: .dispatched)
    signals.attachmentReadState = .pending
    signals.attachmentReadState = .failed
    XCTAssertTrue(lines.last?.contains("附件读取失败，首帧前") == true)
    signals.startupProgress = .init(generation: 2, checkpoint: .presenting)
    let second = try XCTUnwrap(lines.last)
    XCTAssertTrue(second.contains("dispatched="))
    XCTAssertFalse(second.contains("streamsProbed="))
    XCTAssertFalse(second.contains("片源响应"))
  }
}
