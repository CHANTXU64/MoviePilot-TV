import Foundation

@testable import MoviePilot_TV

struct TVAPIParameter: Equatable {
  enum Location: String {
    case query
    case path
    case header
  }

  let name: String
  let location: Location
  let alwaysSent: Bool
  let jsonType: TVJSONType
}

enum TVJSONType: String, Equatable {
  case string
  case integer
  case number
  case boolean
  case array
  case object
  case json
  case flexibleBool
  case flexibleString
}

struct TVAPIField: Equatable {
  let name: String
  let jsonType: TVJSONType
  /// TV 解码时该键必须出现（`decode` 而非 `decodeIfPresent`）。
  let required: Bool
  /// TV 请求体每次都会写出该键，包括显式 null。
  let alwaysSent: Bool
  /// 当 `jsonType` 为数组时，TV 实际解码/发送的元素类型。
  let itemType: TVJSONType?
}

enum TVAPIResponseKind: Equatable {
  case moviePilotEnvelope
  case raw
  case sse
  case binary
  case image
  case opaqueJSON
}

struct TVAPITestCoverage: OptionSet, Equatable {
  let rawValue: Int

  static let liveReadOnly = TVAPITestCoverage(rawValue: 1 << 0)
  static let liveSideEffect = TVAPITestCoverage(rawValue: 1 << 1)
  static let urlProtocol = TVAPITestCoverage(rawValue: 1 << 2)
  static let unitDecoding = TVAPITestCoverage(rawValue: 1 << 3)

  var labels: [String] {
    var result: [String] = []
    if contains(.liveReadOnly) { result.append("live-readonly") }
    if contains(.liveSideEffect) { result.append("live-side-effect") }
    if contains(.urlProtocol) { result.append("url-protocol") }
    if contains(.unitDecoding) { result.append("unit-decoding") }
    return result
  }
}

struct TVAPIOperation: Equatable {
  let method: String
  let pathTemplate: String
  let parameters: [TVAPIParameter]
  let bodyFields: [TVAPIField]
  let responseKind: TVAPIResponseKind
  let requiredResponseFields: [TVAPIField]
  let dependedResponseFields: [TVAPIField]
  let roundTrip: Bool
  let dynamic: Bool
  let coverage: TVAPITestCoverage
  let notes: String?
  /// 请求和响应都是对象数组，字段目录对应每个元素。
  var isBatch = false
  /// 响应按动态键读取时，校验字典中的值类型。
  var dictionaryValueType: TVJSONType?

  var operationID: String {
    OpenAPIPathIndex.operationID(method: method, path: pathTemplate)
  }

  var familyPrefix: String {
    OpenAPIPathIndex.familyPrefix(for: pathTemplate)
  }

  var sentParameterNames: [(location: String, name: String)] {
    parameters.map { ($0.location.rawValue, $0.name) }
  }
}

struct TVAPIDynamicFamily: Equatable {
  let id: String
  let method: String
  let pathPrefix: String
  let source: String
}

enum TVAPIOperationBuilder {
  static func get(
    _ path: String,
    query: [TVAPIParameter] = [],
    pathParams: [TVAPIParameter] = [],
    response: TVAPIResponseKind = .moviePilotEnvelope,
    requiredResponse: [TVAPIField] = [],
    dependedResponse: [TVAPIField] = [],
    coverage: TVAPITestCoverage,
    dynamic: Bool = false,
    notes: String? = nil
  ) -> TVAPIOperation {
    operation(
      method: "GET",
      path: path,
      parameters: pathParams + query,
      bodyFields: [],
      response: response,
      requiredResponse: requiredResponse,
      dependedResponse: dependedResponse,
      roundTrip: false,
      coverage: coverage,
      dynamic: dynamic,
      notes: notes
    )
  }

  static func mutation(
    _ method: String,
    _ path: String,
    query: [TVAPIParameter] = [],
    pathParams: [TVAPIParameter] = [],
    body: [TVAPIField] = [],
    response: TVAPIResponseKind = .moviePilotEnvelope,
    requiredResponse: [TVAPIField] = [],
    dependedResponse: [TVAPIField] = [],
    roundTrip: Bool = false,
    coverage: TVAPITestCoverage,
    notes: String? = nil
  ) -> TVAPIOperation {
    operation(
      method: method,
      path: path,
      parameters: pathParams + query,
      bodyFields: body,
      response: response,
      requiredResponse: requiredResponse,
      dependedResponse: dependedResponse,
      roundTrip: roundTrip,
      coverage: coverage,
      dynamic: false,
      notes: notes
    )
  }

  private static func operation(
    method: String,
    path: String,
    parameters: [TVAPIParameter],
    bodyFields: [TVAPIField],
    response: TVAPIResponseKind,
    requiredResponse: [TVAPIField],
    dependedResponse: [TVAPIField],
    roundTrip: Bool,
    coverage: TVAPITestCoverage,
    dynamic: Bool,
    notes: String?
  ) -> TVAPIOperation {
    TVAPIOperation(
      method: method.uppercased(),
      pathTemplate: OpenAPIPathIndex.normalizeAPIPath(path),
      parameters: parameters,
      bodyFields: bodyFields,
      responseKind: response,
      requiredResponseFields: requiredResponse,
      dependedResponseFields: dependedResponse,
      roundTrip: roundTrip,
      dynamic: dynamic,
      coverage: coverage,
      notes: notes
    )
  }
}

enum TVAPIParam {
  static func query(
    _ name: String,
    alwaysSent: Bool = false,
    type: TVJSONType = .string
  ) -> TVAPIParameter {
    TVAPIParameter(name: name, location: .query, alwaysSent: alwaysSent, jsonType: type)
  }

  static func path(_ name: String, type: TVJSONType = .string) -> TVAPIParameter {
    TVAPIParameter(name: name, location: .path, alwaysSent: true, jsonType: type)
  }
}

enum TVAPIFields {
  static func field(
    _ name: String,
    _ type: TVJSONType,
    required: Bool = false,
    alwaysSent: Bool? = nil,
    itemType: TVJSONType? = nil
  ) -> TVAPIField {
    TVAPIField(
      name: name,
      jsonType: type,
      required: required,
      alwaysSent: alwaysSent ?? required,
      itemType: itemType
    )
  }

  static let subscribeRequired: [TVAPIField] = [
    field("name", .string, required: true),
    field("type", .string, required: true),
  ]

  static let subscribeDepended: [TVAPIField] = [
    field("id", .integer),
    field("year", .string),
    field("season", .integer),
    field("state", .string),
    field("username", .string),
    field("tmdbid", .integer),
    field("doubanid", .string),
    field("bangumiid", .integer),
    field("anilistid", .integer),
    field("media_source", .string),
    field("media_id", .string),
    field("mediaid", .string),
    field("keyword", .string),
    field("poster", .string),
    field("best_version", .integer),
    field("best_version_full", .integer),
    field("sites", .array, itemType: .integer),
    field("downloader", .string),
    field("save_path", .string),
    field("filter_groups", .array, itemType: .string),
    field("episode_group", .string),
    field("note", .json),
    field("current_priority", .integer),
    field("episode_priority", .object),
    field("total_episode", .integer),
    field("lack_episode", .integer),
  ]

  static let subscribeWritable: [TVAPIField] = [
    field("id", .integer),
    field("name", .string, required: true),
    field("type", .string, required: true),
    field("year", .string),
    field("keyword", .string),
    field("season", .integer),
    field("poster", .string),
    field("backdrop", .string),
    field("vote", .number),
    field("state", .string),
    field("last_update", .string),
    field("username", .string),
    field("date", .string),
    field("total_episode", .integer),
    field("start_episode", .integer),
    field("lack_episode", .integer),
    field("note", .json),
    field("tmdbid", .integer),
    field("doubanid", .string),
    field("bangumiid", .integer),
    field("anilistid", .integer),
    field("media_source", .string),
    field("media_id", .string),
    field("quality", .string),
    field("resolution", .string),
    field("effect", .string),
    field("include", .string),
    field("exclude", .string),
    field("sites", .array, itemType: .integer),
    field("downloader", .string),
    field("save_path", .string),
    field("best_version", .integer),
    field("best_version_full", .integer),
    field("current_priority", .integer),
    field("filter_groups", .array, itemType: .string),
    field("custom_words", .string),
    field("description", .string),
    field("filter", .string),
    field("episode_group", .string),
    field("search_imdbid", .integer),
    field("media_category", .string),
    field("mediaid", .string),
    field("episode_priority", .object),
  ]

  /// 试看默认过滤规则：新建自定义规则（`POST /rule/custom`）。
  static let customFilterRuleCreate: [TVAPIField] = [
    field("rule_id", .string, required: true),
    field("name", .string, required: true),
    field("include", .string),
    field("seeders", .string),
  ]

  /// 试看优先级规则组的新增请求体。
  static let filterRuleGroupCreate: [TVAPIField] = [
    field("name", .string, required: true),
    field("rule_string", .string, required: true),
    field("media_type", .string),
  ]

  static let subscribeCreate: [TVAPIField] = [
    field("name", .string, required: true),
    field("type", .string, required: true),
    field("year", .string),
    field("tmdbid", .integer),
    field("doubanid", .string),
    field("bangumiid", .integer),
    field("anilistid", .integer),
    field("media_source", .string),
    field("media_id", .string),
    field("mediaid", .string),
    field("season", .integer),
    field("best_version", .integer),
    field("best_version_full", .integer),
    field("episode_group", .string),
  ]

  static let mediaIdentity: [TVAPIField] = [
    field("title", .string),
    field("type", .string),
    field("year", .string),
    field("season", .integer),
    field("media_source", .string),
    field("media_id", .string),
    field("tmdb_id", .integer),
    field("douban_id", .string),
    field("bangumi_id", .integer),
    field("anilist_id", .integer),
    field("poster_path", .string),
    field("backdrop_path", .string),
  ]

  static let tokenRequired: [TVAPIField] = [
    field("access_token", .string, required: true),
    field("token_type", .string, required: true),
    field("user_name", .string, required: true),
  ]

  static let tokenDepended: [TVAPIField] = [
    field("super_user", .flexibleBool),
    field("permissions", .object),
    field("user_id", .integer),
    field("avatar", .string),
  ]

  static let discoverSourceRequired: [TVAPIField] = [
    field("name", .string, required: true),
    field("mediaid_prefix", .string, required: true),
    field("api_path", .string, required: true),
  ]

  static let recommendSourceRequired: [TVAPIField] = [
    field("name", .string, required: true),
    field("api_path", .string, required: true),
    field("type", .string, required: true),
  ]
}

enum TVAPIContractCatalog {
  static let operations = operations(backendVersion: BackendCompatibilityRegistry.current.latestVersion.description)

  static func operations(backendVersion: String?, edition: MoviePilotEdition = .standard) -> [TVAPIOperation] {
    var items: [TVAPIOperation] = []
    items.append(contentsOf: sessionOperations(backendVersion: backendVersion))
    items.append(contentsOf: systemOperations)
    items.append(contentsOf: dashboardOperations)
    items.append(contentsOf: mediaOperations(backendVersion: backendVersion, edition: edition))
    let version = BackendVersion(backendVersion)
    if version.supportsReading(APIService.mediaStatusMinimumVersion) {
      var result = [TVAPIFields.field("item_id", .string), TVAPIFields.field("subscribed", .boolean)]
      if version.supportsReading(APIService.mediaStatusServerMinimumVersion) {
        result.append(TVAPIFields.field("server", .string))
      }
      var status = TVAPIOperationBuilder.mutation(
        "POST", "/media/status",
        body: [
          TVAPIFields.field("media_source", .string), TVAPIFields.field("media_id", .string),
          TVAPIFields.field("title", .string), TVAPIFields.field("year", .string),
          TVAPIFields.field("mtype", .string, alwaysSent: true), TVAPIFields.field("season", .integer),
        ],
        response: .moviePilotEnvelope, dependedResponse: result, coverage: [.urlProtocol, .unitDecoding],
        notes: "只读，按请求顺序返回每张卡片的状态。")
      status.isBatch = true
      items.append(status)
    }
    items.append(contentsOf: playbackOperations(backendVersion: backendVersion))
    items.append(contentsOf: mediaMappingOperations(backendVersion: backendVersion))
    items.append(contentsOf: discoverOperations(backendVersion: backendVersion))
    items.append(contentsOf: personOperations)
    items.append(contentsOf: searchOperations(backendVersion: backendVersion))
    items.append(contentsOf: downloadOperations(backendVersion: backendVersion))
    items.append(contentsOf: transferOperations(backendVersion: backendVersion, edition: edition))
    items.append(contentsOf: siteOperations)
    items.append(contentsOf: subscribeOperations(backendVersion: backendVersion))
    items.append(contentsOf: imageOperations)
    return items
  }

  static let dynamicFamilies: [TVAPIDynamicFamily] = [
    TVAPIDynamicFamily(
      id: "discover-source-api-path",
      method: "GET",
      pathPrefix: "/",
      source: "GET /discover/source 返回的 api_path，含插件发现入口"
    ),
    TVAPIDynamicFamily(
      id: "recommend-source-api-path",
      method: "GET",
      pathPrefix: "/",
      source: "GET /recommend/source 返回的 api_path"
    ),
  ]

  static let sourceLiteralIgnore: [String] = [
    "/",
    "//",
    "/api/v1",
    "/t/p/original/",
    "/t/p/w500/",
    "/browse/media/search",
  ]

  static var operationIDs: Set<String> {
    Set(operations.map(\.operationID))
  }

  static var usedFamilyPrefixes: Set<String> {
    Set(operations.map(\.familyPrefix))
  }

  private static let read = TVAPITestCoverage.liveReadOnly
  private static let readDecode: TVAPITestCoverage = [.liveReadOnly, .unitDecoding]
  private static let protocolOnly = TVAPITestCoverage.urlProtocol
  private static let sideEffect = TVAPITestCoverage.liveSideEffect
  private static let mutationUnit: TVAPITestCoverage = [.urlProtocol, .unitDecoding]

  private static func sessionOperations(backendVersion: String?) -> [TVAPIOperation] {
    var operations = [
      TVAPIOperationBuilder.mutation(
        "POST",
        "/login/access-token",
        body: [
          TVAPIFields.field("username", .string, required: true),
          TVAPIFields.field("password", .string, required: true),
        ],
        response: .raw,
        requiredResponse: TVAPIFields.tokenRequired,
        dependedResponse: TVAPIFields.tokenDepended,
        coverage: [.liveReadOnly, .urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/user/current",
        response: .moviePilotEnvelope,
        requiredResponse: [
          TVAPIFields.field("name", .string, required: true),
        ],
        dependedResponse: [
          TVAPIFields.field("id", .integer),
          TVAPIFields.field("is_superuser", .flexibleBool),
          TVAPIFields.field("permissions", .object),
          TVAPIFields.field("avatar", .string),
        ],
        coverage: [.liveReadOnly, .urlProtocol]
      ),
    ]
    // 登录时归属和版本并行探测，旧版后端缺少该接口是预期行为。
    if BackendVersionGate.isAvailableForReading(since: "v3.2.0", version: BackendVersion(backendVersion)) {
      operations.append(
        TVAPIOperationBuilder.get(
          "/widget/context",
          requiredResponse: [TVAPIFields.field("owner", .string, required: true)],
          coverage: protocolOnly
        ))
    }
    return operations
  }

  private static var systemOperations: [TVAPIOperation] {
    [
      TVAPIOperationBuilder.get(
        "/system/global",
        query: [TVAPIParam.query("token", alwaysSent: true)],
        response: .opaqueJSON,
        dependedResponse: [
          TVAPIFields.field("BACKEND_VERSION", .string),
          TVAPIFields.field("FRONTEND_VERSION", .string),
          TVAPIFields.field("GLOBAL_IMAGE_CACHE", .flexibleBool),
          TVAPIFields.field("RECOGNIZE_SOURCE", .string),
        ],
        coverage: [.liveReadOnly, .urlProtocol, .unitDecoding],
        notes: "响应被声明为 JsonObject，字段检查只能对照 TV 依赖名是否仍存在于基线快照"
      ),
      TVAPIOperationBuilder.get(
        "/system/global/user",
        response: .opaqueJSON,
        coverage: [.liveReadOnly, .urlProtocol]
      ),
      TVAPIOperationBuilder.get(
        "/system/env",
        response: .moviePilotEnvelope,
        dependedResponse: [TVAPIFields.field("VERSION", .string)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/system/setting/public/{key}",
        pathParams: [TVAPIParam.path("key")],
        response: .moviePilotEnvelope,
        dependedResponse: [TVAPIFields.field("value", .json)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/system/setting/{key}",
        pathParams: [TVAPIParam.path("key")],
        response: .moviePilotEnvelope,
        dependedResponse: [TVAPIFields.field("value", .json)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/system/progress/{process_type}",
        pathParams: [TVAPIParam.path("process_type")],
        response: .sse,
        coverage: sideEffect,
        notes: "SSE 进度流；OpenAPI 通常只声明 text/event-stream"
      ),
    ]
  }

  private static var dashboardOperations: [TVAPIOperation] {
    [
      TVAPIOperationBuilder.get("/dashboard/statistic", coverage: read),
      TVAPIOperationBuilder.get(
        "/dashboard/storage",
        dependedResponse: [
          TVAPIFields.field("total_storage", .number),
          TVAPIFields.field("used_storage", .number),
        ],
        coverage: readDecode
      ),
      TVAPIOperationBuilder.get("/dashboard/downloader", coverage: read),
    ]
  }

  private static func mediaOperations(backendVersion: String?, edition: MoviePilotEdition) -> [TVAPIOperation] {
    let watchFields = BackendVersion(backendVersion).confirmedSupports(ManualWatchMarks.minimumVersion)
      ? [TVAPIFields.field("played", .boolean), TVAPIFields.field("item_type", .string)] : []
    let favoriteFields = BackendVersion(backendVersion).supportsReading(APIService.favoritesMinimumVersion)
      ? [TVAPIFields.field("favorite", .boolean), TVAPIFields.field("server", .string), TVAPIFields.field("year", .flexibleString)] : []
    return [
      TVAPIOperationBuilder.get(
        "/media/search",
        query: [
          TVAPIParam.query("title", alwaysSent: true),
          TVAPIParam.query("type"),
          TVAPIParam.query("page", type: .integer),
          TVAPIParam.query("count", type: .integer),
          TVAPIParam.query("media_source"),
        ],
        dependedResponse: TVAPIFields.mediaIdentity,
        coverage: readDecode
      ),
      TVAPIOperationBuilder.get("/media/source", coverage: [.urlProtocol, .unitDecoding]),
      TVAPIOperationBuilder.get(
        "/media/recognize",
        query: [
          TVAPIParam.query("title", alwaysSent: true),
          TVAPIParam.query("media_source"),
        ],
        coverage: readDecode
      ),
      TVAPIOperationBuilder.get(
        "/media/{media_id}",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("type_name", alwaysSent: true),
        ],
        pathParams: [TVAPIParam.path("media_id")],
        dependedResponse: TVAPIFields.mediaIdentity,
        coverage: readDecode
      ),
      TVAPIOperationBuilder.get(
        "/media/seasons",
        query: [
          TVAPIParam.query("media_source"),
          TVAPIParam.query("media_id"),
          TVAPIParam.query("title"),
          TVAPIParam.query("year"),
          TVAPIParam.query("season", type: .integer),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/media/groups/{tmdbid}",
        pathParams: [TVAPIParam.path("tmdbid", type: .integer)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/media/group/seasons/{episode_group}",
        pathParams: [TVAPIParam.path("episode_group")],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/tmdb/{tmdbid}/{season}",
        query: [TVAPIParam.query("episode_group")],
        pathParams: [TVAPIParam.path("tmdbid", type: .integer), TVAPIParam.path("season", type: .integer)],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/tmdb/collection/{collection_id}",
        query: [
          TVAPIParam.query("page", alwaysSent: true, type: .integer),
          TVAPIParam.query("title", alwaysSent: true),
        ],
        pathParams: [TVAPIParam.path("collection_id", type: .integer)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/mediaserver/latest",
        query: [TVAPIParam.query("server", alwaysSent: true)],
        dependedResponse: favoriteFields + watchFields,
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/mediaserver/playing",
        query: [
          TVAPIParam.query("server", alwaysSent: true),
          TVAPIParam.query("count", alwaysSent: true, type: .integer),
        ],
        dependedResponse: [TVAPIFields.field("percent", .number)] + favoriteFields + watchFields,
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/mediaserver/exists",
        query: [
          TVAPIParam.query("media_source"),
          TVAPIParam.query("media_id"),
          TVAPIParam.query("title"),
          TVAPIParam.query("year"),
          TVAPIParam.query("season", type: .integer),
          TVAPIParam.query("mtype"),
        ],
        dependedResponse: [TVAPIFields.field("item", .object)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/mediaserver/play/{itemid}",
        query: edition == .standard && BackendVersion(backendVersion).supportsReading("v3.4.0")
          ? [TVAPIParam.query("server")] : [],
        pathParams: [TVAPIParam.path("itemid")],
        dependedResponse: [TVAPIFields.field("url", .string)],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/mediaserver/notexists",
        body: TVAPIFields.mediaIdentity,
        coverage: read
      ),
    ]
  }

  private static func playbackOperations(backendVersion: String?) -> [TVAPIOperation] {
    let version = BackendVersion(backendVersion)
    var operations: [TVAPIOperation] = []
    if version.confirmedSupports(ManualWatchMarks.minimumVersion) {
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/account-bindings",
        requiredResponse: [
          TVAPIFields.field("server", .string, required: true),
          TVAPIFields.field("server_type", .string, required: true),
          TVAPIFields.field("status", .string, required: true),
        ],
        dependedResponse: [
          TVAPIFields.field("remote_username", .string),
          TVAPIFields.field("updated_at", .integer),
        ],
        coverage: [.urlProtocol, .unitDecoding]))
    }
    if version.supportsReading(InAppPlaybackAvailability.libraryBrowseMinimumVersion) {
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/library",
        query: [
          TVAPIParam.query("server", alwaysSent: true), TVAPIParam.query("hidden", alwaysSent: true, type: .boolean),
        ],
        requiredResponse: [TVAPIFields.field("id", .flexibleString)],
        dependedResponse: [
          TVAPIFields.field("name", .string), TVAPIFields.field("type", .string),
          TVAPIFields.field("item_count", .integer), TVAPIFields.field("server_type", .string),
          TVAPIFields.field("server_id", .string), TVAPIFields.field("item_id", .flexibleString),
          TVAPIFields.field("link", .string), TVAPIFields.field("image", .string),
          TVAPIFields.field("image_list", .array, itemType: .string),
          TVAPIFields.field("use_cookies", .boolean),
        ],
        coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/browse",
        query: [
          TVAPIParam.query("server", alwaysSent: true), TVAPIParam.query("library_id", alwaysSent: true),
          TVAPIParam.query("parent_id"), TVAPIParam.query("item_type"), TVAPIParam.query("genre"),
          TVAPIParam.query("year", type: .integer), TVAPIParam.query("played_filter"),
          TVAPIParam.query("sort_by", alwaysSent: true), TVAPIParam.query("sort_order", alwaysSent: true),
          TVAPIParam.query("keyword"),
          TVAPIParam.query("start_index", alwaysSent: true, type: .integer),
          TVAPIParam.query("limit", alwaysSent: true, type: .integer),
        ],
        dependedResponse: [
          TVAPIFields.field("items", .array, itemType: .object), TVAPIFields.field("total_count", .integer),
          TVAPIFields.field("has_more", .boolean),
        ],
        coverage: [.urlProtocol, .unitDecoding],
        notes: ">= v3.2.10；next_start_index 从 v3.3.6 起才有，缺失时按 start_index + limit 推进"))
      if version.supportsReading(MediaLibraryNameIndex.minimumVersion) {
        operations.append(TVAPIOperationBuilder.get(
          "/mediaserver/browse/index",
          query: [
            TVAPIParam.query("server", alwaysSent: true), TVAPIParam.query("library_id", alwaysSent: true),
            TVAPIParam.query("item_type"), TVAPIParam.query("genre"), TVAPIParam.query("year", type: .integer),
            TVAPIParam.query("played_filter"), TVAPIParam.query("keyword"),
            TVAPIParam.query("sort_order", alwaysSent: true), TVAPIParam.query("refresh", type: .boolean),
          ],
          dependedResponse: [TVAPIFields.field("entries", .array, itemType: .object)],
          coverage: [.urlProtocol, .unitDecoding]))
      }
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/filters",
        query: [TVAPIParam.query("server", alwaysSent: true), TVAPIParam.query("library_id", alwaysSent: true)],
        dependedResponse: [
          TVAPIFields.field("genres", .array, itemType: .string), TVAPIFields.field("years", .array, itemType: .integer),
        ],
        coverage: [.urlProtocol, .unitDecoding]))
    }
    let target = [TVAPIParam.query("itemid", alwaysSent: true), TVAPIParam.query("server", alwaysSent: true)]
    let required = [TVAPIFields.field("title", .string, required: true)]
    let browse = [
      TVAPIFields.field("item_id", .string), TVAPIFields.field("item_type", .string),
      TVAPIFields.field("server", .string), TVAPIFields.field("server_type", .string),
      TVAPIFields.field("season_id", .string), TVAPIFields.field("series_id", .string),
      TVAPIFields.field("season_number", .integer), TVAPIFields.field("episode_number", .integer),
      TVAPIFields.field("premiere_date", .string), TVAPIFields.field("series_name", .string),
      TVAPIFields.field("overview", .string), TVAPIFields.field("rating", .number),
      TVAPIFields.field("duration_ms", .integer), TVAPIFields.field("resume_position_ms", .integer),
      TVAPIFields.field("played", .boolean),
    ]
    let file = [TVAPIFields.field("server", .string, required: true), TVAPIFields.field("item_id", .string, required: true)]
    if version.confirmedSupports(ManualWatchMarks.minimumVersion)
      || version.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion) {
      var episodeMap = TVAPIOperationBuilder.get(
        "/mediaserver/episodes/{itemid}/{season}",
        query: [TVAPIParam.query("server", alwaysSent: true)],
        pathParams: [TVAPIParam.path("itemid"), TVAPIParam.path("season", type: .integer)],
        coverage: [.urlProtocol, .unitDecoding],
        notes: "集号到媒体库条目编号的映射，供手动标记和播放核对合并文件范围")
      episodeMap.dictionaryValueType = .string
      operations.append(episodeMap)
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/seasons", query: target, requiredResponse: required,
        dependedResponse: browse, coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/season-episodes", query: target + [
          TVAPIParam.query("season_id"), TVAPIParam.query("season", type: .integer),
        ], requiredResponse: required, dependedResponse: browse, coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/detail", query: target, requiredResponse: required,
        dependedResponse: browse + [
          TVAPIFields.field("year", .flexibleString),
          TVAPIFields.field("episode_count", .integer), TVAPIFields.field("unplayed_count", .integer),
          TVAPIFields.field("tmdb_id", .string), TVAPIFields.field("tvdb_id", .string),
          TVAPIFields.field("imdb_id", .string), TVAPIFields.field("douban_id", .string),
          TVAPIFields.field("official_rating", .string), TVAPIFields.field("can_play", .boolean),
          TVAPIFields.field("part_count", .integer), TVAPIFields.field("parts", .array, itemType: .object),
          TVAPIFields.field("media_sources", .array, itemType: .object), TVAPIFields.field("chapters", .array, itemType: .object),
        ], coverage: [.urlProtocol, .unitDecoding]))
    }
    if version.confirmedSupports(ManualWatchMarks.minimumVersion) {
      operations.append(TVAPIOperationBuilder.mutation(
        "POST", "/mediaserver/played", body: file + [TVAPIFields.field("played", .boolean, required: true)],
        coverage: [.urlProtocol, .unitDecoding]))
    }
    if version.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion) {
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/stream-info", query: target + [TVAPIParam.query("media_source_id")],
        requiredResponse: [TVAPIFields.field("item_id", .string, required: true),
          TVAPIFields.field("content_url", .string, required: true)],
        dependedResponse: [
          TVAPIFields.field("server", .string), TVAPIFields.field("server_type", .string),
          TVAPIFields.field("media_source_id", .string), TVAPIFields.field("media_type", .string),
          TVAPIFields.field("play_session_id", .string), TVAPIFields.field("progress_sync_mode", .string),
          TVAPIFields.field("playback_routes", .array, itemType: .object),
          TVAPIFields.field("subtitles", .array, itemType: .object), TVAPIFields.field("chapters", .array, itemType: .object),
        ], coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/stream", query: target + [TVAPIParam.query("media_source_id"), TVAPIParam.query("play_session_id")],
        response: .binary, coverage: [.unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/stream-subtitle", query: target + [TVAPIParam.query("subtitle_id", alwaysSent: true)],
        response: .binary, coverage: [.urlProtocol]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/chapter-image", query: target + [TVAPIParam.query("index", alwaysSent: true, type: .integer)],
        response: .image, coverage: [.unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/clients",
        dependedResponse: [TVAPIFields.field("name", .string), TVAPIFields.field("type", .string)],
        coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.mutation(
        "POST", "/mediaserver/progress", body: file + [
          TVAPIFields.field("media_source_id", .string), TVAPIFields.field("play_session_id", .string, alwaysSent: true),
          TVAPIFields.field("client_id", .string, alwaysSent: true), TVAPIFields.field("device_name", .string, alwaysSent: true),
          TVAPIFields.field("app_version", .string, alwaysSent: true), TVAPIFields.field("play_method", .string, alwaysSent: true),
          TVAPIFields.field("event_name", .string, alwaysSent: true), TVAPIFields.field("state", .string, alwaysSent: true),
          TVAPIFields.field("seq", .integer, alwaysSent: true), TVAPIFields.field("position_ms", .integer, alwaysSent: true),
          TVAPIFields.field("duration_ms", .integer), TVAPIFields.field("is_paused", .boolean, alwaysSent: true),
          TVAPIFields.field("audio_stream_index", .integer), TVAPIFields.field("subtitle_stream_index", .integer),
        ], dependedResponse: [
          TVAPIFields.field("reported", .boolean), TVAPIFields.field("needs_account_bind", .boolean),
          TVAPIFields.field("play_session_id", .string),
        ], coverage: [.urlProtocol, .unitDecoding]))
    }
    if version.supportsReading(APIService.favoritesMinimumVersion) {
      let server = TVAPIParam.query("server", alwaysSent: true)
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/favorites",
        query: [
          TVAPIParam.query("count", alwaysSent: true, type: .integer),
          TVAPIParam.query("page", alwaysSent: true, type: .integer),
        ],
        dependedResponse: [
          TVAPIFields.field("server", .string), TVAPIFields.field("server_type", .string),
          TVAPIFields.field("item_id", .flexibleString), TVAPIFields.field("item_type", .string),
          TVAPIFields.field("type", .string), TVAPIFields.field("title", .string),
          TVAPIFields.field("subtitle", .string), TVAPIFields.field("year", .flexibleString),
          TVAPIFields.field("image", .string), TVAPIFields.field("played", .boolean),
          TVAPIFields.field("unplayed_count", .integer), TVAPIFields.field("id", .flexibleString),
          TVAPIFields.field("link", .string), TVAPIFields.field("use_cookies", .boolean),
        ],
        coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.get(
        "/mediaserver/favorites/status", query: [server, TVAPIParam.query("item_id", alwaysSent: true)],
        coverage: [.urlProtocol, .unitDecoding]))
      operations.append(TVAPIOperationBuilder.mutation(
        "POST", "/mediaserver/favorite",
        body: [
          TVAPIFields.field("server", .string, required: true), TVAPIFields.field("item_id", .string, required: true),
          TVAPIFields.field("favorite", .boolean, required: true),
          TVAPIFields.field("title", .string), TVAPIFields.field("server_type", .string),
          TVAPIFields.field("item_type", .string), TVAPIFields.field("media_type", .string),
          TVAPIFields.field("year", .string), TVAPIFields.field("use_cookies", .boolean),
        ],
        coverage: [.urlProtocol, .unitDecoding]))
    }
    return operations
  }

  private static func mediaMappingOperations(backendVersion: String?) -> [TVAPIOperation] {
    guard BackendVersionGate.isAvailableForReading(since: "v3.2.7", version: BackendVersion(backendVersion)) else {
      return []
    }
    let mappingResponse = [
      TVAPIFields.field("media_source", .string),
      TVAPIFields.field("media_id", .string),
      TVAPIFields.field("type", .string),
      TVAPIFields.field("tmdb_id", .integer),
      TVAPIFields.field("tmdb_type", .string),
      TVAPIFields.field("tmdb_season", .integer),
    ]
    var operations = [
      TVAPIOperationBuilder.get(
        "/media/mapping",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("media_id", alwaysSent: true),
          TVAPIParam.query("type", alwaysSent: true),
          TVAPIParam.query("season", type: .integer),
        ],
        dependedResponse: mappingResponse,
        coverage: readDecode,
        notes: ">= v3.2.7；非 TMDB 来源到 TMDB 的共享映射，未命中返回 data: null"
      )
    ]
    if BackendVersionGate.isAvailableForReading(since: "v3.2.9", version: BackendVersion(backendVersion)) {
      operations.append(
        TVAPIOperationBuilder.mutation(
          "POST",
          "/media/mapping/match",
          body: [
            TVAPIFields.field("media_source", .string, required: true),
            TVAPIFields.field("media_id", .string, required: true),
            TVAPIFields.field("type", .string, required: true),
            TVAPIFields.field("season", .integer),
          ],
          dependedResponse: mappingResponse,
          coverage: readDecode,
          notes: ">= v3.2.9；共享映射未命中后按需查找，未命中返回 data: null；TV 只在 GET 未命中或失败时调用"
        )
      )
    }
    return operations
  }

  private static func discoverOperations(backendVersion: String?) -> [TVAPIOperation] {
    let supportsDoubanDiscussion = DoubanDiscussionAvailability.supports(backendVersion: BackendVersion(backendVersion))
    let page = [TVAPIParam.query("page", type: .integer)]
    let discoverPaths = [
      "/discover/tmdb_movies",
      "/discover/tmdb_tvs",
      "/discover/douban_movies",
      "/discover/douban_tvs",
      "/discover/bangumi",
      "/anilist/discover",
    ]
    let recommendPaths = [
      "/recommend/tmdb_trending",
      "/recommend/douban_showing",
      "/recommend/tmdb_movies",
      "/recommend/douban_movie_hot",
      "/recommend/douban_movies",
      "/recommend/tmdb_tvs",
      "/recommend/douban_tv_hot",
      "/recommend/douban_tvs",
      "/recommend/bangumi_calendar",
      "/recommend/douban_tv_animation",
      "/recommend/douban_movie_top250",
      "/recommend/douban_tv_weekly_chinese",
      "/recommend/douban_tv_weekly_global",
      "/anilist/trending",
      "/anilist/popular-this-season",
    ]
    var items = [
      TVAPIOperationBuilder.get(
        "/discover/source",
        requiredResponse: TVAPIFields.discoverSourceRequired,
        dependedResponse: [
          TVAPIFields.field("filter_params", .object),
          TVAPIFields.field("filter_ui", .array),
          TVAPIFields.field("depends", .object),
        ],
        coverage: readDecode
      ),
      TVAPIOperationBuilder.get(
        "/recommend/source",
        requiredResponse: TVAPIFields.recommendSourceRequired,
        coverage: readDecode
      ),
    ]
    items += discoverPaths.map {
      TVAPIOperationBuilder.get($0, query: page, dependedResponse: TVAPIFields.mediaIdentity, coverage: read)
    }
    items += recommendPaths.map {
      TVAPIOperationBuilder.get($0, query: page, dependedResponse: TVAPIFields.mediaIdentity, coverage: read)
    }
    items += [
      TVAPIOperationBuilder.get(
        "/tmdb/recommend/{tmdbid}/{type_name}",
        query: page,
        pathParams: [
          TVAPIParam.path("tmdbid", type: .integer),
          TVAPIParam.path("type_name"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/douban/recommend/{doubanid}/{type_name}",
        query: page,
        pathParams: [
          TVAPIParam.path("doubanid"),
          TVAPIParam.path("type_name"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/bangumi/recommend/{bangumiid}",
        query: page,
        pathParams: [TVAPIParam.path("bangumiid", type: .integer)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/anilist/recommend/{anilist_id}",
        query: page,
        pathParams: [TVAPIParam.path("anilist_id", type: .integer)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/tmdb/similar/{tmdbid}/{type_name}",
        query: page,
        pathParams: [
          TVAPIParam.path("tmdbid", type: .integer),
          TVAPIParam.path("type_name"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/tmdb/credits/{tmdbid}/{type_name}",
        query: page,
        pathParams: [
          TVAPIParam.path("tmdbid", type: .integer),
          TVAPIParam.path("type_name"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/douban/credits/{doubanid}/{type_name}",
        query: page,
        pathParams: [
          TVAPIParam.path("doubanid"),
          TVAPIParam.path("type_name"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/bangumi/credits/{bangumiid}",
        query: page,
        pathParams: [TVAPIParam.path("bangumiid", type: .integer)],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/anilist/credits/{anilist_id}",
        query: page,
        pathParams: [TVAPIParam.path("anilist_id", type: .integer)],
        coverage: read
      ),
    ]
    // 豆瓣短评/影评：分页只发偏移量 start 与固定条数 count。目录直接复用运行时门禁，
    // 门禁之外（低于启用版本或版本读不出）TV 不调用，不能登记为已调用端点。
    if supportsDoubanDiscussion {
      items += [
        TVAPIOperationBuilder.get(
          "/douban/interests/{doubanid}/{type_name}",
          query: [
            TVAPIParam.query("start", alwaysSent: true, type: .integer),
            TVAPIParam.query("count", alwaysSent: true, type: .integer),
          ],
          pathParams: [
            TVAPIParam.path("doubanid"),
            TVAPIParam.path("type_name"),
          ],
          coverage: read
        ),
        TVAPIOperationBuilder.get(
          "/douban/reviews/{doubanid}/{type_name}",
          query: [
            TVAPIParam.query("start", alwaysSent: true, type: .integer),
            TVAPIParam.query("count", alwaysSent: true, type: .integer),
          ],
          pathParams: [
            TVAPIParam.path("doubanid"),
            TVAPIParam.path("type_name"),
          ],
          coverage: read
        ),
      ]
    }
    return items
  }

  private static var personOperations: [TVAPIOperation] {
    let sources = ["tmdb", "douban", "bangumi", "anilist"]
    return sources.flatMap { source in
      [
        TVAPIOperationBuilder.get(
          "/\(source)/person/{person_id}",
          pathParams: [TVAPIParam.path("person_id", type: .integer)],
          coverage: readDecode
        ),
        TVAPIOperationBuilder.get(
          "/\(source)/person/credits/{person_id}",
          query: [TVAPIParam.query("page", type: .integer)],
          pathParams: [TVAPIParam.path("person_id", type: .integer)],
          coverage: read
        ),
      ]
    }
  }

  private static func searchOperations(backendVersion: String?) -> [TVAPIOperation] {
    let supportsPaging = MoviePilotVersion(backendVersion).map { $0 >= MoviePilotVersion("v3.1.2-1")! } ?? false
    let paging: [TVAPIParameter] = supportsPaging ? [
      TVAPIParam.query("manual_paging", type: .boolean),
      TVAPIParam.query("page", type: .integer),
      TVAPIParam.query("source"),
    ] : []
    return [
      TVAPIOperationBuilder.get(
        "/search/title",
        query: [
          TVAPIParam.query("keyword", alwaysSent: true),
          TVAPIParam.query("sites"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/search/media/{media_id}",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("mtype"),
          TVAPIParam.query("area"),
          TVAPIParam.query("title"),
          TVAPIParam.query("year"),
          TVAPIParam.query("season", type: .integer),
          TVAPIParam.query("sites"),
        ],
        pathParams: [TVAPIParam.path("media_id")],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/search/title/stream",
        query: [
          TVAPIParam.query("keyword"),
          TVAPIParam.query("sites"),
        ] + paging,
        response: .sse,
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/search/media/{media_id}/stream",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("mtype"),
          TVAPIParam.query("area"),
          TVAPIParam.query("title"),
          TVAPIParam.query("year"),
          TVAPIParam.query("season", type: .integer),
          TVAPIParam.query("sites"),
        ] + paging,
        pathParams: [TVAPIParam.path("media_id")],
        response: .sse,
        coverage: read
      ),
    ] + subtitleSearchOperations
  }

  /// 字幕搜索从 v2 就存在，不使用资源搜索的 manual_paging，也不按版本门禁隐藏。
  private static var subtitleSearchOperations: [TVAPIOperation] {
    [
      TVAPIOperationBuilder.get(
        "/search/subtitle/title",
        query: [
          TVAPIParam.query("keyword", alwaysSent: true),
          TVAPIParam.query("sites"),
        ],
        coverage: [.unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/search/subtitle/title/stream",
        query: [
          TVAPIParam.query("keyword", alwaysSent: true),
          TVAPIParam.query("sites"),
        ],
        response: .sse,
        coverage: [.liveReadOnly, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/search/subtitle/media/{media_id}",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("mtype"),
          TVAPIParam.query("season"),
          TVAPIParam.query("episode"),
          TVAPIParam.query("sites"),
        ],
        pathParams: [TVAPIParam.path("media_id")],
        coverage: [.unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/search/subtitle/media/{media_id}/stream",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("mtype"),
          TVAPIParam.query("season"),
          TVAPIParam.query("episode"),
          TVAPIParam.query("sites"),
        ],
        pathParams: [TVAPIParam.path("media_id")],
        response: .sse,
        coverage: [.liveReadOnly, .unitDecoding]
      ),
    ]
  }

  private static func downloadOperations(backendVersion: String?) -> [TVAPIOperation] {
    var addBody: [TVAPIField] = [
      TVAPIFields.field("torrent_in", .object, required: true),
      TVAPIFields.field("downloader", .string),
      TVAPIFields.field("save_path", .string),
    ]
    var addDependedResponse: [TVAPIField] = []
    // 未识别资源确认只在 v3.0.0 起成立；v2.15.6 没有这两个字段，契约不能无条件要求。
    if BackendVersionGate.isAvailableForReading(since: "v3.0.0", version: BackendVersion(backendVersion)) {
      addBody.append(TVAPIFields.field("allow_unrecognized", .boolean))
      addDependedResponse.append(TVAPIFields.field("requires_confirmation", .boolean))
    }
    var items = [
      TVAPIOperationBuilder.get("/download/clients", coverage: read),
      TVAPIOperationBuilder.get(
        "/download/",
        // 下载管理页按下载器读；订阅页不传名称，读全部下载器的任务。
        query: [TVAPIParam.query("name")],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/download/stop/{hashString}",
        query: [TVAPIParam.query("name", alwaysSent: true)],
        pathParams: [TVAPIParam.path("hashString")],
        coverage: [.urlProtocol]
      ),
      TVAPIOperationBuilder.get(
        "/download/start/{hashString}",
        query: [TVAPIParam.query("name", alwaysSent: true)],
        pathParams: [TVAPIParam.path("hashString")],
        coverage: [.urlProtocol]
      ),
      TVAPIOperationBuilder.mutation(
        "DELETE",
        "/download/{hashString}",
        query: [TVAPIParam.query("name", alwaysSent: true)],
        pathParams: [TVAPIParam.path("hashString")],
        coverage: [.urlProtocol]
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/download/add",
        body: addBody,
        dependedResponse: addDependedResponse,
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/download/",
        body: [
          TVAPIFields.field("torrent_in", .object, required: true),
          TVAPIFields.field("downloader", .string),
          TVAPIFields.field("save_path", .string),
          TVAPIFields.field("media_in", .object, required: true),
        ],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.get(
        "/download/paths",
        dependedResponse: [
          TVAPIFields.field("download_path", .string),
          TVAPIFields.field("save_path", .string),
        ],
        coverage: [.liveReadOnly, .unitDecoding]
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/download/subtitle",
        body: [
          TVAPIFields.field("subtitle_in", .object, required: true, alwaysSent: true),
          TVAPIFields.field("media_source", .string, required: true, alwaysSent: true),
          TVAPIFields.field("media_id", .string, required: true, alwaysSent: true),
          TVAPIFields.field("save_path", .string, alwaysSent: true),
        ],
        dependedResponse: [
          TVAPIFields.field("files", .array, itemType: .string),
        ],
        coverage: [.liveSideEffect, .unitDecoding]
      ),
    ]
    if BackendVersion(backendVersion).supportsReading(DownloadTaskTarget.minimumVersion) {
      let hash = [TVAPIParam.path("hashString")]
      let downloader = TVAPIFields.field("downloader", .string, alwaysSent: true)
      let identity = ["hash", "downloader"].map { TVAPIFields.field($0, .string, required: true) }
      items.append(TVAPIOperationBuilder.mutation(
        "PATCH", "/download/{hashString}", pathParams: hash,
        body: [
          downloader,
          TVAPIFields.field("tags", .array, itemType: .string),
          TVAPIFields.field("trackers", .array, itemType: .string),
          TVAPIFields.field("save_path", .string), TVAPIFields.field("category", .string),
          TVAPIFields.field("download_limit", .number), TVAPIFields.field("upload_limit", .number),
          TVAPIFields.field("ratio_limit", .number), TVAPIFields.field("seeding_time_limit", .integer),
        ],
        requiredResponse: identity + [TVAPIFields.field("results", .array, required: true, itemType: .object)],
        coverage: mutationUnit, notes: "按下载器和 hash 核对每项修改的 operation、success 与可选 message。"))
      items.append(TVAPIOperationBuilder.mutation(
        "POST", "/download/{hashString}/classify-source", pathParams: hash,
        body: [
          downloader, TVAPIFields.field("execute", .boolean, alwaysSent: true),
          TVAPIFields.field("smart_rename", .boolean, alwaysSent: true),
          TVAPIFields.field("media_category", .string), TVAPIFields.field("expected_current_path", .string),
          TVAPIFields.field("expected_target_path", .string), TVAPIFields.field("expected_content_path", .string),
          TVAPIFields.field("expected_root_name", .string),
        ],
        requiredResponse: identity + [
          TVAPIFields.field("current_save_path", .string, required: true),
          TVAPIFields.field("target_save_path", .string, required: true),
        ] + ["rename_required", "changed", "executed", "relocated", "renamed"].map {
          TVAPIFields.field($0, .boolean, required: true)
        },
        dependedResponse: ["title", "category", "current_content_path", "current_root_name", "proposed_root_name"]
          .map { TVAPIFields.field($0, .string) },
        coverage: mutationUnit, notes: "预览和执行共用此路径，只有 execute 为 true 时修改下载任务。"))
    }
    return items
  }

  private static func transferOperations(backendVersion: String?, edition: MoviePilotEdition) -> [TVAPIOperation] {
    var items: [TVAPIOperation] = []
    if BackendVersion(backendVersion).supportsReading("v2.13.2") {
      items.append(TVAPIOperationBuilder.mutation(
        "POST", "/transfer/manual/target-path",
        body: [
          TVAPIFields.field("logids", .array, alwaysSent: true, itemType: .integer),
          TVAPIFields.field("target_storage", .string),
        ],
        dependedResponse: [
          TVAPIFields.field("target_storage", .string), TVAPIFields.field("target_path", .string),
          TVAPIFields.field("transfer_type", .string), TVAPIFields.field("scrape", .boolean),
          TVAPIFields.field("library_type_folder", .boolean), TVAPIFields.field("library_category_folder", .boolean),
        ],
        coverage: mutationUnit, notes: "只读匹配整理目录。管理员从 v2.13.2 可用，管理用户从 v2.14.2 可用。"))
    }
    let readsDiscs = BackendVersion(backendVersion).confirmedSupports(InAppPlaybackAvailability.directMinimumVersion)
    if readsDiscs {
      let identity = ["storage", "path", "type", "name"].map { TVAPIFields.field($0, .string, required: true) }
      let attributes = [
        TVAPIFields.field("size", .integer), TVAPIFields.field("fileid", .string),
        TVAPIFields.field("modify_time", .number),
      ]
      let timestamps = ["modify_time_ns", "change_time_ns"]
      let input = identity + attributes + timestamps.map { TVAPIFields.field($0, .integer) }
      let output = attributes + timestamps.map { TVAPIFields.field($0, .string) }
      let lists = edition == .standard ? ["/storage/list", "/storage/agent/list"] : ["/storage/list"]
      for path in lists {
        items.append(TVAPIOperationBuilder.mutation("POST", path, body: input,
          response: .moviePilotEnvelope, requiredResponse: identity, dependedResponse: output, coverage: mutationUnit,
          notes: "只读查询，代读使用服务端限制目录的 agent/list"))
      }
      items.append(TVAPIOperationBuilder.mutation("POST", "/storage/download", body: input,
        response: .binary, coverage: [.urlProtocol], notes: "只读文件，视频使用 Range 并校验 Content-Range"))
    }
    // 手动整理的媒体库目录自 v3.0.0 起由 `/storage/directories` 提供，只读 library 用途；
    // 更早版本和版本读不出时走 `public/Directories`，不为它们登记这个 v3 接口。
    if BackendVersionGate.isAvailableForReading(
      since: "v3.0.0", version: BackendVersion(backendVersion))
    {
      items.append(
        TVAPIOperationBuilder.get(
          "/storage/directories",
          query: [TVAPIParam.query("directory_type", alwaysSent: true)] + (readsDiscs ? [TVAPIParam.query("storage_type")] : []),
          dependedResponse: (readsDiscs ? [TVAPIFields.field("media_type", .string)] : []) + [
            TVAPIFields.field("storage", .string),
            TVAPIFields.field("library_path", .string),
            TVAPIFields.field("library_storage", .string),
            TVAPIFields.field("transfer_type", .string),
            TVAPIFields.field("scraping", .flexibleBool),
            TVAPIFields.field("library_category_folder", .flexibleBool),
            TVAPIFields.field("library_type_folder", .flexibleBool),
          ],
          coverage: [.liveReadOnly, .unitDecoding]
        ))
    }
    items.append(contentsOf: [
      // 发起单集试看要求 v3.2.10。下载历史和整理队列用于跟踪目标集，登记方式同搜索批次。
      TVAPIOperationBuilder.get(
        "/history/download",
        query: [
          TVAPIParam.query("page", alwaysSent: true, type: .integer),
          TVAPIParam.query("count", alwaysSent: true, type: .integer),
        ],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.get("/transfer/queue", coverage: mutationUnit),
      // 发起试看要求 v3.2.10。本机试看可催 MoviePilot 整理（`jobid=transfer`，同 Web 服务页的「执行」）。
      TVAPIOperationBuilder.get(
        "/system/runscheduler",
        query: [TVAPIParam.query("jobid", alwaysSent: true)],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.get(
        "/history/transfer",
        query: [
          TVAPIParam.query("page", alwaysSent: true, type: .integer),
          TVAPIParam.query("count", alwaysSent: true, type: .integer),
          TVAPIParam.query("title"),
          TVAPIParam.query("status", type: .boolean),
        ],
        dependedResponse: [
          TVAPIFields.field("list", .array),
          TVAPIFields.field("total", .integer),
        ],
        coverage: readDecode
      ),
      TVAPIOperationBuilder.mutation(
        "DELETE",
        "/history/transfer",
        query: [
          TVAPIParam.query("deletesrc", alwaysSent: true, type: .boolean),
          TVAPIParam.query("deletedest", alwaysSent: true, type: .boolean),
        ],
        body: [TVAPIFields.field("id", .integer, required: true, alwaysSent: true)],
        coverage: [.urlProtocol]
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/transfer/manual",
        query: [TVAPIParam.query("background", alwaysSent: true, type: .boolean)],
        body: [
          TVAPIFields.field("fileitem", .object),
          TVAPIFields.field("fileitems", .array),
          TVAPIFields.field("logid", .integer),
          TVAPIFields.field("target_storage", .string),
          TVAPIFields.field("target_path", .string),
          TVAPIFields.field("min_filesize", .integer),
          TVAPIFields.field("scrape", .boolean),
          TVAPIFields.field("from_history", .boolean),
          TVAPIFields.field("transfer_type", .string, alwaysSent: true),
          TVAPIFields.field("type_name", .string),
          TVAPIFields.field("tmdbid", .integer),
          TVAPIFields.field("doubanid", .string),
          TVAPIFields.field("bangumiid", .integer),
          TVAPIFields.field("anilistid", .integer),
          TVAPIFields.field("media_source", .string),
          TVAPIFields.field("media_id", .string),
          TVAPIFields.field("episode_group", .string),
          TVAPIFields.field("season", .integer),
          TVAPIFields.field("episode_detail", .string),
          TVAPIFields.field("episode_format", .string),
          TVAPIFields.field("episode_offset", .string),
          TVAPIFields.field("episode_part", .string),
          TVAPIFields.field("library_type_folder", .boolean),
          TVAPIFields.field("library_category_folder", .boolean),
          TVAPIFields.field("preview", .boolean),
        ],
        coverage: [.liveReadOnly, .urlProtocol, .unitDecoding]
      ),
    ])
    if edition == .standard {
      items.append(contentsOf: [
        TVAPIOperationBuilder.mutation(
          "POST",
          "/history/transfer/{history_id}/ai-redo",
          pathParams: [TVAPIParam.path("history_id", type: .integer)],
          dependedResponse: [TVAPIFields.field("progress_key", .string, required: true)],
          coverage: sideEffect
        ),
        TVAPIOperationBuilder.mutation(
          "POST",
          "/history/transfer/ai-redo",
          body: [TVAPIFields.field("history_ids", .array, required: true)],
          dependedResponse: [TVAPIFields.field("progress_key", .string, required: true)],
          coverage: sideEffect
        ),
      ])
    }
    return items
  }

  private static var siteOperations: [TVAPIOperation] {
    [
      TVAPIOperationBuilder.get("/site/rss", coverage: read),
      TVAPIOperationBuilder.get("/site/", coverage: read),
    ]
  }

  private static func subscribeOperations(backendVersion: String?) -> [TVAPIOperation] {
    var items = baseSubscribeOperations
    if BackendVersionGate.isAvailableForReading(
      since: APIService.subscriptionActivityMinimumVersion, version: BackendVersion(backendVersion)
    ) {
      items.append(
        TVAPIOperationBuilder.get(
          "/subscribe/{subscription_id}/activity",
          query: [
            TVAPIParam.query("history", type: .boolean),
            TVAPIParam.query("kind"),
            TVAPIParam.query("before"),
            TVAPIParam.query("limit", alwaysSent: true, type: .integer),
          ],
          pathParams: [TVAPIParam.path("subscription_id", type: .integer)],
          coverage: [.urlProtocol, .unitDecoding]
        ))
    }
    if BackendVersionGate.isAvailableForReading(
      since: APIService.subscriptionCalendarMinimumVersion, version: BackendVersion(backendVersion)
    ) {
      items.append(
        TVAPIOperationBuilder.get(
          "/subscribe/calendar",
          query: [
            TVAPIParam.query("start", alwaysSent: true),
            TVAPIParam.query("end", alwaysSent: true),
            TVAPIParam.query("page", alwaysSent: true, type: .integer),
            TVAPIParam.query("count", alwaysSent: true, type: .integer),
          ],
          coverage: [.urlProtocol, .unitDecoding]
        ))
    }
    return items
  }

  private static var baseSubscribeOperations: [TVAPIOperation] {
    [
      TVAPIOperationBuilder.get(
        "/subscribe/files/{subscribe_id}",
        pathParams: [TVAPIParam.path("subscribe_id", type: .integer)],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      // 标出订阅是谁加的，仅管理员。
      TVAPIOperationBuilder.get(
        "/user/",
        requiredResponse: [TVAPIFields.field("name", .string, required: true)],
        dependedResponse: [TVAPIFields.field("avatar", .string)],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/plugin/",
        query: [TVAPIParam.query("state", alwaysSent: true)],
        dependedResponse: [
          TVAPIFields.field("plugin_name", .string),
          TVAPIFields.field("plugin_icon", .string),
        ],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/subscribe/history/{mtype}",
        query: [
          TVAPIParam.query("page", alwaysSent: true, type: .integer),
          TVAPIParam.query("count", alwaysSent: true, type: .integer),
        ],
        pathParams: [TVAPIParam.path("mtype")],
        requiredResponse: TVAPIFields.subscribeRequired,
        dependedResponse: [
          TVAPIFields.field("date", .string),
          TVAPIFields.field("filter", .string),
          TVAPIFields.field("start_episode", .integer),
        ],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.mutation(
        "DELETE",
        "/subscribe/history/{history_id}",
        pathParams: [TVAPIParam.path("history_id", type: .integer)],
        coverage: [.urlProtocol]
      ),
      TVAPIOperationBuilder.get(
        "/subscribe/",
        requiredResponse: TVAPIFields.subscribeRequired,
        dependedResponse: TVAPIFields.subscribeDepended,
        coverage: readDecode
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/subscribe/",
        body: TVAPIFields.subscribeCreate,
        dependedResponse: [TVAPIFields.field("id", .integer)],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.get(
        "/rule/custom",
        query: [TVAPIParam.query("include_group_refs", alwaysSent: true, type: .boolean)],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/rule/groups",
        query: [TVAPIParam.query("include_usage", alwaysSent: true, type: .boolean)],
        coverage: [.urlProtocol, .unitDecoding]
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/rule/custom",
        body: TVAPIFields.customFilterRuleCreate,
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/rule/groups",
        body: TVAPIFields.filterRuleGroupCreate,
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.mutation(
        "PUT",
        "/subscribe/",
        body: TVAPIFields.subscribeWritable,
        roundTrip: true,
        coverage: [.liveSideEffect, .unitDecoding]
      ),
      TVAPIOperationBuilder.get(
        "/subscribe/{subscribe_id}",
        pathParams: [TVAPIParam.path("subscribe_id", type: .integer)],
        requiredResponse: TVAPIFields.subscribeRequired,
        dependedResponse: TVAPIFields.subscribeDepended,
        coverage: readDecode
      ),
      TVAPIOperationBuilder.mutation(
        "DELETE",
        "/subscribe/{subscribe_id}",
        pathParams: [TVAPIParam.path("subscribe_id", type: .integer)],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.get(
        "/subscribe/media/{media_id}",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("season", type: .integer),
          TVAPIParam.query("title"),
          TVAPIParam.query("year"),
          TVAPIParam.query("mtype"),
        ],
        pathParams: [TVAPIParam.path("media_id")],
        dependedResponse: [
          TVAPIFields.field("id", .integer),
          TVAPIFields.field("media_source", .string),
          TVAPIFields.field("media_id", .string),
        ],
        coverage: readDecode
      ),
      TVAPIOperationBuilder.mutation(
        "DELETE",
        "/subscribe/media/{media_id}",
        query: [
          TVAPIParam.query("media_source", alwaysSent: true),
          TVAPIParam.query("season", type: .integer),
        ],
        pathParams: [TVAPIParam.path("media_id")],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/subscribe/fork",
        body: [
          TVAPIFields.field("id", .integer),
          TVAPIFields.field("share_title", .string),
          TVAPIFields.field("name", .string),
          TVAPIFields.field("type", .string),
        ],
        dependedResponse: [TVAPIFields.field("id", .integer)],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.mutation(
        "PUT",
        "/subscribe/status/{subid}",
        query: [TVAPIParam.query("state", alwaysSent: true)],
        pathParams: [TVAPIParam.path("subid", type: .integer)],
        coverage: sideEffect
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/subscribe/search/{subscribe_id}",
        pathParams: [TVAPIParam.path("subscribe_id", type: .integer)],
        coverage: sideEffect
      ),
      // 单集试看跟踪搜索批次。发起受 EpisodeTrialAvailability（>= v3.2.10）限制，但收尾（推进、取消、删除已有
      // 试看）走 managingAPI()，只要求管理员、不查版本：版本读不出或后端降级时照样调用。所以两个批次端点都对
      // 所有版本登记，按试看门禁登记会漏掉收尾路径。
      TVAPIOperationBuilder.get(
        "/subscribe/execution/batches/{batch_id}",
        pathParams: [TVAPIParam.path("batch_id")],
        coverage: mutationUnit
      ),
      // 取消试看时停掉它的搜索；只要求管理员，不受试看版本门禁限制。
      TVAPIOperationBuilder.mutation(
        "PUT",
        "/subscribe/execution/batches/{batch_id}/cancel",
        pathParams: [TVAPIParam.path("batch_id")],
        coverage: mutationUnit
      ),
      TVAPIOperationBuilder.mutation(
        "POST",
        "/subscribe/reset/{subid}",
        pathParams: [TVAPIParam.path("subid", type: .integer)],
        coverage: sideEffect
      ),
      TVAPIOperationBuilder.get(
        "/subscribe/shares",
        query: [
          TVAPIParam.query("name"),
          TVAPIParam.query("page", type: .integer),
          TVAPIParam.query("count", type: .integer),
          TVAPIParam.query("genre_id", type: .integer),
          TVAPIParam.query("min_rating", type: .number),
          TVAPIParam.query("sort_type"),
        ],
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/subscribe/popular",
        query: [
          TVAPIParam.query("stype", alwaysSent: true),
          TVAPIParam.query("page", type: .integer),
          TVAPIParam.query("count", type: .integer),
          TVAPIParam.query("genre_id", type: .integer),
          TVAPIParam.query("min_rating", type: .number),
          TVAPIParam.query("sort_type"),
        ],
        coverage: read
      ),
    ]
  }

  private static var imageOperations: [TVAPIOperation] {
    [
      TVAPIOperationBuilder.get(
        "/system/img/{proxy}",
        query: [
          TVAPIParam.query("imgurl", alwaysSent: true),
          TVAPIParam.query("cache", type: .boolean),
          TVAPIParam.query("use_cookies", type: .boolean),
        ],
        pathParams: [TVAPIParam.path("proxy", type: .boolean)],
        response: .image,
        coverage: read
      ),
      TVAPIOperationBuilder.get(
        "/system/cache/image",
        query: [TVAPIParam.query("url", alwaysSent: true)],
        response: .image,
        coverage: read
      ),
    ]
  }
}
