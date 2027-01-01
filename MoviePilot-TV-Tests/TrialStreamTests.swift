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

  init(_ data: Data, missing: Range<Int>, reason: String = "pending", resumeMS: Int64? = nil) {
    self.data = data
    self.reason = reason
    self.resumeMS = resumeMS
    state = .init(initialState: State(hole: missing))
  }

  var requests: [String] { state.withLock { $0.requests } }
  func fill() { state.withLock { $0.hole = nil } }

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
      if request.hasPrefix("POST \(api)plugin/TrialStream/open ") {
        let receipt = #"{"source_id":"sample","session_id":"session","ticket":"fixture-ticket","video_stream_index":0,"size_bytes":\#(data.count),"expires_at":\#(Int(Date().timeIntervalSince1970)+300),"handoff":true}"#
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

  func testHandoffContinuesAtEachReadersExactOffset() async throws {
    let fixture = TrialFixture(Data(0...15), missing: 3..<16, reason: "gone")
    let server = try await PlaybackHTTPFixture.start(responseForRequest: fixture.respond)
    defer { server.cancel() }
    let reader = try reader(source(server, size: 16))
    defer { reader.retire() }
    let side = try XCTUnwrap(reader.makeIndependentReader())
    let result = Task.detached {
      var data = Data()
      var byte: UInt8 = 0
      while reader.read(&byte, size: 1) == 1 { data.append(byte) }
      return data
    }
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
      let result = Task.detached {
        var data = Data()
        var byte: UInt8 = 0
        while reader.read(&byte, size: 1) == 1 { data.append(byte) }
        return data
      }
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
      let result = Task.detached {
        var data = Data()
        var byte: UInt8 = 0
        while reader.read(&byte, size: 1) == 1 { data.append(byte) }
        return data
      }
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

  private func samples() throws -> [(Movie, Data)] {
    let folder = ProcessInfo.processInfo.environment["MPTV_TRIAL_FIXTURES"].map { URL(fileURLWithPath: $0) }
    guard let dir = folder ?? Bundle(for: Self.self).url(forResource: "TrialOffline", withExtension: "bundle") else {
      throw XCTSkip("先用 scripts/trial-fixtures.py 生成本地断供样本")
    }
    let manifest = try Data(contentsOf: dir.appendingPathComponent("samples.json"))
    let movies = try JSONDecoder().decode([Movie].self, from: manifest)
    XCTAssertEqual(movies.count, 4)
    return try movies.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0.name))) }
  }

  func testRealPlayerSkipsMissingVideoPacketAndKeepsPlaying() async throws {
    for (movie, data) in try samples() {
      try await exercise(movie, data: data, hold: nil)
    }
  }

  func testMissingWholePieceKeepsOriginalFileOffsets() async throws {
    let (movie, data) = try XCTUnwrap(samples().first { $0.0.name == "head.mp4" })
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
    let (movie, data) = try XCTUnwrap(samples().first { $0.0.name == "head.mp4" })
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

  func testRenewalDetectsMoveBeforeNextRangeAndKeepsPause() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let (_, data) = try XCTUnwrap(samples().first { $0.0.name == "head.mp4" })
    let fixture = TrialFixture(data, missing: 0..<data.count)
    let opens = OSAllocatedUnfairLock(initialState: 0)
    let slow = ProcessInfo.processInfo.environment["MPTV_TRIAL_SLOW_RENEWAL"] == "1"
    let server = try await PlaybackHTTPFixture.start(responseForRequest: { request in
      if request.hasPrefix("POST /prefix/api/v1/plugin/TrialStream/open "),
        opens.withLock({ $0 += 1; return $0 > 1 }) {
        return Data("HTTP/1.1 409 Conflict\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      if slow, request.hasPrefix("POST /prefix/api/v1/storage/download ") {
        Thread.sleep(forTimeInterval: 13)
      }
      return fixture.respond(request)
    }, beforeClosing: { try? await Task.sleep(for: .milliseconds(100)) })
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

  func testOverBudgetCandidateWaitsAndDoesNotOverridePause() async throws {
    let (movie, data) = try XCTUnwrap(samples().first { $0.0.name == "head.mp4" })
    try await exercise(movie, data: data, hold: 2, checkPause: true)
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
    let (movie, data) = try XCTUnwrap(samples().first { $0.0.name == name })
    for hold in [10, 30, 45] {
      try await exercise(movie, data: data, hold: hold)
    }
  }

  private struct TrialSurface: View {
    let playback: TrialPlayback
    var body: some View { playback.surface }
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
      }
      let data = try Data(contentsOf: URL(fileURLWithPath: path))
      let sample = try JSONDecoder().decode(Sample.self, from: data)
      let target = TrialStreamClient.Target(history_id: 1, subscription_id: 9, created_at: sample.created_at,
        media_source: "themoviedb", media_id: "123", season: 1, episode: 1, episode_group: nil, downloader: "local")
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

  private func play(_ movie: Movie, stream: TrialStream, fixture: TrialFixture?,
    hold: Int?, checkPause: Bool, session: TrialTicketSession? = nil) async throws {
    let playback = TrialPlayback(stream: stream)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: TrialSurface(playback: playback))
    window.makeKeyAndVisible()
    let task = Task { await playback.run() }
    defer {
      task.cancel()
      playback.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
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
    var nextCheck = ContinuousClock.now
    while began.duration(to: .now) < .seconds((hold ?? 0) + 30) {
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
      }
      if let hold, let stalled, !filled, stalled.duration(to: .now) >= .seconds(hold) {
        XCTAssertEqual(playback.state, .waiting)
        XCTAssertLessThanOrEqual(player.position, 10.75, "断供时不能让时钟继续空走")
        if checkPause { playback.setPaused(true) }
        let fixture = try XCTUnwrap(fixture)
        fixture.fill()
        filled = true
        if checkPause {
          let before = player.position
          try await Task.sleep(for: .seconds(1.5))
          XCTAssertTrue(playback.paused)
          XCTAssertEqual(player.position, before, accuracy: 0.4)
          XCTAssertEqual(fixture.requests.filter { $0.hasPrefix("POST /trial/gap ") }.count, 1)
          playback.setPaused(false)
        }
      }
      if playback.state == .playing, player.hasFirstFrame, player.trialWait == nil,
        player.position > Double(movie.resumeMS) / 1000 + 1.5 {
        reached = true
        break
      }
    }
    let summary = "\(movie.name) \(route.rawValue) hold=\(hold ?? 0) state=\(playback.state) "
      + "skipped=\(playback.budget.totalMS)ms position=\(player.position) requests=\(fixture?.requests.count ?? 0)"
    Logger.info("[试看实验] \(summary)")
    XCTAssertTrue(hadGap, summary)
    if session != nil { XCTAssertNotNil(player.trialRead, summary) }
    if hold != nil { XCTAssertNotNil(stalled, summary) }
    XCTAssertTrue(reached, summary)
    XCTAssertNotNil(initialAudio, summary)
    XCTAssertEqual(player.selectedAudioTrackID, initialAudio, summary)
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
