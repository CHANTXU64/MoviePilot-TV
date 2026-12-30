/// 方法由业务语义决定。MoviePilot 的部分写操作也使用 GET，不能从方法推断能否重发。
nonisolated enum RequestSemantics: Equatable, Sendable {
  case read
  /// 写入前复核、主动刷新等必须绕过本地 HTTP 缓存的读取。
  case freshRead
  /// Local 在认证通过后建立播放会话。只允许在认证拒绝、同账号续登后重新取流。
  case openPlaybackSession
  case queryPost
  case authentication(fromLoginPage: Bool)
  case mutation(method: String)

  var isMutation: Bool {
    if case .mutation = self { return true }
    return false
  }

  /// 建立播放会话也会改变远端状态，重定向与业务写入遵守相同限制。
  var hasSideEffects: Bool { isMutation || self == .openPlaybackSession }

  var httpMethod: String {
    switch self {
    case .read, .freshRead, .openPlaybackSession: "GET"
    case .queryPost, .authentication: "POST"
    case .mutation(let method): method
    }
  }
}
