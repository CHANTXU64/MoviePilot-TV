//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/MediaPlayerManager/MediaSegmentObserver.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：使用当前文件的服务器标记和章节。手动和自动都交给同一个 MediaSession 执行。
//

import Combine
import Foundation
import Observation

@MainActor
@Observable
final class MediaSegmentObserver {
  nonisolated deinit {}

  struct Action: Equatable {
    let generation: UInt64
    let segment: MediaSegment
    let nextID: String?
    let episode: QueuedEpisode?
    let configuration: MediaPlaybackConfiguration?

    init(generation: UInt64, segment: MediaSegment, next: PlaybackIntent? = nil) {
      self.generation = generation
      self.segment = segment
      nextID = next?.item.id
      episode = next?.item.queuedEpisode
      configuration = next?.configuration
    }
  }

  @ObservationIgnored weak var controls: VideoPlayer.ViewState?
  @ObservationIgnored private weak var screen: MediaSession?
  @ObservationIgnored private var preferences: AnyCancellable?
  @ObservationIgnored private var previous: Double?
  @ObservationIgnored private var fromZero = false
  private enum SeekState { case none, started, skippedIntro }
  @ObservationIgnored private var seekState = SeekState.none
  @ObservationIgnored private var suppressed = Set<PlaybackSkipKind>()
  @ObservationIgnored private var duration: Double?
  private var generation: UInt64?
  private var modes: [PlaybackSkipKind: PlaybackSkipMode] = [:]
  private var bufferedAction: Action?
  private(set) var current: MediaSegment? {
    didSet { cancelAutomaticSkip() }
  }
  private(set) var segments: [MediaSegment] = []

  func prepare(_ screen: MediaSession) {
    self.screen = screen
    controls?.containerView?.cancelPlayPause()
    let playback = screen.session.playback
    switch playback.transition.operation {
    case .item:
      suppressed.removeAll()
      fromZero = screen.session.startSeconds == 0 && !playback.isAdditionalPart
    case .retry:
      fromZero = fromZero && screen.session.startSeconds == 0 && !playback.isAdditionalPart
    case .version, .part, .restore, .restart:
      fromZero = false
    }
    previous = nil
    generation = nil
    current = nil
    seekState = .none
    duration = nil
    segments = []
    if preferences == nil, let account = screen.session.scope.apiService?.accountData {
      readModes(account)
      preferences = account.changes(for: [.skipIntro, .playNextAtCredits])
        .sink { [weak self, weak account] _ in
          guard let account else { return }
          self?.readModes(account)
        }
    }
  }

  func stop() {
    controls?.containerView?.cancelPlayPause()
    preferences = nil
    current = nil
    screen = nil
  }

  private func readModes(_ account: AccountDataScope) {
    let updated = Dictionary(uniqueKeysWithValues: PlaybackSkipKind.allCases.map { ($0, $0.mode(in: account)) })
    if let kind = bufferedAction?.segment.kind, modes[kind] != updated[kind] { cancelAutomaticSkip() }
    modes = updated
  }

  func updateDuration(_ seconds: Double?) {
    guard let screen else { return }
    let fileDuration = screen.session.item.kind == .episode && !screen.session.isPlayingExtra ? seconds : nil
    guard duration != fileDuration else { return }
    duration = fileDuration
    guard let seconds = fileDuration else {
      segments = []
      current = nil
      return
    }
    segments = MediaSegment.resolve(source: screen.session.mediaSource, duration: seconds)
    if let current, !segments.contains(current) { self.current = nil }
  }

  private func applies(_ segment: MediaSegment, to screen: MediaSession) -> Bool {
    guard let mode = modes[segment.kind], mode != .off else { return false }
    return belongsToCurrentFile(segment, on: screen)
  }

  /// 非首段的 OP 和非末段的 ED 既不能执行，也不能占用本集其他分段的自动机会。
  private func belongsToCurrentFile(_ segment: MediaSegment, on screen: MediaSession) -> Bool {
    let session = screen.session
    guard !session.isPlayingExtra else { return false }
    switch segment {
    case .intro: return !session.playback.isAdditionalPart
    case .credits:
      // 播放开始后还可能补齐分段信息，视图随播放条目发布的分段刷新。
      _ = screen.playbackItem?.parts
      guard session.partLoad == nil, session.item.partList != .unverified else { return false }
      if session.item.hasMultipleParts {
        guard let index = session.playback.currentPartIndex else { return false }
        return index + 1 == session.item.parts.count
      }
      return true
    }
  }

  var visibleSegments: [MediaSegment] {
    guard !segments.isEmpty, let screen else { return [] }
    return segments.filter { applies($0, to: screen) }
  }

  /// 在按键按下、第二次松开和自动执行时都从当前条目核对，队列可能刚刚补齐或已经变化。
  var action: Action? { availableAction(fromMenu: false) }
  var introMenuAction: Action? { availableAction(fromMenu: true) }

  private func availableAction(fromMenu: Bool) -> Action? {
    guard bufferedAction == nil, let current, let screen, let generation, screen.enginePlayer.generation == generation,
      screen.session.scope.isActive, screen.state == .playback, !screen.isPlayerCovered,
      screen.activity == nil, !screen.enginePlayer.isSeeking, !screen.enginePlayer.isBuffering,
      applies(current, to: screen) else { return nil }
    if fromMenu && current.kind != .intro { return nil }
    switch screen.playbackRequestStatus {
    case .playing: guard screen.enginePlayer.isPlaying else { return nil }
    case .paused: guard fromMenu, screen.enginePlayer.status == .paused else { return nil }
    }
    switch current {
    case .intro:
      guard screen.canSeek else { return nil }
      return Action(generation: generation, segment: current)
    case .credits:
      guard let queue = screen.queue as? MoviePilotEpisodeQueue, !queue.nextNeedsRecheck,
        let next = queue.nextItem, let id = next.item.id, id != screen.session.item.id else { return nil }
      return Action(generation: generation, segment: current, next: next)
    }
  }

  func cancelAutomaticSkip() {
    if bufferedAction != nil { bufferedAction = nil }
  }

  func seekStarted() {
    controls?.containerView?.cancelSkipShortcut()
    current = nil
    seekState = .started
    fromZero = false
  }

  func introSkipLanded() {
    seekState = .skippedIntro
  }

  /// 自动次数属于一集。载入和跳转只改变时间轴，不能让用户已经退回去看的片头再次自动跳走。
  func confirm(_ position: Double, playing: Bool, generation: UInt64) {
    guard !segments.isEmpty, let screen, let duration, position.isFinite, !screen.isSeeking else { return }
    if self.generation != generation {
      if self.generation != nil {
        fromZero = false
        seekState = .none
      }
      self.generation = generation
      previous = nil
      current = nil
    }
    let segment = segments.first { $0.offersAction(at: position, duration: duration) }
    // 播放意图仍在时，缓冲采样不能推进自然播放游标。主动暂停和手动跳入仍按手动处理。
    if screen.playbackRequestStatus == .playing &&
      ((!playing && screen.enginePlayer.status != .paused) || screen.enginePlayer.isBuffering || screen.activity == .buffering) {
      if current != nil, current != segment { current = nil }
      return
    }
    let last = previous
    previous = position
    // 解码可能落在请求位置之前。成功跳过后，离开片头或再次主动跳转才允许重新提示。
    if seekState == .skippedIntro, segments.contains(where: { $0.kind == .intro && $0.contains(position, duration: duration) }) {
      return
    }
    if seekState != .none || (last.map { position + 0.5 < $0 } ?? false) {
      seekState = .none
      for candidate in segments where belongsToCurrentFile(candidate, on: screen) {
        let crossedBackwards = position < candidate.start && candidate.start <= (last ?? position)
        if candidate.contains(position, duration: duration) || crossedBackwards { suppressed.insert(candidate.kind) }
      }
    }
    guard let segment else {
      if current != nil { current = nil }
      return
    }
    let waiting = segment.kind == .intro && modes[.intro] == .afterFirst
      && screen.session.episode == nil && screen.session.episodeContextLoad != nil
    if position < segment.start {
      // 片头预告只开放手动操作。自动模式在真正跨过起点时才进入片段。
      let manual = suppressed.contains(segment.kind) || (!waiting && !shouldAutoSkip(segment.kind, session: screen.session))
      let upcoming = manual ? segment : nil
      if current != upcoming { current = upcoming }
      return
    }
    let initial = fromZero && segment.kind == .intro && position < 2
    if current == segment {
      // 恢复时仍需同一片段、同一下一集。不能改用缓冲期间才出现的新目标。
      guard let bufferedAction else { return }
      cancelAutomaticSkip()
      if playing, action == bufferedAction {
        scheduleAutomaticSkip(bufferedAction, atOpening: initial)
      }
      return
    }
    // 文件入口可能还在补剧集组和季集号。只给零点开场很短的判断窗口，不阻塞画面。
    let entered = last.map { $0 < segment.start } ?? false
    let automatic = playing && screen.playbackRequestStatus == .playing && (entered || initial)
      && !suppressed.contains(segment.kind) && shouldAutoSkip(segment.kind, session: screen.session)
    if initial && screen.playbackRequestStatus == .playing {
      if screen.isPlayerCovered || screen.state != .playback || waiting { return }
      if automatic && (!screen.canSeek || controls?.allowsAutomaticSkip(atOpening: true) != true) { return }
    }
    current = segment
    guard automatic, !waiting, let request = action else { return }
    scheduleAutomaticSkip(request, atOpening: initial)
  }

  private func scheduleAutomaticSkip(_ request: Action, atOpening: Bool) {
    guard controls?.allowsAutomaticSkip(atOpening: atOpening) == true else { return }
    // 时钟同步发布时，播放会话还可能因续播越界或光盘标题校正而重载引擎。
    Task { @MainActor [weak self] in
      guard let self, let screen, screen.enginePlayer.generation == request.generation,
        current == request.segment, !suppressed.contains(request.segment.kind),
        screen.playbackRequestStatus == .playing, shouldAutoSkip(request.segment.kind, session: screen.session)
      else { return }
      guard controls?.allowsAutomaticSkip(atOpening: atOpening) == true else {
        if atOpening { current = nil }
        return
      }
      // 入段采样可播，主线程执行前才开始缓冲。只保留这一次机会，等下一次可播放采样。
      if screen.enginePlayer.isBuffering || screen.activity == .buffering {
        bufferedAction = request
        return
      }
      perform(request)
    }
  }

  private func shouldAutoSkip(_ kind: PlaybackSkipKind, session: PlaybackSession) -> Bool {
    switch modes[kind] {
    case .automatic: return true
    case .afterFirst:
      let item = session.item
      if let end = item.episodeNumberEnd, end != item.episodeNumber { return false }
      if let episode = session.episode?.episode {
        return episode.seasonNumber > 0 && (episode.episodeNumber ?? 0) > 1
      }
      return (item.seasonNumber ?? 0) > 0 && (item.episodeNumber ?? 0) > 1
    default: return false
    }
  }

  func perform(_ request: Action, fromMenu: Bool = false) {
    guard let screen, availableAction(fromMenu: fromMenu) == request else { return }
    suppressed.insert(request.segment.kind)
    if let target = request.segment.introSkipTarget {
      screen.seek(to: .seconds(target), skippingIntro: true)
    } else if let next = screen.queue?.nextItem {
      screen.playNewItem(intent: next)
    }
  }
}
