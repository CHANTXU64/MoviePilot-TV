import XCTest

@testable import MoviePilot_TV

final class SystemVersionInfoTests: XCTestCase {
  func testVersionInfoShowsMinimumAndLatestCompatibleVersions() {
    XCTAssertEqual(AppVersionInfo.displayAppVersion(shortVersion: "0.3.1"), "v0.3.1")
    XCTAssertEqual(AppVersionInfo.displayAppVersion(shortVersion: "v0.3.1"), "v0.3.1")
    XCTAssertEqual(AppVersionInfo.displayAppVersion(shortVersion: "   "), "未知")
    XCTAssertEqual(AppVersionInfo.displayAppVersion(shortVersion: nil), "未知")
    XCTAssertEqual(AppVersionInfo.minimumCompatibleMoviePilotVersion, "v2.15.6")
    XCTAssertEqual(AppVersionInfo.latestCompatibleMoviePilotVersion, "v3.4.2")
  }

  func testProductionRegistryListsSourceReviewedVersions() throws {
    struct Record: Decodable {
      let tag: String
      let commit: String
      let web: String
      let webCommit: String?
      let summary: String
    }
    struct Records: Decodable {
      let versions: [Record]
      let liteVersions: [Record]
    }

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("docs/backend-version-records.json"))
    let all = try JSONDecoder().decode(Records.self, from: data)
    let records = all.versions
    XCTAssertEqual(all.liteVersions.map(\.tag), BackendCompatibilityRegistry.lite.versions.map { "lite-" + $0.description })
    XCTAssertTrue(all.liteVersions.allSatisfy { $0.web.hasPrefix("lite-v") && $0.webCommit != nil })
    XCTAssertEqual(
      records.map(\.tag), BackendCompatibilityRegistry.current.versions.map(\.description),
      "JSON 必须按版本升序逐项对应内置登记表，不得重复、遗漏或额外登记"
    )
    XCTAssertNotNil(records.last?.webCommit, "最新登记须记录下一轮核对的 Web 起点")
    for record in records + all.liteVersions {
      XCTAssertFalse(record.web.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, record.tag)
      XCTAssertFalse(record.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, record.tag)
      XCTAssertNotNil(record.commit.wholeMatch(of: /[0-9a-fA-F]{40}/), "\(record.tag) 的 commit 无效")
      if let webCommit = record.webCommit {
        XCTAssertNotNil(webCommit.wholeMatch(of: /[0-9a-fA-F]{40}/), "\(record.tag) 的 webCommit 无效")
      }
    }
  }

  func testLiteRegistryDoesNotInheritStandardReleases() {
    let registry = BackendCompatibilityRegistry.lite
    XCTAssertEqual(registry.latestVersion.description, "v3.4.0")
    XCTAssertEqual(registry.status(for: "v3.4.0"), .registered)
    XCTAssertNotEqual(registry.status(for: "v3.3.10"), .registered)
    XCTAssertEqual(registry.status(for: "v3.4.0-1"), .newerThanRegistry)
    XCTAssertEqual(registry.status(for: "lite-v3.4.0"), .unparseable)
  }

  func testRegisteredVersionsDoNotShowWarnings() {
    for version in BackendCompatibilityRegistry.current.versions {
      XCTAssertNil(BackendVersionWarning(backendVersion: version.description), "\(version) 已登记，不应提示")
    }
    XCTAssertNil(BackendVersionWarning(backendVersion: " 3.0.10-1 \n"))
  }

  func testStableHotfixVersionIsPreservedAndOrdersAfterBaseRelease() throws {
    XCTAssertEqual(MoviePilotVersion(" V3.0.10-1 \n")?.description, "v3.0.10-1")
    XCTAssertEqual(MoviePilotVersion("3.0.10-1"), MoviePilotVersion("v3.0.10-1"))
    XCTAssertNotEqual(MoviePilotVersion("v3.0.10-1"), MoviePilotVersion("v3.0.10"))
    for (older, newer) in [
      ("v3.0.4", "v3.0.10"), ("v3.0.10", "v3.0.10-1"),
      ("v3.0.10-1", "v3.0.10-2"), ("v3.0.10-2", "v3.0.10-10"),
      ("v3.0.10-100", "v3.0.11"), ("v3.0.99-1", "v3.1.0"),
      ("v3.99.99-1", "v4.0.0"),
    ] {
      XCTAssertLessThan(try XCTUnwrap(MoviePilotVersion(older)), try XCTUnwrap(MoviePilotVersion(newer)))
    }
  }

  func testVersionParserRejectsUnrecognizedSuffixesAndMalformedNumbers() {
    let malformed: [String?] = [
      nil, "", "未知", "v3.0", "v3.0.10.1", "v3..10", "release-3.0.10",
      "v3.0.10-beta", "v3.0.10-rc.1", "v3.0.10+build.1", "v3.0.10-1+build",
      "v3.0.10 custom", "v3.0.10-", "v3.0.10-0", "v3.0.10-01", "v3.0.10--1",
      "v03.0.10", "v3.0.10-1-2", "v3.beta.10", "v 3.0.10", "+3.0.10",
      "v３.0.10", "v3.0.10-١", "v999999999999999999999.0.10", "v3.0.10-99999999999999999999",
    ]
    for version in malformed {
      XCTAssertNil(MoviePilotVersion(version), "Unexpected parsed version: \(version ?? "nil")")
      XCTAssertEqual(BackendCompatibilityRegistry.current.status(for: version), .unparseable)
    }
  }

  func testRegistryOnlyTreatsExactVersionsAsCompatible() {
    let registry = BackendCompatibilityRegistry.current
    let cases: [(String, BackendCompatibilityStatus)] = [
      ("v2.15.5", .belowMinimum), ("v2.15.6", .registered), ("v3.0.3", .unregistered),
      ("v2.15.6-1", .unregistered),
      ("v3.0.4", .registered), ("v3.0.4-1", .unregistered),
      ("v3.0.5", .registered), ("v3.0.6", .unregistered),
      ("v3.0.7", .registered), ("v3.0.8", .unregistered), ("v3.0.9", .unregistered),
      ("v3.0.10", .registered), ("3.0.10-1", .registered), ("v3.0.10-2", .unregistered),
      ("v3.0.11", .unregistered), ("v3.1.0", .registered),
      ("v3.1.0-1", .unregistered), ("v3.1.1", .registered),
      ("v3.1.1-1", .unregistered), ("v3.1.2", .registered),
      ("v3.1.2-1", .registered), ("3.1.2-1", .registered),
      ("v3.1.2-2", .unregistered), ("v3.1.3", .unregistered),
      ("v3.1.4", .registered), ("3.1.4", .registered),
      ("v3.1.4-1", .unregistered), ("v3.1.5", .unregistered),
      ("v3.1.6", .registered), ("3.1.6", .registered),
      ("v3.1.6-1", .unregistered), ("v3.1.7", .registered), ("3.1.7", .registered),
      ("v3.1.7-1", .unregistered), ("v3.1.8", .registered), ("3.1.8", .registered),
      ("v3.1.9", .registered), ("3.1.9", .registered),
      ("v3.1.9-1", .unregistered), ("v3.1.10", .unregistered),
      ("v3.2.0", .registered), ("3.2.0", .registered),
      ("v3.2.0-1", .unregistered), ("v3.2.1", .registered), ("3.2.1", .registered),
      ("v3.2.1-1", .unregistered), ("v3.2.2", .registered), ("3.2.2", .registered),
      ("v3.2.2-1", .unregistered), ("v3.2.3", .registered), ("3.2.3", .registered),
      ("v3.2.3-1", .unregistered), ("v3.2.4", .registered), ("3.2.4", .registered),
      ("v3.2.4-1", .unregistered), ("v3.2.5", .registered), ("3.2.5", .registered),
      ("v3.2.5-1", .unregistered), ("v3.2.6", .registered), ("3.2.6", .registered),
      ("v3.2.6-1", .unregistered), ("v3.2.7", .registered), ("3.2.7", .registered),
      ("v3.2.7-1", .unregistered), ("v3.2.8", .registered), ("3.2.8", .registered),
      ("v3.2.8-1", .unregistered), ("v3.2.9", .registered), ("3.2.9", .registered),
      ("v3.2.9-1", .unregistered), ("v3.2.10", .registered), ("3.2.10", .registered),
      ("v3.2.10-1", .unregistered), ("v3.2.11", .registered), ("3.2.11", .registered),
      ("v3.2.11-1", .unregistered), ("v3.2.12", .registered), ("3.2.12", .registered),
      ("v3.2.12-1", .unregistered), ("v3.2.13", .registered), ("3.2.13", .registered),
      ("v3.2.13-1", .unregistered), ("v3.2.14", .registered), ("3.2.14", .registered),
      ("v3.2.14-1", .unregistered), ("v3.2.15", .registered), ("3.2.15", .registered),
      ("v3.2.15-1", .unregistered), ("v3.2.16", .registered), ("3.2.16", .registered),
      ("v3.2.16-1", .unregistered), ("v3.2.17", .registered), ("3.2.17", .registered),
      ("v3.2.17-1", .unregistered), ("v3.2.18", .registered), ("3.2.18", .registered),
      ("v3.2.18-1", .unregistered), ("v3.3.0", .registered), ("3.3.0", .registered),
      ("v3.3.0-1", .unregistered), ("v3.3.1", .registered), ("3.3.1", .registered),
      ("v3.3.1-1", .unregistered),
      ("v3.3.2", .registered), ("3.3.2", .registered), ("v3.3.2-1", .unregistered),
      ("v3.3.3", .registered), ("3.3.3", .registered), ("v3.3.3-1", .unregistered),
      ("v3.3.4", .registered), ("3.3.4", .registered), ("v3.3.4-1", .unregistered),
      ("v3.3.5", .registered), ("3.3.5", .registered), ("v3.3.5-1", .unregistered),
      ("v3.3.6", .registered), ("3.3.6", .registered), ("v3.3.6-1", .unregistered),
      ("v3.3.7", .registered), ("3.3.7", .registered), ("v3.3.7-1", .unregistered),
      ("v3.3.8", .registered), ("3.3.8", .registered), ("v3.3.8-1", .unregistered),
      ("v3.3.9", .registered), ("3.3.9", .registered), ("v3.3.9-1", .unregistered),
      ("v3.3.10", .registered), ("3.3.10", .registered), ("v3.3.10-1", .unregistered),
      ("v3.3.11", .unregistered),
      ("v3.4.0", .registered), ("3.4.0", .registered), ("v3.4.0-1", .unregistered),
      ("v3.4.1", .registered), ("3.4.1", .registered), ("v3.4.1-1", .unregistered),
      ("v3.4.2", .registered), ("3.4.2", .registered), ("v3.4.2-1", .newerThanRegistry),
      ("v3.2.1-beta", .unparseable),
      ("v4.0.0", .newerThanRegistry),
    ]
    for (version, status) in cases {
      XCTAssertEqual(registry.status(for: version), status, version)
    }
  }

  func testWarningOnlyCoversBelowMinimumBackend() throws {
    let below = try XCTUnwrap(BackendVersionWarning(backendVersion: "v2.15.5"))
    XCTAssertEqual(below.title, "MoviePilot 后端版本过低")
    XCTAssertEqual(
      below.message,
      "当前后端版本：v2.15.5\nMoviePilot-TV 最早兼容 v2.15.6，低版本后端可能出现功能异常，建议升级后端。"
    )

    for version in ["v3.0.8", "v3.2.14-1", "v4.0.0", "v3.2.1-beta", "v3.0.10-1-beta"] {
      XCTAssertNil(BackendVersionWarning(backendVersion: version), "\(version) 不应弹窗")
    }
    XCTAssertNil(BackendVersionWarning(backendVersion: nil), "读不出版本号不弹窗")
    XCTAssertNil(BackendVersionWarning(backendVersion: "   "), "空版本号不弹窗")
  }

  func testStatusLineOnlyReportsActionableBackendStates() {
    XCTAssertNil(BackendVersionStatusText.line(for: "v3.2.14"))
    XCTAssertNil(BackendVersionStatusText.line(for: nil))
    XCTAssertNil(BackendVersionStatusText.line(for: "   "))
    XCTAssertEqual(BackendVersionStatusText.line(for: "v9.9.9"),
      "当前连接的是较新的 MoviePilot v9.9.9，可能有兼容性问题")
    XCTAssertEqual(BackendVersionStatusText.line(for: "v3.0.8"),
      "当前连接的 MoviePilot v3.0.8 未经测试，可能有兼容性问题")
    XCTAssertEqual(
      BackendVersionStatusText.line(for: " 2.15.5 "),
      "当前连接的 MoviePilot v2.15.5 版本过低，可能有兼容性问题，建议升级")
    XCTAssertEqual(BackendVersionStatusText.line(for: "v3.2.1-beta"),
      "无法识别当前连接的 MoviePilot 版本，可能有兼容性问题")
  }

  func testAcknowledgementIdentityOnlyDependsOnBackendVersion() throws {
    let small = BackendCompatibilityTestFixtures.registry()
    let grown = BackendCompatibilityTestFixtures.registry(extraVersions: ["v3.0.7", "v3.1.0"])
    let warning = try XCTUnwrap(BackendVersionWarning(backendVersion: "v3.0.3", registry: small))
    // 新增其他兼容版本或修改提示文字，不能让同一后端版本的已确认提示重新出现。
    XCTAssertEqual(warning.id, BackendVersionWarning(backendVersion: "v3.0.3", registry: grown)?.id)
    XCTAssertEqual(warning.id, BackendVersionWarning(backendVersion: " 3.0.3 ", registry: small)?.id)
    XCTAssertNotEqual(warning.id, BackendVersionWarning(backendVersion: "v3.0.2", registry: small)?.id)
  }

  func testAppVersionComparisonAcceptsTwoComponentVersions() {
    XCTAssertEqual(AppVersionInfo.compareAppVersion("v0.9.9", to: "v1.0"), .orderedAscending)
    XCTAssertEqual(AppVersionInfo.compareAppVersion("1.0", to: "v1.0.0"), .orderedSame)
    XCTAssertEqual(AppVersionInfo.compareAppVersion("v1.0.1", to: "1.0"), .orderedDescending)
    XCTAssertEqual(AppVersionInfo.compareAppVersion("v0.3.10", to: "v0.3.9"), .orderedDescending)
    XCTAssertEqual(AppVersionInfo.compareAppVersion("v1.2.0-beta", to: "v1.2"), .orderedSame)
    XCTAssertNil(AppVersionInfo.compareAppVersion(nil, to: "v1.0"))
    XCTAssertNil(AppVersionInfo.compareAppVersion("未知", to: "v1.0"))
    XCTAssertNil(AppVersionInfo.compareAppVersion("v1.x", to: "v1.0"))
  }
}

/// 只用于提示生命周期测试，固定登记表，避免生产登记表增加版本后影响测试。
nonisolated enum BackendCompatibilityTestFixtures {
  static func registry(extraVersions: [String] = []) -> BackendCompatibilityRegistry {
    BackendCompatibilityRegistry(
      versions: (["v3.0.4", "v3.0.10-1"] + extraVersions).map { MoviePilotVersion($0)! }
    )
  }
}
