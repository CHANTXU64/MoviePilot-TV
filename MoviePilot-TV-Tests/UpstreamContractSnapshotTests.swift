import CryptoKit
import XCTest

@testable import MoviePilot_TV

/// 用 `scripts/dump-upstream-openapi.py` 生成的上游快照跑一次 TV 契约检查。
///
/// 不访问后端、不需要开启 API 文档：快照由源码 tag 生成，基线用上一版快照或仓库里的
/// `openapi-baseline.json`。没提供快照路径时整体跳过，所以它不会变成 CI 的隐性依赖。
///
///     MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT=.upstream-contracts/openapi-v3.3.1.json \
///     MOVIEPILOT_COMPAT_UPSTREAM_BASELINE=.upstream-contracts/openapi-v3.3.0.json \
///     python3 scripts/test-tvos.py --runtime 27.2 \
///       --only-testing MoviePilot-TV-Tests/UpstreamContractSnapshotTests
final class UpstreamContractSnapshotTests: XCTestCase {
  private enum SnapshotError: Error, CustomStringConvertible {
    case missing(String)
    case provenanceMissing(String)
    case provenanceMismatch(String)

    var description: String {
      switch self {
      case .missing(let path):
        return "快照文件不存在：\(path)"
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

  /// 校验 live 快照的来源：文件名形如 `openapi-<tag>.json` 时，要求同目录的
  /// `provenance-<tag>.json` 记录存在且 sha256 与内容一致。
  /// 手动命名的基线文件不走这套校验，保留直接读取的能力。
  private func validateProvenance(for url: URL, data: Data) throws {
    let name = url.lastPathComponent
    guard name.hasPrefix("openapi-"), name.hasSuffix(".json") else { return }
    let tag = String(name.dropFirst("openapi-".count).dropLast(".json".count))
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

  private func document(
    fromEnvironment key: String, validate: Bool = false
  ) throws -> OpenAPIDocument? {
    guard
      let raw = ProcessInfo.processInfo.environment[key]?
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty
    else {
      return nil
    }
    let url = try resolvedURL(for: raw)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw SnapshotError.missing(url.path)
    }
    let data = try Data(contentsOf: url)
    if validate { try validateProvenance(for: url, data: data) }
    return try OpenAPIDocument.parse(data: data)
  }

  func testSnapshotAgainstCatalogAndBaseline() throws {
    guard
      let live = try document(
        fromEnvironment: "MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT", validate: true)
    else {
      throw XCTSkip(
        "未提供 MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT：跳过上游快照契约检查"
      )
    }
    let baseline =
      try document(fromEnvironment: "MOVIEPILOT_COMPAT_UPSTREAM_BASELINE")
      ?? OpenAPIContractSupport.loadDocument("openapi-baseline.json")

    let report = OpenAPIContractChecker.check(
      live: live,
      baseline: baseline,
      catalog: TVAPIContractCatalog.operations(backendVersion: live.version),
      exceptions: try OpenAPIContractSupport.loadExceptions()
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

    let snapshot = directory.appendingPathComponent("openapi-v9.9.9.json")
    let data = Data(
      #"{"openapi":"3.1.0","info":{"version":"v9.9.9"},"paths":{"/a":{}},"components":{"schemas":{"A":{}}}}"#
        .utf8)
    try data.write(to: snapshot)
    let provenance = directory.appendingPathComponent("provenance-v9.9.9.json")

    XCTAssertThrowsError(try validateProvenance(for: snapshot, data: data))

    try Data(#"{"tag":"v9.9.9","appVersion":"v9.9.9","sha256":"deadbeef"}"#.utf8)
      .write(to: provenance)
    XCTAssertThrowsError(try validateProvenance(for: snapshot, data: data))

    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try Data(
      "{\"tag\":\"v9.9.9\",\"appVersion\":\"v9.9.9\",\"sha256\":\"\(digest)\"}".utf8
    ).write(to: provenance)
    XCTAssertNoThrow(try validateProvenance(for: snapshot, data: data))
  }
}
