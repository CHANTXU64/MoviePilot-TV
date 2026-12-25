import SwiftUI

/// 设置页「直播源」：填播放列表和节目单的地址。
struct LiveTVSourceSheet: View {
  let store: LiveTVStore

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var notifications: NotificationManager
  @State private var draft: LiveTVSource
  @State private var saveError: String?
  @State private var saving: Task<Void, Never>?
  @State private var confirmsRemoval = false
  @FocusState private var isPrimaryFocused: Bool

  init(store: LiveTVStore) {
    self.store = store
    _draft = State(initialValue: store.source ?? LiveTVSource(playlist: "", guide: ""))
  }

  private var isChanged: Bool { draft != store.source }
  private var isBusy: Bool { saving != nil || (!isChanged && store.isRefreshing) }

  var body: some View {
    SheetCompactPanel {
      VStack(alignment: .leading, spacing: 8) {
        Text("直播源").font(.headline.bold())
        Text("填写包含频道列表的 M3U 地址。播放列表自带节目单时，节目单地址可以不填。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.bottom, 32)

      VStack(spacing: 20) {
        SheetInlineTextField(title: "播放列表地址", text: $draft.playlist, keyboardType: .URL)
        SheetInlineTextField(title: "节目单地址（可不填）", text: $draft.guide, keyboardType: .URL)
      }
      .padding(.bottom, 32)

      if let status {
        Text(status)
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
          .padding(.bottom, 20)
      }
      SheetRetryingMessage(message: saveError ?? refreshError, isBusy: isBusy, retry: nil)

      VStack(spacing: 20) {
        SheetActionButton(
          title: isChanged ? "保存" : "立即更新", systemImage: isChanged ? AppSymbol.save : AppSymbol.retry,
          loadingTitle: "载入中", isLoading: isBusy,
          isDisabled: draft.playlist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          focus: $isPrimaryFocused
        ) {
          if isChanged { save() } else { Task { await store.refresh() } }
        }
        if store.isConfigured {
          SheetActionButton(
            title: "移除直播源", systemImage: AppSymbol.delete, loadingTitle: "", isLoading: false
          ) { confirmsRemoval = true }
        }
      }
    }
    .task { await store.refreshIfNeeded() }
    .onChange(of: draft) { saveError = nil }
    .onDisappear { saving?.cancel() }
    .alert("移除直播源？", isPresented: $confirmsRemoval) {
      Button("移除", role: .destructive) {
        store.removeSource()
        dismiss()
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("移除后不再显示「直播」页，收藏的频道会保留。")
    }
  }

  private var status: String? {
    guard !isChanged, !store.channels.isEmpty else { return nil }
    let counts = "\(store.channels.count) 个频道，\(store.programs.count) 个有节目单"
    return store.updatedAt.map { "\(counts) · \(LiveTVTimeText.dayAndClock($0)) 更新" } ?? counts
  }

  private var refreshError: String? {
    guard !isChanged else { return nil }
    return store.playlistError ?? store.guideError.map { "节目单没有载入：\($0)" }
  }

  private func save() {
    saveError = nil
    saving = Task {
      do {
        let count = try await store.connect(draft)
        notifications.show(message: "已载入 \(count) 个频道", type: .success)
        dismiss()
      } catch {
        if !Task.isCancelled {
          saveError = (error as? LiveTVSourceError)?.message ?? "载入失败，请稍后再试"
        }
      }
      saving = nil
    }
  }
}
