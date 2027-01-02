import CryptoKit
import Foundation

/// 整理只改变文件位置。每次读取整片校验，通过后从原读指针继续交付。
nonisolated struct TrialFile: Sendable {
  /// 单次向 MoviePilot `/storage/download` 请求的上限，与蓝光目录分段保持一致。
  static let maximumChunkBytes: Int64 = MPStorageTransfer.Video.maximumLength

  let item: DiscFileItem
  let size: Int64
  private let piece: Int64
  private let pieceOffset: Int64
  private let hashes: Data

  private struct Reply: Decodable {
    let state: String
    let session_id: String?
    let source_id: String?
    let file: DiscFileItem?
    let piece_size: Int64?
    let piece_offset: Int64?
    let piece_hashes: Data?
  }

  @concurrent static func decode(_ data: Data, source: String, session: String, size: Int64) async throws -> Self? {
    let reply = try JSONDecoder().decode(Reply.self, from: data)
    if reply.state == "waiting" { return nil }
    let skip = reply.piece_offset ?? 0
    guard reply.state == "ready", reply.source_id == source, reply.session_id == session,
      let item = reply.file, item.isReadable, item.size == size, !item.path.hasSuffix("/"),
      ["mp4", "mkv"].contains((item.name as NSString).pathExtension.lowercased()),
      let piece = reply.piece_size, (1...(32 << 20)).contains(piece), piece.nonzeroBitCount == 1,
      let hashes = reply.piece_hashes, hashes.count <= 20_000_000,
      size > 0, (0..<piece).contains(skip), size <= Int64.max - skip - (32 << 20),
      (size + skip - 1) / piece + 1 == Int64(hashes.count / 20), hashes.count % 20 == 0
    else { throw URLError(.badServerResponse) }
    return Self(item: item, size: size, piece: piece, pieceOffset: skip, hashes: hashes)
  }

  @concurrent func read(at offset: Int64,
    fetch: @Sendable (Range<Int64>) async throws -> Data) async throws -> Data {
    guard offset >= 0, offset < size else { throw URLError(.badURL) }
    // 季包的首片可能从上一集开始。整理文件只含本集，首尾校验值对应插件已核实的本集片段。
    let firstPiece = (offset + pieceOffset) / piece
    let aligned = firstPiece * piece - pieceOffset
    let start = max(0, aligned)
    let end = min(aligned + max(piece, 2 << 20), size)
    // 大分片拆成多个有界区间依次读取，取消或超时后服务端只需读完当前段，拼齐后仍按整片校验。
    var bytes = Data()
    bytes.reserveCapacity(Int(end - start))
    var cursor = start
    while cursor < end {
      try Task.checkCancellation()
      let chunkEnd = min(cursor + Self.maximumChunkBytes, end)
      let chunk = try await fetch(cursor..<chunkEnd)
      guard Int64(chunk.count) == chunkEnd - cursor else { throw URLError(.cannotDecodeContentData) }
      bytes.append(chunk)
      cursor = chunkEnd
    }
    for index in stride(from: aligned, to: end, by: Int(piece)) {
      try Task.checkCancellation()
      let first = bytes.startIndex + Int(max(index, start) - start)
      let stop = bytes.startIndex + Int(min(end, index + piece) - start)
      let digest = Insecure.SHA1.hash(data: bytes[first..<stop])
      let expected = Int((index + pieceOffset) / piece) * 20
      guard digest.elementsEqual(hashes[expected..<(expected + 20)]) else {
        throw URLError(.cannotDecodeContentData)
      }
    }
    return bytes.dropFirst(Int(offset - start))
  }
}
