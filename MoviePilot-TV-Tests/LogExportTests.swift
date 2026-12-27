import Foundation
import Network
import XCTest

@testable import MoviePilot_TV

@MainActor
final class LogExportTests: XCTestCase {
  func testExportUsesSelectedFiltersBeyondListLimitWithoutReloadingList() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    let records = (0...2001).map { fixture.record("匹配-\($0)-") }
    try fixture.write(records + [
      fixture.record("低级别", level: .info), fixture.record("超出窗口", age: 3700),
      fixture.record("截止之后", age: -5),
    ])
    let model = fixture.model()
    model.timeFilter = .lastHour
    await model.reloadRecords()
    XCTAssertTrue(model.isTruncated)
    XCTAssertEqual(model.records.count, 2000)
    let before = model.records
    let request = model.makeExportRequest()
    model.levelFilter = .debug
    model.timeFilter = .last7Days
    let snapshot = try await request.load()
    XCTAssertEqual(snapshot.summary, "近 1 小时 · WARN 及以上 · 2002 条")
    let newest = try XCTUnwrap(snapshot.text.range(of: "匹配-2001-"))
    let oldest = try XCTUnwrap(snapshot.text.range(of: "匹配-0-"))
    XCTAssertLessThan(newest.lowerBound, oldest.lowerBound)
    XCTAssertFalse(snapshot.text.contains("低级别"))
    XCTAssertFalse(snapshot.text.contains("超出窗口"))
    XCTAssertFalse(snapshot.text.contains("截止之后"))
    XCTAssertEqual(model.records, before)
    XCTAssertTrue(model.isTruncated)
    XCTAssertEqual(model.timeFilter, .last7Days)
    XCTAssertEqual(model.levelFilter, .debug)
  }

  func testEmptyExportReportsStorageWarningsWithoutStartingShare() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    let store = PersistentLogStore(
      directory: fixture.directory, now: { fixture.now }, calendar: fixture.calendar, defaults: defaults)
    let model = LogViewerViewModel(store: store, now: { fixture.now }, calendar: fixture.calendar)
    let server = LogExportServer(address: .loopback)
    defer { server.stop() }

    func exportReason() async throws -> String {
      server.start(model.makeExportRequest())
      try await waitUntil { if case .preparing = server.phase { return false }; return true }
      guard case .ended(let reason) = server.phase else {
        XCTFail("没有可读记录时不应启动共享")
        return ""
      }
      return reason
    }

    let empty = try await exportReason()
    XCTAssertTrue(empty.contains("请调整筛选条件"))

    let oversized = String(repeating: "x", count: PersistentLogStore.maxRecordBytes)
    store.append(fixture.record("过大", metadata: ["data": oversized]))
    let unsaved = try await exportReason()
    XCTAssertTrue(unsaved.contains(LogStorageIssue.recordTooLarge.message))
    XCTAssertFalse(unsaved.contains("请调整筛选条件"))

    try fixture.addUnreadableDay()
    let unreadable = try await exportReason()
    XCTAssertTrue(unreadable.contains("日志读取失败，请重试。"))
    XCTAssertTrue(unreadable.contains(LogStorageIssue.recordTooLarge.message))
    XCTAssertFalse(unreadable.contains("请调整筛选条件"))
  }

  func testPartialReadIncludesWarningAndEscapesOnlyHTML() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    let message = "中文📺\r\n  </pre><script>alert('test')</script> &amp;\n\nend"
    try fixture.write([fixture.record(message, level: .error, metadata: ["z": "末\r\"尾\"", "a": "<标题>"])])
    try fixture.addUnreadableDay()
    let model = fixture.model()
    model.timeFilter = .last7Days
    model.levelFilter = .error
    let page = try await LogExportPage.prepare(model.makeExportRequest())
    let warning = LogStorageIssue.readFailed.message
    XCTAssertEqual(page.warning, warning)
    let html = String(decoding: page.html, as: UTF8.self)
    let txt = String(decoding: page.download, as: UTF8.self)
    let header = try XCTUnwrap(html.range(of: "<header>")?.upperBound)
    let buttons = try XCTUnwrap(html.range(of: "<nav>")?.lowerBound)
    XCTAssertTrue(html[header..<buttons].contains(warning))
    XCTAssertTrue(html.contains("近 7 天 · ERROR · 1 条"))
    XCTAssertTrue(txt.contains(warning))
    XCTAssertTrue(txt.contains("中文📺\n  </pre><script>alert('test')</script> &amp;\n\nend"))
    XCTAssertTrue(txt.contains("Example.swift:33 refresh()"))
    XCTAssertTrue(txt.contains("metadata\n  a: <标题>\n  z: 末\n\"尾\""))
    XCTAssertFalse(html.contains("<script>alert"))
    XCTAssertTrue(html.contains("&lt;/pre&gt;&lt;script&gt;alert(&#39;test&#39;)&lt;/script&gt; &amp;amp;"))
    XCTAssertTrue(html.contains("末\n&quot;尾&quot;"))
    XCTAssertTrue(html.contains("a: &lt;标题&gt;"))
  }

  func testAddressPrefersSystemInterfaceOrderOverEnumerationOrder() throws {
    let other = try XCTUnwrap(IPv4Address("192.168.10.1"))
    let wifi = try XCTUnwrap(IPv4Address("192.168.20.2"))
    let wired = try XCTUnwrap(IPv4Address("10.0.0.7"))
    let addresses = [("bridge0", other), ("en5", other), ("en1", wifi), ("en0", wired)]
    XCTAssertEqual(LogExportServer.preferredAddress(in: addresses, interfaces: ["en0", "en1"]), wired)
    XCTAssertEqual(LogExportServer.preferredAddress(in: addresses, interfaces: ["en1", "en0"]), wifi)
    XCTAssertEqual(LogExportServer.preferredAddress(in: addresses, interfaces: ["en9", "en1"]), wifi)
    XCTAssertNil(LogExportServer.preferredAddress(in: addresses, interfaces: ["en9"]))
    XCTAssertEqual(LogExportServer.preferredAddress(in: [("en5", other)], interfaces: []), other)
    XCTAssertNil(LogExportServer.preferredAddress(in: [("bridge0", other)], interfaces: []))
  }

  func testLoopbackServesFrozenPageAndAttachmentOnlyUntilClosed() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    try fixture.write([fixture.record("原始记录 📺")])
    let server = LogExportServer(address: .loopback)
    defer { server.stop() }
    let request = fixture.model().makeExportRequest()
    let snapshot = try await request.load()
    server.start(request)
    let url = try await readyURL(server)
    try fixture.write([fixture.record("不应出现")])
    let (html, response) = try await get(url)
    XCTAssertEqual(response.statusCode, 200)
    XCTAssertEqual(response.mimeType, "text/html")
    XCTAssertEqual(response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    let page = String(decoding: html, as: UTF8.self)
    XCTAssertTrue(page.contains("<pre id=\"log\">\(snapshot.text)</pre>"))
    XCTAssertTrue(page.contains("href=\"download\""))
    XCTAssertFalse(page.contains("<p class=\"warning\">"))
    guard case .sharing(let share) = server.phase else { return XCTFail("共享未就绪") }
    let shortURL = try XCTUnwrap(URL(string: "http://\(share.shortAddress)"))
    let (redirectedHTML, redirected) = try await get(shortURL)
    XCTAssertEqual(redirected.url, url)
    XCTAssertEqual(redirectedHTML, html)
    let download = try XCTUnwrap(URL(string: "download", relativeTo: redirected.url)?.absoluteURL)
    let (text, file) = try await get(download)
    XCTAssertEqual(file.statusCode, 200)
    XCTAssertEqual(file.mimeType, "text/plain")
    XCTAssertEqual(file.expectedContentLength, Int64(text.count))
    XCTAssertEqual(file.value(forHTTPHeaderField: "Content-Disposition"),
      "attachment; filename=\"\(snapshot.filename)\"")
    XCTAssertEqual(text, Data(snapshot.text.utf8))
    let wrongToken = url.deletingLastPathComponent().appendingPathComponent("wrong", isDirectory: true)
    for invalid in [wrongToken, url.deletingLastPathComponent().appendingPathComponent("wrong"),
                    wrongToken.appendingPathComponent("download"),
                    url.appendingPathComponent("download-extra")] {
      let (data, failure) = try await get(invalid)
      XCTAssertEqual(failure.statusCode, 404)
      XCTAssertTrue(data.isEmpty)
    }
    server.stop()
    guard case .sharing = server.phase else { return XCTFail("关窗动画期间不应切换到结束页") }
    await assertStopped(url)
  }

  func testDownloadWhileBrowserConnectionsAreWaitingForHeaders() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    let message = String(repeating: "大文件 📺", count: 4000)
    try fixture.write((0..<24).map { fixture.record("\($0) \(message)") })
    let request = fixture.model().makeExportRequest()
    let snapshot = try await request.load()
    let server = LogExportServer(address: .loopback)
    defer { server.stop() }
    server.start(request)
    let url = try await readyURL(server)
    let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(try XCTUnwrap(url.port))))
    let idle = (0..<4).map { _ in NWConnection(host: .ipv4(.loopback), port: port, using: .tcp) }
    defer { idle.forEach { $0.cancel() } }
    for connection in idle { connection.start(queue: .main) }
    try await waitUntil { idle.allSatisfy { $0.state == .ready } }
    let (data, file) = try await get(url.appendingPathComponent("download"))
    XCTAssertEqual(file.statusCode, 200)
    XCTAssertEqual(data, Data(snapshot.text.utf8))
  }

  func testExpiryClosesListenerAndRegenerationChangesToken() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    try fixture.write([fixture.record("到期")])
    let server = LogExportServer(address: .loopback, lifetime: .milliseconds(300))
    defer { server.stop() }
    let request = fixture.model().makeExportRequest()
    server.start(request)
    let url = try await readyURL(server)
    try await waitUntil { if case .ended = server.phase { return true }; return false }
    await assertStopped(url)
    server.start(request)
    let newURL = try await readyURL(server)
    XCTAssertNotEqual(url.path, newURL.path)
  }

  func testDoubleStartAndLateReadCannotReplaceNewShare() async throws {
    let fixture = try ExportLogs()
    defer { fixture.clean() }
    try fixture.write([fixture.record("旧记录")])
    let blocked = DelayedExportStore(directory: fixture.directory, now: { fixture.now }, calendar: fixture.calendar)
    defer { blocked.gate.release() }
    let request = LogViewerViewModel(store: blocked, now: { fixture.now }, calendar: fixture.calendar)
      .makeExportRequest()
    let server = LogExportServer(address: .loopback)
    defer { server.stop() }
    server.start(request)
    server.start(request)
    try await waitUntil { blocked.gate.entered }
    server.stop()
    try fixture.write([fixture.record("新记录")])
    server.start(fixture.model().makeExportRequest())
    let url = try await readyURL(server)
    blocked.gate.release()
    try await waitUntil { blocked.gate.finished }
    let (text, _) = try await get(url.appendingPathComponent("download"))
    let body = String(decoding: text, as: UTF8.self)
    XCTAssertTrue(body.contains("新记录"))
    XCTAssertFalse(body.contains("旧记录"))
    XCTAssertEqual(blocked.gate.calls, 1)
    guard case .sharing(let share) = server.phase else { return XCTFail("新共享被关闭") }
    XCTAssertEqual(share.address, url.absoluteString)
  }

  private func readyURL(_ server: LogExportServer) async throws -> URL {
    try await waitUntil { if case .preparing = server.phase { return false }; return true }
    guard case .sharing(let share) = server.phase else {
      if case .ended(let reason) = server.phase { XCTFail(reason) }
      throw URLError(.cannotConnectToHost)
    }
    return try XCTUnwrap(URL(string: share.address))
  }

  private func waitUntil(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(12)
    while !ready() {
      guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 3))
    return (data, try XCTUnwrap(response as? HTTPURLResponse))
  }

  private func assertStopped(_ url: URL) async {
    do {
      _ = try await get(url)
      XCTFail("已关闭的链接仍可访问")
    } catch let error as URLError {
      XCTAssertTrue([.cannotConnectToHost, .networkConnectionLost].contains(error.code), "\(error.code)")
    } catch { XCTFail("意外的连接错误：\(type(of: error))") }
  }
}

private struct ExportLogs: Sendable {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let now = Date(timeIntervalSince1970: 2_000_000_000)
  var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
  }

  init() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  }

  func clean() { try? FileManager.default.removeItem(at: directory) }

  @MainActor func model() -> LogViewerViewModel {
    let store = PersistentLogStore(directory: directory, now: { now }, calendar: calendar)
    return LogViewerViewModel(store: store, now: { now }, calendar: calendar)
  }

  func record(_ message: String, level: Logger.Level = .warning, age: Double = 1,
              metadata: [String: String]? = nil) -> LogRecord {
    LogRecord(id: UUID(), timestamp: now.addingTimeInterval(-age), level: level, message: message,
      fileName: "Example.swift", function: "refresh()", line: 33, metadata: metadata)
  }

  func write(_ records: [LogRecord]) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    var data = Data()
    for record in records {
      data.append(try encoder.encode(record))
      data.append(10)
    }
    try data.write(to: directory.appendingPathComponent("2033-05-18.jsonl"))
  }

  func addUnreadableDay() throws {
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("2033-05-17.jsonl"), withIntermediateDirectories: false)
  }
}

private final class DelayedExportStore: PersistentLogStore, @unchecked Sendable {
  let gate = ExportReadGate()

  override func records(matching query: LogQuery) async -> LogQueryResult {
    let result = await super.records(matching: query)
    await gate.wait()
    return result
  }
}

private final class ExportReadGate: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private var completed = false
  private var waiting: CheckedContinuation<Void, Never>?
  private var released = false

  var calls: Int { lock.withLock { count } }
  var entered: Bool { calls > 0 }
  var finished: Bool { lock.withLock { completed } }

  func wait() async {
    await withCheckedContinuation { continuation in
      lock.withLock {
        count += 1
        if released || waiting != nil {
          continuation.resume()
        } else {
          waiting = continuation
        }
      }
    }
    lock.withLock { completed = true }
  }

  func release() {
    lock.withLock {
      released = true
      waiting?.resume()
      waiting = nil
    }
  }
}
