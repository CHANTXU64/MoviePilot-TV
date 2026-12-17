import Foundation

nonisolated struct VerifiedMutation: Sendable {
  let snapshot: APIServiceSessionSnapshot
  let version: BackendVersion
  let requirement: MutationRequirement
}

struct BackendChanged: LocalizedError {
  var errorDescription: String? { "服务器已更新，请重新操作" }
}

/// 只在准备写入时使用。请求已经发出后不能再据此断言操作没有执行。
struct VerificationFailure: LocalizedError {
  enum Reason { case timeout, offline, server, throttled }
  let reason: Reason
  let underlying: Error

  var errorDescription: String? {
    switch reason {
    case .timeout: "服务器暂时没有响应，这次操作没有执行，请稍后再试"
    case .offline: "网络连接不可用，这次操作没有执行，请检查网络"
    case .server: "服务器暂时不可用，这次操作没有执行，请稍后再试"
    case .throttled: "请求过于频繁，这次操作没有执行，请稍后再试"
    }
  }
}

extension VerificationFailure {
  init?(_ error: Error) {
    underlying = error
    switch error {
    case APIError.networkError(let cause):
      switch (cause as? URLError)?.code {
      case .timedOut: reason = .timeout
      case .notConnectedToInternet, .networkConnectionLost: reason = .offline
      default: return nil
      }
    case APIError.gatewayStatus: reason = .server
    case APIError.serverMessage(let message):
      guard let code = APIService.httpStatusCode(fromServerMessage: message) else { return nil }
      switch code {
      case 408: reason = .timeout
      case 429: reason = .throttled
      case 500...599: reason = .server
      default: return nil
      }
    default: return nil
    }
  }
}

/// 只有写入的业务约定受版本影响时才需要补读。比较操作本身，不直接比较版本号。
nonisolated enum MutationRequirement: Sendable, Equatable {
  case fixed
  case subscription
  case subscriptionIdentity
  case confirmedDownload
  case downloadScope
  case episodeTrial
  case transfer(reflink: Bool, storage: Bool)
  case fork

  @MainActor
  func requiresVersion(for user: Token?) -> Bool {
    switch self {
    case .fixed, .fork: false
    case .downloadScope: user?.canRequestSuperUserEndpoints != true
    case .transfer(let reflink, let storage): reflink || storage
    default: true
    }
  }

  @MainActor
  func validate(from original: BackendVersion, to current: BackendVersion, user: Token?) throws {
    if self == .fork {
      guard BackendCapabilities.capability(
        for: .forkSubscription, version: current).isAvailable
      else { throw BackendChanged() }
      return
    }
    guard requiresVersion(for: user) else { return }
    guard current.confirmed != nil else { throw APIError.backendVersionUnavailable }
    switch self {
    case .subscription, .subscriptionIdentity:
      // 首次核实前没有可沿用的协议，补读成功后直接按本轮协议构造。
      guard original.readable != nil else { return }
      guard type(of: original.endpoints) == type(of: current.endpoints) else { throw BackendChanged() }
      if self == .subscriptionIdentity {
        let minimum = SubscribeIdentityResetConfirmation.minimumBackendVersion
        guard original.supportsReading(minimum) == current.confirmedSupports(minimum) else { throw BackendChanged() }
      }
    case .confirmedDownload:
      guard current.confirmedSupports(AddDownloadViewModel.unrecognizedConfirmationMinimumBackendVersion)
      else { throw BackendChanged() }
    case .downloadScope:
      guard AccessPolicy(user: user, version: original).downloads == AccessPolicy(user: user, version: current).downloads
      else { throw BackendChanged() }
    case .episodeTrial:
      guard current.confirmedSupports(EpisodeTrialAvailability.minimumBackendVersion) else { throw BackendChanged() }
    case .transfer(let reflink, let storage):
      if reflink && !current.confirmedSupports(ReorganizeTransferCapability.reflinkMinimumBackendVersion) {
        throw BackendChanged()
      }
      let minimum = ReorganizeTransferCapability.crossStorageMinimumBackendVersion
      if storage && original.supportsReading(minimum) != current.confirmedSupports(minimum) { throw BackendChanged() }
    case .fixed, .fork: break
    }
  }
}
