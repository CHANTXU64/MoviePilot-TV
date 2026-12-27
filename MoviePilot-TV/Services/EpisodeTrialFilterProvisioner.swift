import Foundation

/// 在 MoviePilot 上补齐试看默认过滤规则。登录后试看可用时在后台跑一次（自动添加过后被删就不再自动跑），
/// 设置页也可以手动添加。试看本身不等它。
///
/// 幂等：只创建缺失的规则和规则组；已存在的对象一律保留、照用，不覆盖用户在 Web 端的调整。
/// 每次写入前核对会话快照，切账号后不再继续写。
/// 规则写接口从 MoviePilot v3.0.0 就存在（`POST /rule/custom`、`POST /rule/groups`），
/// 而试看入口本身要求 v3.2.10，所以调用方只需通过试看门禁，不需要额外的版本判断。
@MainActor
final class EpisodeTrialFilterProvisioner {
  nonisolated deinit {}

  /// 单次补齐的结果。
  enum Outcome: Equatable {
    /// 规则组已在服务器上（刚建好，或原本就有）。
    case ready
    /// 没有超管权限、版本不满足或会话变化，没有继续写入。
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
  func ensure() async -> Outcome {
    guard api.canRequestSuperUserEndpoints,
      api.backendVersion.confirmedSupports(EpisodeTrialAvailability.minimumBackendVersion)
    else {
      return .skipped
    }
    do {
      return try await api.withVerifiedMutation(requiring: .episodeTrial) { try await provision() }
    } catch is CancellationError {
      return .skipped
    } catch {
      Logger.warning("[试看] 自动配置过滤规则失败：\(error.localizedDescription)")
      return .failed(error.localizedDescription)
    }
  }

  private func provision() async throws -> Outcome {
    let group = EpisodeTrialFilterProvisioning.group
    // 组已存在就照用：用户在 Web 端改过（包括删掉组里不用的规则）也不覆盖、不补建。
    if try await api.fetchFilterRuleGroups().contains(where: { $0.name == group.name }) { return .ready }
    let customRules = try await api.fetchCustomFilterRules()
    try checkSession()

    // 只创建缺失的规则，不覆盖服务器上已有的同名规则：管理员可能在 Web 调整过它们。
    let existingRuleIDs = Set(customRules.map(\.id))
    for expected in EpisodeTrialFilterProvisioning.rules where !existingRuleIDs.contains(expected.id) {
      try checkSession()
      do {
        try await api.createCustomFilterRule(
          id: expected.id, name: expected.name, include: expected.include, seeders: expected.seeders)
      } catch {
        // 后台添加上和设置页手动添加可能同时补齐：另一个已经建好同一条规则时不算失败。
        try checkSession()
        guard try await api.fetchCustomFilterRules().contains(where: { $0.id == expected.id }) else {
          throw error
        }
      }
    }

    try checkSession()
    do {
      try await api.createFilterRuleGroup(group)
    } catch {
      // 同上：组可能刚被另一个补齐请求建好，重读确认后按成功处理。
      try checkSession()
      guard try await api.fetchFilterRuleGroups().contains(where: { $0.name == group.name }) else {
        throw error
      }
    }
    return .ready
  }

  private func checkSession() throws {
    guard !Task.isCancelled, api.isSessionUnchanged(from: session) else { throw CancellationError() }
  }
}
