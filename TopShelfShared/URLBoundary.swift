import Foundation
import os

/// 每个 API 任务有自己的跳转次数限制。系统回传的 URL 可能已被规范化，不能用来判断跳数。
nonisolated struct APIRedirectLimit: Sendable {
  private let used = OSAllocatedUnfairLock(initialState: false)

  func claim() -> Bool {
    used.withLock { used in
      guard !used else { return false }
      used = true
      return true
    }
  }
}

/// 同一服务器，不分协议。保留相同端口，也接受两种协议各自的默认端口。能否跟随协议变化由 `isAPIAddressNormalization` 决定。
nonisolated func isSameAPIServer(_ target: URL, as server: URL) -> Bool {
  guard let host = server.host?.lowercased(), !host.isEmpty, target.host?.lowercased() == host,
    target.user == nil, target.password == nil,
    let sourceScheme = server.scheme?.lowercased(), let targetScheme = target.scheme?.lowercased(),
    ["http", "https"].contains(sourceScheme), ["http", "https"].contains(targetScheme)
  else { return false }
  let sourceDefault = sourceScheme == "https" ? 443 : 80
  let targetDefault = targetScheme == "https" ? 443 : 80
  let sourcePort = server.port ?? sourceDefault
  let targetPort = target.port ?? targetDefault
  return sourcePort == targetPort || (sourcePort == sourceDefault && targetPort == targetDefault)
}

nonisolated func isMoviePilotAPIURL(_ url: URL, baseURL: String) -> Bool {
  guard let server = URL(string: baseURL), isSameAPIServer(url, as: server) else { return false }
  return isMoviePilotAPIPath(url, baseURL: baseURL)
}

/// 按 RFC 3986 的原始路径段拆 MoviePilot 路径：`%2F` 等保留字符留在段内，不当分隔符；
/// 比较用的段只还原 unreserved 字符的百分号编码（`%61pi` 等同 `api`）。
nonisolated struct MoviePilotPathSegments {
  /// 原始编码段，用来拼地址建议里的前缀。
  let raw: [String]
  /// 比较用段：除 unreserved 百分号编码还原外，其余百分号编码统一成大写十六进制。
  let normalized: [String]

  /// 路径边界和端点比较用的段：`URL.path` 会去掉结尾斜杠，比较时也忽略结尾空段。
  var comparisonSegments: [String] {
    var result = normalized
    while result.last == "" {
      result.removeLast()
    }
    return result
  }
}

/// 取出路径段；去掉路径开头的一个字面 `/`，保留结尾空段（尾斜杠仍表示后面还有分隔符）。
nonisolated func moviePilotPathSegments(_ percentEncodedPath: String) -> MoviePilotPathSegments {
  let body = percentEncodedPath.hasPrefix("/")
    ? String(percentEncodedPath.dropFirst()) : percentEncodedPath
  guard !body.isEmpty else { return MoviePilotPathSegments(raw: [], normalized: []) }
  let raw = body.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
  return MoviePilotPathSegments(raw: raw, normalized: raw.map(normalizedMoviePilotPathSegment))
}

/// 只还原百分号编码的 unreserved 字符（RFC 3986 §2.2）；`%2F` 等保留字符仍是段内数据。
nonisolated func normalizedMoviePilotPathSegment(_ segment: String) -> String {
  var result = String.UnicodeScalarView()
  let scalars = segment.unicodeScalars
  var index = scalars.startIndex
  while index < scalars.endIndex {
    let scalar = scalars[index]
    if scalar == "%", let (byte, next) = moviePilotPercentByte(in: scalars, at: index) {
      if let unreserved = moviePilotUnreservedScalar(byte) {
        result.append(unreserved)
      } else {
        result.append("%")
        result.append(moviePilotHexScalar(byte >> 4))
        result.append(moviePilotHexScalar(byte & 0x0F))
      }
      index = next
      continue
    }
    result.append(scalar)
    index = scalars.index(after: index)
  }
  return String(result)
}

nonisolated private func moviePilotPercentByte(
  in scalars: String.UnicodeScalarView, at percent: String.Index
) -> (UInt8, String.Index)? {
  let first = scalars.index(after: percent)
  guard first < scalars.endIndex else { return nil }
  let second = scalars.index(after: first)
  guard second < scalars.endIndex,
    let high = moviePilotHexValue(scalars[first]), let low = moviePilotHexValue(scalars[second])
  else { return nil }
  return (UInt8(high * 16 + low), scalars.index(after: second))
}

nonisolated private func moviePilotHexValue(_ scalar: UnicodeScalar) -> Int? {
  switch scalar.value {
  case 48...57: Int(scalar.value - 48)
  case 65...70: Int(scalar.value - 55)
  case 97...102: Int(scalar.value - 87)
  default: nil
  }
}

nonisolated private func moviePilotUnreservedScalar(_ byte: UInt8) -> UnicodeScalar? {
  switch byte {
  case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
    UnicodeScalar(byte)
  default:
    nil
  }
}

nonisolated private func moviePilotHexScalar(_ nibble: UInt8) -> UnicodeScalar {
  UnicodeScalar(nibble < 10 ? 48 + nibble : 55 + nibble)
}

/// 配置地址（含反代前缀）的比较用路径段；去掉首尾字面 `/`，内部段仍按同一规则规范化。
nonisolated private func moviePilotBasePathSegments(_ percentEncodedPath: String) -> [String] {
  let trimmed = percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  guard !trimmed.isEmpty else { return [] }
  return trimmed.split(separator: "/", omittingEmptySubsequences: false)
    .map { normalizedMoviePilotPathSegment(String($0)) }
}

/// 路径是否在配置地址（含反向代理前缀）的 `/api/v1/` 下。前缀规则只写在这里，
/// 主 API 通道判断「只是把 http 换成 https」时也复用它。按原始路径段比较，编码斜杠不当分隔符。
nonisolated func isMoviePilotAPIPath(_ url: URL, baseURL: String) -> Bool {
  moviePilotEndpointSegments(url, baseURL: baseURL) != nil
}

/// 去掉反代前缀和 /api/v1 后的相对端点。只判断路径，服务器校验由 isMoviePilotAPIURL 负责。
nonisolated func moviePilotEndpointSegments(_ url: URL, baseURL: String) -> [String]? {
  guard let server = URLComponents(string: baseURL),
    let target = URLComponents(url: url, resolvingAgainstBaseURL: false)
  else { return nil }
  // 反代也可能先解码再规范化；原始分段通过后，解码出的父目录段仍要拒绝。
  guard !target.path.split(separator: "/").contains("..") else { return nil }
  let apiPrefix = moviePilotBasePathSegments(server.percentEncodedPath) + ["api", "v1"]
  let targetSegments = moviePilotPathSegments(target.percentEncodedPath).comparisonSegments
  guard targetSegments.count > apiPrefix.count, targetSegments.starts(with: apiPrefix) else { return nil }
  return Array(targetSegments.dropFirst(apiPrefix.count))
}

/// 配置地址含反向代理前缀时，目标路径是否仍在该前缀下；根路径部署接受任意路径。
/// 按原始路径段比较，编码斜杠仍当段内数据；解码后出现的父目录段不能算仍在边界内。
nonisolated func isWithinConfiguredBasePath(_ url: URL, baseURL: URL) -> Bool {
  guard let server = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
    let target = URLComponents(url: url, resolvingAgainstBaseURL: false)
  else { return false }
  guard !target.path.split(separator: "/").contains("..") else { return false }

  let baseSegments = moviePilotBasePathSegments(server.percentEncodedPath)
  guard !baseSegments.isEmpty else { return true }
  return moviePilotPathSegments(target.percentEncodedPath).comparisonSegments.starts(with: baseSegments)
}

/// 从 https 换成 http，后面的请求会明文发出。
nonisolated func isHTTPSDowngrade(from source: URL, to target: URL) -> Bool {
  source.scheme?.lowercased() == "https" && target.scheme?.lowercased() == "http"
}

/// 可以跟随的地址规范化。API 请求都带着密码、令牌或媒体服务器密钥，可以升到 https，不能降到 http。
nonisolated func isAPIAddressNormalization(from lhs: URL, to rhs: URL) -> Bool {
  !isHTTPSDowngrade(from: lhs, to: rhs) && isSameAPIEndpointRewrite(from: lhs, to: rhs)
}

/// 同一服务器的原端点换了写法：协议、主机大小写、默认端口或路径。查询串可能指定账号、下载器或季号，连重复参数和编码也要原样保留。
nonisolated func isSameAPIEndpointRewrite(from lhs: URL, to rhs: URL) -> Bool {
  guard isSameAPIServer(rhs, as: lhs),
    let left = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
    let right = URLComponents(url: rhs, resolvingAgainstBaseURL: false),
    left.percentEncodedQuery == right.percentEncodedQuery,
    left.scheme != right.scheme || left.host != right.host || left.port != right.port
      || left.percentEncodedPath != right.percentEncodedPath
  else { return false }
  return moviePilotPathSegments(left.percentEncodedPath).comparisonSegments
    == moviePilotPathSegments(right.percentEncodedPath).comparisonSegments
}

nonisolated func isProtectedMoviePilotImageURL(_ url: URL, baseURL: String) -> Bool {
  moviePilotImageEndpointSegments(url, baseURL: baseURL) != nil
}

/// 插件给出的首个地址必须同源。已认证的图片才允许跟随同一服务器的协议切换；从 MoviePilot 服务器降到 http 的跳转由 `ImageRedirectDelegate` 拒绝。
nonisolated func moviePilotImageEndpointSegments(
  _ url: URL, baseURL: String, allowSchemeChange: Bool = false
) -> [String]? {
  guard let server = URL(string: baseURL), isSameAPIServer(url, as: server),
    allowSchemeChange || url.scheme?.lowercased() == server.scheme?.lowercased(),
    let endpoint = moviePilotEndpointSegments(url, baseURL: baseURL)
  else { return nil }
  if endpoint.count > 2 && endpoint.starts(with: ["system", "img"]) { return endpoint }
  return endpoint == ["system", "cache", "image"] || endpoint == ["mediaserver", "chapter-image"] ? endpoint : nil
}
