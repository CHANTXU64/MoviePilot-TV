import AetherEngine
import Foundation

/// 只核实播放列表需要的边界。播放顺序、裁剪位置和时间轴全部由 AetherEngine 决定。
nonisolated struct DiscClipEvidence: Sendable {
  let start: UInt64
  let end: UInt64
  let keyframes: [UInt64]

  // 单一连续时钟的声明区间。多时钟、截断及不明布局不能用于证明整段可播。
  init?(_ bytes: Data, size: Int64) {
    guard bytes.count >= 32, bytes.starts(with: "HDMV".utf8), size > 0 else { return nil }
    let data = [UInt8](bytes)
    func word(_ i: Int) -> Int { Int(data[i]) << 8 | Int(data[i + 1]) }
    func value(_ i: Int) -> Int { word(i) << 16 | word(i + 2) }
    let seq = value(8)
    guard seq >= 32, seq + 26 <= data.count, value(seq) >= 22, seq + 4 + value(seq) <= data.count,
      data[seq + 5] == 1, value(seq + 6) <= value(seq + 14), data[seq + 10] == 1, data[seq + 11] == 0,
      Int64(value(seq + 14)) * 192 < size else { return nil }
    start = UInt64(value(seq + 18))
    end = UInt64(value(seq + 22))
    guard end > start else { return nil }

    // 只采用引擎优先使用的主视频 PID，核对文件内确有有序的关键帧。
    // 不生成播放段或重算章节。损坏的索引不能作为裁剪依据。
    func videoTimes() -> [UInt64] {
      let cpi = value(16)
      guard cpi >= seq + 4 + value(seq), cpi + 8 <= data.count else { return [] }
      let limit = cpi + 4 + value(cpi)
      let base = cpi + 6
      let streams = Int(data[base + 1])
      guard limit <= data.count, base + 2 + 12 * streams <= limit else { return [] }
      let rows = (0..<streams).map { base + 2 + $0 * 12 }.filter { word($0) == 0x1011 }
      guard rows.count == 1, let row = rows.first else { return [] }
      let coarse = (value(row + 2) >> 2) & 0xffff
      let fine = value(row + 4) & 0x3ffff
      let table = base + value(row + 8)
      guard coarse > 0, fine >= coarse, table >= base + 2 + streams * 12, table + 4 + coarse * 8 <= limit else { return [] }
      let entries = table + value(table)
      guard entries >= table + 4 + coarse * 8, entries + 4 * fine <= limit else { return [] }
      var points: [(time: UInt64, packet: Int)] = []
      for i in 0..<coarse {
        let pos = table + 4 + 8 * i
        let first = value(pos) >> 14
        let next = i + 1 == coarse ? fine : value(pos + 8) >> 14
        guard first == points.count, next > first, next <= fine else { return [] }
        for j in first..<next {
          let entry = value(entries + j * 4)
          let packet = (value(pos + 4) & ~0x1ffff) + (entry & 0x1ffff)
          let time = UInt64(((value(pos) & 0x3ffe) << 18) + (((entry >> 17) & 0x7ff) << 8))
          guard Int64(packet) * 192 < size else { return [] }
          points.append((time, packet))
        }
      }
      points.sort { $0.time < $1.time }
      guard zip(points, points.dropFirst()).allSatisfy({ $0.packet < $1.packet }) else { return [] }
      return points.map(\.time)
    }
    keyframes = videoTimes()
  }

  func covers(_ clip: DiscClipInfo, allowingCuts: Bool) -> Bool {
    guard clip.stcID == 0, clip.inTicks >= start, clip.outTicks <= end, clip.inTicks < clip.outTicks else { return false }
    if clip.inTicks == start, clip.outTicks == end { return true }
    guard let last = keyframes.last else { return false }
    // 超过引擎裁剪上限时只能整段读取。起点必须不变，尾差最多一个 23.976 fps 帧，
    // 且已越过最后访问点的 256 tick 量化范围，不能放行实际需要结束切点的区间。
    if !allowingCuts {
      return clip.inTicks == start && clip.outTicks >= last + 256 && end - clip.outTicks <= 1877
    }
    func boundary(at time: UInt64) -> Int {
      var low = 0, high = keyframes.count
      while low < high {
        let mid = (low + high) / 2
        if keyframes[mid] + 256 <= time { low = mid + 1 } else { high = mid }
      }
      return low
    }
    // 对齐 PlayItemRanges.cut，末 GOP 内切入时从最后一个访问点起播。
    let lower = min(boundary(at: clip.inTicks), keyframes.count - 1)
    guard keyframes[lower] < clip.outTicks else { return false }
    if clip.outTicks >= last { return true }
    // 两端量化到同一访问点时引擎没有结束字节，会一直读到物理文件结尾。
    let upper = boundary(at: clip.outTicks)
    return upper < keyframes.count && upper > lower
  }
}

/// 仅对缺少可用 CLPI 的整段候选探测裸流，成功结果只在本次不可变快照内有效。
nonisolated final class DiscClipMeasurements: @unchecked Sendable {
  private let lock = NSLock()
  private var intervals: [String: Range<UInt64>] = [:]
  func interval(_ id: String) -> Range<UInt64>? { lock.withLock { intervals[id] } }
  func record(_ id: String, start: UInt64, seconds: Double) throws {
    guard seconds.isFinite, seconds > 0, seconds < 100_000, start <= UInt32.max else { throw DiscError.cuts }
    let end = start + UInt64((seconds * 45_000).rounded())
    lock.withLock { intervals[id] = start..<end }
  }

  /// 裸流时长本身不能排除同长度的错位区间。核实首个主视频 PES 的显示时间戳。
  static func firstVideoTime(_ bytes: [UInt8]) -> UInt64? {
    for start in stride(from: 4, through: bytes.count - 188, by: 192) {
      guard bytes[start] == 0x47 else { return nil }
      guard bytes[start + 1] & 0xDF == 0x50, bytes[start + 2] == 0x11, bytes[start + 3] & 0xD0 == 0x10 else { continue }
      let extra = bytes[start + 3] & 0x20 == 0 ? 0 : 1 + Int(bytes[start + 4])
      let p = start + 4 + extra
      guard p + 14 <= start + 188, bytes[p...p+2].elementsEqual([0, 0, 1]),
        bytes[p+3] & 0xf0 == 0xe0, bytes[p+7] & 0x80 != 0, bytes[p+8] >= 5,
        bytes[p+9] & 1 == 1, bytes[p+11] & 1 == 1, bytes[p+13] & 1 == 1 else { return nil }
      let high = UInt64((bytes[p+9] >> 1) & 7) << 30
      let middle = UInt64(bytes[p+10]) << 22 | UInt64(bytes[p+11] >> 1) << 15
      let low = UInt64(bytes[p+12]) << 7 | UInt64(bytes[p+13] >> 1)
      return (high | middle | low) / 2
    }
    return nil
  }
}

extension DiscSnapshot {
  nonisolated func unresolved(_ title: TitleInfo) throws -> [String] {
    guard !title.clips.isEmpty else { throw DiscError.invalidTitle }
    let groups = Dictionary(grouping: title.clips, by: { $0.clipID.lowercased() })
    var missing: [String] = []
    for (id, items) in groups {
      guard let entry = files["bdmv/stream/\(id).m2ts"], entry.file.isReadable,
        let clip = items.first, items.allSatisfy({ $0.outTicks > $0.inTicks }) else { throw DiscError.invalidTitle }
      if let evidence = files["bdmv/clipinf/\(id).clpi"]?.evidence {
        guard items.allSatisfy({ evidence.covers($0, allowingCuts: groups.count <= 256) }) else { throw DiscError.cuts }
      } else {
        guard items.allSatisfy({ $0.stcID == 0 && $0.inTicks == clip.inTicks && $0.outTicks == clip.outTicks })
        else { throw DiscError.cuts }
        if let interval = measurements.interval(id) {
          // 裸流首尾只能用于确认近似整段，允许一个 EP 时间单位的舍入误差。
          func near(_ a: UInt64, _ b: UInt64) -> Bool { max(a, b) - min(a, b) < 256 }
          guard near(interval.lowerBound, clip.inTicks), near(interval.upperBound, clip.outTicks) else { throw DiscError.cuts }
        } else { missing.append(id) }
      }
    }
    return missing
  }

  nonisolated func validate(_ title: TitleInfo) throws {
    guard try unresolved(title).isEmpty else { throw DiscError.cuts }
  }

  @concurrent func prepareTitle(_ title: TitleInfo) async throws {
    let pending = try unresolved(title)
    guard pending.count <= 4 else { throw DiscError.cuts }
    for id in pending {
      try Task.checkCancellation()
      guard lifetime.valid else { throw DiscError.scope }
      let directory = MoviePilotDiscDirectoryReader(self)
      guard let reader = directory.openDiscFile("bdmv/stream/\(id).m2ts") as? MPStorageRangeReader else {
        throw DiscError.invalidTitle
      }
      let cancel = ProbeCancellation()
      defer { directory.close() }
      do {
        let (raw, first) = try await withTaskCancellationHandler {
          var buffer = [UInt8](repeating: 0, count: 192 * 256)
          var count = 0
          while count < buffer.count {
            try Task.checkCancellation()
            let n = buffer.withUnsafeMutableBufferPointer { bytes in
              reader.read(bytes.baseAddress?.advanced(by: count), size: Int32(bytes.count - count))
            }
            if n <= 0 { break }
            count += Int(n)
          }
          guard let first = DiscClipMeasurements.firstVideoTime(Array(buffer.prefix(count))),
            reader.seek(offset: 0, whence: SEEK_SET) == 0 else { throw DiscError.cuts }
          let result = try AetherEngine.probe(source: .custom(reader, formatHint: "mpegts"),
            limits: .init(maxInputBytes: 8 * 1024 * 1024, timeBudget: 8), cancellation: cancel)
          return (result, first)
        } onCancel: {
          cancel.cancel()
          directory.close()
        }
        try Task.checkCancellation()
        if let error = directory.failure.error { throw error }
        guard raw.videoCodecID != 0, raw.containerFormat == "mpegts" else { throw DiscError.cuts }
        try measurements.record(id, start: first, seconds: raw.durationSeconds)
      } catch {
        try Task.checkCancellation()
        throw directory.failure.error ?? (error as? DiscError) ?? DiscError.probeFailure(error, fallback: .cuts)
      }
    }
    try validate(title)
  }
}
