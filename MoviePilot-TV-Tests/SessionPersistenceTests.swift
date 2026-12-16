import XCTest

@testable import MoviePilot_TV

@MainActor
extension SystemSessionBehaviorTests {
  func testStoredSessionRevisionMismatchFailsClosed() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }
    UserDefaults.standard.set(
      Data(#"{"revision":7,"storage":"userDefaults"}"#.utf8),
      forKey: "sessionMarker.v2"
    )
    UserDefaults.standard.set(
      #"{"revision":6,"baseURL":"https://stale.local","token":"stale-token","currentUser":null,"username":"stale","password":"stale","imageNamespace":"stale"}"#,
      forKey: "sessionRecord.v2"
    )

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.token)
    XCTAssertNil(restoredService.currentUser)
    XCTAssertNil(restoredService.profileKey)
  }

  func testStoredSessionTombstoneBlocksLegacyCredentialResurrection() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }
    UserDefaults.standard.set(
      Data(#"{"revision":9,"storage":"tombstone"}"#.utf8),
      forKey: "sessionMarker.v2"
    )
    UserDefaults.standard.set("legacy-token", forKey: "accessToken")
    persistStoredCurrentUserJSON(
      #"{"access_token":"legacy-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true},"user_id":99,"user_name":"legacy","avatar":null}"#
    )

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.token)
    XCTAssertNil(restoredService.currentUser)
    XCTAssertNil(restoredService.profileKey)
  }

  func testCorruptStoredSessionMarkerBlocksLegacyCredentialResurrection() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }
    UserDefaults.standard.set(Data("not-json".utf8), forKey: "sessionMarker.v2")
    UserDefaults.standard.set("legacy-token", forKey: "accessToken")
    persistStoredCurrentUserJSON(
      #"{"access_token":"legacy-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true},"user_id":99,"user_name":"legacy","avatar":null}"#
    )

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.token)
    XCTAssertNil(restoredService.currentUser)
    XCTAssertNil(restoredService.profileKey)
  }

  func testLegacySessionMigrationClearsLegacyCredentialsAndCannotResurrect() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.removeObject(forKey: "sessionMarker.v2")
    UserDefaults.standard.removeObject(forKey: "sessionRecord.v2")
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "sessionRecord.v2")
    _ = KeychainHelper.shared.save(
      "legacy-token", service: "MoviePilot-TV", account: "accessToken")
    UserDefaults.standard.set("legacy-token", forKey: "accessToken")
    persistStoredCurrentUserJSON(
      #"{"access_token":"legacy-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true},"user_id":99,"user_name":"legacy","avatar":null}"#
    )
    _ = KeychainHelper.shared.save(
      "legacy-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save(
      "legacy-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("legacy-user", forKey: "username")
    UserDefaults.standard.set("legacy-password", forKey: "password")
    UserDefaults.standard.set("https://legacy-server.local/mp", forKey: "serverURL")

    let migratedService = APIService.testingInstance()

    XCTAssertEqual(migratedService.baseURL, "https://legacy-server.local/mp")
    XCTAssertEqual(migratedService.token, "legacy-token")
    XCTAssertNotNil(UserDefaults.standard.data(forKey: "sessionMarker.v2"))
    for account in ["accessToken", "currentUser", "username", "password"] {
      XCTAssertNil(effectiveCredential(account: account))
    }

    UserDefaults.standard.removeObject(forKey: "sessionMarker.v2")
    let restoredAfterMarkerLoss = APIService.testingInstance()

    XCTAssertNil(restoredAfterMarkerLoss.token)
    XCTAssertNil(restoredAfterMarkerLoss.currentUser)
  }

  func testLegacyTokenWithoutStoredServerURLRequiresPrefilledReauthentication() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.removeObject(forKey: "sessionMarker.v2")
    UserDefaults.standard.removeObject(forKey: "sessionRecord.v2")
    UserDefaults.standard.removeObject(forKey: "serverURL")
    UserDefaults.standard.removeObject(forKey: "loginDraft.v1")
    UserDefaults.standard.removeObject(forKey: "loginDraftMarker.v1")
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "sessionRecord.v2")
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "loginDraft.v1")
    _ = KeychainHelper.shared.save(
      "legacy-token", service: "MoviePilot-TV", account: "accessToken")
    _ = KeychainHelper.shared.save(
      "legacy-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save(
      "legacy-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("legacy-token", forKey: "accessToken")
    UserDefaults.standard.set("legacy-user", forKey: "username")
    UserDefaults.standard.set("legacy-password", forKey: "password")

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.token)
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.serverURL, "")
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.username, "legacy-user")
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.password, "legacy-password")
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.reason, .missingServerURL)
  }

  func testLegacyPlaintextLoginDraftMigratesToKeychain() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.set(
      Data(#"{"revision":12,"storage":"tombstone"}"#.utf8),
      forKey: "sessionMarker.v2"
    )
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "loginDraft.v1")
    UserDefaults.standard.set(
      Data(#"{"revision":3,"storage":"userDefaults"}"#.utf8),
      forKey: "loginDraftMarker.v1"
    )
    UserDefaults.standard.set(
      #"{"serverURL":"https:\/\/fallback.local","username":"fallback-user","password":"fallback-password","reason":"credentialsRejected"}"#,
      forKey: "loginDraft.v1"
    )

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.token)
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.serverURL, "https://fallback.local")
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.username, "fallback-user")
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.password, "fallback-password")
    XCTAssertEqual(restoredService.sessionManager.loginDraft?.reason, .credentialsRejected)
    XCTAssertNil(UserDefaults.standard.object(forKey: "loginDraft.v1"))
    XCTAssertEqual(APIService.testingInstance().sessionManager.loginDraft, restoredService.sessionManager.loginDraft)
  }

  func testLoginDraftTombstoneBlocksStalePasswordCopies() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.set(
      Data(#"{"revision":8,"storage":"tombstone"}"#.utf8),
      forKey: "loginDraftMarker.v1"
    )
    let staleDraft =
      #"{"serverURL":"https:\/\/stale.local","username":"stale-user","password":"stale-password","reason":"credentialsRejected"}"#
    _ = KeychainHelper.shared.save(
      staleDraft,
      service: "MoviePilot-TV",
      account: "loginDraft.v1"
    )
    UserDefaults.standard.set(staleDraft, forKey: "loginDraft.v1")

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.sessionManager.loginDraft)
  }

  func testIsolatedTestingInstanceDoesNotLoadLeftoverLoginDraft() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.set(
      Data(#"{"revision":12,"storage":"tombstone"}"#.utf8),
      forKey: "sessionMarker.v2"
    )
    UserDefaults.standard.set(
      Data(#"{"revision":3,"storage":"userDefaults"}"#.utf8),
      forKey: "loginDraftMarker.v1"
    )
    let leftoverDraft =
      #"{"serverURL":"https:\/\/leftover.local","username":"leftover-user","password":"leftover-password","reason":"credentialsRejected"}"#
    UserDefaults.standard.set(leftoverDraft, forKey: "loginDraft.v1")

    let isolated = APIService.isolatedTestingInstance()
    XCTAssertNil(isolated.sessionManager.loginDraft)

    isolated.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: "token",
      currentUser: sessionToken(userId: 1, accessToken: "token", userName: "test-user")
    )
    XCTAssertNil(isolated.sessionManager.loginDraft)
    XCTAssertEqual(UserDefaults.standard.string(forKey: "loginDraft.v1"), leftoverDraft)
  }

  func testIsolatedTestingSessionDoesNotPersistFixtureServerURL() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.set("https://user-server.local/mp", forKey: "serverURL")
    let isolated = APIService.isolatedTestingInstance()
    isolated.replaceSessionForTesting(
      baseURL: "http://shelf.local/mp", token: nil, currentUser: nil)

    XCTAssertEqual(isolated.baseURL, "http://shelf.local/mp")
    XCTAssertEqual(
      UserDefaults.standard.string(forKey: "serverURL"), "https://user-server.local/mp")
    isolated.setStoredCredentialsForTesting(username: "test-user", password: "test-password")
    XCTAssertEqual(
      UserDefaults.standard.string(forKey: "serverURL"), "https://user-server.local/mp")

    UserDefaults.standard.removeObject(forKey: "serverURL")
    isolated.replaceSessionForTesting(
      baseURL: "http://shelf.local/mp", token: nil, currentUser: nil)
    XCTAssertNil(UserDefaults.standard.string(forKey: "serverURL"))
    isolated.setStoredCredentialsForTesting(username: nil, password: nil)
    XCTAssertNil(UserDefaults.standard.string(forKey: "serverURL"))
  }

  func testReplaceSessionForTestingClearsInMemoryLoginDraftLoadedFromDefaults() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.set(
      Data(#"{"revision":12,"storage":"tombstone"}"#.utf8),
      forKey: "sessionMarker.v2"
    )
    UserDefaults.standard.set(
      Data(#"{"revision":3,"storage":"userDefaults"}"#.utf8),
      forKey: "loginDraftMarker.v1"
    )
    UserDefaults.standard.set(
      #"{"serverURL":"https:\/\/leftover.local","username":"leftover-user","password":"leftover-password","reason":"credentialsRejected"}"#,
      forKey: "loginDraft.v1"
    )

    let service = APIService.testingInstance()
    XCTAssertEqual(service.sessionManager.loginDraft?.username, "leftover-user")

    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: "token",
      currentUser: sessionToken(userId: 1, accessToken: "token", userName: "test-user")
    )
    XCTAssertNil(service.sessionManager.loginDraft)
  }

  func testLegacyCredentialsWithoutTokenAreClearedInsteadOfReloggedIn() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    UserDefaults.standard.removeObject(forKey: "sessionMarker.v2")
    UserDefaults.standard.removeObject(forKey: "sessionRecord.v2")
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "sessionRecord.v2")
    clearCredential(account: "accessToken")
    clearCredential(account: "currentUser")
    _ = KeychainHelper.shared.save("orphan-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save("orphan-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("orphan-user", forKey: "username")
    UserDefaults.standard.set("orphan-password", forKey: "password")

    let restoredService = APIService.testingInstance()

    XCTAssertNil(restoredService.token)
    XCTAssertNil(restoredService.currentUser)
    XCTAssertNil(effectiveCredential(account: "username"))
    XCTAssertNil(effectiveCredential(account: "password"))
  }

  func testSuccessfulLoginRestoresCompleteUnifiedSessionRecord() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }
    let service = APIService.testingInstance()

    _ = try await service.sessionManager.login(
      username: "test-user",
      password: "test-password",
      serverURL: "https://session-refresh-tests.local"
    )
    let restoredService = APIService.testingInstance()

    XCTAssertEqual(restoredService.baseURL, "https://session-refresh-tests.local")
    XCTAssertEqual(restoredService.token, "fresh-token")
    XCTAssertEqual(restoredService.currentUser?.access_token, "fresh-token")
    XCTAssertEqual(restoredService.currentUser?.user_id, 1)
    XCTAssertEqual(restoredService.currentUser?.user_name, "test-user")
    XCTAssertEqual(restoredService.profileKey, "https://session-refresh-tests.local|user:1")
  }

  func testTokenOnlySessionFallsBackToPersistedSnapshotForProfilePreferences() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    clearCredential(account: "currentUser")
    persistStoredCurrentUserJSON(
      #"{"access_token":"snapshot-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true},"user_id":99,"user_name":"snapshot-user","avatar":null}"#
    )
    sharedService.replaceSessionForTesting(
      baseURL: "https://token-only.local",
      token: "snapshot-token",
      currentUser: nil
    )

    XCTAssertNil(sharedService.currentUser)
    XCTAssertEqual(sharedService.profileKey, "https://token-only.local|user:99")

    let preferenceKey = "defaultSearchSites_https://token-only.local|user:99"
    let oldValue = UserDefaults.standard.array(forKey: preferenceKey)
    defer { restoreUserDefaultsArray(oldValue, forKey: preferenceKey) }
    let viewModel = SystemViewModel()
    viewModel.defaultSearchSites = [3, 7]
    XCTAssertEqual(UserDefaults.standard.array(forKey: preferenceKey) as? [Int], [3, 7])
    XCTAssertEqual(SystemViewModel().defaultSearchSites, [3, 7])
  }

  func testTokenOnlySessionRejectsSnapshotWithMismatchedToken() {
    let sharedService = APIService.shared
    let snapshot = SystemSessionServiceSnapshot.capture(service: sharedService)
    defer { snapshot.restore(to: sharedService) }

    clearCredential(account: "currentUser")
    persistStoredCurrentUserJSON(
      #"{"access_token":"other-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true},"user_id":98,"user_name":"other-user","avatar":null}"#
    )
    sharedService.replaceSessionForTesting(
      baseURL: "https://token-only.local",
      token: "current-token",
      currentUser: nil
    )

    XCTAssertNil(sharedService.currentUser)
    XCTAssertNil(sharedService.profileKey)
  }
}
