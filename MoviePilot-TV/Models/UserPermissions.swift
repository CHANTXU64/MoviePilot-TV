import Foundation

enum UserPermissionKey: String, Codable, CaseIterable {
  case discovery
  case search
  case subscribe
  case library
  case manage
}

/// 只登记客户端实际使用的功能。分类来自标准键前缀，新键自动参与有效权限比较。
enum PermissionFeature: String, CaseIterable {
  case recommend = "discovery.recommend"
  case explore = "discovery.explore"
  case resource = "search.resource"
  case movie = "subscribe.movie"
  case tv = "subscribe.tv"
  case share = "subscribe.share"
  case calendar = "subscribe.calendar"
  case downloading = "manage.downloading"
  case history = "manage.history"
  case fileManager = "manage.filemanager"
  case site = "manage.site"

  var category: UserPermissionKey? {
    UserPermissionKey(rawValue: String(rawValue.prefix { $0 != "." }))
  }
}

/// 登录、当前用户和持久化使用同一种权限格式。保留未知 Bool，授权只能通过已登记的键。
struct PermissionFlags: Codable, Equatable {
  let categories: [String: Bool]
  let features: [String: Bool]

  init(categories: [String: Bool], features: [String: Bool] = [:]) {
    self.categories = categories
    self.features = features
  }

  init(from decoder: Decoder) throws {
    var raw = try [String: JSONValue](from: decoder)
    func flags(_ values: [String: JSONValue]) -> [String: Bool] {
      values.compactMapValues {
        guard case .bool(let flag) = $0 else { return nil }
        return flag
      }
    }
    if case .object(let values) = raw.removeValue(forKey: "features") {
      features = flags(values)
    } else {
      features = [:]
    }
    categories = flags(raw)
  }

  func encode(to encoder: Encoder) throws {
    var raw = categories.mapValues(JSONValue.bool)
    if !features.isEmpty { raw["features"] = .object(features.mapValues(JSONValue.bool)) }
    try raw.encode(to: encoder)
  }
}

/// 账号事实。权限策略只持有权限字段，不需要访问凭据或用户资料。
struct UserPermissions: Equatable {
  let isAdministrator: Bool
  let flags: PermissionFlags?

  func allows(_ category: UserPermissionKey) -> Bool {
    isAdministrator || flags?.categories[category.rawValue] == true
  }

  func allows(_ feature: PermissionFeature) -> Bool {
    guard let category = feature.category else { return false }
    return isAdministrator || (allows(category) && flags?.features[feature.rawValue] != false)
  }

  var fingerprint: String {
    let categories = UserPermissionKey.allCases.map { ($0.rawValue, allows($0)) }
    let features = PermissionFeature.allCases.map { ($0.rawValue, allows($0)) }
    return ([("superuser", isAdministrator)] + categories + features)
      .sorted { $0.0 < $1.0 }
      .map { "\($0.0)=\($0.1 ? 1 : 0)" }
      .joined(separator: ",")
  }
}

/// 登录认证令牌
struct Token: Codable, Equatable {
  /// 用户令牌
  let access_token: String
  let token_type: String
  /// 是否属于超级管理员
  let super_user: FlexibleBool?
  private let permissionFlags: PermissionFlags?
  var permissions: [String: Bool]? { permissionFlags?.categories }
  var userPermissions: UserPermissions {
    UserPermissions(isAdministrator: super_user?.value == true, flags: permissionFlags)
  }
  /// 后端稳定用户 ID；账号级缓存与偏好必须使用它，而不是可修改的用户名。
  let user_id: Int?
  /// 用户名
  let user_name: String
  /// 头像
  let avatar: String?

  init(
    access_token: String,
    token_type: String,
    super_user: FlexibleBool?,
    permissions: [String: Bool]?,
    features: [String: Bool] = [:],
    user_id: Int? = nil,
    user_name: String,
    avatar: String?
  ) {
    self.access_token = access_token
    self.token_type = token_type
    self.super_user = super_user
    permissionFlags = permissions.map { PermissionFlags(categories: $0, features: features) }
    self.user_id = user_id
    self.user_name = user_name
    self.avatar = avatar
  }

  private enum CodingKeys: String, CodingKey {
    case access_token
    case token_type
    case super_user
    case permissionFlags = "permissions"
    case user_id
    case user_name
    case avatar
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    access_token = try container.decode(String.self, forKey: .access_token)
    token_type = try container.decode(String.self, forKey: .token_type)
    super_user = try container.decodeIfPresent(FlexibleBool.self, forKey: .super_user)
    permissionFlags = try container.decodeIfPresent(PermissionFlags.self, forKey: .permissionFlags)
    user_id = try container.decodeIfPresent(Int.self, forKey: .user_id)
    user_name = try container.decode(String.self, forKey: .user_name)
    avatar = try container.decodeIfPresent(String.self, forKey: .avatar)
  }

  var canRequestSuperUserEndpoints: Bool {
    super_user?.value == true
  }

  var hasKnownFeaturePermissions: Bool {
    super_user?.value == true || permissions != nil
  }

  func canAccess(_ permission: UserPermissionKey) -> Bool {
    userPermissions.allows(permission)
  }

  var hasLoginAccessibleFeature: Bool {
    if super_user?.value == true { return true }
    return [
      UserPermissionKey.discovery,
      .search,
      .subscribe,
      .library,
      .manage,
    ].contains { canAccess($0) }
  }

  var missingRecommendedContentPermissions: [UserPermissionKey] {
    let access = AccessPolicy(user: self, version: .unknown)
    var missing: [UserPermissionKey] = []
    if !access.canExplore { missing.append(.discovery) }
    if !access.canSearchResources { missing.append(.search) }
    if !access.canSubscribe { missing.append(.subscribe) }
    return missing
  }

  func withoutPersistedAccessToken() -> Token {
    copy(accessToken: "", avatar: nil)
  }

  func withRestoredAccessToken(_ storedToken: String) -> Token? {
    guard access_token == storedToken || access_token.isEmpty else { return nil }
    guard access_token.isEmpty else { return self }
    return copy(accessToken: storedToken, avatar: avatar)
  }

  func withAvatar(_ value: String?) -> Token {
    copy(accessToken: access_token, avatar: value)
  }

  private func copy(accessToken: String, avatar: String?) -> Token {
    Token(
      access_token: accessToken,
      token_type: token_type,
      super_user: super_user,
      permissions: permissions,
      features: permissionFlags?.features ?? [:],
      user_id: user_id,
      user_name: user_name,
      avatar: avatar
    )
  }
}
