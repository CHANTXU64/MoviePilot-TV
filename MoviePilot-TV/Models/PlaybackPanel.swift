import Foundation

/// 正在重新读取时，已就绪的文件可以操作，重试按钮要留到本轮结束。
nonisolated enum PlaybackPanelLoad: Equatable, Sendable {
  case initial, refreshing, reading(retry: Bool), ready, failed

  var isReading: Bool {
    if case .reading = self { return true }
    return false
  }

  var isRetrying: Bool { self == .refreshing || self == .reading(retry: true) }
  var blocksControls: Bool { self == .initial || self == .refreshing }

  func publishing(partial: Bool) -> Self {
    partial ? .reading(retry: isRetrying) : .ready
  }
}

/// 按下播放时冻结面板展示的文件和轨道。只有自动选择的文件才允许按原规则换用其他副本。
nonisolated struct PlaybackFileChoice<File: Sendable>: Sendable {
  let file: File
  let isFileChosen: Bool
  let pick: EpisodeFilePick?

  var allowsFallback: Bool { !isFileChosen && pick == nil }
}

typealias EpisodePlaybackChoice = PlaybackFileChoice<EpisodeFileCandidate?>

extension QueuedEpisode {
  /// 卡片和面板经同一个入口带入文件归属。自动选择只提示优先核对的副本，不绕过单集匹配和首选。
  static func fromDetail(
    context: EpisodePlaybackContext, episode: MoviePilotEpisode, seasonEpisodes: [MoviePilotEpisode],
    choice: EpisodePlaybackChoice
  ) -> Self {
    let candidate = choice.file ?? choice.pick?.candidate
    let intent: Intent
    if choice.isFileChosen, let candidate {
      intent = .file(candidate, pick: choice.pick)
    } else if var pick = choice.pick {
      pick.candidate = candidate
      intent = .options(pick)
    } else {
      intent = .episode
    }
    return Self(
      context: context.including(candidate), episode: episode, seasonEpisodes: seasonEpisodes,
      preferredFile: intent.candidate?.id ?? choice.pick?.file,
      availableDestination: candidate?.confirmed == true ? candidate?.destination : nil, intent: intent)
  }
}

/// 文件清单的缺口影响整季，分卷进度的缺口只影响对应的集。
nonisolated struct EpisodeReadIssues: Equatable, Sendable {
  var servers: [String] = []
  var parts: [Int: String] = [:]

  func servers(for episode: Int?) -> [String] {
    guard let episode, let server = parts[episode], !servers.contains(server) else { return servers }
    return servers + [server]
  }
}

/// 同一次查找中的后台证据更新复用原截止时间。切换文件只给新轨道独立的读取时间。
@MainActor
final class EpisodePanelRead {
  nonisolated deinit {}

  private(set) var listing: PlaybackPanelRead
  var selectedTracks: PlaybackPanelRead?
  private var sharedReads = 0

  init(_ read: PlaybackPanelRead) {
    listing = read
  }

  func update(_ load: PlaybackPanelLoad?, begin: () -> PlaybackPanelRead) {
    guard load?.isReading != true, load?.blocksControls != true else { return }
    // 默认轨道尚未读完时仍是原来那一轮。手选文件的轨道有自己的时限，不占用清单的时间。
    guard sharedReads == 0 || selectedTracks != nil else { return }
    listing = begin()
  }

  func details(
    using read: (PlaybackPanelRead) async -> EpisodeFileDetails?
  ) async -> EpisodeFileDetails? {
    if let selectedTracks {
      defer {
        if self.selectedTracks?.flightGroup == selectedTracks.flightGroup { self.selectedTracks = nil }
      }
      return await read(selectedTracks)
    }
    sharedReads += 1
    defer { sharedReads -= 1 }
    return await read(listing)
  }
}
