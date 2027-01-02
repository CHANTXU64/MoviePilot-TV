import Foundation
import XCTest

@testable import MoviePilot_TV

/// 按「方法 路径」回固定内容，并记下发出的请求。
private final class LiveTVServerStub: URLProtocol {
  nonisolated struct Call: Sendable {
    let line: String
    let query: [String: String]
    let headers: [String: String]
    let body: JSONValue?
  }

  nonisolated struct Reply: Sendable {
    var status = 200
    var body = "{}"
    var gate: DispatchSemaphore?
    var error: URLError.Code?
  }

  nonisolated(unsafe) static var replies: [String: Reply] = [:]
  nonisolated(unsafe) private static var recorded: [Call] = []
  private nonisolated static let lock = NSLock()

  static var calls: [Call] { lock.withLock { recorded } }
  static func reset() { lock.withLock { recorded = []; replies = [:] } }
  static func calls(to line: String) -> [Call] { calls.filter { $0.line == line } }

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [LiveTVServerStub.self]
    return URLSession(configuration: configuration)
  }()

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    // 保留结尾的斜杠：Dispatcharr 少了它会跳转。
    let line = "\(request.httpMethod ?? "GET") \(url.path(percentEncoded: false))"
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let call = Call(
      line: line, query: Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 }),
      headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request))
    let reply = Self.lock.withLock {
      Self.recorded.append(call)
      if let channel = call.query["channel_id"], let reply = Self.replies[line + "?channel_id=" + channel] {
        return reply
      }
      if let page = call.query["page"], let reply = Self.replies[line + "?page=" + page] { return reply }
      return Self.replies[line] ?? Reply(status: 404)
    }
    if let gate = reply.gate { _ = gate.wait(timeout: .now() + 3) }
    if let error = reply.error {
      client?.urlProtocol(self, didFailWithError: URLError(error))
      return
    }
    let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if reply.status != 204 { client?.urlProtocol(self, didLoad: Data(reply.body.utf8)) }
    client?.urlProtocolDidFinishLoading(self)
  }

  private static func body(of request: URLRequest) -> JSONValue? {
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
    return try? JSONDecoder().decode(JSONValue.self, from: data)
  }
}

private extension JSONValue {
  subscript(key: String) -> JSONValue? {
    if case .object(let fields) = self { return fields[key] }
    return nil
  }
}

/// 三种来源各自怎么读频道、节目单、开流和录制。返回内容取自真实的 Dispatcharr v0.35.1 和 Jellyfin 10.10.7（与 Emby 同一套接口）。
@MainActor
final class LiveTVProviderTests: XCTestCase {
  nonisolated deinit {}

  private struct DirectAccess: EmbyLiveTVAccess {
    let connection: EmbyServerConnection
    func withConnection<T>(_ body: (EmbyServerConnection) async throws -> T) async throws -> T {
      try await body(connection)
    }
  }

  private let emby = EmbyLiveTVProvider(access: DirectAccess(connection: EmbyServerConnection(
    serverName: "家里",
    client: EmbyClient(
      baseURL: URL(string: "http://emby.test/proxy")!, apiKey: "emby-key", deviceID: "tv",
      session: LiveTVServerStub.session),
    userID: "u1")))
  private lazy var service = APIService.isolatedTestingInstance()
  private lazy var dispatcharr = dispatcharr(at: "dvr.test:9191/")
  private func dispatcharr(at address: String) -> DispatcharrLiveTVProvider {
    DispatcharrLiveTVProvider(
      server: DispatcharrServer(address: address, apiKey: "dvr-key"), accountData: { [service] in service.accountData },
      session: LiveTVServerStub.session)
  }
  private let now = XMLTVGuideParser.isoDate("2026-12-25T07:40:00Z")!

  override func setUp() async throws {
    LiveTVServerStub.reset()
    reply("GET /proxy/Users/u1", #"{"Id":"u1","Policy":{"EnableLiveTvAccess":true,"EnableLiveTvManagement":true}}"#)
  }

  private func reply(_ line: String, _ body: String = "{}", status: Int = 200) {
    LiveTVServerStub.replies[line] = .init(status: status, body: body)
  }

  private func failure<T>(_ work: () async throws -> T) async -> LiveTVSourceError? {
    do { _ = try await work(); return nil } catch { return error as? LiveTVSourceError }
  }

  private func channel(_ id: String, guideID: String? = nil, url: String? = nil) -> LiveTVChannel {
    LiveTVChannel(
      id: id, name: "频道", groups: [], logo: nil, guideID: guideID, guideName: nil,
      streams: [LiveTVStream(url: url.flatMap(URL.init(string:)), label: nil, headers: [:])])
  }

  private func program(_ title: String, id: String? = "86", start: String = "2026-12-25T08:00:00Z") -> LiveTVProgram {
    let start = XMLTVGuideParser.isoDate(start)!
    return LiveTVProgram(
      id: id, title: title, subtitle: nil, overview: nil, category: nil, start: start,
      end: start.addingTimeInterval(1800))
  }

  // MARK: 公用

  func testSeriesNameInDomesticGuide() {
    for (title, name) in [
      ("狂飙(9)", "狂飙"), ("黄金剧场:毛泽东(43)", "毛泽东"), ("小城大事34/40", "小城大事"),
      ("神奇阿呦之最强流星人[46]", "神奇阿呦之最强流星人"), ("经典剧场46集：苍狼(2)", "苍狼"),
      ("综艺喜乐汇-2026-1354 大河之水13/36", "大河之水"), ("奔跑吧第12期", "奔跑吧"), ("新闻联播", "新闻联播"),
      ("庆余年第二季（5）", "庆余年第二季"), ("(9)", "(9)"),
    ] { XCTAssertEqual(LiveTVSeriesTitle.name(in: title), name, title) }
  }

  func testServerDates() {
    let expected = XMLTVGuideParser.date("20261225080000 +0000")
    for text in [
      "2026-12-25T08:00:00Z", "2026-12-25T08:00:00.0000000Z", "2026-12-25T16:00:00+08:00", "2026-12-25T08:00:00.5+00:00",
    ] { XCTAssertEqual(XMLTVGuideParser.isoDate(text), expected, text) }
    XCTAssertNil(XMLTVGuideParser.isoDate("明天"))
  }

  func testRecordingCoversOnlyItsOwnProgram() {
    let program = program("新闻")
    func recording(_ offset: TimeInterval, status: LiveTVRecording.Status = .scheduled) -> LiveTVRecording {
      LiveTVRecording(
        id: "1", status: status, title: "", subtitle: nil, overview: nil, channelID: "10", channelName: nil,
        start: program.start.addingTimeInterval(offset - 120), end: program.end.addingTimeInterval(offset + 300))
    }
    XCTAssertTrue(recording(0).covers(program, on: channel("10")), "提前开始、推迟结束也算")
    XCTAssertFalse(recording(0).covers(program, on: channel("11")))
    XCTAssertFalse(recording(-1800).covers(program, on: channel("10")), "前一个节目推迟结束，不算录了这个")
    XCTAssertFalse(recording(0, status: .completed).covers(program, on: channel("10")))
    let long = LiveTVRecording(
      id: "wide", status: .scheduled, title: program.title, subtitle: nil, overview: nil, channelID: "10", channelName: nil,
      start: program.start.addingTimeInterval(-3600), end: program.end.addingTimeInterval(3600))
    XCTAssertFalse(long.covers(program, on: channel("10")))
  }

  func testDispatcharrRecordingSurvivesGuideRefresh() async throws {
    let program = program("狂飙(9)", id: "3744", start: "2099-12-26T12:00:00Z")
    reply("GET /api/channels/recordings/", """
      [{"id":6,"start_time":"2099-12-26T11:50:00Z","end_time":"2099-12-26T12:50:00Z","channel":10,"custom_properties":{"program":{"id":114,"title":"狂飙(9)","start_time":"2099-12-26T12:00:00+00:00","end_time":"2099-12-26T12:30:00+00:00"}}}]
      """)
    let recorder = try XCTUnwrap(dispatcharr.recorder)
    let recording = try await recorder.recordings()[0]
    XCTAssertTrue(recording.covers(program, on: channel("10")), "更新节目单后编号变了，还是同一个节目")
    try await recorder.record(program, on: channel("10"))
    XCTAssertTrue(LiveTVServerStub.calls(to: "POST /api/channels/recordings/").isEmpty, "不能再录一份")
  }

  // MARK: Emby

  func testEmbyChannelsAndGuide() async throws {
    reply("GET /proxy/LiveTv/Channels", """
      {"Items":[{"Name":"CCTV-1综合","Id":"301","TagItems":[{"Name":"央视","Id":9}],"ImageTags":{"Primary":"t1"}},
      {"Name":"没有编号"},{"Name":"湖北卫视","Id":"302","ImageTags":{}}],"TotalRecordCount":3}
      """)
    reply("GET /proxy/LiveTv/Programs", """
      {"Items":[
      {"Name":"晚间","Id":"2","ChannelId":"301","StartDate":"2026-12-25T08:00:00.0000000Z","EndDate":"2026-12-25T09:00:00.0000000Z"},
      {"Name":"焦点访谈","Id":"1","ChannelId":"301","Overview":"简介","Genres":["新闻"],"StartDate":"2026-12-25T05:00:00.0000000Z","EndDate":"2026-12-25T08:00:00.0000000Z"},
      {"Name":"没有时间","Id":"3","ChannelId":"301"}],"TotalRecordCount":3}
      """)
    let playlist = try await emby.channels()
    XCTAssertEqual(playlist.channels.map(\.id), ["301", "302"])
    XCTAssertEqual(playlist.channels[0].groups, ["央视"])
    XCTAssertEqual(playlist.channels[0].logo?.path(), "/proxy/Items/301/Images/Primary")
    let guide = try await emby.guide(for: playlist, now: now)
    XCTAssertEqual(guide?["301"]?.map(\.title), ["焦点访谈", "晚间"])
    XCTAssertEqual(guide?["301"]?.first?.category, "新闻")
    let query = try XCTUnwrap(LiveTVServerStub.calls(to: "GET /proxy/LiveTv/Programs").first?.query)
    XCTAssertEqual(query["ChannelIds"], "301,302")
    XCTAssertEqual(query["MinEndDate"], "2026-12-25T05:40:00Z")
  }

  func testEmbyExplainsMissingChannelsAndPermission() async {
    reply("GET /proxy/LiveTv/Channels", #"{"Items":[],"TotalRecordCount":0}"#)
    let empty = await failure { try await self.emby.channels() }
    XCTAssertEqual(empty?.message.contains("Emby Premiere"), true)
    reply("GET /proxy/Users/u1", #"{"Id":"u1","Policy":{"EnableLiveTvAccess":false}}"#)
    let refused = await failure { try await self.emby.channels() }
    XCTAssertEqual(refused, .server("当前 Emby 用户没有观看直播的权限"))
  }

  private func replyOpenedStream(container: String, path: String, gate: DispatchSemaphore? = nil) {
    reply("POST /proxy/Items/301/PlaybackInfo", """
      {"MediaSources":[{"Id":"s1","RequiresOpening":true,"OpenToken":"token","SupportsDirectStream":false}],"PlaySessionId":"p1"}
      """)
    LiveTVServerStub.replies["POST /proxy/LiveStreams/Open"] = .init(
      body: """
        {"MediaSource":{"Id":"s1","Container":"\(container)","Protocol":"Http","Path":"\(path)","LiveStreamId":"live1",
        "SupportsDirectPlay":true,"SupportsDirectStream":true,"RequiredHttpHeaders":{"User-Agent":"UA"},"MediaStreams":[{"Type":"Video"}]}}
        """, gate: gate)
    reply("POST /proxy/LiveStreams/Close", status: 204)
  }

  func testEmbyOpensAndReturnsStream() async throws {
    replyOpenedStream(container: "ts", path: "http://up.test/1.ts")
    let lease = try await emby.open(channel("301"), streamAt: 0)
    XCTAssertEqual(lease.url.path(), "/proxy/Videos/301/stream.ts")
    let query = URLComponents(url: lease.url, resolvingAgainstBaseURL: false)?.queryItems?.map { "\($0.name)=\($0.value ?? "")" }
    XCTAssertEqual(query, ["DeviceId=tv", "LiveStreamId=live1", "MediaSourceId=s1", "Static=true"])
    XCTAssertEqual(lease.headers, ["X-Emby-Token": "emby-key"], "密钥放请求头，不进地址")
    let opened = LiveTVServerStub.calls(to: "POST /proxy/LiveStreams/Open").first?.body
    XCTAssertEqual(opened?["ItemId"], .int(301), "Emby 这里只认数字")
    XCTAssertEqual(opened?["OpenToken"], .string("token"))
    await lease.close()
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveStreams/Close").map { $0.query["LiveStreamId"] }, ["live1"])
  }

  func testEmbyOpenedHLSCanUseSourceEvenWhenServerOffersOnlyTranscoding() async throws {
    replyOpenedStream(container: "hls", path: "https://unused.test")
    reply("POST /proxy/LiveStreams/Open", """
      {"MediaSource":{"Container":"hls","Protocol":"Http","Path":"https://up.test/live.m3u8","LiveStreamId":"opened",
      "SupportsDirectPlay":false,"SupportsDirectStream":false,"SupportsTranscoding":true,
      "RequiredHttpHeaders":{"User-Agent":"player","X-Emby-Token":"secret"}}}
      """)
    let lease = try await emby.open(channel("301"), streamAt: 0)
    XCTAssertEqual(lease.url.absoluteString, "https://up.test/live.m3u8")
    XCTAssertEqual(lease.headers, ["User-Agent": "player"])
    await lease.close()
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveStreams/Close").count, 1)

    reply("GET /proxy/Users/u1", #"{"Policy":{"EnableLiveTvAccess":true,"EnableMediaPlayback":false}}"#)
    let refused = await failure { try await self.emby.open(self.channel("301"), streamAt: 0) }
    XCTAssertNotNil(refused)
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveStreams/Open").count, 1)
  }

  func testEmbyRecordingLibraryUsesVisibleFolderAndIsReadOnly() async throws {
    replyTimers()
    reply("GET /proxy/LiveTv/Recordings", #"{"Items":[],"TotalRecordCount":0}"#)
    reply("GET /proxy/Users/u1/Views", #"{"Items":[{"Id":"v1","Name":"Recordings","Type":"CollectionFolder"}]}"#)
    reply("GET /proxy/Users/u1/Items", """
      {"Items":[{"Id":"r1","Name":"测试录像","Type":"Episode"},
      {"Id":"r2","Name":"还没录完","Type":"Recording","Status":"InProgress"}]}
      """)
    let recorder = try XCTUnwrap(emby.recorder)
    let items = try await recorder.recordings()
    XCTAssertEqual(items.count, 1)
    let item = try XCTUnwrap(items.first)
    XCTAssertEqual(item.id, "r1")
    XCTAssertFalse(item.canDelete)
    XCTAssertEqual(LiveTVServerStub.calls(to: "GET /proxy/Users/u1/Items").first?.query["ParentId"], "v1")
    let denied = await failure { try await recorder.delete(item) }
    XCTAssertNotNil(denied)
    XCTAssertTrue(LiveTVServerStub.calls(to: "DELETE /proxy/LiveTv/Recordings/r1").isEmpty)
  }

  func testEmbyPlaylistSourcePlaysFromItsOwnAddress() async throws {
    replyOpenedStream(container: "hls", path: "http://up.test/live/1.m3u8?ch=1")
    let lease = try await emby.open(channel("301"), streamAt: 0)
    XCTAssertEqual(lease.url.absoluteString, "http://up.test/live/1.m3u8?ch=1")
    XCTAssertEqual(lease.headers, ["User-Agent": "UA"], "Emby 的密钥不能交给直播源")
  }

  func testEmbyNewTunerWaitsForLateReturnButNotIndefinitely() async throws {
    let stub = SessionRefreshURLProtocol.stub
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    let baseURL = try XCTUnwrap(URL(string: "https://session-refresh-tests.local/api/v1"))
    let client = EmbyClient(baseURL: baseURL, apiKey: "test-key", deviceID: "tv", session: session)
    let provider = EmbyLiveTVProvider(access: DirectAccess(connection: EmbyServerConnection(
      serverName: "家里", client: client, userID: "u1")))
    let open = "/LiveStreams/Open", close = "/LiveStreams/Close"
    for delayed in [false, true] {
      await stub.reset()
      await stub.respond("/Users/u1", json: #"{"Policy":{"EnableLiveTvAccess":true}}"#)
      for id in ["301", "302"] {
        await stub.respond("/Items/\(id)/PlaybackInfo", json:
          #"{"MediaSources":[{"Id":"s1","RequiresOpening":true,"OpenToken":"open"}]}"#)
      }
      await stub.respond(open, json:
        #"{"MediaSource":{"Id":"s1","LiveStreamId":"old","Container":"ts","SupportsDirectStream":true}}"#)
      await stub.respond(close, status: 204, json: "")
      await stub.holdNext(open)
      let first = Task { try await provider.open(channel("301"), streamAt: 0) }
      await stub.waitForRequest(path: "/api/v1" + open)
      first.cancel()
      do { _ = try await first.value; XCTFail("第一路已取消") } catch is CancellationError {}
      await stub.respond(open, json:
        #"{"MediaSource":{"Id":"s2","LiveStreamId":"new","Container":"ts","SupportsDirectStream":true}}"#)
      let second = Task { try await provider.open(channel("302"), streamAt: 0) }
      await stub.waitForRequest(path: "/api/v1/Items/302/PlaybackInfo")
      if delayed {
        // 旧的开流一直没有返回，新请求仍能发出。
        await stub.waitForRequest(path: "/api/v1" + open, count: 2)
      } else {
        try await Task.sleep(for: .milliseconds(100))
      }
      await stub.resumeHeld()
      let lease = try await second.value
      await stub.waitForRequest(path: "/api/v1" + close)
      let calls = await stub.calls(under: "/LiveStreams")
      let opened = "POST /api/v1" + open, closed = "POST /api/v1" + close
      XCTAssertEqual(calls, delayed ? [opened, opened, closed] : [opened, closed, opened])
      let returned = await stub.queries(close)
      XCTAssertEqual(returned.map { $0["LiveStreamId"] }, ["old"])
      await lease.close()
    }
    await stub.reset()
  }

  func testEmbyReturnsStreamOpenedAfterCancellation() async throws {
    let gate = DispatchSemaphore(value: 0)
    replyOpenedStream(container: "ts", path: "http://up.test/1.ts", gate: gate)
    let expired = SharedResult<Void>()
    var client = EmbyClient(
      baseURL: URL(string: "http://emby.test/proxy")!, apiKey: "original", deviceID: "tv", session: LiveTVServerStub.session)
    client.validateRequest = { if expired.result != nil { throw CancellationError() } }
    let provider = EmbyLiveTVProvider(access: DirectAccess(connection: EmbyServerConnection(
      serverName: "原账号", client: client, userID: "u1")))
    let opening = Task { try await provider.open(channel("301"), streamAt: 0) }
    for _ in 0..<200 where LiveTVServerStub.calls(to: "POST /proxy/LiveStreams/Open").isEmpty {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveStreams/Open").count, 1)
    expired.complete(with: .success(()))
    let before = ContinuousClock.now
    opening.cancel()
    do { _ = try await opening.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError) }
    gate.signal()
    XCTAssertLessThan(before.duration(to: .now), .seconds(1), "取消不能等待开流响应")
    let close = "POST /proxy/LiveStreams/Close"
    for _ in 0..<200 where LiveTVServerStub.calls(to: close).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(LiveTVServerStub.calls(to: close).count, 1)
    XCTAssertEqual(LiveTVServerStub.calls(to: close).first?.query["LiveStreamId"], "live1")
  }

  private func replyTimers(_ timers: String = "", series: String = "") {
    reply("GET /proxy/LiveTv/Timers", "{\"Items\":[\(timers)]}")
    reply("GET /proxy/LiveTv/SeriesTimers", "{\"Items\":[\(series)]}")
    reply("GET /proxy/LiveTv/Recordings", """
      {"Items":[{"Name":"录好的","Id":"r1","ChannelName":"央视","DateCreated":"2026-12-24T08:00:00.0000000Z"},
      {"Name":"正在录","Id":"r2","Status":"InProgress"}]}
      """)
    reply("GET /proxy/LiveTv/Timers/Defaults", """
      {"Type":"SeriesTimer","ProgramId":"86","ChannelId":"301","Name":"狂飙(9)","PrePaddingSeconds":60,"RecordNewOnly":true,"SkipEpisodesInLibrary":true}
      """)
  }

  func testEmbyTimerRejectsStaleDefaultsAndMalformedReceipt() async throws {
    replyTimers()
    let recorder = try XCTUnwrap(emby.recorder)
    let post = "POST /proxy/LiveTv/Timers"
    let changed = await failure { try await recorder.record(self.program("节目", id: "77"), on: self.channel("301")) }
    XCTAssertNotNil(changed)
    XCTAssertTrue(LiveTVServerStub.calls(to: post).isEmpty)
    reply(post, "<html>login</html>")
    let unknown = await failure { try await recorder.record(self.program("节目"), on: self.channel("301")) }
    XCTAssertEqual(unknown, .unconfirmed)
    XCTAssertEqual(LiveTVServerStub.calls(to: post).count, 1)
    XCTAssertTrue(LiveTVServerStub.calls(to: "GET /proxy/LiveTv/Recordings").isEmpty)
  }

  func testEmbyFallbackLibraryFailureAndStaleTimer() async throws {
    replyTimers(#"{"Id":"a","Status":"New","StartDate":"2099-12-25T08:00:00Z"}"#)
    let recorder = try XCTUnwrap(emby.recorder)
    let items = try await recorder.recordings()
    reply("GET /proxy/LiveTv/Recordings", #"{"Items":[]}"#)
    reply("GET /proxy/Users/u1/Views", status: 500)
    do { _ = try await recorder.recordings(); XCTFail("不能只返回预约") } catch {}
    replyTimers(#"{"Id":"a","Status":"InProgress","StartDate":"2099-12-25T08:00:00Z"}"#)
    let error = await failure { try await recorder.cancel(items[0]) }
    XCTAssertEqual(error, .recordingChanged)
    XCTAssertTrue(LiveTVServerStub.calls(to: "DELETE /proxy/LiveTv/Timers/a").isEmpty)
  }

  func testEmbyRecordings() async throws {
    func timer(_ id: String, _ status: String) -> String {
      #"{"Id":"\#(id)","Name":"节目","Status":"\#(status)","ChannelId":"301","StartDate":"2026-12-25T08:00:00.0000000Z","EndDate":"2026-12-25T08:30:00.0000000Z"}"#
    }
    replyTimers([timer("a", "New"), timer("b", "InProgress"), timer("c", "Completed"), timer("d", "Error")].joined(separator: ","))
    reply("GET /proxy/LiveTv/Recordings", """
      {"Items":[{"Name":"录好的","Id":"r1","RunTimeTicks":18000000000,"UserData":{"PlaybackPositionTicks":4500000000,"Played":false}},
      {"Name":"正在录","Id":"r2","Status":"InProgress"}]}
      """)
    let recorder = try XCTUnwrap(emby.recorder)
    let recordings = try await recorder.recordings()
    XCTAssertEqual(recordings.map(\.id), ["a", "b", "d", "r1"])
    XCTAssertEqual(recordings.map(\.status), [.scheduled, .recording, .failed, .completed])
    XCTAssertEqual(recordings.map(\.watchedFraction), [nil, nil, nil, 0.25])

    // 已经约过的不再约。
    try await recorder.record(program("节目"), on: channel("301"))
    XCTAssertTrue(LiveTVServerStub.calls(to: "POST /proxy/LiveTv/Timers").isEmpty)
    reply("POST /proxy/LiveTv/Timers", status: 204)
    try await recorder.record(program("狂飙(9)", start: "2026-12-26T08:00:00Z"), on: channel("301"))
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveTv/Timers").first?.body?["PrePaddingSeconds"], .int(60))

    // 没有分类的录像在 Emby 里是普通视频，也要能播，并接着上次的位置。
    reply("GET /proxy/Users/u1/Items/r1", #"{"Id":"r1","Name":"录好的","Type":"Video","UserData":{"PlaybackPositionTicks":600000000}}"#)
    let file = try await recorder.open(recordings[3])
    XCTAssertEqual(file.item.kind, .video)
    XCTAssertEqual(file.item.name, "录好的")
    XCTAssertEqual(file.item.resumePositionSeconds, 60)

    reply("DELETE /proxy/LiveTv/Recordings/r1", status: 204)
    try await recorder.delete(recordings[3])
    XCTAssertEqual(LiveTVServerStub.calls(to: "DELETE /proxy/LiveTv/Recordings/r1").count, 1)
    try await recorder.delete(recordings[2])
    XCTAssertEqual(LiveTVServerStub.calls(to: "DELETE /proxy/LiveTv/Timers/d").count, 1, "已经不在了也算删掉")
  }

  func testEmbyRecordsSeriesByName() async throws {
    replyTimers()
    reply("POST /proxy/LiveTv/SeriesTimers", #"{"Id":"series1","Type":"SeriesTimer","Name":"狂飙","TimerType":"Keyword"}"#)
    try await XCTUnwrap(emby.recorder).recordSeries(program("黄金剧场:狂飙(9)"), on: channel("301"))
    let body = LiveTVServerStub.calls(to: "POST /proxy/LiveTv/SeriesTimers").first?.body
    XCTAssertEqual(body?["TimerType"], .string("Keyword"))
    XCTAssertNil(body?["ProgramId"])
    XCTAssertNil(body?["ChannelId"])
    XCTAssertEqual(body?["Keywords"], .array([.object(["KeywordType": .string("Name"), "Keyword": .string("狂飙")])]))
    XCTAssertEqual(body?["ChannelIds"], .array([.string("301")]))
    XCTAssertEqual(body?["RecordNewOnly"], .bool(false))
    XCTAssertEqual(body?["PrePaddingSeconds"], .int(60), "其余按服务器的设置")
  }

  func testEmbyRecordingNeedsPermissionAndReportsUnknownResult() async throws {
    replyTimers()
    LiveTVServerStub.replies["POST /proxy/LiveTv/Timers"] = .init(error: .timedOut)
    let recorder = try XCTUnwrap(emby.recorder)
    let unknown = await failure { try await recorder.record(self.program("节目"), on: self.channel("301")) }
    XCTAssertEqual(unknown, .unconfirmed)
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveTv/Timers").count, 1, "不能自动再发一次")

    reply("GET /proxy/Users/u1", #"{"Id":"u1","Policy":{"EnableLiveTvAccess":true,"EnableLiveTvManagement":false}}"#)
    let refused = await failure { try await recorder.record(self.program("节目"), on: self.channel("301")) }
    XCTAssertEqual(refused, .server("当前 Emby 用户没有管理录制的权限"))
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /proxy/LiveTv/Timers").count, 1)
  }

  // MARK: Dispatcharr

  func testDispatcharrChannelsAndGuide() async throws {
    reply("GET /api/channels/channels/summary/", """
      [{"id":55,"uuid":"uuid-55","name":"没有节目单","logo_id":null,"channel_number":406.0,"epg_data_id":null,"channel_group_id":null},
      {"id":10,"uuid":"uuid-10","name":"CCTV-3综艺","logo_id":3,"channel_number":104.0,"epg_data_id":3,"channel_group_id":2}]
      """)
    reply("GET /api/channels/groups/", #"[{"id":2,"name":"央视频道","m3u_accounts":[]}]"#)
    reply("GET /api/epg/epgdata/", #"[{"id":3,"tvg_id":"2","name":"CCTV3","icon_url":null,"epg_source":1}]"#)
    reply("GET /api/epg/grid/", """
      {"data":[{"id":87,"start_time":"2026-12-25T07:55:00Z","end_time":"2026-12-25T08:15:00Z","title":"狂飙(9)","sub_title":null,"description":"","tvg_id":"2"},
      {"id":86,"start_time":"2026-12-25T07:35:00Z","end_time":"2026-12-25T07:55:00Z","title":"动物世界","sub_title":null,"description":"简介","tvg_id":"2"},
      {"id":"dummy-standard-55-20261225T070000","start_time":"2026-12-25T07:00:00+00:00","end_time":"2026-12-25T11:00:00+00:00","title":"没有节目单","description":"x","tvg_id":"uuid-55","sub_title":null}]}
      """)
    let playlist = try await dispatcharr.channels()
    XCTAssertEqual(playlist.channels.map(\.id), ["10", "55"], "按频道号排")
    XCTAssertEqual(playlist.channels.map(\.groups), [["央视频道"], []])
    XCTAssertEqual(playlist.channels[0].logo?.absoluteString, "http://dvr.test:9191/api/channels/logos/3/cache/")
    let guide = try await dispatcharr.guide(for: playlist, now: now)
    XCTAssertEqual(guide?["10"]?.map(\.title), ["动物世界", "狂飙(9)"])
    XCTAssertEqual(guide?["10"]?.first?.id, "86")
    XCTAssertNil(guide?["55"], "服务器编出来的节目不要")

    let lease = try await dispatcharr.open(playlist.channels[0], streamAt: 0)
    XCTAssertEqual(lease.url.absoluteString, "http://dvr.test:9191/proxy/ts/stream/uuid-10")
    XCTAssertEqual(lease.headers, [:], "可能跳转到直播源，不能带上密钥")
    XCTAssertTrue(LiveTVServerStub.calls.allSatisfy { $0.headers["X-API-Key"] == "dvr-key" })
  }

  func testDispatcharrKeepsIdenticalTVGIDsInDifferentSourcesSeparate() async throws {
    reply("GET /api/epg/epgdata/", #"[{"id":3,"tvg_id":"a","epg_source":1},{"id":4,"tvg_id":"a","epg_source":2}]"#)
    reply("GET /api/epg/grid/", #"{"data":[]}"#)
    let list = LiveTVPlaylist(channels: [channel("10", guideID: "3"), channel("11", guideID: "4")], guideURLs: [])
    let search = "GET /api/epg/programs/search/"
    for id in ["10", "11"] {
      reply(search + "?channel_id=" + id, """
        {"next":null,"results":[{"id":\(id),"start_time":"2026-12-25T07:00:00Z","end_time":"2026-12-25T08:00:00Z","title":"节目\(id)"}]}
        """)
    }
    let guide = try await dispatcharr.guide(for: list, now: now)
    XCTAssertEqual(guide?["10"]?.map(\.title), ["节目10"])
    XCTAssertEqual(guide?["11"]?.map(\.title), ["节目11"])
    XCTAssertEqual(LiveTVServerStub.calls(to: search).first?.query["end_after"], "2026-12-25T05:40:00Z")
  }

  func testDispatcharrReplay() async throws {
    let list = "GET /api/channels/channels/"
    reply("GET /api/channels/channels/summary/", """
      [{"id":10,"uuid":"uuid-10","name":"能回看","channel_number":1,"epg_data_id":3},
      {"id":11,"uuid":"uuid-11","name":"不能回看","channel_number":2,"epg_data_id":4}]
      """)
    reply("GET /api/channels/groups/", "[]")
    reply(list, #"[{"id":10,"is_catchup":true,"catchup_days":3}]"#)
    reply("GET /api/epg/epgdata/", #"[{"id":3,"tvg_id":"a"},{"id":4,"tvg_id":"b"}]"#)
    reply("GET /api/epg/grid/", #"{"data":[]}"#)
    let playlist = try await dispatcharr.channels()
    XCTAssertEqual(LiveTVServerStub.calls(to: list).first?.query, ["only_catchup": "true"])
    XCTAssertEqual(playlist.channels.map { $0.replay?.rule.days }, [3, nil])
    let guide = try await dispatcharr.guide(for: playlist, now: now)
    XCTAssertEqual(guide, [:])
    XCTAssertEqual(
      LiveTVServerStub.calls(to: "GET /api/epg/grid/").first?.query["start"], "2026-12-25T05:40:00Z",
      "一次要所有频道几天前的节目太大")

    let search = "GET /api/epg/programs/search/"
    reply(search, """
      {"count":3,"next":"page2","results":[
      {"id":2,"start_time":"2026-12-25T07:30:00Z","end_time":"2026-12-25T08:00:00Z","title":"正在播","sub_title":""},
      {"id":1,"start_time":"2026-12-23T08:00:00Z","end_time":"2026-12-23T08:30:00Z","title":"前天的"}]}
      """)
    reply(search + "?page=2", """
      {"count":3,"next":"","results":[
      {"id":3,"start_time":"2026-12-25T07:30:00Z","end_time":"2026-12-25T08:00:00Z","title":"重复"}]}
      """)
    let programs = try await dispatcharr.replayPrograms(on: playlist.channels[0], now: now)
    XCTAssertEqual(LiveTVServerStub.calls(to: search).count, 2)
    reply(search + "?page=2", #"{"next":"page2","results":[]}"#)
    let cycle = await failure { try await self.dispatcharr.replayPrograms(on: playlist.channels[0], now: self.now) }
    XCTAssertNotNil(cycle)
    XCTAssertEqual(LiveTVServerStub.calls(to: search).count, 4)
    XCTAssertEqual(programs.map(\.title), ["前天的", "正在播"])
    let asked = LiveTVServerStub.calls(to: search).first?.query
    XCTAssertEqual(asked?["channel_id"], "10")
    XCTAssertEqual(asked?["start_after"], "2026-12-22T07:40:00Z")

    func open(from start: TimeInterval, to end: TimeInterval) async throws -> PlaybackPayload {
      let now = Date()
      let program = LiveTVProgram(
        title: "新闻", subtitle: nil, overview: nil, category: nil, start: now.addingTimeInterval(start),
        end: now.addingTimeInterval(end))
      let file = try dispatcharr.openReplay(of: program, on: playlist.channels[0], id: "replay")
      return try await file.connection.prepareStream(for: file.item, version: .automatic).primary.payload
    }
    let finished = try await open(from: -7200, to: -5400)
    let url = try XCTUnwrap(finished.url)
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertEqual(url.path(), "/proxy/catchup/uuid-10")
    XCTAssertEqual(query.first { $0.name == "duration" }?.value, "30")
    XCTAssertNotNil(query.first { $0.name == "session_id" }?.value?.nilIfBlank, "不带编号可能跳转到直播源")
    XCTAssertEqual(finished.headers, ["X-API-Key": "dvr-key"])
    XCTAssertFalse(finished.isM3UReplay)
    let airing = try await open(from: -595, to: 1200)
    XCTAssertTrue(airing.url?.query()?.contains("duration=10") == true, "正在播的只能看到现在")
    do { _ = try await open(from: -4 * 86400, to: -4 * 86400 + 60); XCTFail("超过保留天数") } catch {}

    for (status, body, isIncomplete) in [(500, "{}", true), (200, #"[{"id":10}]"#, false)] {
      reply(list, body, status: status)
      let playlist = try await dispatcharr.channels()
      XCTAssertEqual(playlist.channels.count, 2, "问不到能不能回看，直播照样能看")
      XCTAssertNil(playlist.channels[0].replay)
      XCTAssertEqual(playlist.isIncomplete, isIncomplete, "旧版服务器没有回看，不用反复问")
    }
  }

  func testDispatcharrExplainsFailures() async {
    let summary = "GET /api/channels/channels/summary/"
    for (status, body, message) in [
      (401, "{}", "API Key 不正确或已失效"), (404, "<html>", "这个地址不是 Dispatcharr，或者版本太旧"),
      (200, "<html>", "这个地址返回的不是 Dispatcharr 的数据，请检查地址和端口"),
      (200, "[]", "Dispatcharr 里还没有频道，请先在它的网页上添加"),
    ] {
      reply(summary, body, status: status)
      let error = await failure { try await self.dispatcharr.channels() }
      XCTAssertEqual(error, .server(message))
    }
  }

  func testDispatcharrRecordings() async throws {
    reply("GET /api/channels/recordings/", """
      [{"id":3,"start_time":"2026-12-25T07:35:00Z","end_time":"2026-12-25T07:55:00Z","channel":10,"custom_properties":{"status":"recording","program":{"id":86,"title":"动物世界","sub_title":null,"description":"简介"}}},
      {"id":6,"start_time":"2099-12-26T12:15:00Z","end_time":"2099-12-26T12:35:00Z","channel":10,"custom_properties":{"program":{"id":114,"title":"狂飙(33)"}}},
      {"id":7,"start_time":"2020-12-26T12:15:00Z","end_time":"2020-12-26T12:35:00Z","channel":10,"custom_properties":{}},
      {"id":8,"start_time":"2020-12-26T12:15:00Z","end_time":"2020-12-26T12:35:00Z","channel":null,"custom_properties":{"status":"stopped"}},
      {"id":9,"start_time":"2020-12-26T12:15:00Z","end_time":"2020-12-26T12:35:00Z","channel":10,"custom_properties":{"status":"interrupted"}},
      {"id":10,"start_time":"2020-12-26T12:15:00Z","end_time":"2020-12-26T12:35:00Z","channel":10,"custom_properties":{"status":"interrupted","remux_success":true,"program":{"title":"断过的","sub_title":"第2集"}}}]
      """)
    let recorder = try XCTUnwrap(dispatcharr.recorder)
    let recordings = try await recorder.recordings()
    XCTAssertEqual(recordings.map(\.status), [.recording, .scheduled, .failed, .completed, .failed, .completed])
    XCTAssertEqual(recordings[0].title, "动物世界")

    let file = try await recorder.open(recordings[5])
    XCTAssertEqual(file.item.name, "断过的 第2集")
    let stream = try await file.connection.prepareStream(for: file.item, version: .automatic)
    XCTAssertEqual(stream.primary.payload.url?.absoluteString, "http://dvr.test:9191/api/channels/recordings/10/file/")
    XCTAssertEqual(stream.primary.payload.headers, ["X-API-Key": "dvr-key"], "录像要登录才能读，密钥不进地址")

    let line = "POST /api/channels/recordings/"
    try await recorder.record(program("动物世界", start: "2026-12-25T07:30:00Z"), on: channel("10"))
    XCTAssertTrue(LiveTVServerStub.calls(to: line).isEmpty, "已经在录，再提交会录两份")
    reply(line, #"{"id":12,"channel":10}"#, status: 201)
    reply("GET /api/epg/epgdata/3/", #"{"id":3,"tvg_id":"2","name":"CCTV3"}"#)
    try await recorder.record(program("狂飙(9)"), on: channel("10", guideID: "3"))
    let body = LiveTVServerStub.calls(to: line).first?.body
    XCTAssertEqual(body?["channel"], .int(10))
    XCTAssertEqual(body?["start_time"], .string("2026-12-25T08:00:00Z"))
    let booked = body?["custom_properties"]?["program"]
    XCTAssertEqual(booked?["id"], .int(86))
    XCTAssertEqual(booked?["tvg_id"], .string("2"), "少了它，之后录整部剧时服务器会把这一集再约一次")
    XCTAssertEqual(booked?["start_time"], .string("2026-12-25T08:00:00+00:00"), "服务器按文字比时间")
    XCTAssertEqual(booked?["end_time"], .string("2026-12-25T08:30:00+00:00"))
    XCTAssertEqual(body?["custom_properties"]?["tv_single"], .bool(true))

    reply("POST /api/channels/recordings/3/stop/", #"{"success":true,"status":"stopped"}"#)
    try await recorder.cancel(recordings[0])
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /api/channels/recordings/3/stop/").count, 1, "停止录制保留已录的部分")
    XCTAssertTrue(LiveTVServerStub.calls(to: "DELETE /api/channels/recordings/3/").isEmpty)
    reply("GET /api/channels/recordings/6/", """
      {"id":6,"start_time":"2099-12-26T12:15:00Z","end_time":"2099-12-26T12:35:00Z","channel":10,"custom_properties":{"program":{"id":114,"title":"狂飙(33)"}}}
      """)
    try await recorder.cancel(recordings[1])
    XCTAssertEqual(LiveTVServerStub.calls(to: "DELETE /api/channels/recordings/6/").count, 1)
  }

  /// 没有分类的录像经真正的播放入口起播，并接着上次的位置。
  func testUncategorizedEmbyRecordingPlays() async throws {
    service.baseURLForTesting = "https://live-tests.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil, user_id: 1,
      user_name: "user1", avatar: nil)
    let source = #"{"Id":"s1","Container":"ts","Protocol":"File","Path":"/rec/r1.ts","RunTimeTicks":18000000000,"SupportsDirectPlay":true,"SupportsDirectStream":true,"MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"}]}"#
    reply("GET /proxy/LiveTv/Recordings", #"{"Items":[{"Name":"录好的","Id":"r1"}]}"#)
    reply("GET /proxy/LiveTv/Timers", #"{"Items":[]}"#)
    reply(
      "GET /proxy/Users/u1/Items/r1",
      #"{"Id":"r1","Name":"录好的","Type":"Video","RunTimeTicks":18000000000,"UserData":{"PlaybackPositionTicks":6000000000},"MediaSources":[\#(source)]}"#)
    reply("POST /proxy/Items/r1/PlaybackInfo", #"{"PlaySessionId":"p1","MediaSources":[\#(source)]}"#)
    let recorder = try XCTUnwrap(emby.recorder)
    let recording = try await recorder.recordings()[0]
    let coordinator = service.sessionScope.playbackCoordinator
    coordinator.play(liveTVFile: recording.id) { try await recorder.open(recording) }
    for _ in 0..<400 where coordinator.session == nil { try await Task.sleep(for: .milliseconds(5)) }
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "r1")
    XCTAssertEqual(session.item.resumePositionSeconds, 600)
    coordinator.endSession(session)
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 经真正的播放入口看一段再退出，下次从那里接着放；换账号、换服务器互不影响。
  func testDispatcharrRecordingResumesPerAccount() async throws {
    func signIn(_ id: Int) {
      service.currentUserForTesting = Token(
        access_token: "token", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil, user_id: id,
        user_name: "user\(id)", avatar: nil)
      service.accountData.setData(nil, for: .liveTVRecordingPositions)
    }
    func replyRecordings(_ ids: [Int]) {
      let items = ids.map {
        #"{"id":\#($0),"start_time":"2020-12-26T12:15:00Z","end_time":"2020-12-26T12:45:00Z","channel":10,"custom_properties":{"status":"completed","program":{"title":"动物世界"}}}"#
      }
      reply("GET /api/channels/recordings/", "[\(items.joined(separator: ","))]")
    }
    service.baseURLForTesting = "https://live-tests.local"
    service.tokenForTesting = "token"
    signIn(1)
    replyRecordings([1, 2])
    let recorder = try XCTUnwrap(dispatcharr.recorder)
    let recording = try await recorder.recordings()[0]
    func resumePosition(on recorder: any LiveTVRecorder) async throws -> Double {
      try await recorder.open(recording).item.resumePositionSeconds
    }

    let coordinator = service.sessionScope.playbackCoordinator
    func watch(to seconds: Double) async throws {
      coordinator.play(liveTVFile: recording.id) { try await recorder.open(recording) }
      for _ in 0..<400 where coordinator.session == nil { try await Task.sleep(for: .milliseconds(5)) }
      let session = try XCTUnwrap(coordinator.session)
      session.itemDidLoadForTesting()
      session.handle(.positionConfirmed(seconds, isPlaying: true), generation: session.makePlayer().generation)
      coordinator.endSession(session)
      await coordinator.reporterForTesting.waitForQueued()
    }
    try await watch(to: 600)
    var position = try await resumePosition(on: recorder)
    XCTAssertEqual(position, 600)
    position = try await resumePosition(on: XCTUnwrap(dispatcharr(at: "other.test").recorder))
    XCTAssertEqual(position, 0, "编号相同，但不是同一台服务器")
    try await watch(to: 30)
    position = try await resumePosition(on: recorder)
    XCTAssertEqual(position, 0, "只看了开头的从头放")

    // 知道片长时才画得出进度条，看过九成算看完。
    let file = try await recorder.open(recording)
    let stream = try await file.connection.prepareStream(for: file.item, version: .automatic)
    func save(_ seconds: Double) async throws -> Double? {
      let progress = WatchProgress(
        itemID: "1", completed: seconds >= 1620, positionSeconds: seconds, durationSeconds: 1800, playedAt: now)
      await file.connection.saveProgress(stream, progress: progress)
      return try await recorder.recordings()[0].watchedFraction
    }
    var watched = try await save(900)
    XCTAssertEqual(watched, 0.5)
    watched = try await save(1700)
    XCTAssertNil(watched)
    _ = try await save(900)
    replyRecordings([2])
    _ = try await recorder.recordings()
    replyRecordings([1, 2])
    watched = try await recorder.recordings()[0].watchedFraction
    XCTAssertEqual(watched, 0.5, "短暂缺失的录像仍保留进度")
    reply("DELETE /api/channels/recordings/1/", status: 204)
    try await recorder.delete(recording)
    watched = try await recorder.recordings()[0].watchedFraction
    XCTAssertNil(watched, "确认删除后才移除进度")

    _ = try await save(900)
    signIn(2)
    watched = try await recorder.recordings()[0].watchedFraction
    XCTAssertNil(watched, "别的账号看到哪里不带过来")
  }

  func testDispatcharrWillNotDeleteStartedRecordingOrAcceptInvalidReceipt() async throws {
    let recorder = try XCTUnwrap(dispatcharr.recorder)
    let list = "GET /api/channels/recordings/"
    reply(list, #"[{"id":5,"channel":10,"start_time":"2099-12-26T12:15:00Z","end_time":"2099-12-26T12:40:00Z"}]"#)
    let scheduled = try await recorder.recordings()[0]
    reply(list, #"[{"id":5,"channel":10,"custom_properties":{"status":"recording"}}]"#)
    reply("GET /api/channels/recordings/5/", #"{"id":5,"channel":10,"custom_properties":{"status":"recording"}}"#)
    let changed = await failure { try await recorder.cancel(scheduled) }
    XCTAssertNotNil(changed)
    XCTAssertTrue(LiveTVServerStub.calls(to: "DELETE /api/channels/recordings/5/").isEmpty)
    reply(list, #"[{"id":5,"channel":10,"custom_properties":{"status":"stopped","_hls_dir":"hls"}}]"#)
    let processing = try await recorder.recordings()[0]
    XCTAssertEqual(processing.status, .processing)
    reply("POST /api/channels/recordings/", "<html>login</html>")
    let unknown = await failure { try await recorder.record(self.program("新闻"), on: self.channel("10")) }
    XCTAssertEqual(unknown, .unconfirmed)
  }

  func testDispatcharrSeriesCancellationProtectsFilesAndSingleBookings() async throws {
    let rules = "GET /api/channels/series-rules/"
    let remove = "DELETE /api/channels/series-rules/"
    let files = "GET /api/channels/recordings/"
    reply(rules, #"{"rules":[{"title":"狂飙","tvg_id":"2","channel_id":10,"title_mode":"contains"}]}"#)
    reply(remove, #"{"success":true}"#)
    let recorder = try XCTUnwrap(dispatcharr.recorder)
    let rule = try await recorder.seriesRules()[0]
    func booking(_ id: Int, _ name: String, after seconds: Double, single: Bool = false, channel: Int = 10) -> String {
      let start = Date().addingTimeInterval(seconds).ISO8601Format()
      let end = Date().addingTimeInterval(seconds + 1800).ISO8601Format()
      return """
        {"id":\(id),"start_time":"\(start)","end_time":"\(end)","channel":\(channel),
        "custom_properties":{"tv_single":\(single),"program":{"title":"\(name)","tvg_id":"2"}}}
        """
    }
    for unsafe in [booking(1, "狂飙", after: 4), booking(2, "狂飙", after: 180, single: true),
      booking(3, "狂飙", after: 180, channel: 11)] {
      reply(files, "[\(unsafe)]")
      let blocked = await failure { try await recorder.cancelSeries(rule) }
      XCTAssertNotNil(blocked)
    }
    XCTAssertTrue(LiveTVServerStub.calls(to: remove).isEmpty, "服务器删除规则时会直接删除同名预约")
    let episodes = [booking(4, "狂飙(1)", after: -5), booking(5, "狂飙(2)", after: 4),
      booking(6, "狂飙(3)", after: 3600)]
    reply(files, "[\(episodes.joined(separator: ","))]")
    reply("GET /api/channels/recordings/5/", episodes[1])
    reply("GET /api/channels/recordings/6/", episodes[2])
    reply("DELETE /api/channels/recordings/6/", status: 500)
    let result = await failure { try await recorder.cancelSeries(rule) }
    XCTAssertEqual(result, .seriesPartiallyCancelled)
    XCTAssertEqual(LiveTVServerStub.calls(to: remove).count, 1)
    XCTAssertEqual(LiveTVServerStub.calls.map(\.line).filter { $0.hasPrefix("DELETE /api/channels/recordings/") },
      ["DELETE /api/channels/recordings/6/"])
  }

  func testDispatcharrSeriesRules() async throws {
    reply("GET /api/epg/epgdata/3/", #"{"id":3,"tvg_id":"2","name":"CCTV3"}"#)
    reply("GET /api/channels/series-rules/", #"{"rules":[]}"#)
    reply("POST /api/channels/series-rules/", #"{"success":true}"#)
    let recorder = try XCTUnwrap(dispatcharr.recorder)
    // 规则保存了，马上安排失败（这里是 404）不算失败。
    try await recorder.recordSeries(program("黄金剧场:狂飙(9)"), on: channel("10", guideID: "3"))
    let body = LiveTVServerStub.calls(to: "POST /api/channels/series-rules/").first?.body
    XCTAssertEqual(body, .object([
      "tvg_id": .string("2"), "mode": .string("all"), "title": .string("狂飙"), "title_mode": .string("contains"),
      "channel_id": .int(10),
    ]))
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /api/channels/series-rules/evaluate/").count, 1)

    reply("GET /api/channels/series-rules/", #"{"rules":[{"mode":"all","title":"狂飙","tvg_id":"2","channel_id":10,"title_mode":"contains"}]}"#)
    let rules = try await recorder.seriesRules()
    XCTAssertEqual(rules.map(\.channelID), ["10"])
    let conflict = await failure {
      try await recorder.recordSeries(self.program("狂飙(10)"), on: self.channel("11", guideID: "3"))
    }
    XCTAssertNotNil(conflict)
    XCTAssertEqual(LiveTVServerStub.calls(to: "POST /api/channels/series-rules/").count, 1)
    reply("DELETE /api/channels/series-rules/", #"{"success":true}"#)
    func scheduled(_ id: Int, _ title: String, channel: Int = 10, isSingle: Bool = false) -> String {
      #"{"id":\#(id),"start_time":"2099-12-26T12:15:00Z","end_time":"2099-12-26T12:35:00Z","channel":\#(channel),"custom_properties":{"tv_single":\#(isSingle),"program":{"title":"\#(title)","tvg_id":"2","epg_source_id":1}}}"#
    }
    let bookings = [
      scheduled(1, "黄金剧场:狂飙(9)"), scheduled(2, "新闻"), scheduled(3, "狂飙(9)", channel: 11),
      scheduled(4, "狂飙(10)", isSingle: true),
    ]
    reply("GET /api/channels/recordings/", "[\(bookings.joined(separator: ","))]")
    reply("DELETE /api/channels/recordings/1/", status: 204)
    reply("GET /api/channels/recordings/1/", bookings[0])
    try await recorder.cancelSeries(rules[0])
    XCTAssertEqual(LiveTVServerStub.calls(to: "DELETE /api/channels/series-rules/").first?.query, ["tvg_id": "2", "title": "狂飙"])
    XCTAssertEqual(
      LiveTVServerStub.calls.map(\.line).filter { $0.hasPrefix("DELETE /api/channels/recordings/") },
      ["DELETE /api/channels/recordings/1/"], "这个频道上按规则排好的各集一起撤掉，单独预约的留着")

    let noGuide = await failure { try await recorder.recordSeries(self.program("x"), on: self.channel("55")) }
    XCTAssertEqual(noGuide, .server("这个频道没有节目单，不能录制整部剧"))
  }
}
