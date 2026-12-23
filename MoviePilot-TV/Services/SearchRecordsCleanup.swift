import Foundation

extension AccountDataStore {
  /// 退出登录或移除账号时，清掉这个账号的最近搜索和片名候选。在切换会话前固定清除目标，
  /// 最近搜索同步移除，片名候选先隐藏再串行删除文件。
  @discardableResult
  func clearSearchRecords(for account: AccountIdentity) -> Task<Bool, Never> {
    searchSuggestions.markForLogoutDeletion(accountKey: account.key)
    searchHistory.clear(accountKey: account.key)
    return Task { [searchSuggestions] in
      let cleared = await searchSuggestions.clear(accountKey: account.key, logoutOnly: true)
      if !cleared {
        Logger.warning("[Search] 补全记录未确认清除")
      }
      return cleared
    }
  }
}
