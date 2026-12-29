import CryptoKit
import XCTest

@testable import MoviePilot_TV

/// 用 `scripts/dump-upstream-openapi.py` 生成的上游快照跑一次 TV 契约检查。
///
/// 不访问后端、不需要开启 API 文档：快照由源码 tag 生成，基线用上一版快照或仓库里的
/// 标准版或 Lite 契约基线。没提供快照路径时跳过上游检查。
///
///     MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT=.upstream-contracts/openapi-v3.3.1.json \
///     MOVIEPILOT_COMPAT_UPSTREAM_BASELINE=.upstream-contracts/openapi-v3.3.0.json \
///     python3 scripts/test-tvos.py --runtime 27.2 \
///       --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests
final class UpstreamContractSnapshotTests: XCTestCase {
  private enum SnapshotError: Error, Equatable, CustomStringConvertible {
    case missing(String)
    case invalidSnapshotName(String)
    case provenanceMissing(String)
    case provenanceMismatch(String)

    var description: String {
      switch self {
      case .missing(let path):
        return "快照文件不存在：\(path)"
      case .invalidSnapshotName(let name):
        return "live 快照文件名必须是 openapi-<tag>.json，拒绝跳过来源校验：\(name)"
      case .provenanceMissing(let path):
        return "缺少 provenance：\(path)；生成快照时应同时产出，拒绝校验来路不明的内容"
      case .provenanceMismatch(let reason):
        return "快照与 provenance 不一致：\(reason)"
      }
    }
  }

  private struct Provenance: Decodable {
    let tag: String
    let appVersion: String?
    let sha256: String
  }

  /// 校验 live 快照的来源：文件名必须形如 `openapi-<tag>.json`，并要求同目录的
  /// `provenance-<tag>.json` 存在，且 sha256、tag、文档 `info.version` 均一致。
  /// 手动指定的基线文件传 `validate: false` 不走此校验，保留直接读取历史夹具的能力。
  private func validateProvenance(
    for url: URL, data: Data, document: OpenAPIDocument
  ) throws {
    let name = url.lastPathComponent
    guard name.hasPrefix("openapi-"), name.hasSuffix(".json") else {
      throw SnapshotError.invalidSnapshotName(name)
    }
    let tag = String(name.dropFirst("openapi-".count).dropLast(".json".count))
    guard !tag.isEmpty else {
      throw SnapshotError.invalidSnapshotName(name)
    }
    let provenanceURL = url.deletingLastPathComponent()
      .appendingPathComponent("provenance-\(tag).json")
    guard FileManager.default.fileExists(atPath: provenanceURL.path) else {
      throw SnapshotError.provenanceMissing(provenanceURL.path)
    }
    let provenance = try JSONDecoder().decode(
      Provenance.self, from: Data(contentsOf: provenanceURL))
    let digest = SHA256.hash(data: data)
      .map { String(format: "%02x", $0) }
      .joined()
    guard provenance.sha256 == digest else {
      throw SnapshotError.provenanceMismatch(
        "记录 \(provenance.sha256)，实际 \(digest)")
    }
    guard provenance.tag == tag else {
      throw SnapshotError.provenanceMismatch(
        "provenance 记录的 tag 是 \(provenance.tag)，文件是 \(tag)")
    }
    guard !document.paths.isEmpty else {
      throw SnapshotError.provenanceMismatch("快照文档的 paths 为空")
    }
    let trimmedAppVersion = provenance.appVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
    let expectedVersion = (trimmedAppVersion?.isEmpty == false ? trimmedAppVersion : nil) ?? tag
    guard document.version == expectedVersion else {
      throw SnapshotError.provenanceMismatch(
        "文档 info.version 是 \(document.version ?? "nil")，与 provenance 期望的 \(expectedVersion) 不符")
    }
  }

  /// 绝对路径直接使用；相对路径按仓库根解析（XCTest 进程的工作目录不是仓库根）。
  private func resolvedURL(for raw: String) throws -> URL {
    if raw.hasPrefix("/") {
      return URL(fileURLWithPath: raw)
    }
    guard let root = OpenAPIContractSupport.repositoryRoot() else {
      throw SnapshotError.missing(raw)
    }
    return root.appendingPathComponent(raw)
  }

  private func loadDocument(at url: URL, validate: Bool) throws -> OpenAPIDocument {
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw SnapshotError.missing(url.path)
    }
    let data = try Data(contentsOf: url)
    let document = try OpenAPIDocument.parse(data: data)
    if validate {
      try validateProvenance(for: url, data: data, document: document)
    }
    return document
  }

  private func snapshotURL(fromEnvironment key: String) throws -> URL? {
    guard
      let raw = ProcessInfo.processInfo.environment[key]?
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty
    else {
      return nil
    }
    return try resolvedURL(for: raw)
  }

  func testSnapshotAgainstCatalogAndBaseline() throws {
    guard let url = try snapshotURL(fromEnvironment: "MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT") else {
      throw XCTSkip(
        "未提供 MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT：跳过上游快照契约检查"
      )
    }
    // 两个发行版的 info.version 相同。快照文件名中的标签已与 provenance 核对。
    let live = try loadDocument(at: url, validate: true)
    let edition: MoviePilotEdition = url.lastPathComponent.hasPrefix("openapi-lite-") ? .lite : .standard
    let baseline = try snapshotURL(fromEnvironment: "MOVIEPILOT_COMPAT_UPSTREAM_BASELINE")
      .map { try loadDocument(at: $0, validate: false) }
      ?? OpenAPIContractSupport.loadDocument(edition == .lite ? "openapi-lite-baseline.json" : "openapi-baseline.json")

    let report = OpenAPIContractChecker.check(
      live: live,
      baseline: baseline,
      catalog: TVAPIContractCatalog.operations(backendVersion: live.version, edition: edition),
      exceptions: try OpenAPIContractSupport.loadExceptions(),
      sourceGaps: TVAPIContractSourceScanner.coverageGaps()
    )

    print(report.formattedDescription)
    XCTAssertFalse(
      report.hasBlockingFindings,
      "上游 \(live.version ?? "unknown") 相对基线存在阻断项：\n\(report.formattedDescription)"
    )
  }

  func testProvenanceValidationRejectsTampering() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let data = Data(
      #"{"openapi":"3.1.0","info":{"version":"v9.9.9"},"paths":{"/a":{}},"components":{"schemas":{"A":{}}}}"#
        .utf8)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

    // 非标准命名的文件不能靠改名绕过 live 校验；作为基线（validate: false）仍可直接读取。
    let custom = directory.appendingPathComponent("custom-snapshot.json")
    try data.write(to: custom)
    XCTAssertThrowsError(try loadDocument(at: custom, validate: true)) { error in
      XCTAssertEqual(error as? SnapshotError, .invalidSnapshotName("custom-snapshot.json"))
    }
    XCTAssertEqual(try loadDocument(at: custom, validate: false).version, "v9.9.9")

    let emptyTag = directory.appendingPathComponent("openapi-.json")
    try data.write(to: emptyTag)
    XCTAssertThrowsError(try loadDocument(at: emptyTag, validate: true)) { error in
      XCTAssertEqual(error as? SnapshotError, .invalidSnapshotName("openapi-.json"))
    }

    let snapshot = directory.appendingPathComponent("openapi-v9.9.9.json")
    try data.write(to: snapshot)
    let provenance = directory.appendingPathComponent("provenance-v9.9.9.json")

    // 缺少 provenance
    XCTAssertThrowsError(try loadDocument(at: snapshot, validate: true))

    // sha256 不一致
    try Data(#"{"tag":"v9.9.9","appVersion":"v9.9.9","sha256":"deadbeef"}"#.utf8)
      .write(to: provenance)
    XCTAssertThrowsError(try loadDocument(at: snapshot, validate: true))

    // provenance.tag 与文件名不一致
    try Data(
      "{\"tag\":\"v9.9.8\",\"appVersion\":\"v9.9.9\",\"sha256\":\"\(digest)\"}".utf8
    ).write(to: provenance)
    XCTAssertThrowsError(try loadDocument(at: snapshot, validate: true))

    // provenance.appVersion 与文档 info.version 不一致
    try Data(
      "{\"tag\":\"v9.9.9\",\"appVersion\":\"v9.9.8\",\"sha256\":\"\(digest)\"}".utf8
    ).write(to: provenance)
    XCTAssertThrowsError(try loadDocument(at: snapshot, validate: true))

    // 文档缺少 info.version 不能通过校验（避免版本门禁静默降级）
    let noVersionSnapshot = directory.appendingPathComponent("openapi-v9.9.7.json")
    let noVersionData = Data(
      #"{"openapi":"3.1.0","info":{},"paths":{"/a":{}},"components":{"schemas":{"A":{}}}}"#.utf8)
    let noVersionDigest = SHA256.hash(data: noVersionData)
      .map { String(format: "%02x", $0) }.joined()
    try noVersionData.write(to: noVersionSnapshot)
    try Data(
      "{\"tag\":\"v9.9.7\",\"appVersion\":\"v9.9.7\",\"sha256\":\"\(noVersionDigest)\"}".utf8
    ).write(to: directory.appendingPathComponent("provenance-v9.9.7.json"))
    XCTAssertThrowsError(try loadDocument(at: noVersionSnapshot, validate: true))

    // 全部一致时通过
    try Data(
      "{\"tag\":\"v9.9.9\",\"appVersion\":\"v9.9.9\",\"sha256\":\"\(digest)\"}".utf8
    ).write(to: provenance)
    XCTAssertEqual(try loadDocument(at: snapshot, validate: true).version, "v9.9.9")
  }
}
