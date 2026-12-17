import Foundation

/// 编辑已有订阅并修改媒体身份时的确认文案。
/// 清空进度从 MoviePilot v3.2.0 起才和身份字段写在同一事务里；更早的已解析版本不会发生这件事。
enum SubscribeIdentityResetConfirmation {
  static let minimumBackendVersion = "v3.2.0"

  /// 已解析且低于 v3.2.0 时返回 false。版本缺失或无法解析时返回 true，
  /// 避免实际跑在 v3.2.0 及以上的会话在没有警告时清掉进度。
  static func backendResetsProgress(version: BackendVersion) -> Bool {
    BackendVersionGate.mayHaveSideEffect(since: minimumBackendVersion, version: version)
  }

  private static func changesGrouping(original: Subscribe, draft: Subscribe) -> Bool {
    draft.type != original.type || draft.season != original.season
      || draft.episode_group != original.episode_group || draft.music_type != original.music_type
  }

  /// 进度重置取决于写入的原始字段。补齐来源和 ID 即使仍指向同一媒体，也要检查副作用。
  static func requirement(original: Subscribe, draft: Subscribe) -> MutationRequirement {
    let changed = changesGrouping(original: original, draft: draft)
      || draft.media_source != original.media_source || draft.media_id != original.media_id
    return changed ? .subscriptionIdentity : .subscription
  }

  /// 菜单别名按解析后的媒体身份匹配，包含旧订阅的 TMDB 等回退字段。
  static func invalidatesMenuAliases(original: Subscribe, draft: Subscribe) -> Bool {
    changesGrouping(original: original, draft: draft) || original.identity != draft.identity
  }

  static let title = "修改季或剧集组会重置进度"
  /// 已有订阅的保存不调用搜索；下一次搜索由后端调度。
  static let message =
    "保存后，MoviePilot 会清空该订阅已有的下载进度、优先级和搜索状态。后续搜索将按新的媒体身份执行。此操作不可撤销。"
  static let cancelButtonTitle = "取消"
  static let confirmButtonTitle = "继续保存"
}
