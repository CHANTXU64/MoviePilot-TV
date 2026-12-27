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
  /// 确认框关掉后焦点该去的行。不指定会跳到标签栏。
  @State private var rowAfterConfirmation: String?

  private enum Confirmation {
    case delete(LiveTVRecording)
    case stop(LiveTVRecording)

    var title: String {
      switch self {
      case .delete(let recording): "删除“\(recording.title)”？"
      case .stop: "停止录制？"
      }
    }

    var recording: LiveTVRecording {
      switch self {
      case .delete(let recording), .stop(let recording): recording
      }
    }

    var message: String {
      switch self {
      case .delete: "录像文件会从服务器上删除，无法恢复。"
      case .stop: "已经录下的部分会保留。"
      }
    }
  }

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(AppBackground())
      .task(id: isActive) {
        // 正在录的会录完，预约的会开始。
        while isActive, !Task.isCancelled {
          await store.recordings?.load()
          let processing = store.recordings?.library.contains { $0.status == .processing } == true
          try? await Task.sleep(for: .seconds(processing ? 3 : 30))
        }
      }
      .onReceive(apiService.sessionScope.playbackCoordinator.watchStateUpdates) { _ in
        if isActive { Task { await store.recordings?.load() } }
      }
      .onReceive(apiService.navigationResets) { _ in confirmation = nil }
      .onChange(of: confirmation?.recording.id) { _, id in
        if let id { rowAfterConfirmation = id } else { focus(on: rowAfterConfirmation) }
      }
      .alert(
        confirmation?.title ?? "",
        isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
        presenting: confirmation
      ) { confirmation in
        switch confirmation {
        case .delete(let recording):
          Button("删除", role: .destructive) {
            rowAfterConfirmation = neighbor(of: recording.id)
            store.recordings?.delete(recording)
          }
        case .stop(let recording):
          Button("停止", role: .destructive) { store.recordings?.cancel(recording) }
        }
        Button("取消", role: .cancel) {}
      } message: { Text($0.message) }
  }

  @ViewBuilder
  private var content: some View {
    if let recordings = store.recordings, recordings.hasLoaded {
      let library = recordings.library, scheduled = recordings.scheduled, rules = recordings.rules
      if library.isEmpty, scheduled.isEmpty, rules.isEmpty {
        EmptyDataView(
          title: "还没有录像", systemImage: AppSymbol.recordings, description: "在节目单里长按一个节目，打开详情就可以录制")
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 15) {
            section("录像", library, id: \.id) { row($0, in: recordings) }
            section("已预约", scheduled, id: \.id) { row($0, in: recordings) }
            section("整部剧", rules, id: \.id) { ruleRow($0, in: recordings) }
          }
        }
        .scrollClipDisabled()
        .background(focusReturn(library.map(\.id)))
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
      Text(title)
        .font(.body.bold())
        .foregroundStyle(.secondary)
        .padding(.leading, 8)
        .padding(.top, 20)
      ForEach(items, id: id, content: row)
    }
  }

  // MARK: 行

  private func row(_ recording: LiveTVRecording, in recordings: LiveTVRecordings) -> some View {
    let channel = store.channels.first { $0.id == recording.channelID }
    let time = recording.start.map { LiveTVTimeText.date($0, to: recording.end) }
    return ActionRow(
      actions: actions(for: recording, in: recordings),
      onTap: recording.status == .completed ? { play(recording, from: recordings) } : nil
    ) { _ in
      LiveTVRecordingRow(
        logo: channel?.logo, title: recording.title, status: recording.status,
        detail: [recording.subtitle, recording.channelName ?? channel?.name, time].compactMap { $0 }.joined(separator: " · "))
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

  private func actions(for recording: LiveTVRecording, in recordings: LiveTVRecordings) -> [ActionDescriptor] {
    let delete = ActionDescriptor(id: "delete", title: "删除", icon: AppSymbol.delete, role: .destructive) {
      confirmation = .delete(recording)
    }
    return switch recording.status {
    case .completed:
      [ActionDescriptor(id: "play", title: "播放", icon: AppSymbol.play) { play(recording, from: recordings) }]
        + (recording.canDelete ? [delete] : [])
    case .processing: []
    case .failed: [delete]
    case .recording:
      [ActionDescriptor(id: "stop", title: "停止", icon: AppSymbol.stopRecording, role: .destructive) {
        confirmation = .stop(recording)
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
    let channel = store.channels.first { $0.id == rule.channelID }
    return ActionRow(
      actions: [
        ActionDescriptor(id: "cancel", title: "取消录制", icon: AppSymbol.stopRecordingSeries) {
          let next = neighbor(of: Self.rowID(rule))
          recordings.cancel(rule)
          focus(on: next)
        }
      ]
    ) { _ in
      LiveTVRecordingRow(logo: channel?.logo, title: rule.title, status: nil, detail: channel?.name ?? "所有频道")
    }
    .focused($focusedID, equals: Self.rowID(rule))
  }

  // MARK: 焦点

  private static func rowID(_ rule: LiveTVSeriesRule) -> String { "rule-\(rule.id)" }

  private func focus(on row: String?) {
    DispatchQueue.main.async { focusedID = row }
  }

  /// 去掉一行后焦点落到下一行，最后一行则落到上一行。
  private func neighbor(of row: String) -> String? {
    guard let recordings = store.recordings else { return nil }
    let rows = (recordings.library + recordings.scheduled).map(\.id) + recordings.rules.map(Self.rowID)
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
      $focusRestore, focused: focusedID, focus: $focusedID, canRestore: { ids.contains($0) },
      match: { target in
        guard case .homeMedia(let owner, let id) = target, owner == focusOwnerID else { return nil }
        return id
      })
  }
}

private struct LiveTVRecordingRow: View {
  let logo: URL?
  let title: String
  let status: LiveTVRecording.Status?
  let detail: String

  var body: some View {
    HStack(spacing: 24) {
      LiveTVLogo(url: logo, size: CGSize(width: 112, height: 70))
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
