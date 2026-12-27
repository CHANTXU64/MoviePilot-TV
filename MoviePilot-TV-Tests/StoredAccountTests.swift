import Combine
import XCTest

@testable import MoviePilot_TV

private final class AccountUpgradeDefaults: UserDefaults {
  var interruptIndexWrite = false
  var refuseConsentRemoval = false
  var refusedKey: String?

  override func removeObject(forKey defaultName: String) {
    if refuseConsentRemoval && defaultName.hasPrefix(SessionStore.consentPrefix) { return }
    super.removeObject(forKey: defaultName)
  }

  override func set(_ value: Any?, forKey defaultName: String) {
    if interruptIndexWrite && defaultName == SessionStore.indexKey || refusedKey == defaultName { return }
    super.set(value, forKey: defaultName)
  }
}

@MainActor
final class StoredAccountTests: XCTestCase {
  private let server = "https://accounts.local/mp"
  private let first = String(repeating: "a", count: 32)
  private let second = String(repeating: "b", count: 32)
  private let keychain = TestKeychain()
  private lazy var defaults: AccountUpgradeDefaults = {
    let suite = "StoredAccountTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return AccountUpgradeDefaults(suiteName: suite)!
  }()

  private func launch(multiple: Bool = false) -> SessionManager {
    SessionManager(store: SessionStore(defaults: defaults, keychain: keychain), retainsAccounts: multiple)
  }

  private func user(_ id: Int, token: String, avatar: String? = nil) -> Token {
    Token(
      access_token: token, token_type: "bearer", super_user: FlexibleBool(true),
      permissions: ["search": true], user_id: id, user_name: "name-\(id)", avatar: avatar)
  }

  private func install(
    _ manager: SessionManager, id: Int = 1, token: String = "original-token",
    owner: OwnerEvidence, source: SessionManager.SessionUpdate = .login, avatar: String? = nil
  ) {
    manager.replaceSession(
      baseURL: server, token: token, currentUser: user(id, token: token, avatar: avatar),
      username: "login-\(id)", password: "private-password-\(id)", persist: true, verifiedPermissions: true,
      source: source, check: AccountCheck(owner: owner, settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
  }

  private func allow(_ manager: SessionManager) throws {
    let request = try XCTUnwrap(manager.pendingPlaintextConsent)
    manager.respondToPlaintextConsent(request, allow: true)
    XCTAssertEqual(manager.storageLocation, .userDefaults)
    XCTAssertNil(manager.pendingPlaintextConsent)
  }

  func testIndexSeparatesSlotsAndChecksIdentityEvenForEqualRevisions() throws {
    keychain.canWrite = true
    let manager = launch(multiple: true)
    install(manager, owner: .owner(first))
    let a = try XCTUnwrap(manager.recordID)
    install(manager, id: 2, token: "second-token", owner: .owner(second))
    let b = try XCTUnwrap(manager.recordID)
    XCTAssertNotEqual(a, b)
    XCTAssertEqual(manager.store.index.accounts.map(\.id), [a, b])
    XCTAssertEqual(manager.store.restoreAccount(a)?.state.token, "original-token")
    XCTAssertEqual(manager.store.restoreAccount(b)?.password, "private-password-2")
    XCTAssertEqual(launch(multiple: true).session.token, "second-token")
    keychain.items[SessionStore.recordKey(a)] = keychain.items[SessionStore.recordKey(b)]
    XCTAssertNil(manager.store.restoreAccount(a))
    XCTAssertEqual(manager.store.index.account(a)?.cleanupIdentity?.owner, .verified(first))
    XCTAssertEqual(manager.store.restoreAccount(b)?.state.token, "second-token")
    install(manager, token: "new-token", owner: .owner(second))
    XCTAssertEqual(manager.store.index.accounts.map(\.id), [a, b])
    XCTAssertEqual(manager.store.index.lastUsedID, a)
    XCTAssertEqual(manager.store.restoreAccount(a)?.state.token, "new-token")
    let data = try XCTUnwrap(defaults.data(forKey: SessionStore.indexKey))
    let json = String(decoding: data, as: UTF8.self)
    XCTAssertFalse(json.contains("private-password"))
    XCTAssertFalse(json.contains("new-token"))
    XCTAssertFalse(json.contains("second-token"))
  }

  func testMissingCorruptOrStaleMarkersNeverUnlockAnOtherwiseValidRecord() throws {
    keychain.canWrite = true
    let manager = launch(multiple: true)
    install(manager, owner: .owner(first))
    let id = try XCTUnwrap(manager.recordID)
    let key = SessionStore.markerKey(id)
    let original = try XCTUnwrap(defaults.data(forKey: key))
    for invalid in [nil, Data("invalid".utf8), Data(#"{"revision":42,"storage":"keychain"}"#.utf8)] {
      defaults.set(invalid, forKey: key)
      let restarted = launch(multiple: true)
      XCTAssertNil(restarted.session.token)
      XCTAssertEqual(restarted.store.index.account(id)?.lastOwner, .verified(first))
    }
    defaults.set(original, forKey: key)
    XCTAssertEqual(launch(multiple: true).session.token, "original-token")
  }

  func testSignInReasonRejectsMatchingCredentialsEvenWithStaleRestoreTarget() throws {
    keychain.canWrite = true
    let manager = launch(multiple: true)
    install(manager, owner: .owner(first))
    let id = try XCTUnwrap(manager.recordID)
    var index = manager.store.index
    XCTAssertEqual(index.restoreID, id)
    for reason in [StoredAccount.SignInReason.signedOut, .expired, .notSaved, .mfaUnsupported] {
      index.accounts[0].reason = reason
      XCTAssertTrue(manager.store.saveIndex(index))
      let restarted = launch(multiple: true)
      XCTAssertNil(restarted.session.token)
      XCTAssertNil(restarted.store.savedStorage(for: id))
      XCTAssertNil(restarted.store.restoreAccount(id, switching: true))
    }
  }

  func testRetainedSignedOutRowHasCleanupIdentityButNoRestorableCredentialsOrDraft() throws {
    keychain.canWrite = true
    let manager = launch(multiple: true)
    install(manager, owner: .owner(first))
    let id = try XCTUnwrap(manager.recordID)
    let namespace = manager.session.imageNamespace
    manager.store.saveLoginDraft(LoginDraft(
      serverURL: server, username: "old", password: "old-password", reason: .credentialsRejected))
    keychain.canDelete = false
    manager.requireReauthentication(reason: .mfaUnsupported)
    let restarted = launch(multiple: true)
    XCTAssertNil(restarted.session.token)
    XCTAssertNil(restarted.loginDraft)
    XCTAssertNil(restarted.store.restoreAccount(id))
    XCTAssertNotNil(keychain.items[SessionStore.recordKey(id)])
    let row = try XCTUnwrap(restarted.store.index.account(id))
    XCTAssertEqual(row.lastOwner, .verified(first))
    XCTAssertEqual(row.imageNamespace, namespace)
    XCTAssertEqual(row.reason, .mfaUnsupported)
    XCTAssertNil(restarted.store.index.restoreID)
    install(restarted, owner: .unavailable)
    XCTAssertNil(restarted.session.account)
    XCTAssertNil(restarted.session.ownership.migrationSource)
    XCTAssertEqual(restarted.store.index.account(id)?.lastOwner, .verified(first))
    XCTAssertEqual(restarted.store.index.account(id)?.imageNamespace, namespace)
  }

  func testSingleAccountUpgradeDoesNotCollectHistoricalRowsOrRescanLegacyFields() throws {
    keychain.canWrite = true
    let manager = launch()
    install(manager, owner: .owner(first))
    let a = try XCTUnwrap(manager.recordID)
    install(manager, id: 2, owner: .owner(second))
    XCTAssertEqual(manager.store.index.accounts.count, 1)
    XCTAssertNil(manager.store.restoreAccount(a))
    XCTAssertNil(keychain.items[SessionStore.recordKey(a)])
    manager.logout()
    XCTAssertTrue(manager.store.index.accounts.isEmpty)
    defaults.removeObject(forKey: "sessionMarker.v2")
    defaults.set("legacy-token", forKey: "accessToken")
    XCTAssertNil(launch().session.token)
    defaults.set(Data("invalid".utf8), forKey: SessionStore.indexKey)
    XCTAssertNil(launch().session.token)
  }

  func testUnverifiedOwnerCanConsentAndRecoverButCannotShareConsentWithANewLogin() throws {
    let manager = launch()
    install(manager, owner: .malformed)
    try allow(manager)
    let restored = launch()
    XCTAssertEqual(restored.session.token, "original-token")
    XCTAssertEqual(restored.plaintextPermission, .account)
    XCTAssertNil(restored.pendingPlaintextConsent)
    install(restored, owner: .unavailable, source: .probe)
    XCTAssertNil(restored.pendingPlaintextConsent)
    install(restored, owner: .owner(first), source: .probe)
    XCTAssertEqual(restored.plaintextPermission, .account)
    restored.logout()
    install(restored, owner: .owner(first))
    XCTAssertEqual(restored.storageLocation, .userDefaults)
    install(restored, owner: .unavailable)
    XCTAssertNotNil(restored.pendingPlaintextConsent)
    XCTAssertNil(launch().session.token)
    try allow(restored)
    restored.logout()
    install(restored, owner: .malformed)
    XCTAssertNotNil(restored.pendingPlaintextConsent)
  }

  func testOwnerReplacementRevokesOldConsentEvenAfterMalformedProbe() throws {
    let manager = launch()
    install(manager, owner: .owner(first))
    try allow(manager)
    let key = SessionStore.recordKey(manager.recordID)
    install(manager, owner: .malformed, source: .probe)
    XCTAssertEqual(manager.storageLocation, .userDefaults)
    install(manager, owner: .owner(second), source: .probe)
    XCTAssertNotNil(manager.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: key))
    XCTAssertNil(launch().session.token)
    install(manager, owner: .owner(first))
    XCTAssertNotNil(manager.pendingPlaintextConsent)
  }

  func testConsentFollowsNormalRenewalAndOnlySavesLatestCredentials() throws {
    let manager = launch()
    install(manager, owner: .owner(first))
    let request = try XCTUnwrap(manager.pendingPlaintextConsent)
    install(manager, token: "fresh", owner: .unavailable, source: .renewal)
    XCTAssertEqual(manager.pendingPlaintextConsent, request)
    try allow(manager)
    XCTAssertEqual(launch().session.token, "fresh")
  }

  func testMaximumAvatarNeverEntersIndexOrEitherCredentialStoreAndDoesNotCauseWrites() throws {
    let manager = launch()
    let avatar = "data:image/png;base64," + Data(repeating: 123, count: 800 * 1024).base64EncodedString()
    install(manager, owner: .owner(first), avatar: avatar)
    try allow(manager)
    let key = SessionStore.recordKey(manager.recordID)
    let value = try XCTUnwrap(defaults.string(forKey: key))
    XCTAssertLessThan(value.utf8.count, 4096)
    XCTAssertLessThan(try XCTUnwrap(defaults.data(forKey: SessionStore.indexKey)).count, 4096)
    XCTAssertNil(try JSONDecoder().decode(StoredSessionRecord.self, from: Data(value.utf8)).currentUser?.avatar)
    keychain.canWrite = true
    let restored = launch()
    XCTAssertNil(restored.session.currentUser?.avatar)
    XCTAssertNil(defaults.object(forKey: key))
    install(restored, owner: .owner(first), source: .probe, avatar: avatar)
    let revision = try XCTUnwrap(restored.store.marker(for: restored.recordID)).revision
    var changes: [String?] = []
    let observer = restored.current.avatarChanges.sink { changes.append($0) }
    defer { observer.cancel() }
    let updated = "data:image/png;base64,ABCD"
    install(restored, owner: .owner(first), source: .probe, avatar: updated)
    XCTAssertTrue(restored.session.currentUser?.avatar == updated)
    install(restored, owner: .owner(first), source: .probe, avatar: updated)
    install(restored, owner: .owner(first), source: .probe, avatar: nil)
    XCTAssertTrue(restored.session.currentUser?.avatar == nil)
    XCTAssertEqual(changes, [updated, nil])
    XCTAssertEqual(restored.store.marker(for: restored.recordID)?.revision, revision)
    XCTAssertLessThan(try XCTUnwrap(keychain.items[key]).utf8.count, 4096)
  }

  private func seedLegacy(id: Int? = 1) {
    let record = StoredSessionRecord(
      formatVersion: 1, revision: 7, baseURL: server, token: "legacy-token",
      currentUser: id.map { user($0, token: "", avatar: "data:image/jpeg;base64,AAAA") },
      username: "legacy", password: "secret", imageNamespace: "original",
      ownership: AccountOwnership(lastConfirmed: id == nil ? nil : .verified(first)))
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
  }

  func testLegacyPersonalConsentOnlyAppliesToMatchingOriginalRecord() throws {
    keychain.canWrite = true
    seedLegacy()
    keychain.canWrite = false
    defaults.set(Data(#"[{"account":{"_0":"\#(server)|user:1"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)
    let manager = launch()
    XCTAssertEqual(manager.session.token, "legacy-token")
    XCTAssertEqual(manager.storageLocation, .userDefaults)
    XCTAssertNil(manager.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: SessionStore.legacyConsentKey))
    XCTAssertEqual(launch().session.token, "legacy-token")
    manager.logout()
    install(manager, owner: .owner(first))
    XCTAssertEqual(manager.storageLocation, .userDefaults)
    XCTAssertNil(manager.pendingPlaintextConsent)
    install(manager, owner: .owner(second))
    XCTAssertNotNil(manager.pendingPlaintextConsent)
  }

  func testLegacyServerGrantDoesNotBecomePersonalConsentForAnAdministrator() throws {
    keychain.canWrite = true
    seedLegacy()
    keychain.canWrite = false
    defaults.set(Data(#"[{"server":{"_0":"\#(server)"}},{"account":{"_0":"\#(server)|user:9"}}]"#.utf8),
      forKey: SessionStore.legacyConsentKey)
    let manager = launch()
    XCTAssertTrue(manager.session.currentUser?.canRequestSuperUserEndpoints == true)
    XCTAssertNotNil(manager.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: SessionStore.legacyConsentKey))
    XCTAssertNil(launch().session.token)
  }

  func testInterruptedTakeoverKeepsSourceUntilTheSameTargetCanBeRead() throws {
    keychain.canWrite = true
    seedLegacy()
    defaults.interruptIndexWrite = true
    let interrupted = launch()
    let target = try XCTUnwrap(interrupted.recordID)
    XCTAssertNotNil(keychain.items["sessionRecord.v2"])
    XCTAssertNil(defaults.data(forKey: SessionStore.indexKey))
    defaults.interruptIndexWrite = false
    let migrated = launch()
    XCTAssertEqual(migrated.recordID, target)
    XCTAssertEqual(migrated.session.token, "legacy-token")
    XCTAssertNil(keychain.items["sessionRecord.v2"])
    XCTAssertNil(defaults.object(forKey: SessionStore.migrationKey))
    XCTAssertNil(launch().session.currentUser?.avatar)
  }

  func testTokenOnlySurvivesOfflineVersionRefreshAndDoesNotTakeOverUntilIDArrives() throws {
    keychain.canWrite = true
    seedLegacy(id: nil)
    let manager = launch()
    try manager.acceptBaseSettings(
      GlobalSettings(BACKEND_VERSION: "v3.3.5"), from: manager.current, credential: manager.session.credentialID)
    XCTAssertFalse(manager.store.hasIndex)
    let restored = launch()
    XCTAssertEqual(restored.session.token, "legacy-token")
    XCTAssertNil(restored.recordID)
    try restored.acceptProbe(
      from: restored.current, credential: restored.session.credentialID, user: user(1, token: "legacy-token"),
      check: AccountCheck(owner: .unavailable, settings: nil))
    XCTAssertNotNil(restored.recordID)
    XCTAssertEqual(launch().session.profileKey, "\(server)|user:1")
    XCTAssertNil(keychain.items["sessionRecord.v2"])
  }

  func testTokenOnlySettingsStayOnSystemWhenFirstAccountBecomesAvailable() throws {
    keychain.canWrite = true
    seedLegacy(id: nil)
    let manager = launch(multiple: true)
    let content = ContentViewModel(manager: manager)
    let original = manager.current
    content.selectedTab = .system
    XCTAssertNil(manager.recordID)
    try manager.acceptProbe(from: original, credential: original.session.credentialID,
      user: user(1, token: "legacy-token"), check: AccountCheck(owner: .unavailable, settings: nil))
    XCTAssertFalse(original.isValid)
    XCTAssertNotNil(manager.recordID)
    XCTAssertEqual(content.selectedTab, .system)
    install(manager, id: 2, owner: .owner(second))
    XCTAssertEqual(content.selectedTab, .home)
  }

  private func seedServerAuthorizedPlaintext() {
    defaults.set(Data(#"{"revision":1,"storage":"userDefaults"}"#.utf8), forKey: "sessionMarker.v2")
    defaults.set("""
      {"revision":1,"baseURL":"\(server)","token":"legacy-token","username":"legacy","password":"secret",
       "currentUser":{"access_token":"","token_type":"bearer","user_id":1,"user_name":"legacy",
       "super_user":true,"permissions":{"search":true}},"imageNamespace":"legacy"}
      """, forKey: "sessionRecord.v2")
    defaults.set(Data(#"[{"server":{"_0":"\#(server)"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)
  }

  func testInterruptedIndexWriteDoesNotKeepUnauthorizedLegacyPlaintext() throws {
    seedServerAuthorizedPlaintext()
    defaults.interruptIndexWrite = true
    let manager = launch()
    XCTAssertEqual(manager.session.token, "legacy-token")
    XCTAssertEqual(manager.storageLocation, .tombstone)
    XCTAssertNotNil(manager.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: "sessionRecord.v2"))
    defaults.interruptIndexWrite = false
    let restarted = launch()
    XCTAssertNil(restarted.session.token)
    XCTAssertEqual(restarted.loginDraft?.username, "legacy")
    XCTAssertNil(restarted.loginDraft?.password)
  }

  func testFailedMigrationReadbackCannotPreserveServerAuthorizedPlaintext() throws {
    seedServerAuthorizedPlaintext()
    keychain.canWrite = true
    keychain.canRead = false
    let manager = launch()
    XCTAssertEqual(manager.session.token, "legacy-token")
    XCTAssertEqual(manager.storageLocation, .tombstone)
    XCTAssertNotNil(manager.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: "sessionRecord.v2"))
    keychain.canRead = true
    XCTAssertNil(launch().session.token)
  }

  func testRefusedConsentRemovalDoesNotReportSuccessAndCanBeRetried() throws {
    let manager = launch()
    install(manager, owner: .owner(first))
    try allow(manager)
    let settings = SystemViewModel(apiService: manager.current)
    let snapshot = manager.current.sessionSnapshot()
    defaults.refuseConsentRemoval = true
    XCTAssertFalse(settings.revokePlaintextConsent(for: snapshot))
    XCTAssertTrue(settings.plaintextPermission.canRevoke)
    defaults.refuseConsentRemoval = false
    XCTAssertTrue(settings.revokePlaintextConsent(for: snapshot))
    XCTAssertEqual(settings.plaintextPermission, .none)
    XCTAssertNil(launch().session.token)
  }

  func testUnindexedUpgradeKeepsReauthenticationDraftAndNoPhantomTarget() throws {
    keychain.canWrite = true
    seedLegacy()
    defaults.interruptIndexWrite = true
    let manager = launch(multiple: true)
    let book = SessionAccountBook(manager: manager)
    XCTAssertNotNil(manager.recordID)
    XCTAssertNil(book.currentAccountID)
    manager.requireReauthentication(reason: .mfaUnsupported)
    XCTAssertNil(manager.signInTarget)
    XCTAssertEqual(manager.loginDraft?.reason, .mfaUnsupported)
    XCTAssertEqual(manager.loginDraft?.username, "legacy")
    defaults.interruptIndexWrite = false
    let restarted = launch(multiple: true)
    XCTAssertNil(restarted.session.token)
    XCTAssertEqual(restarted.loginDraft?.reason, .mfaUnsupported)
  }

  func testRevokingPersonalPlaintextDuringInterruptedUpgradeKeepsOnlyPrefill() throws {
    seedServerAuthorizedPlaintext()
    defaults.set(Data(#"[{"account":{"_0":"\#(server)|user:1"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)
    defaults.interruptIndexWrite = true
    let manager = launch(multiple: true)
    XCTAssertEqual(manager.storageLocation, .userDefaults)
    defaults.interruptIndexWrite = false
    XCTAssertTrue(manager.revokePlaintextConsent(for: manager.current.sessionSnapshot()))
    XCTAssertFalse(manager.store.hasIndex)
    let restarted = launch(multiple: true)
    XCTAssertNil(restarted.session.token)
    XCTAssertEqual(restarted.loginDraft?.reason, .sessionNotSaved)
    XCTAssertEqual(restarted.loginDraft?.username, "legacy")
    XCTAssertNil(restarted.loginDraft?.password)
  }

  func testCurrentAccountAppearsOnlyWhenInterruptedIndexIsRepaired() throws {
    keychain.canWrite = true
    seedLegacy()
    defaults.interruptIndexWrite = true
    let manager = launch(multiple: true)
    let book = SessionAccountBook(manager: manager)
    XCTAssertNil(book.currentAccountID)
    defaults.interruptIndexWrite = false
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.3.6"),
      from: manager.current, credential: manager.session.credentialID)
    XCTAssertEqual(try XCTUnwrap(book.currentAccountID), manager.recordID)
    XCTAssertNotNil(book.currentAccount)
  }

  func testRevokingDuringInterruptedUpgradePreservesSecureSource() throws {
    keychain.canWrite = true
    seedLegacy()
    defaults.set(Data(#"[{"account":{"_0":"\#(server)|user:1"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)
    defaults.interruptIndexWrite = true
    let manager = launch()
    XCTAssertEqual(manager.plaintextPermission, .account)
    XCTAssertTrue(manager.revokePlaintextConsent(for: manager.current.sessionSnapshot()))
    defaults.interruptIndexWrite = false
    let restored = launch()
    XCTAssertEqual(restored.session.token, "legacy-token")
    XCTAssertEqual(restored.storageLocation, .keychain)
    XCTAssertEqual(restored.plaintextPermission, .none)
  }

  func testSecureRevocationDoesNotDependOnAnIndexWrite() throws {
    let manager = launch()
    install(manager, owner: .owner(first))
    try allow(manager)
    keychain.canWrite = true
    install(manager, token: "renewed", owner: .owner(first), source: .renewal)
    XCTAssertEqual(manager.storageLocation, .keychain)
    defaults.interruptIndexWrite = true
    manager.revokePlaintextConsent(for: manager.current.sessionSnapshot())
    defaults.interruptIndexWrite = false
    let restored = launch()
    XCTAssertEqual(restored.session.token, "renewed")
    XCTAssertEqual(restored.plaintextPermission, .none)
    keychain.canWrite = false
    install(restored, owner: .owner(first), source: .renewal)
    XCTAssertNotNil(restored.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: SessionStore.recordKey(restored.recordID)))
  }

  func testRevokedPlaintextCannotReturnWhenIndexWriteIsInterrupted() throws {
    let manager = launch()
    install(manager, owner: .owner(first))
    try allow(manager)
    defaults.interruptIndexWrite = true
    manager.revokePlaintextConsent(for: manager.current.sessionSnapshot())
    defaults.interruptIndexWrite = false
    let restarted = launch()
    XCTAssertNil(restarted.session.token)
    install(restarted, owner: .owner(first))
    XCTAssertNotNil(restarted.pendingPlaintextConsent)
    XCTAssertNil(defaults.object(forKey: SessionStore.recordKey(restarted.recordID)))
  }

  func testTemporaryConsentDoesNotReplacePreviouslyConfirmedOwnerOnLogout() throws {
    let manager = launch()
    install(manager, owner: .owner(first))
    try allow(manager)
    manager.logout()
    install(manager, owner: .unavailable)
    try allow(manager)
    let pending = launch()
    XCTAssertEqual(pending.session.token, "original-token")
    pending.logout()
    let restored = launch()
    install(restored, owner: .owner(first))
    XCTAssertNil(restored.pendingPlaintextConsent)
    XCTAssertEqual(restored.storageLocation, .userDefaults)
    install(restored, owner: .owner(second))
    XCTAssertNotNil(restored.pendingPlaintextConsent)
  }

  func testLegacyAccessTokenLogoutCanRetryUntilTokenOrMarkerIsRetired() throws {
    defaults.set(server, forKey: "serverURL")
    keychain.items["accessToken"] = "old-token"
    let manager = launch(multiple: true)
    let notifications = NotificationManager(manager: manager)
    defaults.refusedKey = SessionStore.markerKey(nil)
    keychain.canDelete = false
    manager.logout()
    XCTAssertTrue(notifications.isShowing)
    XCTAssertEqual(manager.session.token, "old-token")
    defaults.refusedKey = nil
    manager.logout()
    XCTAssertNil(manager.session.token)
    XCTAssertNotNil(keychain.items["accessToken"])
    XCTAssertNil(launch(multiple: true).session.token)
  }

  func testSeparateKeychainTokenWaitsForUserIDWithoutLosingTheSource() throws {
    defaults.set(server, forKey: "serverURL")
    keychain.items["accessToken"] = "separate-token"
    keychain.items["username"] = "login"
    keychain.items["password"] = "saved-password"
    let manager = launch()
    XCTAssertEqual(manager.session.token, "separate-token")
    XCTAssertFalse(manager.store.hasIndex)
    XCTAssertEqual(keychain.items["accessToken"], "separate-token")
    let cold = launch()
    XCTAssertEqual(cold.session.token, "separate-token")
    XCTAssertEqual(cold.storedPassword, "saved-password")
    keychain.canWrite = true
    try cold.acceptProbe(from: cold.current, credential: cold.session.credentialID,
      user: user(1, token: "separate-token"), check: AccountCheck(owner: .owner(first), settings: nil))
    XCTAssertNil(keychain.items["accessToken"])
    XCTAssertEqual(launch().session.profileKey, "\(server)|user:1")
  }

  func testRejectedCredentialCannotReturnWhenKeychainCannotSaveOrDelete() {
    keychain.canWrite = true
    seedLegacy(id: nil)
    let manager = launch()
    keychain.canWrite = false
    keychain.canDelete = false
    manager.rejectCredential(from: manager.current)
    XCTAssertNotNil(keychain.items["sessionRecord.v2"])
    XCTAssertNil(launch().session.token)
  }

  func testInterruptedUpgradeCannotRestoreAnExplicitlyRejectedSource() {
    keychain.canWrite = true
    seedLegacy()
    defaults.interruptIndexWrite = true
    let manager = launch()
    manager.rejectCredential(from: manager.current)
    defaults.interruptIndexWrite = false
    XCTAssertNil(launch().session.token)
  }

  func testRejectedTokenWithoutIDSurvivesLoginOutageOnlyAsRejected() async throws {
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.respond("/user/current", status: 401, headers: ["WWW-Authenticate": "Bearer"])
    await stub.respond("/login/access-token", status: 503)
    keychain.canWrite = true
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    func start() -> SessionManager {
      SessionManager(store: SessionStore(defaults: defaults, keychain: keychain), sessionConfiguration: configuration)
    }
    let record = StoredSessionRecord(
      formatVersion: 1, revision: 3, baseURL: "https://session-refresh-tests.local", token: "expired",
      currentUser: nil, username: "viewer", password: "saved", imageNamespace: "old")
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
    let manager = start()
    await manager.current.refreshCurrentUserForStartup()
    XCTAssertEqual(manager.session.ownership.credentialRejected, true)
    let restored = start()
    XCTAssertEqual(restored.session.ownership.credentialRejected, true)
    XCTAssertEqual(restored.storedPassword, "saved")
    await restored.current.refreshCurrentUserForStartup()
    let probes = await stub.calls(under: "/user/current")
    let logins = await stub.calls(under: "/login/access-token")
    XCTAssertEqual(probes.count, 1)
    XCTAssertEqual(logins.count, 2)
  }

  func testLogoutAfterInterruptedUpgradeImmediatelyRetiresOriginalCredentials() throws {
    for expired in [false, true] {
      defaults.removeObject(forKey: SessionStore.indexKey)
      keychain.canWrite = true
      seedLegacy()
      defaults.set(Data(#"[{"account":{"_0":"\#(server)|user:1"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)
      defaults.interruptIndexWrite = true
      let manager = launch()
      XCTAssertNotNil(keychain.items["sessionRecord.v2"])
      defaults.interruptIndexWrite = false
      if expired { manager.requireReauthentication(reason: .credentialsRejected) } else { manager.logout() }
      XCTAssertNil(keychain.items["sessionRecord.v2"])
      XCTAssertNil(defaults.object(forKey: SessionStore.legacyConsentKey))
      XCTAssertNil(defaults.object(forKey: SessionStore.migrationKey))
      XCTAssertNil(launch().session.token)
    }
  }

  func testVersionIndexFailurePreservesCurrentSecureRecordWithoutAskingForPlaintext() throws {
    keychain.canWrite = true
    let manager = launch()
    install(manager, owner: .owner(first))
    let id = try XCTUnwrap(manager.recordID)
    let revision = try XCTUnwrap(manager.store.marker(for: id)).revision
    defaults.interruptIndexWrite = true
    try manager.acceptBaseSettings(
      GlobalSettings(BACKEND_VERSION: "v3.3.6"), from: manager.current, credential: manager.session.credentialID)
    XCTAssertEqual(manager.storageLocation, .keychain)
    XCTAssertNil(manager.pendingPlaintextConsent)
    XCTAssertNotNil(keychain.items[SessionStore.recordKey(id)])
    XCTAssertGreaterThan(try XCTUnwrap(manager.store.marker(for: id)).revision, revision)
    defaults.interruptIndexWrite = false
    let restored = launch()
    XCTAssertEqual(restored.session.token, "original-token")
    XCTAssertEqual(restored.session.backendVersion, BackendVersion("v3.3.6").pending)
  }

  func testIndexFailureOnReplacementCannotUseNewCredentialsUnderOldLogin() throws {
    keychain.canWrite = true
    let manager = launch()
    install(manager, owner: .owner(first))
    defaults.interruptIndexWrite = true
    install(manager, token: "replacement", owner: .owner(second))
    XCTAssertEqual(manager.session.token, "replacement")
    XCTAssertNil(manager.pendingPlaintextConsent)
    XCTAssertEqual(manager.storageLocation, .tombstone)
    defaults.interruptIndexWrite = false
    XCTAssertNil(launch().session.token)
  }

  private func upgradeLegacyConsentWithoutOwner() throws -> SessionManager {
    keychain.canWrite = true
    let record = StoredSessionRecord(
      formatVersion: 1, revision: 2, baseURL: server, token: "legacy-token",
      currentUser: user(1, token: ""), username: "old", password: "secret", imageNamespace: "old")
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
    defaults.set(Data(#"[{"account":{"_0":"\#(server)|user:1"}}]"#.utf8), forKey: SessionStore.legacyConsentKey)
    keychain.canWrite = false
    let upgraded = launch()
    XCTAssertEqual(upgraded.storageLocation, .userDefaults)
    XCTAssertNil(upgraded.pendingPlaintextConsent)
    let restored = launch()
    install(restored, token: "legacy-token", owner: .owner(first), source: .probe)
    XCTAssertEqual(restored.storageLocation, .userDefaults)
    XCTAssertNil(restored.pendingPlaintextConsent)
    let verified = launch()
    XCTAssertEqual(verified.session.token, "legacy-token")
    return verified
  }

  func testLegacyConsentStopsAtOwnerChangeEvenAfterMalformedProbe() throws {
    let verified = try upgradeLegacyConsentWithoutOwner()
    install(verified, token: "legacy-token", owner: .malformed, source: .probe)
    XCTAssertEqual(verified.storageLocation, .userDefaults)
    install(verified, token: "legacy-token", owner: .owner(second), source: .probe)
    XCTAssertNotNil(verified.pendingPlaintextConsent)
    XCTAssertNil(launch().session.token)
  }

  func testLegacyConsentWithoutKnownOwnerCannotBecomePermanentOnFirstProbe() throws {
    let verified = try upgradeLegacyConsentWithoutOwner()
    verified.logout()
    install(verified, owner: .owner(first))
    XCTAssertNotNil(verified.pendingPlaintextConsent)
    try allow(verified)
    verified.logout()
    install(verified, owner: .owner(first))
    XCTAssertEqual(verified.storageLocation, .userDefaults)
  }

  func testOwnerChangeDropsOldVersionAndEmptyLoginNameFallsBackToUserName() throws {
    keychain.canWrite = true
    let manager = launch(multiple: true)
    install(manager, owner: .owner(first))
    let id = try XCTUnwrap(manager.recordID)
    XCTAssertNotNil(manager.store.index.account(id)?.backendVersion)
    manager.replaceSession(
      baseURL: server, token: "new", currentUser: user(1, token: "new"),
      username: "", password: "secret", persist: true, verifiedPermissions: true,
      check: AccountCheck(owner: .owner(second), settings: nil))
    let row = try XCTUnwrap(manager.store.index.account(id))
    XCTAssertEqual(row.lastOwner, .verified(second))
    XCTAssertNil(row.backendVersion)
    XCTAssertEqual(row.username, "name-1")
  }

  func testUnsupportedReloginPreservesPreJournalBindingOnlyForCleanup() async throws {
    keychain.canWrite = true
    let legacy = "episodeTrial.v2.\(server)|user:1"
    let target = AccountIdentity(profileKey: server + "|user:1", owner: .unsupported)
    let record = StoredSessionRecord(
      formatVersion: 1, revision: 7, baseURL: server, token: "legacy-token",
      currentUser: user(1, token: ""), username: "old", password: "secret", imageNamespace: "old")
    XCTAssertTrue(SessionStore(defaults: defaults, keychain: keychain).saveRecordInKeychain(record))
    defaults.set(true, forKey: legacy + ".filterGroupSeen")
    defaults.refusedKey = legacy + ".outgoing"
    let manager = launch(multiple: true)
    install(manager, token: "legacy-token", owner: .denied(403), source: .probe)
    let id = try XCTUnwrap(manager.recordID)
    let binding = try XCTUnwrap(manager.store.index.account(id)?.trialMigration)
    XCTAssertNil(defaults.data(forKey: legacy + ".outgoing"))
    defaults.refusedKey = nil
    manager.logout()
    install(manager, owner: .denied(403))
    XCTAssertNil(manager.session.ownership.trialMigration)
    XCTAssertEqual(manager.store.index.account(id)?.trialMigration, binding)
    XCTAssertTrue(defaults.bool(forKey: legacy + ".filterGroupSeen"))
    XCTAssertFalse(defaults.bool(forKey: target.trialKey + ".filterGroupSeen"))

    install(manager, id: 2, owner: .owner(second))
    let other = manager.session
    let row = try XCTUnwrap(manager.store.index.account(id))
    XCTAssertEqual(row.cleanupIdentity, target)
    XCTAssertTrue(manager.removeAccount(row))
    manager.accountData.retryTrialDeletions()
    XCTAssertEqual(manager.session, other)
    XCTAssertNil(defaults.object(forKey: legacy + ".filterGroupSeen"))
    XCTAssertNil(manager.store.index.account(id))
  }

  func testOnlyLegacyDraftDoesNotCreateAccount() throws {
    keychain.canWrite = true
    let draft = LoginDraft(serverURL: server, username: "draft", password: "saved", reason: .credentialsRejected)
    SessionStore(defaults: defaults, keychain: keychain).saveLoginDraft(draft)
    let manager = launch()
    XCTAssertEqual(manager.loginDraft, draft)
    XCTAssertTrue(manager.store.index.accounts.isEmpty)
    XCTAssertNil(manager.session.token)
    XCTAssertNil(manager.recordID)
  }

  func testRoleChangesPreserveOnlyPersonalPermission() throws {
    let manager = launch(multiple: true)
    install(manager, owner: .owner(first))
    try allow(manager)
    let id = try XCTUnwrap(manager.recordID)
    for admin in [false, true] {
      let token = Token(access_token: "original-token", token_type: "bearer", super_user: FlexibleBool(admin),
        permissions: ["search": true], user_id: 1, user_name: "name-1", avatar: nil)
      try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: token)
      XCTAssertEqual(manager.recordID, id)
      XCTAssertEqual(manager.plaintextPermission, .account)
      XCTAssertEqual(manager.store.index.account(id)?.isAdministrator, admin)
      XCTAssertNil(manager.pendingPlaintextConsent)
    }
    install(manager, id: 2, owner: .owner(second))
    XCTAssertNotNil(manager.pendingPlaintextConsent)
    XCTAssertEqual(manager.store.restoreAccount(id)?.state.token, "original-token")
  }
}
