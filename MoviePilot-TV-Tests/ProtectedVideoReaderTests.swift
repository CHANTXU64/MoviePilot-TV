import protocol AetherEngine.IOReader
import Combine
import Foundation
import Network
import XCTest
import os

@testable import MoviePilot_TV

@MainActor
final class ProtectedVideoReaderTests: XCTestCase {
  private nonisolated final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [String]()
    var all: [String] { lock.withLock { values } }
    var ranges: [String] {
      all.map { request in
        request.split(whereSeparator: \.isNewline).first { $0.hasPrefix("range:") }.map(String.init) ?? ""
      }
    }
    func record(_ request: String) { lock.withLock { values.append(request.lowercased()) } }
  }

  private func url(_ server: PlaybackHTTPFixture) throws -> URL {
    let port = try XCTUnwrap(server.port)
    return try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/stream"))
  }

  private nonisolated static func range(
    _ request: String, data: Data, limit: Int = .max, disconnectAfter: Int? = nil
  ) -> Data {
    let range = request.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("range:") }
    guard let bounds = range?.split(separator: "=").last?.split(separator: "-", omittingEmptySubsequences: false),
      bounds.count == 2, let start = Int(bounds[0]), data.indices.contains(start),
      let last = bounds[1].isEmpty ? data.count - 1 : Int(bounds[1]), last >= start else {
      return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    let count = min(limit, min(last, data.count - 1) - start + 1)
    let end = start + count - 1
    // 断线样本声明媒体类型，避免 URLSession 在判断类型时扣住首批字节。
    let type = disconnectAfter == nil ? "" : "Content-Type: video/x-matroska\r\n"
    let fields = "HTTP/1.1 206 Partial Content\r\n\(type)Content-Range: bytes \(start)-\(end)/\(data.count)\r\n"
      + "Content-Length: \(count)\r\nConnection: close\r\n\r\n"
    return Data(fields.utf8) + data[start...end].prefix(disconnectAfter ?? count)
  }

  func testProxyRejectsOnlyFullSizeOfAnotherVersionBeforeDeliveringAnyBytes() async throws {
    for partial in [true, false] {
      let server = try await PlaybackHTTPFixture.start { request in
        if partial { return Self.range(request, data: Data(1...16), limit: 4) }
        return Data("HTTP/1.1 200 OK\r\nContent-Length: 16\r\nConnection: close\r\n\r\n".utf8) + Data(1...16)
      }
      defer { server.cancel() }
      // 4 是分段长度，16 才是完整文件大小。没有其他版本吻合时允许登记值过期。
      let cases: [(Set<Int64>, Bool)] = [([], false), ([4, 32], false), ([16, 32], true)]
      for (sizes, reject) in cases {
        let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false, otherVersionSizes: sizes)
        defer { reader.retire() }
        let (count, byte) = await Task.detached {
          var byte: UInt8 = 0
          let count = reader.read(&byte, size: 1)
          return (count, byte)
        }.value
        XCTAssertEqual(count, reject ? -1 : 1)
        XCTAssertEqual(byte, reject ? 0 : 1)
        XCTAssertEqual(reader.failure?.kind, reject ? PlaybackFailureMessage.versionMismatchKind : nil)
      }
    }
  }

  func testOnlyCurrentCredentialsCanReuseDownloadedRanges() async throws {
    for limit in [0, 32] {
      let requests = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        requests.record(request)
        let rotated = request.lowercased().contains("cookie: second")
        return Self.range(request, data: rotated ? Data(20..<40) : Data(0..<20))
      }
      defer { server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "first"],
        probeDisc: false, sharedByteLimit: limit)
      let side = try XCTUnwrap(reader.makeIndependentReader())
      await Task.detached {
        var byte: UInt8 = 0
        for i in 0..<20 {
          XCTAssertEqual(reader.read(&byte, size: 1), 1)
          XCTAssertEqual(byte, UInt8(i))
        }
        XCTAssertEqual(side.seek(offset: 5, whence: SEEK_SET), 5)
        XCTAssertEqual(side.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, 5)
        XCTAssertEqual(requests.all.count, limit == 0 ? 2 : 1)
        reader.update(headers: ["Cookie": "second"])
        XCTAssertEqual(reader.seek(offset: 4, whence: SEEK_SET), 4)
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, 24)
        XCTAssertEqual(requests.all.count, limit == 0 ? 3 : 2)
        reader.retire()
        XCTAssertEqual(side.read(&byte, size: 1), -1)
      }.value
    }
  }

  func testSharedWindowWrapsAndRequestsEvictedBytesAgain() async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Self.range(request, data: Data(0..<19), limit: 7)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "ok"],
      probeDisc: false, sharedByteLimit: 6)
    defer { reader.retire() }
    let side = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      for i in 0..<19 {
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, UInt8(i))
      }
      XCTAssertEqual(side.seek(offset: 13, whence: SEEK_SET), 13)
      for i in 13..<19 {
        XCTAssertEqual(side.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, UInt8(i))
      }
      XCTAssertEqual(side.read(&byte, size: 1), 0)
      XCTAssertEqual(requests.all.count, 3)
      XCTAssertEqual(side.seek(offset: 12, whence: SEEK_SET), 12)
      XCTAssertEqual(side.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 12)
      XCTAssertEqual(requests.all.count, 4)
    }.value
  }

  func testChangedETagDisablesSharingEvenAtSameLength() async throws {
    try await checkChangedETag(from: "\"v1\"", to: "\"v2\"")
    try await checkChangedETag(from: "W/\"v1\"", to: "W/\"v2\"")
    try await checkChangedETag(from: "W/\"v1\"", to: nil)
    try await checkChangedETag(from: nil, to: "W/\"v1\"")
  }

  private func checkChangedETag(from first: String?, to next: String?) async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      let index = requests.all.count
      let offset = request.lowercased().contains("range: bytes=0-") ? 0 : 1
      let tag = (index == 1 ? first : next).map { "ETag: \($0)\r\n" } ?? ""
      let fields = "HTTP/1.1 206 Partial Content\r\n\(tag)"
        + "Content-Range: bytes \(offset)-\(offset)/2\r\nContent-Length: 1\r\nConnection: close\r\n\r\n"
      return Data(fields.utf8) + Data([UInt8(index)])
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "ok"],
      probeDisc: false, sharedByteLimit: 8)
    defer { reader.retire() }
    let side = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      for expected in [1, 2] {
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, UInt8(expected))
      }
      XCTAssertEqual(side.seek(offset: 1, whence: SEEK_SET), 1)
      XCTAssertEqual(side.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 3)
      XCTAssertEqual(requests.all.count, 3)
    }.value
  }

  func testRotationSeekingCappedRangesAndRetiringAllReaders() async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Self.range(request, data: Data(0..<20), limit: 4)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "first"], probeDisc: false)
    let preview = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.seek(offset: 0, whence: 65536), 20)
      for i in 0..<6 {
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, UInt8(i))
      }
      reader.update(headers: ["Cookie": "second"])
      XCTAssertEqual(reader.seek(offset: -1, whence: SEEK_END), 19)
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 19)
      XCTAssertEqual(reader.read(&byte, size: 1), 0)
      XCTAssertEqual(preview.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 0)
      reader.update(headers: [:])
      XCTAssertEqual(reader.seek(offset: -8, whence: SEEK_CUR), 12)
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 12)
      reader.retire()
      XCTAssertEqual(preview.read(&byte, size: 1), -1)
      XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), -1)
      XCTAssertNil(reader.makeIndependentReader())
    }.value
    XCTAssertEqual(requests.all.count, 5)
    XCTAssertTrue(requests.all.prefix(2).allSatisfy { $0.contains("cookie: first") })
    XCTAssertTrue(requests.all.dropFirst(2).prefix(2).allSatisfy { $0.contains("cookie: second") })
    XCTAssertFalse(try XCTUnwrap(requests.all.last).contains("cookie:"))
  }

  func testProxyCookieRotationAndDeletionAffectOnlyFutureRanges() async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Self.range(request, data: Data(0..<6), limit: 2)
    }
    defer { server.cancel() }
    let url = try url(server)
    let vault = ResourceCookieVault()
    func install(_ cookie: String) throws {
      let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Set-Cookie": cookie + "; Path=/stream"]))
      vault.update(from: response, for: url)
    }
    let resource = "mp=header.eyJwdXJwb3NlIjoicmVzb3VyY2UifQ.signature"
    try install(resource)
    try install("proxy=old")
    let reader = ProtectedVideoReader(url: url, headers: ["Cookie": try XCTUnwrap(vault.cookieHeader(for: url))],
      cookieVault: vault, probeDisc: false, sharedByteLimit: 64) { _ in
        XCTFail("代理 Cookie 不能触发资源续期")
      }
    defer { reader.retire() }
    func read(_ expected: UInt8) async {
      await Task.detached {
        var byte: UInt8 = 0
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, expected)
      }.value
    }
    await read(0)
    try install("proxy=new")
    await read(1)
    XCTAssertEqual(requests.all.count, 1)
    let side = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(side.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 0)
      side.close()
    }.value
    XCTAssertEqual(requests.all.count, 2)
    await read(2)
    try install("proxy=; Expires=Thu, 01 Jan 1970 00:00:00 GMT")
    await read(3)
    XCTAssertEqual(requests.all.count, 3)
    await read(4)
    let logged = requests.all
    XCTAssertEqual(logged.count, 4)
    XCTAssertTrue(logged.allSatisfy { $0.contains(resource.lowercased()) })
    XCTAssertTrue(logged.first?.contains("proxy=old") == true)
    XCTAssertTrue(logged.dropFirst().first?.contains("proxy=new") == true)
    XCTAssertFalse(try XCTUnwrap(logged.last).contains("proxy="))
  }

  func testHeaderlessEmbySTRMRejectsRedirectBeforeContactingTarget() async throws {
    let requests = Requests()
    let destination = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Self.range(request, data: Data(0..<8))
    }
    defer { destination.cancel() }
    let target = try url(destination)
    let origin = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Data("HTTP/1.1 302 Found\r\nLocation: \(target)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { origin.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var failure: PlaybackFailure?
    let listener = player.observe { event, _ in
      if case .failed(let value) = event { failure = value }
    }
    defer { listener.cancel() }
    // 首站由本机替身扮演，第二站必须在发出请求前被拒绝。
    player.load(.init(media: .url(try url(origin)), checksSTRMRedirects: true),
      startTime: nil, selection: .init())
    for _ in 0..<300 where failure == nil { try await Task.sleep(for: .milliseconds(10)) }
    let refusal = try XCTUnwrap(failure)
    XCTAssertEqual(refusal.underlyingCode, 302)
    XCTAssertTrue(PlaybackFailureMessage.canTryNextRoute(refusal, fromDirectSTRM: true))
    XCTAssertEqual(requests.all.count, 1)
  }

  func testSTRMPreviewRejectsRedirectWithoutPoisoningMainReader() async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      if request.contains("GET /unexpected ") { return Self.range(request, data: Data(0..<8)) }
      return Data("HTTP/1.1 307 Temporary Redirect\r\nLocation: /unexpected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
      strmPolicy: .init(firstByteTimeout: 3, sizeProbeTimeout: 2))
    defer { reader.retire() }
    let preview = try XCTUnwrap(reader.makeIndependentReader() as? ProtectedVideoReader)
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(preview.read(&byte, size: 1), -1)
    }.value
    XCTAssertEqual(preview.failure?.underlyingCode, 307)
    XCTAssertNil(reader.failure)
    XCTAssertEqual(requests.all.count, 1)
  }

  func testSTRMOpenRetriesOnceThenReturnsToServerWithinBudget() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.release("stream"); server.cancel() }
    server.hold("stream")
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
      strmPolicy: .init(firstByteTimeout: 0.25, sizeProbeTimeout: 0.25))
    defer { reader.retire() }
    let start = ContinuousClock.now
    let result = await Task.detached { reader.seek(offset: 0, whence: 65536) }.value
    XCTAssertEqual(result, -1)
    XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(450))
    XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    XCTAssertEqual(reader.failure?.underlyingCode, NSURLErrorTimedOut)
  }

  func testSTRMStartupResumesStalledBodyAtNextByteAndStopsBoundingAfterFrame() async throws {
    let requests = Requests()
    let (hold, release) = AsyncStream<Void>.makeStream()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      let offset: Int
      switch requests.all.count {
      case 1: offset = 0
      case 2: offset = 4096
      case 3: offset = 4100
      default: offset = 8192
      }
      let end = offset == 4096 ? offset + 7 : offset + 3
      let headers = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\n"
        + "Content-Range: bytes \(offset)-\(end)/50000000\r\nContent-Length: \(end - offset + 1)\r\nConnection: close\r\n\r\n"
      return Data(headers.utf8) + Data((offset..<(offset + 4)).map { UInt8(truncatingIfNeeded: $0) })
    } beforeClosing: {
      for await _ in hold {}
    }
    defer { release.finish(); server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
      strmPolicy: .init(firstByteTimeout: 0.25, sizeProbeTimeout: 0.5))
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(reader.seek(offset: 4096, whence: SEEK_SET), 4096)
      let start = ContinuousClock.now
      for expected in UInt8(0)..<8 {
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, expected)
      }
      XCTAssertLessThan(start.duration(to: .now), .seconds(2))
      reader.didPresentFirstFrame()
      XCTAssertEqual(reader.seek(offset: 8192, whence: SEEK_SET), 8192)
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
    }.value
    XCTAssertNil(reader.failure)
    XCTAssertEqual(requests.ranges, [
      "range: bytes=0-", "range: bytes=4096-33558527", "range: bytes=4100-", "range: bytes=8192-",
    ])
  }

  func testSTRMFirstFrameReleasesPendingStartupRetryDeadline() async throws {
    let requests = Requests()
    let retryStarted = expectation(description: "收到从未读字节开始的起播续取")
    let sendBody = DispatchSemaphore(value: 0)
    let (hold, release) = AsyncStream<Void>.makeStream()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      if requests.all.count == 1 {
        return Self.range(request, data: Data(0..<8), disconnectAfter: 4)
      }
      retryStarted.fulfill()
      _ = sendBody.wait(timeout: .now() + 4)
      return Self.range(request, data: Data(0..<8))
    } beforeClosing: {
      for await _ in hold {}
    }
    defer { sendBody.signal(); release.finish(); server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
      strmPolicy: .init(firstByteTimeout: 0.25, sizeProbeTimeout: 0.5))
    defer { reader.retire() }
    let read = Task.detached {
      var bytes: [UInt8] = []
      var byte: UInt8 = 0
      while reader.read(&byte, size: 1) == 1 { bytes.append(byte) }
      return bytes
    }
    await fulfillment(of: [retryStarted], timeout: 2)
    reader.didPresentFirstFrame()
    // 首帧来自已经交付的四个字节。等原续取期限过去，再放行同一个请求。
    try await Task.sleep(for: .milliseconds(700))
    sendBody.signal()
    let bytes = await read.value
    XCTAssertEqual(bytes, Array(0..<8))
    XCTAssertNil(reader.failure)
    XCTAssertEqual(requests.ranges, ["range: bytes=0-", "range: bytes=4-"])
  }

  func testSTRMStartupSecondRangeWithoutBodyExhaustsOneRetry() async throws {
    let requests = Requests()
    let (hold, release) = AsyncStream<Void>.makeStream()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Self.range(request, data: Data(0..<32), disconnectAfter: requests.all.count == 1 ? 4 : 0)
    } beforeClosing: {
      for await _ in hold {}
    }
    defer { release.finish(); server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
      strmPolicy: .init(firstByteTimeout: 0.25, sizeProbeTimeout: 0.25))
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(reader.seek(offset: 12, whence: SEEK_SET), 12)
      let start = ContinuousClock.now
      XCTAssertEqual(reader.read(&byte, size: 1), -1)
      XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }.value
    XCTAssertEqual(requests.ranges, ["range: bytes=0-", "range: bytes=12-", "range: bytes=12-"])
    let failure = try XCTUnwrap(reader.failure)
    XCTAssertEqual(failure.underlyingCode, NSURLErrorTimedOut)
    XCTAssertTrue(PlaybackFailureMessage.canTryNextRoute(failure, fromDirectSTRM: true))
  }

  func testProtectedPlayerReportsRedirectAndRefusalWithoutAddressesOrCredentials() async throws {
    let requests = Requests()
    let destination = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { destination.cancel() }
    let target = try url(destination).appendingPathComponent("redirect-secret")
    let origin = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Data("HTTP/1.1 302 Found\r\nLocation: \(target)?token=url-secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { origin.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    let address = try url(origin).appendingPathComponent("origin-secret")
    player.load(.init(media: .url(address), headers: ["Cookie": "test=cookie-secret", "X-Plex-Token": "header-secret"]),
                startTime: nil, selection: .init())
    for _ in 0..<300 where !lines.contains(where: { $0.contains("起播 失败") }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(requests.all.count, 2)
    XCTAssertTrue(requests.all.first?.contains("header-secret") == true)
    XCTAssertFalse(requests.all.last?.contains("header-secret") == true)
    let summary = try XCTUnwrap(lines.first { $0.contains("起播 失败") })
    XCTAssertTrue(summary.contains("片源响应 1 次，重定向 1 次") && summary.contains("ProtectedRead"))
    XCTAssertTrue(summary.contains("HTTP 403") && summary.contains("ms"))
    XCTAssertEqual(lines.filter { $0.contains("响应异常") && $0.contains("HTTP 403") }.count, 1)
    for _ in 0..<200 where lines.filter({ $0.contains("请求至响应=") }).count < 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    let metrics = lines.filter { $0.contains("请求至响应=") }
    XCTAssertEqual(metrics.count, 2, "\(lines)")
    XCTAssertTrue(metrics.first?.contains("HTTP 302") == true)
    XCTAssertTrue(metrics.last?.contains("HTTP 403") == true)
    XCTAssertFalse(lines.contains { $0.contains("-999") }, "收到拒绝响应后取消不再报一次网络错误")
    for secret in ["127.0.0.1", "origin-secret", "redirect-secret", "url-secret", "cookie-secret", "header-secret"] {
      XCTAssertFalse(lines.joined().contains(secret))
    }
  }

  func testRedirectDropsSecretsAndForeign401DoesNotRenew() async throws {
    let requests = Requests()
    let destination = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { destination.cancel() }
    let url = try url(destination)
    let origin = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Data("HTTP/1.1 302 Found\r\nLocation: \(url)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { origin.cancel() }
    let reader = ProtectedVideoReader(url: try self.url(origin),
      headers: ["Cookie": "only-here", "Authorization": "Bearer only-here", "X-Plex-Token": "only-here",
        "X-Emby-Token": "only-here", "X-Other": "only-here", "X-API-Key": "only-here", "uSeR-AgEnT": "PlaybackFixture/1"],
      probeDisc: false) { _ in
        XCTFail("不能用其他站点的 401 刷新 MoviePilot 凭据")
      }
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), -1)
    }.value
    XCTAssertEqual(requests.all.count, 2)
    XCTAssertTrue(try XCTUnwrap(requests.all.first).contains("cookie: only-here"))
    XCTAssertTrue(try XCTUnwrap(requests.all.first).contains("x-api-key: only-here"))
    let last = try XCTUnwrap(requests.all.last)
    XCTAssertTrue(last.contains("range: bytes=0-"))
    XCTAssertTrue(last.contains("user-agent: playbackfixture/1"))
    XCTAssertFalse(last.contains("only-here"))
    XCTAssertEqual(reader.failure?.underlyingCode, 401)
    XCTAssertFalse(PlaybackFailureMessage.canTryNextRoute(try XCTUnwrap(reader.failure)))
  }

  func testRejectsWrongOffsetAndRenewalOnlyFollowsOrigin401() async throws {
    let challenges = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      if request.lowercased().contains("cookie: old") {
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/12\r\nContent-Length: 2\r\nConnection: close\r\n\r\nab".utf8)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      challenges.record("401")
    }
    defer { reader.retire() }
    let preview = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(preview.read(&byte, size: 1), -1)
      XCTAssertEqual(reader.read(&byte, size: 1), -1)
    }.value
    XCTAssertEqual(challenges.all, ["401"])
    let other = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "new"], probeDisc: false)
    defer { other.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(other.seek(offset: 6, whence: SEEK_SET), 6)
      XCTAssertEqual(other.read(&byte, size: 1), -1)
    }.value
    XCTAssertEqual(other.failure?.kind, "sourceFabricatesRanges")
  }

  func testCancelUnblocksSizeProbeAndReaderCanBeReused() async throws {
    let started = expectation(description: "收到第一条请求")
    let release = DispatchSemaphore(value: 0)
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      if requests.all.count == 1 {
        started.fulfill()
        _ = release.wait(timeout: .now() + 4)
      }
      return Self.range(request, data: Data(0..<20))
    }
    defer { server.cancel() }
    var lines: [String] = []
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "value"], probeDisc: false,
      diagnostics: diagnostics)
    defer { reader.retire() }
    let first = Task.detached { reader.seek(offset: 0, whence: 65536) }
    await fulfillment(of: [started], timeout: 2)
    reader.cancel()
    let cancelled = await first.value
    release.signal()
    XCTAssertEqual(cancelled, -1)
    let next = await Task.detached { reader.seek(offset: 0, whence: 65536) }.value
    XCTAssertEqual(next, 20)
    for _ in 0..<200 where !lines.contains(where: { $0.contains("-999") }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(lines.filter { $0.contains("HTTP 无响应") && $0.contains("-999") }.count, 1)
    XCTAssertNil(reader.failure)
  }

  func testSeekingClosesLongRangeWithTimingButNoCancellationWarning() async throws {
    let (hold, release) = AsyncStream<Void>.makeStream()
    let server = try await PlaybackHTTPFixture.start { request in
      Self.range(request, data: Data(0..<64), disconnectAfter: 8)
    } beforeClosing: {
      for await _ in hold {}
    }
    defer { release.finish(); server.cancel() }
    var lines: [String] = []
    let timed = expectation(description: "收到旧 Range 的连接耗时")
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in
      lines.append(line)
      if line.contains("HTTP 206") && line.contains("请求至响应=") { timed.fulfill() }
    }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"], probeDisc: false,
      diagnostics: diagnostics)
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(reader.seek(offset: 42, whence: SEEK_SET), 42)
    }.value
    await fulfillment(of: [timed], timeout: 3)
    XCTAssertFalse(lines.contains { $0.contains("请求结束") })
    XCTAssertNil(reader.failure)
  }

  func testFastResumeBoundsOnlyTheInitialProtectedRequest() async throws {
    let original = UserDefaults.standard.object(forKey: "playbackTuning")
    defer { UserDefaults.standard.set(original, forKey: "playbackTuning") }
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let video = try Data(contentsOf: fixture)
    let cases: [(enabled: Bool, start: Double?, range: String)] = [
      (true, nil, "range: bytes=0-"), (true, 0, "range: bytes=0-"),
      (false, 2, "range: bytes=0-"), (true, 2, "range: bytes=0-4194303"),
    ]
    for sample in cases {
      PlaybackTuning(fastStart: sample.enabled).save()
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        XCTAssertTrue(request.lowercased().contains("cookie: fixture"))
        return Self.range(request, data: video)
      }
      defer { server.cancel() }
      let player = AetherPlayer()
      defer { player.stop() }
      player.load(.init(media: .url(try url(server)), headers: ["Cookie": "fixture"]),
        startTime: sample.start, selection: TrackSelectionPolicy())
      for _ in 0..<500 where !player.isPlaybackReady { try await Task.sleep(for: .milliseconds(20)) }
      XCTAssertTrue(player.isPlaybackReady)
      XCTAssertEqual(log.ranges.first, sample.range, "\(sample)")
    }
  }

  func testBoundedHeadContinuesAtNextByteAndDoesNotLimitRewindsOrOtherReaders() async throws {
    let head = 4 << 20
    let video = Data(repeating: 1, count: head) + Data([2, 3])
    let log = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      return Self.range(request, data: video, limit: log.all.count > 2 ? 1 : .max)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"],
      probeDisc: false, boundsInitialFetch: true)
    defer { reader.retire() }
    let preview = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      XCTAssertEqual(reader.seek(offset: 0, whence: 65536), Int64(video.count))
      var chunk = [UInt8](repeating: 0, count: 65536)
      var total = 0
      while total < head {
        let count = reader.read(&chunk, size: 65536)
        guard count > 0 else { return XCTFail("首段在 \(total) 字节处中断") }
        total += Int(count)
      }
      XCTAssertEqual(total, head)
      var byte: UInt8 = 0
      for expected: UInt8 in [2, 3] {
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, expected)
      }
      XCTAssertEqual(reader.read(&byte, size: 1), 0)
      XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), 0)
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 1)
      XCTAssertEqual(preview.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 1)
    }.value
    XCTAssertEqual(log.ranges, ["range: bytes=0-4194303", "range: bytes=4194304-", "range: bytes=0-", "range: bytes=0-"])
  }

  func testPlayerOpensAndSeeksProtectedVideo() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let video = try Data(contentsOf: fixture)
    let server = try await PlaybackHTTPFixture.start { request in
      XCTAssertTrue(request.lowercased().contains("cookie: fixture"))
      return Self.range(request, data: video)
    }
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    player.load(.init(media: .url(try url(server)), headers: ["Cookie": "fixture"]),
      startTime: nil, selection: TrackSelectionPolicy())
    for _ in 0..<500 where !player.isPlaybackReady { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(player.isPlaybackReady)
    XCTAssertEqual(player.audioTracks.count, 2)
    XCTAssertNotEqual(try XCTUnwrap(player.readMediaInfo()?.sourceBytes), "—", "自定义读取器的源端字节数应传给媒体信息面板")
    XCTAssertNotNil(player.readMediaInfo()?.downloadSpeed)
    let sought = await player.seek(to: 2)
    XCTAssertTrue(sought)
  }

  func testDownloadSpeedShowsReceivedBytesThenGoesIdle() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    // 片尾加 1 MiB 的 EBML Void，让真实读取器能在解封装就绪之后继续接收同一响应。
    let video = try Data(contentsOf: fixture) + Data([0xEC, 0x10, 0x10, 0x00, 0x00]) + Data(count: 1 << 20)
    let tailSize = 512 * 1024
    let (gate, release) = AsyncStream<Void>.makeStream()
    let server = try await PlaybackHTTPFixture.start(
      responseForRequest: { Self.range($0, data: video) },
      heldTail: (tailSize, { for await _ in gate {} }))
    defer { release.finish(); server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    player.load(.init(media: .url(try url(server)), headers: ["Cookie": "fixture"]),
      startTime: nil, selection: .init(), autoplay: false)
    let prefix = Int64(video.count - tailSize)
    let total = Int64(video.count).formattedBytes()
    func waitForInfo(line: UInt = #line, matching matches: (PlaybackMediaInfo) -> Bool) async throws -> PlaybackMediaInfo {
      for _ in 0..<250 {
        if let info = player.readMediaInfo(), matches(info) { return info }
        try await Task.sleep(for: .milliseconds(20))
      }
      let info = player.readMediaInfo()
      let message = "等待下载读数超时，已读取 \(info?.sourceBytes ?? "—")，速度 \(info?.downloadSpeed ?? "—")"
      return try XCTUnwrap(info.flatMap { matches($0) ? $0 : nil }, message, line: line)
    }
    // 读取器的累计量会先于引擎采样更新。等首段已计入速率基线后再放行尾包。
    let baseline = try await waitForInfo { player.sampledSourceBytesForTesting == prefix && $0.downloadSpeed == "—" }
    XCTAssertEqual(baseline.sourceBytes, prefix.formattedBytes())
    release.finish()
    let active = try await waitForInfo { $0.sourceBytes == total && $0.downloadSpeed?.hasSuffix(" Mbps") == true }
    XCTAssertEqual(active.sourceBytes, total)
    let speed = try XCTUnwrap(active.downloadSpeed)
    XCTAssertTrue(speed.hasSuffix(" Mbps"), speed)
    let mbps = try Double(String(speed.dropLast(" Mbps".count)), format: .number)
    XCTAssertGreaterThan(mbps, 0)
    XCTAssertLessThanOrEqual(mbps, 4.3, "每秒采样，最后 512 KiB 不应混入首包或本机传输量")
    let idle = try await waitForInfo { $0.downloadSpeed == "—" }
    XCTAssertEqual(idle.downloadSpeed, "—")
    XCTAssertEqual(idle.sourceBytes, total)
  }

  private nonisolated static func wholeFile(_ data: Data) -> Data {
    Data("HTTP/1.1 200 OK\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data
  }

  func testSTRMCold200AllowsPlayerToResumeAndSeek() async throws {
    let original = UserDefaults.standard.object(forKey: "playbackTuning")
    defer { UserDefaults.standard.set(original, forKey: "playbackTuning") }
    PlaybackTuning(fastStart: false).save()
    let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let video = try Data(contentsOf: file)
    let log = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      return log.all.count == 1 ? Self.wholeFile(video) : Self.range(request, data: video)
    }
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    player.load(.init(media: .url(try url(server)), firstByteTimeout: 3, sizeProbeTimeout: 2,
      checksSTRMRedirects: true), startTime: 2, selection: .init(), autoplay: false)
    for _ in 0..<500 where !player.isPlaybackReady { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(player.isPlaybackReady)
    XCTAssertTrue(player.isSeekable)
    XCTAssertGreaterThan(player.position, 1, "起播不能丢掉已有的续播位置")
    XCTAssertEqual(log.ranges.filter { $0 == "range: bytes=1-1" }.count, 1)
    let sought = await player.seek(to: 1)
    XCTAssertTrue(sought)
  }

  func testSTRMCold200ConfirmsOffsetWithoutMixingProbeBytesIntoPlayback() async throws {
    let file = Data(0..<16)
    let log = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      return log.all.count == 1 ? Self.wholeFile(file) : Self.range(request, data: file)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false, strmPolicy: .init())
    defer { reader.retire() }
    try await Task.detached {
      XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), 0)
      XCTAssertEqual(reader.seek(offset: 0, whence: 65536), 16)
      var byte: UInt8 = 255
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 0)
      let preview = try XCTUnwrap(reader.makeIndependentReader())
      XCTAssertEqual(preview.seek(offset: 12, whence: SEEK_SET), 12)
      XCTAssertEqual(preview.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 12)
      XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), 0)
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 0)
    }.value
    XCTAssertEqual(log.ranges, ["range: bytes=0-", "range: bytes=1-1", "range: bytes=12-", "range: bytes=0-"])
  }

  func testSTRMBoundedWholeFileRewindsFromCacheWithoutProbe() async throws {
    let log = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      return Self.wholeFile(Data(0..<16))
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
      sharedByteLimit: 16, boundsInitialFetch: true, strmPolicy: .init())
    defer { reader.retire() }
    await Task.detached {
      XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), 0)
      var byte: UInt8 = 255
      for offset: Int64 in [13, 3, 0] {
        XCTAssertEqual(reader.seek(offset: offset, whence: SEEK_SET), offset)
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(byte, UInt8(offset))
      }
    }.value
    XCTAssertEqual(log.ranges, ["range: bytes=0-4194303"])
  }

  func testSTRMInvalidRangeConfirmationKeepsOriginalStream() async throws {
    let file = Data(0..<16)
    for answer in [
      Self.wholeFile(file),
      Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/16\r\nContent-Length: 1\r\n\r\nx".utf8),
      Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 1-1/20\r\nContent-Length: 1\r\n\r\nx".utf8),
      Data("HTTP/1.1 302 Found\r\nLocation: /blocked\r\nContent-Length: 0\r\n\r\n".utf8),
      Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8),
    ] {
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        return log.all.count == 1 ? Self.wholeFile(file) : answer
      }
      defer { server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false, strmPolicy: .init())
      defer { reader.retire() }
      await Task.detached {
        XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), -1)
        XCTAssertNil(reader.makeIndependentReader())
        XCTAssertEqual(reader.seek(offset: 0, whence: 65536), 16)
        for expected in file {
          var byte: UInt8 = 255
          XCTAssertEqual(reader.read(&byte, size: 1), 1)
          XCTAssertEqual(byte, expected)
        }
      }.value
      XCTAssertEqual(log.ranges, ["range: bytes=0-", "range: bytes=1-1"])
      XCTAssertNil(reader.failure)
    }
  }

  func testSTRMRangeConfirmationTimeoutAndCancellation() async throws {
    for cancel in [false, true] {
      let began = expectation(description: "收到单字节补探")
      let release = DispatchSemaphore(value: 0)
      let server = try await PlaybackHTTPFixture.start { request in
        if request.lowercased().contains("range: bytes=1-1") {
          began.fulfill()
          _ = release.wait(timeout: .now() + 3)
          return Self.range(request, data: Data(0..<16))
        }
        return Self.wholeFile(Data(0..<16))
      }
      defer { release.signal(); server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: [:], probeDisc: false,
        strmPolicy: .init(firstByteTimeout: 3, sizeProbeTimeout: cancel ? 2 : 0.25))
      defer { reader.retire() }
      let pending = Task.detached { reader.seek(offset: 0, whence: SEEK_SET) }
      await fulfillment(of: [began], timeout: 1)
      let start = ContinuousClock.now
      if cancel { reader.cancel() }
      let result = await pending.value
      XCTAssertEqual(result, -1)
      XCTAssertLessThan(start.duration(to: .now), .seconds(1))
      XCTAssertNil(reader.failure)
      if !cancel {
        await Task.detached {
          var byte: UInt8 = 255
          XCTAssertEqual(reader.read(&byte, size: 1), 1)
          XCTAssertEqual(byte, 0)
        }.value
      }
    }
  }

  func testServerIgnoringRangesIsForwardOnlyAndCanStreamPastTheBufferLimit() async throws {
    let bytes = Data(repeating: 0x31, count: 6 << 20)
    let server = try await PlaybackHTTPFixture.start { _ in
      Data("HTTP/1.1 200 OK\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n".utf8) + bytes
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"], probeDisc: false)
    defer { reader.retire() }
    await Task.detached {
      XCTAssertEqual(reader.seek(offset: 0, whence: SEEK_SET), -1)
      XCTAssertNil(reader.makeIndependentReader())
      var chunk = [UInt8](repeating: 0, count: 65536)
      var total = 0
      while true {
        let count = reader.read(&chunk, size: 65536)
        guard count > 0 else { XCTAssertEqual(count, 0); break }
        XCTAssertEqual(chunk[0], 0x31)
        total += Int(count)
      }
      XCTAssertEqual(total, bytes.count)
    }.value
  }

  func testPlayerRefusesDisguisedPlaylistWithoutFollowingItAndPreservesHTTPFailure() async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      if request.contains("GET /stream ") {
        return Self.range(request, data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nsegment.ts\n#EXT-X-ENDLIST\n".utf8))
      }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var failure: PlaybackFailure?
    let observation = player.observe { event, _ in
      if case .failed(let error) = event { failure = error }
    }
    defer { observation.cancel() }
    let url = try url(server)
    for target in [url, url.appendingPathComponent("401")] {
      failure = nil
      player.load(.init(media: .url(target), headers: ["Cookie": "fixture"]),
        startTime: nil, selection: TrackSelectionPolicy())
      for _ in 0..<500 where failure == nil { try await Task.sleep(for: .milliseconds(20)) }
      XCTAssertNotNil(failure)
    }
    XCTAssertFalse(requests.all.contains { $0.contains("segment.ts") })
    XCTAssertEqual(failure?.kind, "sourceRefused")
    XCTAssertEqual(failure?.underlyingCode, 401)
  }
}

extension ProtectedVideoReaderTests {
  func testRenewalResumesPendingReadAndUpdatesNewCursors() async throws {
    let challenge = expectation(description: "收到续期请求")
    let calls = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      calls.record(request)
      if request.lowercased().contains("cookie: new") { return Self.range(request, data: Data(0..<16)) }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let timed = expectation(description: "续期后仍能记录 401 的耗时")
    let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in
      if line.contains("HTTP 401") && line.contains("请求至响应=") { timed.fulfill() }
    }
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false,
      diagnostics: diagnostics) { _ in
        challenge.fulfill()
        for await _ in gate { break }
      }
    defer { reader.retire() }
    let first = Task.detached {
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }
    await fulfillment(of: [challenge], timeout: 2)
    // 资源探测在第 4 秒成功，仍在 /user/current 的等待时间内。
    try await Task.sleep(for: .seconds(4))
    reader.update(headers: ["Cookie": "new"])
    release.finish()
    let count = await first.value
    XCTAssertEqual(count, 1, "首次读取在续期期间就失败")
    let second = await Task.detached {
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }.value
    XCTAssertEqual(second, 1, "换头后同一个读取器仍不能继续")
    XCTAssertGreaterThanOrEqual(calls.all.count, 2, "没有用新凭据请求")
    let preview = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(preview.read(&byte, size: 1), 1, "新读指针能用新凭据")
    }.value
    XCTAssertTrue(calls.all.last?.contains("cookie: new") == true)
    await fulfillment(of: [timed], timeout: 3)
  }

  func testRedirectBackToOriginCannotRestoreCredentialsOrRenew() async throws {
    let log = Requests()
    let bounce = OSAllocatedUnfairLock<URL?>(initialState: nil)
    let challenges = Requests()
    let hop = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      guard let back = bounce.withLock({ $0 }) else { return Data() }
      return Data("HTTP/1.1 302 Found\r\nLocation: \(back)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { hop.cancel() }
    let outside = try url(hop)
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      if request.contains("/back ") {
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return Data("HTTP/1.1 302 Found\r\nLocation: \(outside)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let start = try url(server)
    bounce.withLock { $0 = start.appendingPathComponent("back") }
    let vault = ResourceCookieVault()
    vault.update(from: try XCTUnwrap(HTTPURLResponse(url: start, statusCode: 200, httpVersion: nil,
      headerFields: ["Set-Cookie": "fake=current; Path=/"])), for: start)
    let headers = ["Cookie": "fake=old", "X-Plex-Token": "fake", "Authorization": "Bearer fake",
      "User-Agent": "PlaybackFixture/2"]
    let reader = ProtectedVideoReader(url: start, headers: headers, cookieVault: vault, probeDisc: false) { _ in
      challenges.record("401")
    }
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), -1)
    }.value
    XCTAssertEqual(log.all.count, 3)
    guard log.all.count == 3 else { return }
    XCTAssertTrue(log.all[0].contains("cookie: fake=current"))
    XCTAssertTrue(log.all.allSatisfy { $0.contains("user-agent: playbackfixture/2") })
    XCTAssertFalse(log.all[1].contains("fake"))
    XCTAssertFalse(log.all[2].contains("cookie: fake"), "跳回重发 Cookie")
    XCTAssertFalse(log.all[2].contains("x-plex-token: fake"), "跳回重发 Plex Token")
    XCTAssertFalse(log.all[2].contains("authorization: bearer fake"), "跳回重发 Authorization")
    XCTAssertTrue(challenges.all.isEmpty, "跳回误发续期")
  }
}

extension ProtectedVideoReaderTests {
  @MainActor private final class ImmediateRenewal: PlaybackRouteCredentials {
    var headers = ["Cookie": "old"]
    var onChange: (@MainActor ([String: String]) -> Void)?
    var isActive = true
    var isReady = true
    var needsRenewal = false
    var count = 0
    func beforeResume() async {}
    func refused(_ status: Int, forCurrentHeaders: Bool) -> SharedAttempt<Void>? {
      guard status == 401, forCurrentHeaders else { return nil }
      count += 1
      headers = ["Cookie": "new"]
      onChange?(headers)
      return nil
    }
    func stop() { isActive = false }
  }

  func testPlayerRecoversOrigin401DuringProbeWithoutReopening() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let video = try Data(contentsOf: fixture)
    let calls = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      calls.record(request)
      if request.lowercased().contains("cookie: new") { return Self.range(request, data: video) }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let player = AetherPlayer()
    let credentials = ImmediateRenewal()
    player.routeCredentials = credentials
    credentials.onChange = { [weak player] in player?.updateRequestHeaders($0) }
    defer { player.stop() }
    var failure: PlaybackFailure?
    let observation = player.observe { event, _ in
      if case .failed(let error) = event { failure = error }
    }
    defer { observation.cancel() }
    let address = try url(server)
    player.load(.init(media: .url(address), headers: credentials.headers), startTime: nil, selection: TrackSelectionPolicy())
    for _ in 0..<500 where (!player.isPlaybackReady && failure == nil) || credentials.count == 0 {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(credentials.count, 1)
    XCTAssertEqual(player.loadedPayload?.headers["Cookie"], "new")
    XCTAssertNil(failure, "原站401后已即时更新凭据，当前载入却失败")
    XCTAssertTrue(calls.all.contains { $0.contains("cookie: new") }, "引擎没有尝试用新凭据读")
    XCTAssertTrue(player.isPlaybackReady)
  }

  func testLate401UsesAlreadyRotatedCookieAtUnreadOffset() async throws {
    let pending = expectation(description: "旧凭据发出的第二个 Range")
    let release = DispatchSemaphore(value: 0)
    let requests = Requests()
    let renewed = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      if request.lowercased().contains("range: bytes=4-"), request.lowercased().contains("cookie: old") {
        pending.fulfill()
        _ = release.wait(timeout: .now() + 5)
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return Self.range(request, data: Data(0..<8), limit: 4)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      renewed.record("401")
    }
    defer { reader.retire() }
    let result = Task.detached {
      var byte: UInt8 = 0
      var values = [UInt8]()
      while reader.read(&byte, size: 1) == 1 { values.append(byte) }
      return values
    }
    await fulfillment(of: [pending], timeout: 3)
    reader.update(headers: ["Cookie": "new"])
    release.signal()
    let data = await result.value
    XCTAssertTrue(renewed.all.isEmpty, "过时的拒绝不能刷新新票")
    XCTAssertEqual(data, Array(0..<8), "新头已到达，仍必须在同一位置继续")
    XCTAssertEqual(requests.all.count, 3)
  }

  func testNetworkDisconnectResumesWithoutSkippingOrDuplicatingBytes() async throws {
    let requests = Requests()
    let (consumed, consumption) = AsyncStream.makeStream(of: Void.self)
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Self.range(request, data: Data(0..<16), disconnectAfter: requests.all.count == 1 ? 12 : nil)
    } beforeClosing: {
      for await _ in consumed {}
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "value"], probeDisc: false)
    defer { reader.retire() }
    let values = await Task.detached {
      defer { consumption.finish() }
      var seen = [UInt8]()
      var byte: UInt8 = 0
      while reader.read(&byte, size: 1) == 1 {
        seen.append(byte)
        // 读完首轮的 12 字节才让服务端断开。
        if seen.count == 12 { consumption.finish() }
      }
      return seen
    }.value
    XCTAssertEqual(values, Array(0..<16), "连接首轮少发四字节，服务端支持按偏移恢复")
    XCTAssertEqual(requests.all.count, 2)
    XCTAssertTrue(try XCTUnwrap(requests.all.last).contains("range: bytes=12-"))
    XCTAssertNil(reader.failure)
  }
}

extension ProtectedVideoReaderTests {
  func testPlayerRecoversTruncatedURLResponse() async throws { try await checkTruncatedFirstResponse(protected: false) }
  func testPlayerRecoversTruncatedProtectedResponse() async throws { try await checkTruncatedFirstResponse(protected: true) }

  private func checkTruncatedFirstResponse(protected: Bool) async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let video = try Data(contentsOf: fixture)
    let calls = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      let range = request.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("range:") }
      let bounds = range?.split(separator: "=").last?.split(separator: "-", omittingEmptySubsequences: false)
      let start = bounds.flatMap { Int($0.first ?? "") } ?? 0
      let last = min(video.count - 1, bounds.flatMap { Int($0.last ?? "") } ?? video.count - 1)
      guard start <= last, start >= 0 else {
        return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      let count = last - start + 1
      let status = range == nil ? "200 OK" : "206 Partial Content"
      let contentRange = range == nil ? "" : "Content-Range: bytes \(start)-\(last)/\(video.count)\r\n"
      let head = Data("HTTP/1.1 \(status)\r\nAccept-Ranges: bytes\r\n\(contentRange)Content-Length: \(count)\r\nContent-Type: video/x-matroska\r\nConnection: close\r\n\r\n".utf8)
      if request.hasPrefix("HEAD") { return head }
      if count > 128 { calls.record(request) }
      let actual = calls.all.count == 1 ? min(count, 64) : count
      return head + video[start..<(start + actual)]
    } beforeClosing: {
      // 播放器不会报告已收到多少字节，只能留出交付时间。
      try? await Task.sleep(for: .milliseconds(200))
    }
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var failure: PlaybackFailure?
    let observation = player.observe { event, _ in
      if case .failed(let error) = event { failure = error }
    }
    defer { observation.cancel() }
    var lines: [String] = []
    player.diagnosticLog = { _, line in lines.append(line) }
    player.load(.init(media: .url(try url(server)), headers: protected ? ["Cookie": "fixture"] : [:]),
      startTime: nil, selection: TrackSelectionPolicy())
    for _ in 0..<800 where !player.isPlaybackReady && failure == nil { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertNil(failure)
    XCTAssertTrue(player.isPlaybackReady)
    XCTAssertGreaterThanOrEqual(calls.all.count, 2)
    for _ in 0..<100 where (player.readMediaInfo()?.sourceBytes ?? "—") == "—" {
      try await Task.sleep(for: .milliseconds(20))
    }
    let info = try XCTUnwrap(player.readMediaInfo())
    XCTAssertNotEqual(try XCTUnwrap(info.sourceBytes), "—", "断线恢复后仍能读到主片源累计字节")
    XCTAssertNotNil(info.downloadSpeed)
    if protected {
      XCTAssertEqual(lines.filter { $0.contains("片源中断，正在重连") }.count, 1)
      XCTAssertEqual(lines.filter { $0.contains("退出片源中断状态，持续") }.count, 1)
      XCTAssertTrue(lines.contains { $0.contains("ProtectedRead") && $0.contains("HTTP 206") })
    }
  }
}

extension ProtectedVideoReaderTests {
  func testCancellingRenewalUnblocksReaderAndRetirementRejectsLateCookie() async throws {
    for retire in [false, true] {
      let requested = expectation(description: "原站请求换票")
      let reopened = retire ? nil : expectation(description: "取消后复用读指针")
      let release = DispatchSemaphore(value: 0)
      let requests = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        requests.record(request)
        if request.lowercased().contains("cookie: new") { return Self.range(request, data: Data(0..<8)) }
        if let reopened, requests.all.count == 2 {
          reopened.fulfill()
          _ = release.wait(timeout: .now() + 4)
        }
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      defer { server.cancel() }
      let (gate, finish) = AsyncStream<Void>.makeStream()
      defer { finish.finish() }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
        requested.fulfill()
        for await _ in gate { break }
      }
      defer { reader.retire() }
      let ended = expectation(description: "不等认证超时就退出")
      let lookup = Task.detached {
        defer { ended.fulfill() }
        return reader.seek(offset: 0, whence: 65536)
      }
      await fulfillment(of: [requested], timeout: 2)
      if retire { reader.retire() } else { reader.cancel() }
      await fulfillment(of: [ended], timeout: 1)
      let cancelled = await lookup.value
      XCTAssertEqual(cancelled, -1)
      XCTAssertNil(reader.failure)
      if retire {
        reader.update(headers: ["Cookie": "new"])
        let length = await Task.detached { reader.seek(offset: 0, whence: 65536) }.value
        XCTAssertEqual(length, -1)
        XCTAssertEqual(requests.all.count, 1)
        continue
      }
      let retry = Task.detached { reader.seek(offset: 0, whence: 65536) }
      await fulfillment(of: [try XCTUnwrap(reopened)], timeout: 2)
      reader.update(headers: ["Cookie": "new"])
      release.signal()
      let length = await retry.value
      XCTAssertEqual(length, 8)
      XCTAssertEqual(requests.all.count, 3)
    }
  }

  func testFailedPreviewDoesNotSuppressLaterPlaybackRenewal() async throws {
    try await checkPlaybackAfterFailedPreview(offset: 0)
  }

  func testFailedPreviewDoesNotSuppressImmediateSeekRenewal() async throws {
    try await checkPlaybackAfterFailedPreview(offset: 3)
  }

  private func checkPlaybackAfterFailedPreview(offset: Int64) async throws {
    let server = try await PlaybackHTTPFixture.start { request in
      if request.lowercased().contains("cookie: new") { return Self.range(request, data: Data(0..<8)) }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
    let calls = Requests()
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      calls.record("challenge")
      if calls.all.count == 2 { target.withLock { $0 }?.update(headers: ["Cookie": "new"]) }
    }
    target.withLock { $0 = reader }
    defer {
      target.withLock { $0 = nil }
      reader.retire()
    }
    let preview = try XCTUnwrap(reader.makeIndependentReader())
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(preview.read(&byte, size: 1), -1)
    }.value
    if offset == 0 { try await Task.sleep(for: .milliseconds(2200)) }
    await Task.detached {
      var byte: UInt8 = 255
      if offset != 0 { XCTAssertEqual(reader.seek(offset: offset, whence: SEEK_SET), offset) }
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, UInt8(offset))
    }.value
    XCTAssertEqual(calls.all.count, 2)
    XCTAssertNil(reader.failure)
  }

  func testCancelledReadCanRenewAgainAtSamePosition() async throws {
    let server = try await PlaybackHTTPFixture.start { request in
      if request.lowercased().contains("cookie: new") { return Self.range(request, data: Data(0..<8)) }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let began = expectation(description: "首次续期")
    let ended = expectation(description: "取消读取后解除等待")
    let (gate, finish) = AsyncStream<Void>.makeStream()
    defer { finish.finish() }
    let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
    let calls = Requests()
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      calls.record("challenge")
      if calls.all.count == 1 {
        began.fulfill()
        for await _ in gate { break }
        if Task.isCancelled { ended.fulfill() }
      } else {
        target.withLock { $0 }?.update(headers: ["Cookie": "new"])
      }
    }
    target.withLock { $0 = reader }
    defer {
      target.withLock { $0 = nil }
      reader.retire()
    }
    let pending = Task.detached { reader.seek(offset: 0, whence: 65536) }
    await fulfillment(of: [began], timeout: 2)
    reader.cancel()
    await fulfillment(of: [ended], timeout: 1)
    finish.finish()
    let first = await pending.value
    XCTAssertEqual(first, -1)
    let length = await Task.detached { reader.seek(offset: 0, whence: 65536) }.value
    XCTAssertEqual(length, 8)
    XCTAssertEqual(calls.all.count, 2)
  }

  func testCurrent401CanChallengeWhileStale401WaitsForMissingCookie() async throws {
    try await checkCurrent401WhileReplacingCookie(replaceBeforeFirst401: true)
  }

  func testWaitingReadersFollowCurrent401AfterCookieRevocation() async throws {
    try await checkCurrent401WhileReplacingCookie(replaceBeforeFirst401: false)
  }

  private func checkCurrent401WhileReplacingCookie(replaceBeforeFirst401: Bool) async throws {
    let sent = expectation(description: "旧头请求已发出")
    let reply = DispatchSemaphore(value: 0)
    let initial = expectation(description: "旧请求已进入续期等待")
    let replaced = expectation(description: "旧请求改为等待当前凭据的续期")
    let (gate, release) = AsyncStream<Void>.makeStream()
    let server = try await PlaybackHTTPFixture.start { request in
      let request = request.lowercased()
      if request.contains("cookie: old") {
        sent.fulfill()
        _ = reply.wait(timeout: .now() + 3)
      }
      if request.contains("cookie: new") { return Self.range(request, data: Data(0..<8)) }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let active = expectation(description: "当前头的 401 必须通知认证层")
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { headers in
      if headers["Cookie"] == "old" {
        initial.fulfill()
        try? await Task.sleep(for: .seconds(2))
        if Task.isCancelled { replaced.fulfill() }
        return
      }
      active.fulfill()
      for await _ in gate { break }
    }
    defer { release.finish(); reader.retire() }
    let preview = try XCTUnwrap(reader.makeIndependentReader())
    let first = Task.detached {
      var byte: UInt8 = 0
      return preview.read(&byte, size: 1)
    }
    await fulfillment(of: [sent], timeout: 2)
    if replaceBeforeFirst401 { reader.update(headers: [:], isReady: false) }
    reply.signal()
    await fulfillment(of: [initial], timeout: 2)
    if !replaceBeforeFirst401 { reader.update(headers: [:], isReady: false) }
    let second = Task.detached {
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }
    await fulfillment(of: [active, replaced], timeout: 2)
    reader.update(headers: ["Cookie": "new"])
    release.finish()
    let results = await [first.value, second.value]
    XCTAssertEqual(results, [1, 1])
  }

  func testRetireCancelsOutstandingAuthorizationWait() async throws {
    let server = try await PlaybackHTTPFixture.start { _ in
      Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let began = expectation(description: "开始续期")
    let ended = expectation(description: "退休的读取器不再等续期")
    let (gate, finish) = AsyncStream<Void>.makeStream()
    defer { finish.finish() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      began.fulfill()
      for await _ in gate { break }
      if Task.isCancelled { ended.fulfill() }
    }
    let pending = Task.detached { reader.seek(offset: 0, whence: 65536) }
    await fulfillment(of: [began], timeout: 2)
    reader.retire()
    await fulfillment(of: [ended], timeout: 1)
    let result = await pending.value
    XCTAssertEqual(result, -1)
    XCTAssertNil(reader.failure)
  }

  func testRenewalEndsWhenReplacementAlsoHasNoCookie() async throws {
    let server = try await PlaybackHTTPFixture.start { _ in
      Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      target.withLock { $0 }?.update(headers: [:], isReady: false)
    }
    target.withLock { $0 = reader }
    defer {
      target.withLock { $0 = nil }
      reader.retire()
    }
    let ended = expectation(description: "换票和补签都结束后不再等待")
    let pending = Task.detached {
      defer { ended.fulfill() }
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }
    await fulfillment(of: [ended], timeout: 2)
    let result = await pending.value
    XCTAssertEqual(result, -1)
    XCTAssertEqual(reader.failure?.underlyingCode, 401)
  }

  func testSecond401IsTerminalAndCallbackCanUpdateHeadersSynchronously() async throws {
    let requests = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { sent in
      XCTAssertEqual(sent["Cookie"], "old")
      let current = target.withLock { $0 }
      current?.update(headers: ["Cookie": "new"])
    }
    target.withLock { $0 = reader }
    defer {
      target.withLock { $0 = nil }
      reader.retire()
    }
    let result = await Task.detached { reader.seek(offset: 0, whence: 65536) }.value
    XCTAssertEqual(result, -1)
    XCTAssertEqual(reader.failure?.underlyingCode, 401)
    XCTAssertEqual(requests.all.count, 2)
    XCTAssertTrue(requests.all.last?.contains("cookie: new") == true)
  }

  func testAuxiliaryFailuresDoNotPoisonPlaybackOrTriggerRenewal() async throws {
    for status in [403, 429] {
      let requests = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        requests.record(request)
        if requests.all.count == 1 {
          return Data("HTTP/1.1 \(status) Denied\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return Self.range(request, data: Data(0..<8))
      }
      defer { server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "value"], probeDisc: false) { _ in
        XCTFail("业务拒绝和限流不能触发续期")
      }
      defer { reader.retire() }
      let preview = try XCTUnwrap(reader.makeIndependentReader() as? ProtectedVideoReader)
      await Task.detached {
        var byte: UInt8 = 0
        XCTAssertEqual(preview.read(&byte, size: 1), -1)
        XCTAssertEqual(preview.failure?.underlyingCode, status)
        preview.close()
        XCTAssertNil(reader.failure)
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
      }.value
      XCTAssertEqual(requests.all.count, 2)
    }
  }

  func testRepeatedShortDisconnectsBackOffAndStopWithinOneWindow() async throws {
    let requests = Requests()
    let consumed = OSAllocatedUnfairLock(initialState: 0)
    let server = try await PlaybackHTTPFixture.start { request in
      requests.record(request)
      // 截断时 URLSession 可能没有交付最后一个字节。下一次 Range 必须从播放器实际读到的位置开始。
      let offset = consumed.withLock { $0 }
      XCTAssertTrue(request.lowercased().contains("range: bytes=\(offset)-"), "应从第 \(offset) 字节续读")
      if requests.all.count == 1 { return Self.range(request, data: Data(0..<128), limit: 1) }
      return Self.range(request, data: Data(0..<128), disconnectAfter: 1)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "value"], probeDisc: false)
    defer { reader.retire() }
    let start = ContinuousClock.now
    await Task.detached {
      var byte: UInt8 = 0
      for index in 0..<9 {
        let count = reader.read(&byte, size: 1)
        if count < 0 { return }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(byte, UInt8(index))
        consumed.withLock { $0 += 1 }
      }
      XCTFail("重复断线不能无限续读")
    }.value
    let elapsed = start.duration(to: .now)
    XCTAssertGreaterThanOrEqual(elapsed, .seconds(8))
    XCTAssertLessThan(elapsed, .seconds(13))
    XCTAssertTrue((4...7).contains(requests.all.dropFirst().count))
    XCTAssertEqual(reader.failure?.kind, "sourceOpenFailed")
  }
}

extension ProtectedVideoReaderTests {
  func testUnresponsiveRouteFailsAfterOneRequestTimeout() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.release("stream"); server.cancel() }
    server.hold("stream")
    let player = AetherPlayer()
    defer { player.stop() }
    var failure: PlaybackFailure?
    let listener = player.observe { event, _ in
      if case .failed(let value) = event { failure = value }
    }
    defer { listener.cancel() }
    var diagnostics: [String] = []
    player.diagnosticLog = { _, line in diagnostics.append(line) }
    player.load(.init(media: .url(try url(server)), headers: ["X-Emby-Token": "fixture"]),
      startTime: nil, selection: TrackSelectionPolicy())
    let deadline = ContinuousClock.now.advanced(by: .seconds(22))
    while failure == nil && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
    }
    let resolved = try XCTUnwrap(failure)
    XCTAssertEqual(resolved.underlyingCode, NSURLErrorTimedOut)
    XCTAssertTrue(PlaybackFailureMessage.canTryNextRoute(resolved))
    XCTAssertTrue(diagnostics.contains {
      $0.contains("ProtectedRead") && $0.contains("HTTP 无响应") && $0.contains("URL错误码 \(NSURLErrorTimedOut)")
    })
    XCTAssertFalse(diagnostics.joined().contains("fixture"))
  }

  func testShortOfDataOnlyWhileFollowingBytesAreStillOnTheWay() async throws {
    let (hold, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let slow = try await PlaybackHTTPFixture.start(
      responseForRequest: { Self.range($0, data: Data(0..<12), disconnectAfter: 6) },
      beforeClosing: { for await _ in hold {} })
    defer { slow.cancel() }
    let reader = ProtectedVideoReader(url: try url(slow), headers: ["Cookie": "fixture"], probeDisc: false)
    defer { reader.retire() }
    XCTAssertFalse(reader.isShortOfData, "还没人来读")
    let read = { (count: Int) in
      await Task.detached {
        var bytes = [UInt8](repeating: 0, count: count)
        return reader.read(&bytes, size: Int32(count))
      }.value
    }
    let first = await read(4)
    XCTAssertEqual(first, 4)
    XCTAssertFalse(reader.isShortOfData, "手里还有没取走的字节")
    let second = await read(4)
    XCTAssertEqual(second, 2)
    XCTAssertTrue(reader.isShortOfData)

    let whole = try await PlaybackHTTPFixture.start { Self.range($0, data: Data(0..<12)) }
    defer { whole.cancel() }
    let finished = ProtectedVideoReader(url: try url(whole), headers: ["Cookie": "fixture"], probeDisc: false)
    defer { finished.retire() }
    let all = await Task.detached {
      var total: Int32 = 0
      var bytes = [UInt8](repeating: 0, count: 12)
      while case let count = finished.read(&bytes, size: 12), count > 0 { total += count }
      return total
    }.value
    XCTAssertEqual(all, 12)
    XCTAssertFalse(finished.isShortOfData, "整个文件都读完了")
  }

  func testGatewayFailureOnlyResumesAfterReceivingData() async throws {
    for code in [502, 503, 504] {
      for midstream in [false, true] {
        let log = Requests()
        let server = try await PlaybackHTTPFixture.start { request in
          log.record(request)
          if log.all.count == (midstream ? 2 : 1) {
            return Data("HTTP/1.1 \(code) Gateway Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
          }
          return Self.range(request, data: Data(0..<12), limit: 6)
        }
        defer { server.cancel() }
        let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"], probeDisc: false)
        defer { reader.retire() }
        var reconnects: [Bool] = []
        reader.observeReconnections { reconnects.append($0) }
        XCTAssertEqual(reader.sourceBytesFetched, 0)
        let allBytes = await Task.detached {
          var byte: UInt8 = 0
          var bytes = [UInt8]()
          while reader.read(&byte, size: 1) == 1 { bytes.append(byte) }
          return bytes
        }.value
        XCTAssertEqual(reader.sourceBytesFetched, midstream ? 12 : 0)
        if midstream {
          XCTAssertEqual(reconnects, [true, false])
          XCTAssertEqual(allBytes, Array(0..<12), "应从 \(code) 恢复")
          XCTAssertNil(reader.failure)
          XCTAssertEqual(log.all.count, 3)
          XCTAssertTrue(log.all.suffix(2).allSatisfy { $0.contains("range: bytes=6-") })
        } else {
          XCTAssertTrue(reconnects.isEmpty)
          XCTAssertEqual(log.all.count, 1)
          XCTAssertEqual(reader.failure?.underlyingCode, code)
        }
      }
    }
  }

  func testCachedBytesEnableGatewayRecoveryAtFirstUncachedOffset() async throws {
    for code in [502, 503, 504] {
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        if log.all.count == 2 {
          return Data("HTTP/1.1 \(code) Gateway Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return Self.range(request, data: Data(0..<8), limit: 4)
      }
      defer { server.cancel() }
      var lines: [String] = []
      let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"],
        probeDisc: false, sharedByteLimit: 8, diagnostics: diagnostics)
      defer { reader.retire() }
      reader.observeReconnections { _ in XCTFail("辅助指针重连不能改变主播放的重连提示") }
      let side = try XCTUnwrap(reader.makeIndependentReader() as? ProtectedVideoReader)
      await Task.detached {
        var byte: UInt8 = 0
        for _ in 0..<4 { XCTAssertEqual(reader.read(&byte, size: 1), 1) }
        var bytes = [UInt8]()
        while side.read(&byte, size: 1) == 1 {
          bytes.append(byte)
          if bytes.count == 4 { XCTAssertEqual(log.all.count, 1, "辅助指针应命中缓存") }
        }
        XCTAssertEqual(bytes, Array(0..<8), "应从 \(code) 恢复，不丢失或重复字节")
        XCTAssertNil(side.failure)
        XCTAssertNil(reader.failure)
      }.value
      diagnostics.finishLoad("中止")
      XCTAssertTrue(lines.contains { $0.contains("ProtectedSideRead") && $0.contains("HTTP \(code)") })
      XCTAssertFalse(lines.contains { $0.contains("片源中断") })
      XCTAssertEqual(reader.sourceBytesFetched, 4)
      XCTAssertEqual(side.sourceBytesFetched, 4, "命中共享字节的部分不再计入网络读取")
      XCTAssertEqual(log.ranges, ["range: bytes=0-", "range: bytes=4-", "range: bytes=4-"])
    }
  }

  func testKnownLengthAloneDoesNotEnableReconnect() async throws {
    let log = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      if log.all.count == 1 { return Self.range(request, data: Data(0..<12)) }
      return Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"], probeDisc: false)
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      guard let preview = reader.makeIndependentReader() as? ProtectedVideoReader else { return XCTFail() }
      XCTAssertEqual(preview.seek(offset: 0, whence: 65536), 12)
      XCTAssertEqual(preview.read(&byte, size: 1), -1)
      XCTAssertEqual(preview.failure?.underlyingCode, 502)
      XCTAssertNil(reader.failure)
    }.value
    XCTAssertEqual(log.all.count, 2)
  }

  func testRenewalDuringReconnectCannotOutliveItsBudget() async throws {
    let log = Requests()
    let server = try await PlaybackHTTPFixture.start { request in
      log.record(request)
      switch log.all.count {
      case 1: return Self.range(request, data: Data(0..<8), limit: 1)
      case 2: return Data("HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      default: return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
    }
    defer { server.cancel() }
    let (gate, finish) = AsyncStream<Void>.makeStream()
    defer { finish.finish() }
    let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "old"], probeDisc: false) { _ in
      for await _ in gate { break }
    }
    defer { reader.retire() }
    let ended = expectation(description: "认证沿用重连截止时间")
    let begin = ContinuousClock.now
    let read = Task.detached {
      defer { ended.fulfill() }
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 1)
      return reader.read(&byte, size: 1)
    }
    await fulfillment(of: [ended], timeout: 12)
    XCTAssertGreaterThanOrEqual(begin.duration(to: .now), .seconds(9))
    reader.update(headers: ["Cookie": "late"])
    let result = await read.value
    XCTAssertEqual(result, -1)
    XCTAssertEqual(reader.failure?.underlyingCode, 401)
    XCTAssertEqual(log.all.count, 3)
  }

  func testReconnectingRequestSharesDeadlineAndCanBeCancelled() async throws {
    for (cancel, strm) in [(true, false), (false, false), (false, true)] {
      let started = expectation(description: "收到断线后的续读请求")
      let ended = expectation(description: "读取器解除等待")
      let release = DispatchSemaphore(value: 0)
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        if log.all.count == 1 { return Self.range(request, data: Data(0..<8), limit: 1) }
        if log.all.count == 2 {
          return Data("HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        started.fulfill()
        _ = release.wait(timeout: .now() + 16)
        return Self.range(request, data: Data(0..<8))
      }
      defer { server.cancel() }
      var lines: [String] = []
      let diagnostics = PlaybackDiagnostics(playbackID: UUID()) { _, line in lines.append(line) }
      let reader = ProtectedVideoReader(url: try url(server), headers: strm ? [:] : ["Cookie": "fixture"],
        probeDisc: false, strmPolicy: strm ? .init(firstByteTimeout: 3, sizeProbeTimeout: 2) : nil,
        diagnostics: diagnostics)
      defer { reader.retire() }
      let begin = ContinuousClock.now
      let read = Task.detached {
        defer { ended.fulfill() }
        var byte: UInt8 = 0
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        return reader.read(&byte, size: 1)
      }
      await fulfillment(of: [started], timeout: 3)
      if cancel { reader.cancel() }
      // 503 引起的重连在出画后仍受原有的 10 秒预算限制。
      if strm { reader.didPresentFirstFrame() }
      await fulfillment(of: [ended], timeout: cancel ? 1 : 12)
      release.signal()
      let result = await read.value
      XCTAssertEqual(result, -1)
      if cancel {
        XCTAssertNil(reader.failure)
      } else {
        XCTAssertGreaterThanOrEqual(begin.duration(to: .now), .seconds(9))
        XCTAssertEqual(reader.failure?.underlyingCode, NSURLErrorTimedOut)
      }
      XCTAssertEqual(log.all.count, 3)
      for _ in 0..<200 where !lines.contains(where: { $0.contains("请求结束") }) {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(lines.contains { $0.contains("HTTP 503") && $0.contains("请求至响应=") })
      let endings = lines.filter { $0.contains("请求结束") }
      XCTAssertEqual(endings.count, 1, "\(lines)")
      let code = cancel ? NSURLErrorCancelled : NSURLErrorTimedOut
      XCTAssertTrue(endings.first?.contains("URL错误码 \(code)") == true)
    }
  }

  func testRetryAfterDefersRecoveryOrExceedsBudget() async throws {
    for delay in [1, 60] {
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        if log.all.count == 2 {
          return Data("HTTP/1.1 503 Unavailable\r\nRetry-After: \(delay)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return Self.range(request, data: Data(0..<2), limit: 1)
      }
      defer { server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "fixture"], probeDisc: false)
      defer { reader.retire() }
      await Task.detached {
        var byte: UInt8 = 0
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        let start = ContinuousClock.now
        let result = reader.read(&byte, size: 1)
        if delay == 1 {
          XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(1))
          XCTAssertEqual(result, 1)
          XCTAssertEqual(byte, 1)
        } else {
          XCTAssertEqual(result, -1)
          XCTAssertEqual(reader.failure?.underlyingCode, 503)
        }
      }.value
      XCTAssertEqual(log.all.count, delay == 1 ? 3 : 2)
    }
  }

  func testNonGatewayErrorsRemainTerminalDuringPlayback() async throws {
    for code in [401, 403, 429, 500, 501] {
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        if log.all.count == 2 {
          return Data("HTTP/1.1 \(code) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return Self.range(request, data: Data(0..<8), limit: 1)
      }
      defer { server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["X-Emby-Token": "fixture"], probeDisc: false)
      defer { reader.retire() }
      await Task.detached {
        var byte: UInt8 = 0
        XCTAssertEqual(reader.read(&byte, size: 1), 1)
        XCTAssertEqual(reader.read(&byte, size: 1), -1)
      }.value
      XCTAssertEqual(reader.failure?.underlyingCode, code)
      XCTAssertEqual(log.all.count, 2)
    }
  }

  func testSameOriginRedirectUsesCurrentCookieAfterRenewal() async throws {
    for rotated in [false, true] {
      let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
      let log = Requests()
      let server = try await PlaybackHTTPFixture.start { request in
        log.record(request)
        let req = request.lowercased()
        if req.contains("cookie: first") {
          return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        if req.contains("/stream ") {
          if rotated { target.withLock { $0 }?.update(headers: ["Cookie": "third"]) }
          return Data("HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        if req.contains("cookie: second") || req.contains("cookie: third") { return Self.range(request, data: Data(0..<12)) }
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      defer { server.cancel() }
      let reader = ProtectedVideoReader(url: try url(server), headers: ["Cookie": "first"], probeDisc: false,
        boundsInitialFetch: true) { _ in
        target.withLock { $0 }?.update(headers: ["Cookie": "second"])
      }
      target.withLock { $0 = reader }
      defer {
        target.withLock { $0 = nil }
        reader.retire()
      }
      let result = await Task.detached { reader.seek(offset: 0, whence: 65536) }.value
      XCTAssertEqual(result, 12)
      XCTAssertEqual(log.ranges, Array(repeating: "range: bytes=0-4194303", count: 3))
      XCTAssertTrue(try XCTUnwrap(log.all.last).contains(rotated ? "cookie: third" : "cookie: second"))
    }
  }
}
