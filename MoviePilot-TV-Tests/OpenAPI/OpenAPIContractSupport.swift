import Foundation

@testable import MoviePilot_TV

enum OpenAPIContractSupport {
  static func repositoryRoot(from filePath: String = #filePath) -> URL? {
    var url = URL(fileURLWithPath: filePath).deletingLastPathComponent()
    while url.path != "/" {
      if FileManager.default.fileExists(
        atPath: url.appendingPathComponent("MoviePilot-TV.xcodeproj").path
      ) {
        return url
      }
      url.deleteLastPathComponent()
    }
    return nil
  }

  static func fixtureURL(_ name: String, from filePath: String = #filePath) -> URL? {
    repositoryRoot(from: filePath)?
      .appendingPathComponent("MoviePilot-TV-Tests/OpenAPI/Fixtures/\(name)")
  }

  static func loadData(_ name: String, from filePath: String = #filePath) throws -> Data {
    guard let url = fixtureURL(name, from: filePath) else {
      throw OpenAPIDocumentError.unsupported("无法定位仓库根目录")
    }
    return try Data(contentsOf: url)
  }

  static func loadDocument(_ name: String, from filePath: String = #filePath) throws -> OpenAPIDocument {
    try OpenAPIDocument.parse(data: loadData(name, from: filePath))
  }

  static func loadExceptions(from filePath: String = #filePath) throws -> [OpenAPIException] {
    let data = try loadData("openapi-exceptions.json", from: filePath)
    return try OpenAPIExceptionStore.load(from: data)
  }

}

enum TVAPIContractSourceScanner {
  /// 扫描的 APIService 源码：按领域拆成的扩展文件（含子目录）都要纳入，搬走接口不会让契约覆盖静默失效。
  static func repositoryAPIServiceFiles(from filePath: String = #filePath) -> [URL] {
    guard let root = OpenAPIContractSupport.repositoryRoot(from: filePath) else { return [] }
    let servicesDirectory = root.appendingPathComponent("MoviePilot-TV/Services")
    guard let relativePaths = try? FileManager.default.subpathsOfDirectory(atPath: servicesDirectory.path)
    else { return [] }
    return relativePaths
      .map { (path: $0, name: ($0 as NSString).lastPathComponent) }
      .filter { $0.name.hasPrefix("APIService") && $0.name.hasSuffix(".swift") }
      .sorted { $0.path < $1.path }
      .map { servicesDirectory.appendingPathComponent($0.path) }
  }

  static func coverageGaps(from filePath: String = #filePath) -> [OpenAPICoverageGap] {
    // 源码读不到时不能静默当成“没有生产入口”，否则搬走或改名后契约覆盖会无声丢失。
    func unscanned(_ path: String, _ message: String) -> OpenAPICoverageGap {
      OpenAPICoverageGap(kind: .sourceUnregistered, operationID: path, message: message)
    }
    guard let root = OpenAPIContractSupport.repositoryRoot(from: filePath) else {
      return [unscanned(filePath, "无法定位仓库根目录，生产入口扫描没有执行")]
    }
    let serviceFiles = repositoryAPIServiceFiles(from: filePath)
    guard !serviceFiles.isEmpty else {
      return [unscanned("MoviePilot-TV/Services/APIService*.swift", "无法读取 APIService 源码文件，生产入口扫描没有执行")]
    }
    let files =
      serviceFiles + [
        root.appendingPathComponent("MoviePilot-TV/ViewModels/ExploreViewModel.swift"),
        root.appendingPathComponent("MoviePilot-TV/ViewModels/RecommendViewModel.swift"),
      ]
    var gaps: [OpenAPICoverageGap] = []
    var literals: Set<String> = []
    var explicitMethods: [String: Set<String>] = [:]
    for file in files {
      guard let source = try? String(contentsOf: file, encoding: .utf8) else {
        gaps.append(unscanned(file.path, "源码文件读不出来，这个文件没有扫描"))
        continue
      }
      literals.formUnion(extractPathLiterals(from: source))
      // 路径和请求语义直接相邻时还要核对方法，防止同路径的 DELETE 掩盖新增的 PATCH。
      let pattern = #/endpoint:\s*"(\/[^"\n]+)"\s*,\s*semantics:\s*(?:[\w.]+\s*\?\s*)?(?:\.mutation\(method:\s*"([A-Z]+)"|\.queryPost\b)/#
      for match in source.matches(of: pattern) {
        let (_, path, method) = match.output
        explicitMethods[String(path), default: []].insert(method.map(String.init) ?? "POST")
      }
    }

    for literal in literals.sorted() {
      if shouldIgnore(literal) { continue }
      if isCatalogued(literal) {
        for method in (explicitMethods[literal] ?? []).sorted() where !isCatalogued(literal, method: method) {
          gaps.append(unscanned("\(method) \(literal)", "路径已登记，但缺少生产入口使用的 HTTP 方法"))
        }
        continue
      }
      gaps.append(
        OpenAPICoverageGap(
          kind: .sourceUnregistered,
          operationID: literal,
          message: "生产入口出现该路径，但 OpenAPI 目录未登记"
        )
      )
    }
    return gaps
  }

  static func extractPathLiterals(from source: String) -> Set<String> {
    var result: Set<String> = []
    let pattern = #""(/[^"\n]*)""#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(source.startIndex..., in: source)
    for match in regex.matches(in: source, range: range) {
      guard let swiftRange = Range(match.range(at: 1), in: source) else { continue }
      result.insert(String(source[swiftRange]))
    }
    return result
  }

  static func normalizeSourcePath(_ raw: String) -> String {
    var value = raw
    value = value.replacingOccurrences(
      of: #"\\\([^)]*\)"#,
      with: "{param}",
      options: .regularExpression
    )
    if let query = value.firstIndex(of: "?") {
      value = String(value[..<query])
    }
    return OpenAPIPathIndex.normalizeAPIPath(value)
  }

  private static func shouldIgnore(_ raw: String) -> Bool {
    let normalized = normalizeSourcePath(raw)
    if TVAPIContractCatalog.sourceLiteralIgnore.contains(raw)
      || TVAPIContractCatalog.sourceLiteralIgnore.contains(normalized)
    {
      return true
    }
    if normalized == "/" || normalized == "/api/v1" { return true }
    if normalized.hasPrefix("/t/p/") { return true }
    if normalized == "/{param}" || normalized == "/{param}/"
      || normalized == "/{param}/api/v1"
    {
      return true
    }
    if raw.contains("browse/media") { return true }
    if !normalized.hasPrefix("/") { return true }
    if normalized.split(separator: "/").count <= 1 && !normalized.hasSuffix("/") {
      return true
    }
    return false
  }

  private static func isCatalogued(_ raw: String, method: String? = nil) -> Bool {
    let normalized = normalizeSourcePath(raw)
    let mapped = mappedTemplates(from: raw)
    return TVAPIContractCatalog.operations.contains { operation in
      guard method == nil || operation.method == method else { return false }
      return OpenAPIPathIndex.templatesMatch(operation.pathTemplate, normalized)
        || concreteSettingPathMatches(catalog: operation.pathTemplate, source: normalized)
        || mapped.contains { OpenAPIPathIndex.templatesMatch(operation.pathTemplate, $0) }
    }
  }

  private static func concreteSettingPathMatches(catalog: String, source: String) -> Bool {
    let knownKeys = [
      "Storages", "Directories", "IndexerSites", "MediaServers",
      "UserFilterRuleGroups", "CustomFilterRules", "SubscribeFilterRuleGroups", "DefaultTvSubscribeConfig",
    ]
    for key in knownKeys {
      if source == catalog.replacingOccurrences(of: "{key}", with: key) {
        return true
      }
    }
    return false
  }

  private static func mappedTemplates(from raw: String) -> [String] {
    let normalized = normalizeSourcePath(raw)
    switch normalized {
    case "/douban/{param}/{param}/{param}":
      return ["interests", "reviews"].map { "/douban/\($0)/{doubanid}/{type_name}" }
    case "/media":
      return ["/media/{media_id}"]
    case "/search/media":
      return ["/search/media/{media_id}"]
    case "/search/subtitle/media":
      return [
        "/search/subtitle/media/{media_id}",
        "/search/subtitle/media/{media_id}/stream",
      ]
    case "/subscribe/media":
      return ["/subscribe/media/{media_id}"]
    case "/{param}/person/{param}":
      return ["tmdb", "douban", "bangumi", "anilist"].map { "/\($0)/person/{person_id}" }
    case "/{param}/person/credits/{param}":
      return ["tmdb", "douban", "bangumi", "anilist"].map { "/\($0)/person/credits/{person_id}" }
    default:
      if normalized.hasPrefix("/discover/")
        || normalized.hasPrefix("/recommend/")
        || normalized.hasPrefix("/anilist/")
        || normalized.hasPrefix("/subscribe/")
      {
        return [normalized]
      }
      return [normalized]
    }
  }
}
