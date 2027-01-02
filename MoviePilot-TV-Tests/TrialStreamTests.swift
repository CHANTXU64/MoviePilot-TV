import Foundation
import CryptoKit
import Network
import SwiftUI
import XCTest
import AetherEngine
import os

@testable import MoviePilot_TV

/// 只交付缺口前的连续字节。由用例控制原处补齐，不改写文件偏移。
private nonisolated final class TrialFixture: Sendable {
  private struct State {
    var hole: Range<Int>?
    var requests = [String]()
  }

  private let state: OSAllocatedUnfairLock<State>
  let data: Data
  let reason: String
  let resumeMS: Int64?

  let ttl: Int

  init(_ data: Data, missing: Range<Int>, reason: String = "pending", resumeMS: Int64? = nil, ttl: Int = 300) {
    self.ttl = ttl
    self.data = data
    self.reason = reason
    self.resumeMS = resumeMS
    state = .init(initialState: State(hole: missing))
  }

  var requests: [String] { state.withLock { $0.requests } }
  var hole: Range<Int>? { state.withLock { $0.hole } }
  func fill() { state.withLock { $0.hole = nil } }

  static func isOpen(_ request: String) -> Bool {
    request.hasPrefix("POST /prefix/api/v1/plugin/TrialStream/open?startup_skip=true ")
  }

  func respond(_ request: String) -> Data {
    let hole = state.withLock { $0.requests.append(request); return $0.hole }
    func response(_ status: String, _ fields: String = "", _ body: Data = Data()) -> Data {
      Data("HTTP/1.1 \(status)\r\n\(fields)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }
    let api = "/prefix/api/v1/"
    if request.hasPrefix("POST \(api)") {
      guard request.lowercased().contains("authorization: bearer fixture-login"),
        !request.lowercased().contains("x-trial-ticket") else { return response("403 Forbidden") }
      let json = "Content-Type: application/json\r\n"
      if Self.isOpen(request) {
        let receipt = #"{"source_id":"sample","session_id":"session","ticket":"fixture-ticket","video_stream_index":0,"size_bytes":\#(data.count),"expires_at":\#(Int(Date().timeIntervalSince1970)+ttl),"handoff":true}"#
        return response("200 OK", json, Data(receipt.utf8))
      }
      if request.hasPrefix("POST \(api)plugin/TrialStream/handoff ") {
        let count = requests.filter { $0.hasPrefix("POST \(api)plugin/TrialStream/handoff ") }.count
        if count == 1 { return response("200 OK", json, Data(#"{"state":"waiting"}"#.utf8)) }
        let piece = 1 << 20
        var hashes = Data()
        for index in stride(from: 0, to: data.count, by: piece) {
          hashes.append(contentsOf: Insecure.SHA1.hash(data: data[index..<min(index + piece, data.count)]))
        }
        let file = #"{"storage":"local","name":"S01E04.mp4","path":"/剧集/S01E04.mp4","type":"file","size":\#(data.count)}"#
        let reply = #"{"state":"ready","file":\#(file),"source_id":"sample","session_id":"session","piece_size":\#(piece),"piece_hashes":"\#(hashes.base64EncodedString())"}"#
        return response("200 OK", json, Data(reply.utf8))
      }
      guard request.hasPrefix("POST \(api)storage/download "),
        let range = request.lowercased().split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("range: bytes=") })
      else { return response("400 Bad Request") }
      let bounds = range.dropFirst("range: bytes=".count).split(separator: "-").compactMap { Int($0) }
      guard bounds.count == 2, bounds[0] >= 0, bounds[0] <= bounds[1], bounds[1] < data.count else {
        return response("416 Range Not Satisfiable")
      }
      let fields = "Content-Range: bytes \(bounds[0])-\(bounds[1])/\(data.count)\r\n"
      return response("206 Partial Content", fields, data[bounds[0]...bounds[1]])
    }
    guard request.lowercased().contains("x-trial-ticket: fixture-ticket"),
      !request.lowercased().contains("authorization:") else { return response("401 Unauthorized") }
    if request.hasPrefix("POST /trial/gap ") {
      guard let resumeMS, let hole else {
        return response("200 OK", "", Data(#"{"state":"waiting"}"#.utf8))
      }
      return response("200 OK", "Content-Type: application/json\r\n",
        Data(#"{"state":"candidate","source_id":"sample","offset_bytes":\#(hole.lowerBound),"resume_ms":\#(resumeMS)}"#.utf8))
    }
    guard request.hasPrefix("GET /trial/stream ") || request.hasPrefix("GET \(api)plugin/TrialStream/stream "),
      let range = request.lowercased().split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("range: bytes=") }),
      let start = Int(range.dropFirst("range: bytes=".count).prefix(while: \.isNumber)), data.indices.contains(start)
    else { return response("416 Range Not Satisfiable") }
    if hole?.contains(start) == true {
      if reason == "gone" { return response("410 Gone", "X-Trial-State: gone\r\n") }
      return response("503 Service Unavailable", "X-Trial-State: \(reason)\r\nRetry-After: 1\r\n")
    }
    var end = min(data.count, start + 262_144)
    if let hole, hole.lowerBound > start { end = min(end, hole.lowerBound) }
    if let last = Int(range.split(separator: "-", omittingEmptySubsequences: false).last ?? "") {
      end = min(end, last + 1)
    }
    return response("206 Partial Content", "Content-Range: bytes \(start)-\(end - 1)/\(data.count)\r\n", data[start..<end])
  }
}

@MainActor
final class TrialStreamTests: XCTestCase {
  private func source(_ server: PlaybackHTTPFixture, size: Int64) throws -> TrialStream {
    let port = try XCTUnwrap(server.port?.rawValue)
    return try XCTUnwrap(TrialStream(endpoint: URL(string: "http://127.0.0.1:\(port)/trial")!,
      sourceID: "sample", ticket: "fixture-ticket", size: size, videoStreamIndex: 0))
  }

  private func reader(_ source: TrialStream) throws -> ProtectedVideoReader {
    try ProtectedVideoReader(url: XCTUnwrap(source.payload.url), headers: source.payload.headers,
      probeDisc: true, trialLength: source.size)
  }

  private nonisolated static func readToEnd(_ reader: ProtectedVideoReader) -> Data {
    var data = Data()
    var byte: UInt8 = 0
    while reader.read(&byte, size: 1) == 1 { data.append(byte) }
    return data
  }

  private func waitForGap(_ reader: ProtectedVideoReader) async throws {
    for _ in 0..<100 where reader.trialWait == nil { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertNotNil(reader.trialWait)
  }

  func testRollingSkipLimitsUseOnlyPlayedTime() {
    var budget = TrialSkipBudget()
    XCTAssertFalse(budget.commit(from: 1000, to: 11_100))
    XCTAssertTrue(budget.commit(from: 1000, to: 11_000))
    budget.advance(by: 2000)
    XCTAssertFalse(budget.commit(from: 13_000, to: 18_100))
    XCTAssertTrue(budget.commit(from: 13_000, to: 18_000))
    budget.advance(by: 57_999)
    XCTAssertEqual(budget.remainingMS, 0)
    budget.advance(by: 1)
    XCTAssertEqual(budget.remainingMS, 10_000)
    XCTAssertTrue(budget.commit(from: 75_000, to: 76_000))
    XCTAssertFalse(budget.commit(from: 76_000, to: 76_500))
    XCTAssertEqual(budget.totalMS, 16_000)
    XCTAssertEqual(budget.count, 3)
  }

  func testSeasonPackHandoffUsesFileRelativeRangesAndClippedDigests() async throws {
    let data = Data(0...7)
    let hashes = [0..<2, 2..<6, 6..<8].reduce(into: Data()) {
      $0.append(contentsOf: Insecure.SHA1.hash(data: data[$1]))
    }
    func reply(_ offset: Int) -> Data {
      let file = #"{"storage":"local","name":"ep.mkv","path":"/library/ep.mkv","type":"file","size":8}"#
      return Data(#"{"state":"ready","file":\#(file),"source_id":"s","session_id":"id","piece_size":4,"piece_offset":\#(offset),"piece_hashes":"\#(hashes.base64EncodedString())"}"#.utf8)
    }
    for offset in [-1, 0, 4] {
      do {
        _ = try await TrialFile.decode(reply(offset), source: "s", session: "id", size: 8)
        XCTFail("拒绝越界或与校验值数量不符的偏移")
      } catch {}
    }
    let decoded = try await TrialFile.decode(reply(2), source: "s", session: "id", size: 8)
    let file = try XCTUnwrap(decoded)
    for (offset, start) in [(0, 0), (1, 0), (2, 2), (5, 2), (6, 6), (7, 6)] {
      let bytes = try await file.read(at: Int64(offset)) { range in
        XCTAssertEqual(range, Int64(start)..<8)
        return data[start..<8]
      }
      XCTAssertEqual(bytes, data.dropFirst(offset))
    }
    for changed in [0, 3, 7] {
      do {
        _ = try await file.read(at: 0) { _ in
          var corrupt = data
          corrupt[changed] ^= 1
          return corrupt
        }
        XCTFail("首尾和中间片都必须校验")
      } catch {}
    }
  }

  func testHandoffValidatesEveryPieceAndTheExactSession() async throws {
    var hashes = Data(Insecure.SHA1.hash(data: Data(0...3)))
    hashes.append(contentsOf: Insecure.SHA1.hash(data: Data(4...6)))
    let file = #"{"storage":"local","name":"ep.mp4","path":"/library/ep.mp4","type":"file","size":7}"#
    let reply = Data(#"{"state":"ready","file":\#(file),"source_id":"s","session_id":"id","piece_size":4,"piece_hashes":"\#(hashes.base64EncodedString())"}"#.utf8)
    for (source, session, size) in [("s", "other", 7), ("other", "id", 7), ("s", "id", 6)] {
      do {
        _ = try await TrialFile.decode(reply, source: source, session: session, size: Int64(size))
        XCTFail("不应接收另一部影片或另一个会话")
      } catch {}
    }
    let decoded = try await TrialFile.decode(reply, source: "s", session: "id", size: 7)
    let verified = try XCTUnwrap(decoded)
    let data = try await verified.read(at: 2) { range in
      XCTAssertEqual(range, 0..<7)
      return Data(0...6)
    }
    XCTAssertEqual(data, Data(2...6))
    for bad in [Data([9, 1, 2, 3, 4, 5, 6]), Data([0, 1, 2, 3, 4, 5, 0]), Data(0...5)] {
      do {
        _ = try await verified.read(at: 2) { _ in bad }
        XCTFail("不能拼接同名替换文件或短响应")
      } catch {}
    }
  }

  func testHandoffSplitsLargePieceIntoBoundedChunksAndStillVerifiesWholeDigest() async throws {
    let chunk = Int(TrialFile.maximumChunkBytes)
    let pieceSize = 8 << 20
    let offset = 1 << 20
    let total = 16 << 20
    let payload = Data((0..<total).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    let boundaries = [0..<(pieceSize - offset), (pieceSize - offset)..<(2 * pieceSize - offset), (2 * pieceSize - offset)..<total]
    let hashes = boundaries.reduce(into: Data()) { $0.append(contentsOf: Insecure.SHA1.hash(data: payload[$1])) }
    let file = #"{"storage":"local","name":"ep.mkv","path":"/library/ep.mkv","type":"file","size":\#(total)}"#
    let reply = Data(#"{"state":"ready","file":\#(file),"source_id":"s","session_id":"id","piece_size":\#(pieceSize),"piece_offset":\#(offset),"piece_hashes":"\#(hashes.base64EncodedString())"}"#.utf8)
    let decoded = try await TrialFile.decode(reply, source: "s", session: "id", size: Int64(total))
    let verified = try XCTUnwrap(decoded)

    let firstRanges = OSAllocatedUnfairLock(initialState: [Range<Int64>]())
    let readStart = Int64(2 << 20)
    let firstData = try await verified.read(at: readStart) { range in
      firstRanges.withLock { $0.append(range) }
      XCTAssertLessThanOrEqual(Int64(range.count), TrialFile.maximumChunkBytes)
      return payload[Int(range.lowerBound)..<Int(range.upperBound)]
    }
    XCTAssertEqual(firstRanges.withLock { $0 }, [0..<Int64(chunk), Int64(chunk)..<Int64(pieceSize - offset)])
    XCTAssertEqual(firstData, payload[Int(readStart)..<(pieceSize - offset)])

    let middleRanges = OSAllocatedUnfairLock(initialState: [Range<Int64>]())
    let middleOffset = Int64(pieceSize - offset + (1 << 20))
    let middleData = try await verified.read(at: middleOffset) { range in
      middleRanges.withLock { $0.append(range) }
      XCTAssertLessThanOrEqual(Int64(range.count), TrialFile.maximumChunkBytes)
      return payload[Int(range.lowerBound)..<Int(range.upperBound)]
    }
    XCTAssertEqual(middleRanges.withLock { $0 }, [
      Int64(pieceSize - offset)..<Int64(pieceSize - offset + chunk),
      Int64(pieceSize - offset + chunk)..<Int64(2 * pieceSize - offset),
    ])
    XCTAssertEqual(middleData, payload[Int(middleOffset)..<(2 * pieceSize - offset)])

    do {
      _ = try await verified.read(at: 0) { range in
        var slice = Data(payload[Int(range.lowerBound)..<Int(range.upperBound)])
        if range.lowerBound == Int64(chunk) { slice[slice.count - 1] ^= 1 }
        return slice
      }
      XCTFail("后半段损坏仍必须被整片 SHA-1 拒绝")
    } catch {}
  }

  func testTrialReaderRequestsBoundedRangesAndRejectsOversizedRangeReply() async throws {
    let chunk = Int(MPStorageTransfer.Video.maximumLength)
    let total = chunk + 1024
    let seen = OSAllocatedUnfairLock(initialState: [String]())
    let server = try await PlaybackHTTPFixture.start { request in
      let line = request.lowercased().split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("range: ") })
      if let line { seen.withLock { $0.append(String(line)) } }
      if request.lowercased().contains("range: bytes=0-\(chunk - 1)") {
        let body = Data(repeating: 0x2A, count: chunk)
        return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-\(chunk - 1)/\(total)\r\nContent-Length: \(chunk)\r\nConnection: close\r\n\r\n".utf8) + body
      }
      if request.lowercased().contains("range: bytes=\(chunk)-\(total - 1)") {
        let body = Data(repeating: 0x5B, count: 1024)
        return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(chunk)-\(total - 1)/\(total)\r\nContent-Length: 1024\r\nConnection: close\r\n\r\n".utf8) + body
      }
      return Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let validReader = try reader(source(server, size: Int64(total)))
    defer { validReader.retire() }
    let received = await Task.detached { Self.readToEnd(validReader) }.value
    XCTAssertEqual(received.count, total)
    XCTAssertNil(validReader.failure)
    XCTAssertEqual(seen.withLock { $0 }, ["range: bytes=0-\(chunk - 1)", "range: bytes=\(chunk)-\(total - 1)"])

    let oversizeServer = try await PlaybackHTTPFixture.start { _ in
      let body = Data(repeating: 0, count: total)
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-\(total - 1)/\(total)\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n".utf8) + body
    }
    defer { oversizeServer.cancel() }
    let rejecting = try reader(source(oversizeServer, size: Int64(total)))
    defer { rejecting.retire() }
    let bad = await Task.detached { Self.readToEnd(rejecting) }.value
    XCTAssertTrue(bad.isEmpty)
    XCTAssertEqual(rejecting.failure?.kind, PlaybackErrorKind.sourceFabricatesRanges.rawValue)
  }

  func testTrialReaderProbesLastByteAtEOFWithoutRewinding() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 0..<0)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let received = await Task.detached { Self.readToEnd(reader) }.value
    XCTAssertEqual(received, fixture.data)
    XCTAssertEqual(reader.nextTrialOffset, 15)
    reader.useTrialFile { offset in fixture.data.dropFirst(Int(offset)) }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), 0)
      XCTAssertEqual(reader.seek(offset: -2, whence: SEEK_END), 14)
      XCTAssertEqual(Self.readToEnd(reader), Data([14, 15]))
    }.value
    reader.close()
    XCTAssertNil(reader.nextTrialOffset)
  }

  func testHandoffContinuesAtEachReadersExactOffset() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 3..<16, reason: "gone")
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let side = try XCTUnwrap(reader.makeIndependentReader())
    let result = Task.detached { Self.readToEnd(reader) }
    try await waitForGap(reader)
    XCTAssertEqual(reader.trialWait?.reason, .gone)
    let previous = fixture.requests.count
    reader.useTrialFile { offset in fixture.data.dropFirst(Int(offset)) }
    let received = await result.value
    XCTAssertEqual(received, fixture.data)
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(side.seek(offset: 9, whence: SEEK_SET), 9)
      XCTAssertEqual(side.read(&byte, size: 1), 1)
      XCTAssertEqual(byte, 9)
    }.value
    XCTAssertNil(reader.trialWait)
    XCTAssertEqual(fixture.requests.count, previous)
  }

  func testHandoffKeepsWaitingUntilVerifiedDataAndCancelsOnExit() async throws {
    for cancel in [false, true] {
      let fixture = TrialFixture(Data(0...15), missing: 3..<16, reason: "gone")
      let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
      defer { server.cancel() }
      let reader = try reader(source(server, size: 16))
      defer { reader.retire() }
      let result = Task.detached { Self.readToEnd(reader) }
      try await waitForGap(reader)
      let started = expectation(description: "开始读取新文件")
      reader.useTrialFile { offset in
        started.fulfill()
        try await Task.sleep(for: .milliseconds(300))
        return fixture.data.dropFirst(Int(offset))
      }
      await fulfillment(of: [started], timeout: 2)
      XCTAssertEqual(reader.trialWait?.offset, 3)
      if cancel { reader.retire() }
      let received = await result.value
      XCTAssertEqual(received, cancel ? Data(0...2) : fixture.data)
      XCTAssertNil(reader.trialWait)
    }
  }

  func testProbeUsesReplacementTicketOnceAndDoesNotRetryRefusal() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 9..<16)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let current = try source(server, size: 16)
    let expired = try XCTUnwrap(TrialStream(endpoint: current.endpoint, sourceID: current.sourceID,
      ticket: "old", size: 16, videoStreamIndex: 0))
    let playback = TrialPlayback(stream: expired)
    defer { playback.stop() }
    var calls = 0
    playback.player.trialRenewal = { [weak playback] sent in
      calls += 1
      XCTAssertEqual(sent["X-Trial-Ticket"], "old")
      try? playback?.renew(current)
    }
    let delay = try await playback.probeDelay(at: 4)
    XCTAssertNil(delay)
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(fixture.requests.count, 2)
    XCTAssertTrue(fixture.requests.allSatisfy { $0.lowercased().contains("range: bytes=4-4") })
    try playback.renew(expired)
    playback.player.trialRenewal = { _ in calls += 1 }
    do {
      _ = try await playback.probeDelay(at: 4)
      XCTFail("未拿到新票时不能循环探测")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .userAuthenticationRequired)
    }
    XCTAssertEqual(calls, 2)
    XCTAssertEqual(fixture.requests.count, 3)
  }

  func testExpiredTransferDoesNotProbeOldTicketAndCanResumeWithReplacement() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 9..<16)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let current = try source(server, size: 16)
    let old = try XCTUnwrap(TrialStream(endpoint: current.endpoint, sourceID: current.sourceID,
      ticket: "old", size: 16, videoStreamIndex: 0))
    let playback = TrialPlayback(stream: old)
    defer { playback.stop() }
    playback.deferRenewalForTransfer(expires: .distantPast)
    for _ in 0..<2 {
      let delay = try await playback.probeDelay(at: 4)
      XCTAssertNotNil(delay)
      XCTAssertEqual(playback.transferOffset, 4)
    }
    XCTAssertTrue(fixture.requests.isEmpty)
    try playback.renew(current)
    let delay = try await playback.probeDelay(at: 4)
    XCTAssertNil(delay)
    XCTAssertEqual(fixture.requests.count, 1)
    XCTAssertTrue(fixture.requests[0].lowercased().contains("range: bytes=4-4"))
  }

  func testSideRefusalDuringTransferPreservesSharedBytes() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 16..<17)
    let server = try await PlaybackHTTPFixture.start { request in
      if fixture.requests.isEmpty { return fixture.respond(request) }
      return fixture.respond(request.replacingOccurrences(of: "fixture-ticket", with: "refused"))
    }
    defer { server.cancel() }
    let stream = try source(server, size: 16)
    let reader = try ProtectedVideoReader(url: XCTUnwrap(stream.payload.url), headers: stream.payload.headers,
      probeDisc: false, sharedByteLimit: 4, trialLength: stream.size)
    defer { reader.retire() }
    let received = await Task.detached { Self.readToEnd(reader) }.value
    XCTAssertEqual(received, fixture.data)
    let side = try XCTUnwrap(reader.makeIndependentReader() as? ProtectedVideoReader)
    reader.deferTrialReaderForTransfer(expires: .distantFuture)
    let refused = await Task.detached { Self.readToEnd(side) }.value
    XCTAssertTrue(refused.isEmpty)
    XCTAssertNil(side.failure)
    let cached = try XCTUnwrap(reader.makeIndependentReader() as? ProtectedVideoReader)
    XCTAssertEqual(cached.seek(offset: 12, whence: SEEK_SET), 12)
    let tail = await Task.detached { Self.readToEnd(cached) }.value
    XCTAssertEqual(tail, Data(12...15))
    XCTAssertEqual(fixture.requests.count, 2)
  }

  func testConcurrentTrialReadersStopUsingExpiredTicketAndResumeAtSameByte() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 16..<17)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let stream = try source(server, size: 16)
    let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
    var renewals = 0
    let reader = try ProtectedVideoReader(url: XCTUnwrap(stream.payload.url), headers: ["X-Trial-Ticket": "old"],
      probeDisc: false, trialLength: stream.size) { _ in
        renewals += 1
        for _ in 0..<100 where fixture.requests.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(100))
        target.withLock { $0 }?.deferTrialReaderForTransfer(expires: Date().addingTimeInterval(0.5))
      }
    target.withLock { $0 = reader }
    defer { target.withLock { $0 = nil }; reader.retire() }
    let side = try XCTUnwrap(reader.makeIndependentReader() as? ProtectedVideoReader)
    XCTAssertEqual(reader.seek(offset: 3, whence: SEEK_SET), 3)
    let mainRead = Task.detached { Self.readToEnd(reader) }
    let sideRead = Task.detached { Self.readToEnd(side) }
    try await waitForGap(reader)
    XCTAssertEqual(reader.trialWait?.reason, .gone)
    XCTAssertEqual(reader.trialWait?.offset, 3)
    let auxiliaryBytes = await sideRead.value
    XCTAssertTrue(auxiliaryBytes.isEmpty)
    XCTAssertNil(side.failure)
    XCTAssertEqual(renewals, 1)
    XCTAssertEqual(fixture.requests.count, 2)
    // 再跨过一次正常重试周期。此时只能用 MP 身份核对整理结果。
    try await Task.sleep(for: .milliseconds(1300))
    XCTAssertEqual(fixture.requests.count, 2)
    XCTAssertEqual(renewals, 1)
    reader.useTrialFile { offset in
      XCTAssertEqual(offset, 3)
      return fixture.data.dropFirst(Int(offset))
    }
    let bytes = await mainRead.value
    XCTAssertEqual(bytes, Data(3...15))
    XCTAssertNil(reader.failure)
    XCTAssertEqual(fixture.requests.count, 2)
  }

  func testRetiredProbeRecoversFromTemporary503AtSameOffset() async throws {
    let calls = OSAllocatedUnfairLock(initialState: [String]())
    let fixture = TrialFixture(Data(0...15), missing: 12..<16)
    let server = try await PlaybackHTTPFixture.start { request in
      let count = calls.withLock { $0.append(request); return $0.count }
      if count == 1 {
        return Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return fixture.respond(request)
    }
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: 16))
    defer { playback.stop() }
    let delay = try await playback.probeDelay(at: 4)
    XCTAssertNil(delay)
    let requests = calls.withLock { $0 }
    XCTAssertEqual(requests.count, 2)
    XCTAssertTrue(requests.allSatisfy { $0.lowercased().contains("range: bytes=4-4") })
  }

  func testTransferBudgetExcludesBufferedAndPausedTimeButBoundsRepeatedMoves() throws {
    var budget = TrialTicketSession.TransferBudget()
    let began = ContinuousClock.now
    for t in [0, 65, 100] {
      try budget.update(at: began.advanced(by: .seconds(t)), waiting: false, moving: false)
    }
    try budget.update(at: began.advanced(by: .seconds(101)), waiting: true, moving: false)
    try budget.update(at: began.advanced(by: .seconds(121)), waiting: true, moving: true)
    try budget.update(at: began.advanced(by: .seconds(241)), waiting: true, moving: false)
    try budget.update(at: began.advanced(by: .seconds(242)), waiting: false, moving: false)
    try budget.update(at: began.advanced(by: .seconds(442)), waiting: true, moving: false)
    XCTAssertThrowsError(try budget.update(at: began.advanced(by: .seconds(452)), waiting: true, moving: false))
  }

  func testProbeUsesContiguousBytesAndHonorsEndOfFileAndDenial() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let server = try await PlaybackHTTPFixture.start { _ in
      let n = calls.withLock { $0 += 1; return $0 }
      if n == 3 {
        return Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      let hint = n == 1 ? 1 : 12
      return Data("HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes 4-4/16\r\nX-Trial-Contiguous-Bytes: \(hint)\r\nConnection: close\r\n\r\nx".utf8)
    }
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: 16))
    defer { playback.stop() }
    let short = try await playback.probeDelay(at: 4, minimum: 8)
    XCTAssertNotNil(short)
    let ready = try await playback.probeDelay(at: 4, minimum: 1000)
    XCTAssertNil(ready)
    do {
      _ = try await playback.probeDelay(at: 4)
      XCTFail("撤权不重试")
    } catch APIError.httpStatus(403, _, _) {}
    XCTAssertEqual(calls.withLock { $0 }, 3)
  }

  func testTrialRenewalOutlastsTransientRangeFailure() async throws {
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    let server = try await PlaybackHTTPFixture.start { request in
      let attempt = requests.withLock { $0.append(request.lowercased()); return $0.count }
      if attempt == 1 {
        return Data("HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      if request.lowercased().contains("x-trial-ticket: replacement") {
        return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/1\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx".utf8)
      }
      return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let stream = try source(server, size: 1)
    let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
    let reader = try ProtectedVideoReader(url: XCTUnwrap(stream.payload.url), headers: stream.payload.headers,
      probeDisc: false, trialLength: 1) { _ in
        do { try await Task.sleep(for: .seconds(11)) } catch { return }
        target.withLock { $0 }?.update(headers: ["X-Trial-Ticket": "replacement"])
      }
    target.withLock { $0 = reader }
    defer { target.withLock { $0 = nil }; reader.retire() }
    let byte = await Task.detached {
      var value: UInt8 = 0
      return reader.read(&value, size: 1) == 1 ? value : nil
    }.value
    XCTAssertEqual(byte, 120)
    XCTAssertNil(reader.failure)
    let sent = requests.withLock { $0 }
    XCTAssertEqual(sent.count, 3)
    XCTAssertTrue(sent.allSatisfy { $0.contains("range: bytes=0-") })
  }

  func testTrialAuthorizationResetsOnlyAfterAuthenticatedWait() async throws {
    for reason in ["pending", "moving", ""] {
      let requests = OSAllocatedUnfairLock(initialState: [String]())
      let server = try await PlaybackHTTPFixture.start { request in
        let attempt = requests.withLock { $0.append(request.lowercased()); return $0.count }
        if attempt == 2, !reason.isEmpty {
          return Data("HTTP/1.1 503 Waiting\r\nX-Trial-State: \(reason)\r\nX-Trial-Move: qb\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        if request.lowercased().contains("x-trial-ticket: ticket-2") {
          return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/1\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx".utf8)
        }
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      defer { server.cancel() }
      let stream = try source(server, size: 1)
      let target = OSAllocatedUnfairLock<ProtectedVideoReader?>(initialState: nil)
      let reader = try ProtectedVideoReader(url: XCTUnwrap(stream.payload.url), headers: stream.payload.headers,
        probeDisc: false, trialLength: 1) { sent in
          let next = sent["X-Trial-Ticket"] == "fixture-ticket" ? "ticket-1" : "ticket-2"
          target.withLock { $0 }?.update(headers: ["X-Trial-Ticket": next])
        }
      target.withLock { $0 = reader }
      defer { target.withLock { $0 = nil }; reader.retire() }
      let count = await Task.detached {
        var byte: UInt8 = 0
        return reader.read(&byte, size: 1)
      }.value
      if reason.isEmpty {
        XCTAssertEqual(count, -1)
        XCTAssertEqual(reader.failure?.underlyingCode, 401)
        XCTAssertEqual(requests.withLock { $0.count }, 2)
      } else {
        XCTAssertEqual(count, 1, reason)
        XCTAssertNil(reader.failure)
        XCTAssertEqual(requests.withLock { $0.count }, 4)
      }
    }
  }

  func testTrialNetworkWaitRetainsOffsetUntilRecoveryOrDenial() async throws {
    for status in [206, 403] {
      let fixture = TrialFixture(Data(0...15), missing: 4..<16)
      let requests = OSAllocatedUnfairLock(initialState: [String]())
      let server = try await PlaybackHTTPFixture.start { request in
        let n = requests.withLock { $0.append(request.lowercased()); return $0.count }
        if n == 1 { return fixture.respond(request) }
        if n == 2 {
          return Data("HTTP/1.1 503 Busy\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        if status == 403 {
          return Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        fixture.fill()
        return fixture.respond(request)
      }
      defer { server.cancel() }
      let reader = try reader(source(server, size: 16))
      defer { reader.retire() }
      let task = Task.detached { Self.readToEnd(reader) }
      try await waitForGap(reader)
      XCTAssertEqual(reader.trialWait?.reason, .network)
      XCTAssertEqual(reader.trialWait?.offset, 4)
      let result = await task.value
      XCTAssertEqual(result, status == 206 ? fixture.data : Data(0...3))
      XCTAssertEqual(reader.failure?.underlyingCode, status == 206 ? nil : 403)
      let sent = requests.withLock { $0 }
      XCTAssertEqual(sent.count, 3)
      XCTAssertTrue(sent.dropFirst().allSatisfy { $0.contains("range: bytes=4-") })
      XCTAssertNil(reader.trialWait)
    }
  }

  func testTemporaryFailureKeepsConfirmedMoveAndHandoffOffset() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 4..<16)
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let server = try await PlaybackHTTPFixture.start { request in
      switch calls.withLock({ $0 += 1; return $0 }) {
      case 1: return fixture.respond(request)
      case 2:
        return Data("HTTP/1.1 503 Moving\r\nX-Trial-State: moving\r\nX-Trial-Move: qb\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      default:
        return Data("HTTP/1.1 503 Busy\r\nRetry-After: 60\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
    }
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let result = Task.detached { Self.readToEnd(reader) }
    try await waitForGap(reader)
    let began = try XCTUnwrap(reader.trialWait?.began)
    for _ in 0..<100 where reader.trialWait?.retryAfter == nil { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertNotNil(reader.trialWait?.retryAfter)
    XCTAssertEqual(reader.trialWait?.reason, .qbMoving)
    XCTAssertEqual(reader.trialWait?.began, began)
    XCTAssertEqual(reader.trialWait?.offset, 4)
    reader.useTrialFile { offset in fixture.data.dropFirst(Int(offset)) }
    let bytes = await result.value
    XCTAssertEqual(bytes, fixture.data)
    XCTAssertEqual(calls.withLock { $0 }, 3)
  }

  func testInterruptedTrialBodyResumesAtFirstUnreceivedByte() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 16..<16)
    let calls = OSAllocatedUnfairLock(initialState: [String]())
    let delivered = OSAllocatedUnfairLock(initialState: false)
    let server = try await PlaybackHTTPFixture.start { request in
      let n = calls.withLock { $0.append(request.lowercased()); return $0.count }
      if n == 1 {
        return Data("HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Length: 16\r\nContent-Range: bytes 0-15/16\r\nConnection: close\r\n\r\n".utf8) + Data(0...3)
      }
      return fixture.respond(request)
    } beforeClosing: {
      // 必须让读取器先交付这四个字节，避免 URLSession 在断连时丢弃尚未交付的响应体。
      for _ in 0..<200 where !delivered.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
      XCTAssertTrue(delivered.withLock { $0 })
    }
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let bytes = await Task.detached {
      var prefix = Data()
      var byte: UInt8 = 0
      while prefix.count < 4, reader.read(&byte, size: 1) == 1 { prefix.append(byte) }
      if prefix.count == 4 { delivered.withLock { $0 = true } }
      return prefix + Self.readToEnd(reader)
    }.value
    XCTAssertEqual(bytes, fixture.data)
    XCTAssertNil(reader.failure)
    let sent = calls.withLock { $0 }
    XCTAssertEqual(sent.count, 2)
    XCTAssertTrue(sent.last?.contains("range: bytes=4-") == true)
  }

  func testTrialNetworkWaitCancelsWithoutConsumingAnotherByte() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 4..<16)
    let server = try await PlaybackHTTPFixture.start { request in
      if request.lowercased().contains("range: bytes=4-") {
        return Data("HTTP/1.1 503 Busy\r\nRetry-After: 60\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return fixture.respond(request)
    }
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let done = expectation(description: "取消后立即退出等待")
    let result = Task.detached {
      defer { done.fulfill() }
      return Self.readToEnd(reader)
    }
    try await waitForGap(reader)
    XCTAssertEqual(reader.trialWait?.reason, .network)
    reader.retire()
    await fulfillment(of: [done], timeout: 2)
    let bytes = await result.value
    XCTAssertEqual(bytes, Data(0...3))
    XCTAssertNil(reader.failure)
  }

  func testTrialFirstRangeRecoversFromPlain503WithoutInventingAHole() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let fixture = TrialFixture(Data(0...15), missing: 12..<16)
    let server = try await PlaybackHTTPFixture.start { request in
      if calls.withLock({ $0 += 1; return $0 == 1 }) {
        return Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return fixture.respond(request)
    }
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let value = await Task.detached {
      var byte: UInt8 = 99
      return reader.read(&byte, size: 1) == 1 ? byte : nil
    }.value
    XCTAssertEqual(value, 0)
    XCTAssertNil(reader.failure)
    XCTAssertNil(reader.trialWait)
    XCTAssertEqual(calls.withLock { $0 }, 2)
  }

  func testPendingAndMovingResumeAtExactByteWithoutPrematureEOF() async throws {
    for reason in ["pending", "moving"] {
      let fixture = TrialFixture(Data(0...15), missing: 3..<6, reason: reason)
      let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
      defer { server.cancel() }
      let reader = try reader(source(server, size: 16))
      defer { reader.retire() }
      let side = try XCTUnwrap(reader.makeIndependentReader())
      XCTAssertFalse(reader.discImageProbeEnabled)
      XCTAssertEqual(reader.seek(offset: 0, whence: 0x10000), 16)
      XCTAssertEqual(side.seek(offset: 0, whence: 0x10000), 16)
      XCTAssertTrue(fixture.requests.isEmpty)
      let result = Task.detached { Self.readToEnd(reader) }
      try await waitForGap(reader)
      XCTAssertEqual(reader.trialWait?.offset, 3)
      XCTAssertEqual(reader.trialWait?.reason.rawValue, reason)
      XCTAssertNil(reader.failure)
      await Task.detached {
        var byte: UInt8 = 0
        XCTAssertEqual(side.seek(offset: 3, whence: SEEK_SET), 3)
        XCTAssertEqual(side.read(&byte, size: 1), -1)
      }.value
      XCTAssertNil(reader.failure)
      fixture.fill()
      let received = await result.value
      XCTAssertEqual(received, fixture.data)
      XCTAssertNil(reader.trialWait)
      XCTAssertNil(reader.failure)
    }
  }

  func testCancelWakesBlockedReaderAndRetiresAllPointers() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 0..<8)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    let side = try XCTUnwrap(reader.makeIndependentReader())
    let pending = Task.detached {
      var byte: UInt8 = 0
      return reader.read(&byte, size: 1)
    }
    try await waitForGap(reader)
    reader.retire()
    let result = await pending.value
    XCTAssertEqual(result, -1)
    XCTAssertNil(reader.failure)
    XCTAssertNil(reader.trialWait)
    XCTAssertEqual(side.seek(offset: 0, whence: 0x10000), -1)
    XCTAssertEqual(fixture.requests.count, 1)
  }

  func testRefusesWrongTotalOrWholeFileOrUnmarked503() async throws {
    for fields in [
      "206 Partial Content\r\nContent-Range: bytes 0-0/17",
      "206 Partial Content\r\nContent-Range: bytes 1-1/16",
      "206 Partial Content\r\nContent-Range: bytes 0-0/16\r\nContent-Encoding: gzip",
      "200 OK", "503 Service Unavailable",
    ] {
      let server = try await PlaybackHTTPFixture.start { _ in
        Data("HTTP/1.1 \(fields)\r\nContent-Length: 1\r\nConnection: close\r\n\r\nz".utf8)
      }
      defer { server.cancel() }
      let reader = try reader(source(server, size: 16))
      defer { reader.retire() }
      await Task.detached {
        var byte: UInt8 = 0
        XCTAssertEqual(reader.read(&byte, size: 1), -1)
      }.value
      XCTAssertNotNil(reader.failure)
      XCTAssertNil(reader.trialWait)
    }
  }

  func testTicketRequestsRefuseSameOriginRedirects() async throws {
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    let server = try await PlaybackHTTPFixture.start { request in
      requests.withLock { $0.append(request) }
      return Data("HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let stream = try source(server, size: 16)
    let reader = try reader(stream)
    defer { reader.retire() }
    await Task.detached {
      var byte: UInt8 = 0
      XCTAssertEqual(reader.read(&byte, size: 1), -1)
    }.value
    let position = try await stream.candidate(offset: 6, bufferedMS: 1000, audio: 1, limitMS: 10_000)
    XCTAssertNil(position)
    let sent = requests.withLock { $0 }
    XCTAssertEqual(sent.count, 2)
    XCTAssertFalse(sent.contains { $0.contains("/other") })
    XCTAssertTrue(PlaybackEngineLog.secrets(in: stream.payload, routeKind: .moviePilotProxy).contains(stream.ticket))
  }

  func testRetiredPlayerProbesOnlyMissingByteUntilFilled() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 4..<8)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let stream = try source(server, size: 16)
    let retry = try await stream.retryDelay(at: 4)
    XCTAssertNotNil(retry)
    fixture.fill()
    let complete = try await stream.retryDelay(at: 4)
    XCTAssertNil(complete)
    XCTAssertEqual(fixture.requests.count, 2)
    XCTAssertTrue(fixture.requests.allSatisfy { $0.lowercased().contains("range: bytes=4-4") })
  }

  func testGapReplyBoundToSourceOffsetAndTimeBudget() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 4..<8, resumeMS: 6500)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let stream = try source(server, size: 16)
    for (offset, limit, valid) in [(4, 5000, true), (4, 4999, false), (5, 9000, false)] {
      let target = try await stream.candidate(offset: Int64(offset), bufferedMS: 1500, audio: 1, limitMS: Int64(limit))
      XCTAssertEqual(target, valid ? 6500 : nil)
    }
    XCTAssertEqual(fixture.requests.count, 3)
    XCTAssertTrue(fixture.requests.allSatisfy { $0.hasPrefix("POST /trial/gap ") })
  }
}

extension TrialStreamTests {
  private struct Movie: Decodable {
    let name: String
    let offset: Int
    let length: Int
    let resumeMS: Int64
  }

  private func sampleDirectory() throws -> URL {
    let folder = ProcessInfo.processInfo.environment["MPTV_TRIAL_FIXTURES"].map { URL(fileURLWithPath: $0) }
    guard let dir = folder ?? Bundle(for: Self.self).url(forResource: "TrialOffline", withExtension: "bundle") else {
      throw XCTSkip("先用 scripts/trial-fixtures.py 生成本地断供样本")
    }
    return dir
  }

  func testNonzeroPresentationOriginStillWaitsAndResumes() async throws {
    let dir = try sampleDirectory()
    let file = dir.appendingPathComponent("offset.json")
    guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("用 trial-fixtures.py 重新生成带起始偏移的样本") }
    let movie = try JSONDecoder().decode(Movie.self, from: Data(contentsOf: file))
    let data = try Data(contentsOf: dir.appendingPathComponent(movie.name))
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length))
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    try await play(movie, stream: source(server, size: Int64(data.count)), fixture: fixture,
      hold: 8, checkPause: false)
  }

  private func samples() throws -> [(Movie, Data)] {
    let dir = try sampleDirectory()
    let manifest = try Data(contentsOf: dir.appendingPathComponent("samples.json"))
    let movies = try JSONDecoder().decode([Movie].self, from: manifest)
    XCTAssertEqual(movies.count, 4)
    return try movies.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0.name))) }
  }

  /// 先抛出 `XCTSkip` 再解包，避免 `XCTUnwrap` 把缺少离线样本的跳过变成失败。
  private func sample(_ name: String) throws -> (Movie, Data) {
    let all = try samples()
    return try XCTUnwrap(all.first { $0.0.name == name })
  }

  func testReadAheadDoesNotSkipOrStallOnDistantHole() async throws {
    try await checkDistantHole(pause: false)
  }

  #if !targetEnvironment(simulator)
    func testLongPauseDoesNotWaitForDistantReadAheadHole() async throws {
      try await checkDistantHole(pause: true)
    }
  #endif

  private func checkDistantHole(pause: Bool) async throws {
    let dir = try sampleDirectory()
    let manifest = dir.appendingPathComponent("prefetch.json")
    guard FileManager.default.fileExists(atPath: manifest.path) else {
      throw XCTSkip("生成样本时加 --read-ahead 验证远端缺块")
    }
    let movie = try JSONDecoder().decode(Movie.self, from: Data(contentsOf: manifest))
    let data = try Data(contentsOf: dir.appendingPathComponent(movie.name))
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length), resumeMS: movie.resumeMS)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let original = UserDefaults.standard.object(forKey: "playbackTuning")
    defer { UserDefaults.standard.set(original, forKey: "playbackTuning") }
    PlaybackTuning(readAhead: .fiveMinutes).save()
    let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
    let close = try presentTrial(playback)
    defer { close() }
    let player = playback.player
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while ContinuousClock.now < deadline, playback.state != .failed {
      if player.trialWait?.offset == Int64(movie.offset), player.position > 1, playback.state == .playing { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let wait = try XCTUnwrap(player.trialWait)
    XCTAssertEqual(wait.offset, Int64(movie.offset))
    XCTAssertEqual(wait.reason, .pending)
    let generation = player.generation
    let anchor = player.position
    Logger.info("[试看实验] \(player.trialVideoRoute.rawValue) 预读到 105 秒缺口时 t=\(anchor)")
    XCTAssertLessThan(anchor, 30)
    #if !targetEnvironment(simulator)
      XCTAssertEqual(player.trialVideoRoute, .loopback)
    #endif
    if pause {
      playback.setPaused(true)
      let paused = try XCTUnwrap(player.trialProgressClock)
      XCTAssertGreaterThan(paused.buffered - paused.picture, 8)
      let release = ContinuousClock.now.advanced(by: .seconds(35))
      while player.generation == generation, ContinuousClock.now < release {
        try await Task.sleep(for: .milliseconds(100))
      }
      XCTAssertTrue(playback.paused)
      XCTAssertEqual(playback.state, .waiting)
      XCTAssertFalse(player.hasFirstFrame)
      playback.setPaused(false)
      let resume = ContinuousClock.now.advanced(by: .seconds(15))
      while player.position < anchor + 2, playback.state != .failed, ContinuousClock.now < resume {
        try await Task.sleep(for: .milliseconds(100))
      }
      XCTAssertEqual(try XCTUnwrap(player.loadedStartTime), paused.picture, accuracy: 0.2)
      XCTAssertEqual(playback.state, .playing)
      XCTAssertGreaterThanOrEqual(player.position, anchor + 2)
      XCTAssertEqual(player.trialVideoRoute, .loopback)
      XCTAssertEqual(playback.budget.count, 0)
      XCTAssertFalse(fixture.requests.contains { $0.hasPrefix("POST /trial/gap ") })
      return
    }
    let hold = ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" ? 90 : 3
    for _ in 0..<hold {
      try await Task.sleep(for: .seconds(1))
      XCTAssertEqual(playback.state, .playing)
      XCTAssertEqual(player.generation, generation)
      XCTAssertEqual(player.trialWait?.offset, wait.offset)
      XCTAssertEqual(playback.attempts, 0)
    }
    XCTAssertGreaterThan(player.position, anchor + Double(hold) - 1.5)
    XCTAssertFalse(fixture.requests.contains { $0.hasPrefix("POST /trial/gap ") })
    fixture.fill()
    let resumed = ContinuousClock.now.advanced(by: .seconds(8))
    while player.trialWait != nil, ContinuousClock.now < resumed {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertNil(player.trialWait)
    XCTAssertEqual(player.generation, generation)
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(playback.budget.count, 0)
    #if !targetEnvironment(simulator)
      XCTAssertEqual(player.trialVideoRoute, .loopback)
    #endif
  }

  func testRealPlayerRetriesGapOnceOnTicketRotation() async throws {
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length), resumeMS: movie.resumeMS)
    let server = try await PlaybackHTTPFixture.start { request in
      // 已发出的主读取都正常返回，只有缺口查询在换票后才抵达。
      fixture.respond(request.hasPrefix("GET ") ? request.replacingOccurrences(of: "old-ticket", with: "fixture-ticket") : request)
    }
    defer { server.cancel() }
    let current = try source(server, size: Int64(data.count))
    let old = try XCTUnwrap(TrialStream(endpoint: current.endpoint, sourceID: current.sourceID,
      ticket: "old-ticket", size: current.size, videoStreamIndex: 0))
    let playback = TrialPlayback(stream: old)
    var renewals = 0
    playback.player.trialRenewal = { [weak playback] sent in
      XCTAssertEqual(sent["X-Trial-Ticket"], "old-ticket")
      renewals += 1
      try? playback?.renew(current)
    }
    let close = try presentTrial(playback)
    defer { close() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while playback.budget.count == 0, playback.state != .failed, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
    }
    let queries = fixture.requests.filter { $0.hasPrefix("POST /trial/gap ") }
    XCTAssertEqual(queries.count, 2)
    XCTAssertTrue(queries.first?.lowercased().contains("x-trial-ticket: old-ticket") == true)
    XCTAssertTrue(queries.last?.lowercased().contains("x-trial-ticket: fixture-ticket") == true)
    XCTAssertEqual(renewals, 1)
    XCTAssertEqual(playback.budget.count, 1)
    XCTAssertEqual(playback.attempts, 1)
    XCTAssertEqual(playback.state, .playing)
  }

  func testPausedGapCheckIsRepeatedAfterResume() async throws {
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length), resumeMS: movie.resumeMS)
    struct RecordedGap: Sendable {
      let until: Int64
      let audio: Int?
    }
    let gapPayloads = OSAllocatedUnfairLock(initialState: [RecordedGap]())
    let server = try await PlaybackHTTPFixture.start { request in
      if request.hasPrefix("POST /trial/gap "), let range = request.range(of: "\r\n\r\n") {
        let body = Data(request[range.upperBound...].utf8)
        if let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
          let until = (json["playable_until_ms"] as? NSNumber)?.int64Value ?? 0
          let audio = (json["audio_stream_index"] as? NSNumber)?.intValue
          gapPayloads.withLock { $0.append(RecordedGap(until: until, audio: audio)) }
          // 模拟真实插件规则：非零锚点查询带音轨的视频时，缺失 audio_stream_index 必须拒绝。
          if until > 0 && audio == nil {
            return Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 19\r\nConnection: close\r\n\r\n{\"state\":\"waiting\"}".utf8)
          }
        }
      }
      return fixture.respond(request)
    }
    defer { server.cancel() }
    let playback = TrialPlayback(stream: try source(server, size: Int64(data.count)))
    let close = try presentTrial(playback)
    defer { close() }
    func wait(_ seconds: Int, _ done: () -> Bool) async throws {
      let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
      while !done(), playback.state != .failed, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(done(), "state=\(playback.state) attempts=\(playback.attempts)")
    }
    var audioBeforePause: Int?
    try await wait(30) {
      if playback.state == .playing, audioBeforePause == nil {
        audioBeforePause = playback.player.selectedAudioTrackID
      }
      return playback.state == .verifying
    }
    let expectedAudio = try XCTUnwrap(audioBeforePause)
    playback.setPaused(true)
    try await wait(5) { playback.state == .waiting }
    XCTAssertEqual(playback.budget.count, 0)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(playback.paused)
    playback.setPaused(false)
    try await wait(30) { playback.budget.count == 1 }
    XCTAssertEqual(playback.attempts, 2)
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(playback.player.selectedAudioTrackID, expectedAudio)
    let payloads = gapPayloads.withLock { $0 }
    XCTAssertEqual(payloads.count, 2)
    for payload in payloads {
      XCTAssertGreaterThan(payload.until, 0)
      XCTAssertEqual(payload.audio, expectedAudio)
    }
  }

  func testGapAudioChoicePreservesReopenTrackAndWaitsForUnconfirmedNonzeroReopen() {
    // 首次从零开播尚未确认轨道时交给插件验证所有音轨，不猜探测默认轨。
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 0, reopenAudio: nil, didConfirmInitialTracks: false,
        hasAudioTracks: false, selectedAudioTrackID: nil),
      .ready(nil))
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 0, reopenAudio: nil, didConfirmInitialTracks: false,
        hasAudioTracks: true, selectedAudioTrackID: 1),
      .ready(nil))
    // 非零锚点重开尚未重新发布/确认轨道时，沿用暂停前已确认的音轨。
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: 2, didConfirmInitialTracks: false,
        hasAudioTracks: false, selectedAudioTrackID: nil),
      .ready(2))
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: 2, didConfirmInitialTracks: false,
        hasAudioTracks: true, selectedAudioTrackID: 1),
      .ready(2))
    // 非零锚点重开没有旧音轨且轨道尚未确认时，等待选轨而非误发 nil 音轨。
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: nil, didConfirmInitialTracks: false,
        hasAudioTracks: false, selectedAudioTrackID: nil),
      .waitingForTracks)
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: nil, didConfirmInitialTracks: false,
        hasAudioTracks: true, selectedAudioTrackID: nil),
      .waitingForTracks)
    // 确认轨道后：真正的无音轨视频发 nil，有音轨但未选中则判不可用。
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: nil, didConfirmInitialTracks: true,
        hasAudioTracks: false, selectedAudioTrackID: nil),
      .ready(nil))
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: nil, didConfirmInitialTracks: true,
        hasAudioTracks: true, selectedAudioTrackID: nil),
      .unavailable)
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: 500, reopenAudio: 2, didConfirmInitialTracks: true,
        hasAudioTracks: true, selectedAudioTrackID: 1),
      .ready(1))
    // 出画后正常播放。
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: nil, reopenAudio: nil, didConfirmInitialTracks: true,
        hasAudioTracks: true, selectedAudioTrackID: 2),
      .ready(2))
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: nil, reopenAudio: nil, didConfirmInitialTracks: true,
        hasAudioTracks: false, selectedAudioTrackID: nil),
      .ready(nil))
    XCTAssertEqual(
      TrialPlayback.gapAudio(openingAnchor: nil, reopenAudio: nil, didConfirmInitialTracks: true,
        hasAudioTracks: true, selectedAudioTrackID: nil),
      .unavailable)
  }

  func testRealPlayerSkipsMissingVideoPacketAndKeepsPlaying() async throws {
    for (movie, data) in try samples() {
      try await exercise(movie, data: data, hold: nil)
    }
  }

  func testSkipBeforeFirstFrameChargesFromZeroAndVerifiesTheLanding() async throws {
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: 32_768..<65_536, resumeMS: 4000)
    let server = try await PlaybackHTTPFixture.start { request in
      let reply = fixture.respond(request)
      // 缺口探测返回时尚未出画。模拟重开时首包已到，解封装器可以重读文件头。
      if request.hasPrefix("POST /trial/gap ") { fixture.fill() }
      return reply
    }
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
    let close = try presentTrial(playback)
    defer { close() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(13))
    while playback.state != .playing, playback.state != .failed, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(playback.attempts, 1)
    XCTAssertEqual(playback.budget.count, 1)
    XCTAssertTrue((4000...5000).contains(playback.budget.totalMS))
    XCTAssertGreaterThan(playback.player.position, 4)
  }

  func testMissingBeforeFirstFrameAsksForLandingAndWaitsIfOverBudget() async throws {
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: 32_768..<65_536, resumeMS: 10_001)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
    let close = try presentTrial(playback)
    defer { close() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(19))
    while playback.state == .opening, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertFalse(playback.player.hasFirstFrame)
    XCTAssertEqual(fixture.requests.filter { $0.hasPrefix("POST /trial/gap ") }.count, 1)
    XCTAssertEqual(playback.state, .waiting)
    XCTAssertEqual(playback.attempts, 0)
    fixture.fill()
    let resume = ContinuousClock.now.advanced(by: .seconds(9))
    while playback.state != .playing, ContinuousClock.now < resume {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(playback.budget.count, 0)
  }

  func testEarlyMissingPacketCanResumeWithoutSkippingTheRestOfTheOpening() async throws {
    let (_, data) = try sample("head.mp4")
    // 第一个 GOP 的视频数据缺失，后续 4 秒的独立帧及音频仍然可读。
    let fixture = TrialFixture(data, missing: 262_144..<327_680, resumeMS: 4000)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
    let close = try presentTrial(playback)
    defer { close() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(18))
    while playback.budget.count == 0, playback.state != .failed, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(playback.budget.count, 1)
    XCTAssertLessThanOrEqual(playback.budget.totalMS, 10_000)
    XCTAssertTrue(fixture.requests.contains { $0.hasPrefix("POST /trial/gap ") })
    XCTAssertNotNil(fixture.hole)
  }

  func testPausingEarlyVerificationRetriesSkipEvenWhenReloadStallsBeforeFirstFrame() async throws {
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: 262_144..<327_680, resumeMS: 4000)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
    let close = try presentTrial(playback)
    defer { close() }
    let verifyDeadline = ContinuousClock.now.advanced(by: .seconds(12))
    while playback.state != .verifying, playback.state != .failed, ContinuousClock.now < verifyDeadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(playback.state, .verifying)
    playback.setPaused(true)
    let waitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
    while playback.state != .waiting, ContinuousClock.now < waitDeadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(playback.state, .waiting)
    XCTAssertEqual(playback.budget.count, 0)
    playback.setPaused(false)
    let resumeDeadline = ContinuousClock.now.advanced(by: .seconds(18))
    while playback.budget.count == 0, playback.state != .failed, ContinuousClock.now < resumeDeadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(playback.budget.count, 1)
    XCTAssertGreaterThanOrEqual(playback.attempts, 2)
    XCTAssertNotNil(fixture.hole)
  }

  func testMissingWholePieceKeepsOriginalFileOffsets() async throws {
    let (movie, data) = try sample("head.mp4")
    let size = 1 << 20
    let aligned = movie.offset / size * size
    let missing = Movie(name: movie.name, offset: aligned, length: size, resumeMS: movie.resumeMS)
    try await exercise(missing, data: data, hold: nil)
  }

  func testRealPlayerMovesToMPFileWithoutReloadOrSkipping() async throws {
    try await playMovedFile(initiallyMissing: false)
  }

  func testRealPlayerRetriesFirstStorage500BeforeSwitching() async throws {
    try await playMovedFile(initiallyMissing: true)
  }

  private func playMovedFile(initiallyMissing: Bool) async throws {
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length), reason: "gone")
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: { request in
      if request.hasPrefix("POST /prefix/api/v1/storage/download "),
        attempts.withLock({ $0 += 1; return $0 == 1 }), initiallyMissing {
        return Data("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return fixture.respond(request)
    }, beforeClosing: { try? await Task.sleep(for: .milliseconds(100)) })
    defer { server.cancel() }
    let port = try XCTUnwrap(server.port?.rawValue)
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    try await playTransfer(movie, port: port, target: target, source: "sample", size: Int64(data.count), fixture: fixture)
    let posts = fixture.requests.filter { $0.hasPrefix("POST /prefix/api/v1/storage/download ") }
    XCTAssertEqual(attempts.withLock { $0 }, posts.count + (initiallyMissing ? 1 : 0))
    XCTAssertFalse(posts.isEmpty)
    XCTAssertGreaterThanOrEqual(fixture.requests.filter { $0.contains("/handoff ") }.count, initiallyMissing ? 3 : 2)
    XCTAssertFalse(fixture.requests.contains { $0.contains("/gap ") })
  }

  private func openTransfer(port: UInt16, target: TrialStreamClient.Target, source: String,
    size: Int64) async throws -> TrialTicketSession {
    let api = APIService.isolatedTestingInstance()
    let token = Token(access_token: "fixture-login", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 81, user_name: "fixture", avatar: nil)
    api.replaceSessionForTesting(baseURL: "http://127.0.0.1:\(port)/prefix", token: token.access_token, currentUser: token)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.1")
    let offer = TrialStreamClient.Offer(key: "episode", target: target, source: source, size: size,
      credential: api.session.credentialID, snapshot: api.sessionSnapshot())
    let lease = try await TrialStreamClient.open(api, offer: offer)
    return TrialTicketSession(api: api, offer: offer, lease: lease)
  }

  private func playTransfer(_ movie: Movie, port: UInt16, target: TrialStreamClient.Target,
    source: String, size: Int64, fixture: TrialFixture?) async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let session = try await openTransfer(port: port, target: target, source: source, size: size)
    defer { session.cancel() }
    try await play(movie, stream: session.lease.stream, fixture: fixture, hold: nil, checkPause: false, session: session)
  }

  func testMovingWithoutTransferRecordTimesOut() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let data = Data(repeating: 0, count: 1 << 20)
    let fixture = TrialFixture(data, missing: 0..<data.count, reason: "moving")
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
      source: "sample", size: Int64(data.count))
    let playback = TrialPlayback(stream: session.lease.stream)
    let task = Task { await playback.run() }
    defer { session.cancel(); task.cancel(); playback.stop() }
    for _ in 0..<100 where playback.relocation == nil { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(playback.relocation, .moving)
    let began = ContinuousClock.now
    try await session.maintain(playback, now: began)
    XCTAssertNil(playback.player.trialRead)
    do {
      try await session.maintain(playback, now: began.advanced(by: .seconds(30)))
      XCTFail("移动状态不能无限续等")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .fileDoesNotExist)
    }
    XCTAssertEqual(fixture.requests.filter { $0.contains("/handoff ") }.count, 1)
    XCTAssertNil(playback.player.trialRead)
  }

  func testTransferWaitExcludesPauseAndGivesConfirmedMoveMoreTime() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    for confirmed in [false, true] {
      let fixture = TrialFixture(Data(repeating: 1, count: 64), missing: 0..<64, reason: "moving")
      let server = try await PlaybackHTTPFixture.start(responseForRequest: { request in
        if request.contains("/handoff ") {
          let body = #"{"state":"waiting"}"#
          return Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        }
        if confirmed && request.contains("/stream ") {
          return Data("HTTP/1.1 503 Moving\r\nX-Trial-State: moving\r\nX-Trial-Move: qb\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return fixture.respond(request)
      }, beforeClosing: { try? await Task.sleep(for: .milliseconds(100)) })
      defer { server.cancel() }
      let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
        media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
      let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
        source: "sample", size: 64)
      let playback = TrialPlayback(stream: session.lease.stream)
      let task = Task { await playback.run() }
      defer { session.cancel(); task.cancel(); playback.stop() }
      for _ in 0..<100 where playback.relocation == nil { try await Task.sleep(for: .milliseconds(25)) }
      XCTAssertEqual(playback.transferOffset, 0)
      let began = ContinuousClock.now
      playback.setPaused(true)
      try await session.maintain(playback, now: began)
      try await session.maintain(playback, now: began.advanced(by: .seconds(65)))
      playback.setPaused(false)
      try await session.maintain(playback, now: began.advanced(by: .seconds(70)))
      if confirmed { try await session.maintain(playback, now: began.advanced(by: .seconds(190))) }
      do {
        try await session.maintain(playback, now: began.advanced(by: .seconds(confirmed ? 670 : 100)))
        XCTFail("故障不能无限等待")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .fileDoesNotExist)
      }
      XCTAssertNil(playback.player.trialRead)
    }
  }

  func testHandoffLimitsStorage500ToOriginalDeadlineAndRejectsDeniedAccess() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let data = Data(repeating: 0, count: 1 << 20)
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    for status in [401, 403, 500] {
      let fixture = TrialFixture(data, missing: 0..<data.count, reason: "moving")
      let attempts = OSAllocatedUnfairLock(initialState: 0)
      let server = try await PlaybackHTTPFixture.start(responseForRequest: { request in
        guard request.hasPrefix("POST /prefix/api/v1/storage/download ") else { return fixture.respond(request) }
        attempts.withLock { $0 += 1 }
        return Data("HTTP/1.1 \(status) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }, beforeClosing: { try? await Task.sleep(for: .milliseconds(100)) })
      defer { server.cancel() }
      let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
        source: "sample", size: Int64(data.count))
      let playback = TrialPlayback(stream: session.lease.stream)
      let task = Task { await playback.run() }
      defer { session.cancel(); task.cancel(); playback.stop() }
      for _ in 0..<100 where playback.relocation == nil { try await Task.sleep(for: .milliseconds(25)) }
      XCTAssertEqual(playback.relocation, .moving)
      let began = ContinuousClock.now
      try await session.maintain(playback, now: began)
      if status == 500 {
        for second in [1, 29] {
          try await session.maintain(playback, now: began.advanced(by: .seconds(second)))
          XCTAssertEqual(playback.transferOffset, 0)
          XCTAssertNil(playback.player.trialRead)
        }
        do {
          try await session.maintain(playback, now: began.advanced(by: .seconds(30)))
          XCTFail("整理记录就绪不能延长交接时限")
        } catch let error as URLError {
          XCTAssertEqual(error.code, .fileDoesNotExist)
        }
        XCTAssertEqual(attempts.withLock { $0 }, 2)
      } else {
        do {
          try await session.maintain(playback)
          XCTFail("无权读取时应立即退出")
        } catch let error as DiscError {
          XCTAssertEqual(error, .http(status))
        }
        XCTAssertEqual(attempts.withLock { $0 }, 1)
      }
      XCTAssertNil(playback.player.trialRead)
    }
  }

  func testHandoffDoesNotCommitSlowOrCorruptFirstRange() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let data = Data(repeating: 0, count: 1 << 20)
    let fixture = TrialFixture(data, missing: 0..<data.count, reason: "gone")
    let storage = OSAllocatedUnfairLock(initialState: 0)
    let gate = DispatchSemaphore(value: 0)
    let server = try await PlaybackHTTPFixture.start { request in
      guard request.hasPrefix("POST /prefix/api/v1/storage/download ") else { return fixture.respond(request) }
      let count = storage.withLock { $0 += 1; return $0 }
      if count == 1 {
        return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      _ = gate.wait(timeout: .now() + 3)
      var bytes = fixture.respond(request)
      bytes[bytes.endIndex - 1] ^= 1
      return bytes
    }
    defer { gate.signal(); server.cancel() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
      source: "sample", size: Int64(data.count))
    let playback = TrialPlayback(stream: session.lease.stream)
    let task = Task { await playback.run() }
    defer { session.cancel(); task.cancel(); playback.stop() }
    for _ in 0..<100 where playback.relocation == nil { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(playback.relocation, .gone)
    try await session.maintain(playback) // 整理记录还没有写入。
    try await session.maintain(playback) // 有记录，文件还不可读。
    XCTAssertNil(playback.player.trialRead)
    XCTAssertEqual(storage.withLock { $0 }, 1)
    let pending = Task { try await session.maintain(playback) }
    defer { pending.cancel() }
    for _ in 0..<100 where storage.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertEqual(storage.withLock { $0 }, 2)
    XCTAssertEqual(playback.transferOffset, 0)
    XCTAssertNil(playback.player.trialRead)
    gate.signal()
    do {
      try await pending.value
      XCTFail("校验失败不能切换到新文件")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .cannotDecodeContentData)
    }
    XCTAssertNil(playback.player.trialRead)
  }

  func testTransferClockIncludesRenewalButExcludesPauseDuringIt() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    for pause in [false, true] {
      let fixture = TrialFixture(Data(repeating: 1, count: 64), missing: 0..<64, reason: "moving", ttl: 40)
      let opens = OSAllocatedUnfairLock(initialState: 0)
      let gate = DispatchSemaphore(value: 0)
      let server = try await PlaybackHTTPFixture.start(responseForRequest: { request in
        if TrialFixture.isOpen(request), opens.withLock({ $0 += 1; return $0 == 3 }) {
          _ = gate.wait(timeout: .now() + 4)
        }
        return fixture.respond(request)
      }, beforeClosing: { try? await Task.sleep(for: .milliseconds(100)) })
      defer { gate.signal(); server.cancel() }
      let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target, source: "sample", size: 64)
      let playback = TrialPlayback(stream: session.lease.stream)
      let task = Task { await playback.run() }
      defer { session.cancel(); task.cancel(); playback.stop() }
      for _ in 0..<100 where playback.relocation == nil { try await Task.sleep(for: .milliseconds(25)) }
      XCTAssertEqual(playback.relocation, .moving)
      let began = ContinuousClock.now
      try await session.maintain(playback, now: began)
      let pending = Task { try await session.maintain(playback, now: began.advanced(by: .seconds(29))) }
      defer { pending.cancel() }
      for _ in 0..<100 where opens.withLock({ $0 }) < 3 { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(opens.withLock { $0 }, 3)
      if pause { playback.setPaused(true) }
      try await Task.sleep(for: .milliseconds(1500))
      if pause { playback.setPaused(false) }
      gate.signal()
      if pause {
        try await pending.value
        XCTAssertNotNil(playback.player.trialRead)
      } else {
        do {
          try await pending.value
          XCTFail("续票不能延长未确认搬移的时限")
        } catch let error as URLError {
          XCTAssertEqual(error.code, .fileDoesNotExist)
        }
        XCTAssertNil(playback.player.trialRead)
      }
    }
  }

  func testRenewalHonors503RetryAfterBeyondRemainingLease() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let fixture = TrialFixture(Data(repeating: 1, count: 64), missing: 0..<64)
    let opens = OSAllocatedUnfairLock(initialState: 0)
    let server = try await PlaybackHTTPFixture.start { request in
      if TrialFixture.isOpen(request), opens.withLock({ $0 += 1; return $0 == 2 }) {
        return Data("HTTP/1.1 503 Unavailable\r\nRetry-After: 1e100\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return fixture.respond(request)
    }
    defer { server.cancel() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target, source: "sample", size: 64)
    let playback = TrialPlayback(stream: session.lease.stream)
    defer { session.cancel(); playback.stop() }
    do {
      try await session.refresh(playback)
      XCTFail("服务端要求等待超过剩余时限时不能立即重试")
    } catch APIError.httpStatus(503, _, let after) {
      XCTAssertNotNil(after)
    }
    XCTAssertEqual(opens.withLock { $0 }, 2)
  }

  func testOpeningWaitsOnlyForExplicitForecastRetry() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    for retry in [false, true] {
      let fixture = TrialFixture(Data(0...63), missing: 0..<1)
      let opens = OSAllocatedUnfairLock(initialState: 0)
      let server = try await PlaybackHTTPFixture.start { request in
        if TrialFixture.isOpen(request), opens.withLock({ $0 += 1; return $0 == 1 }) {
          let hint = retry ? "Retry-After: 1\r\n" : ""
          return Data("HTTP/1.1 409 Conflict\r\n\(hint)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return fixture.respond(request)
      }
      defer { server.cancel() }
      let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
        media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
      do {
        let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
          source: "sample", size: 64)
        session.cancel()
        XCTAssertTrue(retry)
      } catch APIError.httpStatus(409, _, _) {
        XCTAssertFalse(retry)
      }
      XCTAssertEqual(opens.withLock { $0 }, retry ? 2 : 1)
    }
  }

  func testUnauthorizedRangeWithGoneRenewalWaitsForHandoff() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: 0..<data.count)
    let opens = OSAllocatedUnfairLock(initialState: 0)
    let server = try await PlaybackHTTPFixture.start { request in
      if TrialFixture.isOpen(request), opens.withLock({ $0 += 1; return $0 > 1 }) {
        return Data("HTTP/1.1 409 Conflict\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      if request.contains("/stream ") {
        return Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return fixture.respond(request)
    }
    defer { server.cancel() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
      source: "sample", size: Int64(data.count))
    let playback = TrialPlayback(stream: session.lease.stream)
    session.bind(playback)
    let task = Task { await playback.run() }
    defer { session.cancel(); task.cancel(); playback.stop() }
    for _ in 0..<100 where playback.transferOffset == nil { try await Task.sleep(for: .milliseconds(30)) }
    XCTAssertEqual(playback.transferOffset, 0)
    XCTAssertEqual(opens.withLock { $0 }, 2)
    try await session.maintain(playback)
    XCTAssertNil(playback.player.trialRead)
    try await session.maintain(playback)
    XCTAssertNotNil(playback.player.trialRead)
    for _ in 0..<120 where playback.player.position < 0.25 { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertGreaterThan(playback.player.position, 0.2)
    XCTAssertEqual(playback.state, .playing)
  }

  private func renewalConflictServer(_ fixture: TrialFixture) async throws -> PlaybackHTTPFixture {
    let opens = OSAllocatedUnfairLock(initialState: 0)
    let slow = ProcessInfo.processInfo.environment["MPTV_TRIAL_SLOW_RENEWAL"] == "1"
    return try await PlaybackHTTPFixture.start(responseForRequest: { request in
      if TrialFixture.isOpen(request),
        opens.withLock({ $0 += 1; return $0 > 1 }) {
        return Data("HTTP/1.1 409 Conflict\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      if slow, request.hasPrefix("POST /prefix/api/v1/storage/download ") {
        Thread.sleep(forTimeInterval: 13)
      }
      return fixture.respond(request)
    }, beforeClosing: { try? await Task.sleep(for: .milliseconds(100)) })
  }

  func testPausedReadAheadAtEOFHandsOffLastPieceAndResumes() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let original = UserDefaults.standard.object(forKey: "playbackTuning")
    defer { UserDefaults.standard.set(original, forKey: "playbackTuning") }
    PlaybackTuning(readAhead: .fiveMinutes).save()
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: 0..<0)
    let server = try await renewalConflictServer(fixture)
    defer { server.cancel() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
      source: "sample", size: Int64(data.count))
    defer { session.cancel() }
    let playback = TrialPlayback(stream: session.lease.stream)
    let close = try presentTrial(playback)
    defer { close() }
    let player = playback.player
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while ContinuousClock.now < deadline, playback.state != .failed {
      if playback.state == .playing, player.position > 1, player.nextTrialOffset == Int64(data.count - 1) { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(playback.state, .playing)
    XCTAssertEqual(player.nextTrialOffset, Int64(data.count - 1))
    XCTAssertNil(player.trialWait)
    playback.setPaused(true)
    let generation = player.generation
    try await session.refresh(playback)
    XCTAssertEqual(playback.relocation, .moving)
    try await session.maintain(playback)
    XCTAssertNil(player.trialRead)
    // 第一次查询还在等整理记录。按正常轮询间隔等引擎发布暂停位置，再比较交接前后的时钟。
    try await Task.sleep(for: .seconds(1))
    XCTAssertEqual(player.status, .paused)
    let position = player.position
    XCTAssertGreaterThan(position, 0)
    try await session.maintain(playback)
    XCTAssertNotNil(player.trialRead)
    let request = try XCTUnwrap(fixture.requests.first { $0.contains("/storage/download ") })
    let piece = 1 << 20
    let start = (data.count - 1) / piece * piece
    XCTAssertTrue(request.lowercased().contains("range: bytes=\(start)-\(data.count - 1)\r\n"))
    XCTAssertNil(playback.relocation)
    XCTAssertTrue(playback.paused)
    XCTAssertEqual(player.status, .paused)
    XCTAssertEqual(player.position, position, accuracy: 0.3)
    playback.setPaused(false)
    let resume = ContinuousClock.now.advanced(by: .seconds(5))
    while player.position < position + 1, ContinuousClock.now < resume {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertGreaterThanOrEqual(player.position, position + 1)
    XCTAssertEqual(player.generation, generation)
    XCTAssertEqual(playback.budget.count, 0)
  }

  func testRenewalDetectsMoveBeforeNextRangeAndKeepsPause() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: 0..<data.count)
    let server = try await renewalConflictServer(fixture)
    defer { server.cancel() }
    let target = TrialStreamClient.Target(history_id: 8, subscription_id: 9, created_at: "2026-01-01 10:00:00",
      media_source: "themoviedb", media_id: "1", season: 1, episode: 4, episode_group: nil, downloader: "fixture")
    let session = try await openTransfer(port: XCTUnwrap(server.port?.rawValue), target: target,
      source: "sample", size: Int64(data.count))
    let playback = TrialPlayback(stream: session.lease.stream)
    let task = Task { await playback.run() }
    defer { session.cancel(); task.cancel(); playback.stop() }
    for _ in 0..<100 where playback.player.trialWait == nil { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(playback.player.trialWait?.reason, .pending)
    playback.setPaused(true)
    try await session.maintain(playback)
    XCTAssertFalse(fixture.requests.contains { $0.contains("/handoff ") })
    try await session.refresh(playback)
    XCTAssertEqual(playback.relocation, .moving)
    try await session.maintain(playback)
    XCTAssertNil(playback.player.trialRead)
    try await session.maintain(playback)
    XCTAssertNotNil(playback.player.trialRead)
    XCTAssertNil(playback.relocation)
    XCTAssertNotEqual(playback.state, .failed)
    XCTAssertTrue(playback.paused)
    XCTAssertEqual(playback.budget.count, 0)
  }

  func testDisplayClockCanWaitWithoutAlignedSourceTime() {
    XCTAssertEqual(AetherPlayer.trialDisplayClock(position: 8, buffered: 9)?.picture, 8)
    XCTAssertEqual(AetherPlayer.trialDisplayClock(position: 8, buffered: .nan)?.buffered, 8)
    XCTAssertNil(AetherPlayer.trialDisplayClock(position: .infinity, buffered: 11))
    XCTAssertNil(AetherPlayer.trialDisplayClock(position: -1, buffered: 11))
  }

  func testSingleWaitAcrossPauseExcludesOnlyPausedTime() {
    var trace = TrialPlaybackQuality()
    let start = ContinuousClock.now
    trace.picture(5, now: start)
    trace.pause(true, now: start.advanced(by: .seconds(6)))
    trace.pause(false, now: start.advanced(by: .seconds(186)))
    trace.picture(5, now: start.advanced(by: .seconds(187)))
    trace.picture(6, now: start.advanced(by: .seconds(192)))
    XCTAssertEqual(trace.longest, .seconds(12))
    XCTAssertEqual(trace.total, .seconds(12))
    XCTAssertFalse(trace.withinBudget)
  }

  func testWholeEpisodeQualityCountsRepeatedWaitsButNotPauses() {
    var trace = TrialPlaybackQuality()
    let start = ContinuousClock.now
    trace.picture(5, now: start)
    trace.pause(true, now: start.advanced(by: .seconds(1)))
    trace.pause(false, now: start.advanced(by: .seconds(181)))
    trace.picture(6, now: start.advanced(by: .seconds(182)))
    XCTAssertEqual(trace.total, .seconds(2))
    for i in 1...3 { trace.picture(Double(6+i), now: start.advanced(by: .seconds(182+i*10))) }
    XCTAssertEqual(trace.longest, .seconds(10))
    XCTAssertEqual(trace.total, .seconds(32))
    XCTAssertFalse(trace.withinBudget)
  }

  func testPausedLoopbackUsesOnlyContinuousOverlapAtSameOffset() {
    typealias Wait = ProtectedVideoReader.TrialWait
    let start = ContinuousClock.now
    let earlier = start.advanced(by: .seconds(-60))
    let wait = Wait(reason: .pending, offset: 4, now: earlier)
    func release(_ wait: Wait, _ seconds: Double, buffer: Double = 3,
      pausedSince: ContinuousClock.Instant) -> Bool {
      TrialPlayback.shouldReleasePausedLoopback(wait, pausedSince: pausedSince, bufferedSeconds: buffer,
        now: start.advanced(by: .seconds(seconds)))
    }
    XCTAssertFalse(release(wait, 5.9, buffer: 0.4, pausedSince: start))
    XCTAssertTrue(release(wait, 6, buffer: 0.4, pausedSince: start))
    XCTAssertFalse(release(wait, 29.9, buffer: 0.5, pausedSince: start))
    XCTAssertTrue(release(wait, 30, pausedSince: start))

    let late = Wait(reason: .pending, offset: 4, now: start)
    let retry = Wait(reason: .network, offset: 4, previous: late, now: start.advanced(by: .seconds(20)))
    XCTAssertFalse(release(retry, 29.9, pausedSince: earlier))
    XCTAssertTrue(release(retry, 30, pausedSince: earlier))
    let moved = Wait(reason: .pending, offset: 5, previous: retry, now: start.advanced(by: .seconds(25)))
    XCTAssertFalse(release(moved, 30, pausedSince: earlier))
    XCTAssertFalse(release(wait, 30, pausedSince: start.advanced(by: .seconds(25))))
  }

  #if !targetEnvironment(simulator)
    func testLongPauseBeforeGapKeepsNativePlayback() async throws {
      guard ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" else {
        throw XCTSkip("设置 MPTV_TRIAL_LONG=1 实测缺口前长暂停")
      }
      let (movie, data) = try sample("head.mp4")
      let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length), resumeMS: 21_500)
      let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
      defer { server.cancel() }
      let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
      let close = try presentTrial(playback)
      defer { close() }
      let player = playback.player
      let deadline = ContinuousClock.now.advanced(by: .seconds(30))
      while ContinuousClock.now < deadline {
        if let clock = player.trialClock, clock.picture >= 5.2, clock.buffered - clock.picture > 1.2,
          player.trialWait?.offset == Int64(movie.offset) { break }
        try await Task.sleep(for: .milliseconds(50))
      }
      let clock = try XCTUnwrap(player.trialClock)
      XCTAssertGreaterThanOrEqual(clock.picture, 5.2)
      XCTAssertGreaterThan(clock.buffered - clock.picture, 1.2)
      XCTAssertEqual(player.trialWait?.reason, .pending)
      XCTAssertEqual(player.trialWait?.offset, Int64(movie.offset))
      XCTAssertEqual(player.trialVideoRoute, .loopback)
      let generation = player.generation
      let audio = try XCTUnwrap(player.selectedAudioTrackID)
      let pausedAt = ContinuousClock.now
      playback.setPaused(true)
      Logger.info("[试看实验] 提前暂停 t=\(clock.picture) remaining=\(clock.buffered - clock.picture)")
      while pausedAt.duration(to: .now) < .seconds(28) {
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(playback.paused)
        XCTAssertEqual(player.generation, generation)
        XCTAssertEqual(player.trialVideoRoute, .loopback)
      }
      while player.generation == generation, pausedAt.duration(to: .now) < .seconds(34) {
        try await Task.sleep(for: .milliseconds(100))
      }
      let held = pausedAt.duration(to: .now)
      XCTAssertGreaterThanOrEqual(held, .seconds(30))
      XCTAssertGreaterThan(player.generation, generation)
      XCTAssertEqual(playback.state, .waiting)
      XCTAssertFalse(player.hasFirstFrame)
      Logger.info("[试看实验] 同一缺口暂停 \(held) 后退出回环载入")
      let requests = fixture.requests.count
      try await Task.sleep(until: pausedAt.advanced(by: .seconds(180)), clock: .continuous)
      XCTAssertTrue(playback.paused)
      XCTAssertEqual(playback.state, .waiting)
      XCTAssertEqual(playback.nextOffset, Int64(movie.offset))
      XCTAssertEqual(fixture.requests.count, requests)
      playback.setPaused(false)
      try await Task.sleep(for: .seconds(2))
      XCTAssertEqual(playback.state, .waiting)
      fixture.fill()
      let end = ContinuousClock.now.advanced(by: .seconds(32))
      while player.position < 15.5, ContinuousClock.now < end, playback.state != .failed {
        try await Task.sleep(for: .milliseconds(100))
      }
      Logger.info("[试看实验] 提前暂停 180s 后 \(player.trialVideoRoute.rawValue) start=\(player.loadedStartTime ?? -1) t=\(player.position)")
      XCTAssertEqual(playback.state, .playing)
      XCTAssertEqual(player.trialVideoRoute, .loopback)
      XCTAssertEqual(try XCTUnwrap(player.loadedStartTime), clock.picture, accuracy: 0.15)
      XCTAssertGreaterThanOrEqual(player.position, 15.5)
      XCTAssertEqual(player.selectedAudioTrackID, audio)
      XCTAssertEqual(playback.budget.totalMS, 0)
    }
  #endif

  func testLongPauseAtGapRestartsWithoutSoftwareFallback() async throws {
    guard ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" else {
      throw XCTSkip("设置 MPTV_TRIAL_LONG=1 实测缺块时暂停")
    }
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length), resumeMS: 21_500)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    #if targetEnvironment(simulator)
      let pause = 9
    #else
      let pause = 90
    #endif
    try await play(movie, stream: source(server, size: Int64(data.count)), fixture: fixture,
      hold: 2, checkPause: true, pauseAtGap: pause)
  }

  func testOrganizedTrialRetriesTransientReadButStopsOnDenialAndCorruption() async throws {
    let server = try await PlaybackHTTPFixture.start { _ in
      XCTFail("交接后不能使用插件票据")
      return Data()
    }
    defer { server.cancel() }
    for terminal in [false, true] {
      let reader = try reader(source(server, size: 16))
      defer { reader.retire() }
      var offsets = [Int64]()
      reader.useTrialFile { offset in
        offsets.append(offset)
        if offset == 0 { return Data(0...3) }
        if offsets.count == 2 { throw DiscError.interrupted }
        if terminal { throw DiscError.http(403) }
        if offset == 4 { return Data(4...7) }
        throw URLError(.cannotDecodeContentData)
      }
      let bytes = await Task.detached { Self.readToEnd(reader) }.value
      XCTAssertEqual(bytes, terminal ? Data(0...3) : Data(0...7))
      XCTAssertEqual(offsets, terminal ? [0, 4, 4] : [0, 4, 4, 8])
      XCTAssertNotNil(reader.failure)
    }
  }

  func testNetworkOutageAfterHandoffStaysOnOrganizedFile() async throws {
    guard ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" else {
      throw XCTSkip("设置 MPTV_TRIAL_LONG=1 实测整理后断网")
    }
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length))
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    var failures = 0
    let organized: ProtectedVideoReader.TrialRead = { offset in
      let start = Int(offset)
      if let hole = fixture.hole, hole.contains(start) {
        failures += 1
        throw DiscError.interrupted
      }
      let end = min(start + 262_144, data.count)
      if let hole = fixture.hole, start < hole.lowerBound { return data[start..<min(end, hole.lowerBound)] }
      return data[start..<end]
    }
    try await play(movie, stream: source(server, size: Int64(data.count)), fixture: fixture,
      hold: 24, checkPause: false, organized: organized)
    XCTAssertGreaterThan(failures, 2)
    XCTAssertTrue(fixture.requests.isEmpty)
  }

  func testLongNetworkOutageResumesAtLastPictureWithoutSkipping() async throws {
    guard ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" else {
      throw XCTSkip("设置 MPTV_TRIAL_LONG=1 实测播放中持续 503")
    }
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length))
    let server = try await PlaybackHTTPFixture.start { request in
      let reply = fixture.respond(request)
      if reply.starts(with: "HTTP/1.1 503".utf8) {
        return Data("HTTP/1.1 503 Busy\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      return reply
    }
    defer { server.cancel() }
    try await play(movie, stream: source(server, size: Int64(data.count)), fixture: fixture,
      hold: 40, checkPause: false)
    let requests = fixture.requests.map { $0.lowercased() }
    XCTAssertFalse(requests.contains { $0.hasPrefix("post /trial/gap ") })
    XCTAssertTrue(requests.contains { $0.contains("range: bytes=\(movie.offset)-\(movie.offset)\r\n") })
    XCTAssertLessThan(requests.count, 120)
  }

  func testOverBudgetCandidateWaitsAndDoesNotOverridePause() async throws {
    let (movie, data) = try sample("head.mp4")
    try await exercise(movie, data: data, hold: 2, checkPause: true)
  }

  func testReopenWaitsForContiguousBytesAndSurvivesAnotherLongGapBeforeFrame() async throws {
    guard ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" else {
      throw XCTSkip("设置 MPTV_TRIAL_LONG=1 实测重开后的再次断供")
    }
    let (movie, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length))
    struct Progress {
      var initialProbes = 0
      var reopenedEarly = false
      var secondGap: ContinuousClock.Instant?
      var nextProbes = 0
    }
    let progress = OSAllocatedUnfairLock(initialState: Progress())
    let server = try await PlaybackHTTPFixture.start { request in
      let raw = fixture.respond(request)
      guard request.hasPrefix("GET "), raw.starts(with: "HTTP/1.1 206".utf8) else { return raw }
      guard let range = request.lowercased().split(whereSeparator: \.isNewline)
        .first(where: { $0.hasPrefix("range: bytes=") }) else { return raw }
      let parts = range.dropFirst("range: bytes=".count).split(separator: "-").compactMap { Int($0) }
      let probe = parts.count == 2 && parts[0] == parts[1]
      return progress.withLock { value in
        if value.initialProbes < 2 {
          guard probe, parts[0] == movie.offset else {
            if value.initialProbes == 1 { value.reopenedEarly = true }
            return raw
          }
          value.initialProbes += 1
          let hint = value.initialProbes == 1 ? 1 : data.count - movie.offset
          return Data("HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes \(movie.offset)-\(movie.offset)/\(data.count)\r\nX-Trial-Contiguous-Bytes: \(hint)\r\nConnection: close\r\n\r\n".utf8) + data[movie.offset...movie.offset]
        }
        if value.secondGap == nil { value.secondGap = .now }
        if probe { value.nextProbes += 1 }
        if let began = value.secondGap, began.duration(to: .now) < .seconds(14) {
          return Data("HTTP/1.1 503 Service Unavailable\r\nX-Trial-State: pending\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return raw
      }
    }
    defer { server.cancel() }
    let suite = "TrialPreferences.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "guest", defaults: defaults)
    var settings = TrackSettings()
    settings.audio = .mandarin
    settings.mode = .off
    settings.defaultTextStyle = .system("test-profile")
    XCTAssertTrue(store.saveSettings(settings))
    try await play(movie, stream: source(server, size: Int64(data.count)), fixture: fixture,
      hold: 23, checkPause: false, trackStore: store)
    let outcome = progress.withLock { $0 }
    XCTAssertEqual(outcome.initialProbes, 2)
    XCTAssertFalse(outcome.reopenedEarly)
    XCTAssertGreaterThan(outcome.nextProbes, 0)
    XCTAssertEqual(store.settings, settings)
  }

  func testRealPlayerResumesAfterLongGap() async throws {
    try await checkLongWait("head.mp4")
  }

  func testSoftwareMKVResumesAfterLongGap() async throws {
    try await checkLongWait("software.mkv")
  }

  private func checkLongWait(_ name: String) async throws {
    guard ProcessInfo.processInfo.environment["MPTV_TRIAL_LONG"] == "1" else {
      throw XCTSkip("设置 MPTV_TRIAL_LONG=1 实测长时间断供")
    }
    let (movie, data) = try sample(name)
    for hold in [10, 30, 45] {
      try await exercise(movie, data: data, hold: hold)
    }
  }

  func testTrialUsesDetailEpisodeAndDoesNotInventALibraryIdentity() {
    let episode = MoviePilotEpisode(.init(id: 31, episodeNumber: 3, seasonNumber: 7,
      name: "风起 · 上", overview: "剧集简介", airDate: "2025-04-05"), season: 2, index: 1)
    var metadata = episode.playbackMetadata(seriesName: "四月", stillURL: nil)
    let item = BaseItemDto(trial: metadata)
    XCTAssertEqual(item.parentTitle, "四月")
    XCTAssertEqual(item.displayTitle, "风起 · 上")
    XCTAssertEqual(item.seasonEpisodeLabel, "第 2 季第 3 集")
    XCTAssertEqual(item.overview, "剧集简介")
    XCTAssertNil(item.id)
    XCTAssertNil(item.queuedEpisode)
    metadata.title = "EP03"
    XCTAssertNil(BaseItemDto(trial: metadata).name)
    metadata.seriesName = nil
    XCTAssertEqual(BaseItemDto(trial: metadata).displayTitle, "第 2 季第 3 集")
  }

  func testTrialControlsShowRuntimeButNeverSeekOrCreateLibraryPlayback() async throws {
    let (_, data) = try sample("head.mp4")
    let fixture = TrialFixture(data, missing: data.count..<(data.count + 1), resumeMS: nil)
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let playback = try TrialPlayback(stream: source(server, size: Int64(data.count)))
    var exits = 0
    let screen = MediaSession(trial: playback, metadata: .init(title: "初见", seriesName: "青之箱",
      seasonNumber: 1, episodeNumber: 3)) { _ in exits += 1 }
    XCTAssertEqual(screen.item.parentTitle, "青之箱")
    XCTAssertEqual(screen.item.name, "初见")
    XCTAssertEqual(screen.item.seasonEpisodeLabel, "第 1 季第 3 集")
    let close = try presentTrial(playback, screen: screen)
    defer { close() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while screen.seconds < .seconds(1), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(screen.canControlPlayback)
    XCTAssertFalse(screen.isPlayerCovered)
    XCTAssertGreaterThan(screen.timelineSeconds, .zero)
    XCTAssertGreaterThan(try XCTUnwrap(screen.timelineRuntime), .seconds(20))
    XCTAssertNil(screen.librarySession)
    XCTAssertNil(screen.queue)
    XCTAssertTrue(screen.chapters.loaded.isEmpty)
    XCTAssertTrue(screen.availableRates.isEmpty)
    XCTAssertFalse(screen.canSeek)
    XCTAssertFalse(screen.seek(by: .seconds(10)))
    func controller(_ vc: UIViewController?) -> VideoPlayer.UIContainerViewController? {
      if let container = vc as? VideoPlayer.UIContainerViewController { return container }
      for child in vc?.children ?? [] {
        if let found = controller(child) { return found }
      }
      return nil
    }
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = try XCTUnwrap(scene.windows.first(where: \.isKeyWindow))
    let container = try XCTUnwrap(controller(window.rootViewController))
    let state = container.viewState
    let focus = UIFocusSystem.focusSystem(for: window)
    let until = ContinuousClock.now.advanced(by: .seconds(3))
    while !state.isProgressBarFocused, ContinuousClock.now < until {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(state.isProgressBarFocused)
    XCTAssertTrue(focus?.focusedItem is UISliderContainer<Double>)
    let panel = try XCTUnwrap(state.singleSupplement as? MediaDetailsSupplement)
    let info = try XCTUnwrap(screen.readMediaInfo())
    XCTAssertEqual(info.fileSize, PlaybackMediaInfo.fileSize(Int64(data.count)))
    XCTAssertEqual(info.source, "边下边播插件")
    let rows = MediaDetailsFullContent.liveRows(info).map(\.title)
    XCTAssertTrue(rows.contains("取流速度"))
    XCTAssertFalse(rows.contains("下载速度"))
    XCTAssertTrue(rows.contains("缓冲"))
    XCTAssertTrue(rows.contains("片源读取"))
    state.selectedSupplementID = panel.id
    let opened = ContinuousClock.now.advanced(by: .seconds(3))
    while !state.focusCoordinator.focusedIDs.contains(panel.preferredFocusID), ContinuousClock.now < opened {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(state.isPresentingSupplement)
    XCTAssertTrue(state.focusCoordinator.focusedIDs.contains(panel.preferredFocusID))
    XCTAssertNotNil(focus?.focusedItem)
    XCTAssertFalse(focus?.focusedItem is UISliderContainer<Double>)
    state.showsDetailedMediaInfo = true
    let dismiss = ContinuousClock.now
    XCTAssertTrue(container.handleMenuBegan(from: .responder, at: dismiss))
    container.handleMenuEnded(from: .responder, at: dismiss)
    let returned = ContinuousClock.now.advanced(by: .seconds(3))
    while !state.isProgressBarFocused, ContinuousClock.now < returned {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertFalse(state.isPresentingSupplement)
    XCTAssertTrue(state.isProgressBarFocused)
    XCTAssertTrue(focus?.focusedItem is UISliderContainer<Double>)
    XCTAssertEqual(exits, 0)
    XCTAssertTrue(screen.playbackState.showsAudioButton)
    XCTAssertTrue(screen.playbackState.showsSubtitleButton)
    XCTAssertEqual(screen.playbackItem?.audioStreams.count, 2)
    XCTAssertEqual(screen.playbackItem?.subtitleStreams.count, 1)
    container.handlePlayPauseBegan()
    container.handlePlayPauseEnded()
    XCTAssertTrue(playback.paused)
    XCTAssertFalse(screen.seek(to: .zero))
    XCTAssertFalse(screen.seekOnTimeline(to: .seconds(15), using: nil))
    let before = screen.seconds
    for direction in [UIPress.PressType.leftArrow, .rightArrow] {
      container.onPressEvent.send(.testing(direction, .began))
      container.onPressEvent.send(.testing(direction, .ended))
    }
    state.beginScrub()
    state.moveScrub(by: .seconds(10))
    state.beginScan(.forward)
    state.beginScan(.backward)
    XCTAssertFalse(state.isScrubbing)
    XCTAssertNil(state.scan)
    XCTAssertEqual(before, screen.seconds)
    XCTAssertTrue(state.isProgressBarFocused)
    container.handlePlayPauseBegan()
    container.handlePlayPauseEnded()
    XCTAssertFalse(playback.paused)
    let now = ContinuousClock.now
    XCTAssertTrue(container.handleMenuBegan(from: .responder, at: now))
    container.handleMenuEnded(from: .responder, at: now)
    XCTAssertEqual(exits, 0)
    XCTAssertEqual(state.presentation, .hidden)
    let next = now.advanced(by: .seconds(2))
    XCTAssertTrue(container.handleMenuBegan(from: .responder, at: next))
    container.handleMenuEnded(from: .responder, at: next)
    XCTAssertEqual(exits, 1)
    screen.stop()
    XCTAssertEqual(exits, 1)
  }

  private func exercise(_ movie: Movie, data: Data, hold: Int?, checkPause: Bool = false) async throws {
    let fixture = TrialFixture(data, missing: movie.offset..<(movie.offset + movie.length),
      resumeMS: checkPause ? 21_500 : (hold == nil ? movie.resumeMS : nil))
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    try await play(movie, stream: source(server, size: Int64(data.count)), fixture: fixture,
      hold: hold, checkPause: checkPause)
  }

  #if targetEnvironment(simulator)
    func testLocalTorrentTransferWhilePlaying() async throws {
      guard let path = ProcessInfo.processInfo.environment["MPTV_TRIAL_TRANSFER"] else {
        throw XCTSkip("需要隔离的本机 qB 和 MP 整理测试服务")
      }
      struct Sample: Decodable {
        let port: UInt16
        let source_id: String
        let size_bytes: Int64
        let created_at: String
        let pack_episode: Int?
        let history_id: Int?
      }
      let data = try Data(contentsOf: URL(fileURLWithPath: path))
      let sample = try JSONDecoder().decode(Sample.self, from: data)
      let target = TrialStreamClient.Target(history_id: sample.history_id ?? 1, subscription_id: 9, created_at: sample.created_at,
        media_source: "themoviedb", media_id: "123", season: 1, episode: sample.pack_episode ?? 1,
        episode_group: nil, downloader: "local", season_packs: sample.pack_episode == nil ? nil : true)
      let movie = Movie(name: "tail.mp4", offset: 2 << 20, length: 1 << 20, resumeMS: 12_000)
      try await playTransfer(movie, port: sample.port, target: target, source: sample.source_id,
        size: sample.size_bytes, fixture: nil)
    }

    /// 只读本机隔离实验生成的短期清单，票据不经命令行或测试日志。
    func testLocalTorrentSkipsUsingRealIndex() async throws {
      guard let path = ProcessInfo.processInfo.environment["MPTV_TRIAL_LIVE"] else {
        throw XCTSkip("需要隔离的本地 qB 测试服务")
      }
      struct Sample: Decodable {
        let name: String
        let ticket: String
        let source_id: String
        let size_bytes: Int64
        let port: UInt16
      }
      let data = try Data(contentsOf: URL(fileURLWithPath: path))
      let samples = try JSONDecoder().decode([Sample].self, from: data)
      XCTAssertEqual(Set(samples.map(\.name)), ["head.mp4", "tail.mp4", "native.mkv", "software.mkv"])
      for sample in samples {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:\(sample.port)/trial"))
        let stream = try XCTUnwrap(TrialStream(endpoint: endpoint, sourceID: sample.source_id,
          ticket: sample.ticket, size: sample.size_bytes, videoStreamIndex: 0))
        let movie = Movie(name: sample.name, offset: 2 << 20, length: 1 << 20, resumeMS: 12_000)
        try await play(movie, stream: stream, fixture: nil, hold: nil, checkPause: false)
      }
    }
  #endif

  private func presentTrial(_ playback: TrialPlayback, screen: MediaSession? = nil) throws -> @MainActor () -> Void {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let controls = screen ?? MediaSession(trial: playback, metadata: .init(title: "试播样本")) { _ in }
    window.rootViewController = UIHostingController(rootView:
      TrialPlaybackScreen(api: APIService.isolatedTestingInstance(), controls: controls, cancel: { controls.stop() }))
    window.makeKeyAndVisible()
    let task = Task { await playback.run() }
    return {
      task.cancel()
      playback.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
  }

  private func play(_ movie: Movie, stream: TrialStream, fixture: TrialFixture?,
    hold: Int?, checkPause: Bool, session: TrialTicketSession? = nil,
    trackStore: TrackMemoryStore? = nil, pauseAtGap: Int? = nil,
    organized: ProtectedVideoReader.TrialRead? = nil) async throws {
    let playback = TrialPlayback(stream: stream, trackStore: trackStore ?? .disabled)
    playback.player.trialRead = organized
    session?.bind(playback)
    let screen = MediaSession(trial: playback, metadata: .init(title: "缺块恢复")) { _ in }
    let close = try presentTrial(playback, screen: screen)
    defer { close() }
    let began = ContinuousClock.now
    var stalled: ContinuousClock.Instant?
    var filled = false
    var hadGap = false
    var lastState: TrialPlayback.State?
    var initialAudio: Int?
    var reached = false
    let player = playback.player
    var route = VideoRoute.none
    var firstLoad: UInt64?
    var handoffPosition: Double?
    var nextCheck = ContinuousClock.now
    var resumeAnchor: Double?
    let limit = (hold ?? 0) + (pauseAtGap ?? 0) + (trackStore == nil ? 30 : 52)
    while began.duration(to: .now) < .seconds(limit) {
      try await Task.sleep(for: .milliseconds(100))
      if player.trialVideoRoute != .none { route = player.trialVideoRoute }
      if player.trialWait?.offset == Int64(movie.offset) { hadGap = true }
      if let session {
        if firstLoad == nil { firstLoad = player.generation }
        if nextCheck <= .now {
          try await session.maintain(playback)
          nextCheck = .now.advanced(by: .seconds(1))
        }
        XCTAssertEqual(player.generation, firstLoad)
        if player.trialRead != nil, handoffPosition == nil { handoffPosition = player.position }
      }
      if lastState != playback.state {
        Logger.info("[试看实验] \(movie.name) \(route.rawValue) \(playback.state) t=\(player.position) buffer=\(player.trialClock?.buffered ?? -1)")
        lastState = playback.state
      }
      if playback.state == .failed || playback.state == .ended { break }
      if playback.state == .playing, initialAudio == nil { initialAudio = player.selectedAudioTrackID }
      if playback.state == .waiting, stalled == nil {
        XCTAssertGreaterThan(player.position, 4, "不能把起播时的静止首帧当成卡顿")
        stalled = .now
        if playback.waitingForNetwork {
          resumeAnchor = player.position
          XCTAssertNil(playback.relocation)
        }
      }
      if let hold, let stalled, !filled, stalled.duration(to: .now) >= .seconds(hold) {
        XCTAssertEqual(playback.state, .waiting)
        XCTAssertGreaterThan(screen.seconds, .seconds(4), "等待期间保留上次画面位置")
        XCTAssertGreaterThan(screen.runtime ?? .zero, .seconds(20))
        XCTAssertFalse(screen.isWaitingForFirstFrame)
        XCTAssertFalse(screen.canSeek)
        XCTAssertFalse(screen.canChangeTracks)
        XCTAssertLessThanOrEqual(player.position, 10.75, "断供时不能让时钟继续空走")
        if checkPause { playback.setPaused(true) }
        let fixture = try XCTUnwrap(fixture)
        if let pauseAtGap {
          XCTAssertEqual(player.trialWait?.reason, .pending)
          let anchor = player.position
          let generation = player.generation
          let native = route == .loopback
          Logger.info("[试看实验] 缺块暂停 \(pauseAtGap)s \(route.rawValue) at=\(anchor)")
          for second in 1...pauseAtGap {
            try await Task.sleep(for: .seconds(1))
            XCTAssertTrue(playback.paused)
            XCTAssertEqual(playback.state, .waiting)
            if native, second == 8 {
              XCTAssertGreaterThan(player.generation, generation)
              XCTAssertFalse(player.hasFirstFrame)
            }
          }
          XCTAssertEqual(playback.nextOffset, Int64(movie.offset))
          XCTAssertEqual(fixture.requests.filter { $0.hasPrefix("POST /trial/gap ") }.count, 1)
          playback.setPaused(false)
          try await Task.sleep(for: .seconds(2))
          XCTAssertEqual(playback.state, .waiting)
          XCTAssertEqual(playback.budget.totalMS, 0)
          if native { resumeAnchor = anchor }
        }
        fixture.fill()
        filled = true
        if checkPause, pauseAtGap == nil {
          let before = player.position
          try await Task.sleep(for: .seconds(1.5))
          XCTAssertTrue(playback.paused)
          XCTAssertEqual(player.position, before, accuracy: 0.4)
          XCTAssertEqual(fixture.requests.filter { $0.hasPrefix("POST /trial/gap ") }.count, 1)
          playback.setPaused(false)
        }
      }
      if playback.state == .playing, player.hasFirstFrame, player.trialWait == nil,
        session == nil || handoffPosition.map({ player.position > $0 + 0.25 }) == true,
        player.position > Double(movie.resumeMS) / 1000 + 1.5 {
        reached = true
        break
      }
    }
    let summary = "\(movie.name) \(route.rawValue) hold=\(hold ?? 0) state=\(playback.state) "
      + "skipped=\(playback.budget.totalMS)ms position=\(player.position) requests=\(fixture?.requests.count ?? 0)"
    Logger.info("[试看实验] \(summary)")
    if let resumeAnchor {
      XCTAssertEqual(try XCTUnwrap(player.loadedStartTime), resumeAnchor, accuracy: 0.15)
    }
    XCTAssertTrue(hadGap, summary)
    if session != nil {
      XCTAssertNotNil(player.trialRead, summary)
      let info = try XCTUnwrap(screen.readMediaInfo())
      XCTAssertEqual(info.source, "已整理文件")
      XCTAssertEqual(info.fileSize, PlaybackMediaInfo.fileSize(stream.size))
      XCTAssertTrue(MediaDetailsFullContent.liveRows(info).contains { $0.title == "取流速度" })
    }
    if hold != nil { XCTAssertNotNil(stalled, summary) }
    XCTAssertTrue(reached, summary)
    XCTAssertNotNil(initialAudio, summary)
    XCTAssertEqual(player.selectedAudioTrackID, initialAudio, summary)
    if let trackStore {
      XCTAssertEqual(initialAudio, 2, "首选国语应选第二条音轨")
      XCTAssertNil(player.selectedSubtitleTrackID)
      XCTAssertEqual(player.subtitleMode, .off)
      XCTAssertEqual(player.subtitleStyle, trackStore.settings.subtitleStyle)
    }
    XCTAssertEqual(playback.attempts, hold == nil && session == nil ? 1 : 0, summary)
    XCTAssertEqual(playback.budget.count, hold == nil && session == nil ? 1 : 0, summary)
    XCTAssertLessThanOrEqual(playback.budget.totalMS, 10_000, summary)
    XCTAssertEqual(filled, hold != nil, summary)
    #if targetEnvironment(simulator)
      // 模拟器没有 VideoToolbox 硬解，H.264 也可由软件解码。原生路径须另在真机覆盖。
      XCTAssertTrue([VideoRoute.software, .loopback].contains(route), summary)
    #else
      XCTAssertEqual(route, movie.name == "software.mkv" ? .software : .loopback, summary)
    #endif
  }
}
