import Foundation

/// 按 key 合并在途请求、最新者胜出的内存缓存。会话/代际失效与“旧结果不得回写”都在这里统一处理，
/// 调用方只提供 key、加载闭包和自身的校验（会话快照、任务取消）。
///
/// - 普通读取：命中未过期缓存直接返回；否则加入同 key 仍在运行的加载，没有才发起新加载。
/// - 强制刷新：跳过缓存发起新加载。同 key 每次新加载都接在上一个加载之后形成取代链；
///   只要该 key 还有调用者在等待，链尾就一直保留，之后的加载都能接上。被取代加载的成功或失败
///   既不写缓存，也不返回；它的等待者沿取代链走到链尾，拿到最新加载的成功或失败。
/// - `invalidateAll()`：推进代际并清空缓存。在途加载不取消（可能正在执行重登等不可中断流程），
///   但其成功结果不再写缓存，等待者按新代际重新读取；其失败在调用方仍有效时同样重读，
///   调用方已失效（`validate` 抛错，例如会话在加载内部被刷新）时把原失败交给它。
/// - 未被取代的加载失败时直接抛给它的全部等待者，不写缓存、不自动重试。
/// - 每次读取前与拿到成功结果后都执行调用方的 `validate`；它抛错时立即停止，不返回任何值。
/// - 调用方被取消时立即以 `CancellationError` 退出，不再等待它所跟随的加载链；
///   共享加载本身不随之取消，仍为其他等待者完成并写缓存。
/// - `cancelsAbandonedLoads`：加载本身会接着发很多请求（比如分批读集列表）时打开。同 key 最后一个等待者离开、
///   加载还没完成时取消它（没人要结果了，不再往下派发）；被强制刷新取代的加载也立即取消（结果不会被用）。
///   之后再来的读取不跟被放弃的加载，重新发起。加载里已经发出的单次请求由它们自己的缓存决定是否读完。
/// - `retainsExpiredValues`：过期的值留到被新结果替换或 `invalidateAll()` 为止。普通读取仍按过期处理并重新加载，
///   只有 `cachedValue(for:allowExpired: true)` 能读到它，供刷新期间不想让界面闪一下的调用方沿用上次的结果。
/// - `ttlForValue`：按取到的值决定有效期，用于“查到的存多久、没查到的存多久”。返回 `nil` 表示这次结果不存，
///   也不会覆盖这个键已有的值；调用方照常拿到本次结果。不传时所有值都用 `ttl`。
@MainActor
final class CoalescingCache<Key: Hashable & Sendable, Value: Sendable> {
  private final class Flight {
    let generation: UInt64
    /// 同 key 在本次之后发起的下一个加载。
    var successor: Flight?
    private(set) var result: Result<Value, Error>?
    private var waiters: [UUID: CheckedContinuation<Result<Value, Error>, Never>] = [:]

    // 仅需 ARC 释放；显式非隔离析构避开旧版 Swift 的泛型析构优化缺陷。
    nonisolated deinit {}

    var isFinished: Bool { result != nil }

    /// 执行加载的任务（`cancelsAbandonedLoads` 时用来取消）。
    var task: Task<Void, Never>?
    /// 没人等它了（或被取代），已取消；之后的读取不再跟它。
    private(set) var isAbandoned = false

    init(generation: UInt64) {
      self.generation = generation
    }

    func abandon() {
      isAbandoned = true
      task?.cancel()
    }

    func addWaiter(
      _ id: UUID,
      _ continuation: CheckedContinuation<Result<Value, Error>, Never>
    ) {
      if let result {
        continuation.resume(returning: result)
      } else {
        waiters[id] = continuation
      }
    }

    /// 完成与取消都在 MainActor 上从 `waiters` 取走续体后再恢复，保证每个等待者只恢复一次。
    func cancelWaiter(_ id: UUID) {
      waiters.removeValue(forKey: id)?.resume(returning: .failure(CancellationError()))
    }

    func complete(with result: Result<Value, Error>) {
      self.result = result
      let pendingWaiters = waiters.values
      waiters.removeAll()
      for waiter in pendingWaiters {
        waiter.resume(returning: result)
      }
    }
  }

  private struct Entry {
    let value: Value
    let generation: UInt64
    var expiresAt: Date
    /// 这个值自己的有效期。有 `ttlForValue` 时可能和缓存的默认 `ttl` 不同，续期必须按它算。
    let lifetime: TimeInterval
  }

  private let ttl: TimeInterval
  private let ttlForValue: ((Value) -> TimeInterval?)?
  private let capacity: Int
  private let renewsTTLOnAccess: Bool
  private let retainsExpiredValues: Bool
  private let cancelsAbandonedLoads: Bool
  private let now: () -> Date
  private var entries: [Key: Entry] = [:]
  /// 每个 key 最近发起的加载（取代链的链尾）；运行中或该 key 仍有调用者等待时保留。
  private var latestFlights: [Key: Flight] = [:]
  /// 每个 key 仍在 `value(for:)` 内的调用者数。按 key 而不按单个加载计数：
  /// 仍阻塞在链上较早加载的调用者，之后也会沿链走到链尾。
  private var activeCallers: [Key: Int] = [:]
  private var generation: UInt64 = 0

  // 与 Flight 一样，无需在 MainActor 上执行额外清理。
  nonisolated deinit {}

  init(
    ttl: TimeInterval,
    capacity: Int,
    renewsTTLOnAccess: Bool = true,
    retainsExpiredValues: Bool = false,
    cancelsAbandonedLoads: Bool = false,
    ttlForValue: ((Value) -> TimeInterval?)? = nil,
    now: @escaping () -> Date = Date.init
  ) {
    self.ttl = ttl
    self.ttlForValue = ttlForValue
    self.capacity = max(1, capacity)
    self.renewsTTLOnAccess = renewsTTLOnAccess
    self.retainsExpiredValues = retainsExpiredValues
    self.cancelsAbandonedLoads = cancelsAbandonedLoads
    self.now = now
  }

  func value(
    for key: Key,
    forceRefresh: Bool = false,
    acceptsCachedValue: (Value) -> Bool = { _ in true },
    validate: () throws -> Void,
    load: @escaping @MainActor () async throws -> Value
  ) async throws -> Value {
    activeCallers[key, default: 0] += 1
    defer { endCall(for: key) }
    var firstLookup = true
    while true {
      try validate()
      // 换票后普通读取仍可命中旧缓存。被失效的在途请求只能接收新代的值或加入新代加载。
      let startsNewLoad = firstLookup && forceRefresh
      if !startsNewLoad, firstLookup || entries[key]?.generation == generation,
        let cached = cachedValue(for: key), acceptsCachedValue(cached) {
        return cached
      }

      var flight: Flight
      if !startsNewLoad, let running = latestFlights[key], !running.isFinished, !running.isAbandoned {
        flight = running
      } else {
        flight = startFlight(for: key, load: load)
      }
      firstLookup = false

      var result = try await awaitResult(of: flight)
      while let successor = flight.successor {
        flight = successor
        result = try await awaitResult(of: flight)
      }

      switch result {
      case .success(let value):
        try validate()
        guard flight.generation == generation else { continue }
        return value
      case .failure(let error):
        // 共享加载不随单个等待者取消；已取消的等待者只收到取消，不收到共享加载的业务错误。
        try Task.checkCancellation()
        if flight.generation != generation {
          if error is CancellationError { continue }
          // 加载期间缓存已失效：调用方仍有效（例如只是 mutation 失效）时按新代际重读；
          // 调用方已失效（例如会话在加载内部被刷新）时，原业务错误照常交给它。
          let callerIsStillValid = (try? validate()) != nil
          if callerIsStillValid { continue }
        }
        throw error
      }
    }
  }

  /// 推进代际并清空缓存。用于会话切换或会改变结果的 mutation 之后。
  func invalidateAll() {
    entries.removeAll()
    invalidateInFlight()
  }

  /// 保留已完成的值，只让仍在等待旧结果的调用者重新加载。
  func invalidateInFlight() {
    generation &+= 1
    latestFlights.removeAll()
  }

  /// 只删掉这个键已经存下的值，不影响其他键，也不推进代际。
  /// 和 `invalidateAll()` 不同：这个键在途的加载完成时仍会按自己的结果写入，不能用来阻止旧结果回写。
  /// 只适合“有别的权威来源会先被读到”的场景（例如映射的未命中缓存，读取时先查确认关系）。
  func removeCachedValue(forKey key: Key) {
    entries.removeValue(forKey: key)
  }

  /// 取得此刻在途加载的等待入口。稍后开始等时，即使加载已结束或作废，也不会发起新加载。
  /// 只等待该次加载结束，结果仍须通过 cachedValue 读取，以遵守缓存的有效期与作废规则。
  func pendingLoad(for key: Key) -> (@MainActor @Sendable () async throws -> Void)? {
    guard let flight = latestFlights[key], !flight.isFinished, !flight.isAbandoned else { return nil }
    return { [self] in
      try Task.checkCancellation()
      guard flight.generation == generation, !flight.isAbandoned else { throw CancellationError() }
      activeCallers[key, default: 0] += 1
      defer { endCall(for: key) }
      let result = try await awaitResult(of: flight)
      guard flight.generation == generation, !flight.isAbandoned, flight.successor == nil else {
        throw CancellationError()
      }
      _ = try result.get()
    }
  }

  /// 只取已可用的结果。允许读过期值的缓存仍会按原 TTL 启动加载。
  func cachedValue(for key: Key, allowExpired: Bool = false) -> Value? {
    guard var entry = entries[key] else { return nil }
    let currentDate = now()
    guard currentDate <= entry.expiresAt else {
      if retainsExpiredValues { return allowExpired ? entry.value : nil }
      entries.removeValue(forKey: key)
      return nil
    }
    if renewsTTLOnAccess {
      entry.expiresAt = currentDate.addingTimeInterval(entry.lifetime)
      entries[key] = entry
    }
    return entry.value
  }

  private func startFlight(
    for key: Key,
    load: @escaping @MainActor () async throws -> Value
  ) -> Flight {
    let flight = Flight(generation: generation)
    flight.task = Task { [weak self] in
      let result: Result<Value, Error>
      do {
        result = .success(try await load())
      } catch {
        result = .failure(error)
      }
      flight.complete(with: result)
      self?.finish(key: key, flight: flight, result: result)
    }
    // 普通读取只在链尾已完成时才会新发加载，因此无论是否强刷，都接在链尾之后。
    // 被取代的加载结果不会被用：打开 `cancelsAbandonedLoads` 时直接取消它（它的等待者沿链走到新的这次）。
    if cancelsAbandonedLoads, let previous = latestFlights[key], !previous.isFinished { previous.abandon() }
    latestFlights[key]?.successor = flight
    latestFlights[key] = flight
    return flight
  }

  /// 等待加载结果；调用方被取消时立即以 `CancellationError` 退出，不取消共享加载。
  private func awaitResult(of flight: Flight) async throws -> Result<Value, Error> {
    if let result = flight.result { return result }
    try Task.checkCancellation()
    let waiterID = UUID()
    let result = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        flight.addWaiter(waiterID, continuation)
      }
    } onCancel: {
      Task { @MainActor in
        flight.cancelWaiter(waiterID)
      }
    }
    try Task.checkCancellation()
    return result
  }

  private func finish(key: Key, flight: Flight, result: Result<Value, Error>) {
    // 调用方可能都已取消退出，完成时同样检查是否可以释放链尾。
    releaseLatestIfSettled(for: key)
    guard flight.successor == nil, flight.generation == generation,
      case .success(let value) = result
    else { return }
    store(value, for: key)
  }

  private func endCall(for key: Key) {
    let remaining = (activeCallers[key] ?? 1) - 1
    if remaining > 0 {
      activeCallers[key] = remaining
    } else {
      activeCallers.removeValue(forKey: key)
      // 最后一个等待者走了、加载还没完成：没人要结果了，取消它，不再往下派发。
      if cancelsAbandonedLoads, let running = latestFlights[key], !running.isFinished { running.abandon() }
    }
    releaseLatestIfSettled(for: key)
  }

  /// 链尾已完成且该 key 没有调用者在等待时，不会再有人沿链走到它，才释放。
  private func releaseLatestIfSettled(for key: Key) {
    guard activeCallers[key] == nil, latestFlights[key]?.isFinished == true else { return }
    latestFlights.removeValue(forKey: key)
  }

  private func store(_ value: Value, for key: Key) {
    let lifetime: TimeInterval?
    if let ttlForValue {
      lifetime = ttlForValue(value)
    } else {
      lifetime = ttl
    }
    // 这个值不值得缓存（例如空列表）：不存，也不覆盖已有的非空值。
    guard let lifetime else { return }
    if entries[key] == nil, entries.count >= capacity,
      let evictedKey = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key
    {
      entries.removeValue(forKey: evictedKey)
    }
    entries[key] = Entry(
      value: value, generation: generation, expiresAt: now().addingTimeInterval(lifetime), lifetime: lifetime)
  }
}
