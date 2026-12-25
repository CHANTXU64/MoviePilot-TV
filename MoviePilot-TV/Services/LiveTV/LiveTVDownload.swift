import Compression
import Foundation

/// 下载播放列表和节目单。地址是用户自己填的第三方服务，不带 MoviePilot 的登录信息。
/// 地址里常有账号或令牌，日志只写主机名。
nonisolated enum LiveTVDownload {
  static let playlistLimit = 30 << 20
  static let guideLimit = 150 << 20
  /// 解压后的节目单上限。
  static let unpackedGuideLimit = 600 << 20

  /// 下载到临时文件，用完由调用方删除。
  static func file(from url: URL, limit: Int) async throws -> URL {
    let destination = FileManager.default.temporaryDirectory.appending(path: "livetv-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil),
      let handle = try? FileHandle(forWritingTo: destination)
    else { throw LiveTVSourceError.unreachable }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 300
    let receiver = Receiver(handle: handle, limit: limit)
    let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.dataTask(with: URLRequest(url: url))
    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          receiver.start(task, continuation)
        }
      } onCancel: {
        task.cancel()
      }
      try Task.checkCancellation()
      return destination
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
  }

  /// 节目单常压缩成 `.gz`；是压缩文件就解开，不是就原样返回。
  static func unpackingIfNeeded(_ file: URL) throws -> URL {
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    guard let head = try input.read(upToCount: 64 << 10), let bodyStart = Gzip.bodyStart(in: head) else { return file }
    let destination = file.appendingPathExtension("xml")
    FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil)
    do {
      let output = try FileHandle(forWritingTo: destination)
      defer { try? output.close() }
      try input.seek(toOffset: UInt64(bodyStart))
      try Gzip.inflate(from: input, to: output, limit: unpackedGuideLimit)
      return destination
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error is LiveTVSourceError ? error : LiveTVSourceError.unreadableGuide
    }
  }

  /// 边收边写文件，超过上限就停。回调都在会话的串行队列上，续体只在完成回调里用一次。
  private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private let limit: Int
    private var continuation: CheckedContinuation<Void, Error>?
    private var received = 0
    private var failure: LiveTVSourceError?

    init(handle: FileHandle, limit: Int) {
      self.handle = handle
      self.limit = limit
    }

    /// 在任务启动之前交出续体，之后只有回调队列碰它。
    func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<Void, Error>) {
      self.continuation = continuation
      task.resume()
    }

    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
      if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
        failure = .refused(status: status)
      } else if response.expectedContentLength > Int64(limit) {
        failure = .tooLarge
      }
      completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      guard failure == nil else { return }
      received += data.count
      if received > limit {
        failure = .tooLarge
        dataTask.cancel()
        return
      }
      do { try handle.write(contentsOf: data) } catch {
        failure = .unreachable
        dataTask.cancel()
      }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      try? handle.close()
      if let failure {
        continuation?.resume(throwing: failure)
      } else if let error {
        let isCancelled = (error as? URLError)?.code == .cancelled
        continuation?.resume(throwing: isCancelled ? CancellationError() : LiveTVSourceError.unreachable)
      } else {
        continuation?.resume()
      }
      continuation = nil
    }
  }
}

/// 系统的 Compression 只认裸的 deflate 数据，gzip 的文件头要自己跳过。
nonisolated enum Gzip {
  /// 压缩数据的起始位置；不是 gzip 时为 nil。
  static func bodyStart(in data: Data) -> Int? {
    let bytes = [UInt8](data)
    guard bytes.count > 10, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
    let flags = bytes[3]
    var index = 10
    if flags & 4 != 0 {
      guard index + 2 <= bytes.count else { return nil }
      index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
    }
    // 原文件名和注释，各以 0 结尾。
    for flag in [UInt8(8), 16] where flags & flag != 0 {
      guard index < bytes.count, let end = bytes[index...].firstIndex(of: 0) else { return nil }
      index = end + 1
    }
    if flags & 2 != 0 { index += 2 }
    return index < bytes.count ? index : nil
  }

  static func inflate(from input: FileHandle, to output: FileHandle, limit: Int) throws {
    let capacity = 256 << 10
    let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
    defer { destination.deallocate() }
    var stream = compression_stream(
      dst_ptr: destination, dst_size: capacity, src_ptr: UnsafePointer(destination), src_size: 0, state: nil)
    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
    else { throw LiveTVSourceError.unreadableGuide }
    defer { compression_stream_destroy(&stream) }

    var written = 0
    while true {
      try Task.checkCancellation()
      let chunk = try input.read(upToCount: capacity) ?? Data()
      let isLast = chunk.isEmpty
      let finished = try chunk.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) throws -> Bool in
        if let base = buffer.bindMemory(to: UInt8.self).baseAddress { stream.src_ptr = base }
        stream.src_size = buffer.count
        repeat {
          stream.dst_ptr = destination
          stream.dst_size = capacity
          let status = compression_stream_process(&stream, isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
          guard status != COMPRESSION_STATUS_ERROR else { throw LiveTVSourceError.unreadableGuide }
          let count = capacity - stream.dst_size
          written += count
          guard written <= limit else { throw LiveTVSourceError.tooLarge }
          if count > 0 { try output.write(contentsOf: Data(bytes: destination, count: count)) }
          if status == COMPRESSION_STATUS_END { return true }
        } while stream.src_size > 0 || stream.dst_size == 0
        return false
      }
      if finished { return }
      if isLast { throw LiveTVSourceError.unreadableGuide }
    }
  }
}
