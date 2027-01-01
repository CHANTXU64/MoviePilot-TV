import Foundation
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SheetOptionsTests: XCTestCase {
  private let taskHash = String(repeating: "a", count: 40)
  private let stub = SessionRefreshURLProtocol.stub
  private var path: String { "/download/" + taskHash }

  override func setUp() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    await SessionRefreshURLProtocol.stub.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self)
  }

  private func service(version: String = "v3.4.1") -> APIService {
    let api = APIService.isolatedTestingInstance()
    let token = Token(access_token: "fixture", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 42, user_name: "tester", avatar: nil)
    api.replaceSessionForTesting(baseURL: "https://session-refresh-tests.local", token: token.access_token, currentUser: token)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
    return api
  }

  private func body(_ path: String, index: Int = 0) async throws -> [String: Any] {
    let bodies = await stub.recordedBodies(path)
    guard bodies.indices.contains(index) else { throw APIError.invalidResponse("未收到请求 \(path)") }
    return try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[index]) as? [String: Any])
  }

  private func makeTask(_ api: APIService, type: String = "qbittorrent") async throws -> DownloadTaskSettingsViewModel {
    await stub.respond("/download/clients", json: #"[{"name":"A + B","type":"\#(type)"}]"#)
    await stub.respond("/download", json: #"[{"downloader":"A + B","hash":"\#(taskHash)","username":"tester","download_limit":12,"save_path":"/old","category":"剧集"}]"#)
    let list = DownloadTaskViewModel(apiService: api)
    await list.initialLoad()
    let item = try XCTUnwrap(list.downloads.first)
    let target = try XCTUnwrap(list.settingsTarget(for: item, clientName: list.loadedClient))
    return DownloadTaskSettingsViewModel(target: target, api: api)
  }

  func testIntervalVisibilityClearingAndInputBoundaries() throws {
    for (version, visible) in [("v2.15.6", false), ("?", false), ("v3.0.0", true), ("v3.4.1", true)] {
      let original = Subscribe(id: 9, name: "原订阅", type: "电影", search_interval: 24)
      let api = service(version: version)
      let editor = SubscribeSheetViewModel(subscribe: original, apiService: api)
      let fields = SubscribeSettingField.visibleFields(isTV: false, supportsSearchInterval: editor.supportsSearchInterval)
      XCTAssertEqual(fields.contains(.searchInterval), visible, version)
      if visible {
        XCTAssertEqual(editor.searchIntervalText, "24")
        editor.searchIntervalText = ""
        XCTAssertNil(editor.searchIntervalError)
        let encoded = try JSONEncoder().encode(SubscriptionWriteDTO(original: original, draft: editor.subscribe))
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertTrue(values["search_interval"] is NSNull)
      }
    }
    let original = Subscribe(id: 9, name: "默认周期", type: "电视剧")
    let editor = SubscribeSheetViewModel(subscribe: original, apiService: service())
    XCTAssertEqual(editor.searchIntervalText, "")
    for value in [1, 10, 8760] {
      editor.searchIntervalText = " \(value) "
      XCTAssertEqual(editor.subscribe.search_interval, value)
      XCTAssertNil(editor.searchIntervalError)
    }
    for text in ["0", "1.5", "8761", "-1", "abc"] {
      editor.searchIntervalText = text
      XCTAssertEqual(editor.searchIntervalText, text)
      XCTAssertNotNil(editor.searchIntervalError)
      XCTAssertEqual(editor.subscribe.search_interval, 8760)
    }
    editor.searchIntervalText = "  "
    XCTAssertNil(editor.searchIntervalError)
    XCTAssertNil(editor.subscribe.search_interval)
    let data = try JSONEncoder().encode(SubscriptionWriteDTO(original: original, draft: editor.subscribe))
    let values = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertNil(values["search_interval"])
  }

  func testUnsupportedIntervalCanBeUndoneWithoutDiscardingOtherEdits() throws {
    let api = service()
    let original = Subscribe(id: 9, name: "原订阅", type: "电影", search_interval: 10)
    let editor = SubscribeSheetViewModel(subscribe: original, apiService: api)
    editor.subscribe.keyword = "保留的关键词"
    editor.searchIntervalText = "6"
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    XCTAssertTrue(editor.hasUnsupportedIntervalEdit)
    XCTAssertEqual(editor.subscribe.search_interval, 6)
    editor.discardUnsupportedIntervalEdit()
    XCTAssertFalse(editor.hasUnsupportedIntervalEdit)
    XCTAssertEqual(editor.subscribe.keyword, "保留的关键词")
    XCTAssertEqual(editor.subscribe.search_interval, 10)
    let data = try JSONEncoder().encode(SubscriptionWriteDTO(original: original, draft: editor.subscribe))
    let values = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertNil(values["search_interval"])
    XCTAssertEqual(editor.searchIntervalText, "10")
  }

  func testDirectoryAliasesKeepDifferentSubmissionValues() throws {
    let dirs = try JSONDecoder().decode([DownloadDirectory].self, from: Data(
      #"[{"name":"剧集","download_path":"/tv","save_path":"nas:/tv"},{"name":"追剧","download_path":"/tv","save_path":"nas:/tv"}]"#.utf8))
    for purpose in [DownloadDirectory.Purpose.download, .subtitle, .subscription] {
      let choices = DownloadDirectory.choices(dirs, for: purpose)
      XCTAssertEqual(choices.map(\.value), [purpose == .subscription ? "/tv" : "nas:/tv"])
      XCTAssertTrue(choices.first?.title.contains("剧集 / 追剧") == true)
    }
  }

  func testCorrectBoundMediaReplacesWholeObjectAndCanRestore() async throws {
    let api = service()
    let torrent = try JSONDecoder().decode(TorrentInfo.self, from: Data(#"{"title":"测试","media_id":"1","media_source":"douban"}"#.utf8))
    let original = MediaInfo(source: "douban", media_id: "1", title: "原剧", type: "电视剧", season: 2, episode_group: "old")
    let model = AddDownloadViewModel(torrent: torrent, media: original, apiService: api)
    await stub.respond("/media/2", json: #"{"media_source":"themoviedb","media_id":"2","title":"新片","type":"电影"}"#)
    await stub.respond("/download", json: #"{"success":true}"#)
    XCTAssertEqual(model.mediaSource, .douban)
    XCTAssertEqual(model.mediaId, "1")
    XCTAssertEqual(model.mediaType, "电视剧")
    XCTAssertFalse(model.needsMediaCheck)
    model.selectMediaSource(.themoviedb)
    XCTAssertEqual(model.mediaId, "")
    XCTAssertTrue(model.isMediaIdValid)
    XCTAssertFalse(model.canCheckMedia)
    model.selectManualMedia(MediaInfo(type: "电影"), mediaId: "2")
    XCTAssertTrue(model.needsMediaCheck)
    XCTAssertTrue(model.canCheckMedia)
    await model.addDownload()
    let premature = await stub.recordedBodies("/download")
    XCTAssertTrue(premature.isEmpty)
    try await model.replaceMedia()
    XCTAssertFalse(model.needsMediaCheck)
    XCTAssertEqual(model.media?.title, "新片")
    model.selectedDirectory = "nas:/tv"
    await model.addDownload()
    let request = try await body("/download")
    XCTAssertEqual(request["save_path"] as? String, "nas:/tv")
    let media = try XCTUnwrap(request["media_in"] as? [String: Any])
    XCTAssertEqual(media["title"] as? String, "新片")
    XCTAssertEqual(media["media_source"] as? String, "themoviedb")
    XCTAssertEqual(media["media_id"] as? String, "2")
    XCTAssertNil(media["season"])
    XCTAssertNil(media["episode_group"])
    XCTAssertNil((request["torrent_in"] as? [String: Any])?["media_id"])
    model.restoreMedia()
    XCTAssertEqual(model.media?.episode_group, "old")
    XCTAssertEqual(model.mediaSource, .douban)
    XCTAssertEqual(model.mediaId, "1")
    XCTAssertEqual(model.mediaType, "电视剧")
    XCTAssertFalse(model.needsMediaCheck)
    await stub.respond("/media/3", json: #"{"media_source":"douban","media_id":"3","title":"同号","type":"电影"}"#)
    do {
      model.selectMediaSource(.themoviedb)
      model.mediaId = "3"
      model.mediaType = "电影"
      try await model.replaceMedia()
      XCTFail("不可串用同号媒体")
    } catch {}
    XCTAssertEqual(model.media?.title, "原剧")
    XCTAssertTrue(model.needsMediaCheck)
    await model.addDownload()
    let requests = await stub.recordedBodies("/download")
    XCTAssertEqual(requests.count, 1)
    model.restoreMedia()
    XCTAssertFalse(model.needsMediaCheck)
    XCTAssertNil(model.errorMessage)
  }

  func testLateMediaCheckDoesNotOverwriteAnotherSelection() async throws {
    let torrent = try JSONDecoder().decode(TorrentInfo.self, from: Data(#"{"title":"测试"}"#.utf8))
    let original = MediaInfo(source: "themoviedb", media_id: "1", title: "原片")
    let model = AddDownloadViewModel(torrent: torrent, media: original, apiService: service())
    XCTAssertEqual(model.mediaType, "")
    XCTAssertFalse(model.needsMediaCheck)
    model.mediaId = "2"
    XCTAssertFalse(model.canCheckMedia)
    model.mediaType = "电影"
    XCTAssertTrue(model.canCheckMedia)
    await stub.respond("/media/2", json: #"{"media_source":"themoviedb","media_id":"2","title":"旧选择","type":"电影"}"#)
    await stub.holdNext("/media/2")
    let lookup = Task { try await model.replaceMedia() }
    await stub.waitForRequest(path: "/api/v1/media/2")
    model.mediaId = "3"
    await stub.resumeHeld()
    do {
      try await lookup.value
      XCTFail("迟到的核对结果不应替换当前选择")
    } catch is CancellationError {}
    XCTAssertEqual(model.media?.title, "原片")
    XCTAssertEqual(model.mediaId, "3")
    XCTAssertTrue(model.needsMediaCheck)
  }

  func testReplacedMediaUsesNativeIDsAndPreservesLocalValidationReasons() async throws {
    let api = service()
    let torrent = try JSONDecoder().decode(TorrentInfo.self, from: Data(#"{"title":"片名"}"#.utf8))
    let original = MediaInfo(source: "douban", media_id: "11", title: "原片", type: "电影")
    let editor = AddDownloadViewModel(torrent: torrent, media: original, apiService: api)
    await stub.respond("/media/tt123", json: #"{"media_source":"imdb","media_id":"tt123","title":"新片","type":"电影"}"#)
    editor.selectMediaSource(.imdb)
    editor.mediaId = " TT123 "
    try await editor.replaceMedia()
    XCTAssertEqual(editor.media?.identity?.mediaId, "tt123")
    await stub.respond("/media/123", json: #"{"media_source":"themoviedb","media_id":"123","title":"新片","type":"电影"}"#)
    editor.selectMediaSource(.themoviedb)
    editor.mediaId = "00123"
    try await editor.replaceMedia()
    XCTAssertEqual(editor.media?.identity?.mediaId, "123")
    do {
      editor.selectMediaSource(.imdb)
      editor.mediaId = "123"
      XCTAssertFalse(editor.isMediaIdValid)
      XCTAssertFalse(editor.canCheckMedia)
      try await editor.replaceMedia()
      XCTFail("错误的 IMDb 编号应被本地拒绝")
    } catch let error as AddDownloadViewModel.ReplacementError {
      XCTAssertEqual(error, .invalidID)
    }
    let plugin = try XCTUnwrap(MediaSearchSource(rawValue: "custom"))
    await stub.respond("/media/00123", json: #"{"media_source":"custom","media_id":"123","title":"其他媒体","type":"电影"}"#)
    do {
      editor.selectMediaSource(plugin)
      editor.mediaId = "00123"
      try await editor.replaceMedia()
      XCTFail("不能折叠插件来源的编号")
    } catch let error as AddDownloadViewModel.ReplacementError {
      XCTAssertEqual(error, .mismatch)
    }
    XCTAssertEqual(editor.media?.identity?.source, "themoviedb")
    let music = try JSONDecoder().decode(TorrentInfo.self, from: Data(#"{"title":"音乐","category":" Music "}"#.utf8))
    XCTAssertFalse(AddDownloadViewModel(torrent: music, media: original, apiService: api).canReplaceMedia)
  }

  func testOrdinaryChangesSaveOnceWithoutConfirmation() async throws {
    let model = try await makeTask(service())
    model.draft.download = "100"
    model.draft.tags = "新标签"
    model.draft.category = ""
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"limits","success":true},{"operation":"tags","success":true}]}}"#)
    await stub.holdNext(path)
    let first = Task { await model.save() }
    await stub.waitForRequest(path: "/api/v1" + path)
    XCTAssertNil(model.confirmation)
    let duplicate = await model.save()
    XCTAssertFalse(duplicate)
    await stub.resumeHeld()
    let saved = await first.value
    XCTAssertTrue(saved)
    let request = try await body(path)
    XCTAssertEqual(request["download_limit"] as? Int, 100)
    XCTAssertEqual(request["tags"] as? [String], ["新标签"])
    XCTAssertNil(request["category"])
    let calls = await stub.calls(under: path)
    XCTAssertEqual(calls.count, 1)
  }

  func testCategoryConfirmationCanBeCancelledAndSaveDoesNotMoveSourceFiles() async throws {
    let model = try await makeTask(service())
    model.draft.category = "电影"
    model.mediaCategory = "动作"
    model.rename = true
    let saved = await model.save()
    XCTAssertFalse(saved)
    guard case .save(let patch)? = model.confirmation else { return XCTFail("任务分类可能移动文件") }
    XCTAssertEqual(patch.category, "电影")
    model.cancelConfirmation()
    XCTAssertNil(model.confirmation)
    XCTAssertEqual(model.draft.category, "电影")
    XCTAssertNil(model.startClassificationPreview())
    let calls = await stub.calls(under: path)
    XCTAssertTrue(calls.isEmpty)

    model.draft.category = "剧集"
    model.draft.tags = "新标签"
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"tags","success":true}]}}"#)
    let shouldClose = await model.save()
    XCTAssertFalse(shouldClose)
    XCTAssertEqual(model.draft.tags, "")
    XCTAssertEqual(model.mediaCategory, "动作")
    XCTAssertTrue(model.rename)
    let endpoint = path + "/classify-source"
    let beforePreview = await stub.calls(under: endpoint)
    XCTAssertTrue(beforePreview.isEmpty)
    await stub.respond(endpoint, json: classificationResponse(false))
    await model.startClassificationPreview()?.value
    XCTAssertNotNil(model.confirmation)
    model.cancelConfirmation()
    let requests = await stub.recordedBodies(endpoint)
    XCTAssertEqual(requests.count, 1)
    let preview = try await body(endpoint)
    XCTAssertEqual(preview["execute"] as? Bool, false)
    XCTAssertEqual(preview["media_category"] as? String, "动作")
    XCTAssertTrue(model.rename)
  }

  func testPatchOnlyRetriesRejectedOperations() async throws {
    let api = service()
    let model = try await makeTask(api)
    model.draft.download = "0"
    model.draft.tags = "新,新， 4K"
    model.draft.ratio = "1.5"
    model.draft.trackers = "udp://example.invalid/announce"
    _ = await model.save()
    await stub.respond(path, json: #"{"success":false,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"limits","success":true},{"operation":"tags","success":true},{"operation":"trackers","success":false}]}}"#)
    let ok = await model.confirm()
    XCTAssertFalse(ok)
    XCTAssertFalse(model.mustClose)
    let patch = try await body(path)
    XCTAssertEqual(patch["downloader"] as? String, "A + B")
    XCTAssertEqual(patch["tags"] as? [String], ["新", "4K"])
    XCTAssertEqual(patch["download_limit"] as? Int, 0)
    XCTAssertEqual(patch["ratio_limit"] as? Double, 1.5)
    XCTAssertNil(patch["category"])
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"trackers","success":true}]}}"#)
    let saved = await model.save()
    XCTAssertTrue(saved)
    XCTAssertNil(model.confirmation)
    let retry = try await body(path, index: 1)
    XCTAssertEqual(Set(retry.keys), ["downloader", "trackers"])
    let calls = await stub.calls(under: path)
    XCTAssertEqual(calls, Array(repeating: "PATCH /api/v1" + path, count: 2))
  }

  private func confirmCategoryMove(_ model: DownloadTaskSettingsViewModel, to newPath: String) async -> Bool {
    _ = await model.save()
    await stub.holdNext(path)
    let save = Task { await model.confirm() }
    await stub.waitForRequest(path: "/api/v1" + path)
    await stub.respond("/download", json: #"[{"downloader":"A + B","hash":"\#(taskHash)","username":"tester","save_path":"\#(newPath)"}]"#)
    await stub.resumeHeld()
    return await save.value
  }

  func testCategoryMoveRefreshesPathAndKeepsRejectedChanges() async throws {
    let model = try await makeTask(service())
    await stub.respond("/download/paths", json: #"[{"download_path":"/tv","save_path":"nas:/tv"}]"#)
    await model.loadDirectories()
    model.draft.category = "电影"
    model.draft.trackers = "udp://example.invalid/announce"
    await stub.respond(path, json: #"{"success":false,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"category","success":true},{"operation":"trackers","success":false}]}}"#)
    let closed = await confirmCategoryMove(model, to: "/movies")
    XCTAssertFalse(closed)
    XCTAssertEqual(model.draft.path, "/movies")
    XCTAssertEqual(model.draft.trackers, "udp://example.invalid/announce")

    model.draft.path = "nas:/tv"
    _ = await model.save()
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"save_path","success":true},{"operation":"trackers","success":true}]}}"#)
    let saved = await model.confirm()
    XCTAssertTrue(saved)
    let retry = try await body(path, index: 1)
    XCTAssertEqual(retry["save_path"] as? String, "nas:/tv")
    XCTAssertNil(retry["category"])
  }

  func testCategoryMovePreservesRejectedPath() async throws {
    let model = try await makeTask(service())
    await stub.respond("/download/paths", json: #"[{"download_path":"/tv","save_path":"nas:/tv"}]"#)
    await model.loadDirectories()
    model.draft.path = "nas:/tv"
    model.draft.category = "电影"
    await stub.respond(path, json: #"{"success":false,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"category","success":true},{"operation":"save_path","success":false}]}}"#)
    _ = await confirmCategoryMove(model, to: "/movies")
    XCTAssertEqual(model.draft.path, "nas:/tv")
    XCTAssertTrue(model.paths.contains { $0.value == "/movies" })
  }

  func testCategoryMoveRefreshesBeforeClassification() async throws {
    let model = try await makeTask(service())
    model.draft.category = "动画"
    model.mediaCategory = "动画片"
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"category","success":true}]}}"#)
    let closed = await confirmCategoryMove(model, to: "/animation")
    XCTAssertFalse(closed)
    XCTAssertEqual(model.draft.path, "/animation")
    XCTAssertEqual(model.mediaCategory, "动画片")
  }

  func testPartialSaveReconcilesMappedPathAndQBLimitSideEffects() async throws {
    let api = service()
    let model = try await makeTask(api)
    await stub.respond("/download/paths", json: #"""
      [{"download_path":"/tv","save_path":"nas:/tv"},{"download_path":"/other","save_path":"nas:/other"}]
      """#)
    await model.loadDirectories()
    model.draft.path = "nas:/tv"
    model.draft.ratio = "1.5"
    model.draft.trackers = "udp://example.invalid/announce"
    _ = await model.save()
    await stub.respond(path, json: #"{"success":false,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"limits","success":true},{"operation":"save_path","success":true},{"operation":"trackers","success":false}]}}"#)
    await stub.holdNext(path)
    let save = Task { await model.confirm() }
    await stub.waitForRequest(path: "/api/v1" + path)
    await stub.respond("/download", json: #"[{"downloader":"A + B","hash":"\#(taskHash)","username":"tester","save_path":"/tv","ratio_limit":1.5,"seeding_time_limit":-1}]"#)
    await stub.resumeHeld()
    let saved = await save.value
    XCTAssertFalse(saved)
    XCTAssertEqual(model.draft.path, "/tv")
    XCTAssertEqual(model.draft.time, "-1")
    model.draft.time = "30"
    model.draft.path = "nas:/other"
    _ = await model.save()
    await stub.respond(path, json: #"{"success":false,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"limits","success":true},{"operation":"save_path","success":false},{"operation":"trackers","success":false}]}}"#)
    let second = await model.confirm()
    XCTAssertFalse(second)
    XCTAssertEqual(model.draft.ratio, "-2")
    let patch = try await body(path, index: 1)
    XCTAssertNil(patch["ratio_limit"])
    XCTAssertEqual(patch["seeding_time_limit"] as? Int, 30)
    XCTAssertEqual(patch["save_path"] as? String, "nas:/other")
    XCTAssertNotNil(patch["trackers"])
  }

  func testDownloadSettingsMalformedValuesDoNotDropTheListOrAuthorizeAnInvalidTarget() async throws {
    let api = service()
    let target = try await makeTask(api).target
    await stub.respond("/download", json: #"""
      [
        {"downloader":"A + B","hash":"\#(taskHash)","upload_limit":5,"seeding_time_limit":"bad","category":42},
        {"downloader":"A + B","hash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","seeding_time_limit":10},
        {"downloader":[],"hash":"cccccccccccccccccccccccccccccccccccccccc","save_path":false}
      ]
      """#)
    let rows = try await api.fetchDownloading(clientName: target.client.name)
    XCTAssertEqual(rows.count, 3)
    let row = try XCTUnwrap(rows.first)
    XCTAssertEqual(row.taskSettings.upload_limit, 5)
    XCTAssertNil(row.taskSettings.category)
    XCTAssertNil(row.taskSettings.seeding_time_limit)
    XCTAssertEqual(rows[1].taskSettings.seeding_time_limit, 10)
    XCTAssertNil(DownloadTaskTarget(client: target.client, item: rows[2], version: target.version))
  }

  func testCorrectingInputClearsValidationWithoutSavingOrPreviewing() async throws {
    let model = try await makeTask(service())
    model.draft.download = "-1"
    _ = await model.save()
    let warning = try XCTUnwrap(model.message)
    model.draft.tags = "新标签"
    XCTAssertEqual(model.message, warning)
    model.draft.download = "20"
    XCTAssertNil(model.message)

    model.draft.trackers = "file:///tmp/test"
    XCTAssertNil(model.startClassificationPreview())
    XCTAssertNotNil(model.message)
    model.draft.trackers = "udp://example.invalid/announce"
    XCTAssertNil(model.message)
    let requests = await stub.calls(under: path)
    XCTAssertTrue(requests.isEmpty)
  }

  func testSeedingLimitsRejectUnexpectedNegativeNumbers() async throws {
    let api = service()
    for type in ["Transmission", "qbittorrent"] {
      let model = try await makeTask(api, type: type)
      model.draft.ratio = type == "Transmission" ? "-1" : "-1.5"
      _ = await model.save()
      XCTAssertNil(model.confirmation)
      model.draft.ratio = "0"
      model.draft.time = type == "Transmission" ? "-1" : "-3"
      _ = await model.save()
      XCTAssertNil(model.confirmation)
      model.draft.time = type == "Transmission" ? "0" : "-2"
      model.draft.ratio = type == "Transmission" ? "0" : "-1"
      await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"limits","success":true}]}}"#)
      let saved = await model.save()
      XCTAssertEqual(saved, type == "Transmission")
      XCTAssertEqual(model.confirmation != nil, type == "qbittorrent")
    }
  }

  func testStaleOrUnsupportedTaskCannotBeMutated() async throws {
    let api = service()
    let model = try await makeTask(api, type: "transmission")
    model.draft.category = "不支持"
    model.draft.trackers = "file:///tmp/test"
    _ = await model.save()
    XCTAssertNil(model.confirmation)
    model.draft.trackers = ""
    _ = await model.save()
    XCTAssertNil(model.confirmation)
    model.draft.upload = "5"
    await stub.respond("/download", json: #"[{"downloader":"C","hash":"\#(taskHash)"}]"#)
    let saved = await model.save()
    XCTAssertFalse(saved)
    let calls = await stub.calls(under: path)
    XCTAssertTrue(calls.isEmpty)
    let item = try JSONDecoder().decode(DownloadingInfo.self, from: Data(#"{"hash":"\#(taskHash)"}"#.utf8))
    XCTAssertNil(DownloadTaskTarget(client: model.target.client, item: item, version: .unknown))
    XCTAssertNil(DownloadTaskTarget(client: model.target.client, item: item, version: .confirmed(MoviePilotVersion("v2.15.6")!)))
  }

  private func classificationResponse(_ execute: Bool) -> String {
    #"{"success":true,"data":{"hash":"\#(taskHash)","downloader":"A + B","current_save_path":"/old","target_save_path":"/new","current_content_path":"/old/A","current_root_name":"A","proposed_root_name":"B","rename_required":true,"changed":true,"executed":\#(execute),"relocated":\#(execute),"renamed":\#(execute)}}"#
  }

  func testClassificationPreviewAndExecutionUseSamePlan() async throws {
    let api = service(version: "v3.0.0")
    let model = try await makeTask(api)
    let endpoint = path + "/classify-source"
    model.mediaCategory = "电影"
    model.rename = true
    await stub.respond(endpoint, json: classificationResponse(false))
    await model.startClassificationPreview()?.value
    guard case .classify(let plan, _)? = model.confirmation else { return XCTFail("应有归类预览") }
    XCTAssertEqual(plan.confirmationTitle, "移动并重命名")
    let query = try await body(endpoint)
    XCTAssertEqual(query["execute"] as? Bool, false)
    model.mediaCategory = "剧集"
    await stub.respond(endpoint, json: classificationResponse(true))
    let saved = await model.confirm()
    XCTAssertTrue(saved)
    let confirm = try await body(endpoint, index: 1)
    XCTAssertEqual(confirm["media_category"] as? String, "电影")
    XCTAssertEqual(confirm["expected_current_path"] as? String, "/old")
    XCTAssertEqual(confirm["expected_target_path"] as? String, "/new")
    XCTAssertEqual(confirm["expected_content_path"] as? String, "/old/A")
    XCTAssertEqual(confirm["expected_root_name"] as? String, "B")
    XCTAssertEqual(confirm["execute"] as? Bool, true)
  }

  func testMatchingIsOptionalAndOnlyAppliesToCurrentSelection() async throws {
    let api = service()
    let model = ReorganizeViewModel(logIds: [81, 82], fileItem: nil, apiService: api)
    model.isLoading = false
    let endpoint = "/transfer/manual/target-path"
    await stub.respond(endpoint, json: #"{"success":true,"data":{"target_path":"/影视","target_storage":"local","scrape":true,"library_type_folder":false,"transfer_type":"copy"}}"#)
    await model.loadMatchedTarget()
    let match = try XCTUnwrap(model.matchedTarget)
    XCTAssertEqual(model.form.target_path, "")
    XCTAssertNil(model.form.scrape)
    let query = try await body(endpoint)
    XCTAssertEqual(query["logids"] as? [Int], [81, 82])
    model.selectTargetStorage("nas")
    model.applyMatchedTarget(match)
    XCTAssertEqual(model.form.target_path, "")
    model.selectTargetStorage(nil)
    model.selectTransferType("move")
    await model.loadMatchedTarget()
    model.applyMatchedTarget(match)
    XCTAssertEqual(model.form.target_storage, "local")
    XCTAssertEqual(model.form.target_path, "/影视")
    XCTAssertEqual(model.form.scrape, true)
    XCTAssertEqual(model.form.transfer_type, "move")
    XCTAssertNil(model.targetQuery)
    model.selectTargetPath("")
    XCTAssertNil(model.form.scrape)
    model.selectMediaSource(.douban)
    model.mediaId = "42"
    model.selectMediaSource(nil)
    XCTAssertTrue(model.usesDefaultSource)
    XCTAssertNil(model.preparedSingleSubmissionForm().media_id)
  }

  func testAutomaticSourceSelectionClearsExplicitIDAndTracksSettings() {
    let api = service()
    let model = ReorganizeViewModel(logIds: [1], fileItem: nil, apiService: api)
    model.selectMediaSource(.themoviedb)
    model.mediaId = "12"
    model.form.episode_group = "old"
    model.selectMediaSource(nil)
    XCTAssertNil(model.preparedSingleSubmissionForm().media_id)
    XCTAssertNil(model.form.episode_group)
    model.mediaId = "34"
    var settings = GlobalSettings(BACKEND_VERSION: "v3.4.1")
    settings.RECOGNIZE_SOURCE = "douban"
    api.settingsForTesting = settings
    XCTAssertEqual(model.mediaSource, .douban)
    XCTAssertNil(model.preparedSingleSubmissionForm().media_id)
    model.selectMediaSource(.anilist)
    model.mediaId = "56"
    settings.RECOGNIZE_SOURCE = "bangumi"
    api.settingsForTesting = settings
    XCTAssertEqual(model.preparedSingleSubmissionForm().media_source, "anilist")
    XCTAssertEqual(model.preparedSingleSubmissionForm().media_id, "56")
  }

  func testFullyQueuedRedoClosesWithoutReportAndRefreshesHistoryOnce() async throws {
    var refreshes = 0
    let model = ReorganizeViewModel(logIds: [81, 82], fileItem: nil,
      onHistoryChanged: { refreshes += 1 }, apiService: service())
    model.form.from_history = true
    model.prepareSubmission()
    model.cancelConfirmation()
    XCTAssertTrue(model.form.from_history)
    XCTAssertNil(model.confirmation)
    let cancelled = await stub.calls(under: "/transfer/manual")
    XCTAssertTrue(cancelled.isEmpty)
    await stub.respond("/transfer/manual", json: #"{"success":true,"data":{"items":[{"state":"accepted"},{"state":"completed"}]}}"#)
    model.prepareSubmission()
    let submitted = await model.submit(background: true)
    XCTAssertTrue(submitted)
    XCTAssertFalse(model.showsReport)
    XCTAssertTrue(model.needsRefresh)
    XCTAssertTrue(model.results.allSatisfy { $0.receipt.hasUnfinishedItems })
    XCTAssertEqual(refreshes, 1)
    let queries = await stub.queries("/transfer/manual")
    XCTAssertEqual(queries.map { $0["background"] }, ["true", "true"])
    model.prepareSubmission()
    XCTAssertNil(model.confirmation)
  }

  func testRedoKeepsReportWhenBackendRequiresFollowUp() async throws {
    for state in ["retry_wait", "manual_review"] {
      let model = ReorganizeViewModel(logIds: [81], fileItem: nil, apiService: service())
      await stub.respond("/transfer/manual", json: #"{"success":true,"data":{"items":[{"state":"\#(state)"}]}}"#)
      model.prepareSubmission()
      let submitted = await model.submit(background: true)
      XCTAssertFalse(submitted)
      XCTAssertTrue(model.showsReport)
      XCTAssertTrue(model.needsRefresh)
      XCTAssertEqual(model.results.first?.receipt.hasUnfinishedItems, true)
    }
  }

  func testRedoConfirmsExactSettingsAndShowsPartialReceiptsWithoutReplaying() async throws {
    let api = service()
    let model = ReorganizeViewModel(logIds: [81, 82], fileItem: nil, apiService: api)
    model.prepareSubmission()
    model.form.from_history = true
    let stale = await model.submit(background: true)
    XCTAssertFalse(stale)
    let endpoint = "/transfer/manual"
    await stub.respond(endpoint, json: #"{"success":true,"data":{"items":[{"state":"accepted","source":"a"},{"state":"skipped","source":"b","message":"已存在"}]}}"#)
    model.prepareSubmission()
    let accepted = await model.submit(background: true)
    XCTAssertFalse(accepted)
    XCTAssertTrue(model.showsReport)
    XCTAssertTrue(model.needsRefresh)
    XCTAssertEqual(model.results.map(\.logID), [81, 82])
    XCTAssertEqual(model.results.first?.receipt.items.last?.message, "已存在")
    let first = try await body(endpoint)
    XCTAssertEqual(first["logid"] as? Int, 81)
    XCTAssertEqual(first["reorganize"] as? Bool, true)
    XCTAssertEqual(first["from_history"] as? Bool, true)
    XCTAssertNil(first["logids"])
    let retried = await model.submit(background: true)
    XCTAssertFalse(retried)
    let queries = await stub.queries(endpoint)
    XCTAssertEqual(queries.map { $0["background"] }, ["true", "true"])
  }

  func testDeletingFilesRefreshesCardStatusButDeletingOnlyHistoryDoesNot() async throws {
    let item = try JSONDecoder().decode(TransferHistory.self, from: Data(#"{"id":1,"status":true}"#.utf8))
    let api = service()
    let query = try XCTUnwrap(MediaStatusQuery(MediaInfo(tmdb_id: 1, source: "themoviedb", title: "电影", type: "电影")))
    await stub.respond("/media/status", json: #"[{"item_id":"m1","server":"Emby"}]"#)
    let initial = try await api.mediaCardStatus(for: query)
    XCTAssertEqual(initial.item?.itemID, "m1")
    await stub.respond("/media/status", json: #"[{"subscribed":false}]"#)
    for (delete, accepted) in [(false, true), (true, false), (true, true)] {
      await stub.respond("/history/transfer", json: #"{"success":\#(accepted)}"#)
      let result = try await api.deleteTransferHistory(item: item, deleteSource: false, deleteDest: delete)
      XCTAssertEqual(result.success, accepted)
      let after = try await api.mediaCardStatus(for: query)
      XCTAssertEqual(after.item?.itemID, delete && accepted ? nil : "m1")
    }
    let reads = await stub.calls(under: "/media/status")
    XCTAssertEqual(reads.count, 2)
  }

  func testRedoRefreshesLibraryAndDashboardOnlyWhenFailureMayHaveChangedFiles() async throws {
    // 同样的超时发生在提交前核对时，不能当成整理结果未知。
    let cases: [(status: Int?, unknown: Bool)] = [
      (nil, false), (URLError.cannotConnectToHost.rawValue, false), (422, false),
      (URLError.timedOut.rawValue, true), (200, true),
    ]
    for (status, unknown) in cases {
      await stub.reset()
      let api = service()
      await stub.respond("/system/setting/MediaServers", json: #"{"value":[]}"#)
      await stub.respond("/mediaserver/clients", json: #"[{"name":"MoviePilot Local","type":"local"}]"#)
      _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
      let movie = try XCTUnwrap(FavoriteTarget(server: PlaybackServer.localName, itemID: "m1"))
      let dashboard = StatusViewModel(apiService: api)
      await stub.respond("/dashboard/downloader", json: #"{"download_speed":7,"upload_speed":1}"#)
      await stub.respond("/dashboard/statistic", json: #"{"movie_count":2}"#)
      await stub.respond("/dashboard/storage", json: #"{"total_storage":100,"used_storage":40}"#)
      await stub.respond("/mediaserver/detail", json: #"{"item_id":"m1","title":"原影片"}"#)
      await dashboard.refreshAllData()
      XCTAssertEqual(dashboard.statistic?.movie_count, 2)
      XCTAssertEqual(dashboard.storage?.used_storage, 40)
      let original = try await api.sessionScope.favorites.detail(of: movie)
      XCTAssertEqual(original.title, "原影片")
      let query = try XCTUnwrap(MediaStatusQuery(MediaInfo(tmdb_id: 1, source: "themoviedb", title: "电影", type: "电影")))
      await stub.respond("/media/status", json: #"[{"item_id":"m1","server":"MoviePilot Local"}]"#)
      _ = try await api.mediaCardStatus(for: query)

      var refreshes = 0
      let model = ReorganizeViewModel(logIds: [42], fileItem: nil, validateBeforeSubmit: {
        if status == nil { throw URLError(.timedOut) }
        return nil
      }, onHistoryChanged: { refreshes += 1 }, apiService: api)
      if let status {
        // 现代后端只回 success，缺少逐文件回执。
        await stub.respond("/transfer/manual", status: status, json: #"{"success":true}"#)
      }
      let submitted = await model.submit(background: true)
      XCTAssertFalse(submitted)
      XCTAssertEqual(model.unconfirmed, unknown)
      XCTAssertEqual(refreshes, unknown ? 1 : 0)
      if unknown {
        let retried = await model.submit(background: true)
        XCTAssertFalse(retried)
      }
      let writes = await stub.calls(under: "/transfer/manual")
      XCTAssertEqual(writes.count, status == nil ? 0 : 1)

      await stub.respond("/dashboard/statistic", json: #"{"movie_count":3}"#)
      await stub.respond("/dashboard/storage", json: #"{"total_storage":100,"used_storage":60}"#)
      await stub.respond("/mediaserver/detail", json: #"{"item_id":"m1","title":"新影片"}"#)
      await dashboard.refreshAllData(isPolling: true)
      XCTAssertEqual(dashboard.statistic?.movie_count, unknown ? 3 : 2)
      XCTAssertEqual(dashboard.storage?.used_storage, unknown ? 60 : 40)
      let current = try await api.sessionScope.favorites.detail(of: movie)
      XCTAssertEqual(current.title, unknown ? "新影片" : "原影片")
      await stub.respond("/media/status", json: #"[{"item_id":"m2","server":"MoviePilot Local"}]"#)
      let refreshed = try await api.mediaCardStatus(for: query)
      XCTAssertEqual(refreshed.item?.itemID, unknown ? "m2" : "m1")
      for path in ["/dashboard/statistic", "/dashboard/storage", "/mediaserver/detail", "/media/status"] {
        let reads = await stub.calls(under: path)
        XCTAssertEqual(reads.count, unknown ? 2 : 1, path)
      }
    }
  }

  func testTransferBeforeFirstLibraryVisitProtectsFavoritesFromUnknownWrite() async throws {
    let api = service()
    await stub.respond("/transfer/manual", status: URLError.timedOut.rawValue)
    let model = ReorganizeViewModel(logIds: [42], fileItem: nil, apiService: api)
    XCTAssertFalse(api.hasSessionScopeForTesting)
    let submitted = await model.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertTrue(model.unconfirmed)
    await stub.respond("/system/setting/MediaServers", json: #"{"value":[]}"#)
    await stub.respond("/mediaserver/clients", json: #"[{"name":"MoviePilot Local","type":"local"}]"#)
    _ = try await api.sessionScope.playbackCoordinator.playbackServerCatalog()
    let target = try XCTUnwrap(FavoriteTarget(server: PlaybackServer.localName, itemID: "m1"))
    for title in ["队列中", "已入库"] {
      await stub.respond("/mediaserver/detail", json: #"{"item_id":"m1","title":"\#(title)"}"#)
      let result = try await api.sessionScope.favorites.detail(of: target)
      XCTAssertEqual(result.title, title)
    }
    let writes = await stub.calls(under: "/transfer/manual")
    XCTAssertEqual(writes.count, 1, "复核只重读媒体库，不能重放整理")
  }

  func testLateRedoFailureDoesNotInvalidateAnotherAccount() async {
    let api = service()
    var refreshes = 0
    let model = ReorganizeViewModel(logIds: [42], fileItem: nil,
      onHistoryChanged: { refreshes += 1 }, apiService: api)
    let endpoint = "/transfer/manual"
    await stub.respond(endpoint, status: URLError.timedOut.rawValue)
    await stub.holdNext(endpoint)
    let submission = Task { await model.submit(background: true) }
    await stub.waitForRequest(path: "/api/v1" + endpoint)
    let other = Token(access_token: "other", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 43, user_name: "other", avatar: nil)
    api.replaceSessionForTesting(baseURL: api.baseURL, token: other.access_token, currentUser: other)
    let space = api.sessionScope.reads.space
    space.replace(Storage(total_storage: 100, used_storage: 70), for: "space")
    await stub.resumeHeld()
    let submitted = await submission.value
    XCTAssertFalse(submitted)
    XCTAssertFalse(model.unconfirmed)
    XCTAssertEqual(refreshes, 0)
    XCTAssertEqual(space.cachedValue(for: "space")?.used_storage, 70)
  }

  func testMalformedReceiptsDoNotOfferBlindResubmission() async throws {
    let api = service()
    let model = ReorganizeViewModel(logIds: [42], fileItem: nil, apiService: api)
    // 预览项也有 success，但不能拿它当已入队的凭据。
    await stub.respond("/transfer/manual", json: #"""
      {"success":true,"data":{"summary":{"total":1,"success":1,"failed":0},
        "items":[{"success":true,"source":"/downloads/a.mkv","target":"/library/a.mkv"}]}}
      """#)
    let ok = await model.submit(background: true)
    XCTAssertFalse(ok)
    XCTAssertTrue(model.unconfirmed)
    let retry = await model.submit(background: true)
    XCTAssertFalse(retry)
    let requests = await stub.calls(under: "/transfer/manual")
    XCTAssertEqual(requests.count, 1)
    let settings = try await makeTask(api)
    settings.draft.tags = "新标签"
    await stub.respond(path, json: #"{"success":true}"#)
    let saved = await settings.save()
    XCTAssertFalse(saved)
    XCTAssertTrue(settings.mustClose)
    _ = await settings.save()
    XCTAssertNil(settings.confirmation)
  }

  func testHistoryRuleTextAndPreviewDetails() throws {
    let history = try JSONDecoder().decode(TransferHistory.self, from: Data(
      #"{"id":1,"status":true,"episode_offset":"EP*2","episode_format":"第{ep}集","episode_detail":"1,10","episode_part":"Part1"}"#.utf8))
    let ruleBlocks = history.episodeRuleBlocks
    XCTAssertEqual(ruleBlocks.count, 4)
    XCTAssertTrue(ruleBlocks.contains(.field("集数偏移", "EP*2")))
    XCTAssertFalse(TransferHistoryDetailSheet.blocks(for: history, storageDict: [:]).contains(ruleBlocks[0]))
    XCTAssertTrue(TransferHistoryDetailSheet.blocks(for: history, storageDict: [:], showsRules: true).contains(ruleBlocks[0]))
    for (version, rules, redo) in [("?", false, false), ("v2.15.6", false, true), ("v3.3.6", false, true), ("v3.3.7", true, true)] {
      let api = service(version: version)
      let editor = ReorganizeViewModel(logIds: [1], fileItem: nil, apiService: api)
      editor.isLoading = false
      XCTAssertEqual(editor.supportsHistoryRules, rules)
      XCTAssertEqual(editor.targetQuery != nil, redo)
      XCTAssertEqual(editor.preparedSingleSubmissionForm().reorganize, redo ? true : nil)
    }
    let item = try JSONDecoder().decode(ManualTransferPreviewItem.self, from: Data(
      #"{"source":"x","success":false,"failure_stage":"匹配","recovery_action":"核对目录","overwrite_skipped":true}"#.utf8))
    XCTAssertEqual(item.previewTint, .orange)
    XCTAssertTrue(item.readingBlocks.contains(.field("处理建议", "核对目录")))
    XCTAssertTrue(item.readingBlocks.contains(.field("失败阶段", "匹配")))
    let otherItems = try JSONDecoder().decode([ManualTransferPreviewItem].self, from: Data(
      #"[{"success":false},{"success":true}]"#.utf8))
    XCTAssertEqual(otherItems[0].previewTint, .red)
    XCTAssertNil(otherItems[1].previewTint)
  }

  func testOnlyConfiguredUnchangedDownloadPathsCanBeSubmitted() async throws {
    let api = service()
    let model = try await makeTask(api)
    await stub.respond("/download/paths", json: #"[{"name":"归档","download_path":"/归档","save_path":"nas:/归档"}]"#)
    await model.loadDirectories()
    XCTAssertEqual(model.paths.map(\.value), ["/old", "nas:/归档"])
    model.draft.path = "/other"
    _ = await model.save()
    let invalid = await model.confirm()
    XCTAssertFalse(invalid)
    model.draft.path = "nas:/归档"
    _ = await model.save()
    await stub.respond("/download", json: #"[{"downloader":"A + B","hash":"\#(taskHash)","username":"tester","save_path":"/different"}]"#)
    let stale = await model.confirm()
    XCTAssertFalse(stale)
    let calls = await stub.calls(under: path)
    XCTAssertTrue(calls.isEmpty)
  }

  func testHistoryMatchAndRedoHaveSeparateVersionBoundaries() async throws {
    for (version, canMatch, canRedo) in [
      ("v2.13.1", false, false), ("v2.13.2", true, false),
      ("v2.15.0", true, false), ("v2.15.1", true, true)
    ] {
      let api = service(version: version)
      let model = ReorganizeViewModel(logIds: [81], fileItem: nil, apiService: api)
      model.isLoading = false
      XCTAssertEqual(model.targetQuery != nil, canMatch, version)
      XCTAssertEqual(model.preparedSingleSubmissionForm().reorganize == true, canRedo, version)
    }
    let manager = Token(access_token: "fixture", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: [UserPermissionKey.manage.rawValue: true], user_id: 42, user_name: "tester", avatar: nil)
    XCTAssertFalse(AccessPolicy(user: manager, version: BackendVersion("v2.14.1")).canMatchHistoryTarget)
    XCTAssertTrue(AccessPolicy(user: manager, version: BackendVersion("v2.14.2")).canMatchHistoryTarget)
    let model = ReorganizeViewModel(logIds: [1], fileItem: nil, apiService: service(version: "v3.1.8"))
    model.isLoading = false
    let endpoint = "/transfer/manual/target-path"
    await stub.respond(endpoint, json: #"{"success":true,"data":{"target_path":"/TV","transfer_type":"reflink"}}"#)
    await model.loadMatchedTarget()
    model.applyMatchedTarget(try XCTUnwrap(model.matchedTarget))
    XCTAssertNil(model.form.transfer_type)
    XCTAssertTrue(model.form.target_path.isEmpty)
    XCTAssertNotNil(model.errorMessage)
    await stub.respond(endpoint, json: #"{"success":true,"data":{"target_path":"/TV","transfer_type":" "}}"#)
    await model.loadMatchedTarget()
    model.applyMatchedTarget(try XCTUnwrap(model.matchedTarget))
    XCTAssertNil(model.form.target_storage)
    XCTAssertNil(model.form.transfer_type)
    XCTAssertEqual(model.form.target_path, "/TV")
  }

  func testChangingToCopyClearsOnlyTheRejectedMatchWarning() async throws {
    let model = ReorganizeViewModel(
      logIds: [81], fileItem: nil, sourceStorages: ["local"], apiService: service())
    model.storages = [StorageConf(id: "archive", name: "归档", type: "nas")]
    model.isLoading = false
    await stub.respond("/transfer/manual/target-path",
      json: #"{"success":true,"data":{"target_path":"/TV","target_storage":"archive","transfer_type":"link"}}"#)
    await model.loadMatchedTarget()
    let match = try XCTUnwrap(model.matchedTarget)
    model.applyMatchedTarget(match)
    XCTAssertTrue(model.errorMessage?.contains("硬链接") == true)
    XCTAssertTrue(model.form.target_path.isEmpty)

    model.selectTransferType("copy")
    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.form.transfer_type, "copy")

    model.selectTransferType("link")
    model.applyMatchedTarget(match)
    XCTAssertTrue(model.errorMessage?.contains("硬链接") == true)
    model.errorMessage = "预览失败"
    model.selectTransferType("copy")
    XCTAssertEqual(model.errorMessage, "预览失败")
  }

  func testLateTargetMatchCannotCrossStorage() async throws {
    let api = service()
    let model = ReorganizeViewModel(logIds: [81], fileItem: nil, apiService: api)
    model.isLoading = false
    let endpoint = "/transfer/manual/target-path"
    await stub.respond(endpoint, json: #"{"success":true,"data":{"target_path":"/old","target_storage":"local"}}"#)
    await stub.holdNext(endpoint)
    let loading = Task { await model.loadMatchedTarget() }
    await stub.waitForRequest(path: "/api/v1" + endpoint)
    model.selectTargetStorage("nas")
    await stub.resumeHeld()
    await loading.value
    XCTAssertNil(model.matchedTarget)
    XCTAssertEqual(model.form.target_storage, "nas")
    XCTAssertEqual(model.form.target_path, "")
  }

  func testReorganizeDistinguishesLegacySuccessFromMissingModernReceipt() async throws {
    await stub.respond("/transfer/manual", json: #"{"success":true}"#)
    for (version, expected) in [("v2.15.6", true), ("v3.0.0", false)] {
      let api = service(version: version)
      let model = ReorganizeViewModel(logIds: [81], fileItem: nil, apiService: api)
      model.prepareSubmission()
      let success = await model.submit(background: true)
      XCTAssertEqual(success, expected)
      XCTAssertEqual(model.unconfirmed, !expected)
      if expected { XCTAssertEqual(model.results.first?.receipt.hasUnfinishedItems, true) }
    }
  }

  func testLegacyEmptyDataRequiresExplicitStatusAndModernReceiptsStayStrict() async throws {
    let endpoint = "/transfer/manual"
    for (version, json, expected, unknown) in [
      ("v2.15.6", #"{"success":true,"data":{}}"#, true, false),
      ("v2.15.6", #"{"success":true,"data":null}"#, true, false),
      ("v2.15.6", #"{"success":false,"message":"拒绝整理","data":{}}"#, false, false),
      ("v2.15.6", #"{"data":{}}"#, false, true),
      ("v2.15.6", #"{"success":true,"data":{"items":[{"success":true}]}}"#, false, true),
      ("v3.4.1", #"{"success":true,"data":{}}"#, false, true),
      ("v3.4.1", #"{"success":true,"data":{"items":[{"state":"future"}]}}"#, false, true),
    ] {
      let model = ReorganizeViewModel(logIds: [8], fileItem: nil, apiService: service(version: version))
      await stub.respond(endpoint, json: json)
      model.prepareSubmission()
      let result = await model.submit(background: true)
      XCTAssertEqual(result, expected, json)
      XCTAssertEqual(model.unconfirmed, unknown, json)
      if !expected && !unknown { XCTAssertEqual(model.errorMessage, "拒绝整理") }
    }
  }

  func testCancelledPreflightDoesNotReportAnUnconfirmedWrite() async throws {
    let api = service()
    let model = ReorganizeViewModel(logIds: [42], fileItem: nil,
      validateBeforeSubmit: { throw CancellationError() }, apiService: api)
    model.prepareSubmission()
    let submitted = await model.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertNil(model.errorMessage)
    XCTAssertFalse(model.needsRefresh)
    XCTAssertFalse(model.showsReport)
    let settings = try await makeTask(api)
    settings.draft.tags = "更新"
    let task = Task { await settings.save() }
    task.cancel()
    let saved = await task.value
    XCTAssertFalse(saved)
    XCTAssertFalse(settings.mustClose)
    XCTAssertNil(settings.message)
    let calls = await stub.calls(under: path)
    XCTAssertTrue(calls.isEmpty)
  }

  func testRedoWarnsAboutOtherTargetsEvenWithoutSelectedDestination() throws {
    let history = try JSONDecoder().decode(TransferHistory.self, from: Data(
      #"{"id":1,"status":false,"src_storage":"nas","src":"/in/a.mkv"}"#.utf8))
    let model = ReorganizeViewModel(logIds: [1], fileItem: nil, apiService: service())
    model.prepareSubmission()
    let blocks = ReorganizeSheet.confirmationBlocks(forms: try XCTUnwrap(model.confirmation),
      records: [history], sourceTitle: "TMDB", showsRules: false)
    XCTAssertFalse(blocks.contains { $0.style == .field(label: "可能删除") })
    let text = blocks.map { String($0.text.characters) }.joined()
    XCTAssertTrue(text.contains("同一源文件"))
    XCTAssertTrue(text.contains("目标文件"))
    XCTAssertTrue(text.contains("不限于"))
  }

  func testRedoConfirmationListsOldDestinationsExceptSuccessfulMoves() throws {
    let records = try JSONDecoder().decode([TransferHistory].self, from: Data(#"""
      [
        {"id":1,"status":true,"mode":"copy","src_storage":"local","src":"/in/a.mkv","dest_storage":"archive","dest":"/old/a.mkv"},
        {"id":2,"status":true,"mode":"rclone_move","src":"/gone/b.mkv",
         "dest_fileitem":{"storage":"cloud","path":"/old/b.mkv","name":"b.mkv","type":"file"}},
        {"id":3,"status":false,"mode":"move","src":"/in/c.mkv","errmsg":"同名，拒绝覆盖",
         "dest_fileitem":{"storage":"backup","path":"/old/c.mkv","name":"c.mkv","type":"file"}},
        {"id":4,"status":false,"mode":"copy","src_fileitem":{"path":"/in/d.mkv","storage":"nas"},
         "dest_fileitem":{"path":"/old/d.mkv","storage":"cloud"}}
      ]
      """#.utf8))
    let model = ReorganizeViewModel(logIds: records.map(\.id), fileItem: nil, apiService: service())
    model.selectTargetPath("/new")
    model.prepareSubmission()
    let forms = try XCTUnwrap(model.confirmation)
    let blocks = ReorganizeSheet.confirmationBlocks(forms: forms, records: records, sourceTitle: "TMDB", showsRules: true)
    XCTAssertTrue(blocks.contains(.field("目的目录", "/new")))
    XCTAssertTrue(blocks.contains(.field("来源", "#2 [cloud] /old/b.mkv")))
    XCTAssertTrue(blocks.contains(.field("来源", "#4 [nas] /in/d.mkv")))
    XCTAssertNil(records[3].src_fileitem)
    XCTAssertNil(records[3].dest_fileitem)
    XCTAssertEqual(blocks.filter { $0.style == .field(label: "可能删除") }, [
      .field("可能删除", "[archive] /old/a.mkv"),
      .field("可能删除", "[backup] /old/c.mkv"),
      .field("可能删除", "[cloud] /old/d.mkv"),
    ])
    XCTAssertTrue(blocks.contains { String($0.text.characters).contains("拒绝覆盖") })
    let encoded = try JSONEncoder().encode(records[2])
    let moved = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "backup", with: "another")
    let changed = try JSONDecoder().decode(TransferHistory.self, from: Data(moved.utf8))
    XCTAssertFalse(changed.hasSameMutationFingerprint(as: records[2]))
  }

  func testRedoConfirmationUsesStorageTitlesAndIgnoresEmptyNestedSource() throws {
    let history = try JSONDecoder().decode(TransferHistory.self, from: Data(
      #"{"id":18342,"status":true,"mode":"copy","src_storage":"local","src":"/old.mkv","src_fileitem":{"storage":"","path":""},"dest_storage":"a","dest":"/new.mkv"}"#.utf8))
    let model = ReorganizeViewModel(logIds: [history.id], fileItem: nil, targetStorage: "a", apiService: service())
    model.storages = [StorageConf(id: "a", name: "资料库", type: "nas")]
    let blocks = ReorganizeSheet.confirmationBlocks(forms: model.preparedSubmissionForms(), records: [history],
      sourceTitle: "TMDB", showsRules: true, storageTitle: model.storageTitle(for:), matchDescription: "/电影")
    XCTAssertTrue(blocks.contains(.field("目的存储", "资料库")))
    XCTAssertTrue(blocks.contains(.field("匹配结果", "/电影")))
    XCTAssertTrue(blocks.contains(.field("来源", "#18342 [本地] /old.mkv")))
    XCTAssertTrue(blocks.contains(.field("可能删除", "[资料库] /new.mkv")))
  }

  func testAllFailedRedoRefreshesHistoryOnceAndRetiresOldForm() async throws {
    let api = service()
    var refreshCount = 0
    let model = ReorganizeViewModel(logIds: [71, 72], fileItem: nil,
      onHistoryChanged: { refreshCount += 1 }, apiService: api)
    await stub.respond("/transfer/manual", json: #"{"success":false,"data":{"items":[{"state":"failed","message":"已在整理队列中"}]}}"#)
    model.prepareSubmission()
    let submitted = await model.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertTrue(model.showsReport)
    XCTAssertTrue(model.needsRefresh)
    XCTAssertFalse(model.results.contains { $0.receipt.accepted })
    XCTAssertEqual(model.results.first?.receipt.items.first?.message, "已在整理队列中")
    XCTAssertEqual(refreshCount, 1)
    model.closeReport()
    model.prepareSubmission()
    XCTAssertNil(model.confirmation)
    let duplicate = await model.submit(background: true)
    XCTAssertFalse(duplicate)
    XCTAssertEqual(refreshCount, 1)
    let calls = await stub.calls(under: "/transfer/manual")
    XCTAssertEqual(calls.count, 2)
  }

  func testPreflightRefusalDoesNotRefreshHistoryOrSendRedo() async throws {
    let api = service()
    var refreshCount = 0
    let model = ReorganizeViewModel(logIds: [71], fileItem: nil,
      validateBeforeSubmit: { "记录已变化" }, onHistoryChanged: { refreshCount += 1 }, apiService: api)
    model.prepareSubmission()
    let submitted = await model.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertEqual(model.mutationRetryMessage, "记录已变化")
    XCTAssertEqual(refreshCount, 0)
    let calls = await stub.calls(under: "/transfer/manual")
    XCTAssertTrue(calls.isEmpty)
  }

  func testSeedingConfirmationReflectsDownloaderSideEffectsWithoutChangingPatch() async throws {
    let api = service()
    let qb = try await makeTask(api)
    qb.draft.ratio = "1.2"
    _ = await qb.save()
    guard case .save(let ratio)? = qb.confirmation else { return XCTFail("应可确认分享率") }
    XCTAssertNil(ratio.seeding_time_limit)
    let ratioDetails = qb.target.seedingConfirmation(for: ratio)
    XCTAssertTrue(ratioDetails.contains(.field("做种时限", "不限")))
    XCTAssertTrue(ratioDetails.contains { String($0.text.characters).contains("取消空闲做种时限") })
    qb.cancelConfirmation()
    qb.draft.time = "0"
    _ = await qb.save()
    guard case .save(let zero)? = qb.confirmation else { return XCTFail("应可确认两项限制") }
    XCTAssertTrue(qb.target.seedingConfirmation(for: zero).contains(.field("做种时限", "不限")))
    qb.cancelConfirmation()
    qb.draft.ratio = ""
    qb.draft.time = "30"
    _ = await qb.save()
    guard case .save(let time)? = qb.confirmation else { return XCTFail("应可确认做种时限") }
    XCTAssertNil(time.ratio_limit)
    XCTAssertTrue(qb.target.seedingConfirmation(for: time).contains(.field("分享率", "跟随全局设置")))
    let tr = try await makeTask(api, type: "Transmission")
    let idleLimit = DownloadTaskPatch(downloader: tr.target.client.name, seeding_time_limit: 30)
    XCTAssertEqual(tr.target.seedingConfirmation(for: idleLimit), [.field("空闲时限", "30 分钟")])
    tr.draft.time = "30"
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"limits","success":true}]}}"#)
    let saved = await tr.save()
    XCTAssertTrue(saved)
    XCTAssertNil(tr.confirmation)
    let patch = try await body(path)
    XCTAssertEqual(patch["seeding_time_limit"] as? Int, 30)
  }

  func testCancelledClassificationCannotPresentOrOverwriteNewPreview() async throws {
    let api = service()
    let model = try await makeTask(api)
    let endpoint = path + "/classify-source"
    model.rename = true
    await stub.respond(endpoint, json: classificationResponse(false))
    await stub.holdNext(endpoint)
    let first = try XCTUnwrap(model.startClassificationPreview())
    await stub.waitForRequest(path: "/api/v1" + endpoint)
    XCTAssertTrue(model.busy)
    XCTAssertNil(model.startClassificationPreview())
    model.cancelClassificationPreview()
    XCTAssertTrue(first.isCancelled)
    XCTAssertFalse(model.busy)
    await stub.respond(endpoint, json: #"{"success":false,"message":"请关闭智能重命名"}"#)
    let second = try XCTUnwrap(model.startClassificationPreview())
    await stub.resumeHeld()
    await first.value
    await second.value
    XCTAssertFalse(model.busy)
    XCTAssertNil(model.confirmation)
    XCTAssertEqual(model.message, "请关闭智能重命名")
    let requests = await stub.recordedBodies(endpoint)
    XCTAssertEqual(requests.count, 2)
    for data in requests {
      let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual(request["execute"] as? Bool, false)
    }
  }

  func testClassificationRollbackFailureSurvivesLeavingPreviewAndHidesSensitiveErrors() async throws {
    let api = service()
    let model = try await makeTask(api)
    let endpoint = path + "/classify-source"
    model.rename = true
    await stub.respond(endpoint, json: #"{"success":false,"message":"https://example.invalid/?token=redacted"}"#)
    await model.startClassificationPreview()?.value
    XCTAssertEqual(model.message, "无法预览归类。")
    await stub.respond(endpoint, json: classificationResponse(false))
    await model.startClassificationPreview()?.value
    XCTAssertNotNil(model.confirmation)
    await stub.respond(endpoint, json: #"{"success":false,"message":"error","message_i18n":"保存位置修改失败，根目录名无法自动回滚"}"#)
    await stub.holdNext(endpoint)
    let execution = Task { await model.confirm() }
    await stub.waitForRequest(path: "/api/v1" + endpoint, count: 3)
    model.cancelClassificationPreview()
    XCTAssertNil(model.startClassificationPreview())
    XCTAssertTrue(model.isWriting)
    await stub.resumeHeld()
    let saved = await execution.value
    XCTAssertFalse(saved)
    XCTAssertFalse(model.busy)
    XCTAssertNil(model.confirmation)
    let warning = try XCTUnwrap(model.message)
    XCTAssertTrue(warning.contains("无法自动回滚"))
    XCTAssertTrue(warning.contains("核对目录名称和保存位置"))
    model.cancelConfirmation()
    model.draft.download = "60"
    model.rename = false
    XCTAssertEqual(model.message, warning)
  }
}
