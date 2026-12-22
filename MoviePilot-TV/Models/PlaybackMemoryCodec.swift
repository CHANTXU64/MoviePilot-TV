import Foundation

/// 选轨和选版记忆各自兼容旧 JSON，各自在下次写回时压缩整份数据。
nonisolated enum PlaybackMemoryCodec {
  /// 选轨、单条目选版和整剧选版分别保留最近的记录。
  static let entryLimit = 400
  static let header = Data("MPM1".utf8)

  static func json(from data: Data) -> Data? {
    guard data.starts(with: header) else { return data }
    let payload = data.dropFirst(header.count)
    guard !payload.isEmpty else { return nil }
    return try? (Data(payload) as NSData).decompressed(using: .lzfse) as Data
  }

  static func write<T: Encodable>(
    _ value: T,
    compress: (Data) throws -> Data = { try ($0 as NSData).compressed(using: .lzfse) as Data },
    save: (Data) -> Bool
  ) -> Bool {
    do {
      let compressed = try compress(JSONEncoder().encode(value))
      guard !compressed.isEmpty else { return false }
      return save(header + compressed)
    } catch {
      Logger.warning("[Playback] 无法压缩播放记忆，保留原值")
      return false
    }
  }
}
