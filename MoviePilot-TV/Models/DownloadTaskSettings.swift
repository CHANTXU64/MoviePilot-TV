import Foundation

nonisolated struct DownloadTaskValues: Codable, Equatable, Sendable {
  var downloader: String?
  var save_path: String?
  var category: String?
  var download_limit: Double?
  var upload_limit: Double?
  var ratio_limit: Double?
  var seeding_time_limit: Int?
  private(set) var invalidTarget = false

  private enum CodingKeys: String, CodingKey {
    case downloader, save_path, category, download_limit, upload_limit, ratio_limit, seeding_time_limit
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    // 旧版允许缺省下载器，但身份或路径字段损坏的任务只允许展示。
    do {
      downloader = try values.decodeIfPresent(String.self, forKey: .downloader)
      save_path = try values.decodeIfPresent(String.self, forKey: .save_path)
    } catch {
      invalidTarget = true
    }
    category = try? values.decodeIfPresent(String.self, forKey: .category)
    download_limit = try? values.decodeIfPresent(Double.self, forKey: .download_limit)
    upload_limit = try? values.decodeIfPresent(Double.self, forKey: .upload_limit)
    ratio_limit = try? values.decodeIfPresent(Double.self, forKey: .ratio_limit)
    seeding_time_limit = try? values.decodeIfPresent(Int.self, forKey: .seeding_time_limit)
  }
}

struct DownloadTaskTarget: Identifiable {
  nonisolated static let minimumVersion = "v3.0.0"
  let client: DownloaderConf
  let hash: String
  let username: String?
  let userid: String?
  let title: String
  let initial: DownloadTaskValues
  let version: BackendVersion
  var id: String { "\(client.name):\(hash)" }

  var isQBittorrent: Bool { kind == "qbittorrent" }
  var supportsSeeding: Bool { isQBittorrent || kind == "transmission" }
  var supportsCategory: Bool { isQBittorrent }
  private var kind: String { client.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

  init?(client: DownloaderConf, item: DownloadingInfo, version: BackendVersion) {
    guard version.supportsReading(Self.minimumVersion), !item.taskSettings.invalidTarget,
      MediaIdentifier.normalizedString(client.name) != nil,
      let hash = item.hash, hash.utf8.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }),
      item.taskSettings.downloader.map({ $0 == client.name }) ?? true else { return nil }
    self.client = client
    self.hash = hash
    username = item.username
    userid = item.userid
    title = trimmedNonEmpty([item.title, item.name, item.media?.title]) ?? hash
    initial = item.taskSettings
    self.version = version
  }

  func verify(_ tasks: [DownloadingInfo], access: AccessPolicy) throws -> DownloadTaskValues {
    let matches = tasks.filter { $0.hash?.lowercased() == hash.lowercased() }
    guard access.canManageDownloads, matches.count == 1, let row = matches.first,
      !row.taskSettings.invalidTarget, row.taskSettings.downloader.map({ $0 == client.name }) ?? true,
      row.username == username, row.userid == userid,
      access.canViewDownload(userid: row.userid, username: row.username)
    else { throw APIError.requestRejected("下载任务已变化，请关闭后重新选择。") }
    return row.taskSettings
  }
}

nonisolated struct DownloadTaskPatch: Encodable, Equatable {
  let downloader: String
  var tags: [String]?
  var trackers: [String]?
  var save_path: String?
  var category: String?
  var download_limit: Double?
  var upload_limit: Double?
  var ratio_limit: Double?
  var seeding_time_limit: Int?

  /// MP 调用 qBittorrent 的分享限制接口时两项一起写，未指定的另一项也会改变。
  func effectiveSeeding(isQBittorrent: Bool) -> (ratio: Double?, time: Int?) {
    guard isQBittorrent, ratio_limit != nil || seeding_time_limit != nil else {
      return (ratio_limit, seeding_time_limit)
    }
    let time = seeding_time_limit ?? -1
    return (ratio_limit ?? -2, ratio_limit != nil && time == 0 ? -1 : time)
  }

  var operations: Set<String> {
    var keys = Set<String>()
    if tags != nil { keys.insert("tags") }
    if trackers != nil { keys.insert("trackers") }
    if save_path != nil { keys.insert("save_path") }
    if category != nil { keys.insert("category") }
    if download_limit != nil || upload_limit != nil || ratio_limit != nil || seeding_time_limit != nil {
      keys.insert("limits")
    }
    return keys
  }
}

struct DownloadTaskDraft: Equatable {
  var download: String
  var upload: String
  var ratio: String
  var time: String
  var path: String
  var category: String
  var tags = ""
  var trackers = ""

  init(_ values: DownloadTaskValues) {
    func number(_ value: Double?) -> String {
      guard let value else { return "" }
      return Int(exactly: value).map(String.init) ?? String(value)
    }
    download = number(values.download_limit)
    upload = number(values.upload_limit)
    ratio = number(values.ratio_limit)
    time = values.seeding_time_limit.map(String.init) ?? ""
    path = values.save_path ?? ""
    category = values.category ?? ""
  }

  func patch(for target: DownloadTaskTarget, baseline: Self) throws -> DownloadTaskPatch {
    func list(_ text: String, separators: CharacterSet) -> [String]? {
      var seen = Set<String>()
      let values = text.components(separatedBy: separators).compactMap(MediaIdentifier.normalizedString)
        .filter { seen.insert($0).inserted }
      return values.isEmpty ? nil : values
    }
    func changed(_ text: String, _ original: String, speed: Bool = false) throws -> Double? {
      guard text != original, let clean = MediaIdentifier.normalizedString(text) else { return nil }
      guard let value = Double(clean), value.isFinite, !speed || value >= 0 else {
        throw APIError.requestRejected(speed ? "限速必须为非负数，0 表示不限速。" : "请输入有效的分享率。")
      }
      return value == Double(original) ? nil : value
    }
    var patch = DownloadTaskPatch(downloader: target.client.name)
    patch.download_limit = try changed(download, baseline.download, speed: true)
    patch.upload_limit = try changed(upload, baseline.upload, speed: true)
    if path != baseline.path, !path.isEmpty { patch.save_path = path }
    if target.supportsCategory, category != baseline.category,
      let clean = MediaIdentifier.normalizedString(category), clean != MediaIdentifier.normalizedString(baseline.category) {
      patch.category = clean
    }
    patch.tags = list(tags, separators: CharacterSet(charactersIn: ",，").union(.newlines))
    if target.supportsSeeding {
      patch.ratio_limit = try changed(ratio, baseline.ratio)
      if let ratio = patch.ratio_limit, ratio < 0, !(target.isQBittorrent && (ratio == -1 || ratio == -2)) {
        throw APIError.requestRejected(target.isQBittorrent
          ? "分享率须为非负数、-1（不限）或 -2（跟随全局）。" : "分享率须为非负数，0 表示不限。")
      }
      if time != baseline.time, let clean = MediaIdentifier.normalizedString(time) {
        guard let value = Int(clean) else { throw APIError.requestRejected("做种时间请填写整数分钟。") }
        if value != Int(baseline.time) {
          guard value >= (target.isQBittorrent ? -2 : 0) else {
            throw APIError.requestRejected(target.isQBittorrent
              ? "时限须为非负整数、-1（不限）或 -2（跟随全局）。" : "时限须为非负整数，0 表示不限。")
          }
          patch.seeding_time_limit = value
        }
      }
      if let urls = list(trackers, separators: .whitespacesAndNewlines) {
        for text in urls {
          guard let url = URLComponents(string: text),
            ["http", "https", "udp"].contains(url.scheme?.lowercased() ?? ""),
            let host = url.host, !host.isEmpty else {
            throw APIError.requestRejected("Tracker 仅支持 HTTP、HTTPS 或 UDP 地址。")
          }
        }
        patch.trackers = urls
      }
    }
    return patch
  }

  mutating func accept(
    _ operations: Set<String>, patch: DownloadTaskPatch, isQBittorrent: Bool, baseline: inout Self
  ) {
    if operations.contains("tags") { tags = "" }
    if operations.contains("trackers") { trackers = "" }
    if operations.contains("save_path"), let path = patch.save_path { baseline.path = path }
    if operations.contains("category"), let category = patch.category {
      self.category = category
      baseline.category = category
    }
    if operations.contains("limits") {
      if patch.download_limit != nil { baseline.download = download }
      if patch.upload_limit != nil { baseline.upload = upload }
      let effective = patch.effectiveSeeding(isQBittorrent: isQBittorrent)
      if let value = effective.ratio {
        ratio = Int(exactly: value).map(String.init) ?? String(value)
        baseline.ratio = ratio
      }
      if let value = effective.time {
        time = String(value)
        baseline.time = time
      }
    }
  }
}

nonisolated struct DownloadTaskReceipt: Decodable {
  struct Result: Decodable {
    let operation: String
    let success: Bool
    let message: String?
  }
  let hash: String
  let downloader: String
  let results: [Result]
}

nonisolated struct DownloadClassification: Decodable, Identifiable {
  var id: String { "\(downloader):\(hash)" }
  let hash: String
  let downloader: String
  let title: String?
  let category: String?
  let current_save_path: String
  let target_save_path: String
  let current_content_path: String?
  let current_root_name: String?
  let proposed_root_name: String?
  let rename_required: Bool
  let changed: Bool
  let executed: Bool
  let relocated: Bool
  let renamed: Bool
}

nonisolated struct DownloadClassificationRequest: Encodable {
  let downloader: String
  let execute: Bool
  let media_category: String?
  let smart_rename: Bool
  let expected_current_path: String?
  let expected_target_path: String?
  let expected_content_path: String?
  let expected_root_name: String?

  init(client: String, category: String, rename: Bool, preview: DownloadClassification? = nil) {
    downloader = client
    execute = preview != nil
    media_category = MediaIdentifier.normalizedString(category)
    smart_rename = rename
    expected_current_path = preview?.current_save_path
    expected_target_path = preview?.target_save_path
    expected_content_path = preview?.current_content_path
    expected_root_name = preview?.proposed_root_name
  }
}
