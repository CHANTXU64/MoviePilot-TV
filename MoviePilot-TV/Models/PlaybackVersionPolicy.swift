import Foundation

/// 只比较同一条目可播放的版本。片长差异可用于提示，改变播放和观看记录则需要明确标注。
nonisolated enum PlaybackVersionPolicy {
  /// 当次指定的版本必须命中，历史选择仅在仍可播放且属于正片时优先。
  /// `fallback` 是首帧前自动换上的版本：同样必须命中，但不是用户选择，不写选版记忆。
  enum Preference: Equatable, Sendable {
    case automatic
    case remembered(String)
    case manual(String)
    case fallback(String)
  }

  enum Hint: Sendable {
    case ordinary, part, extra

    init(name: String?, container: String?, path: String? = nil) {
      // 只看文件名，不让上级目录、地址参数或服务器的条目 ID 参与识别。
      let file = path?.split(whereSeparator: { $0 == "?" || $0 == "#" }).first?
        .split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
      let labels = [name, file].compactMap { $0?.lowercased() }
      let hasPartLabel = labels.contains { $0.range(of: Self.partPattern, options: .regularExpression) != nil }
      let hasExtraLabel = labels.contains { $0.range(of: Self.extraPattern, options: .regularExpression) != nil }
      let isDiscContainer = ServerMediaSource.isOpticalDiscContainer(container)
        || file?.lowercased().hasSuffix(".iso") == true
      // 明确标注的附加内容优先于容器：原盘本身也可能只是一个花絮。分卷标记仍排在它前面，
      // 保留多碟原盘不按短片长判为花絮的防误判。
      if hasPartLabel {
        self = .part
      } else if hasExtraLabel {
        self = .extra
      } else if isDiscContainer {
        self = .part
      } else {
        self = .ordinary
      }
    }

    private static let partPattern =
      #"(?:^|[^\p{L}\d])(?:disc|disk|cd|part|pt|vol(?:ume)?)[ ._-]*\d+|第[一二三四五六七八九十\d]+[碟盘部卷]|[上中下][集部篇卷]"#
    private static let extraPattern =
      #"(?:^|[^\p{L}\d])(?:trailers?|samples?|featurettes?|extras?)(?:$|[^\p{L}])|花絮|预告片?|预览片|样片"#
  }

  enum Role: Equatable {
    case regular
    /// 仅标注片长。保留顺序、选轨记忆和进度。
    case short
    /// 有明确的附加内容标记，且存在时长足够的其他可播版本。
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

  static func playable(_ sources: [ServerMediaSource]) -> [(source: ServerMediaSource, role: Role)] {
    let playable = sources.filter(\.isDirectlyPlayable)
    let roles = roles(playable.map { ($0.runtimeSeconds, $0.versionHint) })
    return Array(zip(playable, roles))
  }

  /// 即使同片长的普通版本不可播，条目时长也可能来自它。只有可播版本能作为判定花絮的参照。
  static func isExtraRuntime(_ seconds: Double, in versions: [(seconds: Double?, hint: Hint, playable: Bool)]) -> Bool {
    guard !versions.contains(where: { $0.seconds == seconds && $0.hint != .extra }) else { return false }
    let playable = versions.filter(\.playable).map { (seconds: $0.seconds, hint: $0.hint) }
    return zip(playable, roles(playable)).contains { version, role in version.seconds == seconds && role == .extra }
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
  /// 所选版本有片长、且花絮明确短于正片（见 `isExtraRuntime`）时改用所选版本的片长。条目时长对上普通版本，
  /// 或哪个版本都对不上（如只有一个没探测片长的 STRM，条目时长来自 TMDB），照常使用。
  /// 两种情况有意不对称：所选版本没有片长时，条目时长只对上花絮就不用它，花絮可不可播都算——借错会把续播点
  /// 判成看完、从头播，不借只是少一条进度条；所选版本有片长时才按 `isExtraRuntime` 只拿可播版本作参照。
  /// 详情页、继续观看（条目解码时）和起播（`PreparedPlayback`）共用这一条。
  static func itemRuntimeUse(
    _ seconds: Double, selected: Double?, in versions: [(seconds: Double?, hint: Hint, playable: Bool)]
  ) -> ItemRuntimeUse {
    let matching = versions.filter { $0.seconds == seconds }
    guard !matching.isEmpty, matching.allSatisfy({ $0.hint == .extra }) else { return .item }
    guard let selected, selected.isFinite, selected > 0 else { return .unknown }
    return isExtraRuntime(seconds, in: versions) ? .selected : .item
  }

  static func lengthText(seconds: Double) -> String {
    seconds < 60 ? "不到 1 分钟" : "\(Int((seconds / 60).rounded())) 分钟"
  }
}

/// 版本编号只在一台服务器上的一个条目内有效。电影、各集和各媒体库副本分别记忆。
@MainActor
struct PlaybackVersionStore {
  private struct Entry: Codable {
    let file: ServerFileRef
    let sourceID: String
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

  static var disabled: Self { Self(storage: .disabled, limit: 200) }

  private init(storage: Storage, limit: Int) {
    self.storage = storage
    self.limit = limit
  }

  init(accountData: AccountDataScope, limit: Int = 200) {
    storage = .account(accountData)
    self.limit = limit
  }

  #if TESTING
    init(profile: String?, defaults: UserDefaults = .standard, limit: Int = 200) {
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

  private func readData() -> Data? {
    switch storage {
    case .account(let scope):
      return scope.data(for: .playbackVersionMemory)
    case .disabled:
      return nil
    #if TESTING
      case .standalone(let profile, let defaults):
        guard let profile else { return nil }
        return defaults.data(forKey: AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: profile))
    #endif
    }
  }

  @discardableResult
  private func writeData(_ data: Data?, policy: AccountPreferenceWritePolicy) -> Bool {
    switch storage {
    case .account(let scope):
      return scope.setData(data, for: .playbackVersionMemory, policy: policy)
    case .disabled:
      return false
    #if TESTING
      case .standalone(let profile, let defaults):
        guard let profile else { return false }
        let key = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: profile)
        if let data {
          defaults.set(data, forKey: key)
        } else {
          defaults.removeObject(forKey: key)
        }
        return true
    #endif
    }
  }

  private var entries: [Entry] {
    guard let data = readData() else { return [] }
    return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
  }

  func preference(for file: ServerFileRef) -> PlaybackVersionPolicy.Preference {
    guard let entry = entries.last(where: { $0.file == file }) else { return .automatic }
    if case .account(let scope) = storage, scope.isPlaybackVersionSkipped(entry.sourceID, for: file) {
      return .automatic
    }
    return .remembered(entry.sourceID)
  }

  /// 只保留最近手动选过的条目。重播、自动回退都不改变顺序。
  func remember(_ sourceID: String, for file: ServerFileRef) {
    guard hasStorage, file.server.nilIfBlank != nil, file.itemID.nilIfBlank != nil, sourceID.nilIfBlank != nil else { return }
    var list = entries.filter { $0.file != file }
    list.append(Entry(file: file, sourceID: sourceID))
    guard let encoded = try? JSONEncoder().encode(Array(list.suffix(limit))) else { return }
    if writeData(encoded, policy: .userIntent), case .account(let scope) = storage {
      scope.clearSkippedPlaybackVersions(for: file)
    }
  }

  /// 已记版本首帧前失败时，避免下次仍被同一坏源挡住。只移除当时命中的记录；
  /// 待核对期间不改写磁盘，仅在当前实例内存里跳过该坏源，返回是否已生效（已落盘或本实例已跳过）。
  @discardableResult
  func forget(_ sourceID: String, for file: ServerFileRef) -> Bool {
    guard hasStorage else { return false }
    var list = entries
    guard let index = list.firstIndex(where: { $0.file == file && $0.sourceID == sourceID }) else { return true }
    list.remove(at: index)
    guard let encoded = try? JSONEncoder().encode(list) else { return false }
    if writeData(encoded, policy: .maintenance) {
      if case .account(let scope) = storage {
        scope.clearSkippedPlaybackVersions(for: file)
      }
      return true
    }
    if case .account(let scope) = storage {
      return scope.skipPlaybackVersion(sourceID, for: file)
    }
    return false
  }

  func clear() {
    if writeData(nil, policy: .userIntent), case .account(let scope) = storage {
      scope.clearSkippedPlaybackVersions()
    }
  }
}
