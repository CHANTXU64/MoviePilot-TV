import Foundation

/// 按 key 合并在途请求、最新者胜出的内存缓存。会话/代际失效与“旧结果不得回写”都在这里统一处理，
/// 调用方只提供 key、加载闭包和自身的校验（会话快照、任务取消）。
///
/// - 普通读取：命中未过期缓存直接返回；否则加入同 key、同组仍在运行的加载，没有才发起新加载。
/// - 强制刷新：跳过缓存发起新加载。同 key 同组的加载接在上一个加载之后形成取代链，其他组的等待者用自己的时限重读；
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
/// - ttlForEntry：判定还需要键时替代 ttlForValue。只在结果仍属于当前代际时执行。
/// - `previewOnly`：只保存转换后的预览，供 `cachedValue` 展示。`value` 仍合并在途请求，但只返回本轮加载的原值。
@MainActor
final class CoalescingCache<Key: Hashable & Sendable, Value: Sendable> {
  /// 完成值按业务键共享。截止时间不同的调用只合并同组的在途请求，最后一位等待者退出时取消该组。
  private struct FlightKey: Hashable {
    let item: Key
    let group: UUID?
  }

  /// 页面交接在同步创建下一页和异步开始等结果之间，也算有人需要这次加载。
  final class PendingInterest: Sendable {
    nonisolated deinit {}
  }

  private final class Flight {
    weak var pendingInterest: PendingInterest?
    let group: UUID?
    var mayStore = true
    // 补图也能参与详情读取。只要有详情消费者加入，就保留完整响应。
    var retainsResult = false
    let generation: UInt64
    /// 同 key 在本次之后发起的下一个加载。
    var successor: Flight?
    let completion = SharedResult<Value>()

    // 仅需 ARC 释放；显式非隔离析构避开旧版 Swift 的泛型析构优化缺陷。
    nonisolated deinit {}

    var isFinished: Bool { completion.result != nil }

    /// 执行加载的任务（`cancelsAbandonedLoads` 时用来取消）。
    var task: Task<Void, Never>?
    /// 没人等它了（或被取代），已取消；之后的读取不再跟它。
    private(set) var isAbandoned = false

    init(group: UUID?, generation: UInt64) {
      self.group = group
      self.generation = generation
    }

    func abandon() {
      isAbandoned = true
      task?.cancel()
    }
  }

  /// 读取方可在跨多个请求的操作中保留本次结果的有效性。容量淘汰只释放缓存，
  /// 强刷则标记旧结果待核实，确实返回不同内容或显式失效后不能再使用旧判断。
  @MainActor
  final class Observation: Equatable {
    nonisolated static func == (lhs: Observation, rhs: Observation) -> Bool { lhs === rhs }
    nonisolated deinit {}
    fileprivate let matches: (Value) -> Bool
    fileprivate(set) var isRefreshFallback: Bool
    fileprivate(set) var isSuperseded = false

    fileprivate init(_ value: Value, fallback: Bool) where Value: Equatable {
      matches = { $0 == value }
      isRefreshFallback = fallback
    }
  }

  private struct Subscriber {
    weak var observation: Observation?
  }
  private var subscribers: [Key: Subscriber] = [:]

  /// 已从上级目录核实的空结果不写缓存，但后续同键出现内容时仍应撤销该判断。
  func observe(_ value: Value, for key: Key, allowUncached: Bool = false) -> Observation where Value: Equatable {
    if let active = subscribers[key]?.observation, active.matches(value) { return active }
    let observed = Observation(value, fallback: isRefreshFallback(for: key))
    guard entries[key].map({ $0.value == value }) ?? (allowUncached && subscribers[key]?.observation == nil) else {
      observed.isSuperseded = true
      return observed
    }
    if subscribers.count >= capacity { subscribers = subscribers.filter { $0.value.observation != nil } }
    subscribers[key] = Subscriber(observation: observed)
    return observed
  }

  private struct Entry {
    let receivedAt = ContinuousClock.now
    let value: Value
    let generation: UInt64
    /// 强刷期间和失败后仍可展示旧值，但不能把它当作最近一次核对成功的结果。
    var isRefreshFallback = false
    var expiresAt: Date
    /// 这个值自己的有效期。有 `ttlForValue` 时可能和缓存的默认 `ttl` 不同，续期必须按它算。
    let lifetime: TimeInterval
  }

  private let ttlForEntry: (Key, Value) -> TimeInterval?
  private let previewOnly: ((Value) -> Value)?
  private let capacity: Int
  private let renewsTTLOnAccess: Bool
  private let retainsExpiredValues: Bool
  private let cancelsAbandonedLoads: Bool
  private let now: () -> Date
  private var entries: [Key: Entry] = [:]
  /// 每个业务键按发起顺序保留各组的链尾。普通请求只有一组，不扫描无关业务键。
  private var latestFlights: [Key: [Flight]] = [:]

  private func latest(for key: FlightKey) -> Flight? {
    latestFlights[key.item]?.first { $0.group == key.group }
  }

  /// 每个 key 仍在 `value(for:)` 内的调用者数。按 key 而不按单个加载计数：
  /// 仍阻塞在链上较早加载的调用者，之后也会沿链走到链尾。
  private var activeCallers: [FlightKey: Int] = [:]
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
    ttlForEntry: ((Key, Value) -> TimeInterval?)? = nil,
    previewOnly: ((Value) -> Value)? = nil,
    now: @escaping () -> Date = Date.init
  ) {
    self.ttlForEntry = ttlForEntry ?? { _, value in
      if let ttlForValue { return ttlForValue(value) }
      return ttl
    }
    self.previewOnly = previewOnly
    self.capacity = max(1, capacity)
    self.renewsTTLOnAccess = renewsTTLOnAccess
    self.retainsExpiredValues = retainsExpiredValues
    self.cancelsAbandonedLoads = cancelsAbandonedLoads
    self.now = now
  }

  func value(
    for key: Key,
    forceRefresh: Bool = false,
    flightGroup: UUID? = nil,
    acceptsCachedValue: (Value) -> Bool = { _ in true },
    checkJoinedValue: Bool = false,
    retainResult: Bool = true,
    validate: () throws -> Void,
    onInvalidatedFailure: (Error) -> Void = { _ in },
    shouldStore: @escaping @MainActor () -> Bool = { true },
    load: @escaping @MainActor () async throws -> Value
  ) async throws -> Value {
    let identifier = FlightKey(item: key, group: flightGroup)
    activeCallers[identifier, default: 0] += 1
    defer { endCall(for: identifier) }
    var firstLookup = true
    while true {
      try validate()
      // 换票后普通读取仍可命中旧缓存。被失效的在途请求只能接收新代的值或加入新代加载。
      let startsNewLoad = firstLookup && forceRefresh
      if previewOnly == nil, !startsNewLoad, firstLookup || entries[key]?.generation == generation,
        let cached = cachedValue(for: key), acceptsCachedValue(cached) {
        return cached
      }

      var flight: Flight
      var joined = false
      if !startsNewLoad, let running = latest(for: identifier), !running.isFinished, !running.isAbandoned {
        flight = running
        joined = true
      } else {
        flight = startFlight(for: identifier, refreshing: startsNewLoad, shouldStore: shouldStore, load: load)
      }
      if retainResult { flight.retainsResult = true }
      firstLookup = false

      var result = try await flight.completion.wait()
      while let successor = flight.successor {
        flight = successor
        joined = true
        result = try await flight.completion.wait()
      }

      // 单键作废时只重读该键。被强刷取代的加载已经沿 successor 走到链尾。
      if flight.isAbandoned { continue }
      switch result {
      case .success(let value):
        try validate()
        guard flight.generation == generation else { continue }
        // 不同调用者需要的清单范围可能不同。只复核别人的结果，自己读到缺口时照常交给上层处理。
        if joined && checkJoinedValue && !acceptsCachedValue(value) { continue }
        return value
      case .failure(let error):
        // 共享加载不随单个等待者取消；已取消的等待者只收到取消，不收到共享加载的业务错误。
        try Task.checkCancellation()
        if flight.generation != generation {
          if error is CancellationError { continue }
          // 加载期间缓存已失效：调用方仍有效（例如只是 mutation 失效）时按新代际重读；
          // 调用方已失效（例如会话在加载内部被刷新）时，原业务错误照常交给它。
          let callerIsStillValid = (try? validate()) != nil
          if callerIsStillValid {
            // 每个等待者都接收共享加载的失败原因，任一等待者都可能先发起下一代加载。
            onInvalidatedFailure(error)
            continue
          }
        }
        throw error
      }
    }
  }

  /// 推进代际并清空缓存。用于会话切换或会改变结果的 mutation 之后。
  func invalidateAll() {
    for subscriber in subscribers.values { subscriber.observation?.isSuperseded = true }
    subscribers.removeAll()
    entries.removeAll()
    invalidateInFlight()
  }

  /// 保留已完成的值，只让仍在等待旧结果的调用者重新加载。
  func invalidateInFlight() {
    generation &+= 1
    latestFlights.removeAll()
  }

  /// 只作废这次写入影响的键，尚在等待该键的读取方会重新取值。
  func invalidate(_ key: Key) {
    removeCachedValue(forKey: key)
    latestFlights.removeValue(forKey: key)?.forEach { $0.abandon() }
  }

  /// 同一写入目标可能对应几代连接的缓存和在途读取。
  func invalidate(where matches: (Key) -> Bool) {
    for key in Set(entries.keys).union(latestFlights.keys).union(subscribers.keys) where matches(key) { invalidate(key) }
  }

  /// 只删掉这个键已经存下的值，不影响其他键，也不推进代际。
  /// 和 `invalidateAll()` 不同：这个键在途的加载完成时仍会按自己的结果写入，不能用来阻止旧结果回写。
  /// 只适合“有别的权威来源会先被读到”的场景（例如映射的未命中缓存，读取时先查确认关系）。
  func removeCachedValue(forKey key: Key) {
    subscribers.removeValue(forKey: key)?.observation?.isSuperseded = true
    entries.removeValue(forKey: key)
  }

  /// 分批读取只派发仍有页面等待的键。已派发的请求可由随后进入的详情接手。
  func hasWaiters(for key: Key) -> Bool {
    let identifier = FlightKey(item: key, group: nil)
    return activeCallers[identifier] != nil || latest(for: identifier)?.pendingInterest != nil
  }

  /// 不启动新加载，也不保留页面。最后一个持有者离开时自动解除。
  func reservePendingLoad(for key: Key) -> PendingInterest? {
    guard let flight = latest(for: FlightKey(item: key, group: nil)),
      !flight.isFinished, !flight.isAbandoned, flight.generation == generation else { return nil }
    let interest = flight.pendingInterest ?? PendingInterest()
    flight.pendingInterest = interest
    return interest
  }

  #if TESTING
    /// 正在等同一次在途加载的调用者数。
    func waitingCallers(for key: Key) -> Int {
      latest(for: FlightKey(item: key, group: nil))?.completion.waiterCount ?? 0
    }
  #endif

  /// 取得此刻在途加载的等待入口。稍后开始等时，即使加载已结束或作废，也不会发起新加载。
  /// 只等待该次加载结束，结果仍须通过 cachedValue 读取，以遵守缓存的有效期与作废规则。
  func pendingLoad(for key: Key) -> (@MainActor @Sendable () async throws -> Void)? {
    let identifier = FlightKey(item: key, group: nil)
    guard let flight = latest(for: identifier), !flight.isFinished, !flight.isAbandoned else { return nil }
    return { [self] in
      try Task.checkCancellation()
      guard flight.generation == generation, !flight.isAbandoned else { throw CancellationError() }
      activeCallers[identifier, default: 0] += 1
      defer { endCall(for: identifier) }
      let result = try await flight.completion.wait()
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

  /// 首屏交接只接收本轮实际加载完成的结果。普通命中、续期和强刷失败都不算重新核实。
  func wasVerified(for key: Key, since start: ContinuousClock.Instant) -> Bool {
    guard let entry = entries[key], !entry.isRefreshFallback else { return false }
    return entry.receivedAt >= start
  }

  func isRefreshFallback(for key: Key) -> Bool {
    entries[key]?.isRefreshFallback == true
  }

  private func startFlight(
    for key: FlightKey, refreshing: Bool, shouldStore: @escaping @MainActor () -> Bool,
    load: @escaping @MainActor () async throws -> Value
  ) -> Flight {
    let previous = latest(for: key)
    if refreshing {
      entries[key.item]?.isRefreshFallback = true
      subscribers[key.item]?.observation?.isRefreshFallback = true
      for other in latestFlights[key.item] ?? [] where other.group != key.group {
        entries.removeValue(forKey: key.item)
        other.abandon()
      }
    }
    latestFlights[key.item]?.removeAll { refreshing || $0.group == key.group }
    let flight = Flight(group: key.group, generation: generation)
    flight.task = Task { [weak self] in
      let result: Result<Value, Error>
      do {
        result = .success(try await load())
      } catch {
        result = .failure(error)
      }
      flight.completion.complete(with: result)
      self?.finish(key: key, flight: flight, result: result, shouldStore: shouldStore)
    }
    // 普通读取只在链尾已完成时才会新发加载，因此无论是否强刷，都接在链尾之后。
    // 被取代的加载结果不会被用：打开 `cancelsAbandonedLoads` 时直接取消它（它的等待者沿链走到新的这次）。
    if cancelsAbandonedLoads || key.group != nil, let previous, !previous.isFinished { previous.abandon() }
    previous?.successor = flight
    latestFlights[key.item, default: []].append(flight)
    return flight
  }

  private func finish(key: FlightKey, flight: Flight, result: Result<Value, Error>, shouldStore: () -> Bool) {
    // 调用方可能都已取消退出，完成时同样检查是否可以释放链尾。
    defer { releaseLatestIfSettled(for: key) }
    guard flight.retainsResult, flight.mayStore, !flight.isAbandoned, flight.successor == nil, flight.generation == generation,
      case .success(let value) = result
    else { return }
    // 读取仍然有效，但分区已变时，只交给本轮调用者，不能留给后来切回原分区的请求。
    guard shouldStore() else { removeCachedValue(forKey: key.item); return }
    guard store(value, for: key.item) else { return }
    // 新组确实写入后才阻止旧结果覆盖。短请求失败或面板中途关闭，不影响另一组缓存成功的结果。
    for older in latestFlights[key.item] ?? [] {
      if older === flight { break }
      older.mayStore = false
    }
  }

  private func endCall(for key: FlightKey) {
    let remaining = (activeCallers[key] ?? 1) - 1
    if remaining > 0 {
      activeCallers[key] = remaining
    } else {
      activeCallers.removeValue(forKey: key)
      // 最后一个等待者走了、加载还没完成：没人要结果了，取消它，不再往下派发。
      if cancelsAbandonedLoads || key.group != nil, let running = latest(for: key), !running.isFinished { running.abandon() }
    }
    releaseLatestIfSettled(for: key)
  }

  /// 链尾已完成且该 key 没有调用者在等待时，不会再有人沿链走到它，才释放。
  private func releaseLatestIfSettled(for key: FlightKey) {
    guard activeCallers[key] == nil, latest(for: key)?.isFinished == true else { return }
    latestFlights[key.item]?.removeAll { $0.group == key.group }
    if latestFlights[key.item]?.isEmpty == true { latestFlights.removeValue(forKey: key.item) }
  }

  /// 用已核实的上游结果更新派生缓存，等候旧读取的调用方改读新值。
  func replace(_ value: Value, for key: Key) {
    invalidate(key)
    _ = store(value, for: key)
  }

  private func store(_ value: Value, for key: Key) -> Bool {
    let lifetime = ttlForEntry(key, value)
    // 这个值不值得缓存（例如空列表）：不存，也不覆盖已有的非空值。
    guard let lifetime else {
      // 两次都读到相同的未缓存结果，仍然不入缓存，只解除刷新期间的待核实状态。
      if entries[key] == nil, let active = subscribers[key]?.observation, active.matches(value) {
        active.isRefreshFallback = false
      }
      return false
    }
    if entries[key] == nil, entries.count >= capacity,
      let evictedKey = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key
    {
      entries.removeValue(forKey: evictedKey)
    }
    if let active = subscribers[key]?.observation {
      if active.matches(value) {
        active.isRefreshFallback = false
      } else {
        active.isSuperseded = true
        subscribers.removeValue(forKey: key)
      }
    }
    entries[key] = Entry(
      value: previewOnly?(value) ?? value, generation: generation,
      expiresAt: now().addingTimeInterval(lifetime), lifetime: lifetime)
    return true
  }
}
