import SwiftUI

/// 「直播」页：上面是焦点所在节目的信息，下面是节目单。
struct LiveTVView: View {
  let isSelected: Bool
  let store: LiveTVStore

  @EnvironmentObject private var apiService: APIService
  @Environment(\.scenePhase) private var scenePhase
  @State private var guide: LiveGuideModel
  @State private var player: LiveTVPlayerModel?
  @State private var details: ProgramSelection?
  /// 详情里按了观看，等详情收起再打开播放器。
  @State private var channelAfterDetails: LiveTVChannel?
  @State private var playerReturnCount = 0

  private struct ProgramSelection: Identifiable {
    let id = UUID()
    let channel: LiveTVChannel
    let program: LiveTVProgram?
  }

  init(apiService: APIService, isSelected: Bool, store: LiveTVStore) {
    self.isSelected = isSelected
    self.store = store
    _guide = State(initialValue: LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: apiService)))
  }

  private var isShowing: Bool { isSelected && scenePhase == .active && player == nil }

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(AppBackground())
      .task(id: isShowing) {
        while isShowing, !Task.isCancelled {
          await store.refreshIfNeeded()
          // 节目单页常常一直开着，隔一会儿看看要不要更新。
          try? await Task.sleep(for: .seconds(600))
        }
      }
      .sheet(item: $details, onDismiss: playAfterDetails) { selection in
        LiveTVProgramSheet(
          channel: selection.channel, program: selection.program, favorites: guide.favorites,
          onPlay: {
            channelAfterDetails = selection.channel
            details = nil
          })
      }
      .fullScreenCover(item: $player) { model in
        LiveTVPlayerScreen(model: model)
          .ignoresSafeArea()
          .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.suspend() }
            if phase == .active { model.resume() }
          }
      }
      .onReceive(apiService.navigationResets) { _ in
        channelAfterDetails = nil
        details = nil
        closePlayer()
      }
  }

  @ViewBuilder
  private var content: some View {
    if !store.channels.isEmpty {
      VStack(spacing: 24) {
        LiveGuideHero(channel: guide.heroChannel, program: guide.heroProgram, guideError: store.guideError)
        LiveGuideContainer(
          model: guide, isActive: isShowing, returnCount: playerReturnCount, onPlay: play,
          onShowDetails: { details = ProgramSelection(channel: $0, program: $1) }
        )
        .ignoresSafeArea(edges: [.bottom, .trailing])
      }
    } else if let error = store.playlistError, !store.isRefreshing {
      EmptyDataView(
        title: "没有载入频道", systemImage: AppSymbol.warning, description: error, actionTitle: "重试",
        action: { Task { await store.refresh() } })
    } else {
      ProgressView().accessibilityLabel("正在载入频道")
    }
  }

  private func play(_ channel: LiveTVChannel) {
    guard player == nil else { return }
    let model = LiveTVPlayerModel(
      guide: guide, channel: channel, playback: LiveTVEnginePlayback(), onExit: closePlayer)
    player = model
    model.start()
  }

  private func playAfterDetails() {
    guard let channel = channelAfterDetails else { return }
    channelAfterDetails = nil
    play(channel)
  }

  private func closePlayer() {
    guard let model = player else { return }
    model.close()
    // 播放时可能换过台、换过分类，节目单跟着停在正在看的频道上。
    let isListed = guide.channels(in: model.category).contains { $0.id == model.channel.id }
    guide.category = isListed ? model.category : .all
    guide.anchorChannelID = model.channel.id
    guide.anchor = .live
    playerReturnCount += 1
    player = nil
  }
}

/// 节目单上方的信息条。没有节目单时只显示频道。
private struct LiveGuideHero: View {
  let channel: LiveTVChannel?
  let program: LiveTVProgram?
  let guideError: String?

  private static let logoSize = CGSize(width: 220, height: 124)

  var body: some View {
    HStack(alignment: .top, spacing: 28) {
      LiveTVLogo(url: channel?.logo, size: Self.logoSize)
      TimelineView(.periodic(from: .now, by: 30)) { context in
        VStack(alignment: .leading, spacing: 8) {
          Text(program?.title ?? channel?.name ?? "")
            .font(.title3.weight(.semibold))
            .lineLimit(1)
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
          if let program, program.isAiring(at: context.date) {
            HStack(spacing: 16) {
              LiveTVProgressBar(program: program, now: context.date).frame(width: 240)
              Text("还有 \(max(1, Int(program.end.timeIntervalSince(context.date) / 60))) 分钟")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          if let overview = program?.overview {
            Text(overview)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(height: 150, alignment: .top)
    .accessibilityElement(children: .combine)
  }

  private var subtitle: String {
    guard let program else { return guideError.map { "节目单没有载入：\($0)" } ?? "暂无节目信息" }
    return [channel?.name, LiveTVTimeText.range(program), program.subtitle, program.category]
      .compactMap { $0 }.joined(separator: " · ")
  }
}

/// 节目详情：右边是简介，左边是频道、时间和操作。
private struct LiveTVProgramSheet: View {
  let channel: LiveTVChannel
  let program: LiveTVProgram?
  let favorites: LiveTVFavorites
  let onPlay: () -> Void

  @FocusState private var isPlayFocused: Bool

  var body: some View {
    ReadingSheet(
      title: program?.title ?? channel.name, blocks: blocks, focusesBodyByDefault: false, size: .compact
    ) {
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 14) {
          SheetInfoTag(systemImage: AppSymbol.liveTV, text: channel.name)
          if let program {
            SheetInfoTag(systemImage: AppSymbol.time, text: LiveTVTimeText.range(program))
            if let category = program.category {
              SheetInfoTag(systemImage: AppSymbol.allCategories, text: category)
            }
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)

        Spacer(minLength: 24)

        VStack(spacing: 20) {
          SheetActionButton(
            title: "观看此频道", systemImage: AppSymbol.play, loadingTitle: "", isLoading: false,
            focus: $isPlayFocused, action: onPlay)
          let isFavorite = favorites.contains(channel)
          SheetActionButton(
            title: isFavorite ? "取消收藏" : "收藏频道",
            systemImage: isFavorite ? AppSymbol.removeFavorite : AppSymbol.favorite, loadingTitle: "",
            isLoading: false
          ) { favorites.toggle(channel) }
        }
      }
    }
    .defaultFocus($isPlayFocused, true)
  }

  private var blocks: [ReadingBlock] {
    var blocks = program?.subtitle.map { [ReadingBlock($0, style: .heading)] } ?? []
    let overview = program?.overview.map(ReadingSheetLayout.paragraphs) ?? []
    blocks += overview.isEmpty ? [ReadingBlock("暂无简介", style: .secondary)] : overview.map { ReadingBlock($0) }
    return blocks
  }
}
