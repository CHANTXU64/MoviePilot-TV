import Foundation

/// 只存按整剧筛过的记录和分页对账信息。文件位于账号缓存目录，tvOS 回收后重新查询。
nonisolated struct TransferRecordFiles: Sendable {
  static let lifetime: TimeInterval = 15 * 24 * 60 * 60
  private static let io = DispatchQueue(label: "org.chantxu.MoviePilot-TV.transfer-records", qos: .utility)
  let url: URL

  struct Snapshot: Codable, Sendable {
    let checkedAt: Date
    let batch: TransferRecordQuery.Batch

    func valid(at now: Date) -> Bool {
      let age = now.timeIntervalSince(checkedAt)
      return age >= 0 && age < TransferRecordFiles.lifetime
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
