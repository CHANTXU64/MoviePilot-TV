import CryptoKit
import Foundation

/// 整理只改变文件位置。每次读取整片校验，通过后从原读指针继续交付。
nonisolated struct TrialFile: Sendable {
  let item: DiscFileItem
  let size: Int64
  private let piece: Int64
  private let hashes: Data

  private struct Reply: Decodable {
    let state: String
    let session_id: String?
    let source_id: String?
    let file: DiscFileItem?
    let piece_size: Int64?
    let piece_hashes: Data?
  }

  @concurrent static func decode(_ data: Data, source: String, session: String, size: Int64) async throws -> Self? {
    let reply = try JSONDecoder().decode(Reply.self, from: data)
    if reply.state == "waiting" { return nil }
    guard reply.state == "ready", reply.source_id == source, reply.session_id == session,
      let item = reply.file, item.isReadable, item.size == size, !item.path.hasSuffix("/"),
      ["mp4", "mkv"].contains((item.name as NSString).pathExtension.lowercased()),
      let piece = reply.piece_size, (1...(32 << 20)).contains(piece), piece.nonzeroBitCount == 1,
      let hashes = reply.piece_hashes, hashes.count <= 20_000_000,
      (size - 1) / piece + 1 == Int64(hashes.count / 20), hashes.count % 20 == 0
    else { throw URLError(.badServerResponse) }
    return Self(item: item, size: size, piece: piece, hashes: hashes)
  }

  @concurrent func read(at offset: Int64,
    fetch: @Sendable (Range<Int64>) async throws -> Data) async throws -> Data {
    guard offset >= 0, offset < size else { throw URLError(.badURL) }
    let start = offset / piece * piece
    let end = min(start + max(piece, 2 << 20), size)
    let bytes = try await fetch(start..<end)
    guard bytes.count == end - start else { throw URLError(.cannotDecodeContentData) }
    for index in stride(from: start, to: end, by: Int(piece)) {
      try Task.checkCancellation()
      let first = bytes.startIndex + Int(index - start)
      let stop = min(bytes.endIndex, first + Int(piece))
      let digest = Insecure.SHA1.hash(data: bytes[first..<stop])
      let expected = Int(index / piece) * 20
      guard digest.elementsEqual(hashes[expected..<(expected + 20)]) else {
        throw URLError(.cannotDecodeContentData)
      }
    }
    return bytes.dropFirst(Int(offset - start))
  }
}
