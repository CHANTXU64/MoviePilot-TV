import Foundation

/// 文件和旧偏好共用压缩格式，未压缩的旧 JSON 仍可直接解码。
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

  static func packed(_ json: Data) throws -> Data {
    let compressed = try (json as NSData).compressed(using: .lzfse) as Data
    guard !compressed.isEmpty else { throw CocoaError(.fileWriteUnknown) }
    return header + compressed
  }

  static func write<T: Encodable>(
    _ value: T,
    compress: (Data) throws -> Data = packed,
    save: (Data) -> Bool
  ) -> Bool {
    do {
      return try save(compress(JSONEncoder().encode(value)))
    } catch {
      Logger.warning("[Playback] 无法压缩播放记忆，保留原值")
      return false
    }
  }
}
