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
  private var suspended: URLSessionDataTask?
  private var retryStarted: ContinuousClock.Instant?
  private var retries = 0
  private var deliveredSinceRetry = 0
  private var stoppedAtWindow = false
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
    suspended = nil
    window = Data()
    offset = position
    retryStarted = nil
    retries = 0
    deliveredSinceRetry = 0
    stoppedAtWindow = false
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
    let video = MPStorageTransfer.Video(start: end, revision: revision, continuesWindow: continuesWindow) { [weak self] bytes, task in
      self?.append(bytes, task: task, id: id) == true
    }
    continuesWindow = false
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

  private func append(_ bytes: Data, task: URLSessionDataTask, id: UInt64) -> Bool {
    condition.withLock {
      guard generation == id, !closed, lifetime.valid, failure.error == nil, !stoppedAtWindow else { return false }
      guard Int64(bytes.count) <= size - end else {
        failure.record(.range)
        condition.broadcast()
        return false
      }
      // 已校验的响应正文都已下载。suspend 前排队的数据可能超出窗口，只有保留的前缀推进续读位置。
      onReceive(bytes.count)
      let room = max(0, 8 * 1024 * 1024 - Int(end - position))
      let count = min(room, bytes.count)
      window.append(bytes.prefix(count))
      deliveredSinceRetry += count
      if deliveredSinceRetry >= 1024 * 1024 {
        retryStarted = nil
        retries = 0
        deliveredSinceRetry = 0
      }
      if count < bytes.count {
        stoppedAtWindow = true
        continuesWindow = true
        suspended = nil
        condition.broadcast()
        return false
      }
      if end == size {
        // 全部文件字节都进了窗口时，只剩响应结束回调。即使播放器已暂停也要允许校验完成。
        suspended?.resume()
        suspended = nil
      } else if end - position >= 2 * 1024 * 1024, suspended == nil {
        task.suspend()
        suspended = task
      }
      condition.broadcast()
      return true
    }
  }

  private func complete(_ id: UInt64, error: Error?) {
    condition.withLock {
      guard generation == id else { return }
      worker = nil
      let paused = suspended != nil
      suspended = nil
      defer { stoppedAtWindow = false; condition.broadcast() }
      if let error {
        if stoppedAtWindow, end < size, (error as? URLError)?.code == .cancelled { return }
        continuesWindow = false
        if paused, end < size, (error as? URLError)?.code == .timedOut { return }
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
    if let task = suspended, end - position < 512 * 1024 {
      suspended = nil
      task.resume()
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
          suspended?.resume()
          suspended = nil
          condition.wait()
          continue
        }
        let begin = Int(position - offset)
        window.copyBytes(to: pointer, from: begin..<(begin + Int(amount)))
        position += amount
        trim()
        return Int32(amount)
      }
      if worker == nil { start() }
      condition.wait()
    }
    return -1
  }
}
