import Foundation

nonisolated struct VerifiedMutation: Sendable {
  let snapshot: APIServiceSessionSnapshot
  let credentialID: UUID
  let version: BackendVersion
  let requirement: MutationRequirement
}

enum BackendChanged: LocalizedError {
  case server, downloadScope, transferStorage

  var errorDescription: String? {
    switch self {
    case .server: "服务器已更新，请重新操作"
    case .downloadScope: "下载任务范围已变化，请重新选择任务并操作"
    case .transferStorage: "目标存储规则已变化，请重新确认整理目录"
    }
  }
}

/// 写入准备失败，或原写入被认证拒绝后恢复失败时使用。写入已进入业务处理时不能据此断言没有执行。
struct VerificationFailure: LocalizedError {
  let reason: APIError.TemporaryFailure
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
    guard let reason = (error as? APIError)?.temporaryFailure else { return nil }
    self.init(reason: reason, underlying: error)
  }
}

/// 只有写入的业务约定受版本影响时才需要补读。比较操作本身，不直接比较版本号。
nonisolated enum MutationRequirement: Sendable, Equatable {
  case fixed
  case subscription
  case createSubscription(String)
  case subscriptionIdentity
  case v3Download
  case downloadScope
  case downloadSettings
  case episodeTrial
  case transfer(reflink: Bool, storage: Bool, redo: Bool = false)
  case fork
  case mediaFavorite
  case watchMark(local: Bool)

  @MainActor
  func requiresVersion(for user: Token?) -> Bool {
    switch self {
    case .fixed, .fork: return false
    case .createSubscription(let type):
      // 只有分类允许、类型关闭时，新旧版本才有不同的写入权限。
      let access = AccessPolicy(user: user, version: .unknown)
      return access.canSubscribe && !access.canSubscribe(to: type)
    case .downloadScope: return user?.canRequestSuperUserEndpoints != true
    case .transfer(let reflink, let storage, let redo): return reflink || storage || redo
    default: return true
    }
  }

  @MainActor
  func validate(from original: BackendVersion, to current: BackendVersion, user: Token?) throws {
    if case .createSubscription(let type) = self {
      if current.confirmed == nil, requiresVersion(for: user) { throw APIError.backendVersionUnavailable }
      guard AccessPolicy(user: user, version: current).canSubscribe(to: type) else {
        throw APIError.requestRejected("当前账号没有这类订阅的权限")
      }
      return
    }
    if self == .fork {
      guard BackendCapabilities.capability(
        for: .forkSubscription, version: current).isAvailable
      else { throw BackendChanged.server }
      return
    }
    guard requiresVersion(for: user) else { return }
    guard current.confirmed != nil else { throw APIError.backendVersionUnavailable }
    switch self {
    case .subscription, .subscriptionIdentity:
      // 首次核实前没有可沿用的协议，补读成功后直接按本轮协议构造。
      guard original.readable != nil else { return }
      guard type(of: original.endpoints) == type(of: current.endpoints) else { throw BackendChanged.server }
      if self == .subscriptionIdentity {
        let minimum = SubscribeIdentityResetConfirmation.minimumBackendVersion
        guard original.supportsReading(minimum) == current.confirmedSupports(minimum) else { throw BackendChanged.server }
      }
    case .v3Download:
      guard current.confirmedSupports(AddDownloadViewModel.v3DownloadMinimumVersion)
      else { throw BackendChanged.server }
    case .downloadSettings:
      guard current.confirmedSupports(DownloadTaskTarget.minimumVersion),
        AccessPolicy(user: user, version: current).canManageDownloads else { throw BackendChanged.server }
      try MutationRequirement.downloadScope.validate(from: original, to: current, user: user)
    case .downloadScope:
      // 首次确认也可能把本人的任务扩大到全部任务，不能沿用原选择。
      guard AccessPolicy(user: user, version: original).downloads == AccessPolicy(user: user, version: current).downloads
      else { throw BackendChanged.downloadScope }
    case .episodeTrial:
      let access = AccessPolicy(user: user, version: current)
      let minimum = access.isAdministrator
        ? EpisodeTrialAvailability.minimumBackendVersion : EpisodeTrialAvailability.memberMinimumVersion
      guard current.confirmedSupports(minimum) else { throw BackendChanged.server }
      guard access.isAdministrator || (user != nil && access.canSubscribe(to: "电视剧")) else {
        throw APIError.requestRejected("当前账号没有订阅权限")
      }
      guard access.canAccessLibrary else {
        throw APIError.requestRejected("当前账号没有媒体库与播放权限")
      }
    case .transfer(let reflink, let storage, let redo):
      if reflink && !current.confirmedSupports(ReorganizeTransferCapability.reflinkMinimumBackendVersion) {
        throw BackendChanged.server
      }
      let minimum = ReorganizeTransferCapability.crossStorageMinimumBackendVersion
      // 整理表单在补核前已经生成，首次确认也可能改变同一路径对应的存储。
      if storage && original.supportsReading(minimum) != current.confirmedSupports(minimum) {
        throw BackendChanged.transferStorage
      }
      if redo {
        let minimum = ReorganizeTransferCapability.redoMinimumVersion
        guard original.supportsReading(minimum) == current.confirmedSupports(minimum),
          original.supportsReading("v3.0.0") == current.confirmedSupports("v3.0.0")
        else { throw BackendChanged.server }
      }
    case .watchMark(let local):
      guard AccessPolicy(user: user, version: current).canAccessLibrary,
        current.confirmedSupports(local ? APIService.localMediaServerMinimumVersion : ManualWatchMarks.minimumVersion)
      else { throw BackendChanged.server }
    case .mediaFavorite:
      guard AccessPolicy(user: user, version: current).canAccessLibrary,
        current.confirmedSupports(APIService.favoritesMinimumVersion) else { throw BackendChanged.server }
    case .fixed, .fork, .createSubscription: break
    }
  }
}
