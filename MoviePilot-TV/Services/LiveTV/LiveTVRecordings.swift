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
  private var loaded: [LiveTVRecording]?
  private var loadedRules: [LiveTVSeriesRule] = []
  private(set) var loadError: String?
  /// 最近一次操作失败的原因，提示过就清掉。
  var changeError: String?

  /// 按下之后、服务器答复之前，先按想要的结果显示。
  private var pending: [Target: Bool] = [:]
  private var stoppingIDs: Set<String> = []
  private var removedIDs: Set<String> = []
  private var removedRuleIDs: Set<String> = []

  private enum Target: Hashable {
    case program(LiveTVProgram, channelID: String)
    case series(String, channelID: String)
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

  func load() async {
    guard isActive else { return }
    latestLoad += 1
    let id = latestLoad
    do {
      async let recordings = recorder.recordings()
      async let rules = recorder.seriesRules()
      let items = try await recordings
      guard id == latestLoad, !Task.isCancelled else { return }
      loaded = items
      let currentRules = try await rules
      guard id == latestLoad, !Task.isCancelled else { return }
      loadedRules = currentRules
      loadError = nil
    } catch {
      guard id == latestLoad, !Task.isCancelled else { return }
      loadError = LiveTVSourceError.message(for: error)
    }
  }

  // MARK: 录像页

  var hasLoaded: Bool { loaded != nil }
  private var items: [LiveTVRecording] { (loaded ?? []).filter { !removedIDs.contains($0.id) } }

  /// 正在录的在前，其余新的在前。
  var library: [LiveTVRecording] {
    items.filter { $0.status != .scheduled }.sorted {
      ($0.status == .recording ? 1 : 0, $0.start ?? .distantPast) > ($1.status == .recording ? 1 : 0, $1.start ?? .distantPast)
    }
  }

  var scheduled: [LiveTVRecording] {
    items.filter { $0.status == .scheduled }.sorted { ($0.start ?? .distantFuture) < ($1.start ?? .distantFuture) }
  }

  var rules: [LiveTVSeriesRule] { loadedRules.filter { !removedRuleIDs.contains($0.id) } }

  func open(_ recording: LiveTVRecording) async throws -> LiveTVFile { try await recorder.open(recording) }

  /// 取消预约，或停止正在录的。
  func cancel(_ recording: LiveTVRecording) {
    guard loaded?.contains(where: { $0.id == recording.id && $0.status == recording.status }) == true else { return }
    if recording.status == .recording {
      guard stoppingIDs.insert(recording.id).inserted else { return }
      change { try await $0.cancel(recording) } completion: { self.stoppingIDs.remove(recording.id) }
    } else {
      guard removedIDs.insert(recording.id).inserted else { return }
      change { try await $0.cancel(recording) } completion: { self.removedIDs.remove(recording.id) }
    }
  }

  func delete(_ recording: LiveTVRecording) {
    guard recording.canDelete, removedIDs.insert(recording.id).inserted else { return }
    change { try await $0.delete(recording) } completion: { self.removedIDs.remove(recording.id) }
  }

  func cancel(_ rule: LiveTVSeriesRule) {
    guard removedRuleIDs.insert(rule.id).inserted else { return }
    change { try await $0.cancelSeries(rule) } completion: { self.removedRuleIDs.remove(rule.id) }
  }

  // MARK: 节目

  /// 给 `withObservationTracking` 用：预约变了，节目单上的标记要重画。
  func trackMarks() { _ = (loaded, pending, removedIDs) }

  func recording(of program: LiveTVProgram, on channel: LiveTVChannel) -> LiveTVRecording? {
    let matches = items.filter { $0.covers(program, on: channel) }
    return matches.count == 1 ? matches.first : nil
  }

  func isChanging(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    if pending[.program(program, channelID: channel.id)] != nil { return true }
    return loaded?.contains {
      $0.covers(program, on: channel) && (stoppingIDs.contains($0.id) || removedIDs.contains($0.id))
    } == true
  }

  func isChangingSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    let title = LiveTVSeriesTitle.name(in: program.title)
    return pending[.series(title, channelID: channel.id)] != nil || loadedRules.contains {
      $0.title == title && $0.channelID == channel.id && removedRuleIDs.contains($0.id)
    }
  }

  func isRecording(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    pending[.program(program, channelID: channel.id)] ?? (recording(of: program, on: channel) != nil)
  }

  func isRecordingSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    pending[.series(LiveTVSeriesTitle.name(in: program.title), channelID: channel.id)]
      ?? (rule(for: program, on: channel) != nil)
  }

  func rule(for program: LiveTVProgram, on channel: LiveTVChannel) -> LiveTVSeriesRule? {
    let title = LiveTVSeriesTitle.name(in: program.title)
    let matches = rules.filter { $0.title == title && $0.channelID == channel.id }
    return matches.count == 1 ? matches.first : nil
  }

  func toggle(_ program: LiveTVProgram, on channel: LiveTVChannel) {
    guard !isChanging(program, on: channel) else { return }
    let current = recording(of: program, on: channel)
    toggle(.program(program, channelID: channel.id), isOn: current != nil) { recorder in
      if let current { try await recorder.cancel(current) } else { try await recorder.record(program, on: channel) }
    }
  }

  func toggleSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) {
    guard !isChangingSeries(program, on: channel) else { return }
    let current = rule(for: program, on: channel)
    toggle(.series(LiveTVSeriesTitle.name(in: program.title), channelID: channel.id), isOn: current != nil) { recorder in
      if let current { try await recorder.cancelSeries(current) } else { try await recorder.recordSeries(program, on: channel) }
    }
  }

  /// 上一次还没有结果时不再接受，免得连按两下又取消掉。
  private func toggle(
    _ target: Target, isOn: Bool, _ work: @escaping (any LiveTVRecorder) async throws -> Void
  ) {
    guard pending[target] == nil else { return }
    pending[target] = !isOn
    change(work) { self.pending[target] = nil }
  }

  /// 改动只发一次。不管成没成功都重新读一遍，以服务器的列表为准。
  private func change(
    _ work: @escaping (any LiveTVRecorder) async throws -> Void, completion: @escaping () -> Void
  ) {
    guard isActive else { return }
    let id = UUID()
    changes[id] = Task {
      defer {
        completion()
        changes[id] = nil
      }
      do {
        try Task.checkCancellation()
        try await work(recorder)
      } catch {
        guard isActive, !Task.isCancelled else { return }
        Logger.warning("[直播] 录制操作失败：\(PlaybackLog.redacted(String(describing: error)))")
        changeError = LiveTVSourceError.message(for: error)
      }
      if isActive { await load() }
    }
  }
}
