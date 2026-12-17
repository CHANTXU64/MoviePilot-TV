import Foundation

/// 编辑已有订阅并修改媒体身份时的确认文案。
/// MoviePilot 从 v3.2.0 起在修改身份字段的同一事务里清空进度。
enum SubscribeIdentityResetConfirmation {
  static let minimumBackendVersion = "v3.2.0"

  /// 只有本轮已确认低于 v3.2.0 才能跳过确认。上次使用旧版不能排除服务器已经升级。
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

  /// 已有订阅的保存不调用搜索，下一次搜索由后端调度。
  static func text(for version: BackendVersion) -> (title: String, message: String) {
    let effect = version.confirmedSupports(minimumBackendVersion) ? "会" : "可能会"
    return (
      "修改季或剧集组\(effect)重置进度",
      "保存后，MoviePilot \(effect)清空该订阅已有的下载进度、优先级和搜索状态。后续搜索将按新的媒体身份执行。此操作不可撤销。"
    )
  }

  static let cancelButtonTitle = "取消"
  static let confirmButtonTitle = "继续保存"
}
