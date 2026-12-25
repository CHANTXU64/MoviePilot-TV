// 换台部分（停顿后才换、闲置后第一下只唤醒）改自 Sodalite：Sodalite/Player/LiveZapInput.swift、PlayerViewModel+Zap.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 换台直接在播放列表的当前分类里走，不经过媒体服务器；加上多线路自动切换、频道面板和信息条。

import Foundation
import Observation

/// 全屏看直播：换台、换线路、断线重连，以及画面上显示哪一层界面。
@MainActor
@Observable
final class LiveTVPlayerModel: Identifiable {
  nonisolated deinit {}

  enum Phase: Equatable {
    case loading
    case playing
    case failed(String)
  }

  enum Overlay: Equatable {
    case none
    /// 只显示频道和节目，过几秒自己收起。
    case banner
    /// 带按钮的信息条。
    case controls
    /// 左侧的频道列表。
    case channels
  }

  enum Key {
    case up, down, left, pageUp, pageDown, select, playPause, menu
  }

  /// 换台、重连用到的时间；测试里缩短。
  struct Timing {
    /// 连续按时看得清频道名，停下来才真正换台。换一次台要好几秒，中途按过的不值得载入。
    var zapSettle: Duration = .milliseconds(1200)
    var bannerDuration: Duration = .seconds(4)
    var controlsDuration: Duration = .seconds(10)
    /// 已经在出声、又没有画面的是广播频道，等这么久就不再转圈。
    var audioOnly: Duration = .seconds(5)
    /// 连上了却一直没有画面，超过这个时间就当作播不了。
    var startup: Duration = .seconds(25)
    var reconnectDelay: Duration = .seconds(2)
    /// 稳定播放这么久之后再断开，重连次数重新算。
    var stable: TimeInterval = 60
    /// 遥控器放下这么久会休眠，唤醒它的那一下也会送到，不能算换台。
    var remoteSleep: TimeInterval = 60
  }

  private static let reconnectLimit = 3

  let guide: LiveGuideModel
  let playback: any LiveTVPlayback
  private(set) var channel: LiveTVChannel
  /// 上下键在这个分类里换台。
  private(set) var category: LiveTVCategory
  private(set) var streamIndex = 0
  private(set) var phase: Phase = .loading
  private(set) var isPaused = false
  private(set) var overlay: Overlay = .banner
  /// 还没换过去的频道：连续按上下键时先显示它的名字。
  private(set) var pendingChannel: LiveTVChannel?
  /// 换台方向，1 是往后，-1 是往前，0 不显示箭头。
  private(set) var zapDirection = 0
  /// 正在换线路或重连时的说明。
  private(set) var notice: String?
  private(set) var audioTracks: [LiveTVAudioTrack] = []
  private(set) var selectedAudioID: Int?

  @ObservationIgnored private let timing: Timing
  @ObservationIgnored private let onExit: () -> Void
  @ObservationIgnored private var failedStreams: Set<Int> = []
  @ObservationIgnored private var reconnects = 0
  /// 这条线路出过画面的时间。
  @ObservationIgnored private var playingSince: Date?
  @ObservationIgnored private var lastPress = Date()
  @ObservationIgnored private var isSuspended = false
  @ObservationIgnored private var startupTask: Task<Void, Never>?
  /// 正在播的这一路，换台或退出时要还给服务器。
  @ObservationIgnored private var lease: LiveTVLease?
  @ObservationIgnored private var opening: Task<Void, Never>?
  /// 打开和归还排成一队：有的服务器只能同时开一路，要等上一路还掉。
  @ObservationIgnored private var streamQueue: Task<Void, Never>?
  @ObservationIgnored private var settleTask: Task<Void, Never>?
  @ObservationIgnored private var hideTask: Task<Void, Never>?

  init(
    guide: LiveGuideModel, channel: LiveTVChannel, playback: any LiveTVPlayback, timing: Timing = Timing(),
    onExit: @escaping () -> Void
  ) {
    self.guide = guide
    self.channel = channel
    self.playback = playback
    self.timing = timing
    self.onExit = onExit
    category = guide.category
    playback.onEvent = { [weak self] in self?.receive($0) }
  }

  /// 信息条上显示的频道。
  var displayedChannel: LiveTVChannel { pendingChannel ?? channel }

  /// 焦点在界面的按钮上，方向键归界面用。
  var isInteractive: Bool {
    if case .failed = phase { return true }
    return overlay == .controls || overlay == .channels
  }

  // MARK: 播放

  func start() { tune(to: channel) }

  func tune(to next: LiveTVChannel, category nextCategory: LiveTVCategory? = nil) {
    settleTask?.cancel()
    pendingChannel = nil
    if let nextCategory { category = nextCategory }
    channel = next
    failedStreams = []
    reconnects = 0
    notice = nil
    open(streamAt: 0)
    show(.banner)
  }

  func selectStream(_ index: Int) {
    guard index != streamIndex || phase != .playing else { return }
    failedStreams = []
    reconnects = 0
    notice = nil
    open(streamAt: index)
  }

  func selectAudio(_ id: Int) {
    guard id != selectedAudioID else { return }
    // 直播读过的数据不能回头再读，换音轨要重新连接。
    open(streamAt: streamIndex, audioTrackID: id)
  }

  func retry() { tune(to: channel) }

  private func open(streamAt index: Int, audioTrackID: Int? = nil) {
    streamIndex = index
    phase = .loading
    isPaused = false
    playingSince = nil
    if audioTrackID == nil {
      audioTracks = []
      selectedAudioID = nil
    }
    startupTask?.cancel()
    playback.clear()
    release()
    let previous = streamQueue
    let channel = channel
    let opening = Task {
      await previous?.value
      guard !Task.isCancelled else { return }
      do {
        let next = try await guide.store.open(channel, streamAt: index)
        guard !Task.isCancelled else { return await next.close() }
        lease = next
        playback.load(next, audioTrackID: audioTrackID)
        watchStartup()
      } catch {
        guard !Task.isCancelled else { return }
        Logger.warning("[直播] 频道没有打开：\(PlaybackLog.redacted(String(describing: error)))")
        streamDidStop(message: LiveTVSourceError.message(for: error))
      }
    }
    self.opening = opening
    streamQueue = opening
  }

  private func release() {
    opening?.cancel()
    opening = nil
    let previous = streamQueue, closing = lease
    lease = nil
    streamQueue = Task {
      await previous?.value
      await closing?.close()
    }
  }

  private func watchStartup() {
    startupTask = Task { [timing] in
      for delay in [timing.audioOnly, timing.startup - timing.audioOnly] {
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled, phase == .loading else { return }
        if playback.isPlayingWithoutPicture {
          receive(.ready)
          return
        }
      }
      streamDidStop(message: "这个频道一直没有画面")
    }
  }

  private func receive(_ event: LiveTVPlaybackEvent) {
    if case .failed = phase { return }
    switch event {
    case .ready:
      guard phase == .loading else { return }
      startupTask?.cancel()
      phase = .playing
      notice = nil
      playingSince = Date()
      if overlay == .banner { scheduleHide(after: timing.bannerDuration) }
    case .paused(let paused):
      if phase == .playing, isPaused != paused { isPaused = paused }
    case .audioTracks(let tracks, let selected):
      // 重新连接时引擎会先清空，留着上一份，按钮不闪。
      if !tracks.isEmpty { audioTracks = tracks }
      if let selected { selectedAudioID = selected }
    case .stopped(let failure):
      streamDidStop(message: failure.map { PlaybackFailureMessage.liveMessage(for: $0) } ?? "直播已断开")
      if let failure { Logger.warning("[直播] 线路 \(streamIndex + 1) 播放失败：\(failure.kind ?? "未知")") }
    }
  }

  /// 播过画面的先重连同一条；一直连不上，或者根本没出过画面，就换下一条线路；都不行才提示。
  private func streamDidStop(message: String) {
    startupTask?.cancel()
    if let playingSince {
      if Date().timeIntervalSince(playingSince) >= timing.stable {
        reconnects = 0
        failedStreams = []
      }
      if reconnects < Self.reconnectLimit {
        reconnects += 1
        notice = "直播断开，正在重新连接"
        reopen(streamIndex, after: timing.reconnectDelay)
        return
      }
    }
    failedStreams.insert(streamIndex)
    if let next = channel.streams.indices.first(where: { !failedStreams.contains($0) }) {
      notice = "\(channel.streamTitle(at: streamIndex))无法播放，正在尝试\(channel.streamTitle(at: next))"
      reopen(next, after: .zero)
      return
    }
    playback.stop()
    release()
    notice = nil
    if overlay == .banner || overlay == .controls { show(.none) }
    phase = .failed(message)
  }

  private func reopen(_ index: Int, after delay: Duration) {
    phase = .loading
    startupTask = Task {
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled else { return }
      open(streamAt: index)
    }
  }

  /// App 进后台：直播不能在后台继续，回来时重新连接。
  func suspend() {
    isSuspended = true
    settleTask?.cancel()
    pendingChannel = nil
    startupTask?.cancel()
    playback.stop()
    release()
    if case .failed = phase { return }
    phase = .loading
  }

  func resume() {
    guard isSuspended else { return }
    isSuspended = false
    if case .failed = phase { return }
    open(streamAt: streamIndex)
  }

  func close() {
    settleTask?.cancel()
    startupTask?.cancel()
    hideTask?.cancel()
    playback.onEvent = nil
    playback.stop()
    release()
  }

  // MARK: 换台

  /// 当前分类的频道。分类里只有正在看的这一个，或者它已经不在里面（比如刚取消收藏）时，在全部频道里换。
  private var lineup: [LiveTVChannel] {
    let channels = guide.channels(in: category)
    return channels.count > 1 && channels.contains { $0.id == channel.id } ? channels : guide.channels(in: .all)
  }

  private func zap(by step: Int) {
    let lineup = lineup
    guard lineup.count > 1, let index = lineup.firstIndex(where: { $0.id == displayedChannel.id }) else { return }
    let target = lineup[(index + step + lineup.count) % lineup.count]
    pendingChannel = target
    zapDirection = step
    show(.banner)
    settleTask?.cancel()
    settleTask = Task { [timing] in
      try? await Task.sleep(for: timing.zapSettle)
      guard !Task.isCancelled else { return }
      if target.id == channel.id {
        pendingChannel = nil
        show(.banner)
      } else {
        tune(to: target)
      }
    }
  }

  // MARK: 界面

  func show(_ next: Overlay) {
    if next != .banner || pendingChannel == nil { zapDirection = 0 }
    if overlay != next { overlay = next }
    hideTask?.cancel()
    switch next {
    case .banner where phase == .playing && pendingChannel == nil: scheduleHide(after: timing.bannerDuration)
    case .controls: scheduleHide(after: timing.controlsDuration)
    default: break
    }
  }

  /// 焦点在信息条的按钮之间移动时重新计时；按钮的菜单打开后焦点不在按钮上，先不收起。
  func controlsFocusDidChange(isOnControls: Bool) {
    guard overlay == .controls else { return }
    if isOnControls { scheduleHide(after: timing.controlsDuration) } else { hideTask?.cancel() }
  }

  private func scheduleHide(after delay: Duration) {
    hideTask?.cancel()
    hideTask = Task {
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      show(.none)
    }
  }

  // MARK: 遥控器

  /// 返回 false 时按键交给系统（焦点移动、按下按钮）。
  func handle(_ key: Key, now: Date = Date()) -> Bool {
    let wasAsleep = now.timeIntervalSince(lastPress) >= timing.remoteSleep
    lastPress = now
    switch key {
    case .menu:
      if pendingChannel != nil {
        settleTask?.cancel()
        pendingChannel = nil
        show(.none)
      } else if overlay == .controls || overlay == .channels {
        show(.none)
      } else {
        onExit()
      }
      return true
    case .playPause:
      if phase == .playing { isPaused ? playback.play() : playback.pause() }
      return true
    case .pageUp, .pageDown:
      if overlay != .channels { zap(by: key == .pageUp ? 1 : -1) }
      return true
    case .up, .down:
      // 按钮只有横着一排，上下键照样换台。
      guard overlay != .channels else { return false }
      if wasAsleep, phase == .playing {
        show(.banner)
      } else {
        zap(by: key == .up ? 1 : -1)
      }
      return true
    case .left:
      guard !isInteractive else { return false }
      show(.channels)
      return true
    case .select:
      guard !isInteractive else { return false }
      show(.controls)
      return true
    }
  }
}
