import Foundation

// Emby 接口的数据结构，只在 Emby 适配器（`EmbyServerConnection`）内使用；对外一律转换成 `ServerMediaItem`、`ServerMediaSource`。

nonisolated struct EmbyPublicSystemInfo: Decodable, Sendable {
  let id: String?
  let serverName: String?
  let version: String?

  private enum CodingKeys: String, CodingKey {
    case id = "Id"
    case serverName = "ServerName"
    case version = "Version"
  }
}

nonisolated struct EmbyUser: Decodable, Sendable {
  let id: String
  let name: String?
  let isAdministrator: Bool

  private enum CodingKeys: String, CodingKey {
    case id = "Id"
    case name = "Name"
    case policy = "Policy"
  }

  private struct Policy: Decodable {
    let isAdministrator: Bool?
    private enum CodingKeys: String, CodingKey { case isAdministrator = "IsAdministrator" }
  }

  init(id: String, name: String?, isAdministrator: Bool) {
    self.id = id
    self.name = name
    self.isAdministrator = isAdministrator
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    name = try? container.decodeIfPresent(String.self, forKey: .name)
    let policy = try? container.decodeIfPresent(Policy.self, forKey: .policy)
    isAdministrator = policy?.isAdministrator ?? false
  }

  /// 与 MoviePilot `Emby.get_user` 相同的选择顺序：依次匹配候选用户名，都不匹配时取第一个管理员。
  static func select(from users: [EmbyUser], preferredNames: [String?]) -> EmbyUser? {
    for name in preferredNames {
      guard let name, !name.isEmpty else { continue }
      if let user = users.first(where: { $0.name == name }) { return user }
    }
    return users.first { $0.isAdministrator }
  }
}

/// 继续观看和最近添加都按绑定用户读取始于 v3.3.0。接口不提供远端用户 ID。
nonisolated struct EmbyAccountBinding: Decodable, Equatable, Sendable {
  static let minimumVersion = "v3.3.0"
  enum Support { case legacy, unconfirmed, supported }

  static func support(in version: BackendVersion) -> Support {
    guard version.confirmed != nil else { return .unconfirmed }
    return version.confirmedSupports(minimumVersion) ? .supported : .legacy
  }

  enum Status: String, Decodable, Sendable {
    case bound, invalid, unbound, builtin, unsupported, unreadable

    /// MP 用哪个媒体服务器用户已经确定：绑定的账号，或者没绑定时按 MP 用户名、配置用户名、管理员选出的用户。
    /// 绑定失效时 MP 拒绝读取，不能当成没绑定。
    var hasKnownUser: Bool { self == .bound || self == .unbound }
  }
  /// 已经匹配到服务器，但无法解释这条绑定。不能按未绑定用户读写。
  static let unreadable = Self(status: .unreadable, remote_username: nil, updated_at: nil)

  let status: Status
  let remote_username: String?
  let updated_at: Int?

  var isPersonal: Bool { status == .bound || status == .invalid }
  var isReadable: Bool { status != .unreadable && (!isPersonal || remote_username?.nilIfBlank != nil) }

  /// 同名绑定的时间回退或缺失时保留上次时间，避免恢复到原值也被当作重绑。
  func retainingUpdateTime(from previous: Self?) -> Self {
    guard status == .bound, let previous, previous.status == .bound,
      remote_username == previous.remote_username, let old = previous.updated_at, old > (updated_at ?? 0)
    else { return self }
    return previous
  }

  /// MP 不返回 Emby 用户 ID。同一有效绑定只有在凭据写入时间确实前进时才能重新认领同名用户。
  func isNewBinding(after previous: Self?) -> Bool {
    guard status == .bound else { return false }
    guard let previous, previous.status == .bound else { return true }
    guard let old = previous.updated_at, old > 0, let updated_at else { return false }
    return updated_at > old
  }
}

/// 直连所需的用户和可读写观看记录的用户可能不同。保留上次核实的 ID，防止删号后同名新用户接管旧记录。
nonisolated struct EmbyPlaybackAccount: Equatable, Sendable {
  let binding: EmbyAccountBinding?
  /// 记录损坏或个人绑定缺少用户名时，不能证明发生过解绑或重绑。恢复后仍按上次可识别的绑定核对同名用户。
  private let lastReadableBinding: EmbyAccountBinding?
  let userID: String
  let confirmedName: String?
  let confirmedID: String?
  let usesUserData: Bool

  init?(
    users: [EmbyUser], preferredNames: [String?], binding: EmbyAccountBinding?, previous: Self?
  ) {
    let users = users.filter { $0.id.nilIfBlank != nil }
    let prior = previous?.lastReadableBinding
    self.binding = binding?.retainingUpdateTime(from: prior)
    let fallback = EmbyUser.select(from: users, preferredNames: preferredNames)
    if self.binding?.isReadable == false {
      guard let fallback else { return nil }
      lastReadableBinding = prior
      userID = fallback.id
      confirmedName = previous?.confirmedName
      confirmedID = previous?.confirmedID
      usesUserData = false
      return
    }
    lastReadableBinding = self.binding
    guard let binding = self.binding, binding.isPersonal else {
      guard let fallback else { return nil }
      userID = fallback.id
      confirmedName = fallback.name
      // 确认降级后按旧版本顺序重选，但同名新 ID 仍不能接管已核实过的账号。
      let protected = prior?.isPersonal == true || previous?.usesUserData == false
      let knownID = protected && previous?.confirmedName == fallback.name ? previous?.confirmedID : nil
      confirmedID = knownID ?? fallback.id
      usesUserData = confirmedID == fallback.id
      return
    }
    let name = binding.remote_username
    confirmedName = name
    let matches = users.filter { $0.name == name }
    let retainID = previous?.confirmedName == name && !binding.isNewBinding(after: prior)
    let knownID = retainID ? previous?.confirmedID : nil
    if matches.count == 1, let match = matches.first, knownID == nil || knownID == match.id {
      userID = match.id
      confirmedID = match.id
      usesUserData = true
    } else {
      guard let fallback else { return nil }
      userID = fallback.id
      confirmedID = knownID
      usesUserData = false
    }
  }
}

nonisolated struct EmbyItem: Decodable, Sendable {
  private let discMetadata: BluRayMetadata
  let id: String
  let name: String?
  let type: String?
  private let extraType: String?
  let partCount: Int?
  let runTimeTicks: Int64?
  let localTrailerCount: Int?
  let remoteTrailer: TrailerVideoID?
  private struct RemoteTrailer: Decodable {
    let url: String
    enum CodingKeys: String, CodingKey { case url = "Url" }
  }
  /// 正片时长。明确属于花絮的条目时长不能用来计算续播点，即使正片尚未探测。
  private let playbackRuntimeTicks: Int64?
  /// 版本列表里属于别的条目的版本，记那些条目的 ID。
  private let linkedItemIDs: Set<String>
  /// 仅当电影清单明确列出一个属于主条目的片源时，才可独立核对不可直放的版本。
  let solePrimarySourceID: String?
  private let movieResolution: PlaybackVersionPolicy.Resolution?
  /// 原样保留的用户数据（续播位置等）。剧集列表里的 `PlayCount` 恒为 0，写回观看进度以重新读取的单条条目为准
  /// （见 `EmbyServerConnection.writeProgress`）。
  let userData: [String: JSONValue]?
  /// 剧集：集号、季号、剧名。一个文件包含多集时 `IndexNumberEnd` 是最后一集。
  let indexNumber: Int?
  let indexNumberEnd: Int?
  let parentIndexNumber: Int?
  let seriesName: String?
  /// `Virtual` 表示 Emby 只有元数据、没有文件（缺失的集）。
  let locationType: String?
  /// 外部编号，如 `{"Tmdb": "12345", "Imdb": "tt…"}`。MoviePilot 同步媒体库时读的就是它；单集条目上的 `Tmdb` 是 TMDB 单集 ID。
  let providerIDs: [String: String]?
  /// 服务器上的文件路径。列表接口要在 `Fields` 里点名才给。
  let path: String?
  let premiereDate: String?
  let dateCreated: String?
  /// 单集所属的剧。
  let seriesID: String?
  /// 以下是播放界面的展示信息，MoviePilot 没有时才用（见 `PlaybackMetadata`）。简介在列表接口里要点名才给。
  let overview: String?
  let communityRating: Double?
  let officialRating: String?
  /// 图片类型（`Primary`、`Thumb` 等）→ 图片版本标签。
  let imageTags: [String: String]?
  let backdropImageTags: [String]?
  let seriesPrimaryImageTag: String?

  private enum CodingKeys: String, CodingKey {
    case id = "Id"
    case name = "Name"
    case type = "Type"
    case extraType = "ExtraType"
    case localTrailerCount = "LocalTrailerCount"
    case remoteTrailers = "RemoteTrailers"
    case runTimeTicks = "RunTimeTicks"
    case mediaSources = "MediaSources"
    case mediaSourceCount = "MediaSourceCount"
    case partCount = "PartCount"
    case userData = "UserData"
    case indexNumber = "IndexNumber"
    case indexNumberEnd = "IndexNumberEnd"
    case parentIndexNumber = "ParentIndexNumber"
    case seriesName = "SeriesName"
    case locationType = "LocationType"
    case playAccess = "PlayAccess"
    case videoType = "VideoType"
    case mediaContainer = "Container"
    case originalTitle = "OriginalTitle"
    case productionYear = "ProductionYear"
    case providerIDs = "ProviderIds"
    case path = "Path"
    case premiereDate = "PremiereDate"
    case dateCreated = "DateCreated"
    case seriesID = "SeriesId"
    case overview = "Overview"
    case communityRating = "CommunityRating"
    case officialRating = "OfficialRating"
    case imageTags = "ImageTags"
    case backdropImageTags = "BackdropImageTags"
    case seriesPrimaryImageTag = "SeriesPrimaryImageTag"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    name = try? container.decodeIfPresent(String.self, forKey: .name)
    type = try? container.decodeIfPresent(String.self, forKey: .type)
    extraType = try? container.decodeIfPresent(String.self, forKey: .extraType)
    partCount = try? container.decodeIfPresent(Int.self, forKey: .partCount)
    let access = try? container.decode(String.self, forKey: .playAccess)
    var disc = BluRayMetadata(
      originalTitle: try? container.decode(String.self, forKey: .originalTitle),
      year: (try? container.decode(FlexibleString.self, forKey: .productionYear))?.value,
      denied: access.map { $0.lowercased() != "full" } ?? false)
    localTrailerCount = try? container.decode(Int.self, forKey: .localTrailerCount)
    let remote = try? LossyDecodable<RemoteTrailer>.decodeArray(in: container, forKey: .remoteTrailers)
    remoteTrailer = remote?.lazy.compactMap { TrailerVideoID(link: $0.url) }.first
    runTimeTicks = try? container.decodeIfPresent(Int64.self, forKey: .runTimeTicks)
    let sources = try? LossyDecodable<EmbyMediaSource>.decodeArray(in: container, forKey: .mediaSources)
    linkedItemIDs = Set((sources ?? []).compactMap { $0.itemID?.nilIfBlank }).subtracting([id])
    if type == "Movie", (try? container.nestedUnkeyedContainer(forKey: .mediaSources).count) == 1,
      let source = sources?.first, source.itemID == nil || source.itemID == id {
      movieResolution = .init(width: source.mediaStreams.first(where: { $0.streamType == "video" })?.width)
      let countAgrees = !container.contains(.mediaSourceCount) || (try? container.decode(Int.self, forKey: .mediaSourceCount)) == 1
      solePrimarySourceID = source.itemID == id && countAgrees ? source.id.nilIfBlank : nil
    } else {
      solePrimarySourceID = nil
      movieResolution = nil
    }
    if let ticks = runTimeTicks, ticks > 0, let sources {
      playbackRuntimeTicks = EmbyDirectPlay.mainRuntime(for: ticks, in: sources)
    } else {
      playbackRuntimeTicks = runTimeTicks
    }
    userData = try? container.decodeIfPresent([String: JSONValue].self, forKey: .userData)
    indexNumber = try? container.decodeIfPresent(Int.self, forKey: .indexNumber)
    indexNumberEnd = try? container.decodeIfPresent(Int.self, forKey: .indexNumberEnd)
    parentIndexNumber = try? container.decodeIfPresent(Int.self, forKey: .parentIndexNumber)
    seriesName = try? container.decodeIfPresent(String.self, forKey: .seriesName)
    locationType = try? container.decodeIfPresent(String.self, forKey: .locationType)
    providerIDs = try? container.decodeIfPresent([String: String].self, forKey: .providerIDs)
    path = try? container.decodeIfPresent(String.self, forKey: .path)
    if ["movie", "episode"].contains(type?.lowercased() ?? "") {
      disc.hasOrdinarySource = sources?.contains { !$0.isBluRayFolder } == true
      disc.movieRoots = Set((sources ?? []).compactMap(\.discFolder))
      let hint = BluRayHint(path: path, videoType: try? container.decode(String.self, forKey: .videoType))
      if hint.matches(container: try? container.decode(String.self, forKey: .mediaContainer), remote: false),
        let root = DiscPath.root(path, directory: true) { disc.movieRoots.insert(root) }
    }
    discMetadata = disc
    dateCreated = try? container.decodeIfPresent(String.self, forKey: .dateCreated)
    premiereDate = try? container.decodeIfPresent(String.self, forKey: .premiereDate)
    seriesID = try? container.decodeIfPresent(String.self, forKey: .seriesID)
    overview = try? container.decodeIfPresent(String.self, forKey: .overview)
    communityRating = try? container.decodeIfPresent(Double.self, forKey: .communityRating)
    officialRating = try? container.decodeIfPresent(String.self, forKey: .officialRating)
    imageTags = try? container.decodeIfPresent([String: String].self, forKey: .imageTags)
    backdropImageTags = try? container.decodeIfPresent([String].self, forKey: .backdropImageTags)
    seriesPrimaryImageTag = try? container.decodeIfPresent(String.self, forKey: .seriesPrimaryImageTag)
  }

  var playbackPositionTicks: Int64 {
    switch userData?["PlaybackPositionTicks"] {
    case .int(let value): return Int64(value)
    case .double(let value): return Int64(value)
    default: return 0
    }
  }

  /// 这个用户最后一次播放的时间（`UserData.LastPlayedDate`，如 `2025-01-05T12:34:56.1234567Z`）；没有或读不出时为 nil。
  var lastPlayedAt: Date? {
    guard case .string(let text) = userData?["LastPlayedDate"] else { return nil }
    return EmbyDate.parse(text)
  }

  /// 这个用户已看完。读不到时当作没看完。
  var isPlayed: Bool {
    if case .bool(let value) = userData?["Played"] { return value }
    return false
  }

  /// 转成与服务器无关的条目。没有 `Type` 时按 `defaultKind`（剧集列表里的都是单集）。
  /// `image` 按条目 ID、图片类型和版本标签给出图片地址；不传时条目不带图片。
  func serverItem(
    defaultKind: ServerMediaItem.Kind = .other, usesUserData: Bool = true,
    image: ((_ itemID: String, _ type: String, _ tag: String) -> URL?)? = nil
  ) -> ServerMediaItem {
    let kind: ServerMediaItem.Kind
    switch type {
    case "Movie": kind = .movie
    case "Video" where extraType?.nilIfBlank == nil: kind = .video
    case "Series": kind = .series
    case "Episode": kind = .episode
    case nil: kind = defaultKind
    default: kind = .other
    }
    var item = ServerMediaItem(
      id: id,
      kind: kind,
      name: name,
      seriesName: seriesName,
      seasonNumber: parentIndexNumber,
      episodeNumber: indexNumber,
      episodeNumberEnd: indexNumberEnd,
      runtimeSeconds: playbackRuntimeTicks.map(EmbyTicks.seconds),
      resumePositionSeconds: usesUserData ? EmbyTicks.seconds(playbackPositionTicks) : 0,
      played: usesUserData && isPlayed,
      lastPlayedAt: usesUserData ? lastPlayedAt : nil,
      hasFile: locationType?.lowercased() != "virtual",
      externalIDs: ExternalMediaID.normalizedTable(providerIDs),
      path: path,
      premiereDate: premiereDate,
      seriesID: seriesID,
      overview: overview,
      communityRating: communityRating,
      officialRating: officialRating,
      posterURL: posterURL(kind: kind, image: image),
      thumbnailURL: thumbnailURL(kind: kind, image: image))
    item.addedAt = dateCreated.flatMap(EmbyDate.parse)
    if kind == .movie { item.linkedMovieIDs = linkedItemIDs }
    item.movieResolution = movieResolution
    if kind == .movie || kind == .episode || kind == .series { item.discMetadata = discMetadata }
    item.partCount = partCount
    return item
  }

  /// 竖版海报：单集用所属剧的主图，其他用自己的主图。
  private func posterURL(
    kind: ServerMediaItem.Kind, image: ((String, String, String) -> URL?)?
  ) -> URL? {
    guard let image else { return nil }
    if kind == .episode {
      guard let seriesID, let tag = trimmedNonEmpty([seriesPrimaryImageTag]) else { return nil }
      return image(seriesID, "Primary", tag)
    }
    return trimmedNonEmpty([imageTags?["Primary"]]).flatMap { image(id, "Primary", $0) }
  }

  /// 横版图：单集的主图就是这一集的截图；电影用横版缩略图，没有时用第一张背景图。
  private func thumbnailURL(
    kind: ServerMediaItem.Kind, image: ((String, String, String) -> URL?)?
  ) -> URL? {
    guard let image else { return nil }
    if kind == .episode {
      return trimmedNonEmpty([imageTags?["Primary"]]).flatMap { image(id, "Primary", $0) }
    }
    if let tag = trimmedNonEmpty([imageTags?["Thumb"]]) { return image(id, "Thumb", tag) }
    return trimmedNonEmpty([backdropImageTags?.first]).flatMap { image(id, "Backdrop", $0) }
  }
}

nonisolated struct EmbyMediaStream: Decodable, Sendable, Equatable {
  let type: String?
  let codec: String?
  let isDefault: Bool?
  /// ffprobe 给的编码档次，如 `High`、`High 10`、`Main 10`、`Rext`。
  let profile: String?
  let isInterlaced: Bool?
  /// 画面宽度，选版本时比较分辨率用。
  let width: Int?
  /// 以下几项只供起播前显示。`averageFrameRate` 是全片平均值，`realFrameRate` 是流里标的。
  let height: Int?
  let bitDepth: Int?
  let averageFrameRate: Double?
  let realFrameRate: Double?
  /// 码率（比特每秒）。
  let bitRate: Int?
  /// 声道布局，如 `5.1(side)`。
  let channelLayout: String?
  /// HDR 类型：`None`、`Hdr10`、`Hdr10Plus`、`HyperLogGamma`、`DolbyVision`，选版本时不让 HDR 被换掉。
  let extendedVideoType: String?
  /// 流在文件里的序号（`Index`），选轨和上报选轨序号用。
  let index: Int?
  let language: String?
  /// 片源写的轨道标题（`Title`）。
  let title: String?
  let channels: Int?
  /// 字幕轨的强制标记（`IsForced`），如「只在外语对白处显示」的轨。
  let isForced: Bool?
  /// 听障字幕（`IsHearingImpaired`）。
  let isHearingImpaired: Bool?
  /// 外挂字幕文件（`IsExternal`）。内嵌流为 false 或没有这个字段。
  let isExternal: Bool?
  /// Emby 对这条字幕的交付方式（`DeliveryMethod`，如 `External`、`Embed`、`Drop`、`Encode`）。
  let deliveryMethod: String?
  /// 外挂字幕的交付地址（`DeliveryUrl`），相对路径或绝对地址；内嵌流没有。
  let deliveryURL: String?

  init(
    type: String?, codec: String?, isDefault: Bool? = nil, profile: String? = nil, isInterlaced: Bool? = nil,
    width: Int? = nil, extendedVideoType: String? = nil, index: Int? = nil, language: String? = nil,
    title: String? = nil, channels: Int? = nil, isForced: Bool? = nil,
    isHearingImpaired: Bool? = nil, isExternal: Bool? = nil, deliveryMethod: String? = nil,
    deliveryURL: String? = nil, height: Int? = nil, bitDepth: Int? = nil, averageFrameRate: Double? = nil,
    realFrameRate: Double? = nil, bitRate: Int? = nil, channelLayout: String? = nil
  ) {
    self.type = type
    self.codec = codec
    self.isDefault = isDefault
    self.profile = profile
    self.isInterlaced = isInterlaced
    self.width = width
    self.height = height
    self.bitDepth = bitDepth
    self.averageFrameRate = averageFrameRate
    self.realFrameRate = realFrameRate
    self.bitRate = bitRate
    self.channelLayout = channelLayout
    self.extendedVideoType = extendedVideoType
    self.index = index
    self.language = language
    self.title = title
    self.channels = channels
    self.isForced = isForced
    self.isHearingImpaired = isHearingImpaired
    self.isExternal = isExternal
    self.deliveryMethod = deliveryMethod
    self.deliveryURL = deliveryURL
  }

  private enum CodingKeys: String, CodingKey {
    case type = "Type"
    case codec = "Codec"
    case isDefault = "IsDefault"
    case profile = "Profile"
    case isInterlaced = "IsInterlaced"
    case width = "Width"
    case height = "Height"
    case bitDepth = "BitDepth"
    case averageFrameRate = "AverageFrameRate"
    case realFrameRate = "RealFrameRate"
    case bitRate = "BitRate"
    case channelLayout = "ChannelLayout"
    case extendedVideoType = "ExtendedVideoType"
    case index = "Index"
    case language = "Language"
    case title = "Title"
    case channels = "Channels"
    case isForced = "IsForced"
    case isHearingImpaired = "IsHearingImpaired"
    case isExternal = "IsExternal"
    case deliveryMethod = "DeliveryMethod"
    case deliveryURL = "DeliveryUrl"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    type = try? container.decodeIfPresent(String.self, forKey: .type)
    codec = try? container.decodeIfPresent(String.self, forKey: .codec)
    isDefault = try? container.decodeIfPresent(Bool.self, forKey: .isDefault)
    profile = try? container.decodeIfPresent(String.self, forKey: .profile)
    isInterlaced = try? container.decodeIfPresent(Bool.self, forKey: .isInterlaced)
    width = try? container.decodeIfPresent(Int.self, forKey: .width)
    height = try? container.decodeIfPresent(Int.self, forKey: .height)
    bitDepth = try? container.decodeIfPresent(Int.self, forKey: .bitDepth)
    averageFrameRate = try? container.decodeIfPresent(Double.self, forKey: .averageFrameRate)
    realFrameRate = try? container.decodeIfPresent(Double.self, forKey: .realFrameRate)
    bitRate = try? container.decodeIfPresent(Int.self, forKey: .bitRate)
    channelLayout = try? container.decodeIfPresent(String.self, forKey: .channelLayout)
    extendedVideoType = try? container.decodeIfPresent(String.self, forKey: .extendedVideoType)
    index = ServerStream.normalizedIndex(try? container.decodeIfPresent(Int.self, forKey: .index))
    language = try? container.decodeIfPresent(String.self, forKey: .language)
    title = try? container.decodeIfPresent(String.self, forKey: .title)
    channels = try? container.decodeIfPresent(Int.self, forKey: .channels)
    isForced = try? container.decodeIfPresent(Bool.self, forKey: .isForced)
    isHearingImpaired = try? container.decodeIfPresent(Bool.self, forKey: .isHearingImpaired)
    isExternal = try? container.decodeIfPresent(Bool.self, forKey: .isExternal)
    deliveryMethod = try? container.decodeIfPresent(String.self, forKey: .deliveryMethod)
    deliveryURL = try? container.decodeIfPresent(String.self, forKey: .deliveryURL)
  }
}

nonisolated struct EmbyMediaSource: Decodable, Sendable, Equatable {
  private var discHint = BluRayHint()
  var isBluRayFolder: Bool { discHint.matches(container: container, remote: isRemote) }
  var discFolder: DiscPath? {
    guard isBluRayFolder else { return nil }
    return DiscPath.root(discHint.path, directory: true)
  }
  let id: String
  /// 版本名（如「4K HDR」「1080p」），播放设置里的版本选择用它。
  let name: String?
  let container: String?
  let `protocol`: String?
  let isRemoteFlag: Bool?
  /// 仅留在本次 PlaybackInfo 的原始片源中，不能进入条目、选版记忆或日志。
  let directSTRMCandidate: Result<URL, STRMOmission>
  let supportsDirectPlay: Bool?
  let mediaStreams: [EmbyMediaStream]
  private let droppedMediaStreams: Bool
  let versionHint: PlaybackVersionPolicy.Hint
  /// 这个版本的片长。条目上的 `RunTimeTicks` 只对应其中一个版本。
  let runTimeTicks: Int64?
  let size: Int64?
  /// 这个版本对应的条目（多版本时各版本是不同条目），章节截图挂在它上面。
  let itemID: String?
  let chapters: [EmbyChapter]
  /// 服务器按当前用户算出的默认音轨 / 字幕轨序号（`DefaultAudioStreamIndex` / `DefaultSubtitleStreamIndex`）。
  let defaultAudioStreamIndex: Int?
  let defaultSubtitleStreamIndex: Int?

  init(
    id: String, name: String? = nil, container: String?, protocol: String? = "File", mediaStreams: [EmbyMediaStream],
    runTimeTicks: Int64? = nil
  ) {
    self.id = id
    self.name = name
    self.container = container
    self.protocol = `protocol`
    isRemoteFlag = nil
    directSTRMCandidate = .failure(.invalidTarget)
    supportsDirectPlay = nil
    self.mediaStreams = mediaStreams
    droppedMediaStreams = false
    versionHint = .init(name: name, container: container)
    self.runTimeTicks = runTimeTicks
    size = nil
    itemID = nil
    chapters = []
    defaultAudioStreamIndex = nil
    defaultSubtitleStreamIndex = nil
  }

  private enum CodingKeys: String, CodingKey {
    case id = "Id"
    case name = "Name"
    case container = "Container"
    case `protocol` = "Protocol"
    case isRemoteFlag = "IsRemote"
    case requiredHTTPHeaders = "RequiredHttpHeaders"
    case mediaStreams = "MediaStreams"
    case path = "Path"
    case videoType = "VideoType"
    case isoType = "IsoType"
    case supportsDirectPlay = "SupportsDirectPlay"
    case runTimeTicks = "RunTimeTicks"
    case size = "Size"
    case itemID = "ItemId"
    case chapters = "Chapters"
    case defaultAudioStreamIndex = "DefaultAudioStreamIndex"
    case defaultSubtitleStreamIndex = "DefaultSubtitleStreamIndex"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    name = try? container.decodeIfPresent(String.self, forKey: .name)
    let path = try? container.decode(String.self, forKey: .path)
    let format = trimmedNonEmpty([try? container.decode(String.self, forKey: .container)])
    let videoType = try? container.decode(String.self, forKey: .videoType)
    let isoType = try? container.decode(String.self, forKey: .isoType)
    let normalizedFormat = format?.lowercased()
    let isDiscFolder = normalizedFormat == "bluray" || normalizedFormat == "dvd"
    // Emby 未分析过的原盘只有容器或路径。部分服务器分析后把容器填成了盘内的 MPEG-TS。
    let image = ServerMediaSource.discImageFormat(format) ?? ServerMediaSource.discImageFormat(inPath: path)
      ?? ServerMediaSource.discImageFormat(videoType)
      ?? (["bluray", "dvd"].contains(isoType?.lowercased() ?? "") ? "iso" : nil)
    // 文件夹保持原类型，STRM 的 Path 只是链接目标。镜像保留取流所需的格式后缀。
    self.container = isDiscFolder || normalizedFormat == "strm" ? format : image ?? format
    let link = path?.contains("://") == true || path?.lowercased().hasSuffix(".strm") == true
    discHint = BluRayHint(rawName: name, videoType: videoType, image: image != nil, link: link)
    if discHint.matches(container: self.container, remote: false) { discHint.path = DiscPath(path)?.value }
    versionHint = .init(name: name, container: self.container, path: path)
    supportsDirectPlay = try? container.decode(Bool.self, forKey: .supportsDirectPlay)
    self.protocol = try? container.decodeIfPresent(String.self, forKey: .protocol)
    isRemoteFlag = try? container.decodeIfPresent(Bool.self, forKey: .isRemoteFlag)
    // 已解析的 STRM 常被标成 mkv。附加头和不明格式的鉴权要求留给 Emby 自己处理。
    let noHeaders: Bool
    do {
      noHeaders = try container.decodeIfPresent([String: String].self, forKey: .requiredHTTPHeaders)?.isEmpty ?? true
    } catch {
      noHeaders = false
    }
    let transport = self.protocol?.nilIfBlank?.lowercased()
    let http = transport == "http" || transport == "https"
    if !noHeaders {
      directSTRMCandidate = .failure(.requiredHeaders)
    } else if supportsDirectPlay == false {
      directSTRMCandidate = .failure(.directPlayDisabled)
    } else if let path, http || (transport == nil && (isRemoteFlag == true || normalizedFormat == "strm")),
      let url = Self.directSTRMURL(path) {
      directSTRMCandidate = .success(url)
    } else {
      directSTRMCandidate = .failure(.invalidTarget)
    }
    let streams = try? container.decodeIfPresent([LossyDecodable<EmbyMediaStream>].self, forKey: .mediaStreams)
    mediaStreams = streams?.compactMap(\.value) ?? []
    // 尾部流损坏时，剩余流仍可能恰好连号。保留这条信息，不改变选轨使用的位置。
    droppedMediaStreams = mediaStreams.count != (streams?.count ?? 0)
    runTimeTicks = try? container.decodeIfPresent(Int64.self, forKey: .runTimeTicks)
    size = try? container.decodeIfPresent(Int64.self, forKey: .size)
    itemID = try? container.decodeIfPresent(String.self, forKey: .itemID)
    defaultAudioStreamIndex = ServerStream.normalizedIndex(
      try? container.decodeIfPresent(Int.self, forKey: .defaultAudioStreamIndex))
    // 字幕默认轨保留原始值：nil = 服务器没给，-1 = 服务器表示关闭字幕，>=0 = 流序号。
    defaultSubtitleStreamIndex = try? container.decodeIfPresent(Int.self, forKey: .defaultSubtitleStreamIndex)
    chapters = EmbyChapter.decodeList(in: container, forKey: .chapters)
  }

  var isISO: Bool { ServerMediaSource.discImageFormat(container) != nil }
  var isUnresolvedSTRM: Bool { container?.lowercased() == "strm" }
  /// 远端片源：显式声明 `IsRemote: true`，或 `Protocol` 非 `File` 时视为远端。
  /// 两者均缺失时按本地处理，避免老版本或稀疏回包误触发 STRM 文案与本地降权。
  var isRemote: Bool {
    if isRemoteFlag == true { return true }
    return trimmedNonEmpty([self.protocol]).map { $0.lowercased() != "file" } ?? false
  }

  /// 转成与服务器无关的片源：能否直连在这里按 Emby 的数据算好。
  /// `chapterImage` 按条目 ID、章节序号和版本标签给出章节截图地址；不传时章节不带截图。
  /// 缺少 `ItemId` 时，只有单版本响应能用主条目的编号读取分段和章节截图。
  /// 外挂字幕的最终准入由调用方给的 `playableExternalSubtitlePositions` 决定：解析交付地址需要服务器地址和密钥，
  /// 只有连接层知道。不传时按静态格式判断（测试和预览用）。
  func serverSource(
    fallbackItemID: String? = nil, chapterImage: ((_ itemID: String, _ index: Int, _ tag: String) -> URL?)? = nil,
    playableExternalSubtitlePositions: Set<Int>? = nil, usesUserData: Bool = true
  ) -> ServerMediaSource {
    let unsupported = EmbyDirectPlay.unsupportedReason(self)
    let video = mediaStreams.first { $0.streamType == "video" }
    let version = PlaybackVersionPolicy.versionName(
      name: name, container: container, width: video?.width, range: video?.dynamicRange)
    let ownerID = trimmedNonEmpty([itemID, fallbackItemID])
    var result = ServerMediaSource(
      id: id, itemID: ownerID, name: version.name,
      container: container, unsupportedReason: unsupported,
      isRemote: isRemote,
      supportsDirectPlay: supportsDirectPlay,
      runtimeSeconds: runTimeTicks.map(EmbyTicks.seconds), fileSize: size,
      chapters: EmbyChapter.serverChapters(chapters, itemID: ownerID, image: chapterImage),
      markers: markers,
      streams: mediaStreams.map {
        ServerStream(index: $0.index, type: $0.streamType, isExternal: $0.isExternal == true)
      },
      droppedMediaStreams: droppedMediaStreams,
      tracks: tracks(playableExternalSubtitlePositions: playableExternalSubtitlePositions),
      defaultAudioStreamIndex: usesUserData ? defaultAudioStreamIndex : nil,
      defaultSubtitleStreamIndex: usesUserData ? defaultSubtitleStreamIndex : nil, versionHint: versionHint,
      versionLabel: version.label, videoWidth: video?.width, dynamicRange: video?.dynamicRange,
      video: video.map {
        .init(
          codec: $0.codec, width: $0.width, height: $0.height, bitDepth: $0.bitDepth,
          frameRate: [$0.averageFrameRate, $0.realFrameRate].compactMap { $0 }.first { $0.isFinite && $0 > 0 },
          bitrate: $0.bitRate, isInterlaced: $0.isInterlaced)
      })
    result.discHint = discHint
    return result
  }

  /// 片头、片尾标记：`IntroStart` 与它后面最近的 `IntroEnd` 配成片头区间，只有起点时终点为空；
  /// `CreditsStart` 出片尾标记，终点为空。Emby 把检测结果也放在章节列表里，顺序不保证，先按起点排序。
  var markers: [PlaybackMarker] {
    let ordered = chapters.filter { $0.startPositionTicks != nil }
      .sorted { ($0.startPositionTicks ?? 0) < ($1.startPositionTicks ?? 0) }
    var result: [PlaybackMarker] = []
    var introStart: Double?
    for chapter in ordered {
      guard let ticks = chapter.startPositionTicks else { continue }
      let seconds = EmbyTicks.seconds(ticks)
      switch chapter.markerType {
      case "IntroStart":
        // 上一段片头还没等到终点就开始下一段：前一段按没有终点处理。
        if let start = introStart {
          result.append(PlaybackMarker(kind: .intro, startSeconds: start, endSeconds: nil))
        }
        introStart = seconds
      case "IntroEnd":
        if let start = introStart {
          result.append(
            PlaybackMarker(kind: .intro, startSeconds: start, endSeconds: seconds > start ? seconds : nil))
          introStart = nil
        }
      case "CreditsStart":
        result.append(PlaybackMarker(kind: .credits, startSeconds: seconds, endSeconds: nil))
      default:
        break
      }
    }
    if let start = introStart {
      result.append(PlaybackMarker(kind: .intro, startSeconds: start, endSeconds: nil))
    }
    // 没等到终点的片头在循环结束后才补上，可能排到片尾后面；按起点排一次，保证顺序稳定。
    return result.sorted { $0.startSeconds < $1.startSeconds }
  }

  /// 这个版本的音轨和字幕轨。内嵌字幕轨全部保留：播放器本来就会列出它们，对上服务器默认轨和上报序号也要靠它们；外挂字幕只留引擎能播的。`playableExternalSubtitlePositions` 是连接层
  /// 已经解析出交付地址的外挂字幕在 `mediaStreams` 里的位置，保证片源轨道和播放载荷用同一份准入结果。
  func tracks(playableExternalSubtitlePositions: Set<Int>? = nil) -> [ServerTrack] {
    mediaStreams.enumerated().compactMap { position, stream in
      let title = trimmedNonEmpty([stream.title])
      switch stream.streamType {
      case "audio":
        guard stream.isExternal != true else { return nil }
        return ServerTrack(
          kind: .audio, serverStreamIndex: stream.index, position: position, codec: stream.codec,
          language: stream.language, title: title, channels: stream.channels,
          isDefault: stream.isDefault ?? false, isForced: stream.isForced,
          isHearingImpaired: stream.isHearingImpaired, isExternal: false, profile: stream.profile,
          channelLayout: stream.channelLayout, bitrate: stream.bitRate)
      case "subtitle":
        if stream.isExternal == true {
          guard stream.isPlayableExternalSubtitle,
            playableExternalSubtitlePositions?.contains(position) ?? true
          else { return nil }
        }
        return ServerTrack(
          kind: .subtitle, serverStreamIndex: stream.index, position: position, codec: stream.codec,
          language: stream.language, title: title, channels: stream.channels,
          isDefault: stream.isDefault ?? false, isForced: stream.isForced,
          isHearingImpaired: stream.isHearingImpaired, isExternal: stream.isExternal == true)
      default:
        return nil
      }
    }
  }
}

/// Emby 的外挂字幕能不能交给应用内播放器：引擎认哪些格式，以及这些格式的 `formatHint` 怎么给。
nonisolated enum EmbySubtitleFormat {
  /// 编码名或交付地址的后缀 → 交给引擎的 `formatHint`。引擎不支持的格式返回 nil，这条字幕就不列出来。
  /// PGS 必须给 `"sup"`：引擎只认 `sup` 这个扩展名，给 `"pgssub"` 会落到 `subrip` 当文字字幕解。
  static func hint(codec: String?, deliveryURL: String?) -> String? {
    let codecName = codec?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    switch codecName {
    case "subrip", "srt": return "srt"
    case "ass": return "ass"
    case "ssa": return "ssa"
    case "webvtt", "vtt": return "vtt"
    case "pgssub", "pgs", "hdmv_pgs_subtitle", "sup": return "sup"
    case "": break
    // 编码名认得但不支持（sub / dvdsub / smi 等）：不再拿地址后缀猜，免得把错格式交给引擎。
    default: return nil
    }
    guard let path = deliveryURL?.split(separator: "?", maxSplits: 1).first.map(String.init) else { return nil }
    let fileExtension = (path as NSString).pathExtension.lowercased()
    if fileExtension == "pgs" { return "sup" }
    return ["srt", "ass", "ssa", "vtt", "sup"].contains(fileExtension) ? fileExtension : nil
  }
}

extension EmbyMediaStream {
  /// 去掉空白、转小写的流类型（`video` / `audio` / `subtitle`）。
  nonisolated var streamType: String? {
    let value = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    return value.isEmpty ? nil : value
  }

  /// 菜单、原盘优先和整剧偏好共用同一份识别结果，未探测的画面不能当作 SDR。
  nonisolated var dynamicRange: PlaybackVersionPolicy.DynamicRange? {
    switch extendedVideoType?.lowercased() {
    case "none": .sdr
    case "hdr": .hdr
    case "hdr10": .hdr10
    case "hdr10plus": .hdr10Plus
    case "hyperloggamma": .hlg
    case "dolbyvision": .dolbyVision
    default: nil
    }
  }

  /// 标成外挂的字幕流，不管能不能播。
  nonisolated var isExternalSubtitle: Bool {
    streamType == "subtitle" && isExternal == true
  }

  /// 外挂字幕流且引擎能播：有 `IsExternal`，声明了 `DeliveryMethod` 时必须为 `External`，
  /// 有交付地址且格式在白名单里。
  /// 不能只看有没有 `DeliveryUrl` 或 `DeliveryMethod == External`：Emby 开「边播边提取内嵌字幕」或未声明内嵌编码时
  /// 会给内嵌流也发交付地址，那些流播放器自己会列出来，再注册一遍会出现重复的字幕轨。
  nonisolated var isPlayableExternalSubtitle: Bool {
    guard isExternalSubtitle else { return false }
    if let method = trimmedNonEmpty([deliveryMethod]), method.lowercased() != "external" {
      return false
    }
    guard let deliveryURL = trimmedNonEmpty([deliveryURL]),
      EmbySubtitleFormat.hint(codec: codec, deliveryURL: deliveryURL) != nil
    else { return false }
    return true
  }
}

nonisolated struct EmbyChapter: Decodable, Sendable, Equatable {
  let name: String?
  let startPositionTicks: Int64?
  /// `Chapter` 是普通章节；Emby 4.8 起片头片尾检测的结果也以 `IntroStart`、`IntroEnd`、`CreditsStart` 放在这里。
  let markerType: String?
  /// 章节截图的序号；老版本 Emby 不给，这时按在列表里的位置（解码片源时补上）。
  var chapterIndex: Int?
  /// 章节截图的版本标签；媒体库没开「提取章节图片」时没有。
  let imageTag: String?

  private enum CodingKeys: String, CodingKey {
    case name = "Name"
    case startPositionTicks = "StartPositionTicks"
    case markerType = "MarkerType"
    case chapterIndex = "ChapterIndex"
    case imageTag = "ImageTag"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try? container.decodeIfPresent(String.self, forKey: .name)
    startPositionTicks = try? container.decodeIfPresent(Int64.self, forKey: .startPositionTicks)
    markerType = try? container.decodeIfPresent(String.self, forKey: .markerType)
    chapterIndex = try? container.decodeIfPresent(Int.self, forKey: .chapterIndex)
    imageTag = try? container.decodeIfPresent(String.self, forKey: .imageTag)
  }

  static func decodeList<Key>(in container: KeyedDecodingContainer<Key>, forKey key: Key) -> [EmbyChapter] {
    // 没有 `ChapterIndex` 时截图序号按服务器列表里的位置，要在丢掉读不出的条目之前记下。
    let chapters = try? container.decodeIfPresent([LossyDecodable<EmbyChapter>].self, forKey: key)
    return (chapters ?? []).enumerated().compactMap { offset, entry in
      entry.value.map { chapter in
        var chapter = chapter
        chapter.chapterIndex = chapter.chapterIndex ?? offset
        return chapter
      }
    }
  }

  /// 只取普通章节。Emby 把片头、片尾检测的标记（`IntroStart`、`CreditsStart` 等）也放在章节列表里，它们不是章节。
  static func serverChapters(_ chapters: [EmbyChapter], itemID: String?, image: ((String, Int, String) -> URL?)?) -> [ServerChapter] {
    chapters.compactMap { chapter in
      guard chapter.markerType == nil || chapter.markerType == "Chapter", let ticks = chapter.startPositionTicks
      else { return nil }
      let imageURL = trimmedNonEmpty([chapter.imageTag]).flatMap { tag in
        itemID.flatMap { id in chapter.chapterIndex.flatMap { image?(id, $0, tag) } }
      }
      return ServerChapter(name: chapter.name, startSeconds: EmbyTicks.seconds(ticks), imageURL: imageURL)
    }
  }
}

/// 只有分卷响应需要条目级章节。一个条目含有多个片源时，不能预判实际取流会选中哪一个。
nonisolated struct EmbyAdditionalPart: Decodable, Sendable {
  let item: EmbyItem
  private var sourceChapters: [EmbyChapter] = []
  private var itemChapters: [EmbyChapter] = []
  private var sourceID: String?

  private enum CodingKeys: String, CodingKey {
    case chapters = "Chapters"
    case sources = "MediaSources"
    case count = "MediaSourceCount"
  }

  init(from decoder: Decoder) throws {
    item = try EmbyItem(from: decoder)
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    if let count = try? fields.decode(Int.self, forKey: .count), count > 1 { return }
    guard let sources = try? (fields.decodeIfPresent([EmbyMediaSource].self, forKey: .sources) ?? []),
      sources.count <= 1 else { return }
    if let source = sources.first {
      guard source.itemID == nil || source.itemID == item.id else { return }
      sourceID = source.id.nilIfBlank
      sourceChapters = source.chapters
    }
    itemChapters = EmbyChapter.decodeList(in: fields, forKey: .chapters)
  }

  func part(usesUserData: Bool, image: @escaping (String, Int, String) -> URL?) -> PlaybackPart {
    var result = PlaybackPart(item.serverItem(usesUserData: usesUserData))
    let source = EmbyChapter.serverChapters(sourceChapters, itemID: item.id, image: image)
    let chapters = PlaybackChapters.preferredServerList(source, duration: result.runtimeSeconds) {
      EmbyChapter.serverChapters(itemChapters, itemID: item.id, image: image)
    }
    result.chapterPreview = .init(sourceID: sourceID, server: chapters)
    return result
  }
}

nonisolated struct EmbyPlaybackInfo: Decodable, Sendable {
  let mediaSources: [EmbyMediaSource]
  /// 解码时丢弃损坏的版本后，剩下一项也不能认定它属于主条目。
  let hasSingleSource: Bool
  let explicitlyEmptySources: Bool
  let playSessionID: String?
  let errorCode: String?

  private enum CodingKeys: String, CodingKey {
    case mediaSources = "MediaSources"
    case playSessionID = "PlaySessionId"
    case errorCode = "ErrorCode"
  }

  /// `MediaSources` 读不到有效列表时报告解码失败；有 Emby 错误码则交给调用方报告。
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    playSessionID = try? container.decodeIfPresent(String.self, forKey: .playSessionID)
    errorCode = try? container.decodeIfPresent(String.self, forKey: .errorCode)
    let count = try? container.nestedUnkeyedContainer(forKey: .mediaSources).count
    hasSingleSource = count == 1
    explicitlyEmptySources = count == 0
    do {
      mediaSources = try LossyDecodable<EmbyMediaSource>.decodeArray(in: container, forKey: .mediaSources)
    } catch where errorCode?.isEmpty == false {
      mediaSources = []
    }
  }
}

/// Emby 列表接口的分页结构（`/Shows/{id}/Episodes` 等）。
/// 只有确实读到 `Items: []` 才是空列表。部分条目坏掉时保留能读到的条目。
nonisolated struct EmbyItemsPage: Decodable, Sendable {
  let items: [EmbyItem]
  let rawCount: Int
  let total: Int?

  private enum CodingKeys: String, CodingKey { case items = "Items", total = "TotalRecordCount" }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    items = try LossyDecodable<EmbyItem>.decodeArray(in: container, forKey: .items)
    rawCount = (try? container.nestedUnkeyedContainer(forKey: .items).count) ?? items.count
    total = try? container.decode(Int.self, forKey: .total)
  }
}

/// `Library/SelectableMediaFolders` 里的一个媒体库：`Id` 用来刷新这个媒体库，`SubFolders` 的 `Path` 是 Emby 看到的文件夹。
/// MoviePilot 叫 Emby 刷新时按这个接口找媒体库。
nonisolated struct EmbyMediaFolder: Decodable, Sendable {
  let id: String
  let paths: [String]

  private enum CodingKeys: String, CodingKey {
    case id = "Id"
    case subFolders = "SubFolders"
  }

  private struct SubFolder: Decodable, Sendable {
    let path: String?
    private enum CodingKeys: String, CodingKey { case path = "Path" }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    guard let id = trimmedNonEmpty([try container.decode(String.self, forKey: .id)]) else {
      throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "媒体库没有 ID")
    }
    self.id = id
    // 文件夹读不出时这个媒体库还能整库刷新，只是按路径找不到它。
    let subFolders = (try? container.decodeIfPresent([LossyDecodable<SubFolder>].self, forKey: .subFolders)) ?? nil
    paths = (subFolders ?? []).compactMap { $0.value?.path.flatMap { trimmedNonEmpty([$0]) } }
  }

  /// 整份列表：个别媒体库读不出时丢掉它，其余照常用。
  static func list(from decoder: Decoder) throws -> [EmbyMediaFolder] {
    var container = try decoder.unkeyedContainer()
    var folders: [EmbyMediaFolder] = []
    var count = 0
    while !container.isAtEnd {
      count += 1
      if let folder = try container.decode(LossyDecodable<EmbyMediaFolder>.self).value { folders.append(folder) }
    }
    guard count == 0 || !folders.isEmpty else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "媒体库全部无法解码"))
    }
    return folders
  }
}

/// `Library/VirtualFolders` 里的一个媒体库：文件夹和单集的元数据来源（要管理员权限的密钥）。
/// 单集对应据此判断服务器上的单集资料是不是从 TMDB 来的（见 `MediaLibraryProfile`）。
nonisolated struct EmbyVirtualFolder: Decodable, Sendable {
  let profile: MediaLibraryProfile

  private enum CodingKeys: String, CodingKey {
    case locations = "Locations"
    case libraryOptions = "LibraryOptions"
  }

  private struct Options: Decodable, Sendable {
    let paths: [String]
    let episodeFetchers: [String]?

    private enum CodingKeys: String, CodingKey {
      case pathInfos = "PathInfos"
      case typeOptions = "TypeOptions"
    }

    private struct PathInfo: Decodable, Sendable {
      let path: String?
      private enum CodingKeys: String, CodingKey { case path = "Path" }
    }

    private struct TypeOption: Decodable, Sendable {
      let type: String?
      let fetchers: [String]?
      private enum CodingKeys: String, CodingKey {
        case type = "Type"
        case fetchers = "MetadataFetchers"
      }
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let infos = (try? container.decodeIfPresent([LossyDecodable<PathInfo>].self, forKey: .pathInfos)) ?? nil
      paths = (infos ?? []).compactMap { $0.value?.path.flatMap { trimmedNonEmpty([$0]) } }
      let types = (try? container.decodeIfPresent([LossyDecodable<TypeOption>].self, forKey: .typeOptions)) ?? nil
      // 单集这一项读不出时按没有处理：服务器用默认来源，含 TMDB。
      episodeFetchers = (types ?? []).compactMap(\.value).first { $0.type == "Episode" }?.fetchers
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let locations = (try? container.decodeIfPresent([LossyDecodable<String>].self, forKey: .locations)) ?? nil
    let options = (try? container.decodeIfPresent(Options.self, forKey: .libraryOptions)) ?? nil
    var paths: [String] = []
    for path in (locations ?? []).compactMap({ $0.value.flatMap { trimmedNonEmpty([$0]) } }) + (options?.paths ?? [])
    where !paths.contains(path) {
      paths.append(path)
    }
    profile = MediaLibraryProfile(paths: paths, episodeFetchers: options?.episodeFetchers)
  }
}

/// `Library/VirtualFolders` 的回包（顶层是数组）。个别媒体库读不出时丢掉它：它的文件找不到所属的库，按来源不明处理。
nonisolated struct EmbyVirtualFolderList: Decodable, Sendable {
  let profiles: [MediaLibraryProfile]

  private enum CodingKeys: String, CodingKey { case items = "Items" }

  /// `Library/VirtualFolders/Query` 回 `{"Items": [...]}`，`Library/VirtualFolders` 回顶层数组，两种都认。
  init(from decoder: Decoder) throws {
    if let keyed = try? decoder.container(keyedBy: CodingKeys.self) {
      try self.init(items: keyed.superDecoder(forKey: .items))
    } else {
      try self.init(items: decoder)
    }
  }

  private init(items decoder: Decoder) throws {
    var container = try decoder.unkeyedContainer()
    var profiles: [MediaLibraryProfile] = []
    while !container.isAtEnd {
      if let folder = try container.decode(LossyDecodable<EmbyVirtualFolder>.self).value { profiles.append(folder.profile) }
    }
    self.profiles = profiles
  }
}

/// `Library/SelectableMediaFolders` 的回包（顶层是数组）。
nonisolated struct EmbyMediaFolderList: Decodable, Sendable {
  let folders: [EmbyMediaFolder]

  init(from decoder: Decoder) throws {
    folders = try EmbyMediaFolder.list(from: decoder)
  }
}

// MARK: - 直接播放判定

/// 应用内播放都直连原文件，Emby 不转码、不重新封装，统一由应用内播放器（AetherEngine）播放。
nonisolated enum EmbyDirectPlay {
  struct Selection: Equatable, Sendable {
    let source: EmbyMediaSource
    /// 流地址扩展名，帮助播放器识别容器
    let fileExtension: String?
    let choice: PlaybackVersionPolicy.Choice
  }

  typealias Unsupported = PlaybackUnsupported

  /// 条目时长归不归自动选中的版本，规则见 `PlaybackVersionPolicy.itemRuntimeUse`：
  /// 是花絮的时长时换成选中版本的片长，选中版本没有片长（如未探测的原盘）时保留未知。
  static func mainRuntime(for ticks: Int64, in sources: [EmbyMediaSource]) -> Int64? {
    // 快路径：条目时长对不上任何标注花絮的版本时规则必然照常用条目时长，不必为每个条目跑一遍选版。
    guard sources.contains(where: { $0.runTimeTicks == ticks && $0.versionHint == .extra }) else { return ticks }
    let selected = try? choose(from: sources).get().source.runTimeTicks
    let use = PlaybackVersionPolicy.itemRuntimeUse(
      EmbyTicks.seconds(ticks), selected: selected.map(EmbyTicks.seconds),
      in: sources.map { ($0.runTimeTicks.map(EmbyTicks.seconds), $0.versionHint, unsupportedReason($0)) })
    switch use {
    case .item: return ticks
    case .selected: return selected
    case .unknown: return nil
    }
  }

  static func select(
    from sources: [EmbyMediaSource], preference: PlaybackVersionPolicy.Preference = .automatic,
    excluding: Set<String> = [], firstDiscID: String? = nil
  ) -> Result<Selection, Unsupported> {
    choose(from: sources, preference: preference, excluding: excluding, firstDiscID: firstDiscID).map { selection in
      if selection.choice.reason == .hardware {
        Logger.info("[Playback] 默认版本需要软件解码，改播同一剪辑的硬件解码版本 \(selection.source.id)")
      }
      return selection
    }
  }

  private static func choose(
    from sources: [EmbyMediaSource], preference: PlaybackVersionPolicy.Preference = .automatic,
    excluding: Set<String> = [], firstDiscID: String? = nil
  ) -> Result<Selection, Unsupported> {
    let candidates = sources.map { source in
      let video = source.mediaStreams.first { $0.type?.lowercased() == "video" }
      return PlaybackVersionPolicy.Candidate(
        id: source.id, seconds: source.runTimeTicks.map(EmbyTicks.seconds), hint: source.versionHint,
        isRemote: source.isRemote, isISO: source.isISO, isUnresolvedSTRM: source.isUnresolvedSTRM,
        width: video?.width, range: video?.dynamicRange, rangeKey: video?.extendedVideoType?.lowercased(),
        // Emby 直连沿用既有选版规则，只有明确标记隔行才按隔行处理。
        decode: PlaybackVersionPolicy.videoDecode(
          codec: video?.codec, profile: video?.profile, isInterlaced: video?.isInterlaced ?? false),
        unsupported: unsupportedReason(source))
    }
    return PlaybackVersionPolicy.choose(from: candidates, preference: preference, excluding: excluding, firstDiscID: firstDiscID).map { choice in
      let source = sources[choice.index]
      return Selection(source: source, fileExtension: streamExtension(source), choice: choice)
    }
  }

  /// 不向片源 Path 发送请求。远程文件也由 Emby 读取，交付时可能已恢复可用。
  fileprivate static func unsupportedReason(_ source: EmbyMediaSource) -> Unsupported? {
    trimmedNonEmpty([source.id]) == nil ? .noSource : nil
  }

  private static func streamExtension(_ source: EmbyMediaSource) -> String? {
    source.isUnresolvedSTRM ? nil : PlaybackVersionPolicy.fileExtension(for: source.container ?? "")
  }
}

/// Emby 的时间单位 tick 为 100 纳秒。
nonisolated enum EmbyTicks {
  static let perSecond: Double = 10_000_000

  static func from(seconds: Double) -> Int { Int(seconds * perSecond) }
  static func seconds(_ ticks: Int64) -> Double { Double(ticks) / perSecond }
}

/// Emby/Jellyfin 的时间（ISO 8601，小数秒常有 7 位，系统的解析器认不了那么多位）：去掉小数秒再按 UTC 解析，小数秒另加上。
/// 没写时区的按 UTC。
nonisolated enum EmbyDate {
  static func parse(_ text: String) -> Date? {
    var value = text.trimmingCharacters(in: .whitespaces)
    var fraction = 0.0
    if let dot = value.firstIndex(of: ".") {
      let digits = value[value.index(after: dot)...].prefix { $0.isNumber }
      fraction = Double("0." + digits) ?? 0
      value.removeSubrange(dot..<value.index(dot, offsetBy: digits.count + 1))
    }
    if value.count == 19 { value += "Z" }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: value).map { $0.addingTimeInterval(fraction) }
  }
}
