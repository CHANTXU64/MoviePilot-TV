import Foundation
import XCTest

@testable import MoviePilot_TV

// MARK: - URLProtocol stub（捕获 /download/add 请求体）

private actor AddDownloadRequestStub {
  static let shared = AddDownloadRequestStub()

  private var capturedBodies: [Data] = []
  private(set) var paths: [String] = []

  func reset() {
    capturedBodies.removeAll()
    paths.removeAll()
  }

  func capture(_ body: Data, path: String) {
    capturedBodies.append(body)
    paths.append(path)
  }

  var bodyCount: Int {
    capturedBodies.count
  }

  func bodyText(at index: Int) -> String {
    guard capturedBodies.indices.contains(index) else { return "" }
    return String(data: capturedBodies[index], encoding: .utf8) ?? ""
  }
}

private final class AddDownloadRequestURLProtocol: URLProtocol {
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "add-download.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let box = AddDownloadURLProtocolClientBox(protocolInstance: self, client: client)
    let body = Self.bodyData(from: box.request)
    loadingTask = Task {
      await AddDownloadRequestStub.shared.capture(body, path: box.request.url?.path ?? "")
      guard !Task.isCancelled else { return }
      box.succeed()
    }
  }

  private static func bodyData(from request: URLRequest) -> Data {
    if let body = request.httpBody {
      return body
    }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class AddDownloadURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?
  let request: URLRequest

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
    self.request = protocolInstance.request
  }

  func succeed() {
    guard let url = request.url else { return }
    let httpResponse = HTTPURLResponse(
      url: url,
      statusCode: 200,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(protocolInstance, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: Data(#"{"success":true}"#.utf8))
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }
}

// MARK: - 测试

@MainActor
final class AddDownloadRequestOmissionTests: XCTestCase {
  override func setUp() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(AddDownloadRequestURLProtocol.self))
    await AddDownloadRequestStub.shared.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(AddDownloadRequestURLProtocol.self)
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://add-download.local"
    service.tokenForTesting = "add-download-token"
    service.currentUserForTesting = Token(
      access_token: "add-download-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: 601,
      user_name: "add-download-user",
      avatar: nil
    )
    return service
  }

  func testDownloaderResetToAutoOmitsFieldFromPayload() async throws {
    let service = makeService()
    let viewModel = AddDownloadViewModel(torrent: Self.torrentFixture(), apiService: service)

    // 初始未选下载器（后端默认）：请求体省略 downloader 字段
    await viewModel.addDownload()
    let initialBody = await AddDownloadRequestStub.shared.bodyText(at: 0)
    XCTAssertFalse(initialBody.contains("downloader"))

    // 选中具体下载器：请求体携带 downloader
    viewModel.selectedDownloader = "clientA"
    await viewModel.addDownload()
    let selectedBody = await AddDownloadRequestStub.shared.bodyText(at: 1)
    XCTAssertTrue(selectedBody.contains("downloader"))
    XCTAssertTrue(selectedBody.contains("clientA"))

    // 选回"自动"（Binding 把空串转回 nil）：请求体恢复省略，与初始一致
    viewModel.selectedDownloader = nil
    await viewModel.addDownload()
    let resetBody = await AddDownloadRequestStub.shared.bodyText(at: 2)
    XCTAssertFalse(resetBody.contains("downloader"))

    let count = await AddDownloadRequestStub.shared.bodyCount
    XCTAssertEqual(count, 3)
  }

  func testBoundDownloadUsesOnlyItsMediaEvenIfTorrentHasAnotherIdentity() async throws {
    let service = makeService()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    var torrent = Self.torrentFixture()
    torrent.media_source = "douban"
    torrent.media_id = "123"
    for (index, media) in [
      MediaInfo(source: "imdb", media_id: " tt0133093 ", title: "黑客帝国", type: "电影"),
      MediaInfo(tmdb_id: 603, title: "黑客帝国", type: "电影"),
      MediaInfo(source: "imdb", title: "缺少编号"),
    ].enumerated() {
      let model = AddDownloadViewModel(torrent: torrent, media: media, apiService: service)
      XCTAssertFalse(model.showsManualMediaFields)
      await model.addDownload()
      let body = try await Self.topLevelBody(at: index)
      let item = try XCTUnwrap(body["media_in"] as? [String: Any])
      XCTAssertEqual(item["title"] as? String, media.title)
      XCTAssertEqual(item["tmdb_id"] as? Int, media.tmdb_id)
      XCTAssertEqual(item["media_id"] as? String, index == 0 ? "tt0133093" : nil)
      XCTAssertEqual(item["media_source"] as? String, index == 0 ? "imdb" : nil)
      let nested = try XCTUnwrap(body["torrent_in"] as? [String: Any])
      for fields in [body, nested] {
        XCTAssertNil(fields["media_id"])
        XCTAssertNil(fields["media_source"])
      }
      XCTAssertNil(body["music_type"])
    }
    let paths = await AddDownloadRequestStub.shared.paths
    XCTAssertEqual(paths.count, 3)
    XCTAssertTrue(paths.allSatisfy { $0 == "/api/v1/download" || $0 == "/api/v1/download/" })
  }

  func testAutomaticTypeKeepsPrefilledEditorAvailableThroughClearAndSourceChange() async throws {
    let service = makeService()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    let torrent = try JSONDecoder().decode(TorrentInfo.self,
      from: Data(#"{"media_source":"douban","media_id":"123","category":null}"#.utf8))
    let viewModel = AddDownloadViewModel(torrent: torrent, apiService: service)
    XCTAssertEqual(viewModel.mediaType, "")
    XCTAssertTrue(viewModel.showsManualMediaFields)
    XCTAssertEqual(viewModel.mediaId, "123")
    viewModel.mediaId = ""
    XCTAssertTrue(viewModel.showsManualMediaFields)
    await viewModel.addDownload()
    let cleared = try await Self.topLevelBody(at: 0)
    XCTAssertNil(cleared["media_id"])
    XCTAssertNil((cleared["torrent_in"] as? [String: Any])?["media_id"])

    viewModel.mediaId = "456"
    viewModel.selectMediaSource(.tvdb)
    XCTAssertEqual(viewModel.mediaId, "")
    XCTAssertTrue(viewModel.showsManualMediaFields)
    viewModel.selectManualMedia(MediaInfo(tvdb_id: 81189, title: "绝命毒师", type: "电视剧"), mediaId: "81189")
    XCTAssertEqual(viewModel.mediaType, "电视剧")
    await viewModel.addDownload()
    let switched = try await Self.topLevelBody(at: 1)
    XCTAssertEqual(switched["media_source"] as? String, "tvdb")
    XCTAssertEqual(switched["media_id"] as? String, "81189")
    XCTAssertNil((switched["torrent_in"] as? [String: Any])?["media_source"])
  }

  func testPromotionEndTimeOnlyPromisesFreeAtZeroDownloadFactor() throws {
    for (download, upload, label) in [
      ("0", "1", "免费"), ("0.5", "1", "促销"), ("1", "2", "促销"),
      ("null", "2", "促销"), (#""invalid""#, "1", "促销"),
    ] {
      let json = #"{"downloadvolumefactor":\#(download),"uploadvolumefactor":\#(upload),"freedate_diff":"2小时"}"#
      let torrent = try JSONDecoder().decode(TorrentInfo.self, from: Data(json.utf8))
      XCTAssertEqual(torrent.promotionTimeLabel, "搜索时\(label)剩余 2小时", json)
    }
  }

  func testMusicCategoryDoesNotPrefillIdentityOrSendMusicOptions() async throws {
    let api = makeService()
    let cases = [
      ("v3.0.0", "音乐", "imdb", "tt123"),
      ("v3.3.7", "music", "douban", "123"),
      ("v3.0.0-1", " Music\n", "douban", "123"),
      ("v3.3.7", "MUSIC", "imdb", "tt123"),
      ("v3.3.7", "音乐", "theaudiodb", "123"),
      ("v2.15.6", "音乐", "imdb", "tt123"),
      ("unknown", "Music", "douban", "123"),
    ]
    for (index, entry) in cases.enumerated() {
      let (version, category, source, id) = entry
      api.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      let data = try JSONSerialization.data(withJSONObject: [
        "torrent_info": ["category": category, "media_source": source, "media_id": id, "title": "演唱会"]
      ])
      let card = TorrentCard(context: try JSONDecoder().decode(Context.self, from: data))
      let model = AddDownloadViewModel(torrent: try XCTUnwrap(card.torrent), media: card.media, apiService: api)
      XCTAssertFalse(model.canEditVideoIdentity)
      XCTAssertFalse(model.showsManualMediaFields)
      XCTAssertEqual(model.mediaId, "")
      await model.addDownload()
      let body = try await Self.topLevelBody(at: index)
      let torrent = try XCTUnwrap(body["torrent_in"] as? [String: Any])
      XCTAssertEqual(torrent["category"] as? String, category)
      XCTAssertNil(body["media_in"])
      for fields in [body, torrent] {
        XCTAssertNil(fields["media_source"])
        XCTAssertNil(fields["media_id"])
        XCTAssertNil(fields["music_type"])
      }
    }
    let paths = await AddDownloadRequestStub.shared.paths
    XCTAssertEqual(paths, Array(repeating: "/api/v1/download/add", count: cases.count))
  }

  func testMusicSourceCannotOverrideVideoTypeOrSupplyDownloadIdentity() async throws {
    let api = makeService()
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7", RECOGNIZE_SOURCE: "musicbrainz")
    for (index, entry) in [
      ("电影", " TheAudioDB ", "0", "电影"),
      ("series", "doubanmusic", "", "电视剧"),
      ("Movie", "musicbrainz", "123", "电影"),
      ("", "theaudiodb", "123", ""),
    ].enumerated() {
      let (category, source, id, type) = entry
      var torrent = Self.torrentFixture()
      torrent.category = category
      torrent.media_source = source
      torrent.media_id = id
      let model = AddDownloadViewModel(torrent: torrent, apiService: api)
      XCTAssertTrue(model.canEditVideoIdentity)
      XCTAssertEqual(model.mediaType, type)
      XCTAssertEqual(model.showsManualMediaFields, !type.isEmpty)
      XCTAssertEqual(model.mediaSource, .themoviedb)
      XCTAssertTrue(model.mediaId.isEmpty)
      await model.addDownload()
      let automatic = try await Self.topLevelBody(at: index * 2)
      XCTAssertNil(automatic["media_source"])
      XCTAssertNil(automatic["media_id"])
      if type.isEmpty { model.mediaType = "电影" }
      model.selectMediaSource(.douban)
      model.mediaId = "456"
      await model.addDownload()
      let manual = try await Self.topLevelBody(at: index * 2 + 1)
      XCTAssertEqual(manual["media_source"] as? String, "douban")
      XCTAssertEqual(manual["media_id"] as? String, "456")
      for body in [automatic, manual] {
        XCTAssertNil(body["music_type"])
        let nested = try XCTUnwrap(body["torrent_in"] as? [String: Any])
        XCTAssertEqual(nested["category"] as? String, category)
        XCTAssertNil(nested["media_source"])
        XCTAssertNil(nested["media_id"])
      }
    }
  }

  func testTitleResultUsesTorrentIdentityAndRespectsManualChanges() async throws {
    let service = makeService()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.0")
    let json = #"{"torrent_info":{"media_source":"douban","media_id":" 123 ","category":"tv","hit_and_run":true,"freedate_diff":" 2小时 "}}"#
    let card = TorrentCard(context: try JSONDecoder().decode(Context.self, from: Data(json.utf8)))
    let torrent = try XCTUnwrap(card.torrent)
    XCTAssertEqual(torrent.hit_and_run, true)
    XCTAssertEqual(torrent.promotionTimeLabel, "搜索时促销剩余 2小时")
    let model = AddDownloadViewModel(torrent: torrent, media: card.media, apiService: service)
    XCTAssertEqual(model.mediaSource, .douban)
    XCTAssertEqual(model.mediaId, "123")
    XCTAssertEqual(model.mediaType, "电视剧")
    await model.addDownload()
    let prefilled = try await Self.topLevelBody(at: 0)
    XCTAssertEqual(prefilled["media_source"] as? String, "douban")
    XCTAssertEqual(prefilled["media_id"] as? String, "123")
    XCTAssertNil(prefilled["media_in"])
    XCTAssertEqual((prefilled["torrent_in"] as? [String: Any])?["media_id"] as? String, "123")

    model.mediaId = ""
    await model.addDownload()
    let cleared = try await Self.topLevelBody(at: 1)
    XCTAssertNil(cleared["media_id"])
    XCTAssertNil(cleared["media_source"])
    XCTAssertNil((cleared["torrent_in"] as? [String: Any])?["media_id"])
    model.selectMediaSource(.imdb)
    model.mediaId = "tt123"
    await model.addDownload()
    let edited = try await Self.topLevelBody(at: 2)
    XCTAssertEqual(edited["media_source"] as? String, "imdb")
    XCTAssertEqual(edited["media_id"] as? String, "tt123")
    XCTAssertNil((edited["torrent_in"] as? [String: Any])?["media_source"])
  }

  func testCandidatesNeverInheritEitherIdentity() async throws {
    let api = makeService()
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    for preview in [true, false] {
      let json = #"{"match_status":"\#(preview ? "exact" : "candidate")","media_info":{"media_source":"imdb","media_id":"tt42"},"torrent_info":{"media_source":"douban","media_id":"123"}}"#
      let card = TorrentCard(context: try JSONDecoder().decode(Context.self, from: Data(json.utf8)),
        overrideMediaInfo: MediaInfo(source: "imdb", media_id: "tt99"), isCandidate: preview)
      XCTAssertNil(card.media)
      let model = AddDownloadViewModel(torrent: try XCTUnwrap(card.torrent), media: card.media, apiService: api)
      XCTAssertEqual(model.mediaId, "")
      await model.addDownload()
      let body = try await Self.topLevelBody(at: preview ? 0 : 1)
      XCTAssertNil(body["media_in"])
      XCTAssertNil(body["media_id"])
      XCTAssertNil((body["torrent_in"] as? [String: Any])?["media_id"])
    }
  }

  func testTorrentFallbackRequiresSupportedVersionAndCompletePair() async throws {
    let api = makeService()
    var torrent = try JSONDecoder().decode(TorrentInfo.self,
      from: Data(#"{"media_source":"douban","media_id":"123","hit_and_run":null,"freedate_diff":" "}"#.utf8))
    XCTAssertNil(torrent.promotionTimeLabel)
    XCTAssertNil(torrent.hit_and_run)
    for version in ["v2.15.6", "unknown", nil, "v3.0.0-1", "v3.3.7"] {
      api.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      let model = AddDownloadViewModel(torrent: torrent, apiService: api)
      XCTAssertEqual(model.mediaId, version?.hasPrefix("v3") == true ? "123" : "")
    }
    torrent.media_id = "0"
    XCTAssertEqual(AddDownloadViewModel(torrent: torrent, apiService: api).mediaId, "")
    torrent.media_source = nil
    torrent.media_id = "123"
    XCTAssertEqual(AddDownloadViewModel(torrent: torrent, apiService: api).mediaId, "")
  }

  private static func topLevelBody(at index: Int) async throws -> [String: Any] {
    let text = await AddDownloadRequestStub.shared.bodyText(at: index)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
  }

  private static func torrentFixture() -> TorrentInfo {
    TorrentInfo(
      site: 1,
      site_name: "站点",
      site_order: nil,
      title: "测试资源",
      description: nil,
      enclosure: "https://example.com/test.torrent",
      page_url: nil,
      size: 1024,
      seeders: nil,
      peers: nil,
      pubdate: nil,
      uploadvolumefactor: 1,
      downloadvolumefactor: 1,
      pri_order: nil,
      labels: nil,
      volume_factor: nil
    )
  }
}
