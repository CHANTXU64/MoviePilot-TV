import SwiftUI

/// 「直播」页。还没有直播源时在这里添加。
struct LiveTVView: View {
  let apiService: APIService
  let isSelected: Bool
  let store: LiveTVStore

  @State private var addsSource = false

  var body: some View {
    Group {
      if store.isConfigured {
        // 换了来源就从头开始，上一个来源的频道和打开的页面都不留。
        LiveTVGuidePage(apiService: apiService, isSelected: isSelected && !addsSource, store: store)
          .id(store.sourceID)
      } else {
        EmptyDataView(
          title: "还没有直播源", systemImage: AppSymbol.tabLiveTV,
          description: "填写 M3U 播放列表，或者连接 Emby、Dispatcharr，就能看电视频道。",
          actionTitle: "添加直播源", action: { addsSource = true })
          .background(AppBackground())
      }
    }
    // 连上后内容会换成节目单，弹窗要挂在外层才能自己收起。
    .sheet(isPresented: $addsSource) { LiveTVSourceSheet(store: store, apiService: apiService) }
    .onReceive(apiService.navigationResets) { _ in addsSource = false }
  }
}

/// 上面是焦点所在节目的信息，下面是节目单。
private struct LiveTVGuidePage: View {
  let isSelected: Bool
  let store: LiveTVStore

  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var notifications: NotificationManager
  @Environment(\.scenePhase) private var scenePhase
  @State private var guide: LiveGuideModel
  @State private var player: LiveTVPlayerModel?
  @State private var details: ProgramSelection?
  /// 详情里按了观看，等详情收起再打开播放器。
  @State private var channelAfterDetails: LiveTVChannel?
  @State private var playerReturnCount = 0
  @State private var page: Page?

  /// 从节目单打开的页面。
  private enum Page: Hashable { case search, recordings, replay(LiveTVChannel) }

  private struct ProgramSelection: Identifiable {
    let id = UUID()
    let channel: LiveTVChannel
    let program: LiveTVProgram?
  }

  init(apiService: APIService, isSelected: Bool, store: LiveTVStore) {
    self.isSelected = isSelected
    self.store = store
    _guide = State(initialValue: LiveGuideModel(store: store, favorites: LiveTVFavorites(apiService: apiService, source: store.source)))
  }

  private var isActive: Bool { isSelected && scenePhase == .active && player == nil }
  private var isShowing: Bool { isActive && page == nil }

  private struct RecordingsLoad: Equatable {
    let isShowing: Bool
    let recordings: ObjectIdentifier?
  }

  var body: some View {
    NavigationStack {
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppBackground())
        .navigationDestination(item: $page) { page in
          switch page {
          case .search: LiveTVSearchView(store: store, onPlay: play)
          case .recordings: LiveTVRecordingsView(store: store, isActive: isActive)
          case .replay(let channel): LiveTVReplayView(store: store, channel: channel, isActive: isActive)
          }
        }
    }
    .task(id: RecordingsLoad(isShowing: isShowing, recordings: store.recordings.map(ObjectIdentifier.init))) {
      while isShowing, let recordings = store.recordings, !Task.isCancelled {
        await recordings.load()
        try? await Task.sleep(for: .seconds(600))
      }
    }
    .onChange(of: store.recordings?.changeError) { _, message in
      // 详情开着时由它自己提示，这里的提示会被它挡住。
      guard details == nil, let message else { return }
      notifications.show(message: message, type: .error)
      store.recordings?.changeError = nil
    }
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
        recordings: store.recordings,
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
    .onChange(of: store.recordings == nil) { _, isUnavailable in
      // 在设置里换成了不能录制的来源。
      if isUnavailable, page == .recordings { page = nil }
    }
    .onReceive(apiService.navigationResets) { _ in
      channelAfterDetails = nil
      details = nil
      page = nil
      closePlayer()
    }
  }

  @ViewBuilder
  private var content: some View {
    if !store.channels.isEmpty {
      VStack(spacing: 24) {
        LiveGuideHero(
          channel: guide.heroChannel, program: guide.heroProgram, guideError: store.guideError,
          canRecord: store.recordings != nil)
        LiveGuideContainer(
          model: guide, isActive: isShowing && details == nil, returnCount: playerReturnCount, onPlay: play,
          onShowDetails: { details = ProgramSelection(channel: $0, program: $1) },
          onShowReplay: { page = .replay($0) }, onShowSearch: { page = .search }, onShowRecordings: { page = .recordings }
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
    guide.anchor(to: model.channel.id, in: model.category)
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
  let canRecord: Bool

  private static let logoSize = CGSize(width: 220, height: 124)

  var body: some View {
    HStack(alignment: .top, spacing: 28) {
      LiveTVLogo(url: channel?.logo, size: Self.logoSize, name: channel?.name)
      TimelineView(.periodic(from: .now, by: 30)) { context in
        VStack(alignment: .leading, spacing: 8) {
          Text(program?.title ?? channel?.name ?? "")
            .font(.title3.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.78)
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
          if let program, program.isAiring(at: context.date) {
            HStack(spacing: 16) {
              LiveTVProgressBar(program: program, now: context.date).frame(width: 240)
              Text("还有 \(max(1, Int(ceil(program.end.timeIntervalSince(context.date) / 60)))) 分钟")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          if let overview = program?.overview, program?.isAiring(at: context.date) != true {
            Text(overview)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      TimelineView(.everyMinute) { context in
        VStack(alignment: .trailing, spacing: 12) {
          Text(LiveTVTimeText.clock(context.date))
            .font(.title3.monospacedDigit().weight(.medium))
          Text(canRecord && (program?.end ?? .distantPast) > context.date ? "长按节目查看详情与录制选项" : "长按节目查看详情")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .fixedSize()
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
  let recordings: LiveTVRecordings?
  let onPlay: () -> Void

  @FocusState private var isPlayFocused: Bool
  @FocusState private var isRecordFocused: Bool
  @State private var stopTarget: LiveTVRecording?
  @State private var cancelRule: LiveTVSeriesRule?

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
          if let recordings, let recordable { recordButtons(recordings, recordable) }
          let isFavorite = favorites.contains(channel)
          SheetActionButton(
            title: isFavorite ? "取消收藏" : "收藏频道",
            systemImage: isFavorite ? AppSymbol.unfavorite : AppSymbol.favorite, loadingTitle: "",
            isLoading: false
          ) { favorites.toggle(channel) }
        }
      }
    }
    // 还没开播的节目，打开详情多半是要录。
    .defaultFocus(recordings != nil && recordable.map { $0.start > Date() } == true ? $isRecordFocused : $isPlayFocused, true)
    .alert(
      "停止录制？",
      isPresented: Binding(get: { stopTarget != nil }, set: { if !$0 { stopTarget = nil } }),
      presenting: stopTarget
    ) { target in
      Button("停止", role: .destructive) { recordings?.cancel(target) }
      Button("继续录制", role: .cancel) {}
    } message: { _ in
      Text("已经录下的部分会保留在「录像」里。")
    }
    .alert(
      "取消整部剧的录制？",
      isPresented: Binding(get: { cancelRule != nil }, set: { if !$0 { cancelRule = nil } }),
      presenting: cancelRule
    ) { rule in
      Button("取消整剧录制", role: .destructive) { recordings?.cancel(rule) }
      Button("继续录制", role: .cancel) {}
    } message: { rule in
      Text("“\(rule.title)”还没开录的各集会一起取消，已经录下的会保留。")
    }
    .alert(
      "操作没有成功",
      isPresented: Binding(get: { recordings?.changeError != nil }, set: { if !$0 { recordings?.changeError = nil } })
    ) {
      Button("好", role: .cancel) {}
    } message: {
      Text(recordings?.changeError ?? "")
    }
  }

  /// 已经播完的节目录不了。
  private var recordable: LiveTVProgram? { program.flatMap { $0.end > Date() ? $0 : nil } }

  @ViewBuilder
  private func recordButtons(_ recordings: LiveTVRecordings, _ program: LiveTVProgram) -> some View {
    let isOn = recordings.isRecording(program, on: channel)
    let current = recordings.recording(of: program, on: channel)
    let isInProgress = isOn && current?.status == .recording
    SheetActionButton(
      title: isInProgress ? "停止录制" : isOn ? "取消录制" : "录制",
      systemImage: isOn ? AppSymbol.stopRecording : AppSymbol.record,
      loadingTitle: "正在更新录制", isLoading: recordings.isChanging(program, on: channel),
      focus: $isRecordFocused
    ) {
      if isInProgress { stopTarget = current } else { recordings.toggle(program, on: channel) }
    }
    if LiveTVSeriesTitle.isEpisode(program) {
      let isOn = recordings.isRecordingSeries(program, on: channel)
      SheetActionButton(
        title: isOn ? "取消录制整部剧" : "录制整部剧",
        systemImage: isOn ? AppSymbol.stopRecordingSeries : AppSymbol.recordSeries,
        loadingTitle: "正在更新整剧录制", isLoading: recordings.isChangingSeries(program, on: channel)
      ) {
        if isOn { cancelRule = recordings.rule(for: program, on: channel) }
        else { recordings.toggleSeries(program, on: channel) }
      }
    }
  }

  private var blocks: [ReadingBlock] {
    var blocks = program?.subtitle.map { [ReadingBlock($0, style: .heading)] } ?? []
    let overview = program?.overview.map(ReadingSheetLayout.paragraphs) ?? []
    blocks += overview.isEmpty ? [ReadingBlock("暂无简介", style: .secondary)] : overview.map { ReadingBlock($0) }
    return blocks
  }
}
