import CoreGraphics
import Foundation
import ImageIO
import Kingfisher
import TVServices
import UIKit
import UniformTypeIdentifiers

nonisolated enum TopShelfImageError: Error, Equatable {
  case invalidResponse
  case httpStatus(Int)
  case insecureRedirect
  case tooLarge
  case invalidImage
}

/// 请求从 https 被降级成 http：这类跳转不跟随。
nonisolated func isHTTPSDowngrade(from source: URL?, to destination: URL?) -> Bool {
  source?.scheme?.lowercased() == "https" && destination?.scheme?.lowercased() == "http"
}

nonisolated final class TopShelfImageRedirectDelegate: NSObject,
  URLSessionTaskDelegate, @unchecked Sendable
{
  private let startedProtected: Bool
  private let baseURL: String
  private let token: String?
  private let cookieHeader: @Sendable (URL) -> String?
  private let lock = NSLock()
  private var hasLeftProtectedBoundary = false
  private var blockedInsecureRedirect = false

  init(
    startedProtected: Bool,
    baseURL: String,
    token: String?,
    cookieHeader: @escaping @Sendable (URL) -> String?
  ) {
    self.startedProtected = startedProtected
    self.baseURL = baseURL
    self.token = token
    self.cookieHeader = cookieHeader
  }

  var didBlockInsecureRedirect: Bool {
    lock.lock()
    defer { lock.unlock() }
    return blockedInsecureRedirect
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let destination = request.url else {
      completionHandler(nil)
      return
    }

    if isHTTPSDowngrade(from: response.url, to: destination) {
      lock.lock()
      blockedInsecureRedirect = true
      lock.unlock()
      completionHandler(nil)
      return
    }

    lock.lock()
    let mayRetainProtection = startedProtected && !hasLeftProtectedBoundary
    let destinationIsProtected = isProtectedMoviePilotImageURL(destination, baseURL: baseURL)
    if mayRetainProtection, !destinationIsProtected {
      hasLeftProtectedBoundary = true
    }
    let shouldAuthenticate = mayRetainProtection && destinationIsProtected
    lock.unlock()

    var redirected = request
    redirected.setValue(nil, forHTTPHeaderField: "Authorization")
    redirected.setValue(nil, forHTTPHeaderField: "Cookie")
    if shouldAuthenticate {
      if let token {
        redirected.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      }
      if let cookie = cookieHeader(destination) {
        redirected.setValue(cookie, forHTTPHeaderField: "Cookie")
      }
    }
    completionHandler(redirected)
  }
}

nonisolated func isBangumiImageHost(_ value: String) -> Bool {
  let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
  return ["bgm.tv", "bangumi.tv", "bangumi.lol"].contains { domain in
    host == domain || host.hasSuffix(".\(domain)")
  }
}

nonisolated func isBangumiImageURL(_ value: String) -> Bool {
  guard let host = URLComponents(string: value)?.host else { return false }
  return isBangumiImageHost(host)
}

nonisolated func bangumiImageProxyURL(_ imageURL: String, baseURL: String) -> String {
  guard isBangumiImageURL(imageURL) else { return imageURL }
  let rawBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !rawBaseURL.isEmpty else { return imageURL }

  let candidate = rawBaseURL.contains("://") ? rawBaseURL : "https://\(rawBaseURL)"
  guard let proxyComponents = URLComponents(string: candidate),
    let proxyScheme = proxyComponents.scheme?.lowercased(),
    ["http", "https"].contains(proxyScheme),
    let proxyHost = proxyComponents.host,
    !proxyHost.isEmpty,
    proxyComponents.fragment == nil,
    let sourceComponents = URLComponents(string: imageURL),
    let sourceHost = sourceComponents.host
  else {
    return imageURL
  }

  if let query = proxyComponents.percentEncodedQuery, !query.isEmpty {
    guard let encodedImageURL = encodeURIComponent(imageURL) else { return imageURL }
    return candidate + encodedImageURL
  }

  var normalizedBaseURL = candidate
  while normalizedBaseURL.hasSuffix("/") {
    normalizedBaseURL.removeLast()
  }
  if rawBaseURL.hasSuffix("/") {
    if sourceHost.caseInsensitiveCompare(proxyHost) == .orderedSame {
      return imageURL
    }
    let query = sourceComponents.percentEncodedQuery.map { "?\($0)" } ?? ""
    return normalizedBaseURL + sourceComponents.percentEncodedPath + query
  }

  return "\(normalizedBaseURL)/\(imageURL)"
}

nonisolated func isDefaultPlaceholderImageURL(_ value: String) -> Bool {
  guard let components = URLComponents(string: value),
    let host = components.host?.lowercased()
  else {
    return false
  }

  let path = components.path.lowercased()
  let isDoubanHost = host == "doubanio.com" || host.hasSuffix(".doubanio.com")
  if isDoubanHost {
    return path.contains("movie_default") || path.contains("tv_default")
      || path.contains("personage-default") || path.contains("celebrity-default")
  }

  let isBangumiHost = isBangumiImageHost(host)
  if isBangumiHost {
    return path.contains("no_icon")
  }

  let isAniListHost = host == "anilist.co" || host.hasSuffix(".anilist.co")
  return isAniListHost && path.contains("anilistcdn") && path.hasSuffix("/default.jpg")
}

nonisolated func displayImageURL(
  _ value: String?,
  baseURL: String,
  useImageCache: Bool,
  bangumiProxyEnabled: Bool,
  bangumiImageDomain: String?
) -> URL? {
  guard let value, !value.isEmpty else {
    return nil
  }

  let lowercasedValue = value.lowercased()
  guard lowercasedValue.hasPrefix("http://") || lowercasedValue.hasPrefix("https://") else {
    return URL(string: value)
  }

  if isBangumiImageURL(value), bangumiProxyEnabled {
    let proxiedValue = bangumiImageProxyURL(value, baseURL: bangumiImageDomain ?? "")
    guard let encodedUrl = encodeURIComponent(proxiedValue) else { return nil }
    var urlString = "\(baseURL)/api/v1/system/img/1?imgurl=\(encodedUrl)"
    if useImageCache {
      urlString += "&cache=true"
    }
    return URL(string: urlString)
  }

  guard let encodedUrl = encodeURIComponent(value) else {
    return nil
  }

  if useImageCache {
    return URL(string: "\(baseURL)/api/v1/system/cache/image?url=\(encodedUrl)")
  }

  if value.contains("doubanio.com") {
    return URL(string: "\(baseURL)/api/v1/system/img/0?imgurl=\(encodedUrl)")
  }

  return URL(string: value)
}

nonisolated func isMoviePilotAPIURL(_ url: URL, baseURL: String) -> Bool {
  guard let server = URLComponents(string: baseURL),
    let target = URLComponents(url: url, resolvingAgainstBaseURL: false),
    server.scheme?.lowercased() == target.scheme?.lowercased(),
    server.host?.lowercased() == target.host?.lowercased()
  else { return false }

  let serverPort = server.port ?? (server.scheme?.lowercased() == "https" ? 443 : 80)
  let targetPort = target.port ?? (target.scheme?.lowercased() == "https" ? 443 : 80)
  guard serverPort == targetPort else { return false }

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
  guard let server = URLComponents(string: baseURL),
    let target = URLComponents(url: url, resolvingAgainstBaseURL: false)
  else { return false }
  // 反代也可能先解码再规范化；原始分段通过后，解码出的父目录段仍要拒绝。
  guard !target.path.split(separator: "/").contains("..") else { return false }
  let apiPrefix = moviePilotBasePathSegments(server.percentEncodedPath) + ["api", "v1"]
  let targetSegments = moviePilotPathSegments(target.percentEncodedPath).comparisonSegments
  return targetSegments.count > apiPrefix.count
    && targetSegments.starts(with: apiPrefix)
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

/// 两个 URL 是否指向同一路径端点：只比较原始路径段，忽略 query 和结尾斜杠。
nonisolated func isSameURLPath(_ lhs: URL, _ rhs: URL) -> Bool {
  guard let left = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
    let right = URLComponents(url: rhs, resolvingAgainstBaseURL: false)
  else { return false }
  return moviePilotPathSegments(left.percentEncodedPath).comparisonSegments
    == moviePilotPathSegments(right.percentEncodedPath).comparisonSegments
}

nonisolated func isProtectedMoviePilotImageURL(_ url: URL, baseURL: String) -> Bool {
  guard isMoviePilotAPIURL(url, baseURL: baseURL),
    let server = URLComponents(string: baseURL),
    let target = URLComponents(url: url, resolvingAgainstBaseURL: false)
  else { return false }

  let apiPrefix = moviePilotBasePathSegments(server.percentEncodedPath) + ["api", "v1"]
  let targetSegments = moviePilotPathSegments(target.percentEncodedPath).comparisonSegments
  let imagePrefix = apiPrefix + ["system", "img"]
  if targetSegments.count > imagePrefix.count, targetSegments.starts(with: imagePrefix) {
    return true
  }
  return targetSegments == apiPrefix + ["system", "cache", "image"]
}

nonisolated func encodeURIComponent(_ value: String) -> String? {
  let allowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
  return value.addingPercentEncoding(withAllowedCharacters: allowed)
}

nonisolated enum TopShelfImageLoader {
  /// 字节消费和 ImageIO 工作离开 MainActor，避免更新主屏推荐占住详情页交互。
  @concurrent
  static func downloadTopShelfImage(
    request: URLRequest,
    transport: URLSession,
    redirectDelegate: TopShelfImageRedirectDelegate,
    maximumBytes: Int,
    maximumPixels: Int
  ) async throws -> TopShelfImageResource {
    let (bytes, response) = try await transport.bytes(for: request, delegate: redirectDelegate)
    defer { bytes.task.cancel() }
    if redirectDelegate.didBlockInsecureRedirect {
      throw TopShelfImageError.insecureRedirect
    }
    guard let httpResponse = response as? HTTPURLResponse else {
      throw TopShelfImageError.invalidResponse
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      throw TopShelfImageError.httpStatus(httpResponse.statusCode)
    }
    if httpResponse.expectedContentLength > Int64(maximumBytes) {
      throw TopShelfImageError.tooLarge
    }

    var data = Data()
    data.reserveCapacity(
      min(maximumBytes, max(0, Int(httpResponse.expectedContentLength)))
    )
    for try await byte in bytes {
      if data.count >= maximumBytes {
        bytes.task.cancel()
        throw TopShelfImageError.tooLarge
      }
      data.append(byte)
    }
    try Task.checkCancellation()
    return try originalImage(from: data, maximumPixels: maximumPixels)
  }

  static let cardShape: TVTopShelfSectionedItem.ImageShape = .hdtv
  static var cardSize: CGSize { TVTopShelfSectionedContent.imageSize(for: cardShape) }

  /// 只读下载数据的编码格式和尺寸，不展开原图像素。
  static func originalImage(from data: Data, maximumPixels: Int = 40_000_000) throws
    -> TopShelfImageResource
  {
    guard !data.isEmpty,
      let source = CGImageSourceCreateWithData(
        data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      let type = CGImageSourceGetType(source),
      let fileExtension = UTType(type as String)?.preferredFilenameExtension,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
      width.intValue > 0, height.intValue > 0
    else { throw TopShelfImageError.invalidImage }
    guard maximumPixels > 0, width.intValue <= maximumPixels / height.intValue else {
      throw TopShelfImageError.tooLarge
    }
    return TopShelfImageResource(data: data, fileExtension: fileExtension)
  }

  /// 两份图片分别从下载数据直接降采样，不展开原图或把原图写入缓存。
  @concurrent
  static func prepareImages(from data: Data) async throws -> (
    card: TopShelfImageResource, background: TopShelfImageResource
  ) {
    try Task.checkCancellation()
    _ = try originalImage(from: data)
    let card = try downsampleImage(from: data, size: cardSize, scale: 2, quality: 0.86)
    try Task.checkCancellation()
    let edge = MediaDetailImageSizing.longEdgePixels
    let background = try downsampleImage(
      from: data, size: CGSize(width: edge, height: edge), scale: 1, quality: 0.9)
    return (card, background)
  }

  private static func downsampleImage(
    from data: Data, size: CGSize, scale: CGFloat, quality: CGFloat
  ) throws -> TopShelfImageResource {
    return try autoreleasepool {
      let processor = DownsamplingImageProcessor(size: size)
      guard
        let image = processor.process(
          item: .data(data), options: KingfisherParsedOptionsInfo([.scaleFactor(scale)])),
        let encoded = image.jpegData(compressionQuality: quality)
      else { throw TopShelfImageError.invalidImage }
      return TopShelfImageResource(data: encoded, fileExtension: "jpg")
    }
  }
}

nonisolated func appendPercentEncodedQueryParams(
  to components: inout URLComponents,
  params: [String: String?]
) {
  // 按参数名排序：同一组参数总拼成同一个地址，以完整地址为键的缓存和日志才稳定。
  let additions = params.sorted { $0.key < $1.key }.compactMap { name, value -> String? in
    guard let value,
      let encodedName = encodeURIComponent(name),
      let encodedValue = encodeURIComponent(value)
    else {
      return nil
    }
    return "\(encodedName)=\(encodedValue)"
  }
  guard !additions.isEmpty else { return }
  let suffix = additions.joined(separator: "&")
  if let existing = components.percentEncodedQuery, !existing.isEmpty {
    components.percentEncodedQuery = existing + "&" + suffix
  } else {
    components.percentEncodedQuery = suffix
  }
}
