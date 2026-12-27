import XCTest

@testable import MoviePilot_TV

@MainActor
extension SystemSessionBehaviorTests {
  func testSkipMissingProfileRecoveryInvalidatesOldPlaybackScope() {
    let manager = APIService.isolatedManager()
    let user = sessionToken(userId: 98, accessToken: "profile-test", userName: "viewer")
    let base = "https://skip-profile.local"
    manager.replaceSession(baseURL: base, token: user.access_token, currentUser: nil,
      username: nil, password: nil, persist: false)
    let previous = PlaybackScope(apiService: manager.current)
    XCTAssertNil(manager.current.accountData.preferencePartitionID)
    XCTAssertEqual(PlaybackSkipKind.intro.mode(in: manager.current.accountData), .manual)
    manager.replaceSession(baseURL: base, token: user.access_token, currentUser: user,
      username: nil, password: nil, persist: false, source: .probe)
    XCTAssertFalse(previous.isActive)
    XCTAssertNotNil(manager.current.accountData.preferencePartitionID)
  }

  func testSkipSettingsAreIndependentAcrossAccountsAndUnknownValuesUseManual() {
    let service = APIService.isolatedTestingInstance()
    let base = "https://\(UUID().uuidString).local"
    let one = sessionToken(userId: 1, accessToken: "first", userName: "user")
    let two = sessionToken(userId: 2, accessToken: "second", userName: "user")
    service.replaceSessionForTesting(baseURL: base, token: one.access_token, currentUser: one)
    let model = SystemViewModel(apiService: service)
    defer {
      service.accountData.setString(nil, for: .skipIntro)
      service.accountData.setString(nil, for: .playNextAtCredits)
    }
    XCTAssertEqual(PlaybackSkipMode.allCases, [.off, .manual, .afterFirst])
    XCTAssertEqual(model.skipMode(.intro), .afterFirst)
    XCTAssertEqual(model.skipMode(.credits), .manual)
    XCTAssertTrue(model.setSkipMode(.manual, for: .intro))
    XCTAssertTrue(model.setSkipMode(.off, for: .credits))
    service.replaceSessionForTesting(baseURL: base, token: two.access_token, currentUser: two)
    model.reloadPlaybackSettings()
    XCTAssertEqual(model.skipMode(.intro), .afterFirst)
    XCTAssertEqual(model.skipMode(.credits), .manual)
    service.replaceSessionForTesting(baseURL: base, token: one.access_token, currentUser: one)
    model.reloadPlaybackSettings()
    XCTAssertEqual(model.skipMode(.intro), .manual)
    XCTAssertEqual(model.skipMode(.credits), .off)
    XCTAssertTrue(model.setSkipMode(.afterFirst, for: .credits))
    XCTAssertEqual(model.skipMode(.credits), .afterFirst)
    service.accountData.setString("automatic", for: .skipIntro)
    service.accountData.setString("automatic", for: .playNextAtCredits)
    XCTAssertEqual(model.skipMode(.intro), .afterFirst)
    XCTAssertEqual(model.skipMode(.credits), .manual)
    XCTAssertTrue(model.setSkipMode(.off, for: .credits))
    service.accountData.setString("future", for: .skipIntro)
    XCTAssertEqual(model.skipMode(.intro), .manual)
    XCTAssertEqual(model.skipMode(.credits), .off)
  }

  func testDefaultTextStyleKeepsTheLastSelectedSystemProfile() throws {
    let service = APIService.isolatedTestingInstance()
    let account = sessionToken(userId: 61, accessToken: "style-test", userName: "style-test")
    service.replaceSessionForTesting(
      baseURL: "https://subtitle-style.local", token: account.access_token, currentUser: account)
    let profile = try XCTUnwrap(service.profileKey)
    let store = TrackMemoryStore(profile: profile)
    let key = "playback.trackSettings.\(profile)"
    let original = UserDefaults.standard.data(forKey: key)
    defer { UserDefaults.standard.set(original, forKey: key) }
    store.settings = .init(audio: .french)
    let model = SystemViewModel(apiService: service)
    model.selectDefaultTextStyle(.system("large"))
    XCTAssertEqual(store.settings.defaultTextStyle, .system("large"))
    store.settings.defaultTextStyle = .system("classic")
    model.selectDefaultTextStyle(.embedded)
    XCTAssertEqual(
      store.settings.subtitleStyle, .init(prefersEmbedded: true, profileID: "classic", hasChosenSystemStyle: true))
    XCTAssertEqual(model.trackSettings.defaultTextStyle, .embedded)
    XCTAssertEqual(store.settings.audio, .french)
    store.settings.defaultTextStyle = .system(nil)
    model.reloadPlaybackSettings()
    XCTAssertEqual(model.trackSettings.defaultTextStyle, .system(nil))
  }

  func testAccountPreferencesUseStableBackendUserIDInsteadOfUsername() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let accountA = sessionToken(userId: 41, accessToken: "a-1", userName: "old-name")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: accountA.access_token,
      currentUser: accountA
    )
    let accountAKey = "defaultSearchSites_\(service.profileKey!)"
    let oldAccountAValue = UserDefaults.standard.array(forKey: accountAKey)
    let accountBKey = "defaultSearchSites_https://account.local|user:42"
    let oldAccountBValue = UserDefaults.standard.array(forKey: accountBKey)
    defer {
      restoreUserDefaultsArray(oldAccountAValue, forKey: accountAKey)
      restoreUserDefaultsArray(oldAccountBValue, forKey: accountBKey)
    }
    SystemViewModel(apiService: service).defaultSearchSites = [3, 7]

    let renamedAccountA = sessionToken(userId: 41, accessToken: "a-2", userName: "new-name")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: renamedAccountA.access_token,
      currentUser: renamedAccountA
    )
    XCTAssertEqual(SystemViewModel(apiService: service).defaultSearchSites, [3, 7])

    let accountB = sessionToken(userId: 42, accessToken: "b-1", userName: "old-name")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: accountB.access_token,
      currentUser: accountB
    )
    XCTAssertTrue(SystemViewModel(apiService: service).defaultSearchSites.isEmpty)
  }

  func testAccountPreferencesMigrateFromLegacyUsernameKey() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let account = sessionToken(userId: 41, accessToken: "a-1", userName: "old-name")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: account.access_token,
      currentUser: account
    )
    let legacyKey = "defaultSearchSites_https://account.local_old-name"
    let stableKey = "defaultSearchSites_\(service.profileKey!)"
    let oldLegacyValue = UserDefaults.standard.array(forKey: legacyKey)
    let oldStableValue = UserDefaults.standard.array(forKey: stableKey)
    defer {
      restoreUserDefaultsArray(oldLegacyValue, forKey: legacyKey)
      restoreUserDefaultsArray(oldStableValue, forKey: stableKey)
    }
    UserDefaults.standard.set([3, 7], forKey: legacyKey)
    UserDefaults.standard.removeObject(forKey: stableKey)

    XCTAssertEqual(SystemViewModel(apiService: service).defaultSearchSites, [3, 7])
    XCTAssertEqual(UserDefaults.standard.array(forKey: stableKey) as? [Int], [3, 7])
    XCTAssertNil(UserDefaults.standard.object(forKey: legacyKey))
  }

  func testHomeMediaServerPreferenceMigratesIntoCurrentProfile() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let account = sessionToken(userId: 41, accessToken: "a-1", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: account.access_token,
      currentUser: account
    )
    let legacyKey = "home.latestMedia.selectedServer.v1"
    let stableKey = "home.latestMedia.selectedServer.v2_\(service.profileKey!)"
    let oldLegacyValue = UserDefaults.standard.string(forKey: legacyKey)
    let oldStableValue = UserDefaults.standard.string(forKey: stableKey)
    defer {
      restoreUserDefaultsString(oldLegacyValue, forKey: legacyKey)
      restoreUserDefaultsString(oldStableValue, forKey: stableKey)
    }
    UserDefaults.standard.set("Emby-A", forKey: legacyKey)
    UserDefaults.standard.removeObject(forKey: stableKey)

    XCTAssertEqual(HomeViewModel(apiService: service).selectedLatestMediaServer, "Emby-A")
    XCTAssertEqual(UserDefaults.standard.string(forKey: stableKey), "Emby-A")
    XCTAssertNil(UserDefaults.standard.object(forKey: legacyKey))
  }

  func testSystemViewModelSiteLoadSuccessEmptyDoesNotTurnDefaultIntoAllSites() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SiteListURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SiteListURLProtocol.self) }

    SiteListURLProtocol.reset()
    let snapshot = APIServicePersistenceSnapshot.capture()
    defer { snapshot.restore() }
    let service = APIService.isolatedTestingInstance()
    let account = sessionToken(userId: 11, accessToken: "site-user", userName: "site-user")
    service.replaceSessionForTesting(
      baseURL: "http://site-load-state.local",
      token: account.access_token,
      currentUser: account
    )
    let preferenceKey = "defaultSearchSites_\(service.profileKey!)"
    let oldValue = UserDefaults.standard.array(forKey: preferenceKey)
    defer { restoreUserDefaultsArray(oldValue, forKey: preferenceKey) }

    let viewModel = SystemViewModel(apiService: service)
    viewModel.defaultSearchSites = [1]
    XCTAssertEqual(viewModel.defaultSearchSites, [1])

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.4")
    SiteListURLProtocol.sitesJSON = "[]"
    await viewModel.loadSites()

    XCTAssertTrue(viewModel.availableSites.isEmpty)
    XCTAssertEqual(viewModel.defaultSearchSites, [1])
    XCTAssertTrue(viewModel.needsSiteSelection([1]))
    XCTAssertNil(viewModel.siteLoadError)
  }

  func testSystemViewModelSiteLoadFailureKeepsSelectionAndReportsError() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SiteListURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SiteListURLProtocol.self) }

    SiteListURLProtocol.reset()
    let snapshot = APIServicePersistenceSnapshot.capture()
    defer { snapshot.restore() }
    let service = APIService.isolatedTestingInstance()
    let account = sessionToken(userId: 11, accessToken: "site-user", userName: "site-user")
    service.replaceSessionForTesting(
      baseURL: "http://site-load-state.local",
      token: account.access_token,
      currentUser: account
    )
    let preferenceKey = "defaultSearchSites_\(service.profileKey!)"
    let oldValue = UserDefaults.standard.array(forKey: preferenceKey)
    defer { restoreUserDefaultsArray(oldValue, forKey: preferenceKey) }

    SiteListURLProtocol.sitesJSON =
      #"[{"id":1,"name":"站点A","domain":null,"url":null,"downloader":null,"is_active":true}]"#
    let viewModel = SystemViewModel(apiService: service)
    await viewModel.loadSites()
    XCTAssertEqual(viewModel.availableSites.map(\.id), [1])
    viewModel.defaultSearchSites = [1]

    SiteListURLProtocol.loadError = URLError(.notConnectedToInternet)
    await viewModel.loadSites()

    XCTAssertEqual(viewModel.availableSites.map(\.id), [1])
    XCTAssertEqual(viewModel.defaultSearchSites, [1])
    XCTAssertEqual(viewModel.siteLoadError, "网络连接不可用，请检查网络")
  }

  func testSystemViewModelPreferenceWriteBeforeSiteLoadKeepsSelection() {
    let snapshot = APIServicePersistenceSnapshot.capture()
    defer { snapshot.restore() }
    let service = APIService.isolatedTestingInstance()
    let account = sessionToken(userId: 11, accessToken: "site-user", userName: "site-user")
    service.replaceSessionForTesting(
      baseURL: "http://site-load-state.local",
      token: account.access_token,
      currentUser: account
    )
    let preferenceKey = "defaultSearchSites_\(service.profileKey!)"
    let oldValue = UserDefaults.standard.array(forKey: preferenceKey)
    defer { restoreUserDefaultsArray(oldValue, forKey: preferenceKey) }

    let viewModel = SystemViewModel(apiService: service)
    viewModel.defaultSearchSites = [1, 999]

    XCTAssertEqual(viewModel.defaultSearchSites, [1, 999])
  }

  func testSubtitleSearchSitesStaySeparateFromResourceSearchSites() {
    let snapshot = APIServicePersistenceSnapshot.capture()
    defer { snapshot.restore() }
    let service = APIService.isolatedTestingInstance()
    let account = sessionToken(userId: 11, accessToken: "site-user", userName: "site-user")
    service.replaceSessionForTesting(
      baseURL: "http://site-load-state.local",
      token: account.access_token,
      currentUser: account
    )
    let resourceKey = "defaultSearchSites_\(service.profileKey!)"
    let subtitleKey = "defaultSubtitleSearchSites_\(service.profileKey!)"
    let oldResource = UserDefaults.standard.array(forKey: resourceKey)
    let oldSubtitle = UserDefaults.standard.array(forKey: subtitleKey)
    defer {
      restoreUserDefaultsArray(oldResource, forKey: resourceKey)
      restoreUserDefaultsArray(oldSubtitle, forKey: subtitleKey)
    }

    let viewModel = SystemViewModel(apiService: service)
    viewModel.defaultSearchSites = [1, 2]
    viewModel.defaultSubtitleSearchSites = [4]
    XCTAssertEqual(viewModel.defaultSearchSites, [1, 2])
    XCTAssertEqual(viewModel.defaultSubtitleSearchSites, [4])

    viewModel.defaultSearchSites = []
    XCTAssertTrue(viewModel.defaultSearchSites.isEmpty)
    XCTAssertEqual(viewModel.defaultSubtitleSearchSites, [4])
    XCTAssertEqual(SystemViewModel.currentDefaultSubtitleSearchSites(apiService: service), [4])
  }

  func testSiteFilterViewModelSiteLoadSuccessEmptyDoesNotTurnSelectionIntoAllSites() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SiteListURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SiteListURLProtocol.self) }

    SiteListURLProtocol.reset()
    let snapshot = APIServicePersistenceSnapshot.capture()
    defer { snapshot.restore() }
    let service = APIService.isolatedTestingInstance()
    let account = sessionToken(userId: 11, accessToken: "site-user", userName: "site-user")
    service.replaceSessionForTesting(
      baseURL: "http://site-load-state.local",
      token: account.access_token,
      currentUser: account
    )

    let viewModel = SiteFilterViewModel(apiService: service)
    viewModel.selectedSites = [1]
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.4")
    SiteListURLProtocol.sitesJSON = "[]"
    await viewModel.loadSites()

    XCTAssertTrue(viewModel.availableSites.isEmpty)
    XCTAssertEqual(viewModel.selectedSites, [1])
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .needsSelection)
  }
}

private final class SiteListURLProtocol: URLProtocol {
  nonisolated(unsafe) static var sitesJSON: String = "[]"
  nonisolated(unsafe) static var loadError: Error?

  static func reset() {
    sitesJSON = "[]"
    loadError = nil
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "site-load-state.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    if let loadError = Self.loadError {
      client?.urlProtocol(self, didFailWithError: loadError)
      return
    }
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Self.sitesJSON.data(using: .utf8)!)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
