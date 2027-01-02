import XCTest

@testable import MoviePilot_TV

@MainActor
final class ReorganizeViewModelTests: XCTestCase {
  func testHistoryTargetStorageSurvivesEmptyTargetPathUpdates() {
    let viewModel = ReorganizeViewModel(
      logIds: [42],
      fileItem: nil,
      targetStorage: "archive",
      apiService: APIService.isolatedTestingInstance()
    )
    viewModel.directories = [directory(path: "/media/movie", storage: "local")]

    XCTAssertEqual(viewModel.form.target_storage, "archive")
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNil(viewModel.form.scrape)

    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.target_storage, "local")
    XCTAssertEqual(viewModel.form.transfer_type, "move")
    XCTAssertEqual(viewModel.form.scrape, false)

    viewModel.selectTargetPath("")
    XCTAssertEqual(viewModel.form.target_storage, "archive")
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNil(viewModel.form.scrape)
  }

  func testDirectoryInferredTargetStorageClearsWhenReturningToAutomaticPath() {
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())
    viewModel.directories = [directory(path: "/media/movie", storage: "local")]

    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.target_storage, "local")
    XCTAssertEqual(viewModel.form.transfer_type, "move")

    viewModel.selectTargetPath("")
    XCTAssertNil(viewModel.form.target_storage)
    XCTAssertNil(viewModel.form.transfer_type)
  }

  func testDirectoryInferredTargetStorageClearsWhenSwitchingToManualPath() {
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())
    viewModel.directories = [directory(path: "/media/movie", storage: "local")]

    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.target_storage, "local")

    viewModel.selectTargetPath("/manual/library")
    XCTAssertNil(viewModel.form.target_storage)
    XCTAssertEqual(viewModel.form.transfer_type, "move")
  }

  func testSelectingCurrentTargetPathKeepsManualOverrides() {
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())
    viewModel.directories = [directory(path: "/media/movie", storage: "local")]
    viewModel.selectTargetPath("/media/movie")
    viewModel.form.target_storage = "archive"
    viewModel.form.transfer_type = "copy"

    viewModel.selectTargetPath("/media/movie")

    XCTAssertEqual(viewModel.form.target_storage, "archive")
    XCTAssertEqual(viewModel.form.transfer_type, "copy")
  }

  func testHistoryRedoKeepsManualIdentityEmptyUntilSubmission() {
    let viewModel = ReorganizeViewModel(logIds: [81], fileItem: nil, apiService: APIService.isolatedTestingInstance())

    XCTAssertEqual(viewModel.form.logid, 81)
    XCTAssertFalse(viewModel.form.from_history)
    XCTAssertEqual(viewModel.mediaId, "")
    XCTAssertNil(viewModel.form.media_id)
    XCTAssertNil(viewModel.form.tmdbid)
    XCTAssertNil(viewModel.form.doubanid)
    XCTAssertNil(viewModel.form.bangumiid)
    XCTAssertNil(viewModel.form.anilistid)

    viewModel.form.from_history = true
    let submitted = viewModel.preparedSingleSubmissionForm()

    XCTAssertTrue(submitted.from_history)
    XCTAssertNil(submitted.media_source)
    XCTAssertNil(submitted.media_id)
  }

  func testChangingSourceClearsOldIdentityAndEpisodeGroup() {
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())
    viewModel.mediaId = "42"
    viewModel.form.tmdbid = 42
    viewModel.form.media_source = "themoviedb"
    viewModel.form.media_id = "42"
    viewModel.form.episode_group = "group-a"

    viewModel.selectMediaSource(.anilist)

    XCTAssertEqual(viewModel.mediaSource, .anilist)
    XCTAssertEqual(viewModel.mediaId, "")
    XCTAssertNil(viewModel.form.tmdbid)
    XCTAssertNil(viewModel.form.doubanid)
    XCTAssertNil(viewModel.form.bangumiid)
    XCTAssertNil(viewModel.form.anilistid)
    XCTAssertEqual(viewModel.form.media_source, "anilist")
    XCTAssertNil(viewModel.form.media_id)
    XCTAssertNil(viewModel.form.episode_group)
  }

  func testChangingAwayFromTVClearsEpisodeGroupBeforeSubmission() {
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())
    viewModel.selectMediaSource(.themoviedb)
    viewModel.selectMediaType("电视剧")
    viewModel.mediaId = "42"
    viewModel.form.episode_group = "group-a"

    viewModel.selectMediaType("电影")

    XCTAssertNil(viewModel.form.episode_group)
    XCTAssertNil(viewModel.preparedSingleSubmissionForm().episode_group)
  }

  func testManualAniListSelectionUsesNativeIDAndUpdatesRecognizedType() {
    let media = MediaInfo(
      tmdb_id: 42,
      anilist_id: 154_587,
      source: "anilist",
      media_id: "154587",
      title: "葬送的芙莉莲",
      type: "tv"
    )
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())
    viewModel.selectMediaSource(.anilist)

    let selectedID = ManualMediaSelection.mediaId(for: media, source: .anilist)
    viewModel.selectManualMedia(media, mediaId: selectedID ?? "")

    XCTAssertEqual(selectedID, "154587")
    XCTAssertEqual(viewModel.mediaId, "154587")
    XCTAssertEqual(viewModel.form.type_name, "电视剧")
    let submitted = viewModel.preparedSingleSubmissionForm()
    XCTAssertEqual(submitted.media_source, "anilist")
    XCTAssertEqual(submitted.media_id, "154587")
    XCTAssertNil(submitted.episode_group)
  }

  func testManualTMDBSelectionPrefersNativeIDOverPrefixedMediaID() {
    let media = MediaInfo(
      tmdb_id: 42,
      source: "themoviedb",
      media_id: "tmdb:999",
      title: "测试电影",
      type: "movie"
    )
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: APIService.isolatedTestingInstance())

    let selectedID = ManualMediaSelection.mediaId(for: media, source: .themoviedb)
    viewModel.selectManualMedia(media, mediaId: selectedID ?? "")

    XCTAssertEqual(selectedID, "42")
    XCTAssertEqual(viewModel.mediaId, "42")
  }

  func testManualSelectionFallsBackToMediaIDWhenNativeIDIsZero() {
    let media = MediaInfo(
      tmdb_id: 0,
      source: "themoviedb",
      media_id: "tmdb:999",
      title: "测试电影",
      type: "movie"
    )

    let selectedID = ManualMediaSelection.mediaId(for: media, source: .themoviedb)

    XCTAssertEqual(selectedID, "tmdb:999")
  }

  func testManualSelectionFallsBackToMediaIDWhenNativeIDIsNegative() {
    let media = MediaInfo(
      anilist_id: -1,
      source: "anilist",
      media_id: "anilist:7",
      title: "测试番剧",
      type: "tv"
    )

    let selectedID = ManualMediaSelection.mediaId(for: media, source: .anilist)

    XCTAssertEqual(selectedID, "anilist:7")
  }

  func testManualSelectionKeepsZeroNativeIDWithNoFallbackAsUnselectable() {
    let media = MediaInfo(
      tmdb_id: 0,
      source: "themoviedb",
      media_id: nil,
      title: "测试电影",
      type: "movie"
    )

    XCTAssertNil(ManualMediaSelection.mediaId(for: media, source: .themoviedb))
  }

  func testPreviewFileNameMatchesWebPathPresentation() {
    XCTAssertEqual(
      manualTransferPreviewFileName(from: "/media/电影名称.2025.2160p.mkv"),
      "电影名称.2025.2160p.mkv"
    )
    XCTAssertEqual(
      manualTransferPreviewFileName(from: #"D:\Media\Movie.2025.1080p.mkv"#),
      "Movie.2025.1080p.mkv"
    )
    XCTAssertNil(manualTransferPreviewFileName(from: nil))

    for (path, directory) in [
      ("/media/电影/名称 (2025)/名称.mkv", "/media/电影/名称 (2025)"), (#"D:\Media\Movie.mkv"#, #"D:\Media"#),
      ("/media/原盘/", "/media"), ("/名称.mkv", "/"), ("名称.mkv", nil), ("/", nil), ("", nil), (nil, nil),
    ] as [(String?, String?)] {
      XCTAssertEqual(manualTransferPreviewDirectory(from: path), directory, path ?? "nil")
    }
  }

  func testRejectedDuplicatePreviewDoesNotPresentStaleResult() async {
    let service = APIService.isolatedTestingInstance()
    service.tokenForTesting = "reorganize-preview-token"
    service.currentUserForTesting = Token(
      access_token: "reorganize-preview-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: 901,
      user_name: "reorganize-preview-user",
      avatar: nil
    )

    var previousPreview = ManualTransferPreviewData.empty
    previousPreview.message = "previous-preview"
    var refreshedPreview = ManualTransferPreviewData.empty
    refreshedPreview.message = "refreshed-preview"
    let gate = ReorganizePreviewRequestGate()
    let viewModel = ReorganizeViewModel(
      logIds: [42],
      fileItem: nil,
      previewRequest: { _ in
        await gate.run()
        return refreshedPreview
      },
      apiService: service
    )
    viewModel.previewData = previousPreview

    let firstPreview = Task { await viewModel.preview() }
    await gate.waitUntilStarted()

    let duplicateOutcome = await viewModel.preview()
    XCTAssertEqual(duplicateOutcome, .notGenerated)
    XCTAssertFalse(duplicateOutcome.shouldPresent)
    XCTAssertEqual(viewModel.previewData?.message, "previous-preview")

    await gate.open()
    let firstOutcome = await firstPreview.value
    XCTAssertEqual(firstOutcome, .generated(allSucceeded: true))
    XCTAssertTrue(firstOutcome.shouldPresent)
    XCTAssertEqual(viewModel.previewData?.message, "refreshed-preview")
  }

  /// 预览和整理不同时进行：预览请求还没返回时按「开始整理」不发起提交，
  /// 提交中也不再开始预览。
  func testSubmitIsIgnoredWhilePreviewIsRunning() async {
    let service = manageService(version: "v3.1.9")
    let gate = ReorganizePreviewRequestGate()
    let validation = PreviewTransferCapture()
    let viewModel = ReorganizeViewModel(
      logIds: [42],
      fileItem: nil,
      validateBeforeSubmit: {
        validation.calls.append("validate")
        return nil
      },
      previewRequest: { _ in
        await gate.run()
        return ManualTransferPreviewData.empty
      },
      apiService: service
    )

    let preview = Task { await viewModel.preview() }
    await gate.waitUntilStarted()
    XCTAssertTrue(viewModel.isPreviewing)

    let submitted = await viewModel.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertFalse(viewModel.isSubmitting)
    // 提交在任何校验和请求之前就被拒绝。
    XCTAssertTrue(validation.calls.isEmpty)

    await gate.open()
    let outcome = await preview.value
    XCTAssertEqual(outcome, .generated(allSucceeded: true))
  }

  /// 目录还没加载出来时，「目的目录」也有「自动」可显示，不会显示成「未选择」。
  func testTargetDirectoryShowsAutomaticBeforeConfigLoads() {
    let viewModel = reorganizeViewModel(service: manageService(version: "v3.1.9"))
    XCTAssertEqual(viewModel.targetDirectoryOptions.map(\.value), [""])
    XCTAssertEqual(
      SheetPicker<String>.displayTitle(
        for: viewModel.form.target_path, in: viewModel.targetDirectoryOptions),
      "自动"
    )
  }

  func testPreviewRetainsSamePathsFromDifferentV310Storages() async throws {
    let items = try JSONDecoder().decode([ManualTransferPreviewItem].self, from: Data(
      #"[{"source":"/same.mkv","target":"/target.mkv","success":true,"source_storage":"local"},{"source":"/same.mkv","target":"/target.mkv","success":true,"source_storage":"alist"},{"source":"/same.mkv","target":"/target.mkv","success":true,"source_storage":"local"}]"#.utf8))
    let service = APIService.isolatedTestingInstance()
    service.currentUserForTesting = Token(
      access_token: "preview-storage-token", token_type: "bearer",
      super_user: FlexibleBool(true), permissions: nil, user_id: 902,
      user_name: "preview-storage", avatar: nil)
    let viewModel = ReorganizeViewModel(
      logIds: [1, 2], fileItem: nil,
      previewRequest: { _ in
        ManualTransferPreviewData(
          summary: ManualTransferPreviewSummary(total: 3, success: 3, failed: 0),
          items: items, message: nil)
      }, apiService: service)

    let outcome = await viewModel.preview()

    XCTAssertEqual(outcome, .generated(allSucceeded: true))
    XCTAssertEqual(viewModel.previewData?.items.map(\.source_storage), ["local", "alist"])
    XCTAssertEqual(viewModel.previewData?.summary.total, 2)
  }

  func testPreviewStorageFallbackAndOldDTOStayDecodable() throws {
    let old = try JSONDecoder().decode(ManualTransferPreviewItem.self, from: Data(
      #"{"source":"/same.mkv","target":"/target.mkv","success":true}"#.utf8))
    XCTAssertNil(old.source_storage)
    XCTAssertNil(old.source_item)
    let current = try JSONDecoder().decode(ManualTransferPreviewItem.self, from: Data(
      #"{"source":"/same.mkv","target":"/target.mkv","success":true,"source_item":{"storage":"alist","type":"file","path":"/same.mkv","name":"same.mkv"}}"#.utf8))
    XCTAssertEqual(current.source_item?.storage, "alist")
  }

  func testReflinkTransferTypeRequiresBackendV319() {
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion(nil)))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("unknown")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.9.1")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.9-0")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.9-beta")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.7")))
    XCTAssertFalse(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.8")))
    XCTAssertTrue(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.9")))
    XCTAssertTrue(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("3.1.9")))
    XCTAssertTrue(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.9-1")))
    XCTAssertTrue(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v3.1.10")))
    XCTAssertTrue(ReorganizeTransferCapability.supportsReflink(backendVersion: BackendVersion("v4.0.0")))
  }

  func testTransferTypesFollowBackendVersion() {
    let service = APIService.isolatedTestingInstance()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.8")
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: service)
    XCTAssertEqual(viewModel.transferTypes, ["", "copy", "move", "link", "softlink"])

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.9")
    XCTAssertEqual(viewModel.transferTypes, ["", "copy", "move", "link", "softlink", "reflink"])
  }

  func testCrossStorageTransferExcludesLinkTypes() {
    XCTAssertEqual(
      ReorganizeTransferCapability.availableTransferTypes(backendVersion: BackendVersion("v3.3.0")),
      ["", "copy", "move", "link", "softlink", "reflink"])
    XCTAssertEqual(
      ReorganizeTransferCapability.availableTransferTypes(
        backendVersion: BackendVersion("v3.3.0"), crossStorage: true),
      ["", "copy", "move"])
    XCTAssertFalse(
      ReorganizeTransferCapability.allows(
        "softlink", backendVersion: BackendVersion("v3.3.0"), crossStorage: true))
    XCTAssertTrue(
      ReorganizeTransferCapability.allows("copy", backendVersion: BackendVersion("v3.3.0"), crossStorage: true))
  }

  func testTargetStorageOptionsUseInstanceReference() {
    let service = APIService.isolatedTestingInstance()
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
      StorageConf(id: "storage-c", name: "阿里云盘", type: "alipan"),
      StorageConf(id: "storage-d", name: "阿里云盘", type: "u115"),
    ]

    // 选择值是实例 ID：同类型两个实例必须能区分，不能再提交类型别名。
    XCTAssertEqual(
      viewModel.targetStorageOptions.map(\.value),
      ["storage-a", "storage-b", "storage-c", "storage-d"])
    // 名称重复时补序号（不用 alipan 这类内部类型名），避免下拉出现两条一样的选项。
    XCTAssertEqual(
      viewModel.targetStorageOptions.map(\.title),
      ["主号", "副号", "阿里云盘 · 1", "阿里云盘 · 2"])
  }

  func testLegacyStorageWithoutIDFallsBackToTypeAlias() {
    let service = APIService.isolatedTestingInstance()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.14")
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: service)
    viewModel.storages = [StorageConf(name: "阿里云盘", type: "alipan")]

    XCTAssertEqual(viewModel.targetStorageOptions.map(\.value), ["alipan"])
    XCTAssertEqual(viewModel.targetStorageOptions.map(\.title), ["阿里云盘"])
  }

  func testCrossStorageTransferUsesDirectoryStorageAgainstInstanceTargets() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-download", name: "下载盘", type: "rclone"),
      StorageConf(id: "storage-library", name: "媒体库", type: "alipan"),
    ]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影",
        storage: "storage-download",
        download_path: "/downloads",
        library_path: "/media/movie",
        library_storage: "storage-library",
        transfer_type: "copy",
        scraping: FlexibleBool(false),
        library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)
      )
    ]

    viewModel.selectTargetPath("/media/movie")

    XCTAssertTrue(viewModel.isCrossStorageTransfer)
    XCTAssertEqual(viewModel.transferTypes, ["", "copy", "move"])
    XCTAssertFalse(viewModel.selectableTransferTypes.contains("link"))
    XCTAssertFalse(viewModel.selectableTransferTypes.contains("reflink"))

    viewModel.form.transfer_type = "softlink"
    XCTAssertEqual(
      viewModel.transferTypeGateMessage,
      "源文件与目标存储不在同一存储，不能用「软链接」，请改选复制或移动。")

    viewModel.form.transfer_type = "copy"
    XCTAssertNil(viewModel.transferTypeGateMessage)
  }

  func testSameStorageTransferKeepsLinkTypes() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-library", name: "媒体库", type: "alipan")
    ]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影",
        storage: "storage-library",
        download_path: "/downloads",
        library_path: "/media/movie",
        library_storage: "storage-library",
        transfer_type: "link",
        scraping: FlexibleBool(false),
        library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)
      )
    ]

    viewModel.selectTargetPath("/media/movie")

    XCTAssertFalse(viewModel.isCrossStorageTransfer)
    XCTAssertEqual(viewModel.transferTypes, ["", "copy", "move", "link", "softlink", "reflink"])
    XCTAssertEqual(viewModel.form.transfer_type, "link")
    XCTAssertNil(viewModel.transferTypeGateMessage)
  }

  func testDuplicateLibraryPathOptionsCarryStorageIdentity() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a"),
      directory(path: "/media/movie", storage: "storage-b"),
    ]

    // 「自动」下列出两条同路径目录，标题带存储名、值互不相同。
    let all = viewModel.targetDirectoryOptions
    XCTAssertEqual(all.count, 3)
    XCTAssertEqual(all[0].value, "")
    XCTAssertEqual(Set(all.dropFirst().map(\.title)), ["/media/movie · 主号", "/media/movie · 副号"])
    XCTAssertEqual(Set(all.dropFirst().map(\.value)).count, 2)

    // 选定存储后只剩该存储的目录，路径恢复成唯一值。
    viewModel.selectTargetStorage("storage-b")
    XCTAssertEqual(viewModel.targetDirectoryOptions.map(\.value), ["", "/media/movie"])
    XCTAssertEqual(viewModel.targetDirectoryOptions.last?.title, "/media/movie")
  }

  func testSelectingDuplicatePathOptionAppliesThatStorage() throws {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "copy"),
    ]

    let option = try XCTUnwrap(
      viewModel.targetDirectoryOptions.first { $0.title.contains("副号") })
    viewModel.selectTargetPath(option.value)

    XCTAssertEqual(viewModel.form.target_path, "/media/movie")
    XCTAssertEqual(viewModel.form.target_storage, "storage-b")
    XCTAssertEqual(viewModel.form.transfer_type, "copy")
  }

  func testSwitchingStorageClearsPathThatDoesNotExistOnTarget() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a"),
      directory(path: "/media/tv", storage: "storage-b"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.target_path, "/media/movie")

    viewModel.selectTargetStorage("storage-b")

    // 路径不属于新存储时回到「自动」，但保留刚选的存储，不留对不上的中间态。
    XCTAssertEqual(viewModel.form.target_path, "")
    XCTAssertEqual(viewModel.form.target_storage, "storage-b")
    XCTAssertNil(viewModel.form.transfer_type)
  }

  func testAmbiguousPathWithoutStorageKeepsManualSettings() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "link"),
    ]
    viewModel.form.transfer_type = nil

    viewModel.selectTargetPath("/media/movie")

    // 同一路径两条目录且没选存储：不猜用哪条，也不静默套用 copy 或关闭刮削。
    XCTAssertEqual(viewModel.form.target_path, "/media/movie")
    XCTAssertNil(viewModel.form.target_storage)
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNil(viewModel.transferTypeGateMessage)
  }

  func testPreviewSubmitsInstanceReferenceForTargetStorage() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [directory(path: "/media/movie", storage: "storage-b")]

    viewModel.selectTargetStorage("storage-b")
    viewModel.selectTargetPath("/media/movie")

    _ = await viewModel.preview()

    // 用户结果在请求体：目标存储必须是实例引用，路径仍是纯路径。
    XCTAssertEqual(capture.targetStorages.first, "storage-b")
    XCTAssertEqual(capture.targetPaths.first, "/media/movie")
  }

  func testCrossStorageFilterOnlyAppliesFromV330() {
    let service = manageService(version: nil)
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影",
        storage: "storage-a",
        download_path: "/downloads",
        library_path: "/media/movie",
        library_storage: "storage-b",
        transfer_type: "copy",
        scraping: FlexibleBool(false),
        library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)
      )
    ]

    for (version, expectsCross) in [
      (Optional<String>.none, false), ("unknown", false), ("v3.2.18", false),
      ("v3.3.0", true), ("v9.9.9", true),
    ] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      viewModel.selectTargetPath("")
      viewModel.selectTargetPath("/media/movie")
      XCTAssertEqual(
        viewModel.isCrossStorageTransfer, expectsCross, "version=\(version ?? "nil")")
    }
  }

  func testSuccessfulMoveHistoryRedoKeepsLinkTypes() {
    let service = manageService(version: "v3.3.0")
    // 后端重做成功且含 move 的记录时把目标侧文件当源文件，源存储应取 dest_storage。
    let viewModel = ReorganizeViewModel(
      logIds: [9],
      fileItem: nil,
      targetStorage: "storage-b",
      sourceStorages: ["storage-b"],
      apiService: service
    )
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]

    XCTAssertFalse(viewModel.isCrossStorageTransfer)
    XCTAssertTrue(viewModel.transferTypes.contains("link"))
  }

  func testRedoSourceStorageFollowsBackendMoveRule() throws {
    func record(_ json: String) throws -> TransferHistory {
      try JSONDecoder().decode(TransferHistory.self, from: Data(json.utf8))
    }

    let moved = try record(
      #"{"id":1,"status":1,"mode":"move","src_storage":"storage-a","dest_storage":"storage-b"}"#)
    XCTAssertEqual(moved.redoSourceStorage, "storage-b")

    let copied = try record(
      #"{"id":2,"status":1,"mode":"copy","src_storage":"storage-a","dest_storage":"storage-b"}"#)
    XCTAssertEqual(copied.redoSourceStorage, "storage-a")

    let failedMove = try record(
      #"{"id":3,"status":0,"mode":"move","src_storage":"storage-a","dest_storage":"storage-b"}"#)
    XCTAssertEqual(failedMove.redoSourceStorage, "storage-a")
  }

  func testVersionChangeRebuildsOnlyInferredStorageAndPreservesManualOptions() async throws {
    let service = manageService(version: "v3.3.0")
    let capture = PreviewTransferCapture()
    let model = reorganizeViewModel(service: service, capture: capture)
    model.storages = [StorageConf(id: "archive", name: "归档", type: "rclone")]
    model.directories = [
      TransferDirectoryConf(name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: nil, transfer_type: "move",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false))
    ]
    model.selectTargetPath("/media/movie")
    model.selectTransferType("copy")
    model.form.scrape = true
    model.form.library_type_folder = true
    for (version, expected) in [("v3.3.0", "local" as String?), ("v3.2.18", nil), ("v3.3.0", "local")] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      XCTAssertEqual(model.form.target_storage, expected)
      XCTAssertEqual(model.form.transfer_type, "copy")
      XCTAssertEqual(model.form.scrape, true)
      XCTAssertEqual(model.form.library_type_folder, true)
      let submission = try XCTUnwrap(model.preparedSubmissionForms().first)
      XCTAssertEqual(submission.target_storage, expected)
      _ = await model.preview()
    }
    XCTAssertEqual(capture.targetStorages, ["local", nil, "local"])
    model.selectTargetStorage("archive")
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.18")
    XCTAssertEqual(model.preparedSingleSubmissionForm().target_storage, "archive")
  }

  func testDirectoryWithoutLibraryStorageSubmitsLocalReference() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [StorageConf(id: "local", name: "本地", type: "local")]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影",
        storage: "local",
        download_path: "/downloads",
        library_path: "/media/movie",
        library_storage: nil,
        transfer_type: "move",
        scraping: FlexibleBool(false),
        library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)
      )
    ]

    viewModel.selectTargetPath("/media/movie")

    // 省略 library_storage 的旧配置要落成本地实例引用，不能留空让后端按路径重新匹配。
    XCTAssertEqual(viewModel.form.target_storage, "local")
  }

  func testVersionChangeDuringPreviewDiscardsResultForPreviousStorage() async {
    let api = manageService(version: "v3.3.0")
    let gate = ReorganizePreviewRequestGate()
    let model = ReorganizeViewModel(
      logIds: [42], fileItem: nil,
      previewRequest: { _ in
        await gate.run()
        return .empty
      },
      apiService: api
    )
    model.storages = [StorageConf(id: "storage-a", name: "主号", type: "alipan")]
    model.directories = [directory(path: "/media/movie", storage: "alipan")]
    model.selectTargetPath("/media/movie")
    XCTAssertEqual(model.form.target_storage, "storage-a")

    let preview = Task { await model.preview() }
    await gate.waitUntilStarted()
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.18")
    await gate.open()
    let outcome = await preview.value
    XCTAssertEqual(model.form.target_storage, "alipan")
    XCTAssertEqual(outcome, .notGenerated)
    XCTAssertNil(model.previewData)
  }

  func testVersionChangeRestoresDirectoryAliasWithoutRewritingManualStorage() {
    let api = manageService(version: "v3.2.18")
    let model = reorganizeViewModel(service: api)
    model.storages = [StorageConf(id: "storage-a", name: "主号", type: "alipan")]
    model.directories = [directory(path: "/media/movie", storage: "alipan")]
    model.selectTargetPath("/media/movie")
    XCTAssertEqual(model.form.target_storage, "alipan")
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.0")
    XCTAssertEqual(model.form.target_storage, "storage-a")
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.18")
    XCTAssertEqual(model.form.target_storage, "alipan")
    model.selectTargetPath("")
    model.selectTargetStorage("storage-a")
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.0")
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.18")
    XCTAssertEqual(model.form.target_storage, "storage-a")
  }

  func testLegacyAliasDirectorySubmitsResolvedInstanceReference() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [StorageConf(id: "storage-a", name: "主号", type: "alipan")]
    viewModel.directories = [directory(path: "/media/movie", storage: "alipan")]

    viewModel.selectTargetPath("/media/movie")

    // 目录里仍是旧类型别名时，提交值要换成解析后的实例引用。
    XCTAssertEqual(viewModel.form.target_storage, "storage-a")
  }

  func testSwitchingStorageReappliesInheritedTransferType() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "copy"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.transfer_type, "move")

    viewModel.selectTargetStorage("storage-b")

    // 整理方式来自目录默认值时，切到另一条目录要跟着换成它的默认值。
    XCTAssertEqual(viewModel.form.transfer_type, "copy")
  }

  func testSwitchingStorageKeepsManuallyChosenTransferType() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "copy"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    // 走面板真实入口，源码才认得这是用户手选。
    viewModel.selectTransferType("copy")

    viewModel.selectTargetStorage("storage-b")

    // 用户手动选过的方式不能被目录默认值覆盖。
    XCTAssertEqual(viewModel.form.transfer_type, "copy")
  }

  func testCrossStorageDetectedWhenLocalIsNotListed() {
    let service = manageService(version: "v3.3.0")
    let viewModel = ReorganizeViewModel(
      logIds: [3],
      fileItem: nil,
      targetStorage: "storage-b",
      sourceStorages: ["local"],
      apiService: service
    )
    // 选项接口省略本地存储时，仍要把 local 当已知身份参与比较。
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]

    XCTAssertTrue(viewModel.isCrossStorageTransfer)
    XCTAssertFalse(viewModel.transferTypes.contains("link"))
  }

  func testSwitchingToUnavailableDirectoryDefaultClearsInheritedType() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "local", name: "本地", type: "local"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: "local", transfer_type: "move",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
      TransferDirectoryConf(
        name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: "storage-b", transfer_type: "link",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
    ]

    viewModel.selectTargetStorage("local")
    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.transfer_type, "move")

    viewModel.selectTargetStorage("storage-b")

    // 新目录默认的硬链接在跨存储下不可用；旧目录的 move 不能被静默沿用。
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNotNil(viewModel.transferTypeGateMessage)
  }

  func testRechoosingSameTransferTypeCountsAsUserChoice() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "copy"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "move"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    viewModel.selectTransferType("move")
    viewModel.selectTransferType("copy")

    viewModel.selectTargetStorage("storage-b")

    // 手选过「复制」后再改回同值，仍是用户选择，不能被新目录的 move 覆盖。
    XCTAssertEqual(viewModel.form.transfer_type, "copy")
  }

  func testAutoFilledDirectoryTypeIsNotUserChoice() {
    let service = manageService(version: nil)
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "local", name: "本地", type: "local"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: "local", transfer_type: "reflink",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
      TransferDirectoryConf(
        name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: "storage-b", transfer_type: "copy",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
    ]

    viewModel.selectTargetStorage("local")
    viewModel.selectTargetPath("/media/movie")
    XCTAssertNil(viewModel.form.transfer_type, "低版本不写 reflink")

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.9")
    XCTAssertEqual(viewModel.form.transfer_type, "reflink", "版本刷新会补入目录方式")

    viewModel.selectTargetStorage("storage-b")

    // 版本刷新补入的值不算用户手选，切到另一条目录要跟随它的默认值。
    XCTAssertEqual(viewModel.form.transfer_type, "copy")
  }

  func testSwitchingToStorageWithoutPathKeepsUserChosenTransferType() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/tv", storage: "storage-b", transferType: "move"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    viewModel.selectTransferType("copy")

    // 新存储没有同路径目录：路径要清，用户手选的「复制」不能跟着丢。
    viewModel.selectTargetStorage("storage-b")

    XCTAssertEqual(viewModel.form.target_path, "")
    XCTAssertEqual(viewModel.form.target_storage, "storage-b")
    XCTAssertEqual(viewModel.form.transfer_type, "copy")

    _ = await viewModel.preview()
    XCTAssertEqual(capture.calls.last, "copy", "请求里必须保留用户选的整理方式")
  }

  func testDuplicateDirectoryConfigsForSameStorageAreNotAmbiguous() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.storages = [StorageConf(id: "storage-main", name: "115 主账号", type: "u115")]
    // 两个下载目录共用同一个媒体库目录、同一个存储实例。
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影", storage: "download", download_path: "/downloads/pt",
        library_path: "/media/movie", library_storage: "storage-main", transfer_type: "move",
        scraping: FlexibleBool(true), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
      TransferDirectoryConf(
        name: "电影", storage: "download", download_path: "/downloads/bt",
        library_path: "/media/movie", library_storage: "storage-main", transfer_type: "move",
        scraping: FlexibleBool(true), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
    ]

    // 目标存储仍为「自动」时选择这个共享目录。
    viewModel.selectTargetPath("/media/movie")

    // 多条配置指向同一实例不算歧义：存储、整理方式、刮削都要正常带入。
    XCTAssertEqual(viewModel.form.target_storage, "storage-main")
    XCTAssertEqual(viewModel.form.transfer_type, "move")
    XCTAssertEqual(viewModel.form.scrape, true)

    _ = await viewModel.preview()
    XCTAssertEqual(capture.targetStorages.last, "storage-main")
  }

  func testSwitchingStorageToAutomaticClearsAmbiguousPath() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "115 主账号", type: "u115"),
      StorageConf(id: "storage-b", name: "115 副账号", type: "u115"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "copy"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.target_storage, "storage-a")

    viewModel.selectTargetStorage(nil)

    // 切回「自动」后同一路径挂在两个账号下：不能保留歧义路径让后端决定落点。
    XCTAssertEqual(viewModel.form.target_path, "")
    XCTAssertNil(viewModel.form.target_storage)
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNil(viewModel.transferTypeGateMessage)
  }

  func testSwitchingStorageToAutomaticKeepsUniquePath() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [StorageConf(id: "storage-a", name: "115 主账号", type: "u115")]
    viewModel.directories = [directory(path: "/media/movie", storage: "storage-a")]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    viewModel.selectTargetStorage(nil)

    // 唯一匹配时保留路径，并把目录的实例引用重新写回表单。
    XCTAssertEqual(viewModel.form.target_path, "/media/movie")
    XCTAssertEqual(viewModel.form.target_storage, "storage-a")
  }

  func testLegacyBackendKeepsNilLibraryStorageOutOfRequest() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.2.18")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: nil, transfer_type: "move",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)),
    ]

    viewModel.selectTargetPath("/media/movie")

    // v3.3.0 之前后端按字面比较 `library_storage`，写 local 会把缺省该字段的目录过滤掉。
    XCTAssertNil(viewModel.form.target_storage)
    _ = await viewModel.preview()
    XCTAssertEqual(capture.targetStorages.count, 1)
    XCTAssertNil(capture.targetStorages[0])
  }

  func testLegacyBackendKeepsTypeAliasTargetStorage() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.2.18")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.directories = [directory(path: "/media/movie", storage: "alipan")]

    viewModel.selectTargetPath("/media/movie")

    // 旧后端没有实例 ID，目录里写的是什么就提交什么。
    XCTAssertEqual(viewModel.form.target_storage, "alipan")
    _ = await viewModel.preview()
    XCTAssertEqual(capture.targetStorages.last, "alipan")
  }

  func testCrossStorageClearsPreviouslyChosenLinkType() {
    let service = manageService(version: "v3.3.0")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "主号", type: "alipan"),
      StorageConf(id: "storage-b", name: "副号", type: "alipan"),
    ]
    viewModel.directories = [
      directory(path: "/media/movie", storage: "storage-a", transferType: "move"),
      directory(path: "/media/movie", storage: "storage-b", transferType: "move"),
    ]

    viewModel.selectTargetStorage("storage-a")
    viewModel.selectTargetPath("/media/movie")
    viewModel.selectTransferType("link")

    viewModel.selectTargetStorage("storage-b")

    // 切到跨存储后链接类方式不再合法：表单和菜单都要清掉，不能只靠门禁挡。
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertFalse(viewModel.selectableTransferTypes.contains("link"))
    XCTAssertNil(viewModel.transferTypeGateMessage)
  }

  func testMissingSourceStorageFallsBackToLocal() {
    let service = manageService(version: "v3.3.0")
    // 历史记录没有 src_storage：后端按本地处理，目标为远端实例时属于跨存储。
    let viewModel = ReorganizeViewModel(
      logIds: [5],
      fileItem: nil,
      targetStorage: "storage-b",
      sourceStorages: [nil],
      apiService: service
    )
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]

    XCTAssertTrue(viewModel.isCrossStorageTransfer)
    XCTAssertFalse(viewModel.transferTypes.contains("link"))
  }

  func testUnresolvedSourceStorageIsNotTreatedAsLocal() {
    let service = manageService(version: "v3.3.0")
    // 源实例已被删除：保留原值参与比较，不能悄悄当成同存储。
    let viewModel = ReorganizeViewModel(
      logIds: [6],
      fileItem: nil,
      targetStorage: "storage-b",
      sourceStorages: ["storage-deleted"],
      apiService: service
    )
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]

    XCTAssertTrue(viewModel.isCrossStorageTransfer)
  }

  func testLocalOptionAppearsWhenLocalIsNotListed() {
    let service = APIService.isolatedTestingInstance()
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: service)
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]
    viewModel.form.target_storage = "local"

    // 目录缺省会写回 local；选项接口没列本地时补一项，避免显示原始标识且无法选中。
    XCTAssertEqual(viewModel.targetStorageOptions.first?.value, "local")
    XCTAssertEqual(viewModel.targetStorageOptions.first?.title, "本地")
    XCTAssertEqual(viewModel.targetStorageSelection, "local")
  }

  func testVersionRefreshUsesNewVersionForCrossStorage() {
    // reflink 要 v3.1.9 才支持，用 v3.0.4 保证目录默认方式在旧版本上不会被填进表单。
    let service = manageService(version: "v3.0.4")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影", storage: "local", download_path: "/downloads",
        library_path: "/media/movie", library_storage: "storage-b", transfer_type: "reflink",
        scraping: FlexibleBool(false), library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false))
    ]

    viewModel.selectTargetPath("/media/movie")
    XCTAssertNil(viewModel.form.transfer_type, "v3.0.4 不支持 reflink")

    // 升到 v3.3.0 后成了跨存储，reflink 仍不可用，不能被「版本刷新补入」填回来。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.0")
    XCTAssertNil(viewModel.form.transfer_type)
  }

  func testSwitchingStorageWithAutomaticPathClearsChosenLinkType() {
    let service = manageService(version: "v3.3.0")
    // 历史重做、目的目录保持「自动」是这条路径最常见的入口。
    let viewModel = ReorganizeViewModel(
      logIds: [1], fileItem: nil, sourceStorages: ["local"], apiService: service)
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]

    viewModel.selectTransferType("link")
    viewModel.selectTargetStorage("storage-b")

    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertFalse(viewModel.selectableTransferTypes.contains("link"))
  }

  func testLocalOptionStaysAfterSwitchingAwayWhenDirectoriesUseLocal() {
    let service = APIService.isolatedTestingInstance()
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: service)
    viewModel.storages = [StorageConf(id: "storage-b", name: "副号", type: "alipan")]
    viewModel.directories = [directory(path: "/media/movie", storage: "local")]
    viewModel.form.target_storage = "storage-b"

    // 目录里有本地路径时，「本地」要常驻菜单，不能因为当前选的是远端就消失。
    XCTAssertEqual(viewModel.targetStorageOptions.first?.value, "local")
    XCTAssertEqual(viewModel.targetStorageOptions.first?.title, "本地")
  }

  func testLegacyBackendKeepsLinkTypesAcrossStorages() {
    let service = manageService(version: "v3.2.14")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.storages = [
      StorageConf(id: "storage-download", name: "下载盘", type: "rclone"),
      StorageConf(id: "storage-library", name: "媒体库", type: "alipan"),
    ]
    viewModel.directories = [
      TransferDirectoryConf(
        name: "电影",
        storage: "storage-download",
        download_path: "/downloads",
        library_path: "/media/movie",
        library_storage: "storage-library",
        transfer_type: "link",
        scraping: FlexibleBool(false),
        library_category_folder: FlexibleBool(false),
        library_type_folder: FlexibleBool(false)
      )
    ]

    viewModel.selectTargetPath("/media/movie")

    // 跨存储过滤是 v3.3.0 才有的行为，已登记的旧后端保持原有选项，不能被静默删掉。
    XCTAssertFalse(viewModel.isCrossStorageTransfer)
    XCTAssertEqual(viewModel.form.transfer_type, "link")
    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertEqual(viewModel.transferTypes, ["", "copy", "move", "link", "softlink", "reflink"])
  }

  func testTargetStorageSelectionResolvesLegacyAliasWithoutRewritingForm() {
    let service = APIService.isolatedTestingInstance()
    let viewModel = ReorganizeViewModel(fileItem: nil, apiService: service)
    viewModel.storages = [StorageConf(id: "storage-a", name: "阿里云盘", type: "alipan")]
    viewModel.form.target_storage = "alipan"

    XCTAssertEqual(viewModel.targetStorageSelection, "storage-a")
    XCTAssertEqual(viewModel.form.target_storage, "alipan", "显示解析不回写表单，提交值保持原样")
  }

  func testCrossStorageTransferUsesHistorySourceStorage() {
    let service = manageService(version: "v3.3.0")
    let viewModel = ReorganizeViewModel(
      logIds: [7],
      fileItem: nil,
      targetStorage: "storage-b",
      sourceStorages: ["storage-a"],
      apiService: service
    )
    viewModel.storages = [
      StorageConf(id: "storage-a", name: "旧媒体库", type: "alipan"),
      StorageConf(id: "storage-b", name: "新媒体库", type: "alipan"),
    ]

    XCTAssertTrue(viewModel.isCrossStorageTransfer)
    XCTAssertEqual(viewModel.transferTypes, ["", "copy", "move"])
  }

  func testStorageConfDecodesMissingAndNullID() throws {
    let legacy = try JSONDecoder().decode(
      StorageConf.self, from: Data(#"{"name":"本地","type":"local"}"#.utf8))
    XCTAssertNil(legacy.id)
    XCTAssertEqual(legacy.reference, "local")

    let nullID = try JSONDecoder().decode(
      StorageConf.self, from: Data(#"{"id":null,"name":"本地","type":"local"}"#.utf8))
    XCTAssertNil(nullID.id)
    XCTAssertEqual(nullID.reference, "local")

    let instance = try JSONDecoder().decode(
      StorageConf.self, from: Data(#"{"id":"storage-a","name":"阿里云盘","type":"alipan"}"#.utf8))
    XCTAssertEqual(instance.reference, "storage-a")
  }

  func testUnsupportedDirectoryTransferTypeIsNotCopiedOrSubmitted() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.1.8")
    let viewModel = reorganizeViewModel(service: service, logIds: [11, 12], capture: capture)
    let configured = directory(path: "/media/movie", storage: "local", transferType: "reflink")
    viewModel.directories = [configured]

    viewModel.selectTargetPath("/media/movie")

    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertEqual(viewModel.directories.first?.transfer_type, "reflink")
    XCTAssertEqual(viewModel.selectableTransferTypes, ["copy", "move", "link", "softlink"])
    XCTAssertEqual(
      viewModel.transferTypeGateMessage,
      "该目录的整理方式是「引用链接」，当前后端不支持。请改选其他整理方式。"
    )
    let prepared = viewModel.preparedSubmissionForms()
    XCTAssertEqual(prepared.map(\.logid), [11, 12])
    XCTAssertTrue(prepared.allSatisfy { $0.transfer_type == nil })

    let preview = await viewModel.preview()
    let submitted = await viewModel.submit(background: true)

    XCTAssertEqual(preview, .notGenerated)
    XCTAssertFalse(submitted)
    XCTAssertFalse(viewModel.isPreviewing)
    XCTAssertFalse(viewModel.isSubmitting)
    XCTAssertEqual(viewModel.errorMessage, viewModel.transferTypeGateMessage)
    XCTAssertTrue(capture.calls.isEmpty)

    viewModel.selectTargetPath("")
    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertTrue(viewModel.selectableTransferTypes.contains(""))
  }

  func testExplicitAllowedTransferTypeOverridesUnsupportedDirectory() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.1.8")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]
    viewModel.selectTargetPath("/media/movie")
    let blocked = await viewModel.submit(background: true)
    XCTAssertFalse(blocked)

    viewModel.form.transfer_type = "copy"

    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertNil(viewModel.errorMessage)
    XCTAssertEqual(viewModel.selectableTransferTypes, ["copy", "move", "link", "softlink"])
    XCTAssertEqual(viewModel.preparedSingleSubmissionForm().transfer_type, "copy")
    XCTAssertEqual(viewModel.preparedSubmissionForms().map(\.transfer_type), ["copy"])

    let preview = await viewModel.preview()
    XCTAssertEqual(preview, .generated(allSucceeded: true))
    XCTAssertEqual(capture.calls, ["copy"])
  }

  func testSupportedDirectoryReflinkFillsSubmission() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.1.9")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]

    viewModel.selectTargetPath("/media/movie")

    XCTAssertEqual(viewModel.form.transfer_type, "reflink")
    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertEqual(
      viewModel.selectableTransferTypes,
      ["", "copy", "move", "link", "softlink", "reflink"]
    )
    XCTAssertEqual(viewModel.preparedSingleSubmissionForm().transfer_type, "reflink")

    let preview = await viewModel.preview()
    XCTAssertEqual(preview, .generated(allSucceeded: true))
    XCTAssertEqual(capture.calls, ["reflink"])
  }

  func testUnreadableBackendVersionDoesNotCopyDirectoryReflink() {
    let versions: [String?] = [nil, "", "unknown", "v3.1.9-beta"]
    for version in versions {
      let service = manageService(version: version)
      let viewModel = reorganizeViewModel(service: service)
      viewModel.directories = [
        directory(path: "/media/movie", storage: "local", transferType: "reflink")
      ]

      viewModel.selectTargetPath("/media/movie")

      XCTAssertNil(viewModel.form.transfer_type, "version=\(version ?? "nil")")
      XCTAssertNotNil(viewModel.transferTypeGateMessage, "version=\(version ?? "nil")")
      XCTAssertFalse(viewModel.selectableTransferTypes.contains(""))
      XCTAssertNil(viewModel.preparedSingleSubmissionForm().transfer_type)
    }
  }

  func testOlderBackendStillFillsSupportedDirectoryTransferType() {
    let service = manageService(version: "v3.1.8")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.directories = [directory(path: "/media/movie", storage: "local", transferType: "move")]

    viewModel.selectTargetPath("/media/movie")

    XCTAssertEqual(viewModel.form.transfer_type, "move")
    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertEqual(viewModel.preparedSingleSubmissionForm().transfer_type, "move")
    XCTAssertTrue(viewModel.selectableTransferTypes.contains(""))
  }

  func testLateSupportedVersionFillsOnlyEmptyDirectoryTransferType() {
    let service = manageService(version: "v3.1.8")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]
    viewModel.selectTargetPath("/media/movie")
    viewModel.form.scrape = true
    viewModel.form.library_type_folder = true

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.9")

    XCTAssertEqual(viewModel.form.transfer_type, "reflink")
    XCTAssertEqual(viewModel.form.scrape, true)
    XCTAssertEqual(viewModel.form.library_type_folder, true)
    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertEqual(viewModel.preparedSingleSubmissionForm().transfer_type, "reflink")

    let explicitService = manageService(version: "v3.1.8")
    let explicit = reorganizeViewModel(service: explicitService)
    explicit.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]
    explicit.selectTargetPath("/media/movie")
    explicit.form.transfer_type = "copy"
    explicit.form.scrape = true
    explicitService.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.9")

    XCTAssertEqual(explicit.form.transfer_type, "copy")
    XCTAssertEqual(explicit.form.scrape, true)
  }

  func testDowngradeKeepsExplicitReflinkVisibleAndBlocksSubmission() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.1.9")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]
    viewModel.selectTargetPath("/media/movie")
    XCTAssertEqual(viewModel.form.transfer_type, "reflink")

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.8")

    XCTAssertEqual(viewModel.form.transfer_type, "reflink")
    XCTAssertEqual(
      viewModel.transferTypeGateMessage,
      "当前后端不支持整理方式「引用链接」，请改选其他方式。"
    )
    XCTAssertEqual(
      viewModel.selectableTransferTypes,
      ["copy", "move", "link", "softlink", "reflink"]
    )
    XCTAssertEqual(ReorganizeTransferCapability.title(for: "reflink"), "引用链接")
    XCTAssertEqual(viewModel.preparedSingleSubmissionForm().transfer_type, "reflink")

    let preview = await viewModel.preview()
    let submitted = await viewModel.submit(background: true)
    XCTAssertEqual(preview, .notGenerated)
    XCTAssertFalse(submitted)
    XCTAssertTrue(capture.calls.isEmpty)
  }

  func testAutomaticChoiceSurvivesSameVersionSettingsRefresh() {
    let service = manageService(version: "v3.1.9")
    let viewModel = reorganizeViewModel(service: service)
    viewModel.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]
    viewModel.selectTargetPath("/media/movie")
    viewModel.form.transfer_type = nil

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.9")

    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertNil(viewModel.transferTypeGateMessage)
    XCTAssertTrue(viewModel.selectableTransferTypes.contains(""))
    XCTAssertNil(viewModel.preparedSingleSubmissionForm().transfer_type)
  }

  func testDowngradeBlocksAutomaticWhenDirectoryTypeBecomesUnavailable() async {
    let capture = PreviewTransferCapture()
    let service = manageService(version: "v3.1.9")
    let viewModel = reorganizeViewModel(service: service, capture: capture)
    viewModel.directories = [
      directory(path: "/media/movie", storage: "local", transferType: "reflink")
    ]
    viewModel.selectTargetPath("/media/movie")
    viewModel.form.scrape = true
    viewModel.form.transfer_type = nil

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.8")

    XCTAssertNil(viewModel.form.transfer_type)
    XCTAssertEqual(viewModel.form.scrape, true)
    XCTAssertEqual(
      viewModel.transferTypeGateMessage,
      "该目录的整理方式是「引用链接」，当前后端不支持。请改选其他整理方式。"
    )
    XCTAssertFalse(viewModel.selectableTransferTypes.contains(""))
    XCTAssertNil(viewModel.preparedSingleSubmissionForm().transfer_type)
    let submitted = await viewModel.submit(background: true)
    XCTAssertFalse(submitted)
    XCTAssertTrue(capture.calls.isEmpty)
  }

  private func manageService(version: String?) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.tokenForTesting = "reorganize-gate-token"
    service.currentUserForTesting = Token(
      access_token: "reorganize-gate-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: 919,
      user_name: "reorganize-gate",
      avatar: nil
    )
    if let version {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
    }
    return service
  }

  private func reorganizeViewModel(
    service: APIService,
    logIds: [Int] = [],
    capture: PreviewTransferCapture? = nil
  ) -> ReorganizeViewModel {
    ReorganizeViewModel(
      logIds: logIds,
      fileItem: nil,
      previewRequest: { form in
        capture?.calls.append(form.transfer_type)
        capture?.targetStorages.append(form.target_storage)
        capture?.targetPaths.append(form.target_path)
        return ManualTransferPreviewData.empty
      },
      apiService: service
    )
  }

  private func directory(
    path: String,
    storage: String,
    transferType: String = "move"
  ) -> TransferDirectoryConf {
    TransferDirectoryConf(
      name: "电影",
      storage: "download",
      download_path: "/downloads",
      library_path: path,
      library_storage: storage,
      transfer_type: transferType,
      scraping: FlexibleBool(false),
      library_category_folder: FlexibleBool(false),
      library_type_folder: FlexibleBool(false)
    )
  }
}

private final class PreviewTransferCapture: @unchecked Sendable {
  var calls: [String?] = []
  var targetStorages: [String?] = []
  var targetPaths: [String] = []
}

private actor ReorganizePreviewRequestGate {
  private var isStarted = false
  private var isOpen = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var requestWaiters: [CheckedContinuation<Void, Never>] = []

  func run() async {
    isStarted = true
    let pendingStartWaiters = startWaiters
    startWaiters.removeAll()
    pendingStartWaiters.forEach { $0.resume() }

    if !isOpen {
      await withCheckedContinuation { continuation in
        requestWaiters.append(continuation)
      }
    }
  }

  func waitUntilStarted() async {
    guard !isStarted else { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

  func open() {
    isOpen = true
    let pendingRequestWaiters = requestWaiters
    requestWaiters.removeAll()
    pendingRequestWaiters.forEach { $0.resume() }
  }
}
