// 预约状态（按下马上变、失败变回来、再以服务器的列表为准）改自 Sodalite：Sodalite/Features/LiveTV/LiveTimerStore.swift
// 录像列表的分组、删除和取消改自 Sodalite：Sodalite/Features/LiveTV/RecordingsViewModel.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 经 `LiveTVRecorder` 操作，Emby 和 Dispatcharr 共用；去掉收藏。
// - 节目有没有预约按服务器的录制列表算，不逐个记录节目的预约编号。

import Foundation
import Observation

/// 服务器上的录制：节目单、节目详情和录像页共用一份。
@MainActor
@Observable
final class LiveTVRecordings {
  nonisolated deinit {}

  /// 预约的、正在录的和录好的。还没读到时为 nil。
  private struct Snapshot {
    var recordings: [LiveTVRecording]
    var rules: [LiveTVSeriesRule]
  }
  private var snapshot: Snapshot?
  private var loaded: [LiveTVRecording] { snapshot?.recordings ?? [] }
  private var loadedRules: [LiveTVSeriesRule] { snapshot?.rules ?? [] }
  /// 新增预约的回执不一定有编号，读到新清单之前保留标记，不猜可取消的对象。
  private var accepted: Set<Target> = []
  private(set) var loadError: String?
  /// 最近一次操作失败的原因，提示过就清掉。
  var changeError: String?

  /// 按下之后、服务器答复之前，先按想要的结果显示。
  private var pending: Set<Target> = []
  private var stoppingIDs: Set<String> = []
  private var removedIDs: Set<String> = []
  private var removedRuleIDs: Set<String> = []

  private enum Target: Hashable {
    case airing(channelID: String, start: Date, end: Date, title: String)
    case series(String, channelID: String)

    static func program(_ value: LiveTVProgram, channelID: String) -> Self {
      .airing(channelID: channelID, start: value.start, end: value.end, title: value.title)
    }
  }

  @ObservationIgnored private let recorder: any LiveTVRecorder
  @ObservationIgnored private var latestLoad = 0
  @ObservationIgnored private var changes: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var isActive = true

  func invalidate() {
    isActive = false
    changes.values.forEach { $0.cancel() }
    changes.removeAll()
  }

  init(recorder: any LiveTVRecorder) { self.recorder = recorder }

  // MARK: 读取

  func load(notifyOnFailure: Bool = false) async {
    guard isActive else { return }
    latestLoad += 1
    let id = latestLoad
    do {
      async let recordings = recorder.recordings()
      async let rules = recorder.seriesRules()
      let next = try await Snapshot(recordings: recordings, rules: rules)
      guard isActive, id == latestLoad, !Task.isCancelled else { return }
      snapshot = next
      accepted.removeAll()
      loadError = nil
    } catch {
      guard isActive, id == latestLoad, !Task.isCancelled else { return }
      let message = LiveTVSourceError.message(for: error)
      loadError = message
      if notifyOnFailure, changeError == nil {
        changeError = "暂时无法更新录像列表：\(message)"
      }
    }
  }

  // MARK: 录像页

  var hasLoaded: Bool { snapshot != nil }
  private var items: [LiveTVRecording] { loaded.filter { !removedIDs.contains($0.id) } }

  /// 停录后整理期间保留原来的排序，录好的按时间从新到旧。
  var library: [LiveTVRecording] {
    func order(_ item: LiveTVRecording) -> (Int, Date) {
      (item.status == .recording || item.status == .processing ? 1 : 0, item.start ?? .distantPast)
    }
    return items.filter { $0.status != .scheduled }.sorted { order($0) > order($1) }
  }

  var scheduled: [LiveTVRecording] {
    items.filter { $0.status == .scheduled }.sorted { ($0.start ?? .distantFuture) < ($1.start ?? .distantFuture) }
  }

  var rules: [LiveTVSeriesRule] { loadedRules.filter { !removedRuleIDs.contains($0.id) } }

  func open(_ recording: LiveTVRecording) async throws -> LiveTVFile { try await recorder.open(recording) }

  private func stale() {
    guard isActive else { return }
    changeError = LiveTVSourceError.recordingChanged.message
    // 触发旧菜单后，页面可能已经开始了更新的读取。
    Task { [weak self, latestLoad] in
      guard let self, self.latestLoad == latestLoad else { return }
      await load()
    }
  }

  /// 确认框和菜单带回原来的目标。状态或归属变化时不再执行。
  func cancel(_ recording: LiveTVRecording) {
    guard isActive, !stoppingIDs.contains(recording.id), !removedIDs.contains(recording.id) else { return }
    guard loaded.contains(where: { $0.matchesTarget(recording) }) else { return stale() }
    if recording.status == .recording {
      stoppingIDs.insert(recording.id)
    } else {
      removedIDs.insert(recording.id)
    }
    change({ try await $0.cancel(recording) }, accepted: {
      if recording.status == .recording {
        // 停录保留录像行。等服务器返回可播放的文件，期间不再显示录制标记或停录操作。
        if let index = self.loaded.firstIndex(where: { $0.matchesTarget(recording) }) {
          self.snapshot?.recordings[index].status = .processing
        }
      } else {
        self.snapshot?.recordings.removeAll { $0.matchesTarget(recording) }
      }
    }) {
      self.stoppingIDs.remove(recording.id)
      self.removedIDs.remove(recording.id)
    }
  }

  func delete(_ recording: LiveTVRecording) {
    guard isActive, recording.canDelete, !removedIDs.contains(recording.id) else { return }
    guard loaded.contains(where: { $0.canDelete && $0.matchesTarget(recording) }) else { return stale() }
    removedIDs.insert(recording.id)
    change({ try await $0.delete(recording) }, accepted: {
      self.snapshot?.recordings.removeAll { $0.matchesTarget(recording) }
    }) { self.removedIDs.remove(recording.id) }
  }

  func cancel(_ rule: LiveTVSeriesRule) {
    guard isActive, !removedRuleIDs.contains(rule.id) else { return }
    guard loadedRules.contains(rule) else { return stale() }
    removedRuleIDs.insert(rule.id)
    change({ try await $0.cancelSeries(rule) }, accepted: {
      self.snapshot?.rules.removeAll { $0 == rule }
    }) { self.removedRuleIDs.remove(rule.id) }
  }

  // MARK: 节目

  func trackMarks() { _ = (snapshot, pending, accepted, removedIDs) }

  func recording(of program: LiveTVProgram, on channel: LiveTVChannel) -> LiveTVRecording? {
    let matches = items.filter { $0.covers(program, on: channel) }
    return matches.count == 1 ? matches.first : nil
  }

  func isChanging(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    if pending.contains(.program(program, channelID: channel.id)) { return true }
    return loaded.contains {
      $0.covers(program, on: channel) && (stoppingIDs.contains($0.id) || removedIDs.contains($0.id))
    }
  }

  func isChangingSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    let title = LiveTVSeriesTitle.name(in: program.title)
    return pending.contains(.series(title, channelID: channel.id)) || loadedRules.contains {
      $0.title == title && $0.channelID == channel.id && removedRuleIDs.contains($0.id)
    }
  }

  func isRecording(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    let target = Target.program(program, channelID: channel.id)
    return pending.contains(target) || accepted.contains(target) || items.contains { $0.covers(program, on: channel) }
  }

  func isRecordingSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    let title = LiveTVSeriesTitle.name(in: program.title)
    let target = Target.series(title, channelID: channel.id)
    return pending.contains(target) || accepted.contains(target) || rules.contains { $0.title == title && $0.channelID == channel.id }
  }

  func rule(for program: LiveTVProgram, on channel: LiveTVChannel) -> LiveTVSeriesRule? {
    let title = LiveTVSeriesTitle.name(in: program.title)
    let matches = rules.filter { $0.title == title && $0.channelID == channel.id }
    return matches.count == 1 ? matches.first : nil
  }

  func record(_ program: LiveTVProgram, on channel: LiveTVChannel) {
    guard isActive, !isChanging(program, on: channel) else { return }
    guard !isRecording(program, on: channel), program.end > Date() else { return stale() }
    add(.program(program, channelID: channel.id)) { try await $0.record(program, on: channel) }
  }

  func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) {
    guard isActive, !isChangingSeries(program, on: channel) else { return }
    guard !isRecordingSeries(program, on: channel), program.end > Date() else { return stale() }
    add(.series(LiveTVSeriesTitle.name(in: program.title), channelID: channel.id)) {
      try await $0.recordSeries(program, on: channel)
    }
  }

  private func add(_ target: Target, _ work: @escaping (any LiveTVRecorder) async throws -> Void) {
    pending.insert(target)
    change(work, accepted: { self.accepted.insert(target) }) { self.pending.remove(target) }
  }

  /// 先合入明确回执，再用服务器完整清单核对，刷新失败不撤销已经生效的操作。
  private func change(
    _ work: @escaping (any LiveTVRecorder) async throws -> Void,
    accepted: @escaping () -> Void, completion: @escaping () -> Void
  ) {
    let id = UUID()
    changes[id] = Task {
      defer {
        completion()
        changes[id] = nil
      }
      do {
        try Task.checkCancellation()
        try await work(recorder)
        guard isActive, !Task.isCancelled else { return }
        accepted()
      } catch {
        guard isActive, !Task.isCancelled else { return }
        if error as? LiveTVSourceError == .seriesPartiallyCancelled { accepted() }
        Logger.warning("[直播] 录制操作失败：\(PlaybackLog.redacted(String(describing: error)))")
        changeError = LiveTVSourceError.message(for: error)
      }
      await load(notifyOnFailure: true)
    }
  }
}
