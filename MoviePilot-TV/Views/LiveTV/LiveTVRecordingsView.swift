// 录像、已预约、整部剧三组的排法和各自的操作改自 Sodalite：Sodalite/Features/LiveTV/RecordingsView.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 录像也用一行一条的列表，和下载任务同一种行；停止录制前先确认。

import SwiftUI

/// 直播页的「录像」：录好的可以播放和删除，没录的可以取消。
struct LiveTVRecordingsView: View {
  let store: LiveTVStore
  let isActive: Bool

  @EnvironmentObject private var apiService: APIService
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @State private var focusOwnerID = UUID()
  @State private var focusRestore = PlaybackFocusRestore<String>()
  @FocusState private var focusedID: String?
  @State private var confirmation: Confirmation?
  @State private var rowAfterConfirmation: String?

  private enum Confirmation {
    case delete(LiveTVRecording, String)
    case stop(LiveTVRecording, String)
    case series(LiveTVSeriesRule, String)

    var title: String {
      switch self {
      case .delete(let recording, _): recording.status == .failed ? "删除失败记录？" : "删除录像？"
      case .stop: "停止录制？"
      case .series: "取消整部剧的录制？"
      }
    }

    var rowID: String {
      switch self {
      case .delete(let recording, _), .stop(let recording, _): recording.id
      case .series(let rule, _): LiveTVRecordingsView.rowID(rule)
      }
    }

    var message: String {
      switch self {
      case .delete(let recording, let detail):
        detail + (recording.status == .failed ? "\n将删除这条失败记录及其残留文件。" : "\n录像文件会从服务器上删除，无法恢复。")
      case .stop(_, let detail): detail + "\n已经录下的部分会保留。"
      case .series(_, let detail):
        detail + "\n还没开录的各集会一起取消，已经录下的会保留。"
      }
    }
  }

  private var refreshInterval: Int {
    guard isActive else { return 0 }
    return store.recordings?.library.contains { $0.status == .processing } == true ? 3 : 30
  }

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(AppBackground())
      .task(id: isActive) {
        if isActive { await store.recordings?.load() }
      }
      .task(id: refreshInterval) {
        // 整理开始或结束时已有一次即时读取，切换轮询频率只调整下一次的时间。
        let interval = refreshInterval
        while interval > 0, !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(interval)) } catch { return }
          await store.recordings?.load()
        }
      }
      .onReceive(apiService.sessionScope.playbackCoordinator.watchStateUpdates) { _ in
        if isActive { Task { await store.recordings?.load() } }
      }
      .onReceive(apiService.navigationResets) { _ in
        confirmation = nil
        rowAfterConfirmation = nil
        focusRestore.pending = nil
      }
      .onChange(of: confirmation?.rowID) { _, id in
        if let id {
          rowAfterConfirmation = id
        } else {
          focus(on: rowAfterConfirmation)
          rowAfterConfirmation = nil
        }
      }
      .onChange(of: rowIDs) { old, new in
        guard isActive else { return }
        if old.isEmpty {
          focus(on: new.first)
        } else if let target = rowAfterConfirmation ?? focusRestore.pending,
          !new.contains(target), let index = old.firstIndex(of: target)
        {
          let neighbor = new.isEmpty ? nil : new[min(index, new.count - 1)]
          if confirmation != nil { rowAfterConfirmation = neighbor } else { focus(on: neighbor) }
        }
      }
      .onChange(of: isActive) { _, active in
        if !active { focusRestore.pending = nil }
      }
      .background(focusReturn(rowIDs))
      .alert(
        confirmation?.title ?? "",
        isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
        presenting: confirmation
      ) { confirmation in
        switch confirmation {
        case .delete(let recording, _):
          Button("删除", role: .destructive) {
            rowAfterConfirmation = neighbor(of: recording.id)
            store.recordings?.delete(recording)
          }
        case .stop(let recording, _):
          Button("停止", role: .destructive) { store.recordings?.cancel(recording) }
        case .series(let rule, _):
          Button("取消整剧录制", role: .destructive) {
            rowAfterConfirmation = neighbor(of: confirmation.rowID)
            store.recordings?.cancel(rule)
          }
        }
        Button("取消", role: .cancel) {}
      } message: { Text($0.message) }
  }

  @ViewBuilder
  private var content: some View {
    if let recordings = store.recordings, recordings.hasLoaded {
      let library = recordings.library, scheduled = recordings.scheduled, rules = recordings.rules
      if library.isEmpty, scheduled.isEmpty, rules.isEmpty, let error = recordings.loadError {
        EmptyDataView(
          title: "没有载入录像", systemImage: AppSymbol.warning, description: error, actionTitle: "重试",
          action: { Task { await recordings.load() } })
      } else if library.isEmpty, scheduled.isEmpty, rules.isEmpty {
        EmptyDataView(
          title: "还没有录像", systemImage: AppSymbol.recordings, description: "在节目单里长按一个节目就可以录制")
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 15) {
            SheetRetryingMessage(
              message: recordings.loadError, isBusy: false, retry: { Task { await recordings.load() } },
              onRecovered: { focus(on: rowIDs.first) })
            section("录像", library, id: \.id) { row($0, in: recordings) }
            section("已预约", scheduled, id: \.id) { row($0, in: recordings) }
            section("整部剧", rules, id: \.id) { ruleRow($0, in: recordings) }
          }
        }
        .scrollClipDisabled()
      }
    } else if let error = store.recordings?.loadError {
      EmptyDataView(
        title: "没有载入录像", systemImage: AppSymbol.warning, description: error, actionTitle: "重试",
        action: { Task { await store.recordings?.load() } })
    } else {
      // 没有能聚焦的东西时焦点会跳回标签栏。
      ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).focusable().focusEffectDisabled()
        .accessibilityLabel("正在载入录像")
    }
  }

  @ViewBuilder
  private func section<Item, Row: View>(
    _ title: String, _ items: [Item], id: KeyPath<Item, String>, @ViewBuilder row: @escaping (Item) -> Row
  ) -> some View {
    if !items.isEmpty {
      HStack(spacing: 16) {
        Text(title).font(.headline)
        Text("\(items.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      .padding(.leading, 8)
      .padding(.top, 20)
      ForEach(items, id: id, content: row)
    }
  }

  // MARK: 行

  private func row(_ recording: LiveTVRecording, in recordings: LiveTVRecordings) -> some View {
    let channel = recording.channelID.flatMap { store.channelsByID[$0] }
    let time = recording.start.map { LiveTVTimeText.date($0, to: recording.end) }
    let title = recording.title.nilIfBlank ?? channel?.name ?? "手动录制"
    let detail = [recording.subtitle, recording.channelName ?? channel?.name, time].compactMap { $0 }.joined(separator: " · ")
    return ActionRow(
      actions: actions(for: recording, in: recordings, detail: [title, detail].joined(separator: "\n")),
      onTap: recording.status == .completed ? { play(recording, from: recordings) } : nil
    ) { _ in
      LiveTVRecordingRow(
        logo: channel?.logo, name: channel?.name ?? recording.channelName,
        title: title, status: recording.status, detail: detail)
    } progressBar: {
      if let watched = recording.watchedFraction {
        ProgressView(value: watched)
          .progressViewStyle(.linear)
          .tint(.white)
          .padding(.bottom, -7)  // 和下载任务一样贴着底边
          .accessibilityLabel("已播放")
      }
    }
    .focused($focusedID, equals: recording.id)
  }

  private func actions(for recording: LiveTVRecording, in recordings: LiveTVRecordings, detail: String) -> [ActionDescriptor] {
    let delete = ActionDescriptor(id: "delete", title: "删除", icon: AppSymbol.delete, role: .destructive) {
      confirmation = .delete(recording, detail)
    }
    return switch recording.status {
    case .completed:
      [ActionDescriptor(id: "play", title: "播放", icon: AppSymbol.play) { play(recording, from: recordings) }]
        + (recording.canDelete ? [delete] : [])
    case .processing: []
    case .failed: [delete]
    case .recording:
      [ActionDescriptor(id: "stop", title: "停止", icon: AppSymbol.stopRecording, role: .destructive) {
        confirmation = .stop(recording, detail)
      }]
    case .scheduled:
      [ActionDescriptor(id: "cancel", title: "取消录制", icon: AppSymbol.stopRecording) {
        let next = neighbor(of: recording.id)
        recordings.cancel(recording)
        focus(on: next)
      }]
    }
  }

  private func ruleRow(_ rule: LiveTVSeriesRule, in recordings: LiveTVRecordings) -> some View {
    let channel = rule.channelID.flatMap { store.channelsByID[$0] }
    let title = rule.title.nilIfBlank ?? "自定义录制规则"
    let scope = channel?.name ?? "按服务器设置的频道范围录制"
    return ActionRow(
      actions: [
        ActionDescriptor(id: "cancel", title: "取消录制", icon: AppSymbol.stopRecordingSeries) {
          confirmation = .series(rule, [title, scope].joined(separator: " · "))
        }
      ]
    ) { _ in
      LiveTVRecordingRow(
        logo: channel?.logo, name: channel?.name, title: title, status: nil, detail: scope)
    }
    .focused($focusedID, equals: Self.rowID(rule))
  }

  // MARK: 焦点

  private nonisolated static func rowID(_ rule: LiveTVSeriesRule) -> String { "rule-\(rule.id)" }

  private func focus(on target: String?) {
    guard isActive, let target, rowIDs.contains(target) else { return }
    $focusRestore.requestFocusRestore(to: target)
  }

  private var rowIDs: [String] {
    guard let recordings = store.recordings else { return [] }
    return (recordings.library + recordings.scheduled).map(\.id) + recordings.rules.map(Self.rowID)
  }

  /// 去掉一行后焦点落到下一行，最后一行则落到上一行。
  private func neighbor(of row: String) -> String? {
    let rows = rowIDs
    guard let index = rows.firstIndex(of: row) else { return nil }
    return index + 1 < rows.count ? rows[index + 1] : rows.prefix(index).last
  }

  // MARK: 播放

  private func play(_ recording: LiveTVRecording, from recordings: LiveTVRecordings) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    playbackFocusHandoff.play(
      returningTo: .homeMedia(ownerID: focusOwnerID, itemID: recording.id), on: coordinator
    ) {
      coordinator.play(liveTVFile: recording.id) { try await recordings.open(recording) }
    }
  }

  private func focusReturn(_ ids: [String]) -> some View {
    Color.clear.playbackFocusReturn(
      $focusRestore, focused: focusedID, focus: $focusedID, isEnabled: isActive && confirmation == nil,
      canRestore: { ids.contains($0) },
      match: { target in
        guard case .homeMedia(let owner, let id) = target, owner == focusOwnerID else { return nil }
        return id
      })
  }
}

private struct LiveTVRecordingRow: View {
  let logo: URL?
  let name: String?
  let title: String
  let status: LiveTVRecording.Status?
  let detail: String

  var body: some View {
    HStack(spacing: 24) {
      LiveTVLogo(url: logo, size: CGSize(width: 112, height: 70), name: name)
      VStack(alignment: .leading, spacing: 8) {
        Text(title).font(.headline)
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      .lineLimit(1)
      Spacer(minLength: 24)
      switch status {
      case .recording:
        Label("正在录制", systemImage: AppSymbol.record).foregroundStyle(.red)
      case .processing:
        Label("正在整理", systemImage: AppSymbol.time).foregroundStyle(.secondary)
      case .failed:
        Label("没有录成", systemImage: AppSymbol.warning).foregroundStyle(.orange)
      case .scheduled, .completed, nil:
        EmptyView()
      }
    }
    .font(.caption)
    .padding()
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
