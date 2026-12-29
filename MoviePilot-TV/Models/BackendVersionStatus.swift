import Foundation

/// 设置页 Logo 下方的后端版本状态行。只在确实有事要说时返回文本，其余情况不显示。
///
/// 这里只影响展示：功能可用性仍由 `BackendCapabilities` 和登记表判断，不因为设置页多一行而改变。
nonisolated enum BackendVersionStatusText {
  static func line(
    for backendVersion: String?,
    registry: BackendCompatibilityRegistry = .current,
    edition: MoviePilotEdition = .standard
  ) -> String? {
    guard
      let raw = backendVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty,
      raw != "未知"
    else { return nil }

    // 家人用户可能不知道有 MoviePilot 服务器，文案写成“当前连接的……”，并说清可能的后果。
    let version = MoviePilotVersion(raw)?.description ?? raw
    switch registry.status(for: raw) {
    case .registered:
      return nil
    case .newerThanRegistry:
      return "当前连接的是较新的 \(edition.name) \(version)，可能有兼容性问题"
    case .unregistered:
      return "当前连接的 \(edition.name) \(version) 未经测试，可能有兼容性问题"
    case .belowMinimum:
      if edition == .lite { return "当前连接的 \(edition.name) \(version) 未经测试，可能有兼容性问题" }
      return "当前连接的 \(edition.name) \(version) 版本过低，可能有兼容性问题，建议升级"
    case .unparseable:
      return "无法识别当前连接的 \(edition.name) 版本，可能有兼容性问题"
    }
  }
}
