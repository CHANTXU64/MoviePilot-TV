import Foundation

/// 同一张卡的进度和海报地址可能被轮询更新，只有换目标或识别输入变化才重新计时。
struct LibraryCardFocus: Equatable {
  let item: MediaServerPlayItem
  let server: String
  let origin: PlaybackServer.Destination?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.server == rhs.server && lhs.origin == rhs.origin && lhs.item.id == rhs.item.id
      && lhs.item.playbackItemID == rhs.item.playbackItemID && lhs.item.item_type == rhs.item.item_type
      && lhs.item.title == rhs.item.title && lhs.item.type == rhs.item.type && lhs.item.subtitle == rhs.item.subtitle
  }
}

/// 本次聚焦已读到的信息。直连时已查到电影或整剧的编号，nil 表示查过但没有编号。
/// 只预热文件的连接提供原条目，不能把单集的外部编号用于整剧。
nonisolated enum FocusedMedia: Sendable {
  case work(Int?)
  case item(ServerMediaItem)

  /// 已随预热返回的作品编号，单集自身的外部编号不能用于整剧。
  var knownWorkID: Int? {
    switch self {
    case .work(let id): id
    case .item(let file): LibraryItemLink(item: file)?.tmdbID
    }
  }
}

/// 同一会话只有一张当前焦点卡。两个时限都从获焦时刻起算，补图消费预热结果。
@MainActor
final class LibraryCardFocusScheduler {
  nonisolated deinit { current?.cancel() }

  typealias Prewarm = @MainActor () async throws -> FocusedMedia
  typealias OnDwell = @MainActor (FocusedMedia?) async -> Void
  private let timing: PlaybackPrewarmTiming
  private var current: Task<Void, Never>?

  init(timing: PlaybackPrewarmTiming) {
    self.timing = timing
  }

  #if TESTING
    var hasPendingFocus: Bool { current?.isCancelled == false }
  #endif

  func cancel() {
    current?.cancel()
    current = nil
  }

  func start(prewarm: Prewarm?, onDwell: OnDwell?) -> Task<Void, Never>? {
    guard !Task.isCancelled else { return nil }
    cancel()
    guard prewarm != nil || onDwell != nil else { return nil }
    let start = ContinuousClock.now
    let task = Task { [weak self, timing] in
      defer { if !Task.isCancelled { self?.current = nil } }
      await SessionOperation.$isBackground.withValue(true) {
        do {
          var media: FocusedMedia?
          if let prewarm {
            try await Task.sleep(until: start.advanced(by: timing.focusDelay), clock: .continuous)
            media = try await prewarm()
          }
          guard let onDwell, !Task.isCancelled else { return }
          try await Task.sleep(until: start.advanced(by: timing.recognitionDelay), clock: .continuous)
          await onDwell(media)
        } catch {
          // 焦点移走、播放开始或原服务器失效时，余下的工作一起结束。
        }
      }
    }
    current = task
    return task
  }
}
