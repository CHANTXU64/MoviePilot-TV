import Foundation

extension AccountDataStore {
  /// 在切换会话前固定清除目标并同步移除最近搜索。补全库串行写盘，设置和移除账号时等写入结果。
  @discardableResult
  func clearSearchRecords(for account: AccountIdentity, onLogout: Bool = false) -> Task<Bool, Never> {
    if onLogout { searchSuggestions.markForLogoutDeletion(accountKey: account.key) }
    searchHistory.clear(accountKey: account.key)
    return Task { [searchSuggestions] in
      let cleared = await searchSuggestions.clear(accountKey: account.key, logoutOnly: onLogout)
      if !cleared {
        Logger.warning("[Search] 补全记录未确认清除")
      }
      return cleared
    }
  }
}
