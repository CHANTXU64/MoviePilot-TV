import Foundation

nonisolated enum APIError: Error {
  case invalidURL
  case networkError(Error)
  case decodingError(Error)
  case serverMessage(String)
  /// 502/503/504 可由反向代理在源站仍继续处理时返回，不是业务终态。
  case gatewayStatus(Int, String)
  /// 跳转越过配置边界，或会改变用户确认的操作。
  case untrustedRedirect(RedirectFailure)
  case authenticationChallenge(statusCode: Int, message: String?)
  /// 业务拒绝。由后端版本约定或当前用户探测确认，不能据此判定会话失效。
  case confirmedForbidden(statusCode: Int, message: String?)
  case credentialsRejected
  case mfaUnsupported
  /// 本机没有保存可登录的用户名或密码，请求还没发出就失败。
  case credentialsUnavailable
  case unauthorized
  /// 本轮尚未确认后端版本，只有历史版本也无法确定本次写入的协议、范围或副作用。
  case backendVersionUnavailable
  case unknown
}

extension APIError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .invalidURL:
      return "无效的请求地址"
    case .networkError(let error):
      return error.localizedDescription
    case .decodingError:
      return "响应解析失败"
    case .serverMessage(let message), .gatewayStatus(_, let message):
      return message
    case .untrustedRedirect(let failure):
      return failure.message
    case .authenticationChallenge(let statusCode, let message),
      .confirmedForbidden(let statusCode, let message):
      return trimmedNonEmpty([message]) ?? "HTTP \(statusCode)"
    case .credentialsRejected:
      return "用户名或密码错误"
    case .mfaUnsupported:
      return "当前账号已开启 MFA，TV 端暂不支持"
    case .credentialsUnavailable:
      return "未找到保存的凭据"
    case .unauthorized:
      return "登录已失效"
    case .backendVersionUnavailable:
      return "无法确认 MoviePilot 版本，这次操作没有执行。请检查服务器版本和网络连接。"
    case .unknown:
      return "未知错误"
    }
  }
}

/// 开流失败且认证恢复没能收尾。这不是普通断流：搜索层不能靠降级重搜再打一次同一个 401。
nonisolated struct AuthenticationRecoveryFailure: Error, LocalizedError, Sendable {
  /// 沿用底层失败原因，用户看到的文字不变。
  let message: String

  var errorDescription: String? { message }
}

/// MoviePilot 和媒体服务器的跳转错误都保留原始拒绝原因和写入结果。
nonisolated struct RedirectFailure: Equatable, Sendable {
  let reason: RedirectRefusal
  let writeUnconfirmed: Bool

  var message: String {
    let warning = "操作可能已经生效。请先检查操作结果，避免重复提交。"
    let advice: String
    switch reason {
    case .unsafeReplay:
      return "服务器返回了重定向，" + warning
    case .httpsUpgrade(let address):
      advice = writeUnconfirmed
        ? "服务器要求使用 HTTPS，请退出登录，在登录页将服务器地址改为 \(address)。"
        : "服务器使用 https，请把服务器地址改成 \(address) 后重试"
    case .httpsDowngrade:
      advice = "服务器要求改用不加密的 HTTP 连接，已拒绝。请检查反向代理配置。"
    case .redirectLoop:
      advice = "服务器反复跳转，已停止请求。请检查服务器地址或反向代理配置。"
    case .endpointChanged:
      advice = "服务器要求更改接口或请求参数，已拒绝跳转。请检查服务器地址或反向代理配置。"
    case .postBodyRequired:
      advice = "服务器要求改用 GET，无法保留请求内容。请检查服务器地址或反向代理配置。"
    case .proxyPrefix(let address):
      advice = writeUnconfirmed
        ? "服务器使用了反向代理前缀，请核对服务器地址 \(address)。"
        : "服务器使用了反向代理前缀，请将服务器地址改为 \(address) 后重试。"
    case .nonAPIPath(let location):
      advice = "服务器把这个请求重定向到了别的路径（\(location)），请检查服务器地址是否缺少反向代理前缀"
    case .differentOrigin(let origin) where origin.hasPrefix("http://"):
      advice = "服务器要求跳转到其他 HTTP 地址，已拒绝。请核对服务器地址，优先使用 HTTPS。"
    case .differentOrigin(let origin):
      let action = writeUnconfirmed ? "请核对服务器地址。" : "如果这就是你的服务器地址，请改成它后重试"
      advice = "服务器要求跳转到其他地址（\(origin)），已拒绝。" + action
    case .mediaServerChanged:
      advice = "跳转目标不属于当前媒体服务器，请检查 MoviePilot 中的媒体服务器地址。"
    case .mediaServerPrefixChanged:
      advice = "跳转超出了媒体服务器的反向代理路径，请检查反向代理前缀。"
    case .mediaServerDowngrade:
      advice = "媒体服务器要求改用不加密的 HTTP 连接，已拒绝。请检查媒体服务器的反向代理配置。"
    case .unknown:
      advice = "无法确认服务器的跳转地址，已拒绝跳转。请检查服务器地址或反向代理配置。"
    }
    return writeUnconfirmed ? warning + advice : advice
  }
}

extension APIError {
  /// 配置问题由用户处理，不能按临时网络故障反复重试。其他错误保留各业务原有的恢复策略。
  var configurationFailure: RedirectRefusal? {
    guard case .untrustedRedirect(let failure) = self else { return nil }
    return failure.reason
  }

  var isUnconfirmedWrite: Bool {
    guard case .untrustedRedirect(let failure) = self else { return false }
    return failure.writeUnconfirmed
  }

  static func failureText(_ error: Error?, fallback: String, prefix: String = "") -> String {
    if let failure = error as? VerificationFailure { return prefix + failure.localizedDescription }
    if let changed = error as? BackendChanged { return prefix + changed.localizedDescription }
    if let pending = error as? OwnershipUnconfirmed { return prefix + pending.localizedDescription }
    if let pending = error as? EpisodeTrialRecordsUnavailable { return prefix + pending.localizedDescription }
    guard let error = error as? APIError else { return fallback }
    if case .backendVersionUnavailable = error { return prefix + error.localizedDescription }
    return error.configurationFailure == nil ? fallback : prefix + error.localizedDescription
  }
}
