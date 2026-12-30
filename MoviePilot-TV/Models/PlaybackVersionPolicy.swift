import Foundation

/// 只比较同一条目可播放的版本。片长差异可用于提示，改变播放和观看记录则需要明确标注。
nonisolated enum PlaybackVersionPolicy {
  /// 编号只在完整响应里唯一时才能跨请求定位。不可播的同号项也会使编号产生歧义。
  struct UniqueIDs: Sendable {
    private let indices: [String: Int]

    init(ids: [String]) {
      indices = Dictionary(grouping: ids.indices, by: { ids[$0] }).compactMapValues {
        $0.count == 1 ? $0.first : nil
      }
    }

    init(_ sources: [ServerMediaSource]) {
      self.init(ids: sources.map(\.id))
    }

    subscript(_ id: String) -> Int? { id.nilIfBlank == nil ? nil : indices[id] }
  }

  /// 当次指定的版本必须命中，历史选择仅在仍可播放且属于正片时优先。
  /// `fallback` 是首帧前自动换上的版本：同样必须命中，但不是用户选择，不写选版记忆。
  enum Preference: Equatable, Sendable {
    case automatic
    case remembered(String)
    case manual(String)
    case fallback(String)
  }

  /// 与版本菜单共用宽度分档。未探测的片源不落入最低档。
  enum Resolution: String, Codable, Sendable {
    case uhd, fullHD, hd, lower

    init?(width: Int?) {
      guard let width, width > 0 else { return nil }
      switch width {
      case 3800...: self = .uhd
      case 1900...: self = .fullHD
      case 1280...: self = .hd
      default: self = .lower
      }
    }

    var menuLabel: String? {
      switch self {
      case .uhd: "4K"
      case .fullHD: "1080p"
      case .hd: "720p"
      case .lower: nil
      }
    }
  }

  enum DynamicRange: String, Codable, Sendable {
    case sdr, hdr, hdr10, hdr10Plus, hlg, dolbyVision
  }

  /// 版本备注与容器、文件名分开处理。Emby 自动拼出的刮削编号和格式后缀不当作备注。
  private static func versionLabel(name: String?, container: String?) -> String? {
    let isImage = ServerMediaSource.discImageFormat(container) != nil
    let raw = trimmedNonEmpty([name])
    let parts = raw?.components(separatedBy: " - ") ?? []
    let lastPart = trimmedNonEmpty([parts.last])
    let isBluRayFolder = container?.lowercased() == "bluray"
    // Emby 会给光盘源末尾拼 `/ISO`、`/Bluray`，先剥离格式标记，再判断剩余部分是否为可读版本名。
    let stripped: String? = lastPart.flatMap { value in
      if isImage {
        let cleaned = value.replacingOccurrences(of: #"(?i)/(iso|img|udf)$"#, with: "", options: .regularExpression)
        let trimmed = trimmedNonEmpty([cleaned])
        return ServerMediaSource.discImageFormat(trimmed) != nil ? nil : trimmed
      }
      if isBluRayFolder {
        let cleaned = value.replacingOccurrences(of: #"(?i)/bluray$"#, with: "", options: .regularExpression)
        let trimmed = trimmedNonEmpty([cleaned])
        return trimmed?.lowercased() == "bluray" ? nil : trimmed
      }
      return value
    }
    let isGeneratedID = stripped?.range(
      of: #"(?i)^(?:(?:tmdb|tvdb)id-\d+|imdbid-(?:tt)?\d+|\d+)$"#, options: .regularExpression) != nil
    let label = isGeneratedID ? nil : stripped
    // 单段里带「(年份)」通常是 Emby 未裁掉的完整片名（如「电影 (2025)/ISO」），不当作版本备注。
    let isFullTitle = parts.count == 1 && label?.range(of: #"\(\d{4}\)$"#, options: .regularExpression) != nil
    return isFullTitle && (isImage || isBluRayFolder) ? nil : label
  }

  static func versionName(
    name: String?, container: String?, width: Int?, range: DynamicRange?
  ) -> (name: String?, label: String?) {
    let label = versionLabel(name: name, container: container)
    if let image = ServerMediaSource.discImageFormat(container) {
      let format = "原盘 \(image.uppercased())"
      return (label.map { "\($0) · \(format)" } ?? format, label)
    }
    let isBluRayFolder = container?.lowercased() == "bluray"
    if let label { return (isBluRayFolder ? "\(label) · 蓝光" : label, label) }

    let resolution = Resolution(width: width)?.menuLabel
    let hdr: String? = switch range {
    case .dolbyVision: "杜比视界"
    case .sdr, nil: nil
    default: "HDR"
    }
    let format = isBluRayFolder ? "蓝光" : container.map { fileExtension(for: $0).uppercased() }
    return ([resolution, hdr, format].compactMap { $0 }.joined(separator: " ").nilIfBlank, nil)
  }

  static func fileExtension(for container: String) -> String {
    // Emby 可能返回 ffprobe 的格式名，例如 `mov,mp4,m4a,3gp,3g2,mj2`、`matroska,webm`。
    let containerNames = container
      .lowercased()
      .split(separator: ",")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    if containerNames.contains(where: { $0 == "matroska" || $0 == "mkv" }) { return "mkv" }
    if containerNames.contains("mp4") { return "mp4" }
    let candidate = containerNames.first ?? ""
    let allowed = CharacterSet.alphanumerics
    guard !candidate.isEmpty, candidate.unicodeScalars.allSatisfy(allowed.contains) else {
      return "mkv"
    }
    return candidate
  }

  /// 跨集只保留可比较的特征。菜单补出的容器、分辨率和原盘提示不参与标签匹配。
  struct SeriesPreference: Equatable, Codable, Sendable {
    let label: String?
    let isISO: Bool
    let resolution: Resolution?
    let dynamicRange: DynamicRange?

    init(_ source: ServerMediaSource) {
      label = source.versionLabel?.nilIfBlank
      isISO = ServerMediaSource.discImageFormat(source.container) != nil
      resolution = Resolution(width: source.videoWidth)
      dynamicRange = source.dynamicRange
    }

    /// 标签必须唯一。重名或未命中时在全部正片中比较完整的三项特征，未知画质不能互相印证。
    func match(in sources: [ServerMediaSource]) -> String? {
      let candidates = PlaybackVersionPolicy.seriesCandidates(sources)
      if let label {
        let matches = candidates.filter { $0.versionLabel?.nilIfBlank == label }
        if matches.count == 1 { return matches[0].id }
      }
      guard let resolution, let dynamicRange else { return nil }
      let matches = candidates.filter { source in
        let other = SeriesPreference(source)
        return other.isISO == isISO && other.resolution == resolution && other.dynamicRange == dynamicRange
      }
      return matches.count == 1 ? matches[0].id : nil
    }
  }

  static func seriesCandidates(_ sources: [ServerMediaSource]) -> [ServerMediaSource] {
    let unique = UniqueIDs(sources)
    return playable(sources).compactMap { _, source, role in
      guard role == .regular, source.versionHint != .extra, unique[source.id] != nil else { return nil }
      return source
    }
  }

  enum Hint: Sendable {
    case ordinary, part, extra

    init(name: String?, container: String?, path: String? = nil, ignoringDisc: Bool = false) {
      // 只看文件名，不让上级目录、地址参数或服务器的条目 ID 参与识别。
      let file = path?.split(whereSeparator: { $0 == "?" || $0 == "#" }).first?
        .split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
      let labels = [name, file].compactMap { $0?.lowercased() }
      let hasPartLabel = labels.contains {
        $0.range(of: Self.partPattern, options: .regularExpression) != nil
          || (!ignoringDisc && $0.range(of: Self.discPattern, options: .regularExpression) != nil)
      }
      let hasExtraLabel = labels.contains { $0.range(of: Self.extraPattern, options: .regularExpression) != nil }
      let isDiscContainer = ServerMediaSource.isOpticalDiscContainer(container)
        || ServerMediaSource.discImageFormat(inPath: file) != nil
      // 明确标注的附加内容优先于容器：原盘本身也可能只是一个花絮。分卷标记仍排在它前面，
      // 保留多碟原盘不按短片长判为花絮的防误判。
      if hasPartLabel {
        self = .part
      } else if hasExtraLabel {
        self = .extra
      } else if !ignoringDisc && isDiscContainer {
        self = .part
      } else {
        self = .ordinary
      }
    }

    private static let discPattern =
      #"(?:^|[^\p{L}\d])(?:disc|disk|cd)[ ._-]*\d+|第[一二三四五六七八九十\d]+[碟盘]"#
    private static let partPattern =
      #"(?:^|[^\p{L}\d])(?:part|pt|vol(?:ume)?)[ ._-]*\d+|第[一二三四五六七八九十\d]+[部卷]|[上中下][集部篇卷]"#
    private static let extraPattern =
      #"(?:^|[^\p{L}\d])(?:trailers?|samples?|featurettes?|extras?)(?:$|[^\p{L}])|花絮|预告片?|预览片|样片"#
  }

  enum Role: Equatable, Sendable {
    case regular
    /// 仅标注片长。保留顺序、选轨记忆和进度。
    case short
    /// 有明确的附加内容标记，且存在时长足够的其他正片版本。
    case extra
  }

  static func roles(_ versions: [(seconds: Double?, hint: Hint)]) -> [Role] {
    let reference = versions.compactMap { seconds, hint -> Double? in
      guard hint != .extra, let seconds, seconds.isFinite, seconds > 0 else { return nil }
      return seconds
    }.max()
    return versions.map { seconds, hint in
      guard let reference, let seconds, seconds.isFinite, seconds > 0, seconds < reference / 2 else {
        return .regular
      }
      return hint == .extra ? .extra : .short
    }
  }

  typealias Runtime = (seconds: Double?, hint: Hint, unsupported: PlaybackUnsupported?)

  /// 重号只影响取流定位，正片依然能证明短花絮不是正片。编号缺失或格式不支持的版本不作参照。
  private static func indexedRoles(_ versions: [Runtime]) -> [(index: Int, role: Role)] {
    let indices = versions.indices.filter {
      let reason = versions[$0].unsupported
      return reason == nil || reason == .ambiguousSource
    }
    let roles = roles(indices.map { (versions[$0].seconds, versions[$0].hint) })
    return Array(zip(indices, roles))
  }

  private static func playableRoles(_ versions: [Runtime]) -> [(index: Int, role: Role)] {
    indexedRoles(versions).filter { versions[$0.index].unsupported == nil }
  }

  static func playable(_ sources: [ServerMediaSource]) -> [(index: Int, source: ServerMediaSource, role: Role)] {
    let roles = playableRoles(sources.map { ($0.runtimeSeconds, $0.versionHint, $0.unsupportedReason) })
    return roles.map { index, role in (index, sources[index], role) }
  }

  /// 按候选在原始响应中的位置选择。服务器可能给两个不同的版本标上同一个编号。
  struct Candidate: Sendable {
    let id: String
    let seconds: Double?
    let hint: Hint
    let isRemote: Bool
    let isISO: Bool
    let isUnresolvedSTRM: Bool
    let width: Int?
    let range: DynamicRange?
    /// 普通版替换要求两边都明确声明相同的类型，保留尚未识别的类型值。
    let rangeKey: String?
    let decode: VideoDecode
    let unsupported: PlaybackUnsupported?
  }

  struct Choice: Equatable, Sendable {
    enum Reason: Sendable { case manual, remembered, fallback, serverOrder, unresolvedSTRM, hardware, disc }
    let index: Int
    let role: Role
    let reason: Reason
  }

  /// 同一部电影的全部版本都明确标出不同的蓝光盘号时，才有可靠的第一盘。
  /// 保留服务器原始顺序，沿用源 ID 选中目标，避免改变菜单、取流和重试的对应关系。
  static func firstDiscID(for item: ServerMediaItem, in sources: [ServerMediaSource]) -> String? {
    guard item.kind == .movie, sources.count > 1, sources.allSatisfy(\.isBluRayFolder) else { return nil }
    var numbers = Set<Int>()
    let ids = UniqueIDs(sources)
    var first: String?
    for source in sources {
      guard source.isDirectlyPlayable, source.versionHint != .extra, ids[source.id] != nil else { return nil }
      let edition = source.discEdition
      guard !edition.conflict, let number = edition.number, numbers.insert(number).inserted else { return nil }
      if number == 1 { first = source.id }
    }
    return first
  }

  /// 先判断角色。已试过的正片仍参与片长对比，随后才排除。
  static func choose(
    from sources: [Candidate], preference: Preference = .automatic, excluding: Set<String> = [], firstDiscID: String? = nil
  ) -> Result<Choice, PlaybackUnsupported> {
    let playable = playableRoles(sources.map { ($0.seconds, $0.hint, $0.unsupported) })
    typealias Version = (index: Int, source: Candidate, role: Role)
    let versions: [Version] = playable.map { index, role in (index, sources[index], role) }
    func pick(_ version: Version, _ reason: Choice.Reason) -> Result<Choice, PlaybackUnsupported> {
      .success(Choice(index: version.index, role: version.role, reason: reason))
    }
    switch preference {
    case .manual(let id), .fallback(let id):
      guard let index = UniqueIDs(ids: sources.map(\.id))[id] else { return .failure(.noSource) }
      guard let target = versions.first(where: { $0.index == index }) else {
        return .failure(sources[index].unsupported ?? .noSource)
      }
      return pick(target, preference == .manual(id) ? .manual : .fallback)
    case .automatic, .remembered:
      break
    }

    let candidates = versions.filter {
      $0.role != .extra && !excluding.contains($0.source.id)
        && (excluding.isEmpty || $0.source.hint != .extra)
    }
    guard !candidates.isEmpty else {
      if excluding.isEmpty, sources.contains(where: { $0.unsupported == .ambiguousSource }) {
        return .failure(.ambiguousSource)
      }
      if versions.isEmpty, let reason = sources.first?.unsupported { return .failure(reason) }
      return .failure(.noSource)
    }
    if case .remembered(let id) = preference, let index = UniqueIDs(ids: sources.map(\.id))[id],
      let remembered = candidates.first(where: { $0.index == index }) {
      return pick(remembered, .remembered)
    }
    if excluding.isEmpty, let firstDiscID, let firstDisc = candidates.first(where: { $0.source.id == firstDiscID }) {
      return pick(firstDisc, .disc)
    }
    let resolved = candidates.filter { !$0.source.isUnresolvedSTRM }
    guard !resolved.isEmpty else {
      return pick(candidates.first { !$0.source.isRemote } ?? candidates[0], .unresolvedSTRM)
    }
    let local = resolved.filter { !$0.source.isRemote }
    let pool = local.isEmpty ? resolved : local
    let ordinary = pool.filter { !$0.source.isISO }
    let images = pool.filter { $0.source.isISO }
    guard let first = ordinary.first else {
      let image = images.first { $0.role == .regular && $0.source.hint != .extra }
        ?? images.first { $0.role == .regular } ?? pool[0]
      return pick(image, .disc)
    }

    let replacement = first.source.decode == .software ? ordinary.dropFirst().first {
      let a = $0.source, b = first.source
      guard a.decode == .hardware, let x = a.seconds, let y = b.seconds, x > 0, y > 0, abs(x - y) < 60,
        let newRange = a.rangeKey, let originalRange = b.rangeKey else { return false }
      return !hasLowerResolution(a, than: b) && (b.range == .sdr || newRange == originalRange)
    } : nil
    let chosen = replacement ?? first
    // 原盘经常缺少画质信息，只有双方都已知且确认降质时才跳过。
    if let image = images.first(where: { candidate in
      guard candidate.role == .regular, candidate.source.hint != .extra else { return false }
      let a = candidate.source, b = chosen.source
      if (a.width ?? 0) > 0, (b.width ?? 0) > 0, hasLowerResolution(a, than: b) { return false }
      if let imageRange = a.range, let chosenRange = b.range {
        return preservesDiscHDR(imageRange, over: chosenRange)
      }
      return true
    }) {
      return pick(image, .disc)
    }
    return pick(chosen, replacement == nil ? .serverOrder : .hardware)
  }

  /// 裁黑边只看宽度，留 5% 余量。普通版缺宽度时不能证明替换不降质。
  private static func hasLowerResolution(_ candidate: Candidate, than original: Candidate) -> Bool {
    guard let a = candidate.width, let b = original.width, a > 0, b > 0 else { return true }
    return Double(a) < Double(b) * 0.95
  }

  /// 原盘优先对比普通版本时的动态范围判断：普通版是 SDR 时不限；同类型直接通过；
  /// 双层杜比视界或 HDR10+ 原盘相对普通 HDR10 / HDR、以及明确 HDR10 原盘相对泛 HDR 不视为丢 HDR，其余不同类型按降级处理。
  private static func preservesDiscHDR(
    _ candidateRange: PlaybackVersionPolicy.DynamicRange, over chosenRange: PlaybackVersionPolicy.DynamicRange
  ) -> Bool {
    if chosenRange == .sdr || candidateRange == chosenRange { return true }
    if candidateRange == .hdr10, chosenRange == .hdr { return true }
    if (candidateRange == .dolbyVision || candidateRange == .hdr10Plus),
      chosenRange == .hdr10 || chosenRange == .hdr
    {
      return true
    }
    return false
  }

  enum VideoDecode: Equatable, Sendable {
    case hardware
    case software
    /// 读不到画面编码，或说不准（VP9 在软件路径上也可能由硬件解码）：既不被换掉，也不拿来顶替。
    case unknown
  }

  /// 这个版本的画面在 Apple TV 上怎么解码。规则来自引擎的格式支持表：
  /// 只有 H.264 和 HEVC 交给硬件；AV1 在 tvOS 上一律软件解码，VC-1、MPEG-2 等也是。
  /// H.264 的 High 10 / 4:2:2 / 4:4:4、3D 蓝光 MVC（Stereo High / Multiview High）、隔行 H.264 和 HEVC 的 Rext 同样走软件。
  /// 只有认得的档次才算硬件：H.264 的 Baseline / Main / High，HEVC 的 Main / Main 10；没有档次或不认得时算读不到。
  static func videoDecode(codec: String?, profile: String?, isInterlaced: Bool?) -> VideoDecode {
    guard let codec = codec?.trimmingCharacters(in: .whitespaces).lowercased(), !codec.isEmpty
    else { return .unknown }
    let profile = profile?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    switch codec {
    case "h264", "avc":
      if isInterlaced == true || ["10", "4:2:2", "4:4:4", "stereo", "multiview"].contains(where: profile.contains) {
        return .software
      }
      guard isInterlaced == false else { return .unknown }
      return ["baseline", "constrained baseline", "main", "high"].contains(profile) ? .hardware : .unknown
    case "hevc", "h265":
      if ["rext", "4:2:2", "4:4:4", "12"].contains(where: profile.contains) { return .software }
      return ["main", "main 10"].contains(profile) ? .hardware : .unknown
    case "vp9":
      return .unknown
    default:
      return .software
    }
  }

  /// 条目时长能不能当作所选版本的片长。
  enum ItemRuntimeUse: Equatable {
    /// 照常用条目时长。
    case item
    /// 条目时长是花絮的，改用所选版本自己的片长。
    case selected
    /// 条目时长是花絮的，所选版本又没有片长：按片长未知处理。
    case unknown
  }

  /// 条目时长只对上明确标注的花絮版本时，它不是正片时长：所选版本没有片长时按未知处理，不借用花絮的时长；
  /// 所选版本有片长、且花絮明确短于正片时改用所选版本的片长。条目时长对上普通版本，
  /// 或哪个版本都对不上（如只有一个没探测片长的 STRM，条目时长来自 TMDB），照常使用。
  /// 两种情况有意不对称：所选版本没有片长时，条目时长只对上花絮就不用它，花絮可不可播都算——借错会把续播点
  /// 判成看完、从头播，不借只是少一条进度条。所选版本有片长时按选版时的同一份规则判定花絮。
  /// 详情页、继续观看（条目解码时）和起播（`PreparedPlayback`）共用这一条。
  static func itemRuntimeUse(_ seconds: Double, selected: Double?, in versions: [Runtime]) -> ItemRuntimeUse {
    let matching = versions.filter { $0.seconds == seconds }
    guard !matching.isEmpty, matching.allSatisfy({ $0.hint == .extra }) else { return .item }
    guard let selected, selected.isFinite, selected > 0 else { return .unknown }
    let extra = indexedRoles(versions).contains { index, role in versions[index].seconds == seconds && role == .extra }
    return extra ? .selected : .item
  }

  static func lengthText(seconds: Double) -> String {
    seconds < 60 ? "不到 1 分钟" : "\(Int((seconds / 60).rounded())) 分钟"
  }
}

/// 版本编号只在一台服务器的一个条目内有效。跨集复用整剧特征，身份沿用选轨的作品键。
@MainActor
struct PlaybackVersionStore {
  private struct Entry: Codable {
    let file: ServerFileRef
    let sourceID: String
  }

  private struct SeriesEntry: Codable {
    let key: TrackMemoryStore.Key
    var serverKeys: Set<TrackMemoryStore.Key>
    var preference: PlaybackVersionPolicy.SeriesPreference

    func matches(_ key: TrackMemoryStore.Key) -> Bool {
      self.key == key || serverKeys.contains(key)
    }
  }

  /// 同一个账号键一次保存两类记忆，分别按最近一次手动选择淘汰。
  private struct Memory: Codable {
    var items: [Entry] = []
    var series: [SeriesEntry] = []

    func seriesIndex(for identity: TrackMemoryStore.Identity) -> Int? {
      if let index = series.lastIndex(where: { $0.matches(identity.key) }) { return index }
      // 之前只认出了服务器剧号。已有另一个 TMDB 归属的记录不能借给当前作品。
      guard let local = identity.serverKey else { return nil }
      return series.lastIndex { $0.key == local }
    }

    mutating func remember(_ preference: PlaybackVersionPolicy.SeriesPreference, for identity: TrackMemoryStore.Identity) {
      var entry = SeriesEntry(key: identity.key, serverKeys: [], preference: preference)
      if let index = seriesIndex(for: identity) {
        let old = series.remove(at: index)
        if identity.serverKey == nil {
          entry = old
          entry.preference = preference
        } else {
          entry.serverKeys = old.serverKeys
        }
      }
      if let local = identity.serverKey {
        series.removeAll { $0.key == local }
        for index in series.indices { series[index].serverKeys.remove(local) }
        entry.serverKeys.insert(local)
      }
      series.append(entry)
    }
  }

  private enum Storage {
    case account(AccountDataScope)
    case disabled
    #if TESTING
      case standalone(profile: String?, defaults: UserDefaults)
    #endif
  }

  private let storage: Storage
  private let limit: Int

  static var disabled: Self { Self(storage: .disabled, limit: PlaybackMemoryCodec.entryLimit) }

  private init(storage: Storage, limit: Int) {
    self.storage = storage
    self.limit = limit
  }

  init(accountData: AccountDataScope, limit: Int = PlaybackMemoryCodec.entryLimit) {
    storage = .account(accountData)
    self.limit = limit
  }

  #if TESTING
    init(profile: String?, defaults: UserDefaults = .standard, limit: Int = PlaybackMemoryCodec.entryLimit) {
      storage = .standalone(profile: profile?.nilIfBlank, defaults: defaults)
      self.limit = limit
    }
  #endif

  private var hasStorage: Bool {
    switch storage {
    case .account(let scope): scope.hasPreferenceAccount
    case .disabled: false
    #if TESTING
      case .standalone(let profile, _): profile != nil
    #endif
    }
  }

  private func readData() throws -> Data? {
    switch storage {
    case .account(let scope):
      return try scope.readData(for: .playbackVersionMemory)
    case .disabled:
      return nil
    #if TESTING
      case .standalone(let profile, let defaults):
        guard let profile else { return nil }
        return try PlaybackMemoryFiles(defaults: defaults).read(.playbackVersionMemory, profile: profile)
    #endif
    }
  }

  @discardableResult
  private func writeData(_ data: Data?, policy: AccountPreferenceWritePolicy, clearLossHistory: Bool = false) -> Bool {
    switch storage {
    case .account(let scope):
      return scope.setData(data, for: .playbackVersionMemory, policy: policy, clearLossHistory: clearLossHistory)
    case .disabled:
      return false
    #if TESTING
      case .standalone(let profile, let defaults):
        guard let profile else { return false }
        return PlaybackMemoryFiles(defaults: defaults).save(
          data, for: .playbackVersionMemory, profile: profile, clearLossHistory: clearLossHistory)
    #endif
    }
  }

  private func loadMemory() throws -> Memory {
    guard let data = try readData().flatMap(PlaybackMemoryCodec.json) else { return Memory() }
    let decoder = JSONDecoder()
    if let decoded = try? decoder.decode(Memory.self, from: data) { return decoded }
    // 旧版只有单条目数组，等下次有写入时再一并保存。
    return Memory(items: (try? decoder.decode([Entry].self, from: data)) ?? [])
  }

  private func save(_ memory: Memory, policy: AccountPreferenceWritePolicy) -> Bool {
    let trimmed = Memory(items: Array(memory.items.suffix(limit)), series: Array(memory.series.suffix(limit)))
    if trimmed.items.isEmpty && trimmed.series.isEmpty { return writeData(nil, policy: policy) }
    return PlaybackMemoryCodec.write(trimmed) { writeData($0, policy: policy) }
  }

  private func isSkipped(_ sourceID: String, for file: ServerFileRef) -> Bool {
    if case .account(let scope) = storage { return scope.isPlaybackVersionSkipped(sourceID, for: file) }
    return false
  }

  /// 不传剧身份时只读本条目，供失败时判断能否遗忘这条记录。
  func preference(
    for file: ServerFileRef, series: TrackMemoryStore.Identity? = nil, in sources: [ServerMediaSource] = []
  ) -> PlaybackVersionPolicy.Preference {
    guard let saved = try? loadMemory() else { return .automatic }
    if let entry = saved.items.last(where: { $0.file == file }), !isSkipped(entry.sourceID, for: file) {
      if series == nil { return .remembered(entry.sourceID) }
      if let index = PlaybackVersionPolicy.UniqueIDs(sources)[entry.sourceID],
        PlaybackVersionPolicy.playable(sources).contains(where: { $0.index == index && $0.role != .extra })
      {
        return .remembered(entry.sourceID)
      }
    }
    guard let series, let index = saved.seriesIndex(for: series),
      let id = saved.series[index].preference.match(in: sources), !isSkipped(id, for: file)
    else { return .automatic }
    return .remembered(id)
  }

  /// 只有手动选择的正片第一次确认位置时调用。自动选择和回退都不改变顺序。
  func remember(
    _ sourceID: String, for file: ServerFileRef, series: TrackMemoryStore.Identity? = nil,
    in sources: [ServerMediaSource] = []
  ) {
    guard hasStorage, file.server.nilIfBlank != nil, file.itemID.nilIfBlank != nil, sourceID.nilIfBlank != nil else { return }
    guard var saved = try? loadMemory() else { return }
    saved.items.removeAll { $0.file == file }
    saved.items.append(Entry(file: file, sourceID: sourceID))
    if let series, let source = PlaybackVersionPolicy.seriesCandidates(sources).first(where: { $0.id == sourceID }) {
      saved.remember(.init(source), for: series)
    }
    if save(saved, policy: .userIntent), case .account(let scope) = storage {
      scope.clearSkippedPlaybackVersions(for: file)
    }
  }

  /// 已记版本首帧前失败时，避免下次仍被同一坏源挡住。只移除当时命中的记录；
  /// 待核对期间不改写磁盘，仅在当前实例内存里跳过该坏源，返回是否已生效（已落盘或本实例已跳过）。
  @discardableResult
  func forget(_ sourceID: String, for file: ServerFileRef) -> Bool {
    if removeIfUnchanged(sourceID, for: file) { return true }
    guard case .account(let scope) = storage else { return false }
    return scope.skipPlaybackVersion(sourceID, for: file)
  }

  /// 补写只在原记录已变化或删除落盘时完成。失败时继续保留当前实例的跳过项。
  func removeIfUnchanged(_ sourceID: String, for file: ServerFileRef) -> Bool {
    guard hasStorage else { return false }
    guard var saved = try? loadMemory() else { return false }
    guard let index = saved.items.firstIndex(where: { $0.file == file && $0.sourceID == sourceID }) else { return true }
    saved.items.remove(at: index)
    guard save(saved, policy: .maintenance) else { return false }
    if case .account(let scope) = storage {
      scope.clearSkippedPlaybackVersions(for: file)
    }
    return true
  }

  @discardableResult
  func clear() -> Bool {
    guard writeData(nil, policy: .userIntent, clearLossHistory: true) else { return false }
    if case .account(let scope) = storage { scope.clearSkippedPlaybackVersions() }
    return true
  }
}
