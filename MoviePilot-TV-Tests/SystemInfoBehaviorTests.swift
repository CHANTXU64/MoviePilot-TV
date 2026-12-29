import XCTest

@testable import MoviePilot_TV

@MainActor
extension SystemSessionBehaviorTests {
  func testLoadSystemInfoUsesPublicSettingsForNonManageUserWithoutRequestingSystemEnv()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }

    await SystemInfoURLProtocol.stub.reset()
    await SystemInfoURLProtocol.stub.setSystemEnvStatusCode(403)
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = nonManageToken()
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self,
      from:
        #"{"BACKEND_VERSION":"v2.13.13","FRONTEND_VERSION":"v2.13.15","TMDB_IMAGE_DOMAIN":"image.tmdb.org"}"#
        .data(using: .utf8)!
    )
    clearCredential(account: "username")
    clearCredential(account: "password")

    let logoutNotifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionDidLogout,
      object: nil,
      queue: nil
    ) { _ in
      logoutNotifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = SystemViewModel(apiService: service)
    await SystemInfoURLProtocol.stub.reset()
    await SystemInfoURLProtocol.stub.setSystemEnvStatusCode(403)

    await viewModel.loadSystemInfo()

    XCTAssertEqual(viewModel.backendVersion, "v9.9.9")
    XCTAssertEqual(service.token, "limited-token")
    XCTAssertEqual(service.currentUser?.user_name, "limited")
    XCTAssertEqual(logoutNotifications.count(), 0)
    let paths = await SystemInfoURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/system/env"))
    XCTAssertTrue(paths.contains("/api/v1/system/global"))
  }

  func testLoadSystemInfoFetchesPublicBackendVersionForNonManageUserWhenCacheIsEmpty()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }

    await SystemInfoURLProtocol.stub.reset()
    await SystemInfoURLProtocol.stub.setSystemEnvStatusCode(403)
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = nonManageToken()
    service.settingsForTesting = nil
    clearCredential(account: "username")
    clearCredential(account: "password")

    let viewModel = SystemViewModel(apiService: service)
    await SystemInfoURLProtocol.stub.reset()
    await SystemInfoURLProtocol.stub.setSystemEnvStatusCode(403)

    await viewModel.loadSystemInfo()

    XCTAssertEqual(viewModel.backendVersion, "v9.9.9")
    let paths = await SystemInfoURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/system/env"))
    XCTAssertTrue(paths.contains("/api/v1/system/global"))
  }

  func testPlaybackDescriptionFollowsConfirmedBindingSupport() {
    let api = APIService.isolatedTestingInstance()
    api.currentUserForTesting = superUserToken()
    let model = SystemViewModel(apiService: api)
    for version in ["v3.2.6", "v3.2.14", "v3.2.18", "v3.3.0"] {
      api.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      XCTAssertTrue(model.backendSupportsInAppPlayback)
      XCTAssertEqual(model.inAppPlaybackDescription.contains("绑定"), version == "v3.3.0")
    }
    var pending = api.session
    pending.backendVersion = pending.backendVersion.pending
    api.configureFixture(pending, cookies: [])
    XCTAssertTrue(model.backendSupportsInAppPlayback)
    XCTAssertFalse(model.inAppPlaybackDescription.contains("绑定"))
    let viewer = APIService.isolatedTestingInstance()
    viewer.currentUserForTesting = manageToken()
    viewer.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.2")
    let viewerModel = SystemViewModel(apiService: viewer)
    XCTAssertTrue(viewerModel.inAppPlaybackDescription.contains("绑定"))
  }

  func testRecheckingBackendVersionAlsoUpdatesTheVersionRow() async throws {
    // 播放设置页按“重新检查”后，连接信息里的「MoviePilot 版本」也要显示新版本。
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }

    await SystemInfoURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = nonManageToken()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")

    let viewModel = SystemViewModel(apiService: service)
    viewModel.backendVersion = "v3.2.5"
    XCTAssertFalse(viewModel.backendSupportsInAppPlayback)
    XCTAssertEqual(viewModel.playbackSettingRows, [.versionRequirement])

    await viewModel.recheckBackendVersion()

    XCTAssertTrue(viewModel.backendSupportsInAppPlayback)
    XCTAssertEqual(viewModel.playbackSettingRows.first, .inAppPlayback)
    let paths = await SystemInfoURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/system/env"))

    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v9.9.9")
    XCTAssertEqual(viewModel.backendVersion, "v9.9.9")
    XCTAssertFalse(viewModel.isCheckingBackendVersion)
  }

  func testFailedBackendVersionRecheckIsShownAndCanBeRetried() async throws {
    // 后端升级后重新检查时请求失败：要和“版本确实过低”分开显示，按一下可以重试。
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }

    await SystemInfoURLProtocol.stub.reset()
    await SystemInfoURLProtocol.stub.setGlobalSettingsStatusCode(503)
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = nonManageToken()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")
    let viewModel = SystemViewModel(apiService: service)

    await viewModel.recheckBackendVersion()
    XCTAssertTrue(viewModel.backendVersionCheckFailed)
    XCTAssertEqual(viewModel.playbackSettingRows, [.versionRequirement])

    await SystemInfoURLProtocol.stub.setGlobalSettingsStatusCode(200)
    await viewModel.recheckBackendVersion()
    XCTAssertFalse(viewModel.backendVersionCheckFailed)
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v9.9.9")
  }

  func testTrackSettingsBecomeEditableWhenAccountIsRestored() throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://\(UUID().uuidString).local"
    service.tokenForTesting = "restoring"
    service.currentUserForTesting = nil
    let viewModel = SystemViewModel(apiService: service)
    XCTAssertEqual(viewModel.trackSettingUnavailableHint, "账号信息恢复后才能修改")
    viewModel.setTrackSetting(\.mode, to: .off)
    XCTAssertEqual(viewModel.trackSettings.mode, .on)

    service.currentUserForTesting = Token(
      access_token: "restoring", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil,
      user_id: 1, user_name: "test", avatar: nil)
    let profile = try XCTUnwrap(service.profileKey)
    defer { UserDefaults.standard.removeObject(forKey: "playback.trackSettings.\(profile)") }
    XCTAssertNil(viewModel.trackSettingUnavailableHint)
    viewModel.setTrackSetting(\.audio, to: .japanese)
    viewModel.setTrackSetting(\.subtitle, to: .traditional)
    viewModel.setTrackSetting(\.mode, to: .forcedOnly)
    XCTAssertEqual(TrackMemoryStore(profile: profile).settings,
      TrackSettings(audio: .japanese, subtitle: .traditional, mode: .forcedOnly))
  }

  func testTrackSettingsAndClearRemainBoundToTheActiveProfile() throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://\(UUID().uuidString).local"
    service.tokenForTesting = "test"
    func login(_ id: Int) {
      service.currentUserForTesting = Token(
        access_token: "test", token_type: "bearer", super_user: FlexibleBool(true), permissions: nil,
        user_id: id, user_name: "test", avatar: nil)
    }
    login(1)
    let viewModel = SystemViewModel(apiService: service)
    let a = TrackMemoryStore(profile: try XCTUnwrap(service.profileKey))
    let key = TrackMemoryStore.Key.tmdb(TMDBRef(type: "tv", id: 1))
    defer {
      a.clear()
      UserDefaults.standard.removeObject(forKey: "playback.trackSettings.\(service.baseURL)|user:1")
    }
    viewModel.setTrackSetting(\.audio, to: .cantonese)
    viewModel.setTrackSetting(\.subtitle, to: .traditional)
    viewModel.setTrackSetting(\.mode, to: .forcedOnly)
    a.remember(.subtitle(nil), for: key)
    let file = ServerFileRef(server: "emby", itemID: "e1")
    let versionsA = PlaybackVersionStore(profile: service.profileKey)
    defer { versionsA.clear() }
    let next = ServerFileRef(server: file.server, itemID: "e2")
    let series = try XCTUnwrap(TrackMemoryStore.Identity(
      item: .init(id: file.itemID, kind: .episode, seriesID: "s1"), server: file.server, workTMDBID: 1))
    let sources = [
      ServerMediaSource(id: "iso", container: "iso", versionLabel: "原版"),
      ServerMediaSource(id: "mkv", container: "mkv", versionLabel: "中字"),
    ]
    versionsA.remember("iso", for: file, series: series, in: sources)
    XCTAssertTrue(SeriesSkipStore(accountData: service.accountData).setMode(.manual, for: series))
    let pendingClear = service.sessionSnapshot()

    login(2)
    XCTAssertEqual(viewModel.trackSettings, TrackSettings(), "切换账号后设置应随会话自动切换，不必等重进播放页")
    viewModel.setTrackSetting(\.audio, to: .japanese)
    let b = TrackMemoryStore(profile: try XCTUnwrap(service.profileKey))
    defer {
      b.clear()
      UserDefaults.standard.removeObject(forKey: "playback.trackSettings.\(service.baseURL)|user:2")
    }
    XCTAssertEqual(b.settings.audio, .japanese)
    b.remember(.subtitle(nil), for: key)
    let versionsB = PlaybackVersionStore(profile: service.profileKey)
    defer { versionsB.clear() }
    XCTAssertEqual(versionsB.preference(for: file), .automatic)
    XCTAssertEqual(versionsB.preference(for: next, series: series, in: sources), .automatic)
    versionsB.remember("mkv", for: file, series: series, in: sources)
    XCTAssertTrue(SeriesSkipStore(accountData: service.accountData).setMode(.off, for: series))
    viewModel.clearPlaybackMemory(for: pendingClear)
    XCTAssertEqual(versionsB.preference(for: file), .remembered("mkv"))
    XCTAssertEqual(versionsB.preference(for: next, series: series, in: sources), .remembered("mkv"))
    XCTAssertEqual(try SeriesSkipStore(accountData: service.accountData).selection(for: series).mode, .off)
    XCTAssertEqual(b.memory(for: key).subtitle, .off)
    login(1)
    XCTAssertEqual(viewModel.trackSettings, TrackSettings(audio: .cantonese, subtitle: .traditional, mode: .forcedOnly))
    viewModel.clearPlaybackMemory(for: pendingClear)
    XCTAssertEqual(a.memory(for: key).subtitle, .off, "A → B → A 后旧确认已失效")
    XCTAssertEqual(versionsA.preference(for: file), .remembered("iso"))
    XCTAssertEqual(versionsA.preference(for: next, series: series, in: sources), .remembered("iso"))
    let skips = SeriesSkipStore(accountData: service.accountData)
    XCTAssertEqual(try skips.selection(for: series).mode, .manual)
    viewModel.clearPlaybackMemory(for: service.sessionSnapshot())
    XCTAssertEqual(a.memory(for: key), TrackMemory())
    XCTAssertEqual(versionsA.preference(for: file), .automatic)
    XCTAssertEqual(versionsA.preference(for: next, series: series, in: sources), .automatic)
    XCTAssertNil(try skips.selection(for: series).mode)
    XCTAssertEqual(a.settings.mode, .forcedOnly)
    XCTAssertEqual(a.settings.audio, .cantonese)
    login(2)
    defer { service.accountData.setData(nil, for: .seriesSkipMemory) }
    XCTAssertEqual(versionsB.preference(for: file), .remembered("mkv"))
    XCTAssertEqual(versionsB.preference(for: next, series: series, in: sources), .remembered("mkv"))
    XCTAssertEqual(try SeriesSkipStore(accountData: service.accountData).selection(for: series).mode, .off)
    XCTAssertEqual(b.memory(for: key).subtitle, .off)
  }

  func testAutomaticMemoryOptimizationFollowsPlaybackAvailableToCurrentSession() {
    let defaults = UserDefaults.standard
    let modeKey = MemoryOptimizationSettings.modeKey
    let playbackKey = PlaybackPreferences.inAppPlaybackKey
    let originalMode = defaults.object(forKey: modeKey)
    let originalPlayback = defaults.object(forKey: playbackKey)
    defer {
      defaults.set(originalMode, forKey: modeKey)
      defaults.set(originalPlayback, forKey: playbackKey)
    }

    let service = APIService.isolatedTestingInstance()
    service.currentUserForTesting = superUserToken()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")
    defaults.removeObject(forKey: playbackKey)
    let settings = MemoryOptimizationSettings()
    settings.mode = .automatic
    XCTAssertTrue(PlaybackPreferences.isInAppPlaybackEnabled)
    XCTAssertTrue(settings.automaticIsEnabled(using: service))
    XCTAssertTrue(settings.isEnabled(using: service))

    for version in [nil, "custom", "v3.2.6", "v3.2.6-1"] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      XCTAssertEqual(settings.isEnabled(using: service), version == nil || version == "custom")
    }
    PlaybackPreferences.setInAppPlaybackEnabled(false)
    XCTAssertTrue(settings.isEnabled(using: service))
    PlaybackPreferences.setInAppPlaybackEnabled(true)
    XCTAssertFalse(settings.isEnabled(using: service))

    settings.mode = .enabled
    XCTAssertTrue(settings.isEnabled(using: service))
    settings.mode = .automatic
    service.currentUserForTesting = nonManageToken()
    XCTAssertTrue(settings.isEnabled(using: service))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.1")
    XCTAssertTrue(settings.isEnabled(using: service))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.2")
    XCTAssertFalse(settings.isEnabled(using: service))
    PlaybackPreferences.setInAppPlaybackEnabled(false)
    XCTAssertTrue(settings.isEnabled(using: service))
    settings.mode = .disabled
    XCTAssertFalse(settings.isEnabled(using: service))
  }

  func testLoadSystemInfoUsesPublicBackendVersionForManageNonSuperuser() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "manage-token"
    service.currentUserForTesting = manageToken()
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self,
      from:
        #"{"BACKEND_VERSION":"v2.13.13","FRONTEND_VERSION":"v2.13.15","TMDB_IMAGE_DOMAIN":"image.tmdb.org"}"#
        .data(using: .utf8)!
    )

    let viewModel = SystemViewModel(apiService: service)
    await SystemInfoURLProtocol.stub.reset()

    await viewModel.loadSystemInfo()

    XCTAssertEqual(viewModel.backendVersion, "v9.9.9")
    let paths = await SystemInfoURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/system/env"))
    XCTAssertTrue(paths.contains("/api/v1/system/global"))
    XCTAssertTrue(paths.contains("/api/v1/system/global/user"))
  }

  func testLiteEnvironmentOnlyChangesPresentedVersionAndRegistry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }
    await SystemInfoURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "super-token"
    service.currentUserForTesting = superUserToken()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    let model = SystemViewModel(apiService: service)
    await SystemInfoURLProtocol.stub.setEnvironmentResponse(
      Data(#"{"success":true,"data":{"VERSION":"v3.3.10","APP_EDITION":"lite"}}"#.utf8))
    await model.loadSystemInfo()
    XCTAssertEqual(model.backendVersionText, "Lite v3.3.10")
    XCTAssertTrue(model.backendVersionStatusLine?.text.contains("Lite") == true)
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "Lite v3.4.0")
    XCTAssertEqual(service.backendEdition, .standard)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    XCTAssertNil(model.backendVersionStatusLine)
    XCTAssertEqual(model.backendVersionText, "Lite v3.4.0")
    await SystemInfoURLProtocol.stub.reset()
  }

  func testLoadSystemInfoUsesSystemEnvBackendVersionForSuperUser() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SystemInfoURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SystemInfoURLProtocol.self) }

    await SystemInfoURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://system-info-tests.local"
    service.tokenForTesting = "super-token"
    service.currentUserForTesting = superUserToken()
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self,
      from:
        #"{"BACKEND_VERSION":"v2.13.13","FRONTEND_VERSION":"v2.13.15","TMDB_IMAGE_DOMAIN":"image.tmdb.org"}"#
        .data(using: .utf8)!
    )

    let viewModel = SystemViewModel(apiService: service)
    await SystemInfoURLProtocol.stub.reset()

    await viewModel.loadSystemInfo()

    XCTAssertEqual(viewModel.backendVersion, "v2.13.14")
    let paths = await SystemInfoURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/system/env"))
  }

  private func nonManageToken() -> Token {
    Token(
      access_token: "limited-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": true,
        "search": false,
        "subscribe": false,
        "manage": false,
      ],
      user_name: "limited",
      avatar: nil
    )
  }

  private func manageToken() -> Token {
    Token(
      access_token: "manage-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": true,
      ],
      user_name: "manager",
      avatar: nil
    )
  }

  private func superUserToken() -> Token {
    Token(
      access_token: "super-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: [
        "discovery": true,
        "search": true,
        "subscribe": true,
        "manage": true,
      ],
      user_name: "admin",
      avatar: nil
    )
  }
}
