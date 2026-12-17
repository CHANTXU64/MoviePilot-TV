/// 只判定 /user/current 对主凭据的结论。登录、归属接口和资源 Cookie 各有自己的拒绝规则。
enum CredentialRejection: Equatable {
  case credentialRejected
  case businessRejected
  case noConclusion

  init(currentUser challenge: MPAuthenticationChallenge, policy: AccessPolicy) {
    switch challenge.statusCode {
    case 401:
      // 各版本均以 Bearer 质询为准。反代的 Basic 认证和错误页不能触发密码登录。
      self = challenge.carriesBearerChallenge ? .credentialRejected : .noConclusion
    case 403 where policy.distinguishesForbidden:
      self = .businessRejected
    case 403:
      // v2 的令牌拒绝与权限不足共用 403。版本未知或待核实时也需要兼容。
      self = challenge.messages.contains(where: Self.isLegacyRejection) ? .credentialRejected : .noConclusion
    default:
      self = .noConclusion
    }
  }

  private static func isLegacyRejection(_ message: String) -> Bool {
    let normalized = message.lowercased()
    return [
      "not authenticated", "token校验不通过", "authentication token not found",
      "用户不存在", "user does not exist", "使用者不存在", "用户未激活",
    ].contains { normalized.contains($0) }
  }
}
