import Foundation

nonisolated struct BluRayMetadata: Equatable, Sendable {
  var originalTitle: String?
  var year: String?
  var source: String?
  var mediaID: String?
  var denied = false
  var hasOrdinarySource = false
  /// 仅供电影级主动查找。不能用主条目的路径替代指定版本的路径。
  var movieRoots = Set<DiscPath>()

  func identities(_ ids: [String: String]) -> [String: String]? {
    var result = ExternalMediaID.normalizedTable(ids)
    if let source = source?.nilIfBlank {
      let key = ExternalMediaID.normalizedSource(source)
      if let value = ExternalMediaID.valid(mediaID, source: key) {
        if let existing = result[key], existing != value { return nil }
        result[key] = value
      }
    }
    return result
  }
}

/// 路径只属于返回它的那个源。不能把主条目的目录补给其他版本。
nonisolated struct BluRayHint: Equatable, Sendable {
  var rawName: String?
  var path: String?
  var videoType: String?
  var image = false
  var link = false

  func permitsFolder(container: String?, remote: Bool) -> Bool {
    let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let fileLabel = name.hasSuffix("/bluray") ? String(name.dropLast(7)) : name
    guard !remote, !image, !link, !["dvd", "strm"].contains(container?.lowercased() ?? ""),
      ServerMediaSource.discImageFormat(container) == nil,
      ServerMediaSource.discImageFormat(inPath: fileLabel) == nil,
      !name.contains("://"), !fileLabel.hasSuffix(".strm")
    else { return false }
    if let path {
      guard !path.contains("://"), ServerMediaSource.discImageFormat(inPath: path) == nil,
        !path.lowercased().hasSuffix(".strm") else { return false }
    }
    return true
  }

  func matches(container: String?, remote: Bool) -> Bool {
    guard permitsFolder(container: container, remote: remote) else { return false }
    return container?.lowercased() == "bluray" || videoType?.lowercased() == "bluray"
      || rawName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("/bluray") == true
  }
}

extension ServerMediaSource {
  nonisolated var discEdition: DiscEdition {
    DiscEdition(discHint.rawName ?? name, DiscPath.root(discHint.path, directory: true)?.editionLabel)
  }

  nonisolated var isBluRayFolder: Bool {
    var hint = discHint
    hint.rawName = hint.rawName ?? name
    return hint.matches(container: container, remote: isRemote)
  }
}

/// MP 本地路径保持原有大小写和字节，不按 URL 解码，不使用 TV 本机的符号链接解析。
nonisolated struct DiscPath: Hashable, Sendable, Codable {
  init(from decoder: Decoder) throws {
    guard let path = Self(try decoder.singleValueContainer().decode(String.self)) else { throw DiscError.mapping }
    self = path
  }

  func encode(to encoder: Encoder) throws {
    var value = encoder.singleValueContainer()
    try value.encode(self.value)
  }

  let value: String
  var name: String { String(value.split(separator: "/").last ?? "") }
  var editionLabel: String { value.split(separator: "/").suffix(2).joined(separator: " ") }

  init?(_ raw: String?) {
    guard let raw, raw.hasPrefix("/"), !raw.contains("//"), !raw.contains("\\"),
      !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }
    let parts = raw.split(separator: "/")
    guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
    value = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.utf8.elementsEqual(rhs.value.utf8) }
  func hash(into hasher: inout Hasher) { hasher.combine(Data(value.utf8)) }
  func inside(_ parent: Self) -> Bool { value.utf8.starts(with: (parent.value + "/").utf8) }

  func child(_ leaf: String) -> Self? {
    guard !leaf.isEmpty, !leaf.contains("/") else { return nil }
    return Self(value + "/" + leaf)
  }

  /// 按完整路径组件对齐挂载点。保留片名和盘号，不把任意同名的 DISC1 当成同一部电影。
  func remapped(under libraries: Set<DiscPath>) -> [DiscPath] {
    let parts = value.split(separator: "/")
    guard parts.count > 1 else { return [] }
    var results = Set<DiscPath>()
    for library in libraries {
      for end in 1..<parts.count where parts[end - 1].utf8.elementsEqual(library.name.utf8) {
        let suffix = parts.dropFirst(end)
        if suffix.count == 1 && DiscEdition(name).number != nil { continue }
        // 目录名可能重复。两个挂载根都存在相同子目录时交由选盘，不按枚举顺序猜测。
        guard let candidate = DiscPath(library.value + "/" + suffix.joined(separator: "/")),
          candidate != self, candidate.inside(library) else { continue }
        results.insert(candidate)
      }
    }
    return results.sorted { $0.value.utf8.lexicographicallyPrecedes($1.value.utf8) }
  }

  /// 库根本身改了名字时只提供候选。必须完整保留电影目录以及其下的盘号。
  func possibleLocations(under libraries: Set<DiscPath>) -> [DiscPath] {
    let parts = value.split(separator: "/")
    let count = DiscEdition(name).number == nil ? 1 : 2
    guard parts.count > count else { return [] }
    let suffix = parts.suffix(count).joined(separator: "/")
    return libraries.compactMap { DiscPath($0.value + "/" + suffix) }
      .filter { $0 != self }.sorted { $0.value < $1.value }
  }

  /// 历史里普通文件的父目录不推定为盘根。
  static func root(_ path: String?, directory: Bool) -> Self? {
    guard let path = Self(path) else { return nil }
    let parts = path.value.split(separator: "/")
    if let index = parts.lastIndex(where: { $0.lowercased() == "bdmv" }) {
      let rest = parts.dropFirst(index + 1).map { $0.lowercased() }
      let marker = rest.count == 1 && ["index.bdmv", "movieobject.bdmv"].contains(rest[0])
      let section = rest.first.map { ["stream", "playlist", "clipinf", "backup", "auxdata", "bdjo", "jar", "meta"].contains($0) } == true
      if rest.isEmpty || marker || section {
        return Self("/" + parts[..<index].joined(separator: "/"))
      }
    }
    return directory ? path : nil
  }
}

nonisolated struct DiscMapping: Codable, Hashable, Sendable {
  let server: String
  let source: String
  let destination: String
}

nonisolated struct DiscSettings: Codable, Equatable, Sendable {
  var account: String?
  var mappings: [DiscMapping] = []

  func verified(for identity: String?) -> Self {
    guard let identity, account == identity else { return DiscSettings(account: identity) }
    return self
  }

  func hasMapping(for path: DiscPath, server: String) -> Bool {
    mappings.contains { rule in
      guard rule.server == server, let source = DiscPath(rule.source) else { return false }
      return path == source || path.inside(source)
    }
  }

  func mapped(_ path: DiscPath, server: String) throws -> DiscPath {
    var match: (source: DiscPath, target: DiscPath)?
    var seen = Set<DiscPath>()
    for rule in mappings where rule.server == server {
      guard let source = DiscPath(rule.source), let target = DiscPath(rule.destination) else { throw DiscError.mapping }
      guard path == source || path.inside(source) else { continue }
      guard seen.insert(source).inserted else { throw DiscError.mapping }
      if source.value.utf8.count > (match?.source.value.utf8.count ?? 0) { match = (source, target) }
    }
    guard let match else { return path }
    let suffix = String(decoding: path.value.utf8.dropFirst(match.source.value.utf8.count), as: UTF8.self)
    guard let result = DiscPath(match.target.value + suffix) else { throw DiscError.mapping }
    return result
  }
}

nonisolated struct DiscEdition: Equatable, Sendable {
  let number: Int?
  let cut: String?
  let resolution: Int?
  let conflict: Bool

  init(_ labels: String?...) {
    let input = labels.compactMap { $0 }.joined(separator: " ").lowercased()
    var numbers = Set(input.matches(of: /(?:^|[^a-z0-9])(?:disc|disk|cd)[ ._\-]*0*([1-9][0-9]?)(?![a-z0-9])/)
      .compactMap { Int($0.output.1) })
    let chinese = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "十": 10]
    for m in input.matches(of: /第\s*([0-9]{1,2}|[一二三四五六七八九十])\s*[碟盘盤]/) {
      if let number = Int(m.output.1) ?? chinese[String(m.output.1)] { numbers.insert(number) }
    }
    let labels = Set(input.split(whereSeparator: { !$0.isASCII || !$0.isLetter && !$0.isNumber }).map(String.init))
    var cuts = labels.intersection(["director", "theatrical", "extended", "unrated"])
    if labels.contains("directors") || input.contains("导演剪辑") { cuts.insert("director") }
    if input.contains("剧场版") { cuts.insert("theatrical") }
    if input.contains("加长版") { cuts.insert("extended") }
    let uhd = !labels.isDisjoint(with: ["4k", "uhd", "2160p"])
    let hd = labels.contains("1080p")
    resolution = uhd ? 2160 : (hd ? 1080 : nil)
    number = numbers.first
    cut = cuts.first
    conflict = numbers.count > 1 || cuts.count > 1 || (uhd && hd)
  }

  func conflicts(with other: Self) -> Bool {
    if conflict || other.conflict { return true }
    if let resolution, let rhs = other.resolution, resolution != rhs { return true }
    if let number, let rhs = other.number, number != rhs { return true }
    if let cut, let rhs = other.cut, cut != rhs { return true }
    return false
  }

  func identifies(_ other: Self) -> Bool {
    !conflicts(with: other) && (number != nil || cut != nil) && number == other.number && cut == other.cut
      && (resolution == nil || resolution == other.resolution)
  }

  /// 随进度保存并用来核对版本，不能改写。界面上用 `name`。
  var label: String? {
    let parts = [number.map { "DISC \($0)" }, cut].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  /// 界面上的盘名，盘号和剪辑版本都没标时为 nil。
  var name: String? {
    let cuts = ["director": "导演剪辑版", "theatrical": "剧场版", "extended": "加长版", "unrated": "未分级版"]
    return [number.map { "DISC \($0)" }, cut.flatMap { cuts[$0] }].compactMap { $0 }.joined(separator: " · ").nilIfBlank
  }

  /// 已保存的 `label` 换成界面上的写法。
  static func title(forSaved label: String?) -> String {
    ["蓝光原盘", label.map { DiscEdition($0).name ?? $0 }].compactMap { $0 }.joined(separator: " · ")
  }
}

/// 一张盘在「文件」列表和选盘面板里的写法。
nonisolated struct DiscLabel: Equatable, Sendable {
  /// 盘号和剪辑版本，没标时为 nil。
  let name: String?
  let detail: String?

  /// 选盘面板的标题已经写明是蓝光原盘，不用每行重复。
  var title: String { name ?? "蓝光原盘" }
  var fileTitle: String { ["蓝光原盘", name].compactMap { $0 }.joined(separator: " · ") }

  /// 只写认得出的画质。几张盘写出来一样时才补上目录名，够区分就行，不显示完整路径。
  static func list(_ entries: [DiscInventory.Entry], library: (DiscPath) -> String? = { _ in nil },
    note: (DiscPath) -> String? = { _ in nil }) -> [DiscLabel] {
    let labels = entries.map { entry in
      let parts = [note(entry.root), formats(in: entry.root.editionLabel), entry.range?.text, library(entry.root)]
      return DiscLabel(name: DiscEdition(entry.root.editionLabel).name,
        detail: parts.compactMap { $0 }.joined(separator: " · ").nilIfBlank)
    }
    return labels.indices.map { index in
      let same = labels.indices.filter { labels[$0] == labels[index] }
      guard same.count > 1 else { return labels[index] }
      let folders = same.map { entries[$0].root.value.split(separator: "/") }
      let depth = (1...(folders.map(\.count).max() ?? 1)).first { depth in
        Set(folders.map { $0.suffix(depth).joined(separator: "/") }).count == same.count
      } ?? 1
      let folder = entries[index].root.value.split(separator: "/").suffix(depth).joined(separator: "/")
      return DiscLabel(name: labels[index].name, detail: [labels[index].detail, folder].compactMap { $0 }.joined(separator: " · "))
    }
  }

  static func formats(in name: String) -> String? {
    let tokens = Set(name.uppercased().split(whereSeparator: { !$0.isASCII || !$0.isLetter && !$0.isNumber }).map(String.init))
    var parts = [String]()
    if !tokens.isDisjoint(with: ["2160P", "4K", "UHD"]) { parts.append("4K") }
    else if tokens.contains("1080P") { parts.append("1080p") }
    for format in ["HDR", "HDR10", "DV", "3D"] where tokens.contains(format) { parts.append(format) }
    return parts.joined(separator: " · ").nilIfBlank
  }
}

nonisolated struct DiscHistory: Decodable, Sendable {
  struct Destination: Decodable, Sendable {
    let storage, type, path: String?
  }
  struct Page: Decodable, Sendable {
    let list: [DiscHistory]
    let total: Int?
  }

  let id: Int?
  let title, type, year, mediaSource, mediaID: String?
  let root: DiscPath?
  let episode: EpisodeTransferRecord?
  let original: String?

  enum CodingKeys: String, CodingKey { case id, title, type, year, media_source, media_id, status, dest, dest_storage, dest_fileitem, src }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try? c.decode(Int.self, forKey: .id)
    title = try? c.decode(String.self, forKey: .title)
    type = try? c.decode(String.self, forKey: .type)
    year = (try? c.decode(FlexibleString.self, forKey: .year))?.value
    mediaSource = try? c.decode(String.self, forKey: .media_source)
    mediaID = (try? c.decode(FlexibleString.self, forKey: .media_id))?.value
    episode = type == "电视剧" ? try? EpisodeTransferRecord(from: decoder) : nil
    original = (try? c.decode(String.self, forKey: .src)).map { ($0 as NSString).lastPathComponent }
    let file = try? c.decode(Destination.self, forKey: .dest_fileitem)
    let storage = try? c.decode(String.self, forKey: .dest_storage)
    let dest = try? c.decode(String.self, forKey: .dest)
    let stores = [storage, file?.storage].compactMap { $0 }
    let paths = [dest, file?.path].compactMap { $0 }
    let roots = paths.compactMap { raw -> DiscPath? in
      // 早期目录记录只有 dest，允许按原路径核盘，绝不把普通视频的父目录当候选。
      let ext = (raw as NSString).pathExtension.lowercased()
      let oldDirectory = file == nil && !["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "iso", "img", "udf", "strm"].contains(ext)
      return DiscPath.root(raw, directory: oldDirectory || file?.type == "dir" || raw.hasSuffix("/"))
    }
    let invalidFields = [(CodingKeys.dest_fileitem, file == nil), (.dest_storage, storage == nil), (.dest, dest == nil)]
      .contains { key, missing in missing && c.contains(key) && (try? c.decodeNil(forKey: key)) != true }
    guard !invalidFields, type == "电影" || type == "电视剧", (try? c.decode(FlexibleBool.self, forKey: .status))?.value == true,
      Set(stores) == ["local"], !paths.isEmpty, paths.count == roots.count, Set(roots).count == 1,
      file?.type != "file" || paths.allSatisfy({ DiscPath.root($0, directory: false) != nil })
    else { root = nil; return }
    root = roots.first
  }

  func matches(ids: [String: String], title: String?, year: String?, allowTitle: Bool,
    additionalIDs: [String: String] = [:], mediaType: String = "电影") -> Bool {
    guard type == mediaType, root != nil else { return false }
    if let source = mediaSource?.nilIfBlank {
      let key = ExternalMediaID.normalizedSource(source)
      let value = ExternalMediaID.valid(mediaID, source: key)
      if let expected = additionalIDs[key], let value, expected.caseInsensitiveCompare(value) != .orderedSame { return false }
      if !ids.isEmpty { return value != nil && ids[key] == value }
    }
    guard ids.isEmpty else { return false }
    return allowTitle && title?.nilIfBlank != nil && title == self.title && year?.count == 4 && year == self.year
  }
}

nonisolated enum DiscError: LocalizedError, Equatable, Sendable {
  case unavailable, missing, incompleteSearch, scope, mapping, memory, changed, malformed, budget, invalidTitle, cuts
  case range, downloadRejected, interrupted, http(Int), fileMismatch(Int)
  case probeLimit, probeTimeout, playbackDenied
  /// 没读到媒体库里的整剧条目，不能说明盘有变化。
  case seriesUnavailable
  /// 本机管理员登录暂时不能用，附上原因和办法。
  case adminLogin(String)
  /// 只写原因和下一步，具体错误写在日志里。
  var errorDescription: String? {
    switch self {
    case .playbackDenied: "媒体服务器拒绝播放，请检查当前用户的播放权限"
    case .probeLimit: "这张蓝光原盘内容太多，没能识别完，请换一个文件播放"
    case .probeTimeout: "读取蓝光原盘超时，请检查网络后重试"
    case .adminLogin(let reason): reason
    case .unavailable: "当前账号没有权限读取蓝光原盘"
    case .incompleteSearch: "有些目录没读到，暂时没有找到蓝光原盘，请稍后重试"
    case .missing: "没有找到对应的蓝光原盘，请确认文件还在 NAS 上，再重新查找"
    case .scope: "读取权限已失效，请重新打开详情页"
    case .mapping: "蓝光原盘的目录映射不正确，请到“设置 → 播放 → 蓝光目录映射”检查"
    case .memory: "没能记住这次选的蓝光原盘"
    case .changed: "蓝光原盘有变化，请重新查找"
    case .seriesUnavailable: "暂时读不到媒体库里的剧集信息，请重试"
    case .malformed: "这张蓝光原盘不完整，请检查文件夹里的文件"
    case .budget: "这张蓝光原盘的标题太多，暂时不能播放"
    case .invalidTitle: "这个标题播放不了，请换一个标题"
    case .cuts: "这个标题的片段信息不完整，请换一个标题"
    case .range, .http(416): "没能分段读取视频，请检查反向代理是否支持 Range 请求"
    case .downloadRejected: "MoviePilot 没有返回文件内容，请检查文件和存储权限"
    case .interrupted: "读取蓝光原盘时中断，请重试"
    case .fileMismatch: "蓝光原盘有变化，请重新查找"
    case .http(403): "没有权限读取这张蓝光原盘"
    case .http(429): "读取蓝光原盘的请求过于频繁，请稍后重试"
    case .http: "没能读取蓝光原盘，请稍后重试"
    }
  }
}
