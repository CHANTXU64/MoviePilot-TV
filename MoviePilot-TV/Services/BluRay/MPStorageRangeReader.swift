import AetherEngine
import Foundation
import Observation

/// 一次授权下的所有读指针。撤销时先关门，再唤醒正在等网络的解封装线程。
nonisolated final class DiscLifetime: Observable, @unchecked Sendable {
  private let observation = ObservationRegistrar()
  /// 只有播放菜单订阅撤销事件，读流线程直接检查 valid。
  var canReturn: Bool {
    observation.access(self, keyPath: \.canReturn)
    return valid
  }
  private let lock = NSLock()
  private var stopped = false
  private var paused = false
  var awaitingAuthorization: Bool { lock.withLock { paused } }

  func suspendDelivery(_ value: Bool) {
    let current = lock.withLock {
      paused = value
      return readers.allObjects
    }
    for reader in current { reader.authorizationChanged() }
  }
  private let readers = NSHashTable<MPStorageRangeReader>.weakObjects()
  var valid: Bool { lock.withLock { !stopped } }

  func attach(_ reader: MPStorageRangeReader) {
    lock.withLock { if !stopped { readers.add(reader) } }
  }

  func closeReaders() {
    for reader in lock.withLock({ readers.allObjects }) { reader.close() }
  }

  func revoke() {
    let current = observation.withMutation(of: self, keyPath: \.canReturn) {
      lock.withLock {
        stopped = true
        return readers.allObjects
      }
    }
    for reader in current { reader.revoke() }
  }
}

nonisolated final class DiscReadFailure: @unchecked Sendable {
  private let lock = NSLock()
  fileprivate let condition = NSCondition()
  private var reason: DiscError?
  var error: DiscError? { lock.withLock { reason } }
  func record(_ error: DiscError) { lock.withLock { if reason == nil { reason = error } } }
}

nonisolated enum DiscSeek {
  static func target(_ offset: Int64, _ whence: Int32, position: Int64, size: Int64) -> Int64? {
    let base: Int64
    switch whence & ~0x20000 {
    case SEEK_SET: base = 0
    case SEEK_CUR: base = position
    case SEEK_END: base = size
    default: return nil
    }
    let (target, overflow) = base.addingReportingOverflow(offset)
    guard !overflow, target >= 0, target <= size else { return nil }
    return target
  }
}

/// 一个实例只持有一个片段的游标，绝不在引擎的 openDiscFile 或 seek 中等待主线程。
nonisolated final class MPStorageRangeReader: IOReader, @unchecked Sendable {
  typealias Load = @MainActor @Sendable (MPStorageTransfer.Video) async throws -> Void
  private let size: Int64
  private let revision: DiscRevision
  private let lifetime: DiscLifetime
  private let failure: DiscReadFailure
  private let onReceive: @Sendable (Int) -> Void
  private let load: Load
  // 同一个拼接流的片段共享唤醒信号。下一段异步失败时，前一段也必须停止交付。
  private var condition: NSCondition { failure.condition }
  private var closed = false
  private var position: Int64 = 0
  private var window = Data()
  private var offset: Int64 = 0
  private var end: Int64 { offset + Int64(window.count) }
  private var generation: UInt64 = 0
  private var worker: Task<Void, Never>?
  private var retryStarted: ContinuousClock.Instant?
  private var retries = 0
  private var deliveredSinceRetry = 0
  private var continuesWindow = false

  init(size: Int64, revision: DiscRevision, lifetime: DiscLifetime, failure: DiscReadFailure,
    onReceive: @escaping @Sendable (Int) -> Void = { _ in }, load: @escaping Load) {
    self.size = size
    self.revision = revision
    self.lifetime = lifetime
    self.failure = failure
    self.onReceive = onReceive
    self.load = load
    lifetime.attach(self)
  }

  deinit { worker?.cancel() }
  var discImageProbeEnabled: Bool { false }
  func makeIndependentReader() -> IOReader? {
    guard condition.withLock({ !closed && lifetime.valid }) else { return nil }
    return MPStorageRangeReader(size: size, revision: revision, lifetime: lifetime, failure: DiscReadFailure(), load: load)
  }

  private func reset() {
    generation &+= 1
    worker?.cancel()
    worker = nil
    window = Data()
    offset = position
    retryStarted = nil
    retries = 0
    deliveredSinceRetry = 0
    continuesWindow = false
    condition.broadcast()
  }

  func cancel() { condition.withLock { reset() } }
  func close() { condition.withLock { closed = true; reset() } }

  fileprivate func authorizationChanged() { condition.withLock { condition.broadcast() } }

  fileprivate func revoke() {
    condition.withLock {
      guard !closed else { return }
      failure.record(.scope)
      closed = true
      reset()
    }
  }

  private func start() {
    let id = generation
    let retry = retries
    // MP 可能在客户端断开后继续读完请求区间。一次只取一段，暂停也能让当前响应自然结束。
    let limit = end + min(size - end, MPStorageTransfer.Video.maximumLength)
    let video = MPStorageTransfer.Video(range: end..<limit, revision: revision, continuesWindow: continuesWindow) { [weak self] bytes in
      self?.append(bytes, limit: limit, id: id) == true
    }
    // 仅下一次顺读可复用文件复核，期间的 seek、取消或错误都会清除它。
    continuesWindow = true
    worker = Task { @MainActor [weak self, load] in
      do {
        if retry > 0 { try await Task.sleep(for: DiscError.retryDelay(retry)) }
        try Task.checkCancellation()
        try await load(video)
        self?.complete(id, error: nil)
      } catch {
        self?.complete(id, error: error)
      }
    }
  }

  private func append(_ bytes: Data, limit: Int64, id: UInt64) -> Bool {
    condition.withLock {
      guard generation == id, !closed, lifetime.valid, failure.error == nil else { return false }
      guard Int64(bytes.count) <= limit - end else {
        failure.record(.range)
        condition.broadcast()
        return false
      }
      onReceive(bytes.count)
      window.append(bytes)
      deliveredSinceRetry += bytes.count
      if deliveredSinceRetry >= 1024 * 1024 {
        retryStarted = nil
        retries = 0
        deliveredSinceRetry = 0
      }
      condition.broadcast()
      return true
    }
  }

  private func complete(_ id: UInt64, error: Error?) {
    condition.withLock {
      guard generation == id else { return }
      worker = nil
      defer { condition.broadcast() }
      if let error {
        continuesWindow = false
        if end == size, DiscError.transientNetwork(error) { return }
        let cause = DiscError.sanitized(error)
        // 复核文件和读取数据共用一段恢复时间。缓冲中的数据仍可播放，撤权和文件变化立即失败。
        let start = retryStarted ?? .now
        if DiscError.canRetryRead(error), start.duration(to: .now) < DiscError.reconnectWindow, end < size, failure.error == nil {
          retryStarted = start
          retries += 1
          deliveredSinceRetry = 0
        } else {
          failure.record(error is CancellationError ? .scope : cause)
        }
      }
    }
  }

  func seek(offset delta: Int64, whence: Int32) -> Int64 {
    condition.withLock {
      guard !closed, lifetime.valid, failure.error == nil else { return -1 }
      if whence & ~0x20000 == 0x10000 { return size }
      guard let next = DiscSeek.target(delta, whence, position: position, size: size) else { return -1 }
      guard next != position else { return position }
      continuesWindow = false
      position = next
      if next < offset || next > end { reset() }
      else { trim() }
      return next
    }
  }

  private func trim() {
    if position - offset > 512 * 1024 {
      let drop = Int(position - offset) - 128 * 1024
      window = Data(window.dropFirst(drop))
      offset += Int64(drop)
    }
  }

  func read(_ pointer: UnsafeMutablePointer<UInt8>?, size count: Int32) -> Int32 {
    guard let pointer, count > 0 else { return -1 }
    condition.lock()
    defer { condition.unlock() }
    let id = generation
    while id == generation, !closed {
      guard lifetime.valid else { failure.record(.scope); return -1 }
      guard failure.error == nil else { return -1 }
      if lifetime.awaitingAuthorization { condition.wait(); continue }
      if position == size { return 0 }
      if position < end {
        let amount = min(Int64(count), end - position)
        // 末批数据在响应完成且长度核对通过后再交付，避免引擎先宣布正常片尾。
        if position + amount == size, worker != nil {
          condition.wait()
          continue
        }
        let begin = Int(position - offset)
        window.copyBytes(to: pointer, from: begin..<(begin + Int(amount)))
        position += amount
        trim()
        // 只由消费触发预取，暂停或探测期间不会连续拉取后续区间。
        if worker == nil, continuesWindow, end < size, end - position <= 1 << 20 { start() }
        return Int32(amount)
      }
      if worker == nil { start() }
      condition.wait()
    }
    return -1
  }
}
