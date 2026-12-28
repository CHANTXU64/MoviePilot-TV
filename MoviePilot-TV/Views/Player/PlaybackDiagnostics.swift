import AetherEngine
import Foundation
import os

/// 一次 player.load 的诊断。内部重建可能有多轮起播，换条目、换线路则随 ActiveLoad 整份更换。
@MainActor
final class PlaybackDiagnostics {
  nonisolated deinit {}

  typealias Log = (Logger.Level, String) -> Void
  let context: SourceNetworkDiagnostics.Context
  private let log: Log
  private var started = ContinuousClock.now
  private var progress: StartupProgress?
  private var checkpoints: [String] = []
  private var presenting: ContinuousClock.Instant?
  private var stalls: PlaybackStalls? = .init()
  private var attachments: AttachmentReadState = .notApplicable
  private nonisolated let network = OSAllocatedUnfairLock(initialState: PlaybackSourceSummary())
  private var nativeFrameEvents = 0

  init(playbackID: UUID, log: @escaping Log) {
    let attempt = UUID()
    context = .init(playbackID: playbackID, attemptID: attempt)
    self.log = { level, message in
      log(level, "[Playback] [\(attempt.uuidString.prefix(8))] \(message)")
    }
  }

  private func elapsed(since start: ContinuousClock.Instant) -> Int64 {
    start.duration(to: .now).microseconds / 1_000
  }

  func record(_ next: StartupProgress?) {
    // 引擎失败清场时会先撤回进度，保留最后到达的检查点给失败日志。
    guard let next else { return }
    if let progress, progress.generation != next.generation {
      finishStartup("引擎重载")
      started = .now
      checkpoints.removeAll(keepingCapacity: true)
      presenting = nil
    }
    progress = next
    checkpoints.append("\(next.checkpoint)=\(elapsed(since: started))")
    if next.checkpoint == .presenting {
      finishStartup("呈现")
      presenting = .now
    }
  }

  private func finishStartup(_ result: String) {
    guard presenting == nil else { return }
    let stage = progress.map { "\($0.completed)/\($0.total) \($0.stage.rawValue)" } ?? "尚无进度"
    let times = checkpoints.isEmpty ? "" : "，各检查点累计 ms " + checkpoints.joined(separator: " ")
    let source = network.withLock { $0.finishInitialStartup() }
    flushNetworkLog()
    log(.info, "引擎起播 \(result) \(stage)，距载入 \(elapsed(since: started)) ms\(times)\(source)")
  }

  func finishLoad(_ result: String, at time: ContinuousClock.Instant = .now) {
    finishStartup(result)
    flushNetworkLog()
    stalls?.finish(at: time, log: log)
    stalls = nil
  }

  func record(_ event: SoftwarePathEscalationEvent) {
    let code = event.absorbedFailure.underlyingCode.map(String.init) ?? "无"
    let timing = event.duringStartup ? "起播中" : "播放中"
    log(.warning, "原生播放失败，尝试软件解码 \(timing) 位置 \(event.positionSeconds) s，错误码 \(code)")
  }

  func recordStall(_ stall: AetherPlayer.SourceStall?, at time: ContinuousClock.Instant = .now) {
    stalls?.record(stall, at: time, log: log)
  }

  func record(_ next: AttachmentReadState) {
    guard attachments != next else { return }
    attachments = next
    // pending 包含等首帧和等缓冲的时间，引擎没有单独发布附件请求的开始时刻。
    let timing = presenting.map { "首帧后 \(elapsed(since: $0)) ms" } ?? "首帧前，距载入 \(elapsed(since: started)) ms"
    switch next {
    case .finished(let fonts, let bytes):
      log(.info, "字体附件读取完成 \(fonts) 个，字体共 \(bytes) 字节，\(timing)")
    case .failed:
      log(.warning, "字体附件读取失败，\(timing)")
    case .pending, .notApplicable:
      break
    }
  }

  /// 每次载入只摘取前六条停顿或恢复的数值，不转存原文、会话标识或每五秒的采样。
  func recordNativeFrame(_ line: String) {
    guard nativeFrameEvents < 6, stalls != nil else { return }
    let isGap = line.hasPrefix("[NativeVideoFrames] event=gap ")
    guard isGap || line.hasPrefix("[NativeVideoFrames] event=resumed ") else { return }
    let fields = line.split(separator: " ")
    func number(_ prefix: String) -> Double? {
      guard let field = fields.first(where: { $0.hasPrefix(prefix) }),
        let value = Double(field.dropFirst(prefix.count)), value.isFinite, value >= 0 else { return nil }
      return value
    }
    guard let clock = number("clock="), let age = number("age=") else { return }
    nativeFrameEvents += 1
    let event = isGap ? "停顿" : "恢复"
    log(isGap ? .warning : .info, "原生解码帧输出\(event)，播放位置 \(clock) s，帧间隔 \(age) s")
  }

  /// 解封装失败时，引擎可能只保留 FFmpeg 错误。已有响应或重定向就不能据此判定源站不可达。
  func initialConnectionError(for failure: PlaybackFailure) -> Int? {
    network.withLock { summary in
      guard !summary.reachedServer else { return nil }
      let code = failure.underlyingDomain == NSURLErrorDomain ? failure.underlyingCode : nil
      // 引擎把无响应就结束的主请求统一报为无法连接，实际错误也可能是传输中断。
      if failure.kind == PlaybackErrorKind.sourceOpenFailed.rawValue,
        code == nil || code == NSURLErrorCannotConnectToHost {
        return summary.initialReadError ?? code
      }
      return code
    }
  }

  /// 在请求回调内完成计数，起播结束不必等待主队列或尚未送达的连接耗时。
  /// 只有通过限流的明细才排队，写日志时不持有读取器或汇总的锁。
  nonisolated func record(_ sample: PlaybackSourceSample) {
    guard sample.context == context else { return }
    let schedule = network.withLock { summary in
      let wasEmpty = summary.pending.isEmpty
      summary.record(sample)
      return wasEmpty && !summary.pending.isEmpty
    }
    if schedule { DispatchQueue.main.async { self.flushNetworkLog() } }
  }

  private func flushNetworkLog() {
    let lines = network.withLock { summary in
      defer { summary.pending.removeAll() }
      return summary.pending
    }
    for (level, message) in lines { log(level, message) }
  }
}

/// 一次中断从主播放读源开始重连算到退出中断状态。同一轮内重试、耗尽再重试都只记一次。
private struct PlaybackStalls {
  private static let detailLimit = 3
  private var current: (start: ContinuousClock.Instant, exhausted: Bool)?
  private var count = 0
  private var total: Duration = .zero
  private var longest: Duration = .zero

  mutating func record(_ stall: AetherPlayer.SourceStall?, at time: ContinuousClock.Instant, log: PlaybackDiagnostics.Log) {
    guard let stall else {
      close(at: time, endingLoad: false, log: log)
      return
    }
    if current == nil {
      count += 1
      current = (time, false)
      if count <= Self.detailLimit, stall == .reconnecting { log(.warning, "片源中断，正在重连") }
    }
    if count <= Self.detailLimit, stall == .exhausted, current?.exhausted == false {
      current?.exhausted = true
      log(.warning, "片源仍中断，读取器已用尽重试次数")
    }
  }

  mutating func finish(at time: ContinuousClock.Instant, log: PlaybackDiagnostics.Log) {
    close(at: time, endingLoad: true, log: log)
    guard count > Self.detailLimit else { return }
    log(.warning, "片源中断共 \(count) 次，累计 \(total.microseconds / 1_000) ms，最长 \(longest.microseconds / 1_000) ms")
  }

  private mutating func close(at time: ContinuousClock.Instant, endingLoad: Bool, log: PlaybackDiagnostics.Log) {
    guard let current else { return }
    self.current = nil
    let duration = current.start.duration(to: time)
    total += duration
    longest = max(longest, duration)
    guard count <= Self.detailLimit else { return }
    // loading、error 或结束同样会离开 stalled，不能据此宣称已恢复。
    let reason = endingLoad ? "载入结束时片源仍中断" : "退出片源中断状态"
    log(.info, "\(reason)，持续 \(duration.microseconds / 1_000) ms")
  }
}

/// 网络回调来自不同线程。跨到播放器之前丢掉原始和重定向 URL，只保留本地关联键与计量值。
nonisolated struct PlaybackSourceSample: Sendable {
  static let protectedRead = SourceNetworkDiagnostics.Role(rawValue: "ProtectedRead")
  static let protectedSideRead = SourceNetworkDiagnostics.Role(rawValue: "ProtectedSideRead")

  let context: SourceNetworkDiagnostics.Context
  let requestID: UUID
  let role: SourceNetworkDiagnostics.Role
  let phase: SourceNetworkDiagnostics.Phase
  let elapsed: Int
  var status: Int?
  var errorCode: Int?
  var bytes: Int64 = 0
  var dns: Int?
  var connect: Int?
  var tls: Int?
  var response: Int?
  var reused: Bool?
}

nonisolated extension PlaybackSourceSample {
  init?(_ event: SourceNetworkDiagnostics.Event) {
    guard let context = event.context else { return nil }
    // 正常读完或换 Range 取消已有响应的请求都很频繁。未收到响应就取消要保留，首字节超时也走这条路。
    if event.phase == .completed,
      event.urlErrorCode == nil || (event.urlErrorCode == NSURLErrorCancelled && event.status != nil) {
      return nil
    }
    self.init(
      context: context, requestID: event.requestID, role: event.role, phase: event.phase,
      elapsed: event.elapsedMilliseconds, status: event.status, errorCode: event.urlErrorCode, bytes: event.bytes,
      dns: event.dnsMilliseconds, connect: event.connectMilliseconds, tls: event.tlsMilliseconds,
      response: event.responseMilliseconds, reused: event.reusedConnection)
  }

  fileprivate var label: String {
    let name: String
    switch role {
    case .persistentRead, .chunkFetch, .streaming, .probe, .tailPrefetch, .hlsPlaylist, .hlsSegment, .hlsKey, .boundedBody,
      Self.protectedRead, Self.protectedSideRead:
      name = role.rawValue
    default:
      name = "其他"
    }
    return "\(name) #\(requestID.uuidString.prefix(8)) HTTP \(status.map(String.init) ?? "无响应")"
  }
}

private nonisolated struct PlaybackSourceSummary: Sendable {
  var pending: [(Logger.Level, String)] = []
  // 内部重载沿用同一个请求上下文，只有首次起播能确定回调归属。明细配额贯穿整次载入。
  private var duringInitialStartup = true
  private var first: PlaybackSourceSample?
  private var responses = 0
  private var redirects = 0
  var reachedServer: Bool { responses > 0 || redirects > 0 }
  private(set) var initialReadError: Int?
  private var longest = 0
  private var warnings = 0
  private var metrics = 0

  mutating func finishInitialStartup() -> String {
    guard duringInitialStartup else { return "" }
    duringInitialStartup = false
    guard responses + redirects + warnings > 0 else { return "" }
    let initial = first.map { "，首次响应 \($0.label) \($0.elapsed) ms" } ?? ""
    let slowest = responses > 1 ? "，最慢响应 \(longest) ms" : ""
    return "，片源响应 \(responses) 次，重定向 \(redirects) 次\(initial)\(slowest)"
  }

  mutating func record(_ sample: PlaybackSourceSample) {
    // 采样首次响应、未获响应和慢请求的连接明细。长连接的 metrics 可能在首帧后很久才发出。
    let slowMilliseconds = 2_000
    let reason: String
    switch sample.phase {
    case .redirect:
      if duringInitialStartup { redirects += 1 }
      return
    case .response:
      if duringInitialStartup {
        if first == nil { first = sample }
        responses += 1
        longest = max(longest, sample.elapsed)
      }
      if (sample.status ?? 0) >= 400 { reason = "响应异常" }
      else if sample.elapsed >= slowMilliseconds { reason = "响应较慢" }
      else { return }
    case .metrics:
      guard metrics < 4, sample.requestID == first?.requestID || (sample.status ?? 0) >= 400 || sample.status == nil
        || (sample.response ?? 0) >= slowMilliseconds else { return }
      metrics += 1
      func value(_ ms: Int?) -> String { ms.map(String.init) ?? "-" }
      pending.append((.info, "片源网络 \(sample.label) 耗时 ms DNS=\(value(sample.dns)) 建连=\(value(sample.connect))"
        + " TLS=\(value(sample.tls)) 请求至响应=\(value(sample.response)) 复用=\(sample.reused.map(String.init) ?? "-")"))
      return
    case .completed:
      if duringInitialStartup, sample.role == .persistentRead, sample.status == nil,
        let code = sample.errorCode, code != NSURLErrorCancelled {
        initialReadError = code
      }
      reason = "请求结束"
    case .bodyLimitExceeded:
      reason = "响应超限"
    case .abandoned:
      reason = "放弃读取"
    default:
      return
    }
    guard warnings < 8 else { return }
    warnings += 1
    let error = sample.errorCode.map { " URL错误码 \($0)" } ?? ""
    let timing = duringInitialStartup ? "起播中 " : ""
    pending.append((.warning, "片源网络 \(timing)\(reason) \(sample.label) \(sample.elapsed) ms，已收 \(sample.bytes) 字节\(error)"))
  }
}
