// 换台部分（停顿后才换、闲置后第一下只唤醒）改自 Sodalite：Sodalite/Player/LiveZapInput.swift、PlayerViewModel+Zap.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 换台直接在播放列表的当前分类里走，不经过媒体服务器；加上多线路自动切换、频道面板和信息条。

import Foundation
import Observation

/// 全屏看直播：换台、换线路、断线重连、暂停和倒退，以及画面上显示哪一层界面。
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
    /// 带按钮和进度条。
    case controls
    /// 左侧的频道列表。
    case channels
  }

  enum Key {
    case up, down, left, right, pageUp, pageDown, select, playPause, menu
  }

  /// 换台、重连用到的时间；测试里缩短。
  struct Timing {
    /// 连续按时看得清频道名，停下来才真正换台。换一次台要好几秒，中途按过的不值得载入。
    var zapSettle: Duration = .milliseconds(1200)
    var bannerDuration: Duration = .seconds(4)
    var controlsDuration: Duration = .seconds(10)
    var hintDuration: Duration = .seconds(3)
    /// 倒退、快进停下来这么久才跳过去，连续按时不用每一下都等。
    var seekSettle: Duration = .milliseconds(600)
    /// 按住左右键超过这个时间就连续倒退、快进。
    var holdDelay: Duration = .milliseconds(500)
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
  private static let skipSeconds: TimeInterval = 10
  /// 留下的不到这么多秒时倒不回去，引擎会直接跳回直播。
  private static let shortestRewind: TimeInterval = 2
  /// 出画面后这么久还没有留下内容，就是这个频道不支持倒退。
  private static let timeshiftWarmup: TimeInterval = 20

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
  private var lastZapStep = 0
  /// 正在换线路或重连时的说明。
  private(set) var notice: String?
  private(set) var audioTracks: [LiveTVAudioTrack] = []
  private(set) var selectedAudioID: Int?
  /// 能往回倒多少、现在晚了多少。刚换台、还没有留下内容时为 nil。
  private(set) var timeshift: LiveTVTimeshift?
  /// 正要跳去的时刻。
  private(set) var seekTarget: Date?
  /// 进度条下面的一句话：为什么倒不回去。
  private(set) var hint: String?

  @ObservationIgnored private let timing: Timing
  @ObservationIgnored private let onExit: () -> Void
  @ObservationIgnored private var failedStreams: Set<Int> = []
  @ObservationIgnored private var reconnects = 0
  /// 这条线路出过画面的时间。
  @ObservationIgnored private var playingSince: Date?
  @ObservationIgnored private var lastPress = Date()
  /// 换到这个频道之后出过画面。
  @ObservationIgnored private var lastPlayingStream: Int?
  /// 自己选过的音轨，重新连接时接着用。
  @ObservationIgnored private var chosenAudioID: Int?
  @ObservationIgnored private var isSuspended = false
  @ObservationIgnored private var startupTask: Task<Void, Never>?
  /// 正在播的这一路，换台或退出时要还给服务器。
  @ObservationIgnored private var lease: LiveTVLease?
  @ObservationIgnored private var opening: Task<Void, Never>?
  /// 打开和归还排成一队：有的服务器只能同时开一路，要等上一路还掉。
  @ObservationIgnored private var streamQueue: Task<Void, Never>?
  @ObservationIgnored private var settleTask: Task<Void, Never>?
  @ObservationIgnored private var hideTask: Task<Void, Never>?
  @ObservationIgnored private var seekTask: Task<Void, Never>?
  @ObservationIgnored private var holdTask: Task<Void, Never>?
  @ObservationIgnored private var hintTask: Task<Void, Never>?
  @ObservationIgnored private var isTimelineFocused = false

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
  }

  /// 信息条上显示的频道。
  var displayedChannel: LiveTVChannel { pendingChannel ?? channel }

  /// 换台方向，1 是往后，-1 是往前，0 不显示箭头。
  var zapDirection: Int { pendingChannel == nil ? 0 : lastZapStep }

  /// 焦点在界面的按钮上，方向键归界面用。
  var isInteractive: Bool { isFailed || overlay == .controls || overlay == .channels }

  private var isFailed: Bool { if case .failed = phase { true } else { false } }

  // MARK: 播放

  func start() { tune(to: channel) }

  func selectChannel(_ next: LiveTVChannel, in category: LiveTVCategory) {
    if next.id == channel.id, phase == .playing {
      self.category = category
      show(.none)
    } else {
      tune(to: next, category: category)
    }
  }

  func tune(to next: LiveTVChannel, category nextCategory: LiveTVCategory? = nil) {
    settleTask?.cancel()
    pendingChannel = nil
    if let nextCategory { category = nextCategory }
    channel = next
    failedStreams = []
    reconnects = 0
    lastPlayingStream = nil
    chosenAudioID = nil
    notice = nil
    open(streamAt: 0)
    show(.banner)
  }

  func selectStream(_ index: Int) {
    guard index != streamIndex || phase != .playing else { return }
    failedStreams = []
    reconnects = 0
    chosenAudioID = nil
    notice = nil
    open(streamAt: index)
  }

  func selectAudio(_ id: Int) {
    guard id != selectedAudioID else { return }
    chosenAudioID = id
    // 有些频道播放器手里留着每条音轨，直接换。其余的读过不能回头再读，要重新连接。
    if phase == .playing, playback.switchAudio(to: id) { return }
    open(streamAt: streamIndex)
  }

  func retry() { tune(to: channel) }

  private func open(streamAt index: Int) {
    let audioTrackID = chosenAudioID
    streamIndex = index
    phase = .loading
    isPaused = false
    playingSince = nil
    cancelSeek()
    timeshift = nil
    if audioTrackID == nil {
      audioTracks = []
      selectedAudioID = nil
    }
    startupTask?.cancel()
    playback.clear()
    release()
    let previous = streamQueue
    let channel = channel
    let opening = Task { [weak self, store = guide.store] in
      await previous?.value
      guard !Task.isCancelled else { return }
      do {
        let next = try await store.open(channel, streamAt: index)
        guard let self, !Task.isCancelled else { return await next.close() }
        lease = next
        playback.onEvent = { [weak self] in self?.receive($0) }
        playback.load(next, audioTrackID: audioTrackID)
        watchStartup()
      } catch {
        guard let self, !Task.isCancelled else { return }
        Logger.warning("[直播] 频道没有打开：\(PlaybackLog.redacted(String(describing: error)))")
        streamDidStop(message: LiveTVSourceError.message(for: error))
      }
    }
    self.opening = opening
    streamQueue = opening
  }

  private func release() {
    playback.onEvent = nil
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
    startupTask = Task { [weak self, timing] in
      for delay in [timing.audioOnly, timing.startup - timing.audioOnly] {
        try? await Task.sleep(for: delay)
        guard let self, !Task.isCancelled, phase == .loading else { return }
        if playback.isPlayingWithoutPicture {
          receive(.ready)
          return
        }
      }
      self?.streamDidStop(message: "这个频道一直没有画面")
    }
  }

  private func receive(_ event: LiveTVPlaybackEvent) {
    if isFailed { return }
    switch event {
    case .ready:
      guard phase == .loading else { return }
      startupTask?.cancel()
      phase = .playing
      notice = nil
      playingSince = Date()
      lastPlayingStream = streamIndex
      guide.favorites.recordWatched(channel)
      if overlay == .banner { refreshHide() }
    case .paused(let paused):
      if phase == .playing, isPaused != paused { isPaused = paused }
    case .audioTracks(let tracks, let selected):
      // 重新连接时引擎会先清空，留着上一份，按钮不闪。
      if !tracks.isEmpty { audioTracks = tracks }
      if let selected { selectedAudioID = selected }
    case .timeshift(let next):
      timeshift = next
    case .stopped(let failure):
      streamDidStop(message: failure.map { PlaybackFailureMessage.liveMessage(for: $0) } ?? "直播已断开")
      if let failure { Logger.warning("[直播] 线路 \(streamIndex + 1) 播放失败：\(failure.kind ?? "未知")") }
    }
  }

  /// 播过画面的先重连同一条，连不上就换下一条线路。都不行时，刚才还能看的频道多半是网络或服务器一时断开，
  /// 隔一会儿再试几次；一直没出过画面的直接提示。
  private func streamDidStop(message: String) {
    startupTask?.cancel()
    if let playingSince, Date().timeIntervalSince(playingSince) >= timing.stable {
      reconnects = 0
      failedStreams = []
    }
    let next = channel.streams.indices.first { $0 != streamIndex && !failedStreams.contains($0) }
    if let lastPlayingStream, playingSince != nil || next == nil, reconnects < Self.reconnectLimit {
      if playingSince == nil { failedStreams = [] }
      reconnects += 1
      notice = "直播断开，正在重新连接"
      if lastPlayingStream != streamIndex { chosenAudioID = nil }
      reopen(lastPlayingStream, after: timing.reconnectDelay * reconnects)
      return
    }
    failedStreams.insert(streamIndex)
    if let next {
      chosenAudioID = nil
      notice = "\(channel.streamTitle(at: streamIndex))无法播放，正在尝试\(channel.streamTitle(at: next))"
      reopen(next, after: .zero)
      return
    }
    playback.stop()
    release()
    notice = nil
    if overlay != .channels { show(.none) }
    phase = .failed(message)
  }

  private func reopen(_ index: Int, after delay: Duration) {
    release()
    cancelSeek()
    playback.clear()
    phase = .loading
    startupTask = Task { [weak self] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled else { return }
      self?.open(streamAt: index)
    }
  }

  /// App 进后台：直播不能在后台继续，回来时重新连接。
  func suspend() {
    isSuspended = true
    settleTask?.cancel()
    cancelSeek()
    pendingChannel = nil
    startupTask?.cancel()
    playback.stop()
    release()
    if isFailed { return }
    phase = .loading
  }

  func resume() {
    guard isSuspended else { return }
    isSuspended = false
    if isFailed { return }
    open(streamAt: streamIndex)
  }

  func close() {
    settleTask?.cancel()
    startupTask?.cancel()
    hideTask?.cancel()
    hintTask?.cancel()
    cancelSeek()
    playback.onEvent = nil
    playback.stop()
    release()
  }

  // MARK: 暂停和倒退

  var isBehindLive: Bool { (timeshift?.behind ?? 0) > 0 }

  /// 画面上的内容是什么时候播出的。
  func position(at now: Date) -> Date { seekTarget ?? now.addingTimeInterval(-(timeshift?.behind ?? 0)) }

  /// 挪到这个时刻，停下来才真正跳过去。
  func seek(to date: Date, now: Date = Date()) {
    guard phase == .playing, let timeshift else { return }
    let target = min(now, max(now.addingTimeInterval(-timeshift.depth), date))
    // 已经在直播上，再往前没有内容。
    if seekTarget == nil, timeshift.behind == 0, target == now { return }
    seekTarget = target
    refreshHide()
    commitSeek(after: timing.seekSettle)
  }

  func returnToLive() {
    guard phase == .playing else { return }
    if !isBehindLive, seekTarget == nil {
      if isPaused { playback.play() }
      return
    }
    seek(to: .distantFuture)
    if seekTarget != nil { commitSeek(thenPlay: true) }
  }

  private func commitSeek(after delay: Duration = .zero, thenPlay: Bool = false) {
    seekTask?.cancel()
    seekTask = Task { [weak self] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled, let target = self?.seekTarget else { return }
      await self?.playback.seek(behindLive: max(0, Date().timeIntervalSince(target)))
      guard !Task.isCancelled else { return }
      self?.seekTarget = nil
      if thenPlay { self?.playback.play() }
    }
  }

  private func cancelSeek() {
    holdTask?.cancel()
    seekTask?.cancel()
    seekTarget = nil
  }

  private func skip(by seconds: TimeInterval) {
    guard phase == .playing else { return }
    let now = Date(), position = position(at: now), depth = timeshift?.depth ?? 0
    if seconds < 0 {
      if depth < Self.shortestRewind {
        let watched = playingSince.map { now.timeIntervalSince($0) } ?? 0
        return showHint(watched < Self.timeshiftWarmup ? "刚开始看，还不能倒退" : "这个频道不能倒退")
      }
      if position <= now.addingTimeInterval(1 - depth) { return showHint("已经退到最早的地方") }
    }
    showHint(nil)
    seek(to: position.addingTimeInterval(seconds), now: now)
  }

  private func showHint(_ text: String?) {
    hintTask?.cancel()
    if hint != text { hint = text }
    guard text != nil else { return }
    hintTask = Task { [weak self, timing] in
      try? await Task.sleep(for: timing.hintDuration)
      if !Task.isCancelled { self?.hint = nil }
    }
  }

  private func startSkipping(by seconds: TimeInterval) {
    skip(by: seconds)
    holdTask?.cancel()
    holdTask = Task { [weak self, timing] in
      try? await Task.sleep(for: timing.holdDelay)
      while !Task.isCancelled, self?.isTimelineFocused == true {
        self?.skip(by: seconds)
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  private func togglePause() {
    guard phase == .playing else { return }
    if seekTarget != nil {
      commitSeek(thenPlay: true)
    } else if isPaused {
      playback.play()
    } else {
      playback.pause()
      if overlay != .channels { show(.controls) }
    }
  }

  // MARK: 换台

  /// 当前分类的频道。分类里只有正在看的这一个，或者它已经不在里面（比如刚取消收藏）时，在全部频道里换。
  private var lineup: [LiveTVChannel] {
    let channels = guide.channels(in: category)
    return channels.count > 1 && channels.contains { $0.id == channel.id } ? channels : guide.channels(in: .all)
  }

  /// 换到分类里的上一个或下一个频道。连着按时先只换名字，停下来才真正换。
  private func zap(by step: Int) {
    let lineup = lineup
    guard lineup.count > 1, let index = lineup.firstIndex(where: { $0.id == displayedChannel.id }) else { return }
    let target = lineup[(index + step + lineup.count) % lineup.count]
    pendingChannel = target
    lastZapStep = step
    show(.banner)
    settleTask?.cancel()
    settleTask = Task { [weak self, timing] in
      try? await Task.sleep(for: timing.zapSettle)
      guard !Task.isCancelled else { return }
      self?.commitZap()
    }
  }

  private func commitZap() {
    guard let target = pendingChannel else { return }
    cancelZap()
    if target.id != channel.id { tune(to: target) } else { show(isFailed ? .none : overlay) }
  }

  private func cancelZap() {
    settleTask?.cancel()
    pendingChannel = nil
    refreshHide()
  }

  // MARK: 界面

  func show(_ next: Overlay) {
    // 刚按过上下键时马上换过去。等频道列表打开之后再换，会把它关掉。
    if next == .channels { commitZap() }
    if overlay != next {
      // 按钮和进度条出来时焦点就在进度条上。界面还没画好时，接着按左右键也要有反应。
      isTimelineFocused = next == .controls
      overlay = next
      if next != .controls { keyDidEnd(); showHint(nil) }
    }
    refreshHide()
  }

  /// 焦点在按钮之间移动时重新计时；按钮的菜单打开后焦点不在按钮上，先不收起。
  func controlsFocusDidChange(isOnControls: Bool, isOnTimeline: Bool = false) {
    isTimelineFocused = isOnTimeline
    if !isOnTimeline { keyDidEnd() }
    guard overlay == .controls else { return }
    if isOnControls { refreshHide() } else { hideTask?.cancel() }
  }

  /// 重新算什么时候自己收起。
  private func refreshHide() {
    hideTask?.cancel()
    let delay: Duration
    switch overlay {
    case .banner where phase == .playing && pendingChannel == nil: delay = timing.bannerDuration
    case .controls: delay = timing.controlsDuration
    default: return
    }
    hideTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.show(.none)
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
        cancelZap()
        show(.none)
      } else if seekTarget != nil {
        cancelSeek()
      } else if overlay == .channels || overlay == .controls || (overlay == .banner && phase == .playing) {
        show(.none)
      } else {
        onExit()
      }
      return true
    case .playPause:
      cancelZap()
      togglePause()
      return true
    case .pageUp, .pageDown:
      if overlay != .channels { zap(by: key == .pageUp ? 1 : -1) }
      return true
    case .up, .down:
      // 按钮和进度条上下排着，这时方向键用来移动焦点。
      guard overlay != .channels, overlay != .controls else { return false }
      if wasAsleep, phase == .playing { show(.banner) } else { zap(by: key == .up ? 1 : -1) }
      return true
    case .left, .right:
      if overlay == .controls, isTimelineFocused {
        startSkipping(by: key == .left ? -Self.skipSeconds : Self.skipSeconds)
        return true
      }
      guard key == .left, !isInteractive else { return false }
      show(.channels)
      return true
    case .select:
      if pendingChannel != nil {
        commitZap()
      } else if overlay == .controls, isTimelineFocused {
        togglePause()
      } else if isInteractive {
        return false
      } else {
        show(.controls)
      }
      return true
    }
  }

  /// 按键松开。
  func keyDidEnd() { holdTask?.cancel() }
}
