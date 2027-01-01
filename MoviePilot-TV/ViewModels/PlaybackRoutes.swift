import Foundation
import Network

/// 同一账号和连接内，电视连不上而服务器可读的源站，短期内优先由服务器读取。
@MainActor
final class STRMReachability {
  nonisolated deinit {
    expiryTask?.cancel()
    monitor?.cancel()
  }

  struct Target: Hashable {
    let connection: UUID
    let origin: MediaServerBaseURL.Origin
  }

  private var unavailableUntil: [Target: ContinuousClock.Instant] = [:]
  private var expiryTask: Task<Void, Never>?
  private var monitor: NWPathMonitor?
  private var observedPath: NWPath?

  #if TESTING
  var isMonitoringForTesting: Bool { monitor != nil }
  #endif

  func prefersServer(_ target: Target, now: ContinuousClock.Instant = .now) -> Bool {
    guard let expiry = unavailableUntil[target] else { return false }
    return now < expiry
  }

  func serverSucceeded(_ target: Target, now: ContinuousClock.Instant = .now) {
    unavailableUntil = unavailableUntil.filter { $0.value > now }
    unavailableUntil[target] = now.advanced(by: .seconds(60))
    scheduleExpiry()
    guard monitor == nil else { return }
    let monitor = NWPathMonitor()
    self.monitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak monitor] path in
      MainActor.assumeIsolated {
        guard let self, let monitor, self.monitor === monitor else { return }
        if let previous = self.observedPath, previous != path {
          self.reset()
        } else {
          self.observedPath = path
        }
      }
    }
    monitor.start(queue: .main)
  }

  func directSucceeded(_ target: Target) {
    guard unavailableUntil.removeValue(forKey: target) != nil else { return }
    scheduleExpiry()
  }

  /// 恢复的源站可能恰好是最晚到期的一个。只监听到剩余记录全部失效为止。
  private func scheduleExpiry() {
    guard let expiry = unavailableUntil.values.max() else { reset(); return }
    expiryTask?.cancel()
    expiryTask = Task { [weak self] in
      try? await Task.sleep(until: expiry, clock: .continuous)
      guard !Task.isCancelled else { return }
      self?.reset()
    }
  }

  func reset() {
    expiryTask?.cancel()
    expiryTask = nil
    unavailableUntil.removeAll()
    observedPath = nil
    monitor?.cancel()
    monitor = nil
  }
}

/// 一次文件载入的尝试顺序冻结到换文件为止。回退只换取流方式，不替换版本或上报会话。
@MainActor
struct PlaybackRoutes {
  private var routes: [PlaybackRoute]
  private let history: STRMReachability
  private let target: STRMReachability.Target?
  private var failedToConnect = false
  private var serverFailure: PlaybackFailure?
  private var index = 0

  /// 只在实际使用这条流时记录，预读和选版不算尝试直连。
  func diagnostic(omission: STRMOmission?) -> String? {
    guard index == 0 else { return nil }
    if let omission { return "使用\(current.kind.diagnosticName)，跳过 STRM 直链，\(omission.rawValue)" }
    guard routes.contains(where: { $0.kind == .strmDirect }) else { return nil }
    let order = routes.map { $0.kind.diagnosticName }.joined(separator: " → ")
    let reason = target != nil && !isDirectSTRM ? "，近期直连无法建连，优先使用 Emby" : ""
    return "取流顺序 \(order)\(reason)"
  }

  var current: PlaybackRoute { routes[index] }

  init(_ playback: PreparedPlayback, history: STRMReachability) {
    self.history = history
    // 预告片也能使用媒体服务器的取流地址，播放用途由会话确定。
    let origin: PlaybackPayload.Origin = playback.isTrailer ? .standalone : .library(container: playback.stream.source.container)
    routes = playback.stream.allRoutes.map { route in
      var route = route
      route.payload.origin = origin
      return route
    }
    guard playback.stream.routePolicy == .directSTRMWithServerFallback,
      routes.count == 2, routes[0].kind == .strmDirect, routes[1].kind == .mediaServer,
      let url = routes[0].payload.url else {
      target = nil
      return
    }
    let key = STRMReachability.Target(connection: playback.connection.cacheIdentity, origin: .init(url))
    target = key
    if history.prefersServer(key) { routes.swapAt(0, 1) }
  }

  private var isDirectSTRM: Bool { current.kind == .strmDirect }

  mutating func advance(after failure: PlaybackFailure, connectionError: Int? = nil) -> Bool {
    guard routes.indices.contains(index + 1),
      PlaybackFailureMessage.canTryNextRoute(failure, fromDirectSTRM: isDirectSTRM) else { return false }
    if target != nil, current.kind == .mediaServer { serverFailure = failure }
    // 文件过期、HTTP 拒绝、读流慢都不能证明同一主机上的其他文件不可达。
    failedToConnect = isDirectSTRM
      && [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost]
        .contains(connectionError ?? 0)
    index += 1
    return true
  }

  /// 两条线路都无法访问时，以服务器结果决定换版、版本记忆和提示。设备或音频等错误仍由当前播放器处理。
  func resolvedFailure(_ failure: PlaybackFailure) -> PlaybackFailure {
    guard let serverFailure, PlaybackFailureMessage.canTryNextRoute(failure, fromDirectSTRM: isDirectSTRM)
    else { return failure }
    return serverFailure
  }

  mutating func receivedFirstFrame() {
    guard let target else { return }
    // 出画后仍会反复收到播放更新，只消费本次回退的结果一次。
    if current.kind == .strmDirect, serverFailure != nil {
      serverFailure = nil
      history.directSucceeded(target)
    } else if current.kind == .mediaServer, failedToConnect {
      failedToConnect = false
      history.serverSucceeded(target)
    }
  }
}
