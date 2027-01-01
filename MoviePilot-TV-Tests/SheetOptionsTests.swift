import Foundation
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
        editor.subscribe.search_interval = nil
        let encoded = try JSONEncoder().encode(SubscriptionWriteDTO(original: original, draft: editor.subscribe))
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertTrue(values["search_interval"] is NSNull)
      }
    }
    for n in ["0", "", "1.5", "8761", "-1"] { XCTAssertNil(SubscriptionInterval.hours(n)) }
    for n in [1, 24, 8760] { XCTAssertEqual(SubscriptionInterval.hours(String(n)), n) }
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
    try await model.replaceMedia(source: .themoviedb, id: "2", type: "电影")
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
    await stub.respond("/media/3", json: #"{"media_source":"douban","media_id":"3","title":"同号","type":"电影"}"#)
    do {
      try await model.replaceMedia(source: .themoviedb, id: "3", type: "电影")
      XCTFail("不可串用同号媒体")
    } catch {}
    XCTAssertEqual(model.media?.title, "原剧")
  }

  func testPatchOnlyRetriesRejectedOperations() async throws {
    let api = service()
    let model = try await makeTask(api)
    model.draft.download = "0"
    model.draft.tags = "新,新， 4K"
    model.draft.ratio = "1.5"
    model.draft.trackers = "udp://example.invalid/announce"
    model.prepareSave()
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
    model.prepareSave()
    await stub.respond(path, json: #"{"success":true,"data":{"downloader":"A + B","hash":"\#(taskHash)","results":[{"operation":"trackers","success":true}]}}"#)
    let saved = await model.confirm()
    XCTAssertTrue(saved)
    let retry = try await body(path, index: 1)
    XCTAssertEqual(Set(retry.keys), ["downloader", "trackers"])
    let calls = await stub.calls(under: path)
    XCTAssertEqual(calls, Array(repeating: "PATCH /api/v1" + path, count: 2))
  }

  func testStaleOrUnsupportedTaskCannotBeMutated() async throws {
    let api = service()
    let model = try await makeTask(api, type: "transmission")
    model.draft.category = "不支持"
    model.draft.trackers = "file:///tmp/test"
    model.prepareSave()
    XCTAssertNil(model.confirmation)
    model.draft.trackers = ""
    model.prepareSave()
    XCTAssertNil(model.confirmation)
    model.draft.upload = "5"
    model.prepareSave()
    await stub.respond("/download", json: #"[{"downloader":"C","hash":"\#(taskHash)"}]"#)
    let saved = await model.confirm()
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
    settings.prepareSave()
    await stub.respond(path, json: #"{"success":true}"#)
    let saved = await settings.confirm()
    XCTAssertFalse(saved)
    XCTAssertTrue(settings.mustClose)
    settings.prepareSave()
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
    XCTAssertTrue(item.readingBlocks.contains(.field("处理建议", "核对目录")))
    XCTAssertTrue(item.readingBlocks.contains(.field("失败阶段", "匹配")))
  }

  func testOnlyConfiguredUnchangedDownloadPathsCanBeSubmitted() async throws {
    let api = service()
    let model = try await makeTask(api)
    await stub.respond("/download/paths", json: #"[{"name":"归档","download_path":"/归档","save_path":"nas:/归档"}]"#)
    await model.loadDirectories()
    XCTAssertEqual(model.paths.map(\.value), ["/old", "nas:/归档"])
    model.draft.path = "/other"
    model.prepareSave()
    let invalid = await model.confirm()
    XCTAssertFalse(invalid)
    model.draft.path = "nas:/归档"
    model.prepareSave()
    await stub.respond("/download", json: #"[{"downloader":"A + B","hash":"\#(taskHash)","username":"tester","save_path":"/different"}]"#)
    let stale = await model.confirm()
    XCTAssertFalse(stale)
    let calls = await stub.calls(under: path)
    XCTAssertTrue(calls.isEmpty)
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
    }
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
    XCTAssertTrue(blocks.contains(.field("来源 #2", "[cloud] /old/b.mkv")))
    XCTAssertTrue(blocks.contains(.field("来源 #4", "[nas] /in/d.mkv")))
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
    qb.prepareSave()
    guard case .save(let ratio)? = qb.confirmation else { return XCTFail("应可确认分享率") }
    XCTAssertNil(ratio.seeding_time_limit)
    let ratioDetails = qb.target.seedingConfirmation(for: ratio)
    XCTAssertTrue(ratioDetails.contains(.field("做种时限", "不限")))
    XCTAssertTrue(ratioDetails.contains { String($0.text.characters).contains("取消空闲做种时限") })
    qb.cancelConfirmation()
    qb.draft.time = "0"
    qb.prepareSave()
    guard case .save(let zero)? = qb.confirmation else { return XCTFail("应可确认两项限制") }
    XCTAssertTrue(qb.target.seedingConfirmation(for: zero).contains(.field("做种时限", "不限")))
    qb.cancelConfirmation()
    qb.draft.ratio = ""
    qb.draft.time = "30"
    qb.prepareSave()
    guard case .save(let time)? = qb.confirmation else { return XCTFail("应可确认做种时限") }
    XCTAssertNil(time.ratio_limit)
    XCTAssertTrue(qb.target.seedingConfirmation(for: time).contains(.field("分享率", "跟随全局设置")))
    let tr = try await makeTask(api, type: "Transmission")
    tr.draft.time = "30"
    tr.prepareSave()
    guard case .save(let idle)? = tr.confirmation else { return XCTFail("应可确认空闲时限") }
    XCTAssertEqual(tr.target.seedingConfirmation(for: idle), [.field("空闲做种时限", "30 分钟")])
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
    XCTAssertTrue(model.isWriting)
    await stub.resumeHeld()
    let saved = await execution.value
    XCTAssertFalse(saved)
    XCTAssertFalse(model.busy)
    XCTAssertNil(model.confirmation)
    let warning = try XCTUnwrap(model.message)
    XCTAssertTrue(warning.contains("无法自动回滚"))
    XCTAssertTrue(warning.contains("核对目录名称和保存位置"))
  }
}
