import Foundation

/// 在 MoviePilot 上补齐试看默认过滤规则。
///
/// 幂等：只创建缺失的规则和规则组；已存在的按试看定义更新（以固定 ID/名称识别，冲突时以本定义为准）。
/// 每次写入前核对会话快照和期限，切账号或超过等待期限后不再继续写。
/// 规则写接口从 MoviePilot v3.0.0 就存在（`POST /rule/custom`、`POST /rule/groups`），
/// 而试看入口本身要求 v3.2.10，所以调用方只需通过试看门禁，不需要额外的版本判断。
@MainActor
final class EpisodeTrialFilterProvisioner {
  /// 单次补齐的结果。
  enum Outcome: Equatable {
    /// 规则和规则组都已是最新。
    case ready
    /// 没有超管权限、版本不满足、会话变化或超过期限，没有继续写入。
    case skipped
    /// 写入失败，说明给用户看。
    case failed(String)
  }

  private let api: APIService
  /// 发起补齐时的会话；任何写入前都要求它没有变化。
  private let session: APIServiceSessionSnapshot

  init(api: APIService, session: APIServiceSessionSnapshot) {
    self.api = api
    self.session = session
  }

  /// 补齐试看默认规则。失败时不抛错：部分写入会在下次调用时按幂等补齐。
  ///
  /// `deadline` 只在两次写入之间检查，所以等待上限是期限加一次在途请求；超过后立即停止，不继续写剩下的规则。
  func ensure(deadline: Duration) async -> Outcome {
    guard api.canRequestSuperUserEndpoints,
      EpisodeTrialAvailability.supports(backendVersion: api.settings?.BACKEND_VERSION)
    else {
      return .skipped
    }
    do {
      try await provision(deadline: deadline)
      return .ready
    } catch is CancellationError {
      return .skipped
    } catch {
      Logger.warning("[试看] 自动配置过滤规则失败：\(error.localizedDescription)")
      return .failed(error.localizedDescription)
    }
  }

  private func provision(deadline: Duration) async throws {
    let clock = ContinuousClock()
    let started = clock.now
    func checkDeadline() throws {
      guard !Task.isCancelled, clock.now - started <= deadline else { throw CancellationError() }
    }

    let customRules = try await api.fetchCustomFilterRules()
    let groups = try await api.fetchFilterRuleGroups()
    try checkSession()

    for expected in EpisodeTrialFilterProvisioning.rules {
      try checkDeadline()
      try checkSession()
      if let current = customRules.first(where: { $0.id == expected.id }) {
        guard !EpisodeTrialFilterProvisioning.isCurrent(current, expected: expected) else { continue }
        try await api.updateCustomFilterRule(
          id: expected.id, name: expected.name, include: expected.include, seeders: expected.seeders)
      } else {
        try await api.createCustomFilterRule(
          id: expected.id, name: expected.name, include: expected.include, seeders: expected.seeders)
      }
    }

    let group = EpisodeTrialFilterProvisioning.group
    try checkDeadline()
    try checkSession()
    if let current = groups.first(where: { $0.name == group.name }) {
      guard !EpisodeTrialFilterProvisioning.isCurrent(current) else { return }
      try await api.updateFilterRuleGroup(group)
    } else {
      try await api.createFilterRuleGroup(group)
    }
  }

  private func checkSession() throws {
    guard api.isSessionUnchanged(from: session) else { throw CancellationError() }
  }
}
