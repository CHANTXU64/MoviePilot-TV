import Combine
import SwiftUI

/// 列表只观察本机信息。读取凭据、换实例和写入账号索引都由 SessionManager 完成。
@MainActor @Observable
final class SessionAccountBook: AccountBook {
  nonisolated deinit {}

  private let manager: SessionManager
  private let avatars: AccountAvatarCache
  @ObservationIgnored private var observers = Set<AnyCancellable>()
  private(set) var accounts: [AccountSummary] = []
  private(set) var currentAccountID: UUID?
  private(set) var lastUsedAccountID: UUID?
  private(set) var activatingAccountID: UUID?
  private(set) var awaitsLaunchSelection = false
  private(set) var signInTarget: AccountSummary?
  var selectsAccountAtLaunch: Bool {
    didSet { manager.store.defaults.set(selectsAccountAtLaunch, forKey: SessionManager.selectAtLaunchKey) }
  }

  init(manager: SessionManager, avatars: AccountAvatarCache = AccountAvatarCache()) {
    self.manager = manager
    self.avatars = avatars
    selectsAccountAtLaunch = manager.store.defaults.bool(forKey: SessionManager.selectAtLaunchKey)
    manager.sessions.map { _ in () }.merge(with: manager.accountUpdates)
      .sink { [weak self] _ in self?.reload() }
      .store(in: &observers)
    manager.receivedAvatar.sink { [weak self] value in
      guard let self, let row = manager.store.index.account(manager.recordID) else { return }
      avatars.update(value, for: row, using: manager.current) { [weak self] in self?.reload() }
    }.store(in: &observers)
  }

  private func reload() {
    let index = manager.store.index
    if let row = index.account(manager.recordID), let oldOwner = account(row.id)?.owner,
      let owner = row.lastOwner, oldOwner != owner {
      avatars.remove(row.id)
    }
    currentAccountID = manager.session.token != nil ? manager.indexedAccountID : nil
    lastUsedAccountID = index.lastUsedID
    activatingAccountID = manager.restoringAccountID
    awaitsLaunchSelection = manager.awaitsLaunchSelection
    let rows = index.accounts.map { row in
      AccountSummary(
        id: row.id, loginID: row.loginID, owner: row.lastOwner, username: row.displayName, loginName: row.username,
        serverURL: row.baseURL, avatar: avatars.thumbnail(for: row), isAdministrator: row.isAdministrator,
        credential: credential(for: row), backendVersion: row.id == currentAccountID
          ? manager.session.backendVersion.readable?.description : row.backendVersion)
    }
    if accounts != rows { accounts = rows }
    signInTarget = account(manager.signInTarget)
  }

  private func credential(for row: StoredAccount) -> AccountSummary.Credential {
    if row.id == currentAccountID, manager.storageLocation == .tombstone { return .sessionOnly }
    guard !manager.unreadableAccounts.contains(row.id),
      let storage = manager.store.savedStorage(for: row.id)
    else { return .needsSignIn(row.reason ?? .expired) }
    return storage == .keychain ? .keychain : .plaintext
  }

  func beganChoosingAccount() { manager.beganChoosingAccount() }
  func consumeSignInTarget() { manager.consumeSignInTarget() }

  func switchAccount(to id: UUID) -> AccountSummary? {
    guard id != currentAccountID, let row = account(id) else { return nil }
    manager.beganChoosingAccount()
    if row.needsSignIn { return row }
    guard !manager.activateAccount(id), let updated = account(id), updated.needsSignIn else { return nil }
    return updated
  }

  func addAccount(serverURL: String, username: String, password: String) async throws {
    _ = try await manager.login(username: username, password: password, serverURL: serverURL, fromLoginPage: true)
  }

  private func target(_ account: AccountSummary) -> StoredAccount? {
    manager.confirmedRow(id: account.id, login: account.loginID, owner: account.owner)
  }

  func relogin(_ account: AccountSummary, username: String, password: String) async throws {
    let row = try manager.reloginTarget(id: account.id, login: account.loginID, owner: account.owner)
    _ = try await manager.login(username: username, password: password, serverURL: row.baseURL,
      fromLoginPage: true, target: row)
  }

  func logout(_ account: AccountSummary) {
    guard account.id == manager.recordID, target(account) != nil else { return }
    manager.logout()
  }

  func remove(_ account: AccountSummary) -> Bool {
    guard let row = target(account), manager.removeAccount(row) else { return false }
    avatars.remove(row.id)
    return true
  }
}
