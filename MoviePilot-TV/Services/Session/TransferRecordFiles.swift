import Foundation

/// 只存按整剧筛过的记录和分页对账信息。文件位于账号缓存目录，tvOS 回收后重新查询。
nonisolated struct TransferRecordFiles: Sendable {
  static let lifetime: TimeInterval = 15 * 24 * 60 * 60
  private static let io = DispatchQueue(label: "org.chantxu.MoviePilot-TV.transfer-records", qos: .utility)
  let url: URL

  struct Snapshot: Codable, Sendable {
    let checkedAt: Date
    let batch: TransferRecordQuery.Batch
    /// 文件摘要 → 上次核实该文件覆盖范围的时间。旧版仅存摘要集合，保留整理记录，重新核实范围。
    var checkedCoverage: [String: Date]?
    private enum CodingKeys: String, CodingKey {
      case checkedAt, batch
      case checkedCoverage = "coverageCheckedAt"
    }

    private static func valid(_ date: Date, at now: Date) -> Bool {
      let age = now.timeIntervalSince(date)
      return age >= 0 && age < TransferRecordFiles.lifetime
    }

    func valid(at now: Date) -> Bool {
      Self.valid(checkedAt, at: now)
    }

    /// 整剧仍可增量读取，但内存结果和磁盘预览不能跳过已经到期的核对。
    func reusable(at now: Date) -> Bool {
      valid(at: now) && checkedCoverage?.values.allSatisfy { Self.valid($0, at: now) } != false
    }

    func currentCoverage(at now: Date) -> [String: Date] {
      checkedCoverage?.filter { Self.valid($0.value, at: now) } ?? [:]
    }

    static func refreshed(
      _ fresh: TransferRecordQuery.Batch, previous: Self?, queries: [String],
      files: Set<TransferRecordQuery.Target>, previousChecks: [String: Date], at now: Date
    ) -> Self {
      guard fresh.complete else {
        return Self(
          checkedAt: previous?.checkedAt ?? now,
          batch: previous.map { fresh.retainingUncheckedRecords(from: $0.batch) } ?? fresh)
      }
      let searchedAll = fresh.searchedAll(queries)
      var checks: [String: Date] = [:]
      for file in files {
        guard let key = file.coverageKey else { continue }
        // 提前结束时，只有本轮要求精确命中的文件完成了核对，其余沿用原时间。
        checks[key] = searchedAll || file.needsRecord ? now : (previousChecks[key] ?? now)
      }
      return Self(checkedAt: now, batch: fresh, checkedCoverage: checks)
    }

    func covers(_ files: Set<TransferRecordQuery.Target>, requiringExactPath: Bool = false) -> Bool {
      // 冷启动预览和后到的服务器都不能把整剧的核对时间当作新文件的核对时间。
      guard batch.complete, files.allSatisfy({ file in
        guard let key = file.coverageKey else { return true }
        return checkedCoverage?[key] != nil
      }) else { return false }
      return batch.covers(files, requiringExactPath: requiringExactPath)
    }
  }

  func read(series: Int, now: Date) async -> Snapshot? {
    await withCheckedContinuation { continuation in
      Self.io.async {
        guard let data = try? Data(contentsOf: url) else { return continuation.resume(returning: nil) }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
          snapshot.valid(at: now),
          snapshot.batch.records.allSatisfy({ $0.belongs(toSeries: series) }) else {
          try? FileManager.default.removeItem(at: url)
          return continuation.resume(returning: nil)
        }
        continuation.resume(returning: snapshot)
      }
    }
  }

  /// 新的部分查询也能撤销已被否定的记录，但沿用旧快照的有效期，且不能作为完整查询增量续读。
  func store(_ snapshot: Snapshot) {
    Self.io.async {
      let manager = FileManager.default
      let folder = url.deletingLastPathComponent()
      guard !snapshot.batch.records.isEmpty || snapshot.batch.hasUnresolvedConflicts else {
        try? manager.removeItem(at: url)
        return
      }
      do {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        let cutoff = Date().addingTimeInterval(-Self.lifetime)
        let key = URLResourceKey.contentModificationDateKey
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [key]) where file != url {
          if let date = try? file.resourceValues(forKeys: [key]).contentModificationDate, date < cutoff {
            try? manager.removeItem(at: file)
          }
        }
      } catch {
        Logger.warning("[Playback] 整理记录缓存写入或清理失败")
      }
    }
  }

  func remove() {
    Self.io.async { try? FileManager.default.removeItem(at: url) }
  }

  /// 移除账号时，先让已提交的写入结束，避免清理后旧文件重新出现。
  static func finishWrites() { io.sync {} }
}
