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
  case authenticationRejected(Int)
  case tooLarge
  case invalidImage
}

/// 插件和 CDN 可以跨主机、跨协议跳转。只有一直留在 MoviePilot 受保护图片路径内才保留凭据。
/// 受保护图片从 MoviePilot 服务器发出的跳转不降到 http。
nonisolated final class ImageRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let baseURL: String
  private let token: String?
  private let cookieHeader: @Sendable (URL) -> String?
  private let lock = NSLock()
  private let startedProtected: Bool
  private var mayAuthenticate: Bool
  private let serverHost: String?
  // 每个下载任务只在发放 Cookie 的第三方主机内复用，不写入 MoviePilot 会话。
  private var siteCookies: [String: ResourceCookieVault] = [:]

  init(
    startedProtected: Bool, baseURL: String, token: String? = nil,
    cookieHeader: @escaping @Sendable (URL) -> String?
  ) {
    self.startedProtected = startedProtected
    mayAuthenticate = startedProtected
    serverHost = URL(string: baseURL)?.host?.lowercased()
    self.baseURL = baseURL
    self.token = token
    self.cookieHeader = cookieHeader
  }

  func isProtectedResponse(_ response: HTTPURLResponse) -> Bool {
    guard let url = response.url,
      moviePilotImageEndpointSegments(url, baseURL: baseURL, allowSchemeChange: true) != nil else { return false }
    return lock.withLock { mayAuthenticate }
  }

  static func publicRequest(_ request: URLRequest) -> URLRequest? {
    guard let url = request.url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme)
    else { return nil }
    var redirected = request
    redirected.httpShouldHandleCookies = false
    redirected.setValue(nil, forHTTPHeaderField: "Authorization")
    redirected.setValue(nil, forHTTPHeaderField: "Cookie")
    return redirected
  }

  func adjustedRequest(_ request: URLRequest, response: HTTPURLResponse) -> URLRequest? {
    guard var redirected = Self.publicRequest(request), let destination = redirected.url else { return nil }
    // 图片代理地址里可能带着 Plex 等媒体服务器的令牌。反代降级时改端口、去前缀或换主机都可能原样带上，
    // 去掉认证头也会明文发出。MoviePilot 的图片接口自己不发跳转，这类降级只来自反代；
    // 跳到第三方之后，由第三方发出的降级照常跟随。
    if startedProtected, let source = response.url, source.host?.lowercased() == serverHost,
      isHTTPSDowngrade(from: source, to: destination)
    {
      return nil
    }
    lock.lock()
    defer { lock.unlock() }
    if mayAuthenticate,
      moviePilotImageEndpointSegments(destination, baseURL: baseURL, allowSchemeChange: true) != nil
    {
      if let token { redirected.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
      redirected.setValue(cookieHeader(destination), forHTTPHeaderField: "Cookie")
      return redirected
    }

    // 保护范围内的响应不能为站外跳转发放 Cookie，绕回服务器也不恢复认证。
    if !mayAuthenticate, let source = response.url, let host = source.host?.lowercased(),
      host != serverHost, response.value(forHTTPHeaderField: "Set-Cookie") != nil
    {
      let vault = siteCookies[host] ?? ResourceCookieVault()
      vault.update(from: response, for: source)
      siteCookies[host] = vault
    }
    mayAuthenticate = false
    if let host = destination.host?.lowercased(), host != serverHost {
      redirected.setValue(siteCookies[host]?.cookieHeader(for: destination), forHTTPHeaderField: "Cookie")
    }
    return redirected
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(adjustedRequest(request, response: response))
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

nonisolated func encodeURIComponent(_ value: String) -> String? {
  let allowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
  return value.addingPercentEncoding(withAllowedCharacters: allowed)
}

/// App 和扩展分别解析各自的图片地址，按同一顺序选图。
nonisolated struct TopShelfImageSources {
  struct Backdrop {
    let url: URL
    var reduced: URL? = nil
  }

  let backdrops: [Backdrop]
  let posters: [URL?]
  let detailFailed: Bool
}

extension TopShelfResourcePreparation {
  nonisolated(nonsending) func prepareCard(
    identifier: String, title: String, displayURL: URL,
    previous: TopShelfSnapshot?, at date: Date, cacheKeyPrefix: String,
    sources: (_ rechecking: Bool) async throws -> TopShelfImageSources,
    authenticationFailed: (Error) -> Bool,
    fetch: (URL) async throws -> TopShelfImageResource
  ) async throws -> TopShelfSnapshotItem? {
    func item(_ path: String, retry: Bool = false, nextCheck: Date? = nil) -> TopShelfSnapshotItem {
      TopShelfSnapshotItem(
        identifier: identifier, title: title, imageRelativePath: path, displayURL: displayURL,
        needsImageRetry: retry ? true : nil, nextBackdropCheck: nextCheck)
    }

    let prior = previous?.items.first { $0.identifier == identifier }
    let rechecking = prior?.needsImageRetry == true || prior?.isBackdropCheckDue(at: date) == true
    var existingPoster: String?
    if let prior, try retainImage(prior) {
      if !rechecking { return item(prior.imageRelativePath, nextCheck: prior.nextBackdropCheck) }
      existingPoster = prior.imageRelativePath
    }

    let images = try await sources(rechecking)
    var attempted = Set<URL>()
    var lastError: Error?
    var hadTransientFailure = false
    nonisolated(nonsending) func download(_ url: URL) async throws -> String? {
      try Task.checkCancellation()
      guard attempted.insert(url).inserted else { return nil }
      let image: TopShelfImageResource
      do {
        image = try await fetch(url)
      } catch {
        try Task.checkCancellation()
        if error is CancellationError || authenticationFailed(error) { throw error }
        lastError = error
        if error as? TopShelfImageError != .tooLarge { hadTransientFailure = true }
        return nil
      }
      try Task.checkCancellation()
      return try writeImage(image, cacheKey: cacheKeyPrefix + url.absoluteString)
    }

    for backdrop in images.backdrops {
      guard !attempted.contains(backdrop.url) else { continue }
      if let path = try await download(backdrop.url) { return item(path) }
      if lastError as? TopShelfImageError == .tooLarge, let reduced = backdrop.reduced,
        let path = try await download(reduced)
      {
        return item(path)
      }
    }

    // 只有海报可用时，缺横图和横图超限都等六小时复查，临时失败才提早补图。
    let retry = images.detailFailed || hadTransientFailure
    let nextCheck = retry ? nil : date.addingTimeInterval(TopShelfSnapshot.freshness)
    if let existingPoster { return item(existingPoster, retry: retry, nextCheck: nextCheck) }
    for poster in images.posters.compactMap({ $0 }) {
      if let path = try await download(poster) { return item(path, retry: retry, nextCheck: nextCheck) }
    }
    if let lastError { throw lastError }
    return nil
  }
}

nonisolated enum TopShelfImageLoader {
  /// 字节消费和 ImageIO 工作离开 MainActor，避免更新主屏推荐占住详情页交互。
  @concurrent
  static func downloadTopShelfImage(
    request: URLRequest,
    transport: URLSession,
    redirectDelegate: ImageRedirectDelegate,
    maximumBytes: Int,
    maximumPixels: Int
  ) async throws -> TopShelfImageResource {
    let (bytes, response) = try await transport.bytes(for: request, delegate: redirectDelegate)
    defer { bytes.task.cancel() }
    guard let httpResponse = response as? HTTPURLResponse else {
      throw TopShelfImageError.invalidResponse
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      if [401, 403].contains(httpResponse.statusCode), redirectDelegate.isProtectedResponse(httpResponse) {
        throw TopShelfImageError.authenticationRejected(httpResponse.statusCode)
      }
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

  /// 从下载数据直接降采样到卡片尺寸，不展开原图或把原图写入缓存。
  @concurrent
  static func cardImage(from data: Data) async throws -> TopShelfImageResource {
    try Task.checkCancellation()
    _ = try originalImage(from: data)
    return try downsampleImage(from: data, size: cardSize, scale: 2, quality: 0.86)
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
