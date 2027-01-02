import Foundation
import Kingfisher
import UIKit
import XCTest

@testable import MoviePilot_TV

private struct BackendCompatibilityAccount {
  let label: String
  let username: String
  let password: String
}

private struct BackendPermissionBehaviorAccountSpec: Equatable {
  let username: String
  let permission: UserPermissionKey
}

private struct BackendCompatibilityAccountSnapshot {
  let account: BackendCompatibilityAccount
  let token: Token

  @MainActor
  var diagnostic: String {
    let superUser = token.super_user?.value == true
    let permissions = token.permissions?
      .sorted { $0.key < $1.key }
      .map { "\($0.key)=\($0.value)" }
      .joined(separator: ", ") ?? "n/a"
    return "account=\(account.username), label=\(account.label), super_user=\(superUser), permissions={\(permissions)}"
  }
}

private struct BackendBangumiImageProxySettings: Sendable {
  let enabled: Bool
  let domain: String
}

private struct BackendCompatibilityConfig {
  let baseURL: String
  let username: String
  let password: String
  let accounts: [BackendCompatibilityAccount]
  let permissionBehaviorAccounts: [BackendPermissionBehaviorAccountSpec]
  let permissionBehaviorAccountsConfigured: Bool
  let permissionBehaviorPasswords: [String]
  var activeAccount: BackendCompatibilityAccountSnapshot?
  var coverage: BackendCompatibilityCoverage?
  let mediaServer: String?
  let requireMediaServer: Bool
  let requireLatestMedia: Bool
  let metadataQueries: [String]
  let personQueries: [String]
  let recognitionTitles: [String]
  let resourceQueries: [String]
  let resourceMediaIDs: [String]
  let resourceSites: String?
  let subtitleQueries: [String]
  let subtitleMediaIDs: [String]
  let subtitleSites: String?
  let subtitleMediaType: String?
  let subtitleSeason: Int?
  let subtitleSeasonInvalid: Bool
  let subtitleDownloadSavePath: String?
  let checkSeasonAvailability: Bool
  let collectionIDs: [Int]
  let testResourceSearchStreams: Bool
  let enableSideEffects: Bool
  let testSubscriptionSearch: Bool
  let testSubscriptionUpdate: Bool
  let testSubscriptionPauseResume: Bool
  let testSubscriptionResetSearch: Bool
  let sideEffectSubscriptionLimit: Int
  let testManualReorganize: Bool
  let testAIReorganize: Bool
  let testSubtitleDownload: Bool
  let reorganizeHistoryLimit: Int
  let reorganizeConcurrentCount: Int

  static let defaultPermissionBehaviorAccounts = [
    BackendPermissionBehaviorAccountSpec(username: "test_discovery", permission: .discovery),
    BackendPermissionBehaviorAccountSpec(username: "test_search", permission: .search),
    BackendPermissionBehaviorAccountSpec(username: "test_subscribe", permission: .subscribe),
    BackendPermissionBehaviorAccountSpec(username: "test_manage", permission: .manage),
  ]

  static func testValue() -> BackendCompatibilityConfig {
    BackendCompatibilityConfig(
      baseURL: "https://backend-compatibility-tests.local",
      username: "primary",
      password: "password",
      accounts: [],
      permissionBehaviorAccounts: [],
      permissionBehaviorAccountsConfigured: false,
      permissionBehaviorPasswords: [],
      activeAccount: nil,
      coverage: nil,
      mediaServer: nil,
      requireMediaServer: false,
      requireLatestMedia: false,
      metadataQueries: [],
      personQueries: ["易中天"],
      recognitionTitles: [],
      resourceQueries: [],
      resourceMediaIDs: [],
      resourceSites: nil,
      subtitleQueries: [],
      subtitleMediaIDs: [],
      subtitleSites: nil,
      subtitleMediaType: nil,
      subtitleSeason: nil,
      subtitleSeasonInvalid: false,
      subtitleDownloadSavePath: nil,
      checkSeasonAvailability: false,
      collectionIDs: [],
      testResourceSearchStreams: false,
      enableSideEffects: true,
      testSubscriptionSearch: true,
      testSubscriptionUpdate: true,
      testSubscriptionPauseResume: true,
      testSubscriptionResetSearch: false,
      sideEffectSubscriptionLimit: 3,
      testManualReorganize: true,
      testAIReorganize: true,
      testSubtitleDownload: false,
      reorganizeHistoryLimit: 2,
      reorganizeConcurrentCount: 2
    )
  }

  static func loadOrSkip(file: StaticString = #filePath) throws -> BackendCompatibilityConfig {
    let values = loadEnvironment(file: file)

    guard
      let baseURL = values["MOVIEPILOT_COMPAT_BASE_URL"]?.nilIfBlank,
      let username = values["MOVIEPILOT_COMPAT_USERNAME"]?.nilIfBlank,
      let password = values["MOVIEPILOT_COMPAT_PASSWORD"]?.nilIfBlank
    else {
      throw XCTSkip(
        "Set MOVIEPILOT_COMPAT_BASE_URL, MOVIEPILOT_COMPAT_USERNAME and MOVIEPILOT_COMPAT_PASSWORD in .env.compatibility to run backend compatibility tests."
      )
    }

    var explicitQueries = values["MOVIEPILOT_COMPAT_METADATA_QUERIES"]?.listValue ?? []
    if explicitQueries.isEmpty, let query = values["MOVIEPILOT_COMPAT_METADATA_QUERY"]?.nilIfBlank {
      explicitQueries = [query]
    }

    var personQueries = values["MOVIEPILOT_COMPAT_PERSON_QUERIES"]?.listValue ?? []
    if personQueries.isEmpty, let query = values["MOVIEPILOT_COMPAT_PERSON_QUERY"]?.nilIfBlank {
      personQueries = [query]
    }
    if personQueries.isEmpty {
      personQueries = ["易中天"]
    }

    let recognitionTitles =
      values["MOVIEPILOT_COMPAT_RECOGNITION_TITLES"]?.listValue
      ?? values["MOVIEPILOT_COMPAT_RECOGNITION_TITLE"]?.nilIfBlank.map { [$0] }
      ?? ["流浪地球.2023.2160p.WEB-DL.x265"]
    let resourceQueries =
      values["MOVIEPILOT_COMPAT_RESOURCE_QUERIES"]?.listValue
      ?? values["MOVIEPILOT_COMPAT_RESOURCE_QUERY"]?.nilIfBlank.map { [$0] }
      ?? []
    let resourceMediaIDs =
      values["MOVIEPILOT_COMPAT_RESOURCE_MEDIA_IDS"]?.listValue
      ?? values["MOVIEPILOT_COMPAT_RESOURCE_MEDIA_ID"]?.nilIfBlank.map { [$0] }
      ?? []
    let subtitleQueries =
      values["MOVIEPILOT_COMPAT_SUBTITLE_QUERIES"]?.listValue
      ?? values["MOVIEPILOT_COMPAT_SUBTITLE_QUERY"]?.nilIfBlank.map { [$0] }
      ?? []
    let subtitleMediaIDs =
      values["MOVIEPILOT_COMPAT_SUBTITLE_MEDIA_IDS"]?.listValue
      ?? values["MOVIEPILOT_COMPAT_SUBTITLE_MEDIA_ID"]?.nilIfBlank.map { [$0] }
      ?? []
    let subtitleSeasonRaw = values["MOVIEPILOT_COMPAT_SUBTITLE_SEASON"]?.nilIfBlank
    let subtitleSeason = subtitleSeasonRaw?.intValue.flatMap { $0 >= 0 ? $0 : nil }
    let collectionIDs =
      values["MOVIEPILOT_COMPAT_COLLECTION_IDS"]?.intListValue
      ?? values["MOVIEPILOT_COMPAT_COLLECTION_ID"]?.intValue.map { [$0] }
      ?? []
    let permissionBehaviorAccountsValue =
      values["MOVIEPILOT_COMPAT_PERMISSION_BEHAVIOR_ACCOUNTS"]?.nilIfBlank
    let permissionBehaviorAccounts = parsePermissionBehaviorAccounts(permissionBehaviorAccountsValue)
    let permissionBehaviorSpecs =
      permissionBehaviorAccounts.isEmpty
      ? Self.defaultPermissionBehaviorAccounts
      : permissionBehaviorAccounts
    let accounts = configuredAccounts(
      username: username,
      password: password,
      additionalUsernames: values["MOVIEPILOT_COMPAT_ADDITIONAL_USERNAMES"]?.listValue ?? [],
      additionalPasswords: values["MOVIEPILOT_COMPAT_ADDITIONAL_PASSWORDS"]?.listValue(
        preservingEmptyItems: true) ?? [],
      excludedAdditionalUsernames: Set(permissionBehaviorSpecs.map(\.username))
    )

    let enableSideEffects =
      values["MOVIEPILOT_COMPAT_ENABLE_SIDE_EFFECTS"]?.boolValue(
        fallback: false
      ) ?? false

    return BackendCompatibilityConfig(
      baseURL: baseURL.trimmingTrailingSlashes,
      username: username,
      password: password,
      accounts: accounts,
      permissionBehaviorAccounts: permissionBehaviorAccounts,
      permissionBehaviorAccountsConfigured: permissionBehaviorAccountsValue != nil
        || values["MOVIEPILOT_COMPAT_PERMISSION_PASSWORDS"]?.nilIfBlank != nil,
      permissionBehaviorPasswords: values["MOVIEPILOT_COMPAT_PERMISSION_PASSWORDS"]?.listValue(
        preservingEmptyItems: true) ?? [],
      activeAccount: nil,
      coverage: nil,
      mediaServer: values["MOVIEPILOT_COMPAT_MEDIA_SERVER"]?.nilIfBlank,
      requireMediaServer: values["MOVIEPILOT_COMPAT_REQUIRE_MEDIA_SERVER"]?.boolValue(
        fallback: false) ?? false,
      requireLatestMedia: values["MOVIEPILOT_COMPAT_REQUIRE_LATEST_MEDIA"]?.boolValue(
        fallback: false) ?? false,
      metadataQueries: explicitQueries,
      personQueries: personQueries,
      recognitionTitles: recognitionTitles,
      resourceQueries: resourceQueries,
      resourceMediaIDs: resourceMediaIDs,
      resourceSites: values["MOVIEPILOT_COMPAT_RESOURCE_SITES"]?.nilIfBlank,
      subtitleQueries: subtitleQueries,
      subtitleMediaIDs: subtitleMediaIDs,
      subtitleSites: values["MOVIEPILOT_COMPAT_SUBTITLE_SITES"]?.nilIfBlank,
      subtitleMediaType: values["MOVIEPILOT_COMPAT_SUBTITLE_MEDIA_TYPE"]?.nilIfBlank,
      subtitleSeason: subtitleSeason,
      subtitleSeasonInvalid: subtitleSeasonRaw != nil && subtitleSeason == nil,
      subtitleDownloadSavePath: values["MOVIEPILOT_COMPAT_SUBTITLE_DOWNLOAD_SAVE_PATH"]?.nilIfBlank,
      checkSeasonAvailability: values["MOVIEPILOT_COMPAT_CHECK_SEASON_AVAILABILITY"]?.boolValue(
        fallback: false) ?? false,
      collectionIDs: collectionIDs,
      testResourceSearchStreams: values["MOVIEPILOT_COMPAT_TEST_RESOURCE_SEARCH_STREAMS"]?
        .boolValue(fallback: false) ?? false,
      enableSideEffects: enableSideEffects,
      testSubscriptionSearch: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_SEARCH"]?.boolValue(
          fallback: true) ?? true),
      testSubscriptionUpdate: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_UPDATE"]?.boolValue(
          fallback: true) ?? true),
      testSubscriptionPauseResume: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_PAUSE_RESUME"]?
          .boolValue(fallback: true) ?? true),
      testSubscriptionResetSearch: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_RESET_SEARCH"]?
          .boolValue(fallback: false) ?? false),
      sideEffectSubscriptionLimit: values["MOVIEPILOT_COMPAT_SIDE_EFFECT_SUBSCRIPTION_LIMIT"]?
        .clampedIntValue(minimum: 1, maximum: 10) ?? 3,
      testManualReorganize: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_MANUAL_REORGANIZE"]?.boolValue(
          fallback: true) ?? true),
      testAIReorganize: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_AI_REORGANIZE"]?.boolValue(
          fallback: true) ?? true),
      // 字幕下载会写入文件。总开关打开时仍默认关闭，必须单独设为 true。
      testSubtitleDownload: enableSideEffects
        && (values["MOVIEPILOT_COMPAT_TEST_SUBTITLE_DOWNLOAD"]?.boolValue(
          fallback: false) ?? false),
      reorganizeHistoryLimit: values["MOVIEPILOT_COMPAT_REORGANIZE_HISTORY_LIMIT"]?
        .clampedIntValue(minimum: 1, maximum: 10) ?? 2,
      reorganizeConcurrentCount: values["MOVIEPILOT_COMPAT_REORGANIZE_CONCURRENT_COUNT"]?
        .clampedIntValue(minimum: 1, maximum: 10) ?? 2
    )
  }

  private static func loadEnvironment(file: StaticString) -> [String: String] {
    let processEnvironment = ProcessInfo.processInfo.environment
    var values: [String: String] = [:]
    guard let repoRoot = findRepoRoot(from: "\(file)") else {
      return processEnvironment
    }

    let envFileName =
      processEnvironment["MOVIEPILOT_COMPAT_ENV_FILE"]?.nilIfBlank ?? ".env.compatibility"
    let envURL =
      envFileName.hasPrefix("/")
      ? URL(fileURLWithPath: envFileName)
      : repoRoot.appendingPathComponent(envFileName)

    if let contents = try? String(contentsOf: envURL, encoding: .utf8) {
      for rawLine in contents.components(separatedBy: .newlines) {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix("#") else { continue }
        if line.hasPrefix("export ") {
          line.removeFirst("export ".count)
        }
        guard let equalsIndex = line.firstIndex(of: "=") else { continue }

        let key = String(line[..<equalsIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        var value = String(line[line.index(after: equalsIndex)...])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.strippingMatchingQuotes

        if !key.isEmpty {
          values[key] = value
        }
      }
    }

    for (key, value) in processEnvironment {
      values[key] = value
    }

    return values
  }

  private static func findRepoRoot(from filePath: String) -> URL? {
    var url = URL(fileURLWithPath: filePath).deletingLastPathComponent()

    while url.path != "/" {
      let projectURL = url.appendingPathComponent("MoviePilot-TV.xcodeproj")
      if FileManager.default.fileExists(atPath: projectURL.path) {
        return url
      }
      url.deleteLastPathComponent()
    }

    return nil
  }

  static func configuredAccounts(
    username: String,
    password: String,
    additionalUsernames: [String],
    additionalPasswords: [String],
    excludedAdditionalUsernames: Set<String> = []
  ) -> [BackendCompatibilityAccount] {
    var seen = Set<String>()
    var accounts: [BackendCompatibilityAccount] = []

    func append(label: String, username: String, password: String) {
      guard seen.insert(username).inserted else { return }
      accounts.append(
        BackendCompatibilityAccount(label: label, username: username, password: password)
      )
    }

    append(label: "primary", username: username, password: password)
    for (index, additionalUsername) in additionalUsernames.enumerated() {
      guard !excludedAdditionalUsernames.contains(additionalUsername) else { continue }
      let additionalPassword = additionalPasswords[safe: index]?.nilIfBlank ?? password
      append(
        label: "additional-\(index + 1)",
        username: additionalUsername,
        password: additionalPassword
      )
    }

    return accounts
  }

  static func parsePermissionBehaviorAccounts(_ value: String?)
    -> [BackendPermissionBehaviorAccountSpec]
  {
    guard let value else { return [] }

    return (value.listValue ?? []).compactMap { item in
      let separators = ["=", ":"]
      guard let separator = separators.compactMap({ item.firstIndex(of: Character($0)) }).min()
      else {
        return nil
      }

      let username = String(item[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
      let permissionValue = String(item[item.index(after: separator)...])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !username.isEmpty, let permission = UserPermissionKey(rawValue: permissionValue) else {
        return nil
      }
      return BackendPermissionBehaviorAccountSpec(username: username, permission: permission)
    }
  }

  func activating(account: BackendCompatibilityAccount, token: Token) -> BackendCompatibilityConfig {
    var config = self
    config.activeAccount = BackendCompatibilityAccountSnapshot(account: account, token: token)
    return config
  }

  @MainActor
  func tracking(_ coverage: BackendCompatibilityCoverage) -> BackendCompatibilityConfig {
    var config = self
    config.coverage = coverage
    return config
  }

  @MainActor
  var activeAccountDiagnostic: String {
    activeAccount?.diagnostic ?? "account=\(username), label=primary, permissions=n/a"
  }

  @MainActor
  var canRequestSuperUserEndpoints: Bool {
    activeAccount?.token.canRequestSuperUserEndpoints == true
  }

  @MainActor
  func canAccess(_ permission: UserPermissionKey) -> Bool {
    activeAccount?.token.canAccess(permission) ?? true
  }

  @MainActor
  func allows(_ requirement: BackendCompatibilityAccessRequirement) -> Bool {
    switch requirement {
    case .none:
      return true
    case .superUser:
      return canRequestSuperUserEndpoints
    case .permission(let permission):
      return canAccess(permission)
    case .permissions(let permissions):
      return permissions.allSatisfy(canAccess)
    case .feature(let feature):
      return activeAccount?.token.userPermissions.allows(feature) ?? true
    case .anyPermission(let categories, let features):
      guard let token = activeAccount?.token else { return true }
      return categories.contains { token.canAccess($0) }
        || features.contains { token.userPermissions.allows($0) }
    }
  }

  @MainActor
  func isExpectedPermissionDiagnostic(
    _ error: Error,
    requirement: BackendCompatibilityAccessRequirement
  ) -> Bool {
    !allows(requirement) && error.isBackendCompatibilityPermissionDenied
  }
}

private enum BackendCompatibilityAccessRequirement {
  case none
  case superUser
  case permission(UserPermissionKey)
  case permissions([UserPermissionKey])
  case feature(PermissionFeature)
  /// 任一分类或功能权限满足即可。
  case anyPermission(categories: [UserPermissionKey], features: [PermissionFeature])

  var diagnosticDescription: String {
    switch self {
    case .none:
      return "authenticated user"
    case .superUser:
      return "superuser"
    case .permission(let permission):
      return "permission \(permission.rawValue)"
    case .permissions(let permissions):
      return "permissions \(permissions.map(\.rawValue).joined(separator: ","))"
    case .feature(let feature):
      return "feature \(feature.rawValue)"
    case .anyPermission(let categories, let features):
      let categoryText = categories.map(\.rawValue).joined(separator: ",")
      let featureText = features.map(\.rawValue).joined(separator: ",")
      return "any of categories [\(categoryText)] or features [\(featureText)]"
    }
  }
}

/// v3.4.2 起「媒体库」Tab 归独立的 `library` 分类，更早版本所有账号都有。
/// 起始版本直接写在这里，不引用生产代码的常量，避免两边一起写错时测不出来。
private func expectedSinglePermissionTabs(
  for permission: UserPermissionKey, backendVersion: BackendVersion
) -> [ContentViewModel.Tab] {
  let tabs: [ContentViewModel.Tab] = switch permission {
  case .discovery: [.search, .home, .recommend, .explore, .system]
  case .search: [.search, .home, .system]
  case .subscribe: [.home, .subscriptions, .system]
  case .library: [.home, .system]
  case .manage: [.home, .status, .system]
  }
  guard permission != .library, backendVersion.supportsReading("v3.4.2") else { return tabs }
  return tabs.filter { $0 != .home }
}

/// 分季缺失检查从 v3.4.2 起要求 `library`，更早版本登录即可。`surface` 是该步骤所在页面原有的权限。
private func missingSeasonsRequirement(
  surface: UserPermissionKey, backendVersion: BackendVersion
) -> BackendCompatibilityAccessRequirement {
  backendVersion.supportsReading("v3.4.2") ? .permissions([surface, .library]) : .permission(surface)
}

@MainActor
private final class BackendCompatibilityCoverage {
  private var executedLabels = Set<String>()

  func recordExecution(_ label: String) {
    executedLabels.insert(label)
  }

  func missingRequiredSteps(_ labels: [String]) -> [String] {
    labels.filter { !executedLabels.contains($0) }.sorted()
  }

  func requireExecution(of labels: [String]) throws {
    let missing = missingRequiredSteps(labels)
    guard missing.isEmpty else {
      throw XCTSkip(
        "No configured backend compatibility account executed required step(s): \(missing.joined(separator: ", "))."
      )
    }
  }
}

private extension Error {
  var isBackendCompatibilityNoAccessibleFeatureLoginRejection: Bool {
    switch self as? APIError {
    case .serverMessage(let message), .httpStatus(_, let message?, _):
      return message.contains("没有可访问的功能权限")
    default: return false
    }
  }

  var isBackendCompatibilityPermissionDenied: Bool {
    if let apiError = self as? APIError {
      switch apiError {
      case .unauthorized, .authenticationChallenge, .confirmedForbidden, .credentialsRejected,
        .mfaUnsupported:
        return true
      case .httpStatus(502...504, _, _):
        return false
      case .serverMessage(let message), .httpStatus(_, let message?, _):
        return message.contains("权限") || message.localizedCaseInsensitiveContains("permission")
          || message.localizedCaseInsensitiveContains("forbidden")
          || message.localizedCaseInsensitiveContains("unauthorized")
      case .unknown, .httpStatus, .invalidResponse, .requestRejected:
        return false
      case .invalidURL, .networkError, .decodingError, .backendVersionUnavailable,
        .credentialsUnavailable, .untrustedRedirect, .writeNotSent:
        return false
      }
    }

    let description = String(describing: self)
    return description.contains("401")
      || description.contains("403")
      || description.contains("权限")
      || description.localizedCaseInsensitiveContains("permission")
      || description.localizedCaseInsensitiveContains("unauthorized")
      || description.localizedCaseInsensitiveContains("forbidden")
  }
}

extension Collection {
  fileprivate subscript(safe index: Index) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}

final class BackendCompatibilityEnvironmentParsingTests: XCTestCase {
  @MainActor
  func testCompatibilityStepsPreserveResourceCookieOnlyForCurrentAccount() async throws {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    let service = APIService.isolatedTestingInstance()
    let cookie = try XCTUnwrap(HTTPCookie(properties: [
      .domain: "backend-compatibility-tests.local", .path: "/api/v1",
      .name: "resource_token", .value: "account-a-cookie", .secure: "TRUE",
    ]))
    let token = Token(access_token: "account-a-token", token_type: "bearer",
      super_user: FlexibleBool(true), permissions: nil, user_name: "account-a", avatar: nil)
    let config = BackendCompatibilityConfig.testValue().activating(
      account: BackendCompatibilityAccount(label: "primary", username: "account-a", password: "password"),
      token: token)
    service.replaceSessionForTesting(baseURL: config.baseURL, token: token.access_token,
      currentUser: token, cookies: [cookie])
    let url = try XCTUnwrap(URL(string: "\(config.baseURL)/api/v1/system/img/0"))
    let epoch = service.sessionSnapshot().instanceID
    let observed: String? = await runBackendCompatibilityStep("resource cookie", service: service, config: config) {
      XCTAssertEqual(service.sessionSnapshot().instanceID, epoch)
      return service.imageRequestModifier(for: url)?.modified(for: URLRequest(url: url))?
        .value(forHTTPHeaderField: "Cookie") ?? "missing"
    }
    XCTAssertEqual(observed, "resource_token=account-a-cookie")
    XCTAssertEqual(service.sessionSnapshot().instanceID, epoch)

    let other = Token(access_token: "account-b-token", token_type: "bearer",
      super_user: FlexibleBool(true), permissions: nil, user_name: "account-b", avatar: nil)
    pinBackendCompatibilityAccount(service: service, config: config.activating(
      account: BackendCompatibilityAccount(label: "additional", username: "account-b", password: "password"),
      token: other))
    XCTAssertEqual(service.token, other.access_token)
    XCTAssertNil(service.imageRequestModifier(for: url)?.modified(for: URLRequest(url: url))?
      .value(forHTTPHeaderField: "Cookie"))
  }

  func testListValueKeepsEscapedCommasInsideItems() {
    let value = #"ordinary-password,pa\,ss\,word,another-password"#

    XCTAssertEqual(
      value.listValue,
      ["ordinary-password", "pa,ss,word", "another-password"]
    )
  }

  func testAdditionalPasswordListPreservesEmptyPlaceholdersAndEscapedCommas() {
    XCTAssertEqual(
      ",readonly-password".listValue(preservingEmptyItems: true),
      ["", "readonly-password"]
    )
    XCTAssertEqual(
      "primary-password,".listValue(preservingEmptyItems: true),
      ["primary-password", ""]
    )
    XCTAssertEqual(
      #"primary-password,,pa\,ssword"#.listValue(preservingEmptyItems: true),
      ["primary-password", "", "pa,ssword"]
    )
    XCTAssertEqual(
      "search,,subscribe".listValue,
      ["search", "subscribe"]
    )
  }

  func testAdditionalPasswordPlaceholdersKeepAccountPasswordAlignment() {
    let accounts = BackendCompatibilityConfig.configuredAccounts(
      username: "admin",
      password: "primary-password",
      additionalUsernames: "standard,readonly".listValue ?? [],
      additionalPasswords: ",readonly-password".listValue(preservingEmptyItems: true) ?? []
    )

    XCTAssertEqual(accounts.map(\.username), ["admin", "standard", "readonly"])
    XCTAssertEqual(accounts.map(\.password), [
      "primary-password", "primary-password", "readonly-password",
    ])
  }

  func testPermissionBehaviorAccountsAreExcludedFromCompatibilityMatrix() {
    let accounts = BackendCompatibilityConfig.configuredAccounts(
      username: "admin",
      password: "primary-password",
      additionalUsernames: "ordinary,test_discovery,test_search".listValue ?? [],
      additionalPasswords: "ordinary-password,discovery-password,search-password".listValue ?? [],
      excludedAdditionalUsernames: ["test_discovery", "test_search"]
    )

    XCTAssertEqual(accounts.map(\.username), ["admin", "ordinary"])
    XCTAssertEqual(accounts.map(\.password), ["primary-password", "ordinary-password"])
  }

  func testPermissionBehaviorAccountMappingParsesUsernamesAndExpectedPermissions() {
    let specs = BackendCompatibilityConfig.parsePermissionBehaviorAccounts(
      "discovery_user=discovery,search_user:search,subscribe_user=subscribe,manage_user=manage,library_user=library"
    )

    XCTAssertEqual(
      specs,
      [
        BackendPermissionBehaviorAccountSpec(username: "discovery_user", permission: .discovery),
        BackendPermissionBehaviorAccountSpec(username: "search_user", permission: .search),
        BackendPermissionBehaviorAccountSpec(username: "subscribe_user", permission: .subscribe),
        BackendPermissionBehaviorAccountSpec(username: "manage_user", permission: .manage),
        BackendPermissionBehaviorAccountSpec(username: "library_user", permission: .library),
      ]
    )
  }

  @MainActor
  func testPermissionDeniedIsDiagnosticWhenAccountLacksRequiredAccess() {
    let account = BackendCompatibilityAccount(
      label: "additional-1",
      username: "test",
      password: "password"
    )
    let token = Token(
      access_token: "limited-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["search": false],
      user_name: "test",
      avatar: nil
    )
    let config = BackendCompatibilityConfig.testValue().activating(account: account, token: token)

    XCTAssertTrue(
      config.isExpectedPermissionDiagnostic(
        APIError.unauthorized,
        requirement: .permission(.search)
      )
    )
    XCTAssertTrue(
      config.isExpectedPermissionDiagnostic(
        APIError.unauthorized,
        requirement: .superUser
      )
    )
    XCTAssertFalse(
      config.isExpectedPermissionDiagnostic(
        APIError.unauthorized,
        requirement: .none
      )
    )
  }

  @MainActor
  func testLibraryPermissionExpectationsFollowBackendVersion() {
    func token(_ permission: UserPermissionKey, library: Bool? = nil) -> Token {
      var categories = [permission.rawValue: true]
      if let library { categories["library"] = library }
      return Token(
        access_token: "token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: categories, user_name: "test", avatar: nil)
    }
    let old = BackendVersion("v3.4.1")
    let current = BackendVersion("v3.4.2")

    for permission in UserPermissionKey.allCases {
      XCTAssertTrue(expectedSinglePermissionTabs(for: permission, backendVersion: old).contains(.home))
      XCTAssertEqual(
        expectedSinglePermissionTabs(for: permission, backendVersion: current).contains(.home),
        permission == .library)
      XCTAssertEqual(
        ContentViewModel.visibleTabs(for: token(permission), backendVersion: old),
        expectedSinglePermissionTabs(for: permission, backendVersion: old))
      // 新版后端对没有这项权限的账号可能返回 false，也可能不带这个键。
      for library in permission == .library ? [true] : [false, nil] {
        XCTAssertEqual(
          ContentViewModel.visibleTabs(
            for: token(permission, library: library), backendVersion: current),
          expectedSinglePermissionTabs(for: permission, backendVersion: current))
      }
    }

    let account = BackendCompatibilityAccount(
      label: "additional-1", username: "test", password: "password")
    func allows(_ token: Token, _ version: BackendVersion) -> Bool {
      BackendCompatibilityConfig.testValue().activating(account: account, token: token)
        .allows(missingSeasonsRequirement(surface: .subscribe, backendVersion: version))
    }
    XCTAssertTrue(allows(token(.subscribe), old))
    XCTAssertFalse(allows(token(.subscribe), current))
    XCTAssertFalse(allows(token(.subscribe, library: false), current))
    XCTAssertTrue(allows(token(.subscribe, library: true), current))
    XCTAssertFalse(allows(token(.library), current))
  }

  @MainActor
  func testAccessRequirementsUseFeatureAndAnyPermissionRules() {
    let account = BackendCompatibilityAccount(
      label: "additional-1", username: "test", password: "password")

    func config(
      categories: [String: Bool], features: [String: Bool] = [:], superUser: Bool = false
    ) -> BackendCompatibilityConfig {
      let token = Token(
        access_token: "token", token_type: "bearer",
        super_user: FlexibleBool(superUser), permissions: categories,
        features: features, user_name: "test", avatar: nil)
      return BackendCompatibilityConfig.testValue().activating(account: account, token: token)
    }

    // 功能开关显式为 false 时分类打开也不放行；未单独配置时继承分类权限。
    let manageWithoutFileManager = config(
      categories: ["manage": true], features: ["manage.filemanager": false])
    XCTAssertFalse(manageWithoutFileManager.allows(.feature(.fileManager)))
    XCTAssertTrue(manageWithoutFileManager.allows(.feature(.history)))
    XCTAssertTrue(
      config(categories: ["manage": true]).allows(.feature(.fileManager)),
      "未显式关闭的功能继承分类权限")

    // anyPermission：分类或功能任一满足即可。
    let requirement: BackendCompatibilityAccessRequirement = .anyPermission(
      categories: [.subscribe], features: [.resource, .downloading])
    XCTAssertTrue(config(categories: ["subscribe": true]).allows(requirement))
    XCTAssertTrue(config(categories: ["search": true]).allows(requirement))
    XCTAssertTrue(config(categories: ["manage": true]).allows(requirement))
    XCTAssertFalse(config(categories: ["discovery": true]).allows(requirement))
    XCTAssertFalse(
      config(categories: ["search": true], features: ["search.resource": false]).allows(requirement),
      "资源搜索被显式关闭时不能算满足")
    XCTAssertTrue(config(categories: [:], superUser: true).allows(requirement))

    // 权限诊断按同一规则：缺少权限的 403 是预期诊断，已有权限的 403 不是。
    XCTAssertTrue(
      config(categories: ["discovery": true]).isExpectedPermissionDiagnostic(
        APIError.unauthorized, requirement: requirement))
    XCTAssertFalse(
      config(categories: ["subscribe": true]).isExpectedPermissionDiagnostic(
        APIError.unauthorized, requirement: requirement))
  }

  @MainActor
  func testForbiddenServerMessageIsPermissionDiagnosticWhenAccessIsMissing() {
    let account = BackendCompatibilityAccount(
      label: "additional-1",
      username: "test",
      password: "password"
    )
    let token = Token(
      access_token: "limited-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["manage": false],
      user_name: "test",
      avatar: nil
    )
    let config = BackendCompatibilityConfig.testValue().activating(account: account, token: token)

    XCTAssertTrue(
      config.isExpectedPermissionDiagnostic(
        APIError.httpStatus(statusCode: 403, message: "Forbidden"),
        requirement: .permission(.manage)
      )
    )
  }

  @MainActor
  func testBackendCompatibilityStepSkipsOperationWhenAccountLacksRequiredAccess() async {
    let manager = APIService.isolatedManager()
    var service: APIService { manager.current }
    let snapshot = BackendServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let account = BackendCompatibilityAccount(
      label: "additional-1",
      username: "readonly",
      password: "password"
    )
    let token = Token(
      access_token: "readonly-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": true,
        "search": true,
        "subscribe": false,
        "manage": false,
      ],
      user_name: "readonly",
      avatar: nil
    )
    let coverage = BackendCompatibilityCoverage()
    let config = BackendCompatibilityConfig.testValue()
      .activating(account: account, token: token)
      .tracking(coverage)

    var didRunOperation = false
    let result: [Subscribe]? = await runBackendCompatibilityStep(
      "subscriptions",
      service: service,
      config: config,
      requirement: .permission(.subscribe)
    ) {
      didRunOperation = true
      return []
    }

    XCTAssertNil(result)
    XCTAssertFalse(didRunOperation)
    XCTAssertEqual(coverage.missingRequiredSteps(["subscriptions"]), ["subscriptions"])
  }

  @MainActor
  func testBackendCompatibilityStepRecordsOnlyExecutedOperation() async {
    let manager = APIService.isolatedManager()
    var service: APIService { manager.current }
    let snapshot = BackendServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let account = BackendCompatibilityAccount(
      label: "additional-1",
      username: "subscriber",
      password: "password"
    )
    let token = Token(
      access_token: "subscriber-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["subscribe": true],
      user_name: "subscriber",
      avatar: nil
    )
    let coverage = BackendCompatibilityCoverage()
    let config = BackendCompatibilityConfig.testValue()
      .activating(account: account, token: token)
      .tracking(coverage)

    var didRunOperation = false
    let result: [Subscribe]? = await runBackendCompatibilityStep(
      "subscriptions",
      service: service,
      config: config,
      requirement: .permission(.subscribe)
    ) {
      didRunOperation = true
      return []
    }

    XCTAssertEqual(result, [])
    XCTAssertTrue(didRunOperation)
    XCTAssertTrue(coverage.missingRequiredSteps(["subscriptions"]).isEmpty)
  }
}

private struct BackendPermissionBehaviorAccount {
  let account: BackendCompatibilityAccount
  let expectedPermission: UserPermissionKey
  let token: Token
}

final class BackendCompatibilityPermissionBehaviorTests: XCTestCase {
  @MainActor
  func testDedicatedPermissionAccountsExposeOnlySinglePermissionAndTVBehavior() async throws {
    let config = try BackendCompatibilityConfig.loadOrSkip()
    let manager = APIService.isolatedManager()
    var service: APIService { manager.current }
    let snapshot = BackendServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    let accounts = try await loginPermissionBehaviorAccounts(config: config, service: service)

    for account in accounts {
      XCTAssertFalse(
        account.token.canRequestSuperUserEndpoints,
        "\(account.account.username) must be a standard user, not a super user."
      )

      for permission in UserPermissionKey.allCases {
        XCTAssertEqual(
          account.token.canAccess(permission),
          permission == account.expectedPermission,
          "\(account.account.username) should expose only \(account.expectedPermission.rawValue), token permissions: \(account.token.permissions ?? [:])"
        )
      }

      pinBackendCompatibilityAccount(
        service: service,
        config: config.activating(account: account.account, token: account.token)
      )
      // 换账号会重置会话和后端版本。先重新读取，再按实际版本核对入口。
      _ = try await service.fetchSettings()
      XCTAssertNotNil(
        service.backendVersion.confirmed,
        "\(account.account.username) could not confirm the backend version.")
      await assertTVPermissionBehavior(for: account, service: service)
    }
  }

  @MainActor
  private func loginPermissionBehaviorAccounts(
    config: BackendCompatibilityConfig,
    service: APIService
  ) async throws -> [BackendPermissionBehaviorAccount] {
    guard config.permissionBehaviorAccountsConfigured else {
      throw XCTSkip(
        "Set MOVIEPILOT_COMPAT_PERMISSION_BEHAVIOR_ACCOUNTS=username=permission,... and MOVIEPILOT_COMPAT_PERMISSION_PASSWORDS before running dedicated permission behavior compatibility tests."
      )
    }

    let specs = expectedPermissionBehaviorAccountSpecs(config: config)
    clearBackendCompatibilityStoredCredentials()
    var accounts: [BackendPermissionBehaviorAccount] = []

    for (index, spec) in specs.enumerated() {
      let account = BackendCompatibilityAccount(
        label: "permission-\(spec.permission.rawValue)",
        username: spec.username,
        password: config.permissionBehaviorPasswords[safe: index]?.nilIfBlank ?? config.password
      )

      clearBackendCompatibilityStoredCredentials()
      let token = try await service.fixtureManager.login(username: account.username, password: account.password, serverURL: config.baseURL)
      accounts.append(
        BackendPermissionBehaviorAccount(
          account: account,
          expectedPermission: spec.permission,
          token: token
        )
      )
    }

    return accounts
  }

  @MainActor
  private func assertTVPermissionBehavior(
    for account: BackendPermissionBehaviorAccount,
    service: APIService
  ) async {
    let token = account.token
    let canDiscover = token.canAccess(.discovery)
    let canSubscribe = token.canAccess(.subscribe)
    let canManage = token.canAccess(.manage)

    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: token, backendVersion: service.backendVersion),
      expectedSinglePermissionTabs(
        for: account.expectedPermission, backendVersion: service.backendVersion),
      "\(account.account.username) should only see tabs for \(account.expectedPermission.rawValue)"
    )

    let explore = ExploreViewModel(apiService: service)
    XCTAssertEqual(
      explore.availableSources,
      expectedExploreSources(canDiscover: canDiscover, canSubscribe: canSubscribe)
    )
    if !canDiscover {
      let recommend = RecommendViewModel(apiService: service)
      try? await Task.sleep(nanoseconds: 200_000_000)
      XCTAssertNil(
        recommend.paginator,
        "\(account.account.username) without discovery should not create recommendation pagination."
      )
      XCTAssertNil(
        explore.paginator,
        "\(account.account.username) without discovery should not create exploration pagination.")
    }
    XCTAssertEqual(canManage, account.expectedPermission == .manage)

    switch account.expectedPermission {
    case .discovery:
      await explore.refreshSources()
      let deadline = Date().addingTimeInterval(30)
      while Date() < deadline {
        if let paginator = explore.paginator,
          !paginator.isLoading,
          !paginator.isFirstLoading
        {
          XCTAssertFalse(
            paginator.hasError,
            "\(account.account.username) discovery page failed to load: \(String(describing: paginator.lastError))"
          )
          return
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
      XCTFail(
        "\(account.account.username) discovery page did not finish loading within 30 seconds.")

    case .search:
      let siteFilter = SiteFilterViewModel(apiService: service)
      await siteFilter.loadSites()
      XCTAssertTrue(
        siteFilter.hasLoadedSites,
        "\(account.account.username) search page failed to load its site domain."
      )

    case .subscribe:
      let subscriptions = SubscriptionsViewModel(apiService: service)
      let loaded = await subscriptions.refreshSubscriptions(forceRefresh: true)
      XCTAssertTrue(loaded, "\(account.account.username) subscription surface failed to load.")
      XCTAssertFalse(subscriptions.subscriptionsLoadFailed)

    case .library:
      let home = HomeViewModel(apiService: service)
      XCTAssertTrue(
        home.canReadMediaRows,
        "\(account.account.username) should be allowed to read the library surface."
      )
      await home.loadData()
      XCTAssertNil(
        home.catalogFailureReason,
        "\(account.account.username) library surface failed to load its media servers."
      )

    case .manage:
      let reorganize = ReorganizeViewModel(fileItem: nil, apiService: service)
      await reorganize.loadConfig()
      XCTAssertNil(
        reorganize.loadErrorMessage,
        "\(account.account.username) reorganize surface failed to load its configuration."
      )
      XCTAssertFalse(reorganize.isLoading)
    }
  }

  private func expectedPermissionBehaviorAccountSpecs(config: BackendCompatibilityConfig)
    -> [BackendPermissionBehaviorAccountSpec]
  {
    config.permissionBehaviorAccounts.isEmpty
      ? BackendCompatibilityConfig.defaultPermissionBehaviorAccounts
      : config.permissionBehaviorAccounts
  }

  private func expectedExploreSources(
    canDiscover: Bool,
    canSubscribe: Bool
  ) -> [DiscoverSource] {
    guard canDiscover else { return [] }
    if canSubscribe { return DiscoverSource.allCases }
    return DiscoverSource.allCases.filter { $0 != .subscriptionShare }
  }

}

@MainActor
private func runBackendCompatibilityAccounts(
  config: BackendCompatibilityConfig,
  service original: APIService,
  operation: @MainActor (APIService, BackendCompatibilityConfig) async throws -> Void
) async throws {
  let manager = try XCTUnwrap(original.sessionManager)
  var service: APIService { manager.current }
  clearBackendCompatibilityStoredCredentials()

  var ranAccountCount = 0
  var skippedNoAccessibleFeatureAccounts: [String] = []

  for account in config.accounts {
    clearBackendCompatibilityStoredCredentials()
    let token: Token
    do {
      token = try await service.fixtureManager.login(username: account.username, password: account.password, serverURL: config.baseURL)
    } catch {
      if error.isBackendCompatibilityNoAccessibleFeatureLoginRejection {
        let diagnostic = "account=\(account.username), label=\(account.label)"
        skippedNoAccessibleFeatureAccounts.append(diagnostic)
        print(
          "Backend compatibility permission diagnostic for login: \(diagnostic); error=\(error)"
        )
        continue
      }
      XCTFail("Failed to log in backend compatibility \(account.label) account \(account.username): \(error)")
      continue
    }

    ranAccountCount += 1
    let scopedConfig = config.activating(account: account, token: token)
    pinBackendCompatibilityAccount(service: service, config: scopedConfig)

    let diagnostic = scopedConfig.activeAccountDiagnostic
    print("Backend compatibility running with \(diagnostic)")

    do {
      try await operation(service, scopedConfig)
    } catch let skip as XCTSkip {
      throw skip
    } catch {
      XCTFail("Backend compatibility failed for \(diagnostic): \(error)")
    }
  }

  if ranAccountCount == 0, !skippedNoAccessibleFeatureAccounts.isEmpty {
    throw XCTSkip(
      "All backend compatibility accounts were rejected because they have no accessible feature permissions: \(skippedNoAccessibleFeatureAccounts.joined(separator: ", "))"
    )
  }
}

@MainActor
private func clearBackendCompatibilityStoredCredentials() {
  _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "username")
  _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "password")
  UserDefaults.standard.removeObject(forKey: "username")
  UserDefaults.standard.removeObject(forKey: "password")
}

@MainActor
private func pinBackendCompatibilityAccount(
  service: APIService,
  config: BackendCompatibilityConfig
) {
  guard let token = config.activeAccount?.token else { return }
  clearBackendCompatibilityStoredCredentials()
  // 登录后的同一会话保留资源 Cookie；重建 runtime 会让 SSE 丢失认证。
  guard service.baseURL != config.baseURL || service.token != token.access_token else { return }
  service.replaceSessionForTesting(
    baseURL: config.baseURL, token: token.access_token, currentUser: token)
}

@discardableResult
@MainActor
private func runBackendCompatibilityStep<T>(
  _ label: String,
  service: APIService,
  config: BackendCompatibilityConfig,
  requirement: BackendCompatibilityAccessRequirement = .none,
  file: StaticString = #filePath,
  line: UInt = #line,
  operation: @MainActor () async throws -> T
) async -> T? {
  pinBackendCompatibilityAccount(service: service, config: config)
  defer {
    pinBackendCompatibilityAccount(service: service, config: config)
  }

  guard config.allows(requirement) else {
    print(
      "Backend compatibility permission diagnostic for \(label): \(config.activeAccountDiagnostic); required=\(requirement.diagnosticDescription); skipped before request"
    )
    return nil
  }

  config.coverage?.recordExecution(label)

  do {
    return try await operation()
  } catch {
    if config.isExpectedPermissionDiagnostic(error, requirement: requirement) {
      print(
        "Backend compatibility permission diagnostic for \(label): \(config.activeAccountDiagnostic); required=\(requirement.diagnosticDescription); error=\(error)"
      )
      return nil
    }

    XCTFail(
      "Backend compatibility failed for \(label) with \(config.activeAccountDiagnostic): \(error)",
      file: file,
      line: line
    )
    return nil
  }
}

private struct BackendServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let loginDraft: LoginDraft?
  let settings: GlobalSettings?
  let useImageCache: Bool
  let serverURLDefaults: String?
  let usernameKeychain: String?
  let passwordKeychain: String?
  let usernameDefaults: String?
  let passwordDefaults: String?
  let persistence: APIServicePersistenceSnapshot

  @MainActor
  static func capture(service: APIService) -> BackendServiceSnapshot {
    BackendServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      loginDraft: service.fixtureManager.loginDraft,
      settings: service.settings,
      useImageCache: service.useImageCache,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      usernameKeychain: KeychainHelper.shared.read(
        service: "MoviePilot-TV",
        account: "username"
      ),
      passwordKeychain: KeychainHelper.shared.read(
        service: "MoviePilot-TV",
        account: "password"
      ),
      usernameDefaults: UserDefaults.standard.string(forKey: "username"),
      passwordDefaults: UserDefaults.standard.string(forKey: "password"),
      persistence: service.persistenceSnapshotForTesting()
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.replaceSessionForTesting(
      baseURL: baseURL,
      token: token,
      currentUser: currentUser
    )
    service.fixtureManager.loginDraft = loginDraft
    service.settingsForTesting = settings
    service.useImageCache = useImageCache
    service.restorePersistenceSnapshotForTesting(persistence)
    if let serverURLDefaults {
      UserDefaults.standard.set(serverURLDefaults, forKey: "serverURL")
    } else {
      UserDefaults.standard.removeObject(forKey: "serverURL")
    }
    restoreCredential(
      account: "username",
      keychainValue: usernameKeychain,
      defaultsValue: usernameDefaults
    )
    restoreCredential(
      account: "password",
      keychainValue: passwordKeychain,
      defaultsValue: passwordDefaults
    )
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(keychainValue, service: "MoviePilot-TV", account: account)
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }

    if let defaultsValue {
      UserDefaults.standard.set(defaultsValue, forKey: account)
    } else {
      UserDefaults.standard.removeObject(forKey: account)
    }
  }
}

private struct BackendImageCandidate: Sendable {
  let surface: String
  let record: String
  let field: String
  let rawURLString: String?
  let url: URL

  var label: String {
    "\(surface) -> \(record) -> \(field)"
  }

  var diagnosticLabel: String {
    "\(label), url: \(url.absoluteString), raw: \(rawURLString ?? "<none>")"
  }
}

private struct BackendImageFetchResult: Sendable {
  let candidate: BackendImageCandidate
  let statusCode: Int?
  let contentType: String
  let data: Data?
  let bodyPreview: String?
  let errorDescription: String?

  var previewSuffix: String {
    bodyPreview.map { ", \($0)" } ?? ""
  }

  var isNonImagePayload: Bool {
    let lowercasedContentType = contentType.lowercased()
    if lowercasedContentType.contains("json") || lowercasedContentType.contains("text") {
      return true
    }
    if let data, String(decoding: data, as: UTF8.self) == "null" {
      return true
    }
    return false
  }
}

private struct BackendSubscriptionStatusPayload: Decodable {
  let id: Int?
}

private struct BackendResponseEnvelope<T: Decodable>: Decodable {
  let success: Bool?
  let data: T?
  let message: String?
}

private struct BackendManualTransferResult: Sendable {
  let label: String
  let success: Bool
  let diagnostic: String
}

private struct BackendStreamProbeResult: Sendable {
  let eventCount: Int
  let itemCount: Int
  let sawTerminalEvent: Bool
  let errorMessage: String?
  let timedOut: Bool
}

private enum BackendCompatibilityProbeError: Error, CustomStringConvertible {
  case invalidURL(String)
  case nonHTTPResponse(String)
  case httpStatus(Int, String, Int, String)
  case backendFailure(String)
  case decoding(String, String)

  var description: String {
    switch self {
    case .invalidURL(let endpoint):
      return "Invalid URL: \(endpoint)"
    case .nonHTTPResponse(let endpoint):
      return "Non-HTTP response: \(endpoint)"
    case .httpStatus(let status, let contentType, let bytes, let body):
      return "HTTP \(status), content-type: \(contentType), bytes: \(bytes), body: \(body)"
    case .backendFailure(let message):
      return "Backend failure: \(message)"
    case .decoding(let error, let body):
      return "Decoding failed: \(error), body: \(body)"
    }
  }
}

@MainActor
private struct BackendCompatibilityCollector {
  let service: APIService
  private(set) var mediaByID: [String: MediaInfo] = [:]
  private(set) var peopleByID: [String: Person] = [:]
  private(set) var imageCandidates: [BackendImageCandidate] = []

  mutating func addMedia(_ media: [MediaInfo], surface: String) {
    for item in media {
      addMedia(item, surface: surface)
    }
  }

  mutating func addMedia(_ media: MediaInfo, surface: String) {
    mediaByID[media.id] = media
    let record = media.compatibilityTitle
    addImage(
      url: media.imageURLs(using: service).poster,
      rawURLString: media.poster_path?.replacingOccurrences(of: "original", with: "w500"),
      surface: surface,
      record: record,
      field: "poster"
    )
    addImage(
      url: media.imageURLs(using: service).backdrop,
      rawURLString: media.backdrop_path,
      surface: surface,
      record: record,
      field: "backdrop"
    )
    addPeople(media.resolvedDirectors, surface: "\(surface) directors for \(record)")
    addPeople(media.actors ?? [], surface: "\(surface) actors for \(record)")
  }

  mutating func addPeople(_ people: [Person], surface: String) {
    for person in people {
      addPerson(person, surface: surface)
    }
  }

  mutating func addPerson(_ person: Person, surface: String) {
    peopleByID[person.id] = person
    addImage(
      url: person.imageURLs(using: service).profile,
      rawURLString: person.compatibilityRawImageURL(using: service),
      surface: surface,
      record: person.compatibilityName,
      field: "profile"
    )
  }

  mutating func addSubscriptions(_ subscriptions: [Subscribe], surface: String) {
    for subscription in subscriptions {
      addImage(
        url: subscription.imageURLs(using: service).poster,
        rawURLString: subscription.poster,
        surface: surface,
        record: subscription.name,
        field: "poster"
      )
    }
  }

  mutating func addSubscriptionShares(_ shares: [SubscribeShare], surface: String) {
    for share in shares {
      let record = share.share_title ?? share.name ?? share.id
      addImage(
        url: share.imageURLs(using: service).poster,
        rawURLString: share.poster,
        surface: surface,
        record: record,
        field: "poster"
      )
      addMedia(share.toMediaInfo(), surface: "\(surface) as media")
    }
  }

  mutating func addLatestMedia(_ items: [MediaServerPlayItem], surface: String) {
    for item in items {
      addImage(
        url: item.imageURLs(using: service).image,
        rawURLString: item.image,
        surface: surface,
        record: item.title,
        field: "image"
      )
    }
  }

  mutating func addDownloading(_ items: [DownloadingInfo], surface: String) {
    for item in items {
      addImage(
        url: item.media?.imageURLs(using: service).image,
        rawURLString: item.media?.image,
        surface: surface,
        record: item.name ?? item.title ?? item.id,
        field: "media.image"
      )
    }
  }

  mutating func addSeasons(_ seasons: [TmdbSeason], surface: String) {
    for season in seasons {
      addImage(
        url: season.imageURLs(using: service).poster,
        rawURLString: season.compatibilityRawPosterURL(using: service),
        surface: surface,
        record: season.name ?? "season \(season.season_number ?? 0)",
        field: "poster"
      )
    }
  }

  mutating func addImage(
    url: URL?,
    rawURLString: String?,
    surface: String,
    record: String,
    field: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard let url else {
      return
    }
    let rawURLString = Self.effectiveRawImageURL(from: url, fallback: rawURLString?.nilIfBlank)
    imageCandidates.append(
      BackendImageCandidate(
        surface: surface,
        record: record,
        field: field,
        rawURLString: rawURLString,
        url: url
      ))
  }

  private static func effectiveRawImageURL(from url: URL, fallback: String?) -> String? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return fallback
    }

    var queryItems: [String: String] = [:]
    for item in components.queryItems ?? [] where queryItems[item.name] == nil {
      queryItems[item.name] = item.value ?? ""
    }

    switch components.path {
    case "/api/v1/system/img/0", "/api/v1/system/img/1":
      return fallback?.nilIfBlank ?? queryItems["imgurl"]?.nilIfBlank
    case "/api/v1/system/cache/image":
      return fallback?.nilIfBlank ?? queryItems["url"]?.nilIfBlank
    default:
      return fallback ?? url.absoluteString
    }
  }

  func derivedSearchQueries(limit: Int) -> [String] {
    var seen = Set<String>()
    var queries: [String] = []

    for media in mediaByID.values.sorted(by: { $0.compatibilityTitle < $1.compatibilityTitle }) {
      for candidate in [media.title, media.original_title, media.original_name] + (media.names ?? []) {
        guard let query = candidate?.nilIfBlank, seen.insert(query).inserted else { continue }
        queries.append(query)
        if queries.count == limit {
          return queries
        }
      }
    }

    return queries
  }
}

@MainActor
private final class BackendResourcePageProbe {
  struct Finished: Error {}
  var page: ResourceSearchPage

  init(source: String?, page: Int) {
    self.page = ResourceSearchPage(source: source, page: page)
  }

  func read(service: APIService, query: ResourceSearchQuery) async throws {
    do {
      try await service.readResourceSearchPage(
        query: query, source: page.source, page: page.page,
        maximumEventBytes: { 4 * 1024 * 1024 }
      ) { event, _ in
        try self.page.receive(event)
        if self.page.isComplete { throw Finished() }
      }
      throw ResourceSearchFailure.incompletePage
    } catch is Finished {
      // 与生产搜索会话一样，完整最终包提交后即可关闭 SSE。
    }
  }
}

@MainActor
private struct BackendSubtitleSearchSample {
  let label: String
  let request: SubtitleSearchRequest
}

private struct BackendSubtitleDownloadFolder {
  let storage: String
  let path: String
  let savePath: String
}

private enum BackendSubtitleDownloadError: LocalizedError {
  case unmatchedSavePath(String)
  case missingDownloadPath
  case remoteStorageUnsupported(String)
  case storageRejected(String, String)
  case cleanupUncertain(path: String, detail: String)

  var errorDescription: String? {
    switch self {
    case .unmatchedSavePath(let available):
      return "MOVIEPILOT_COMPAT_SUBTITLE_DOWNLOAD_SAVE_PATH does not match a /download/paths save_path. Available: \(available)"
    case .missingDownloadPath:
      return "The matched download directory has no download_path, so the isolated folder cannot be created."
    case .remoteStorageUnsupported(let storage):
      return "Subtitle download isolation only supports local storage. \(storage) needs the parent directory id, so this test will not create a folder there."
    case .storageRejected(let action, let message):
      return "Storage \(action) failed: \(message)"
    case .cleanupUncertain(let path, let detail):
      return "Subtitle directory cleanup is uncertain for \(path). \(detail)"
    }
  }
}

private struct BackendStorageActionEnvelope: Decodable {
  let success: Bool?
  let message: String?
  let message_i18n: String?
}

private struct BackendStorageMutation: Sendable {
  let success: Bool
  let message: String
  /// 请求已发出但没有拿到服务端响应时为 false。未发出请求也是 false。
  let serverAnswered: Bool
  let requestSent: Bool
}

private func localSubtitleDownloadStorage(_ storage: String?) throws -> String {
  let value = storage?.nilIfBlank ?? "local"
  guard value == "local" else {
    throw BackendSubtitleDownloadError.remoteStorageUnsupported(value)
  }
  return value
}

/// 标题和媒体样本都走详情、首页使用的生产请求构造，不另写一套参数。
@MainActor
private func backendSubtitleSearchSamples(
  service: APIService,
  titleQueries: [String],
  mediaIDs: [String],
  mediaType: String?,
  season: Int?,
  sites: String?
) -> (samples: [BackendSubtitleSearchSample], rejectedMediaIDs: [String]) {
  let handler = MediaActionHandler(apiService: service)
  var samples: [BackendSubtitleSearchSample] = []
  for query in titleQueries {
    guard let request = MediaActionHandler.titleSubtitleSearchRequest(keyword: query, sites: sites) else {
      continue
    }
    samples.append(BackendSubtitleSearchSample(label: "subtitle title \(query)", request: request))
  }
  var rejectedMediaIDs: [String] = []
  for mediaID in mediaIDs {
    guard let identity = MediaIdentifier.identity(from: mediaID) else {
      rejectedMediaIDs.append(mediaID)
      continue
    }
    let item = MediaInfo(
      source: identity.source,
      media_id: identity.mediaId,
      title: mediaID,
      type: mediaType,
      season: season
    )
    guard let request = handler.subtitleSearchRequest(for: item, sites: sites) else {
      rejectedMediaIDs.append(mediaID)
      continue
    }
    samples.append(BackendSubtitleSearchSample(label: "subtitle media \(mediaID)", request: request))
  }
  return (samples, rejectedMediaIDs)
}

@MainActor
private func runSubtitleSearch(
  service: APIService,
  sample: BackendSubtitleSearchSample
) async throws {
  let session = SubtitleSearchSession(request: sample.request, apiService: service)
  session.start()
  if session.state == .idle {
    XCTFail("\(sample.label) did not start.")
    return
  }
  do {
    try await waitForSubtitleSearch(session)
  } catch {
    session.deactivate()
    throw error
  }
  assertSubtitleSearchCompleted(session, label: sample.label)
}

@MainActor
private func waitForSubtitleSearch(
  _ session: SubtitleSearchSession,
  timeoutSeconds: Double = 180
) async throws {
  let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
  while !session.didFinish {
    try Task.checkCancellation()
    if ContinuousClock.now >= deadline {
      session.deactivate()
      return
    }
    try await Task.sleep(for: .milliseconds(200))
  }
}

@MainActor
private func assertSubtitleSearchCompleted(
  _ session: SubtitleSearchSession,
  label: String,
  file: StaticString = #filePath,
  line: UInt = #line
) {
  switch session.state {
  case .completed:
    break
  case .failed(let message):
    XCTFail("\(label) failed: \(message)", file: file, line: line)
    return
  default:
    let detail = session.state == .interrupted
      ? "timed out or was interrupted before a final subtitle list"
      : "ended in \(subtitleSearchStateLabel(session.state))"
    XCTFail("\(label) \(detail)", file: file, line: line)
    return
  }
  XCTAssertFalse(
    session.rows.isEmpty,
    "\(label) completed without subtitles. The backend may have no subtitle-capable site for this query.",
    file: file,
    line: line
  )
  for (index, row) in session.rows.enumerated() {
    if let issue = subtitleSearchCompatibilityIssue(row.subtitle) {
      XCTFail("\(label) row \(index) \(issue)", file: file, line: line)
    }
  }
  let languages = Set(session.rows.compactMap { MediaIdentifier.normalizedString($0.subtitle.language) })
    .sorted()
    .joined(separator: ",")
  let missingLanguage = session.rows.filter {
    MediaIdentifier.normalizedString($0.subtitle.language) == nil
  }.count
  let zeroSize = session.rows.filter { ($0.subtitle.size ?? 0) == 0 }.count
  print(
    "Subtitle search \(label): rows=\(session.rows.count), languages=\(languages), missingLanguage=\(missingLanguage), zeroSize=\(zeroSize)"
  )
}

/// 语言和大小在后端合同里可缺省。真实结果只拒绝 HTTP 链接丢失签名片段；完整字段是否被解码丢掉由离线样本证明。
private func subtitleSearchCompatibilityIssue(_ subtitle: SubtitleInfo) -> String? {
  guard let enclosure = MediaIdentifier.normalizedString(subtitle.enclosure) else { return nil }
  let scheme = enclosure.lowercased()
  guard scheme.hasPrefix("http://") || scheme.hasPrefix("https://") else { return nil }
  guard enclosure.contains("mp_sig=") else {
    return "lost the signed enclosure fragment."
  }
  return nil
}

@MainActor
private func subtitleSearchStateLabel(_ state: SubtitleSearchSession.State) -> String {
  switch state {
  case .idle: "idle"
  case .searching: "searching"
  case .interrupted: "interrupted"
  case .completed: "completed"
  case .cancelled: "cancelled"
  case .invalidated: "invalidated"
  case .failed(let message): "failed(\(message))"
  }
}

@MainActor
private func subtitleDownloadStateLabel(_ state: SubtitleDownloadViewModel.State) -> String {
  switch state {
  case .editing: "editing"
  case .submitting(_): "submitting"
  case .completed: "completed"
  case .failed(let message): "failed(\(message))"
  case .invalidated: "invalidated"
  case .closed: "closed"
  }
}

@MainActor
private func makeSubtitleDownloadFolder(
  service: APIService,
  configuredSavePath: String
) async throws -> BackendSubtitleDownloadFolder {
  let directories = try await service.fetchDownloadDirectories()
  guard let directory = directories.first(where: {
    $0.save_path?.trimmingCharacters(in: .whitespacesAndNewlines) == configuredSavePath
  }) else {
    let available = directories.compactMap { $0.save_path?.nilIfBlank }.prefix(8).joined(separator: ", ")
    throw BackendSubtitleDownloadError.unmatchedSavePath(available.isEmpty ? "<none>" : available)
  }
  guard let parentPath = directory.download_path?.nilIfBlank else {
    throw BackendSubtitleDownloadError.missingDownloadPath
  }
  let storage = try localSubtitleDownloadStorage(directory.storage)
  let name = "mp-tv-subtitle-compat-\(UUID().uuidString.lowercased())"
  let path = parentPath.hasSuffix("/") ? parentPath + name : parentPath + "/" + name
  let folder = BackendSubtitleDownloadFolder(storage: storage, path: path, savePath: path)
  return try await createPlannedSubtitleFolder(service: service, folder: folder, name: name, parentPath: parentPath)
}

/// 目录记录在 mkdir 发出前就固定。请求已发出但成功与否未知时，仍删除该路径并留下完整路径。
@MainActor
private func createPlannedSubtitleFolder(
  service: APIService,
  folder: BackendSubtitleDownloadFolder,
  name: String,
  parentPath: String
) async throws -> BackendSubtitleDownloadFolder {
  let created = await mutateBackendStorage(
    service: service, action: "mkdir", name: name, storage: folder.storage, path: parentPath)
  guard created.success else {
    try await throwAfterUnsuccessfulCreate(service: service, folder: folder, created: created)
  }
  return folder
}

@MainActor
private func throwAfterUnsuccessfulCreate(
  service: APIService,
  folder: BackendSubtitleDownloadFolder,
  created: BackendStorageMutation
) async throws -> Never {
  guard created.requestSent else {
    throw BackendSubtitleDownloadError.storageRejected("mkdir", created.message)
  }
  let removed = await removeSubtitleDownloadFolder(service: service, folder: folder)
  if created.serverAnswered && removed {
    throw BackendSubtitleDownloadError.storageRejected(
      "mkdir", "\(created.message) Checked \(folder.savePath)."
    )
  }
  let delete = removed ? "delete request succeeded" : "delete request failed"
  let reason = created.serverAnswered
    ? "server rejected mkdir (\(created.message)) and \(delete)"
    : "mkdir outcome unknown (\(created.message)); \(delete)"
  throw BackendSubtitleDownloadError.cleanupUncertain(
    path: folder.savePath,
    detail: "\(reason). The server may still finish creating this directory. Check this path."
  )
}

@MainActor
private func removeSubtitleDownloadFolder(
  service: APIService,
  folder: BackendSubtitleDownloadFolder
) async -> Bool {
  guard let request = storageMutationRequest(
    service: service, action: "delete", name: nil, storage: folder.storage, path: folder.path
  ) else {
    print("Subtitle download cleanup failed for \(folder.savePath): missing access token or storage URL")
    return false
  }
  let result = await performStorageRequestDespiteCancellation(request, timeoutSeconds: 60)
  if !result.success {
    print("Subtitle download cleanup failed for \(folder.savePath): \(result.message)")
  }
  return result.success
}

private enum SubtitleDownloadEnd: Equatable {
  case accepted
  case serverRejected(String)
  /// requestSent 为 false 时下载请求还没发出，删除隔离目录就是最终清理。
  case interrupted(String, requestSent: Bool)

  var remoteFinished: Bool {
    switch self {
    case .accepted, .serverRejected, .interrupted(_, false): true
    case .interrupted(_, true): false
    }
  }
}

private struct SubtitleIsolationCleanup: Equatable {
  let path: String
  let deleteSucceeded: Bool
  let remoteFinished: Bool

  var sceneRestored: Bool { remoteFinished && deleteSucceeded }

  var logLine: String {
    if !remoteFinished {
      let delete = deleteSucceeded ? "delete request succeeded" : "delete request failed"
      return "Subtitle cleanup is uncertain for \(path); \(delete). The server may still recreate this directory and write the subtitle. Check this path after the backend request ends."
    }
    if deleteSucceeded {
      return "Subtitle isolation removed \(path)."
    }
    return "Failed to delete isolated subtitle directory \(path). Remove that directory on the backend."
  }
}

private func finishSubtitleIsolation(
  folder: BackendSubtitleDownloadFolder,
  remoteFinished: Bool,
  remove: () async -> Bool
) async -> SubtitleIsolationCleanup {
  let deleteSucceeded = await remove()
  return SubtitleIsolationCleanup(
    path: folder.savePath, deleteSucceeded: deleteSucceeded, remoteFinished: remoteFinished)
}

@MainActor
private func downloadFirstSubtitle(
  session: SubtitleSearchSession,
  savePath: String
) async -> SubtitleDownloadEnd {
  guard let row = session.rows.first(where: {
    MediaIdentifier.normalizedString($0.subtitle.enclosure) != nil
  }) else {
    return .interrupted(
      "Subtitle search completed without a row that has an enclosure.", requestSent: false)
  }
  let model = session.downloadModel(for: row.subtitle)
  await model.loadDirectories()
  if let directoryError = model.directoryError {
    return .interrupted("Subtitle download directories failed: \(directoryError)", requestSent: false)
  }
  model.selectSavePath(savePath)
  guard model.canSubmit, let task = model.submit() else {
    return .interrupted(
      "Subtitle download did not start for media \(model.mediaSource.rawValue):\(model.mediaId).",
      requestSent: false
    )
  }
  let finished = await waitForVoidTask(task, seconds: 180)
  // 等下载任务自己结束后再读 remoteExchange。超时取消和响应同时到达时，以接口是否已经返回为准。
  switch model.remoteExchange {
  case .failed(.notSent):
    return .interrupted("Subtitle download stopped before submission.", requestSent: false)
  case .succeeded, .failed(.rejected), .failed(.businessFailure):
    // 同步接口已经返回，仍须清理可能部分写入的字幕。
    break
  case .pending, .failed(.unknown):
    model.close()
    let reason = Task.isCancelled
      ? "cancelled before the server response"
      : (!finished
        ? "timed out before the server response"
        : "ended without a finished server response")
    return .interrupted(reason, requestSent: true)
  }
  guard case .completed = model.state else {
    return .serverRejected(
      "Subtitle download ended in \(subtitleDownloadStateLabel(model.state)). \(model.failure ?? "")"
    )
  }
  guard let enclosure = row.subtitle.enclosure else {
    return .serverRejected("Downloaded subtitle row lost its enclosure.")
  }
  guard session.downloadedEnclosures.contains(enclosure) else {
    return .serverRejected("A successful subtitle download must mark that enclosure as downloaded.")
  }
  return .accepted
}

private func waitForVoidTask(_ task: Task<Void, Never>, seconds: Double) async -> Bool {
  await withTaskCancellationHandler {
    let finished = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await task.value
        return !task.isCancelled
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(seconds))
        return false
      }
      let finished = await group.next() ?? false
      if !finished {
        task.cancel()
      }
      group.cancelAll()
      return finished
    }
    if !finished {
      await task.value
    }
    return finished && !task.isCancelled
  } onCancel: {
    task.cancel()
  }
}

@MainActor
private func mutateBackendStorage(
  service: APIService,
  action: String,
  name: String?,
  storage: String,
  path: String
) async -> BackendStorageMutation {
  guard let request = storageMutationRequest(
    service: service, action: action, name: name, storage: storage, path: path
  ) else {
    let missingToken = service.token?.nilIfBlank == nil
    return BackendStorageMutation(
      success: false,
      message: missingToken ? "missing access token" : "invalid storage URL",
      serverAnswered: false,
      requestSent: false
    )
  }
  return await executeStorageRequest(request)
}

@MainActor
private func storageMutationRequest(
  service: APIService,
  action: String,
  name: String?,
  storage: String,
  path: String
) -> URLRequest? {
  guard service.token?.nilIfBlank != nil else { return nil }
  guard var components = URLComponents(string: "\(service.baseURL)/api/v1/storage/\(action)") else {
    return nil
  }
  if let name {
    components.queryItems = [URLQueryItem(name: "name", value: name)]
  }
  guard let url = components.url, let token = service.token?.nilIfBlank else { return nil }
  var request = URLRequest(url: url)
  request.httpMethod = "POST"
  request.timeoutInterval = 60
  request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
  request.setValue("application/json", forHTTPHeaderField: "Content-Type")
  request.httpBody = try? JSONSerialization.data(withJSONObject: [
    "path": path,
    "storage": storage,
    "type": "dir",
  ])
  return request
}

private enum StorageRequestRace: Sendable {
  case finished(BackendStorageMutation)
  case timedOut
}

/// 父任务取消不能带走清理请求。请求在独立任务里发出，超时会取消该请求并等它结束。
private func performStorageRequestDespiteCancellation(
  _ request: URLRequest,
  timeoutSeconds: Double
) async -> BackendStorageMutation {
  await Task.detached {
    await withTaskGroup(of: StorageRequestRace.self) { group in
      group.addTask {
        .finished(await executeStorageRequest(request))
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        return .timedOut
      }
      let first = await group.next() ?? .timedOut
      group.cancelAll()
      if case .finished(let mutation) = first {
        return mutation
      }
      return BackendStorageMutation(
        success: false,
        message: "storage request timed out",
        serverAnswered: false,
        requestSent: true
      )
    }
  }.value
}

private func executeStorageRequest(_ request: URLRequest) async -> BackendStorageMutation {
  // 调用 data(for:) 之前已经取消的，请求还没发出。进入 data(for:) 之后的取消仍算已发出。
  if Task.isCancelled {
    return BackendStorageMutation(
      success: false,
      message: "cancelled before the storage request started",
      serverAnswered: false,
      requestSent: false
    )
  }
  do {
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
    let envelope = try? JSONDecoder().decode(BackendStorageActionEnvelope.self, from: data)
    let message = trimmedNonEmpty([envelope?.message_i18n, envelope?.message]) ?? "HTTP \(status)"
    let success = (200...299).contains(status) && envelope?.success == true
    return BackendStorageMutation(
      success: success, message: message, serverAnswered: true, requestSent: true)
  } catch {
    return BackendStorageMutation(
      success: false,
      message: error.localizedDescription,
      serverAnswered: false,
      requestSent: true
    )
  }
}

@MainActor
final class BackendSubtitleSearchSampleTests: XCTestCase {
  func testTitleAndMediaSamplesUseProductionSubtitleRequests() {
    let built = backendSubtitleSearchSamples(
      service: APIService.isolatedTestingInstance(),
      titleQueries: ["流浪地球", "  "],
      mediaIDs: ["tmdb:603", "not-an-id"],
      mediaType: "电影",
      season: 0,
      sites: "1,2"
    )
    XCTAssertEqual(built.rejectedMediaIDs, ["not-an-id"])
    XCTAssertEqual(
      built.samples.map(\.label),
      ["subtitle title 流浪地球", "subtitle media tmdb:603"]
    )
    guard built.samples.count == 2 else { return }
    guard case .title(let keyword) = built.samples[0].request.kind else {
      return XCTFail("Expected a title subtitle search.")
    }
    XCTAssertEqual(keyword, "流浪地球")
    XCTAssertEqual(built.samples[0].request.sites, "1,2")
    XCTAssertNil(built.samples[0].request.initialMediaIdentity)
    guard case .media(let source, let mediaId, let type, let season, let episode) =
      built.samples[1].request.kind
    else {
      return XCTFail("Expected a media subtitle search.")
    }
    XCTAssertEqual(source, "themoviedb")
    XCTAssertEqual(mediaId, "603")
    XCTAssertEqual(type, "电影")
    XCTAssertEqual(season, 0)
    XCTAssertNil(episode)
    XCTAssertEqual(built.samples[1].request.sites, "1,2")
  }

  func testCollectionMediaIsNotASubtitleSample() {
    let built = backendSubtitleSearchSamples(
      service: APIService.isolatedTestingInstance(),
      titleQueries: [],
      mediaIDs: ["douban:123"],
      mediaType: "合集",
      season: nil,
      sites: nil
    )
    XCTAssertTrue(built.samples.isEmpty)
    XCTAssertEqual(built.rejectedMediaIDs, ["douban:123"])
  }

  func testCompleteSubtitleFieldsSurviveDecodingAndSparseRowsStayCompatible() throws {
    let complete = try decodeSubtitleFixture(
      #"{"site":1,"title":"流浪地球","language":"中文","size":1200,"enclosure":"https://example.test/a.srt#mp_sig=abc"}"#
    )
    XCTAssertEqual(complete.site, 1)
    XCTAssertEqual(complete.title, "流浪地球")
    XCTAssertEqual(complete.language, "中文")
    XCTAssertEqual(complete.size, 1200)
    XCTAssertEqual(complete.enclosure, "https://example.test/a.srt#mp_sig=abc")
    XCTAssertNil(subtitleSearchCompatibilityIssue(complete))

    let sparse = try decodeSubtitleFixture(
      #"{"language":null,"size":0.0,"title":null,"enclosure":"magnet:?xt=urn:btih:abc"}"#
    )
    XCTAssertNil(sparse.language)
    XCTAssertNil(sparse.title)
    XCTAssertEqual(sparse.size, 0)
    XCTAssertNil(subtitleSearchCompatibilityIssue(sparse))

    let unsigned = try decodeSubtitleFixture(#"{"enclosure":"https://example.test/a.srt"}"#)
    XCTAssertEqual(
      subtitleSearchCompatibilityIssue(unsigned),
      "lost the signed enclosure fragment."
    )
  }

  func testSubtitleDownloadIsolationRejectsCloudStorageBeforeCreatingAFolder() {
    XCTAssertEqual(try localSubtitleDownloadStorage(nil), "local")
    XCTAssertEqual(try localSubtitleDownloadStorage(" local "), "local")
    XCTAssertThrowsError(try localSubtitleDownloadStorage("u115")) { error in
      XCTAssertEqual(
        (error as? BackendSubtitleDownloadError)?.errorDescription,
        "Subtitle download isolation only supports local storage. u115 needs the parent directory id, so this test will not create a folder there."
      )
    }
  }

  private func decodeSubtitleFixture(_ json: String) throws -> SubtitleInfo {
    try JSONDecoder().decode(SubtitleInfo.self, from: Data(json.utf8))
  }
}

final class BackendCompatibilityReadOnlyTests: XCTestCase {
  @MainActor
  func testReadOnlySystemEnvCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["/system/env"]) { service, config in
      await runBackendCompatibilityStep(
        "/system/env",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        _ = try await service.fetchSystemEnv()
      }
    }
  }

  @MainActor
  func testReadOnlyDashboardCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["dashboard endpoints"]) { service, config in
      await runBackendCompatibilityStep(
        "dashboard endpoints",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        _ = try await service.fetchStatistic()
        let storage = try await service.fetchStorage()
        _ = try await service.fetchDownloaderInfo()

        XCTAssertGreaterThanOrEqual(storage.total_storage, 0)
        XCTAssertGreaterThanOrEqual(storage.used_storage, 0)
      }
    }
  }

  @MainActor
  func testReadOnlySystemAndConfigurationCompatibility() async throws {
    try await withReadOnlyBackend(
      requiring: [
        "global settings",
        "settings page backend version",
        "sites",
        "media-server settings",
        "filter-rule groups",
        "custom filter rules",
        "indexer sites",
        "storages",
        "download paths",
        "library directories",
        "download clients",
      ]
    ) { service, config in
      await runBackendCompatibilityStep("global settings", service: service, config: config) {
        let settings = try await service.fetchSettings()
        let backendVersion = try XCTUnwrap(
          settings.BACKEND_VERSION?.nilIfBlank,
          "Global settings should expose BACKEND_VERSION for \(config.activeAccountDiagnostic)."
        )
        let status = BackendCompatibilityRegistry.current.status(for: backendVersion)
        XCTAssertEqual(
          status, .registered,
          "Backend \(backendVersion) must be a registered compatible version for \(config.activeAccountDiagnostic); status: \(status.rawValue)."
        )
      }
      await runBackendCompatibilityStep(
        "settings page backend version",
        service: service,
        config: config
      ) {
        let viewModel = SystemViewModel(apiService: service)
        await viewModel.loadSystemInfo()
        XCTAssertNotNil(
          viewModel.backendVersion?.nilIfBlank,
          "Settings page should display MoviePilot version for \(config.activeAccountDiagnostic)."
        )
      }
      await runBackendCompatibilityStep("sites", service: service, config: config) {
        _ = try await service.fetchSites()
      }
      await runBackendCompatibilityStep(
        "media-server settings",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        _ = try await service.fetchMediaServers()
      }
      await runBackendCompatibilityStep(
        "filter-rule groups",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        _ = try await service.fetchFilterRuleGroups()
      }
      await runBackendCompatibilityStep(
        "custom filter rules",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        _ = try await service.fetchCustomFilterRules()
      }
      await runBackendCompatibilityStep(
        "indexer sites",
        service: service,
        config: config,
        requirement: .permission(.search)
      ) {
        _ = try await service.fetchIndexerSites()
      }
      await runBackendCompatibilityStep("storages", service: service, config: config) {
        _ = try await service.fetchStorages()
      }
      // v3.3.5 起 `/download/paths` 要资源搜索/订阅/下载管理之一；更早版本任何登录用户
      // 都可读，这里按新版本要求选账号，少数旧版本账号会跳过而不是失败。
      await runBackendCompatibilityStep(
        "download paths",
        service: service,
        config: config,
        requirement: .anyPermission(
          categories: [.subscribe],
          features: [.resource, .downloading])
      ) {
        _ = try await service.fetchDownloadDirectories()
      }
      // v3.3.5 起 `/storage/directories` 要「管理 + 文件管理」；只有 manage、没有
      // 文件管理的账号会跳过而不是失败。TV 已按“目录失败不拖垮整理面板”容忍 403。
      await runBackendCompatibilityStep(
        "library directories",
        service: service,
        config: config,
        requirement: .feature(.fileManager)
      ) {
        _ = try await service.fetchLibraryDirectories()
      }
      await runBackendCompatibilityStep("download clients", service: service, config: config) {
        _ = try await service.fetchDownloadClients()
      }
    }
  }

  @MainActor
  func testReadOnlyOperationalStateCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["transfer history"]) { service, config in
      for title in config.recognitionTitles {
        do {
          _ = try await service.recognizeMedia(title: title)
        } catch {
          XCTFail("Failed to recognize read-only title sample \(title): \(error)")
        }

        let tmdbID = try await service.recognizeTmdbId(title: title)
        XCTAssertGreaterThanOrEqual(
          tmdbID ?? 0,
          0,
          "TMDB recognition should return a non-negative ID or nil for \(title)"
        )
      }

      await runBackendCompatibilityStep(
        "transfer history",
        service: service,
        config: config,
        requirement: .permission(.manage)
      ) {
        let history = try await service.fetchTransferHistory(page: 1, count: 20, title: nil)
        XCTAssertGreaterThanOrEqual(history.total, 0)
        XCTAssertLessThanOrEqual(history.list.count, 20)
      }
    }
  }

  @MainActor
  func testReadOnlyReorganizePreviewCompatibility() async throws {
    var didRunPreview = false
    try await withReadOnlyBackend(requiring: ["manual reorganize preview"]) { service, config in
      let didRunForAccount = await runBackendCompatibilityStep(
        "manual reorganize preview",
        service: service,
        config: config,
        requirement: .permission(.manage)
      ) {
        let historyResponse = try await service.fetchTransferHistory(page: 1, count: 20, title: nil)
        guard
          let history = historyResponse.list.first(where: { $0.src_fileitem != nil }),
          let sourceFileItem = history.src_fileitem
        else {
          print(
            "Skipping manual reorganize preview for \(config.activeAccountDiagnostic): no transfer history with a source file item."
          )
          return false
        }

        let viewModel = ReorganizeViewModel(
          logIds: [history.id],
          fileItem: sourceFileItem,
          targetStorage: history.dest_storage?.nilIfBlank,
          apiService: service
        )
        let submittedForm = viewModel.preparedSingleSubmissionForm()
        XCTAssertNil(
          submittedForm.media_source,
          "Automatic reorganize preview must omit media_source when media_id is empty."
        )
        XCTAssertNil(
          submittedForm.media_id,
          "Automatic reorganize preview must omit both halves of the optional media identity."
        )

        _ = await viewModel.preview()
        let preview = try XCTUnwrap(viewModel.previewData)
        XCTAssertFalse(
          preview.items.contains { ($0.message ?? "").contains("422") },
          "Production ViewModel preview path must pass MoviePilot request validation."
        )

        XCTAssertEqual(
          preview.summary.total,
          preview.items.count,
          "Preview total must match the returned item count."
        )
        XCTAssertGreaterThanOrEqual(preview.summary.success, 0)
        XCTAssertGreaterThanOrEqual(preview.summary.failed, 0)
        XCTAssertEqual(
          preview.summary.success + preview.summary.failed,
          preview.summary.total,
          "Preview success and failure counts must cover every returned item."
        )
        XCTAssertEqual(
          preview.items.filter(\.success).count,
          preview.summary.success,
          "Preview successful-item count must match the response summary."
        )
        XCTAssertEqual(
          preview.items.filter { !$0.success }.count,
          preview.summary.failed,
          "Preview failed-item count must match the response summary."
        )
        return true
      }
      didRunPreview = didRunPreview || didRunForAccount == true
    }
    if !didRunPreview {
      throw XCTSkip(
        "No accessible backend compatibility account has transfer history with a source file item."
      )
    }
  }

  @MainActor
  func testReadOnlyResourceTitlePagingCompatibility() async throws {
    try await assertResourcePagingCompatibility(mediaSearch: false)
  }

  @MainActor
  func testReadOnlyResourceMediaPagingCompatibility() async throws {
    try await assertResourcePagingCompatibility(mediaSearch: true)
  }

  @MainActor
  private func assertResourcePagingCompatibility(mediaSearch: Bool) async throws {
    let label = mediaSearch ? "resource media paging" : "resource title paging"
    try await withReadOnlyBackend(requiring: [label]) { service, config in
      guard config.testResourceSearchStreams else {
        throw XCTSkip("Enable MOVIEPILOT_COMPAT_TEST_RESOURCE_SEARCH_STREAMS to verify manual paging.")
      }
      let keywords = uniqueStrings(mediaSearch ? config.resourceMediaIDs : config.resourceQueries)
      let settings = try await service.fetchSettings()
      guard ResourceSearchQuery.supportsPaging(backendVersion: BackendVersion(settings.BACKEND_VERSION)) else {
        throw XCTSkip("TV uses legacy search on backend \(settings.BACKEND_VERSION ?? "unknown").")
      }
      print("Manual paging backend=\(settings.BACKEND_VERSION ?? "unknown"), entry=\(label)")
      await runBackendCompatibilityStep(label, service: service, config: config, requirement: .permission(.search)) {
        guard !keywords.isEmpty else {
          XCTFail("Manual paging is enabled but resource \(mediaSearch ? "media IDs" : "title queries") are missing; coverage is incomplete.")
          return
        }
        for keyword in keywords {
          let query = ResourceSearchQuery(
            keyword: keyword, sites: config.resourceSites, isMediaSearch: mediaSearch)
          let initial = try await readResourcePage(service: service, query: query, source: nil, page: 0)
          assertResourceSearchResults(initial.finalItems, label: "\(label) initial page")
          let sources = try XCTUnwrap(initial.sources)
          let successful = sources.filter { $0.error == nil }
          let source = try XCTUnwrap(
            successful.first(where: \.can_continue) ?? successful.first,
            "Initial page must contain a successful source for \(label).")
          let requestedPage = source.can_continue ? source.page + 1 : source.page
          let page = try await readResourcePage(
            service: service, query: query, source: source.source, page: requestedPage)
          // source 原样回传；同来源、同页重试应读取同一页摘要，不推进游标。
          let replay = try await readResourcePage(
            service: service, query: query, source: source.source, page: requestedPage)
          XCTAssertEqual(replay.sources, page.sources, "Same-page retry changed source/page state.")
          XCTAssertTrue(replay.finalItems.map(\.id) == page.finalItems.map(\.id),
            "Same-page retry changed the cached result identities or order.")
          print("Manual paging entry=\(label), initialItems=\(initial.finalItems.count), "
            + "sources=\(sources.count), sourceErrors=\(sources.count - successful.count), "
            + "requestedPage=\(requestedPage), pageItems=\(page.finalItems.count), replay=verified, "
            + "continuation=\(source.can_continue ? "verified" : "unavailable; all successful sources exhausted")")
        }
      }
    }
  }

  @MainActor
  private func readResourcePage(
    service: APIService, query: ResourceSearchQuery, source: String?, page: Int
  ) async throws -> ResourceSearchPage {
    let probe = BackendResourcePageProbe(source: source, page: page)
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await probe.read(service: service, query: query)
      }
      group.addTask {
        try await Task.sleep(for: .seconds(180))
        throw URLError(.timedOut)
      }
      defer { group.cancelAll() }
      try await group.next()
    }
    return probe.page
  }

  @MainActor
  func testReadOnlyResourceSearchCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["resource search"]) { service, config in
      let titleQueries = uniqueStrings(config.resourceQueries)
      let mediaIDs = uniqueStrings(config.resourceMediaIDs)

      guard !titleQueries.isEmpty || !mediaIDs.isEmpty else {
        throw XCTSkip(
          "Set MOVIEPILOT_COMPAT_RESOURCE_QUERY or MOVIEPILOT_COMPAT_RESOURCE_MEDIA_ID to run read-only resource search compatibility checks."
        )
      }

      await runBackendCompatibilityStep(
        "resource search",
        service: service,
        config: config,
        requirement: .permission(.search)
      ) {
        for query in titleQueries {
          let results = try await service.searchResources(.init(keyword: query, sites: config.resourceSites))
          assertResourceSearchResults(
            results,
            label: "resource title search \(query)"
          )
        }

        for mediaID in mediaIDs {
          let results = try await service.searchResources(
            .init(keyword: mediaID, sites: config.resourceSites, isMediaSearch: true))
          assertResourceSearchResults(
            results,
            label: "resource media-id search \(mediaID)"
          )
        }

        if config.testResourceSearchStreams {
          await assertResourceSearchStreamsReadable(service: service, config: config)
        }
      }
    }
  }

  @MainActor
  func testReadOnlySubtitleSearchCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["subtitle search"]) { service, config in
      let titleQueries = uniqueStrings(config.subtitleQueries)
      let mediaIDs = uniqueStrings(config.subtitleMediaIDs)
      guard !titleQueries.isEmpty || !mediaIDs.isEmpty else {
        throw XCTSkip(
          "Set MOVIEPILOT_COMPAT_SUBTITLE_QUERY or MOVIEPILOT_COMPAT_SUBTITLE_MEDIA_ID to run read-only subtitle search compatibility checks."
        )
      }

      await runBackendCompatibilityStep(
        "subtitle search",
        service: service,
        config: config,
        requirement: .permission(.search)
      ) {
        if config.subtitleSeasonInvalid {
          XCTFail("MOVIEPILOT_COMPAT_SUBTITLE_SEASON must be a non-negative integer. Season 0 is valid.")
          return
        }
        let directories = try await service.fetchDownloadDirectories()
        for directory in directories {
          if let savePath = directory.save_path {
            XCTAssertNotNil(
              savePath.nilIfBlank,
              "Download directory save_path must be empty or a usable path, not blank padding."
            )
          }
        }
        let built = backendSubtitleSearchSamples(
          service: service,
          titleQueries: titleQueries,
          mediaIDs: mediaIDs,
          mediaType: config.subtitleMediaType,
          season: config.subtitleSeason,
          sites: config.subtitleSites
        )
        if !built.rejectedMediaIDs.isEmpty {
          XCTFail(
            "Subtitle media IDs must use source:id and a movie or TV type. Rejected: \(built.rejectedMediaIDs.joined(separator: ", "))"
          )
        }
        guard !built.samples.isEmpty else {
          XCTFail("Configured subtitle queries did not produce a TV subtitle search request.")
          return
        }
        for sample in built.samples {
          try await runSubtitleSearch(service: service, sample: sample)
        }
        print(
          "Subtitle search directories=\(directories.count), samples=\(built.samples.count)"
        )
      }
    }
  }

  @MainActor
  func testF209SearchAllActiveSitesContractCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["F-209 all-active-sites search"]) { service, config in
      guard let query = uniqueStrings(config.resourceQueries).first else {
        throw XCTSkip(
          "Set MOVIEPILOT_COMPAT_RESOURCE_QUERY to run the F-209 all-active-sites search contract compatibility check."
        )
      }

      await runBackendCompatibilityStep(
        "F-209 all-active-sites search",
        service: service,
        config: config,
        requirement: .permissions([.search, .manage])
      ) {
        let sites = try await service.fetchSites()
        XCTAssertFalse(sites.isEmpty, "Backend should expose at least one site for the F-209 contract.")
        for site in sites {
          XCTAssertNotNil(
            site.is_active,
            "Site \(site.id) should expose is_active so TV can filter enabled search sites (F-209/F-210)."
          )
        }

        // 真实生产入口负责加载权威站点域并生成“全部站点”参数；测试只独立计算 oracle，
        // 不再自己生成请求参数后直接喂给 API。
        let siteFilter = SiteFilterViewModel(apiService: service)
        await siteFilter.loadSites()
        XCTAssertTrue(siteFilter.hasLoadedSites)
        XCTAssertTrue(siteFilter.siteScope.range.includesAllEnabledSites)
        siteFilter.selectedSites = []

        let allSites = try await service.fetchAllSites()
        XCTAssertFalse(allSites.isEmpty, "/site/ authoritative domain should expose at least one site.")
        for site in allSites {
          XCTAssertNotNil(
            site.is_active,
            "Authoritative-domain site \(site.id) should expose is_active."
          )
        }
        XCTAssertTrue(
          Set(sites.map(\.id)).isSubset(of: Set(allSites.map(\.id))),
          "RSS subscription sites should be a subset of the authoritative domain, so 'all sites' misses no non-RSS search sites."
        )
        XCTAssertEqual(
          Set(siteFilter.availableSites.map(\.id)),
          Set(allSites.filter { $0.is_active?.value == true }.map(\.id)),
          "Production SiteFilter should offer enabled sites only."
        )

        let expectedAllActiveSitesString = allSites
          .filter { $0.is_active?.value == true }
          .map(\.id)
          .sorted()
          .map(String.init)
          .joined(separator: ",")
        guard case .sites(let allActiveSitesString?) = siteFilter.siteQuery(for: .resource) else {
          return XCTFail("The all-sites selection should encode active site IDs.")
        }
        XCTAssertEqual(allActiveSitesString, expectedAllActiveSitesString)

        // 修复后：TV 选「全部站点」显式发送全部启用站点 ID，后端必须接受并产生搜索流。
        let allActiveProbe = await Self.probeSearchStream(
          service.searchTitleStream(keyword: query, sites: allActiveSitesString)
        )
        assertSSEProbe(
          allActiveProbe,
          label: "F-209 all-active-sites stream \(query)",
          requireItems: true
        )

        // 回归：不指定站点（后端默认路径）仍被接受。
        let defaultProbe = await Self.probeSearchStream(
          service.searchTitleStream(keyword: query, sites: nil)
        )
        assertSSEProbe(
          defaultProbe,
          label: "F-209 default-sites stream \(query)",
          requireItems: true
        )
      }
    }
  }

  @MainActor
  func testReadOnlyMediaInfoRequestContractCompatibility() async throws {
    try await withReadOnlyBackend(requiring: ["media info request contract"]) { service, config in
      _ = try await service.fetchSettings()
      await runBackendCompatibilityStep(
        "media info request contract",
        service: service,
        config: config,
        requirement: missingSeasonsRequirement(
          surface: .discovery, backendVersion: service.backendVersion)
      ) {
        let items = try await service.fetchRecommend(
          path: "recommend/tmdb_tvs?with_original_language=zh|en|ja|ko",
          page: 1
        )
        let media = try XCTUnwrap(
          items.first { $0.type == "电视剧" && $0.identity != nil },
          "TMDB TV recommendations should return a TV media item with a backend identity."
        )

        _ = try await service.checkSeasonsNotExists(mediaInfo: media)
      }
    }
  }

  @MainActor
  func testReadOnlyPersonSearchDecodesKnownDoubanImagePayloads() async throws {
    try await withReadOnlyBackend(requiring: ["known Douban person search"]) { service, config in
      await runBackendCompatibilityStep(
        "known Douban person search",
        service: service,
        config: config,
        requirement: .permission(.discovery)
      ) {
        let query = "易中天"
        let people = try await service.searchPerson(query: query, page: 1)
        XCTAssertTrue(
          people.contains { $0.name == query },
          "Person search should decode and include \(query), matching the MP Web person search surface."
        )
      }
    }
  }

  @MainActor
  func testReadOnlyTVSurfaceCompatibilityAndImageRendering() async throws {
    try await withReadOnlyBackend(
      requiring: [
        "subscriptions surface",
        "downloading surface",
        "recommend shelf 流行趋势",
        "explore surfaces",
        "metadata and person search surfaces",
      ]
    ) { service, config in
      _ = try await service.fetchSettings()

      var collector = BackendCompatibilityCollector(service: service)

      await scanMediaServerLatest(service: service, config: config, collector: &collector)
      await scanSubscriptions(service: service, config: config, collector: &collector)

      await scanDownloading(service: service, config: config, collector: &collector)

      await scanRecommendShelves(service: service, config: config, collector: &collector)
      await scanExploreSurfaces(service: service, config: config, collector: &collector)

      await scanMetadataSearches(service: service, config: config, collector: &collector)
      await scanConfiguredCollectionDetails(service: service, config: config, collector: &collector)

      await scanMediaDetailSurfaces(service: service, config: config, collector: &collector)
      await scanSeasonAvailabilityStatus(service: service, config: config, collector: collector)
      await scanPersonDetailSurfaces(service: service, collector: &collector)

      if config.allows(.permission(.discovery)) {
        assertPersonImagesMatchWebSelection(
          Array(collector.peopleByID.values),
          service: service
        )
      }
      await assertImagesRenderable(collector.imageCandidates, service: service)
    }
  }

  @MainActor
  private func scanMediaServerLatest(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    await runBackendCompatibilityStep(
      "media-server latest surface",
      service: service,
      config: config,
      requirement: .superUser
    ) {
      let servers = try await service.fetchMediaServers()
      let enabledServers = servers.filter { $0.enabled?.value ?? false }

      guard !enabledServers.isEmpty else {
        if config.requireMediaServer {
          XCTFail("No enabled media servers configured.")
        }
        return
      }

      let targetServers: [MediaServerConf]
      if let mediaServer = config.mediaServer {
        targetServers = enabledServers.filter { $0.name == mediaServer }
        XCTAssertFalse(
          targetServers.isEmpty,
          "Configured media server is not enabled: \(mediaServer)"
        )
      } else {
        targetServers = enabledServers
      }

      var checkedLatestItems = 0
      for server in targetServers {
        do {
          let latestItems = try await service.fetchMediaServerLatest(server: server.name)
          checkedLatestItems += latestItems.count
          collector.addLatestMedia(latestItems, surface: "home latest media server \(server.name)")
        } catch {
          XCTFail("Failed to read latest media from server \(server.name): \(error)")
        }
      }

      if checkedLatestItems == 0 && config.requireLatestMedia {
        XCTFail("Enabled media servers returned no latest media.")
      }
    }
  }

  @MainActor
  private func scanSubscriptions(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    await runBackendCompatibilityStep(
      "subscriptions surface",
      service: service,
      config: config,
      requirement: .permission(.subscribe)
    ) {
      let subscriptions = try await service.fetchSubscriptions()
      collector.addSubscriptions(subscriptions, surface: "subscriptions list")

      if let account = config.activeAccount, account.token.super_user?.value != true {
        XCTAssertTrue(
          subscriptions.allSatisfy { $0.username == account.account.username },
          "Ordinary account subscription list must be owner-scoped for \(config.activeAccountDiagnostic)."
        )
      }

      for subscription in subscriptions {
        guard let id = subscription.id else { continue }
        do {
          let detail = try await service.fetchSubscription(id: id)
          XCTAssertEqual(detail.id, id)
          collector.addSubscriptions([detail], surface: "subscription detail")
        } catch {
          XCTFail("Failed to read subscription detail \(id): \(error)")
        }
      }
    }
  }

  @MainActor
  private func scanDownloading(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    await runBackendCompatibilityStep(
      "downloading surface",
      service: service,
      config: config,
      requirement: .permission(.manage)
    ) {
      let clients = try await service.fetchDownloadClients()
      for client in clients where client.enabled?.value ?? true {
        do {
          let items = try await service.fetchDownloading(clientName: client.name)
          collector.addDownloading(items, surface: "downloading \(client.name)")
        } catch {
          XCTFail("Failed to read downloading list for \(client.name): \(error)")
        }
      }
    }
  }

  @MainActor
  private func scanRecommendShelves(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    for shelf in RecommendViewModel.allShelves {
      await runBackendCompatibilityStep(
        "recommend shelf \(shelf.title)",
        service: service,
        config: config,
        requirement: .permission(.discovery)
      ) {
        let items = try await service.fetchRecommend(path: shelf.id, page: 1)
        collector.addMedia(items, surface: "recommend shelf \(shelf.title)")
      }
    }

    await runBackendCompatibilityStep(
      "dynamic recommend shelves",
      service: service,
      config: config,
      requirement: .permission(.discovery)
    ) {
      var seenPaths = Set(RecommendViewModel.allShelves.map(\.id))
      for source in try await service.fetchRecommendSources()
      where seenPaths.insert(source.api_path).inserted {
        let items = try await service.fetchRecommend(path: source.api_path, page: 1)
        collector.addMedia(items, surface: "dynamic recommend \(source.name)")
      }
    }
  }

  @MainActor
  private func scanExploreSurfaces(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    let mediaPaths = [
      "discover/tmdb_movies?sort_by=popularity.desc&vote_average=0&vote_count=10",
      "discover/tmdb_tvs?sort_by=popularity.desc&vote_average=0&vote_count=10",
      "discover/douban_movies?sort=U",
      "discover/douban_tvs?sort=U",
      "discover/bangumi?type=2&sort=rank",
      "anilist/discover?sort=POPULARITY_DESC",
      "subscribe/popular?stype=电影&sort_type=count",
      "subscribe/popular?stype=电视剧&sort_type=count",
    ]

    await runBackendCompatibilityStep(
      "explore surfaces",
      service: service,
      config: config,
      requirement: .permission(.discovery)
    ) {
      for path in mediaPaths {
        let items = try await service.fetchRecommend(path: path, page: 1)
        collector.addMedia(items, surface: "explore \(path)")
      }

      let dynamicSources = ExploreViewModel.updatedExtraSourceSnapshot(
        previous: [],
        response: try await service.fetchDiscoverSources()
      )
      for source in dynamicSources {
        for control in PluginFilterControlParser.parse(source.filter_ui) {
          XCTAssertNotNil(
            source.filter_params[control.field],
            "\(source.name) filter \(control.field) must have a default value."
          )
        }
        let path = ExploreViewModel.appendingQuery(
          to: source.api_path,
          values: source.filter_params
        )
        for page in 1...2 {
          let items = try await service.fetchRecommend(path: path, page: page)
          collector.addMedia(items, surface: "dynamic explore \(source.name) page \(page)")
          if source.mediaid_prefix.lowercased() == "tvdb" {
            XCTAssertTrue(items.allSatisfy { $0.identity?.source == "tvdb" })
          }
        }
      }

      let sharePath = "subscribe/shares?stype=电视剧&sort_type=count"
      let shares = try await service.fetchSubscriptionShares(path: sharePath, page: 1)
      collector.addSubscriptionShares(shares, surface: "explore \(sharePath)")
    }
  }

  @MainActor
  private func scanMetadataSearches(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    let mediaQueries = uniqueStrings(config.metadataQueries + collector.derivedSearchQueries(limit: 5))
    let personQueries = uniqueStrings(config.personQueries)
    guard !mediaQueries.isEmpty || !personQueries.isEmpty else { return }

    await runBackendCompatibilityStep(
      "metadata and person search surfaces",
      service: service,
      config: config,
      requirement: .permission(.discovery)
    ) {
      for query in mediaQueries {
        for source in MediaSearchSource.allowed(for: .media) {
          for page in 1...2 {
            let items = try await service.searchMedia(query: query, page: page, source: source)
            collector.addMedia(
              items,
              surface: "\(source.title) metadata search \(query) page \(page)"
            )
          }
        }

        let collections = try await service.searchCollection(
          query: query,
          page: 1,
          source: .themoviedb
        )
        collector.addMedia(collections, surface: "collection search \(query)")
        await scanCollectionDetails(
          service: service,
          collections: collections,
          collector: &collector
        )

        let shares = try await service.searchSubscriptionShares(query: query, page: 1)
        collector.addSubscriptionShares(shares, surface: "subscription share search \(query)")
      }

      for query in personQueries {
        for source in MediaSearchSource.allowed(for: .person) {
          let people = try await service.searchPerson(query: query, page: 1, source: source)
          collector.addPeople(people, surface: "\(source.title) person search \(query)")
        }
      }
    }
  }

  @MainActor
  private func scanConfiguredCollectionDetails(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    await runBackendCompatibilityStep(
      "configured collection details",
      service: service,
      config: config,
      requirement: .permission(.discovery)
    ) {
      for collectionID in uniqueInts(config.collectionIDs).prefix(8) {
        let items = try await service.fetchCollection(
          collectionId: collectionID,
          page: 1,
          title: String(collectionID)
        )
        collector.addMedia(items, surface: "configured collection \(collectionID)")
      }
    }
  }

  @MainActor
  private func scanCollectionDetails(
    service: APIService,
    collections: [MediaInfo],
    collector: inout BackendCompatibilityCollector
  ) async {
    var seenIDs = Set<Int>()
    let candidates = collections
      .compactMap { item -> (id: Int, title: String)? in
        guard let collectionID = item.collection_id, seenIDs.insert(collectionID).inserted else {
          return nil
        }
        return (collectionID, item.compatibilityTitle)
      }
      .prefix(8)

    for candidate in candidates {
      do {
        let items = try await service.fetchCollection(
          collectionId: candidate.id,
          page: 1,
          title: candidate.title
        )
        collector.addMedia(items, surface: "collection detail \(candidate.title)")
      } catch {
        XCTFail("Failed to read collection detail \(candidate.title): \(error)")
      }
    }
  }

  @MainActor
  private func scanMediaDetailSurfaces(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: inout BackendCompatibilityCollector
  ) async {
    let mediaForDetail = representativeMediaForDetail(from: Array(collector.mediaByID.values))

    for media in mediaForDetail {
      do {
        let detail = try await service.fetchMediaDetail(media: media)
        assertEmbeddedDirectorProjection(detail)
        collector.addMedia(detail, surface: "media detail \(media.compatibilityTitle)")

        await runBackendCompatibilityStep(
          "subscription status for \(detail.compatibilityTitle)",
          service: service,
          config: config,
          requirement: .permission(.subscribe)
        ) {
            try await assertSubscriptionStatusReadable(service: service, media: detail)
            _ = try await service.checkSubscription(media: detail)
        }

        do {
          let actors = try await service.fetchMediaActors(detail: detail, page: 1)
          if let expectedSource = detail.auxiliaryContentIdentity?.source {
            XCTAssertTrue(
              actors.allSatisfy {
                MediaIdentifier.normalizeSource($0.source) == expectedSource
              },
              "Media credits returned a mismatched person source for \(detail.compatibilityTitle)."
            )
          }
          collector.addPeople(actors, surface: "media actors \(detail.compatibilityTitle)")
        } catch {
          XCTFail("Failed to read actors for \(detail.compatibilityTitle): \(error)")
        }

        do {
          let recommendations = try await service.fetchMediaRecommendations(detail: detail, page: 1)
          collector.addMedia(
            recommendations,
            surface: "media recommendations \(detail.compatibilityTitle)"
          )
        } catch {
          XCTFail("Failed to read recommendations for \(detail.compatibilityTitle): \(error)")
        }

        do {
          let similar = try await service.fetchMediaSimilar(detail: detail, page: 1)
          collector.addMedia(similar, surface: "media similar \(detail.compatibilityTitle)")
        } catch {
          XCTFail("Failed to read similar media for \(detail.compatibilityTitle): \(error)")
        }

        if detail.type == "电视剧" {
          await scanSeasonSurfaces(service: service, media: detail, collector: &collector)
        }
      } catch {
        XCTFail("Failed to read media detail \(media.compatibilityTitle): \(error)")
      }
    }
  }

  @MainActor
  private func assertEmbeddedDirectorProjection(
    _ media: MediaInfo,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let original = media.directors ?? []
    let resolved = media.resolvedDirectors
    XCTAssertEqual(resolved.count, original.count, file: file, line: line)

    guard let fallback = MediaIdentifier.normalizeSource(media.source),
      ["themoviedb", "douban", "bangumi", "anilist"].contains(fallback)
    else { return }

    for (seed, projected) in zip(original, resolved)
    where MediaIdentifier.normalizedString(seed.source) == nil {
      XCTAssertEqual(projected.source, fallback, file: file, line: line)
      XCTAssertEqual(projected.raw_id, seed.raw_id, file: file, line: line)
    }
  }

  @MainActor
  private func scanSeasonSurfaces(
    service: APIService,
    media: MediaInfo,
    collector: inout BackendCompatibilityCollector
  ) async {
    do {
      let seasons = try await service.getMediaSeasons(media: media)
      collector.addSeasons(seasons, surface: "media seasons \(media.compatibilityTitle)")
    } catch {
      XCTFail("Failed to read seasons for \(media.compatibilityTitle): \(error)")
    }

    guard media.identity?.source == "themoviedb", let tmdbID = media.tmdb_id else { return }
    do {
      let groups = try await service.fetchEpisodeGroups(tmdbId: tmdbID)
      for group in groups {
        do {
          let seasons = try await service.getGroupSeasons(groupId: group.id)
          collector.addSeasons(
            seasons,
            surface: "episode group \(group.name) for \(media.compatibilityTitle)"
          )
        } catch {
          XCTFail("Failed to read group seasons \(group.name) for \(media.compatibilityTitle): \(error)")
        }
      }
    } catch {
      XCTFail("Failed to read episode groups for \(media.compatibilityTitle): \(error)")
    }
  }

  @MainActor
  private func scanSeasonAvailabilityStatus(
    service: APIService,
    config: BackendCompatibilityConfig,
    collector: BackendCompatibilityCollector
  ) async {
    guard config.checkSeasonAvailability else { return }

    let series = representativeMediaForDetail(from: Array(collector.mediaByID.values))
      .filter { $0.type == "电视剧" }
      .prefix(8)

    await runBackendCompatibilityStep(
      "season availability status",
      service: service,
      config: config,
      requirement: missingSeasonsRequirement(
        surface: .subscribe, backendVersion: service.backendVersion)
    ) {
      for media in series {
        let missingItems = try await service.checkSeasonsNotExists(mediaInfo: media)
        for item in missingItems {
          XCTAssertGreaterThanOrEqual(
            item.season,
            0,
            "Invalid season availability status for \(media.compatibilityTitle)"
          )
          XCTAssertGreaterThanOrEqual(
            item.total_episode,
            0,
            "Invalid total episode count for \(media.compatibilityTitle)"
          )
        }
      }
    }
  }

  @MainActor
  private func scanPersonDetailSurfaces(
    service: APIService,
    collector: inout BackendCompatibilityCollector
  ) async {
    let peopleForDetail = representativePeopleForDetail(from: Array(collector.peopleByID.values))

    for person in peopleForDetail {
      guard let personID = person.raw_id,
        let source = person.source,
        ["themoviedb", "douban", "bangumi", "anilist"].contains(source)
      else {
        continue
      }
      do {
        let detail = try await service.fetchPersonDetail(personId: personID, source: source)
        collector.addPerson(detail, surface: "person detail \(person.compatibilityName)")
      } catch {
        let diagnostic = await readOnlyGETDiagnostic(
          service: service,
          path: "/\(personSourcePath(source))/person/\(personID)"
        )
        XCTFail(
          "Failed to read person detail \(person.compatibilityName): \(error). \(diagnostic)"
        )
      }

      do {
        let credits = try await service.fetchPersonCredits(
          personId: personID,
          source: source,
          page: 1
        )
        collector.addMedia(credits, surface: "person credits \(person.compatibilityName)")
      } catch {
        XCTFail("Failed to read person credits \(person.compatibilityName): \(error)")
      }
    }
  }

  @MainActor
  private func assertResourceSearchResults(
    _ results: [Context],
    label: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertFalse(results.isEmpty, "Expected at least one result for \(label)", file: file, line: line)

    for result in results.prefix(50) {
      XCTAssertTrue(
        result.media_info != nil || result.torrent_info != nil || result.meta_info != nil,
        "Resource result must include media_info, torrent_info, or meta_info for \(label)",
        file: file,
        line: line
      )

      if let torrent = result.torrent_info {
        XCTAssertGreaterThanOrEqual(
          torrent.size,
          0,
          "Torrent size must be non-negative for \(label)",
          file: file,
          line: line
        )
      }
    }
  }

  @MainActor
  private func assertResourceSearchStreamsReadable(
    service: APIService,
    config: BackendCompatibilityConfig
  ) async {
    let titleQueries = uniqueStrings(config.resourceQueries).prefix(3)
    let mediaIDs = uniqueStrings(config.resourceMediaIDs).prefix(3)

    for query in titleQueries {
      let result = await Self.probeSearchStream(
        service.searchTitleStream(keyword: query, sites: config.resourceSites)
      )
      assertSSEProbe(result, label: "resource title stream \(query)", requireItems: true)
    }

    for mediaID in mediaIDs {
      let result = await Self.probeSearchStream(
        service.searchMediaStream(
          keyword: mediaID,
          type: nil,
          area: nil,
          title: nil,
          year: nil,
          season: nil,
          sites: config.resourceSites
        )
      )
      assertSSEProbe(result, label: "resource media stream \(mediaID)", requireItems: true)
    }
  }

  private func assertSSEProbe(
    _ result: BackendStreamProbeResult,
    label: String,
    requireItems: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertFalse(result.timedOut, "\(label) timed out before producing a terminal event", file: file, line: line)
    XCTAssertNil(result.errorMessage, "\(label) returned stream error: \(result.errorMessage ?? "")", file: file, line: line)
    XCTAssertGreaterThan(result.eventCount, 0, "\(label) produced no decodable SSE events", file: file, line: line)
    XCTAssertTrue(result.sawTerminalEvent, "\(label) produced events but no terminal SSE event", file: file, line: line)
    if requireItems {
      XCTAssertGreaterThan(
        result.itemCount, 0, "\(label) completed without any search results", file: file, line: line
      )
    }
  }

  @MainActor
  private func assertImagesRenderable(
    _ candidates: [BackendImageCandidate],
    service: APIService
  ) async {
    let bangumiSettings = BackendBangumiImageProxySettings(
      enabled: service.settings?.BANGUMI_PROXY_ENABLE?.value == true,
      domain: service.settings?.BANGUMI_IMAGE_DOMAIN ?? ""
    )
    var seenURLs = Set<String>()
    var uniqueCandidates: [BackendImageCandidate] = []
    var checkedImages = 0
    var webAlignedFailures = 0

    for candidate in candidates {
      let urlString = candidate.url.absoluteString
      guard seenURLs.insert(urlString).inserted else { continue }

      assertProxyURLPreservesRawImage(candidate, bangumiSettings: bangumiSettings)
      uniqueCandidates.append(candidate)
    }

    var start = 0
    let batchSize = 12
    while start < uniqueCandidates.count {
      let end = Swift.min(start + batchSize, uniqueCandidates.count)
      let batch = Array(uniqueCandidates[start..<end])
      let results = await Self.fetchImageBatch(batch, token: service.token)

      for result in results {
        let candidate = result.candidate
        if let failureReason = Self.imageFailureReason(result, requireTVDecode: true) {
          guard
            let webCandidate = Self.webEquivalentImageCandidate(
              for: candidate,
              baseURL: service.baseURL,
              useImageCache: service.useImageCache,
              bangumiSettings: bangumiSettings
            )
          else {
            webAlignedFailures += 1
            continue
          }

          let webResult = await Self.fetchImage(webCandidate, token: service.token)
          if Self.imageFailureReason(webResult, requireTVDecode: false) != nil {
            webAlignedFailures += 1
            continue
          }

          XCTFail(
            "TV image failed but MP Web equivalent succeeds for \(candidate.diagnosticLabel): \(failureReason), web url: \(webCandidate.url.absoluteString)"
          )
          continue
        }

        let image = UIImage(data: result.data ?? Data())
        XCTAssertGreaterThan(
          image?.size.width ?? 0, 0, "Decoded image width is zero for \(candidate.diagnosticLabel)")
        XCTAssertGreaterThan(
          image?.size.height ?? 0, 0, "Decoded image height is zero for \(candidate.diagnosticLabel)")
        checkedImages += 1
      }

      start = end
    }

    print(
      "Backend compatibility checked \(checkedImages) tvOS-decodable images from \(uniqueCandidates.count) unique image URLs. MP Web-aligned image failures: \(webAlignedFailures)."
    )
  }

  @MainActor
  private func assertPersonImagesMatchWebSelection(
    _ people: [Person],
    service: APIService,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let supportedSources = Set(["themoviedb", "douban", "bangumi", "anilist"])
    let supportedPeople = people.filter { $0.source.map(supportedSources.contains) == true }
    XCTAssertFalse(
      supportedPeople.isEmpty,
      "Person image compatibility collected no Web-supported people.",
      file: file,
      line: line
    )

    for person in supportedPeople {
      let rawURL = person.compatibilityRawImageURL(using: service)
      // 数据源官方默认空白图（豆瓣 personage-default/celebrity-default、
      // AniList anilistcdn/.../default.jpg、Bangumi no_icon_*）在 TV 端统一
      // 拦截为占位符，不参与 Web 对齐。
      let isFilteredPlaceholder =
        (rawURL?.contains("doubanio.com") == true
          && (rawURL?.contains("personage-default") == true
            || rawURL?.contains("celebrity-default") == true))
        || (rawURL?.contains("anilist.co") == true
          && rawURL?.contains("anilistcdn") == true
          && rawURL?.contains("default.jpg") == true)
        || (rawURL.map(Self.isBangumiImageURL) == true
          && rawURL?.contains("no_icon") == true)
      let expectedURL =
        isFilteredPlaceholder
        ? nil
        : rawURL.flatMap {
          Self.webDisplayImageURL(
            $0,
            baseURL: service.baseURL,
            useImageCache: service.useImageCache,
            bangumiProxyEnabled: service.settings?.BANGUMI_PROXY_ENABLE?.value == true,
            bangumiImageDomain: service.settings?.BANGUMI_IMAGE_DOMAIN
          )
        }

      if isFilteredPlaceholder {
        XCTAssertNil(
          person.imageURLs(using: service).profile,
          "Official placeholder must use the local fallback for \(person.compatibilityName) [\(person.source ?? "unknown")]",
          file: file,
          line: line
        )
        continue
      }

      // Web 有图时，TV 仍须选同一张。
      guard let expected = expectedURL?.absoluteString else { continue }

      XCTAssertEqual(
        person.imageURLs(using: service).profile?.absoluteString,
        expected,
        "Person image selection differs from MP Web for \(person.compatibilityName) [\(person.source ?? "unknown")]",
        file: file,
        line: line
      )
    }
  }

  private static func imageFailureReason(
    _ result: BackendImageFetchResult,
    requireTVDecode: Bool
  ) -> String? {
    let candidate = result.candidate
    if let errorDescription = result.errorDescription {
      return "Failed to fetch/decode image for \(candidate.diagnosticLabel): \(errorDescription)"
    }

    guard let statusCode = result.statusCode else {
      return "Image response is not HTTP for \(candidate.diagnosticLabel)"
    }

    guard (200...299).contains(statusCode) else {
      return "Image HTTP \(statusCode) for \(candidate.diagnosticLabel), content-type: \(result.contentType)\(result.previewSuffix)"
    }

    guard let data = result.data, !data.isEmpty else {
      return "Image data is empty for \(candidate.diagnosticLabel)"
    }

    if result.isNonImagePayload {
      return
        "Image endpoint returned non-image payload for \(candidate.diagnosticLabel), content-type: \(result.contentType), bytes: \(data.count)\(result.previewSuffix)"
    }

    if requireTVDecode, UIImage(data: data) == nil {
      return
        "tvOS cannot decode image for \(candidate.diagnosticLabel), content-type: \(result.contentType), bytes: \(data.count)\(result.previewSuffix)"
    }

    return nil
  }

  private static func webEquivalentImageCandidate(
    for candidate: BackendImageCandidate,
    baseURL: String,
    useImageCache: Bool,
    bangumiSettings: BackendBangumiImageProxySettings
  ) -> BackendImageCandidate? {
    guard let rawURLString = candidate.rawURLString?.nilIfBlank else {
      return nil
    }
    guard
      let webURL = webDisplayImageURL(
        rawURLString,
        baseURL: baseURL,
        useImageCache: useImageCache,
        bangumiProxyEnabled: bangumiSettings.enabled,
        bangumiImageDomain: bangumiSettings.domain
      )
    else {
      return nil
    }

    return BackendImageCandidate(
      surface: "\(candidate.surface) [MP Web]",
      record: candidate.record,
      field: candidate.field,
      rawURLString: rawURLString,
      url: webURL
    )
  }

  private static func webDisplayImageURL(
    _ rawURLString: String,
    baseURL: String,
    useImageCache: Bool,
    bangumiProxyEnabled: Bool,
    bangumiImageDomain: String?
  ) -> URL? {
    let value = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }

    guard isHTTPURLString(value) else {
      return URL(string: value, relativeTo: URL(string: baseURL))?.absoluteURL
    }

    if isBangumiImageURL(value), bangumiProxyEnabled {
      let target = webBangumiImageProxyURL(value, baseURL: bangumiImageDomain ?? "")
      return proxiedWebImageURL(target, baseURL: baseURL, proxy: true, cache: useImageCache)
    }

    if useImageCache {
      return cachedWebImageURL(value, baseURL: baseURL)
    }

    if isDoubanImageURL(value) {
      return proxiedWebImageURL(value, baseURL: baseURL, proxy: false)
    }

    return URL(string: value)
  }

  private static func proxiedWebImageURL(
    _ rawURLString: String,
    baseURL: String,
    proxy: Bool,
    cache: Bool = false
  ) -> URL? {
    guard let encodedURL = encodeURIComponent(rawURLString) else { return nil }
    var urlString = "\(baseURL)/api/v1/system/img/\(proxy ? 1 : 0)?imgurl=\(encodedURL)"
    if cache {
      urlString += "&cache=true"
    }
    return URL(string: urlString)
  }

  private static func cachedWebImageURL(_ rawURLString: String, baseURL: String) -> URL? {
    guard let encodedURL = encodeURIComponent(rawURLString) else { return nil }
    return URL(string: "\(baseURL)/api/v1/system/cache/image?url=\(encodedURL)")
  }

  private static func isBangumiImageURL(_ rawURLString: String) -> Bool {
    guard let host = URLComponents(string: rawURLString)?.host?.lowercased() else {
      return false
    }
    return ["bgm.tv", "bangumi.tv", "bangumi.lol"].contains { domain in
      host == domain || host.hasSuffix(".\(domain)")
    }
  }

  private static func webBangumiImageProxyURL(_ imageURL: String, baseURL: String) -> String {
    guard isBangumiImageURL(imageURL) else { return imageURL }
    let rawBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rawBaseURL.isEmpty else { return imageURL }
    let candidate = rawBaseURL.contains("://") ? rawBaseURL : "https://\(rawBaseURL)"
    guard let proxyComponents = URLComponents(string: candidate),
      let scheme = proxyComponents.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      let proxyHost = proxyComponents.host,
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
      if sourceHost.caseInsensitiveCompare(proxyHost) == .orderedSame { return imageURL }
      let query = sourceComponents.percentEncodedQuery.map { "?\($0)" } ?? ""
      return normalizedBaseURL + sourceComponents.percentEncodedPath + query
    }
    return "\(normalizedBaseURL)/\(imageURL)"
  }

  private static func isDoubanImageURL(_ rawURLString: String) -> Bool {
    rawURLString.contains("doubanio.com")
  }

  private static func isHTTPURLString(_ rawURLString: String) -> Bool {
    guard let scheme = URLComponents(string: rawURLString)?.scheme?.lowercased() else {
      return false
    }
    return scheme == "http" || scheme == "https"
  }

  private static func encodeURIComponent(_ value: String) -> String? {
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    return value.addingPercentEncoding(withAllowedCharacters: allowed)
  }

  private static func fetchImageBatch(
    _ candidates: [BackendImageCandidate],
    token: String?
  ) async -> [BackendImageFetchResult] {
    await withTaskGroup(of: BackendImageFetchResult.self) { group in
      for candidate in candidates {
        group.addTask {
          await fetchImage(candidate, token: token)
        }
      }

      var results: [BackendImageFetchResult] = []
      for await result in group {
        results.append(result)
      }
      return results
    }
  }

  private static func fetchImage(
    _ candidate: BackendImageCandidate,
    token: String?
  ) async -> BackendImageFetchResult {
    do {
      var request = URLRequest(url: candidate.url)
      request.timeoutInterval = 15
      if let token {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      }

      let (data, response) = try await URLSession.shared.data(for: request)
      let httpResponse = response as? HTTPURLResponse
      return BackendImageFetchResult(
        candidate: candidate,
        statusCode: httpResponse?.statusCode,
        contentType: httpResponse?.contentTypeDescription ?? "unknown",
        data: data,
        bodyPreview: Self.responsePreview(from: data, contentType: httpResponse?.contentTypeDescription),
        errorDescription: nil
      )
    } catch {
      return BackendImageFetchResult(
        candidate: candidate,
        statusCode: nil,
        contentType: "unknown",
        data: nil,
        bodyPreview: nil,
        errorDescription: String(describing: error)
      )
    }
  }

  fileprivate static func probeSearchStream(
    _ stream: AsyncThrowingStream<SearchStreamEvent, Error>,
    timeoutSeconds: UInt64 = 45,
    maxEvents: Int? = 40
  ) async -> BackendStreamProbeResult {
    await withTaskGroup(of: BackendStreamProbeResult.self) { group in
      group.addTask {
        await readSearchStream(stream, maxEvents: maxEvents)
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
        return BackendStreamProbeResult(
          eventCount: 0,
          itemCount: 0,
          sawTerminalEvent: false,
          errorMessage: nil,
          timedOut: true
        )
      }

      let result = await group.next()
        ?? BackendStreamProbeResult(
          eventCount: 0,
          itemCount: 0,
          sawTerminalEvent: false,
          errorMessage: "Stream probe finished without a result.",
          timedOut: false
        )
      group.cancelAll()
      return result
    }
  }

  private static func readSearchStream(
    _ stream: AsyncThrowingStream<SearchStreamEvent, Error>,
    maxEvents: Int?
  ) async -> BackendStreamProbeResult {
    var eventCount = 0
    var itemCount = 0
    var sawTerminalEvent = false
    var streamError: String?

    do {
      for try await event in stream {
        if Task.isCancelled { break }
        eventCount += 1
        itemCount += event.items?.count ?? 0

        if event.type == "error" {
          streamError = event.message ?? event.data?.error ?? "Unknown SSE error event."
          sawTerminalEvent = true
          break
        }

        if event.type == "done" || event.enable == false {
          if event.data?.success == false {
            streamError = event.data?.error ?? event.message ?? "SSE terminal event reported failure."
          }
          sawTerminalEvent = true
          break
        }

        if let maxEvents, eventCount >= maxEvents {
          break
        }
      }
    } catch {
      streamError = String(describing: error)
    }

    return BackendStreamProbeResult(
      eventCount: eventCount,
      itemCount: itemCount,
      sawTerminalEvent: sawTerminalEvent,
      errorMessage: streamError,
      timedOut: false
    )
  }

  @MainActor
  private func readOnlyGETDiagnostic(
    service: APIService,
    path: String,
    params: [String: String?] = [:]
  ) async -> String {
    do {
      let url = try compatibilityAPIURL(service: service, path: path, params: params)
      var request = URLRequest(url: url)
      request.timeoutInterval = 15
      if let token = service.token {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      }

      let (data, response) = try await URLSession.shared.data(for: request)
      guard let httpResponse = response as? HTTPURLResponse else {
        return "Diagnostic GET \(path) returned a non-HTTP response."
      }

      return
        "Diagnostic GET \(path) returned HTTP \(httpResponse.statusCode), content-type: \(httpResponse.contentTypeDescription), bytes: \(data.count), \(Self.responsePreview(from: data, contentType: httpResponse.contentTypeDescription))"
    } catch {
      return "Diagnostic GET \(path) failed: \(error)"
    }
  }

  private func personSourcePath(_ source: String?) -> String {
    var sourcePath = source ?? "tmdb"
    if sourcePath == "themoviedb" { sourcePath = "tmdb" }
    return sourcePath
  }

  @MainActor
  private func assertSubscriptionStatusReadable(
    service: APIService,
    media: MediaInfo,
    season: Int? = nil
  ) async throws {
    guard let identity = media.identity else { return }

    let url = try compatibilityAPIURL(
      service: service,
      path: "/subscribe/media/\(identity.mediaId)",
      params: [
        "media_source": identity.source,
        "season": season.map(String.init),
        "title": media.title,
        "year": media.year,
        "mtype": media.type,
      ])
    var request = URLRequest(url: url)
    request.timeoutInterval = 15
    if let token = service.token {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse else {
      throw BackendCompatibilityProbeError.nonHTTPResponse(url.path)
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      throw BackendCompatibilityProbeError.httpStatus(
        httpResponse.statusCode,
        httpResponse.contentTypeDescription,
        data.count,
        Self.responseSnippet(from: data)
      )
    }

    try decodeSubscriptionStatusProbe(data)
  }

  @MainActor
  private func compatibilityAPIURL(
    service: APIService,
    path: String,
    params: [String: String?] = [:]
  ) throws -> URL {
    let endpoint = "\(service.baseURL)/api/v1\(path)"
    guard var components = URLComponents(string: endpoint) else {
      throw BackendCompatibilityProbeError.invalidURL(endpoint)
    }

    var queryItems = components.queryItems ?? []
    for (name, value) in params.sorted(by: { $0.key < $1.key }) {
      if let value {
        queryItems.append(URLQueryItem(name: name, value: value))
      }
    }
    components.queryItems = queryItems.isEmpty ? nil : queryItems

    guard let url = components.url else {
      throw BackendCompatibilityProbeError.invalidURL(endpoint)
    }
    return url
  }

  private func decodeSubscriptionStatusProbe(_ data: Data) throws {
    let decoder = JSONDecoder()
    if let envelope = try? decoder.decode(
      BackendResponseEnvelope<BackendSubscriptionStatusPayload>.self,
      from: data
    ) {
      if envelope.success == false {
        throw BackendCompatibilityProbeError.backendFailure(envelope.message ?? "Request failed")
      }
      if let message = envelope.message, !message.isEmpty, envelope.data == nil {
        throw BackendCompatibilityProbeError.backendFailure(message)
      }
      if envelope.data != nil {
        return
      }
    }

    do {
      _ = try decoder.decode(BackendSubscriptionStatusPayload.self, from: data)
    } catch {
      throw BackendCompatibilityProbeError.decoding(
        String(describing: error),
        Self.responseSnippet(from: data)
      )
    }
  }

  private static func responsePreview(from data: Data, contentType: String?) -> String {
    let prefixHex = data.prefix(16)
      .map { String(format: "%02x", $0) }
      .joined(separator: " ")
    let contentType = contentType?.lowercased() ?? ""

    guard contentType.contains("json") || contentType.contains("text") else {
      return "prefix-hex: \(prefixHex)"
    }

    return "prefix-hex: \(prefixHex), body: \(responseSnippet(from: data))"
  }

  private static func responseSnippet(from data: Data, maxLength: Int = 256) -> String {
    String(decoding: data.prefix(maxLength), as: UTF8.self)
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\r")
  }

  @MainActor
  private func representativeMediaForDetail(from media: [MediaInfo]) -> [MediaInfo] {
    let sorted = media
      .filter { $0.apiMediaId != nil }
      .sorted { $0.compatibilityTitle < $1.compatibilityTitle }
    let maxDetailItems = 24
    var selected: [MediaInfo] = []
    var selectedIDs = Set<String>()
    var seenGroups = Set<String>()

    for item in sorted {
      let group = "\(item.apiMediaId?.split(separator: ":").first.map(String.init) ?? item.source ?? "unknown"):\(item.type ?? "unknown")"
      guard seenGroups.insert(group).inserted else { continue }
      selected.append(item)
      selectedIDs.insert(item.id)
      if selected.count >= maxDetailItems { return selected }
    }

    for item in sorted where !selectedIDs.contains(item.id) {
      selected.append(item)
      if selected.count >= maxDetailItems { break }
    }

    return selected
  }

  @MainActor
  private func representativePeopleForDetail(from people: [Person]) -> [Person] {
    let sorted = people
      .filter { $0.raw_id?.nilIfBlank != nil }
      .sorted { $0.compatibilityName < $1.compatibilityName }
    let maxPersonItems = 12
    var selected: [Person] = []
    var selectedIDs = Set<String>()
    var seenSources = Set<String>()

    for person in sorted {
      let source = person.source ?? "unknown"
      guard seenSources.insert(source).inserted else { continue }
      selected.append(person)
      selectedIDs.insert(person.id)
      if selected.count >= maxPersonItems { return selected }
    }

    for person in sorted where !selectedIDs.contains(person.id) {
      selected.append(person)
      if selected.count >= maxPersonItems { break }
    }

    return selected
  }

  private func assertProxyURLPreservesRawImage(
    _ candidate: BackendImageCandidate,
    bangumiSettings: BackendBangumiImageProxySettings,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard
      let rawURLString = candidate.rawURLString,
      let components = URLComponents(url: candidate.url, resolvingAgainstBaseURL: false)
    else {
      return
    }

    let proxyQueryName: String?
    switch components.path {
    case "/api/v1/system/img/0", "/api/v1/system/img/1":
      proxyQueryName = "imgurl"
    case "/api/v1/system/cache/image":
      proxyQueryName = "url"
    default:
      proxyQueryName = nil
    }

    guard let proxyQueryName else { return }
    let queryItems = queryItemMap(from: components)

    XCTAssertNil(components.fragment, "Outer proxy URL must not have a fragment for \(candidate.label)", file: file, line: line)
    let expectedTarget =
      bangumiSettings.enabled && Self.isBangumiImageURL(rawURLString)
      ? Self.webBangumiImageProxyURL(
        rawURLString,
        baseURL: bangumiSettings.domain
      )
      : rawURLString
    XCTAssertEqual(
      queryItems[proxyQueryName],
      expectedTarget,
      "Outer proxy query must preserve the expected image target for \(candidate.label)",
      file: file,
      line: line
    )

    if rawURLString.contains("&") {
      XCTAssertTrue(
        candidate.url.absoluteString.contains("%26"),
        "Nested & must be percent-encoded in proxy URL for \(candidate.label)",
        file: file,
        line: line
      )
    }

    if rawURLString.contains("#") {
      XCTAssertTrue(
        candidate.url.absoluteString.contains("%23"),
        "Nested # must be percent-encoded in proxy URL for \(candidate.label)",
        file: file,
        line: line
      )
    }

    guard let rawComponents = URLComponents(string: rawURLString) else { return }
    for rawQueryItem in rawComponents.queryItems ?? [] {
      guard rawQueryItem.name != proxyQueryName else { continue }
      XCTAssertNil(
        queryItems[rawQueryItem.name],
        "Nested image query item leaked into outer proxy URL for \(candidate.label): \(rawQueryItem.name)",
        file: file,
        line: line
      )
    }
  }

  @MainActor
  private func withReadOnlyBackend(
    requiring requiredSteps: [String] = [],
    _ operation: @MainActor (APIService, BackendCompatibilityConfig) async throws -> Void
  ) async throws {
    let coverage = BackendCompatibilityCoverage()
    let config = try BackendCompatibilityConfig.loadOrSkip().tracking(coverage)
    let manager = APIService.isolatedManager()
    var service: APIService { manager.current }
    let snapshot = BackendServiceSnapshot.capture(service: service)

    defer {
      snapshot.restore(to: service)
    }

    try await runBackendCompatibilityAccounts(
      config: config,
      service: service,
      operation: operation
    )
    try coverage.requireExecution(of: requiredSteps)
  }

  private func queryItemMap(from components: URLComponents) -> [String: String] {
    var result: [String: String] = [:]
    for item in components.queryItems ?? [] where result[item.name] == nil {
      result[item.name] = item.value ?? ""
    }
    return result
  }

  private func uniqueStrings(_ strings: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for string in strings {
      guard let value = string.nilIfBlank, seen.insert(value).inserted else { continue }
      result.append(value)
    }
    return result
  }

  private func uniqueInts(_ ints: [Int]) -> [Int] {
    var seen = Set<Int>()
    var result: [Int] = []
    for int in ints where seen.insert(int).inserted {
      result.append(int)
    }
    return result
  }
}

private enum SubscriptionStateRestoreResult: Equatable, Sendable {
  case restored(Bool)
  case failed(String)
  case deadlineExceeded
}

private func restoreSubscriptionState(
  deadlineNanoseconds: UInt64 = 15 * 1_000_000_000,
  operation: @escaping @MainActor @Sendable () async throws -> Bool
) async -> SubscriptionStateRestoreResult {
  await Task.detached {
    await withTaskGroup(of: SubscriptionStateRestoreResult.self) { group in
      group.addTask {
        do {
          return .restored(try await operation())
        } catch {
          return .failed(String(describing: error))
        }
      }

      group.addTask {
        try? await Task.sleep(nanoseconds: deadlineNanoseconds)
        return .deadlineExceeded
      }

      let result = await group.next()
      group.cancelAll()
      return result ?? .failed("Subscription state restore produced no result.")
    }
  }.value
}

private struct SubscriptionSideEffectTarget: Equatable, Sendable {
  let id: Int
  let originalState: String

  var toggledState: String {
    originalState == "R" ? "S" : "R"
  }

  var isToggleable: Bool {
    originalState == "R" || originalState == "S"
  }
}

final class BackendCompatibilityCleanupTests: XCTestCase {
  @MainActor
  func testSubscriptionStateRestoreDoesNotInheritCallerCancellation() async {
    let cleanupTask = Task {
      try? await Task.sleep(nanoseconds: 1_000_000)
      return await restoreSubscriptionState(deadlineNanoseconds: 1_000_000_000) {
        try Task.checkCancellation()
        return true
      }
    }
    cleanupTask.cancel()

    let result = await cleanupTask.value
    XCTAssertEqual(result, .restored(true))
  }

  @MainActor
  func testSubscriptionStateRestoreWaitsForOperationAfterDeadlineExceeded() async {
    let start = ContinuousClock.now
    var didFinishRestore = false

    let result = await restoreSubscriptionState(deadlineNanoseconds: 20_000_000) {
      await withCheckedContinuation { continuation in
        _ = Task.detached {
          try? await Task.sleep(nanoseconds: 300_000_000)
          continuation.resume()
        }
      }
      didFinishRestore = true
      return true
    }

    XCTAssertEqual(result, .deadlineExceeded)
    XCTAssertTrue(didFinishRestore)
    XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(250))
  }

  func testSlowDownloadTimeoutCancelsTheDownloadTask() async {
    let download = Task<Void, Never> {
      do { try await Task.sleep(for: .seconds(1.5)) } catch {}
    }
    let started = ContinuousClock.now
    let finished = await waitForVoidTask(download, seconds: 0.2)
    XCTAssertFalse(finished)
    XCTAssertTrue(download.isCancelled)
    XCTAssertLessThan(started.duration(to: .now), .milliseconds(900))
  }

  func testParentCancellationCancelsTheDownloadTask() async {
    let download = Task<Void, Never> {
      do { try await Task.sleep(for: .seconds(5)) } catch {}
    }
    let parent = Task {
      await waitForVoidTask(download, seconds: 30)
    }
    try? await Task.sleep(for: .milliseconds(30))
    parent.cancel()
    let started = ContinuousClock.now
    let finished = await parent.value
    XCTAssertFalse(finished)
    XCTAssertTrue(download.isCancelled)
    XCTAssertLessThan(started.duration(to: .now), .seconds(1))
  }

  func testCancelledCallerDoesNotStartStorageRequest() async {
    let probe = SubtitleCleanupProbe.install()
    defer { probe.uninstall() }
    let parent = Task {
      try? await Task.sleep(nanoseconds: 1_000_000)
      return await executeStorageRequest(probe.request)
    }
    parent.cancel()
    let result = await parent.value
    XCTAssertFalse(result.success)
    XCTAssertFalse(result.requestSent)
    XCTAssertFalse(result.serverAnswered)
    XCTAssertFalse(probe.didStart)
  }

  func testStorageCleanupRequestSurvivesCallerCancellation() async {
    let probe = SubtitleCleanupProbe.install()
    defer { probe.uninstall() }
    let parent = Task {
      try? await Task.sleep(nanoseconds: 1_000_000)
      return await performStorageRequestDespiteCancellation(probe.request, timeoutSeconds: 5)
    }
    parent.cancel()
    let result = await parent.value
    XCTAssertTrue(result.success, result.message)
    XCTAssertTrue(probe.didStart)
  }

  @MainActor
  func testMkdirLostResponseStillDeletesThePreparedDirectory() async throws {
    let probe = SubtitleMkdirRaceProbe.install()
    defer { probe.uninstall() }
    let service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "https://mptv-subtitle-mkdir.test", token: "token", currentUser: nil)
    XCTAssertEqual(
      service.baseURL, "https://mptv-subtitle-mkdir.test",
      "mkdir race probe must stay on the intercepted host"
    )
    let folder = BackendSubtitleDownloadFolder(
      storage: "local",
      path: "/downloads/mp-tv-subtitle-compat-lost",
      savePath: "/downloads/mp-tv-subtitle-compat-lost"
    )
    let parent = Task { () throws -> BackendSubtitleDownloadFolder in
      try await createPlannedSubtitleFolder(
        service: service, folder: folder, name: "mp-tv-subtitle-compat-lost", parentPath: "/downloads")
    }
    for _ in 0..<50 {
      if probe.mkdirStarted { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(probe.mkdirStarted)
    XCTAssertTrue(probe.directoryExists, "the server created the directory before delivering success")
    parent.cancel()
    do {
      _ = try await parent.value
      XCTFail("a lost mkdir response must not return the folder as ready")
    } catch {
      let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      XCTAssertTrue(
        description.contains(folder.savePath),
        "lost mkdir must keep the prepared path, got: \(description)"
      )
      XCTAssertTrue(description.contains("uncertain"), description)
    }
    XCTAssertGreaterThan(probe.deleteCount, 0)
    XCTAssertFalse(probe.directoryExists)
  }

  @MainActor
  func testCancelBeforeMkdirDoesNotDelete() async {
    let probe = SubtitleMkdirRaceProbe.install()
    defer { probe.uninstall() }
    let service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "https://mptv-subtitle-mkdir.test", token: "token", currentUser: nil)
    XCTAssertEqual(
      service.baseURL, "https://mptv-subtitle-mkdir.test",
      "unsent mkdir must stay on the intercepted host"
    )
    let folder = BackendSubtitleDownloadFolder(
      storage: "local",
      path: "/downloads/mp-tv-subtitle-compat-unsent",
      savePath: "/downloads/mp-tv-subtitle-compat-unsent"
    )
    let parent = Task { () throws -> BackendSubtitleDownloadFolder in
      try? await Task.sleep(nanoseconds: 1_000_000)
      return try await createPlannedSubtitleFolder(
        service: service, folder: folder, name: "mp-tv-subtitle-compat-unsent", parentPath: "/downloads")
    }
    parent.cancel()
    do {
      _ = try await parent.value
      XCTFail("mkdir cancelled before it is sent must not return the folder as ready")
    } catch {
      let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      XCTAssertTrue(description.hasPrefix("Storage mkdir failed"), description)
      XCTAssertFalse(description.contains("uncertain"), description)
      XCTAssertFalse(description.contains(folder.savePath), description)
    }
    XCTAssertFalse(probe.mkdirStarted)
    XCTAssertEqual(probe.deleteCount, 0)
  }

  func testLateServerWriteDoesNotCountDeletedDirectoryAsRestored() async {
    let server = LateSubtitleWrite()
    let folder = BackendSubtitleDownloadFolder(
      storage: "local",
      path: "/downloads/mp-tv-subtitle-compat-late",
      savePath: "/downloads/mp-tv-subtitle-compat-late"
    )
    let writer = Task {
      await server.waitUntilDeleted()
      server.writeFile()
    }
    let cleanup = await finishSubtitleIsolation(folder: folder, remoteFinished: false) {
      server.deleteDirectory()
    }
    XCTAssertTrue(cleanup.deleteSucceeded)
    XCTAssertFalse(cleanup.sceneRestored)
    XCTAssertTrue(cleanup.logLine.contains("uncertain"))
    XCTAssertTrue(cleanup.logLine.contains(folder.savePath))
    await writer.value
    XCTAssertTrue(server.directoryExists)
    XCTAssertFalse(cleanup.sceneRestored)
  }
}

/// 服务端在 mkdir 一开始就把目录建好，但成功响应一直不交付。取消后客户端必须按预定路径删除。
private struct SubtitleMkdirRaceProbe {
  var mkdirStarted: Bool { SubtitleMkdirRaceState.shared.mkdirStarted }
  var directoryExists: Bool { SubtitleMkdirRaceState.shared.directoryExists }
  var deleteCount: Int { SubtitleMkdirRaceState.shared.deleteCount }

  static func install() -> SubtitleMkdirRaceProbe {
    SubtitleMkdirRaceState.shared.reset()
    URLProtocol.registerClass(SubtitleMkdirRaceURLProtocol.self)
    return SubtitleMkdirRaceProbe()
  }

  func uninstall() {
    URLProtocol.unregisterClass(SubtitleMkdirRaceURLProtocol.self)
    SubtitleMkdirRaceState.shared.reset()
  }
}

private final class SubtitleMkdirRaceState: @unchecked Sendable {
  static let shared = SubtitleMkdirRaceState()

  private let lock = NSLock()
  private var started = false
  private var exists = false
  private var deletes = 0

  func reset() {
    lock.lock()
    started = false
    exists = false
    deletes = 0
    lock.unlock()
  }

  func noteCreated() {
    lock.lock()
    started = true
    exists = true
    lock.unlock()
  }

  func noteDeleted() {
    lock.lock()
    exists = false
    deletes += 1
    lock.unlock()
  }

  var mkdirStarted: Bool {
    lock.lock()
    defer { lock.unlock() }
    return started
  }

  var directoryExists: Bool {
    lock.lock()
    defer { lock.unlock() }
    return exists
  }

  var deleteCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return deletes
  }
}

private final class SubtitleMkdirRaceURLProtocol: URLProtocol, @unchecked Sendable {
  private let deliveryLock = NSLock()
  private var stopped = false

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "mptv-subtitle-mkdir.test"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let path = request.url?.path ?? ""
    if path.hasSuffix("/storage/mkdir") {
      SubtitleMkdirRaceState.shared.noteCreated()
      return
    }
    if path.hasSuffix("/storage/delete") {
      SubtitleMkdirRaceState.shared.noteDeleted()
      finishJSON(#"{"success":true}"#)
      return
    }
    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
  }

  override func stopLoading() {
    // 取消由 URLSession 结束 data(for:)。这里不能再回调 client，否则会和系统的取消完成重复。
    deliveryLock.withLock { stopped = true }
  }

  private func finishJSON(_ body: String) {
    let shouldSend = deliveryLock.withLock { () -> Bool in
      if stopped { return false }
      stopped = true
      return true
    }
    guard shouldSend, let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// 下载任务已经结束并删除目录后，服务端工作线程仍可能把目录和字幕文件写回来。
private final class LateSubtitleWrite: @unchecked Sendable {
  private let lock = NSLock()
  private var exists = false
  private var deleted = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  var directoryExists: Bool {
    lock.lock()
    defer { lock.unlock() }
    return exists
  }

  func deleteDirectory() -> Bool {
    let pending: [CheckedContinuation<Void, Never>]
    lock.lock()
    exists = false
    deleted = true
    pending = waiters
    waiters = []
    lock.unlock()
    for waiter in pending {
      waiter.resume()
    }
    return true
  }

  func waitUntilDeleted() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      lock.lock()
      if deleted {
        lock.unlock()
        continuation.resume()
      } else {
        waiters.append(continuation)
        lock.unlock()
      }
    }
  }

  func writeFile() {
    lock.lock()
    exists = true
    lock.unlock()
  }
}

private struct SubtitleCleanupProbe {
  var request: URLRequest {
    var request = URLRequest(url: URL(string: "mptv-subtitle-cleanup://cleanup/delete")!)
    request.httpMethod = "POST"
    return request
  }

  var didStart: Bool { SubtitleCleanupURLProtocol.didStart }

  static func install() -> SubtitleCleanupProbe {
    SubtitleCleanupURLProtocol.reset()
    URLProtocol.registerClass(SubtitleCleanupURLProtocol.self)
    return SubtitleCleanupProbe()
  }

  func uninstall() {
    URLProtocol.unregisterClass(SubtitleCleanupURLProtocol.self)
  }
}

private final class SubtitleCleanupStartCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func reset() {
    lock.lock()
    value = 0
    lock.unlock()
  }

  func increment() {
    lock.lock()
    value += 1
    lock.unlock()
  }

  var didStart: Bool {
    lock.lock()
    defer { lock.unlock() }
    return value > 0
  }
}

private final class SubtitleCleanupURLProtocol: URLProtocol, @unchecked Sendable {
  private static let starts = SubtitleCleanupStartCounter()

  static func reset() {
    starts.reset()
  }

  static var didStart: Bool { starts.didStart }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.scheme == "mptv-subtitle-cleanup"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.starts.increment()
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(#"{"success":true}"#.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

final class BackendCompatibilitySideEffectTests: XCTestCase {
  @MainActor
  func testSubscriptionSideEffectTargetsIncludePausedSubscriptionsAndKeepOriginalState() {
    let targets = Self.subscriptionSideEffectTargets(
      from: [
        Subscribe(id: 101, name: "Paused", type: "电视剧", season: 1, state: "S"),
        Subscribe(id: 102, name: "Running", type: "电视剧", season: 1, state: "R"),
        Subscribe(id: 103, name: "Unknown", type: "电视剧", season: 1, state: "X"),
        Subscribe(name: "Missing ID", type: "电视剧", season: 1, state: "S"),
      ],
      limit: 3
    )

    XCTAssertEqual(
      targets,
      [
        SubscriptionSideEffectTarget(id: 101, originalState: "S"),
        SubscriptionSideEffectTarget(id: 102, originalState: "R"),
      ]
    )
  }

  @MainActor
  func testSubscriptionSearchCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_SEARCH",
      requiredStep: "subscription search side-effect",
      isEnabled: { $0.testSubscriptionSearch }
    ) { service, config in
      await runBackendCompatibilityStep(
        "subscription search side-effect",
        service: service,
        config: config,
        requirement: .permission(.subscribe)
      ) {
        let targets = try await recentSubscriptionSideEffectTargets(
          service: service,
          limit: config.sideEffectSubscriptionLimit
        )
        guard !targets.isEmpty else {
          XCTFail(
            "Subscription search side-effect test ran, but the backend has no subscriptions with IDs and states."
          )
          return
        }

        for target in targets {
          await withRestoredSubscriptionState(
            service: service,
            config: config,
            target: target,
            operationDescription: "trigger subscription search \(target.id)"
          ) {
            let success = try await service.searchSubscription(id: target.id)
            XCTAssertTrue(
              success,
              "Subscription search request was rejected for subscription \(target.id)."
            )
          }
        }
      }
    }
  }

  @MainActor
  func testSubscriptionUpdateCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_UPDATE",
      requiredStep: "subscription update side-effect",
      isEnabled: { $0.testSubscriptionUpdate }
    ) { service, config in
      await runBackendCompatibilityStep(
        "subscription update side-effect",
        service: service,
        config: config,
        requirement: .permission(.subscribe)
      ) {
        let ids = try await recentSubscriptionIDs(service: service, limit: config.sideEffectSubscriptionLimit)
        guard !ids.isEmpty else {
          XCTFail("Subscription update side-effect test ran, but the backend has no subscriptions.")
          return
        }

        for id in ids {
          let detail = try await service.fetchSubscription(id: id)
          XCTAssertEqual(detail.id, id, "Subscription detail ID changed before unchanged update.")
          let success = try await service.saveSubscription(original: detail, draft: detail).success
          XCTAssertTrue(success, "Unchanged subscription update was rejected for subscription \(id).")
        }
      }
    }
  }

  @MainActor
  func testSubscriptionPauseResumeCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_PAUSE_RESUME",
      requiredStep: "subscription pause/resume side-effect",
      isEnabled: { $0.testSubscriptionPauseResume }
    ) { service, config in
      await runBackendCompatibilityStep(
        "subscription pause/resume side-effect",
        service: service,
        config: config,
        requirement: .permission(.subscribe)
      ) {
        let targets = try await recentSubscriptionSideEffectTargets(
          service: service,
          limit: config.sideEffectSubscriptionLimit
        )
        guard !targets.isEmpty else {
          XCTFail(
            "Subscription pause/resume side-effect test ran, but the backend has no subscriptions with IDs and S/R states."
          )
          return
        }

        for target in targets {
          await withRestoredSubscriptionState(
            service: service,
            config: config,
            target: target,
            operationDescription: "pause/resume subscription \(target.id)"
          ) {
            let toggleResult = try await service.updateSubscriptionStatus(
              id: target.id,
              state: target.toggledState
            )
            XCTAssertTrue(
              toggleResult.success,
              "Subscription status toggle \(target.originalState) -> \(target.toggledState) was rejected for subscription \(target.id)."
            )
          }
        }
      }
    }
  }

  @MainActor
  func testSubscriptionResetThenSearchCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_SUBSCRIPTION_RESET_SEARCH",
      requiredStep: "subscription reset/search side-effect",
      isEnabled: { $0.testSubscriptionResetSearch }
    ) { service, config in
      await runBackendCompatibilityStep(
        "subscription reset/search side-effect",
        service: service,
        config: config,
        requirement: .permission(.subscribe)
      ) {
        let targets = try await recentSubscriptionSideEffectTargets(
          service: service,
          limit: config.sideEffectSubscriptionLimit
        )
        guard !targets.isEmpty else {
          XCTFail(
            "Subscription reset/search side-effect test ran, but the backend has no subscriptions with IDs and states."
          )
          return
        }

        for target in targets {
          await withRestoredSubscriptionState(
            service: service,
            config: config,
            target: target,
            operationDescription: "reset and search subscription \(target.id)"
          ) {
            let resetResult = try await service.resetSubscription(id: target.id)
            XCTAssertTrue(
              resetResult.success,
              "Subscription reset request was rejected for subscription \(target.id)."
            )

            let searchSuccess = try await service.searchSubscription(id: target.id)
            XCTAssertTrue(
              searchSuccess,
              "Subscription search after reset was rejected for subscription \(target.id)."
            )
          }
        }
      }
    }
  }

  @MainActor
  func testManualReorganizeCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_MANUAL_REORGANIZE",
      requiredStep: "manual reorganize side-effect",
      isEnabled: { $0.testManualReorganize }
    ) { service, config in
      await runBackendCompatibilityStep(
        "manual reorganize side-effect",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        let histories = try await recentTransferHistories(
          service: service,
          limit: Swift.max(config.reorganizeHistoryLimit, config.reorganizeConcurrentCount)
        )
        guard !histories.isEmpty else {
          XCTFail("Manual reorganize side-effect test ran, but the backend has no transfer history.")
          return
        }

        let concurrentCount = Swift.min(config.reorganizeConcurrentCount, histories.count)
        let targets = Array(histories.prefix(concurrentCount))
        let tasks = targets.map { history in
          Task { @MainActor in
            await Self.performManualTransfer(service: service, history: history)
          }
        }

        var results: [BackendManualTransferResult] = []
        for task in tasks {
          results.append(await task.value)
        }
        for result in results {
          if result.success {
            continue
          }
          XCTAssertTrue(
            result.success,
            "Manual reorganize failed for \(result.label): \(result.diagnostic)"
          )
        }
      }
    }
  }

  @MainActor
  func testAIReorganizeCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_AI_REORGANIZE",
      requiredStep: "AI reorganize side-effect",
      isEnabled: { $0.testAIReorganize }
    ) { service, config in
      let settings = try await service.fetchSettings()
      guard settings.AI_AGENT_ENABLE?.value ?? false else {
        throw XCTSkip("AI reorganize side-effect test ran, but the backend AI agent is disabled.")
      }

      await runBackendCompatibilityStep(
        "AI reorganize side-effect",
        service: service,
        config: config,
        requirement: .superUser
      ) {
        let histories = try await recentTransferHistories(
          service: service,
          limit: config.reorganizeHistoryLimit
        )
        let ids = histories.map(\.id)
        guard !ids.isEmpty else {
          XCTFail("AI reorganize side-effect test ran, but the backend has no transfer history.")
          return
        }

        let result = try await service.aiRedoTransferHistories(ids: ids)

        XCTAssertFalse(result.progressKey.isEmpty, "AI reorganize returned an empty progress key.")
        XCTAssertFalse(result.acceptedIds.isEmpty, "AI reorganize accepted no history IDs.")

        let progress = await BackendCompatibilityReadOnlyTests.probeSearchStream(
          service.progressStream(progressKey: result.progressKey),
          timeoutSeconds: 180,
          maxEvents: nil
        )
        XCTAssertFalse(progress.timedOut, "AI reorganize progress stream timed out.")
        XCTAssertGreaterThan(
          progress.eventCount,
          0,
          "AI reorganize progress stream produced no decodable events."
        )
        XCTAssertTrue(
          progress.sawTerminalEvent,
          "AI reorganize progress stream produced events but no terminal SSE event."
        )
        XCTAssertNil(
          progress.errorMessage,
          "AI reorganize progress stream reported error: \(progress.errorMessage ?? "")"
        )
      }
    }
  }

  @MainActor
  func testSubtitleDownloadCompatibility() async throws {
    try await withSideEffectBackend(
      flagName: "MOVIEPILOT_COMPAT_TEST_SUBTITLE_DOWNLOAD",
      requiredStep: "subtitle download side-effect",
      isEnabled: { $0.testSubtitleDownload }
    ) { service, config in
      await runBackendCompatibilityStep(
        "subtitle download side-effect",
        service: service,
        config: config,
        requirement: .permissions([.search, .manage])
      ) {
        if config.subtitleSeasonInvalid {
          XCTFail("MOVIEPILOT_COMPAT_SUBTITLE_SEASON must be a non-negative integer. Season 0 is valid.")
          return
        }
        guard let savePath = config.subtitleDownloadSavePath else {
          XCTFail(
            "Set MOVIEPILOT_COMPAT_SUBTITLE_DOWNLOAD_SAVE_PATH to a save_path returned by /download/paths."
          )
          return
        }
        guard let mediaID = config.subtitleMediaIDs.compactMap(\.nilIfBlank).first else {
          XCTFail(
            "Subtitle download needs MOVIEPILOT_COMPAT_SUBTITLE_MEDIA_ID so the file is attached to one movie or TV item."
          )
          return
        }
        let built = backendSubtitleSearchSamples(
          service: service,
          titleQueries: [],
          mediaIDs: [mediaID],
          mediaType: config.subtitleMediaType,
          season: config.subtitleSeason,
          sites: config.subtitleSites
        )
        guard built.rejectedMediaIDs.isEmpty, let sample = built.samples.first else {
          XCTFail("Subtitle download media ID is not a TV subtitle search target: \(mediaID)")
          return
        }

        let session = SubtitleSearchSession(request: sample.request, apiService: service)
        session.start()
        if session.state == .idle {
          XCTFail("Subtitle download search did not start for \(sample.label).")
          return
        }
        try await waitForSubtitleSearch(session)
        assertSubtitleSearchCompleted(session, label: sample.label)
        guard case .completed = session.state, !session.rows.isEmpty else { return }

        let folder: BackendSubtitleDownloadFolder
        do {
          folder = try await makeSubtitleDownloadFolder(service: service, configuredSavePath: savePath)
        } catch {
          XCTFail(error.localizedDescription)
          return
        }
        let end = await downloadFirstSubtitle(session: session, savePath: folder.savePath)
        let cleanup = await finishSubtitleIsolation(
          folder: folder, remoteFinished: end.remoteFinished
        ) {
          await removeSubtitleDownloadFolder(service: service, folder: folder)
        }
        print("Subtitle download media=\(mediaID), \(cleanup.logLine)")
        switch end {
        case .accepted:
          XCTAssertTrue(cleanup.sceneRestored, cleanup.logLine)
        case .serverRejected(let message):
          XCTFail(message)
          XCTAssertTrue(
            cleanup.sceneRestored,
            "\(cleanup.logLine) The server had already answered, so the directory should be gone."
          )
        case .interrupted(let message, let requestSent):
          if requestSent {
            XCTFail("\(message) \(cleanup.logLine)")
          } else {
            XCTFail(message)
            XCTAssertTrue(cleanup.sceneRestored, cleanup.logLine)
          }
        }
      }
    }
  }

  @MainActor
  private func withSideEffectBackend(
    flagName: String,
    requiredStep: String,
    isEnabled: (BackendCompatibilityConfig) -> Bool,
    _ operation: @MainActor (APIService, BackendCompatibilityConfig) async throws -> Void
  ) async throws {
    let coverage = BackendCompatibilityCoverage()
    let config = try BackendCompatibilityConfig.loadOrSkip().tracking(coverage)
    guard config.enableSideEffects else {
      throw XCTSkip(
        "Side-effect backend compatibility tests are disabled by MOVIEPILOT_COMPAT_ENABLE_SIDE_EFFECTS=false. Remove the false value or set it to true to run them."
      )
    }
    guard isEnabled(config) else {
      throw XCTSkip(
        "This side-effect backend compatibility test is disabled by \(flagName)=false. Remove the false value or set it to true to run it."
      )
    }

    let manager = APIService.isolatedManager()
    var service: APIService { manager.current }
    let snapshot = BackendServiceSnapshot.capture(service: service)

    defer {
      snapshot.restore(to: service)
    }

    try await runBackendCompatibilityAccounts(
      config: config,
      service: service,
      operation: operation
    )
    try coverage.requireExecution(of: [requiredStep])
  }

  @MainActor
  private func recentSubscriptionIDs(service: APIService, limit: Int) async throws -> [Int] {
    let subscriptions = try await recentSubscriptions(service: service, limit: limit)
    return Array(subscriptions.compactMap(\.id).prefix(limit))
  }

  @MainActor
  private func recentSubscriptionSideEffectTargets(
    service: APIService,
    limit: Int
  ) async throws -> [SubscriptionSideEffectTarget] {
    let subscriptions = try await service.fetchSubscriptions()
    return Self.subscriptionSideEffectTargets(from: subscriptions, limit: limit)
  }

  @MainActor
  private static func subscriptionSideEffectTargets(
    from subscriptions: [Subscribe],
    limit: Int
  ) -> [SubscriptionSideEffectTarget] {
    Array(
      subscriptions.compactMap { subscription in
        guard let id = subscription.id, let state = subscription.state else {
          return nil
        }
        let target = SubscriptionSideEffectTarget(id: id, originalState: state)
        return target.isToggleable ? target : nil
      }.prefix(limit)
    )
  }

  @MainActor
  private func withRestoredSubscriptionState(
    service: APIService,
    config: BackendCompatibilityConfig,
    target: SubscriptionSideEffectTarget,
    operationDescription: String,
    operation: () async throws -> Void
  ) async {
    do {
      try await operation()
    } catch {
      if config.isExpectedPermissionDiagnostic(error, requirement: .permission(.subscribe)) {
        print(
          "Backend compatibility permission diagnostic for \(operationDescription): \(config.activeAccountDiagnostic); required=permission subscribe; error=\(error)"
        )
        pinBackendCompatibilityAccount(service: service, config: config)
        return
      }
      XCTFail("Failed to \(operationDescription): \(error)")
    }

    let restoreResult = await restoreSubscriptionState {
      try await service.updateSubscriptionStatus(
        id: target.id,
        state: target.originalState
      ).success
    }
    switch restoreResult {
    case .restored(true):
      break
    case .restored(false):
      XCTFail(
        "Subscription \(target.id) state restore to \(target.originalState) was rejected."
      )
    case .failed(let diagnostic):
      XCTFail(
        "Failed to restore subscription \(target.id) to original state \(target.originalState): \(diagnostic)"
      )
    case .deadlineExceeded:
      XCTFail(
        "Restoring subscription \(target.id) to original state \(target.originalState) exceeded the 15-second cleanup deadline; cleanup finished before the suite continued."
      )
    }
  }

  @MainActor
  private func recentSubscriptions(service: APIService, limit: Int) async throws -> [Subscribe] {
    let subscriptions = try await service.fetchSubscriptions()
    return Array(subscriptions.prefix(limit))
  }

  @MainActor
  private func recentTransferHistories(service: APIService, limit: Int) async throws -> [TransferHistory] {
    let pageSize = Swift.max(limit, 20)
    let history = try await service.fetchTransferHistory(page: 1, count: pageSize, title: nil)
    return Array(history.list.prefix(limit))
  }

  @MainActor
  private static func performManualTransfer(
    service: APIService,
    history: TransferHistory
  ) async -> BackendManualTransferResult {
    let viewModel = ReorganizeViewModel(
      logIds: [history.id],
      fileItem: history.src_fileitem,
      targetStorage: history.dest_storage?.nilIfBlank,
      apiService: service
    )
    let success = await viewModel.submit(background: true)
    let message = viewModel.mutationRetryMessage ?? viewModel.errorMessage
    return BackendManualTransferResult(
      label: "\(history.id) \(history.title ?? "")",
      success: success,
      diagnostic: message
        ?? (success
          ? "ReorganizeViewModel.submit accepted the request."
          : "ReorganizeViewModel.submit rejected the request without a visible error.")
    )
  }

}

private extension MediaInfo {
  @MainActor
  var compatibilityTitle: String {
    title ?? original_title ?? original_name ?? apiMediaId ?? id
  }
}

private extension Person {
  @MainActor
  var compatibilityName: String {
    name ?? latin_name ?? original_name ?? raw_id ?? id
  }

  @MainActor
  func compatibilityRawImageURL(using service: APIService) -> String? {
    if source == "themoviedb" {
      guard let profilePath = profile_path else { return nil }
      let domain = service.settings?.TMDB_IMAGE_DOMAIN ?? "image.tmdb.org"
      return "https://\(domain)/t/p/w600_and_h900_bestv2\(profilePath)"
    }

    if source == "douban" {
      return avatar?.urlValue
    }

    if source == "bangumi" {
      return images?.medium
    }

    if source == "anilist" {
      return images?.large ?? images?.medium
    }

    return nil
  }
}

private extension TmdbSeason {
  @MainActor
  func compatibilityRawPosterURL(using service: APIService) -> String? {
    guard let posterPath = poster_path?.nilIfBlank else { return nil }
    if posterPath.hasPrefix("http") {
      return posterPath
    }
    let domain = service.settings?.TMDB_IMAGE_DOMAIN ?? "image.tmdb.org"
    return "https://\(domain)/t/p/w500\(posterPath)"
  }
}

private extension HTTPURLResponse {
  var contentTypeDescription: String {
    value(forHTTPHeaderField: "Content-Type") ?? "unknown"
  }
}

private extension String {
  var nilIfBlank: String? {
    let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  var trimmingTrailingSlashes: String {
    var value = self
    while value.count > 1, value.hasSuffix("/") {
      value.removeLast()
    }
    return value
  }

  var strippingMatchingQuotes: String {
    guard count >= 2 else { return self }
    if (hasPrefix("\"") && hasSuffix("\"")) || (hasPrefix("'") && hasSuffix("'")) {
      return String(dropFirst().dropLast())
    }
    return self
  }

  var listValue: [String]? {
    listValue(preservingEmptyItems: false)
  }

  func listValue(preservingEmptyItems: Bool) -> [String]? {
    var items: [String] = []
    var current = ""
    var isEscaping = false

    func appendCurrentItem() {
      let item = current.trimmingCharacters(in: .whitespacesAndNewlines)
      if preservingEmptyItems || !item.isEmpty {
        items.append(item)
      }
      current = ""
    }

    for character in self {
      if isEscaping {
        if character == "," || character == "\\" {
          current.append(character)
        } else {
          current.append("\\")
          current.append(character)
        }
        isEscaping = false
      } else if character == "\\" {
        isEscaping = true
      } else if character == "," {
        appendCurrentItem()
      } else {
        current.append(character)
      }
    }

    if isEscaping {
      current.append("\\")
    }

    appendCurrentItem()

    return items.isEmpty ? nil : items
  }

  var intValue: Int? {
    Int(trimmingCharacters(in: .whitespacesAndNewlines))
  }

  var intListValue: [Int]? {
    let items = split(separator: ",")
      .compactMap { Int(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
    return items.isEmpty ? nil : items
  }

  func clampedIntValue(minimum: Int, maximum: Int) -> Int? {
    guard let value = intValue else { return nil }
    return Swift.min(Swift.max(value, minimum), maximum)
  }

  func boolValue(fallback: Bool) -> Bool {
    switch trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "1", "true", "yes", "y", "on":
      return true
    case "0", "false", "no", "n", "off":
      return false
    default:
      return fallback
    }
  }
}
