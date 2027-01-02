import Foundation
import zlib

/// 下载播放列表和节目单。地址是用户自己填的第三方服务，不带 MoviePilot 的登录信息。
/// 地址里常有账号或令牌，日志只写主机名。
nonisolated enum LiveTVDownload {
  static let playlistLimit = 30 << 20
  static let guideLimit = 150 << 20
  /// 解压后的节目单上限。
  static let unpackedGuideLimit = 600 << 20

  /// 下载到临时文件，用完由调用方删除。
  static func file(from url: URL, limit: Int) async throws -> URL {
    try await download(from: url, limit: limit).file
  }

  static func download(from url: URL, limit: Int) async throws -> (file: URL, baseURL: URL) {
    // 节目单常经重定向分发，临时超时或中途断开只重取一次。
    do {
      return try await transfer(from: url, limit: limit)
    } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) {
      try await Task.sleep(for: .milliseconds(500))
      do { return try await transfer(from: url, limit: limit) }
      catch is URLError { throw LiveTVSourceError.unreachable }
    } catch is URLError {
      throw LiveTVSourceError.unreachable
    }
  }

  private static func transfer(from url: URL, limit: Int) async throws -> (file: URL, baseURL: URL) {
    try Task.checkCancellation()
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
        receiver.cancel()
      }
      try Task.checkCancellation()
      return (destination, task.response?.url ?? url)
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
  }

  /// 节目单常压缩成 `.gz`；是压缩文件就解开，不是就原样返回。
  static func unpackingIfNeeded(_ file: URL) throws -> URL {
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    let compressed = try input.read(upToCount: 2) == Data([0x1F, 0x8B])
    guard compressed else { return file }
    let destination = file.appendingPathExtension("xml")
    FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil)
    do {
      let output = try FileHandle(forWritingTo: destination)
      defer { try? output.close() }
      try inflate(file, to: output, limit: unpackedGuideLimit)
      return destination
    } catch {
      try? FileManager.default.removeItem(at: destination)
      try Task.checkCancellation()
      throw error as? LiveTVSourceError ?? LiveTVSourceError.unreadableGuide
    }
  }

  /// 直接流式读取 gzip，让 zlib 处理可选文件头、连续压缩块和结尾校验。
  private static func inflate(_ file: URL, to output: FileHandle, limit: Int) throws {
    guard let input = gzopen(file.path(percentEncoded: false), "rb") else { throw LiveTVSourceError.unreadableGuide }
    defer { gzclose(input) }
    var buffer = [UInt8](repeating: 0, count: 256 << 10)
    var written = 0
    while true {
      try Task.checkCancellation()
      let count = buffer.withUnsafeMutableBytes { gzread(input, $0.baseAddress, UInt32($0.count)) }
      guard count > 0 else {
        var code: Int32 = Z_OK
        gzerror(input, &code)
        guard count == 0, code == Z_OK, gzeof(input) != 0 else { throw LiveTVSourceError.unreadableGuide }
        return
      }
      written += Int(count)
      guard written <= limit else { throw LiveTVSourceError.tooLarge }
      try output.write(contentsOf: Data(buffer.prefix(Int(count))))
    }
  }

  /// 边收边写文件，超过上限就停。回调都在会话的串行队列上，续体只在完成回调里用一次。
  private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private let limit: Int
    private var continuation: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    private var pending: URLSessionDataTask?
    private var cancelled = false
    private var received = 0
    private var failure: LiveTVSourceError?

    init(handle: FileHandle, limit: Int) {
      self.handle = handle
      self.limit = limit
    }

    /// 在任务启动之前交出续体，之后只有回调队列碰它。
    func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<Void, Error>) {
      self.continuation = continuation
      let shouldCancel = lock.withLock {
        pending = task
        return cancelled
      }
      if shouldCancel { task.cancel() } else { task.resume() }
    }

    func cancel() {
      let task = lock.withLock {
        cancelled = true
        return pending
      }
      task?.cancel()
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      guard let url = request.url, MediaServerBaseURL.httpURL(url.absoluteString) != nil,
        url.user == nil, url.password == nil else { return completionHandler(nil) }
      completionHandler(request)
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
      lock.withLock { pending = nil }
      try? handle.close()
      if let failure {
        continuation?.resume(throwing: failure)
      } else if let error {
        let isCancelled = (error as? URLError)?.code == .cancelled
        continuation?.resume(throwing: isCancelled ? CancellationError() : error)
      } else {
        continuation?.resume()
      }
      continuation = nil
    }
  }
}
