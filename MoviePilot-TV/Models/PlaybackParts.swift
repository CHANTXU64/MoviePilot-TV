import Foundation

/// 单段由条目的 partCount 判断。多段列表只对所选版本有效，失败后本次起播不重复等待。
nonisolated enum PlaybackPartList: Equatable, Sendable {
  case unresolved
  /// 季集摘要记录了首段看完，但未能核实这集是否还有后续段。
  case unverified
  /// 多版本缺少所选版本的条目编号时为 nil，也不能借用主条目的列表。
  case unavailable(versionItemID: String?)
  case loaded([PlaybackPart])

  var versionItemID: String? {
    switch self {
    case .unresolved, .unverified: nil
    case .unavailable(let id): id
    case .loaded(let parts): parts.first?.id
    }
  }
}

/// 分段保留观看记录和章节预览。播放会话和轨道在切到该段时现取。
nonisolated struct PlaybackPart: Identifiable, Equatable, Sendable {
  let id: String
  /// 片长只随实际测量的片源迁移。分段列表和用户进度都不能替片源确认身份。
  struct Measurement: Equatable, Sendable {
    let sourceID: String
    let seconds: Double

    init?(_ seconds: Double?, sourceID: String?) {
      guard let sourceID, let seconds, seconds.isFinite, seconds > 0 else { return nil }
      self.sourceID = sourceID
      self.seconds = seconds
    }

    func matching(_ id: String?) -> Self? { id == sourceID ? self : nil }
  }

  /// Emby 的分卷列表可能只指明条目，取流时须确认它只有一个片源。
  struct ChapterPreview: Equatable, Sendable {
    let sourceID: String?
    let server: [ServerChapter]
    /// nil 表示还没读完该文件，空列表表示已确认没有内嵌章节。
    var embedded: [ServerChapter]?
  }
  var chapterPreview: ChapterPreview?

  private let listedSeconds: Double?
  let resumePolicy: PlaybackResumePolicy
  let mediaSourceID: String?
  private let path: String?
  /// 列表片长始终保留给下次取流。预览独立文件时，菜单版本还不能确定实际片源。
  enum Source: Equatable, Sendable {
    case preview(duration: Double?)
    case selected(id: String?, duration: Double?)
  }
  private var source: Source
  private var measurement: Measurement?
  private var recordedCompletion: Bool?
  var selectedSourceID: String? {
    guard case .selected(let id, _) = source else { return nil }
    return id
  }
  var selectedMeasurement: Measurement? { measurement?.matching(selectedSourceID) }
  var runtimeSeconds: Double? {
    switch source {
    case .preview(let duration): duration
    case .selected(_, let duration): selectedMeasurement?.seconds ?? duration
    }
  }
  var position: Double
  var played: Bool
  var lastPlayedAt: Date?

  init(_ item: ServerMediaItem, id: String? = nil) {
    resumePolicy = item.resumePolicy
    mediaSourceID = item.partMediaSourceID
    self.id = id ?? item.id
    path = self.id == item.id ? item.path : nil
    listedSeconds = item.runtimeSeconds
    source = .preview(duration: item.runtimeSeconds)
    position = item.resumePositionSeconds
    played = item.played
    lastPlayedAt = item.lastPlayedAt
  }

  var resumePosition: Double? {
    PlaybackResumePolicy.resumePosition(positionSeconds: position, durationSeconds: runtimeSeconds, policy: resumePolicy)
  }

  /// 重看时服务器会保留 Played，仍可从这次的有效位置继续。
  var completed: Bool {
    // 预览只按已确认的观看结果选段，取得片源后再核对段内落点。
    if case .preview = source, let recordedCompletion { return recordedCompletion }
    return (played && resumePosition == nil)
      || PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: runtimeSeconds, policy: resumePolicy)
  }

  mutating func record(_ progress: WatchProgress, measurement: Measurement?) {
    position = progress.completed ? 0 : progress.positionSeconds
    played = progress.completed || played
    lastPlayedAt = progress.playedAt
    recordedCompletion = progress.completed
    if let measurement { self.measurement = measurement }
  }

  /// 分段菜单展示最近一次实测值。重新打开该段时，只有相同片源可以继续使用这个值。
  mutating func select(_ source: Source, measurement: Measurement? = nil) {
    self.source = source
    if let measurement { self.measurement = measurement }
  }

  /// AdditionalParts 返回的 Video 可以单独取流，但不作为电影或单集参与匹配。
  var streamItem: ServerMediaItem {
    var file = ServerMediaItem(
      id: id, kind: .other, runtimeSeconds: listedSeconds, resumePositionSeconds: position,
      played: played, lastPlayedAt: lastPlayedAt, path: path)
    file.partMediaSourceID = mediaSourceID
    file.resumePolicy = resumePolicy
    return file
  }
}

/// 播放器显示和遥控器跳转共用同一组分界。各段仍以各自的本地时钟播放和上报。
nonisolated struct PlaybackTimeline: Equatable, Sendable {
  struct Segment: Equatable, Sendable {
    let id: String
    let start: Duration
    let end: Duration
  }

  let segments: [Segment]
  let index: Int
  let duration: Duration

  init?(parts: [PlaybackPart], currentID: String, currentDuration: Duration?) {
    guard parts.count > 1, let current = parts.firstIndex(where: { $0.id == currentID }) else { return nil }
    var result: [Segment] = []
    var offset = Duration.zero
    for (i, part) in parts.enumerated() {
      let seconds = i == current ? (currentDuration?.seconds ?? part.runtimeSeconds) : part.runtimeSeconds
      guard let seconds, seconds.isFinite, seconds > 0, seconds + offset.seconds < Double(Int64.max) / 10_000_000 else {
        return nil
      }
      let end = offset + .seconds(seconds)
      guard end > offset else { return nil }
      result.append(Segment(id: part.id, start: offset, end: end))
      offset = end
    }
    guard result.allSatisfy({ $0.start / offset < $0.end / offset }) else { return nil }
    segments = result
    index = current
    duration = offset
  }

  var offset: Duration { segments[index].start }

  var ranges: [Range<Double>] {
    segments.map { ($0.start / duration)..<($0.end / duration) }
  }

  func elapsed(_ local: Duration, forChapters: Bool = false) -> Duration {
    let end = segments[index].end
    let position = min(offset + max(.zero, local), end)
    // 进度可停在分界点。文件还没交接时，章节定位仍属于当前段的半开区间。
    if forChapters, index + 1 < segments.count, position == end {
      return end - Duration(secondsComponent: 0, attosecondsComponent: 1)
    }
    return position
  }

  /// 内部分界点归下一段。整部片尾仍落在最后一段。
  func target(at position: Duration) -> (index: Int, id: String, local: Duration) {
    let clamped = min(max(position, .zero), duration)
    let i = segments.firstIndex { clamped < $0.end } ?? segments.count - 1
    return (i, segments[i].id, clamped - segments[i].start)
  }
}

/// 详情与选集用整部的观看状态，起播只使用目标段自己保存的位置。
nonisolated struct PlaybackWatchState: Equatable, Sendable {
  let completed: Bool
  let resumes: Bool
  let fraction: Double?
  let duration: Double?
  let watchedSeconds: Double
  let lastPlayedAt: Date?
  var localDisc: LocalWatchPositions.Context?

  init(local: LocalWatchPositions.Position) {
    completed = false
    resumes = true
    duration = local.duration
    watchedSeconds = local.seconds
    fraction = local.fraction
    lastPlayedAt = local.updatedAt
    localDisc = local.context
  }

  init(_ item: ServerMediaItem) {
    let parts = item.parts
    guard !parts.isEmpty else {
      let first = item.independentFirstPart ?? PlaybackPart(item)
      let position = first.position
      lastPlayedAt = first.lastPlayedAt
      if item.hasMultipleParts || item.partList == .unverified {
        // 有首段观看记录即可继续播放。其余段未知，不能显示整部百分比或跳到下一集。
        completed = false
        resumes = first.played || position > 0
        fraction = nil
        duration = nil
        watchedSeconds = position
        return
      }
      duration = first.runtimeSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
      watchedSeconds = position
      completed = first.played || PlaybackResumePolicy.isCompleted(
        positionSeconds: position, durationSeconds: duration, policy: first.resumePolicy)
      fraction = PlaybackResumePolicy.progressFraction(
        positionSeconds: position, durationSeconds: duration, policy: first.resumePolicy)
      // 片长未知时仍可从有效位置续播，只是不显示百分比。
      resumes = first.resumePosition != nil
      return
    }

    let target = parts.first { !$0.completed }
    completed = target == nil
    resumes = !completed && parts.contains { $0.completed || $0.position > 0 }
    lastPlayedAt = parts.compactMap(\.lastPlayedAt).max()
    let total = parts.reduce(0) { $0 + ($1.runtimeSeconds ?? 0) }
    duration = total.isFinite && parts.allSatisfy { ($0.runtimeSeconds ?? 0) > 0 } ? total : nil
    watchedSeconds = parts.filter(\.completed).reduce(max(0, target?.position ?? 0)) { $0 + ($1.runtimeSeconds ?? 0) }
    if resumes, let duration, watchedSeconds > 0 {
      fraction = min(1, watchedSeconds / duration)
    } else {
      fraction = nil
    }
  }
}

nonisolated extension ServerMediaItem {
  var watchState: PlaybackWatchState { PlaybackWatchState(self) }
  var needsPartRetry: Bool {
    if case .loaded = partList { return false }
    return hasMultipleParts || partList == .unverified
  }
  var hasMultipleParts: Bool { (partCount ?? 0) > 1 && hasFile && (kind == .movie || kind == .episode) }
}
