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

    var description: String {
      switch self {
      case .missing(let path):
        return "快照文件不存在：\(path)"
      }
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

  private func document(fromEnvironment key: String) throws -> OpenAPIDocument? {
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
    return try OpenAPIDocument.parse(data: Data(contentsOf: url))
  }

  func testSnapshotAgainstCatalogAndBaseline() throws {
    guard
      let live = try document(fromEnvironment: "MOVIEPILOT_COMPAT_UPSTREAM_SNAPSHOT")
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
}
