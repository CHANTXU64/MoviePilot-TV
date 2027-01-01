import SwiftUI

/// 直播画面上的控制条。位置、尺寸和按钮外观都和点播播放界面一样：
/// 标题和按钮在上，进度条在中间，最下面是「信息」标签，焦点移到标签上就打开。
struct LiveTVPlayerControls: View {
  let model: LiveTVPlayerModel
  let onStopRecording: (LiveTVRecordingStop) -> Void

  enum Control: Hashable { case live, channels, previous, next, audio, stream, favorite, timeline }
  @FocusState private var focused: Control?
  @FocusState private var isInfoTabFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if model.overlay != .info {
        VStack(spacing: 30) {
          HStack(alignment: .bottom, spacing: 40) {
            LiveTVPlayerTitle(model: model).frame(maxWidth: .infinity, alignment: .leading)
            if model.overlay == .controls { buttons }
          }
          // 往上先到「频道列表」。不指定的话，系统会挑离进度条更近的圆按钮。
          .defaultFocus($focused, model.canZap ? .channels : .favorite, priority: .userInitiated)
          .focusSection()
          LiveTVTimeline(model: model, focused: $focused)
        }
        .padding(.horizontal, ViewLayout.horizontalSafeInset)
        .transition(.opacity)
      }
      infoTab.padding(.top, PlayerPanelLayout.tabTopInset)
      if model.overlay == .info {
        LiveTVInfoPanel(model: model, onStopRecording: onStopRecording)
          .padding(.top, PlayerPanelLayout.tabGap)
          .transition(.opacity)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .padding(.bottom, ViewLayout.platformDefault.edgePadding)
    .ignoresSafeArea()
    .defaultFocus($focused, .timeline)
    .onChange(of: focused) { _, item in
      model.controlsFocusDidChange(isOnControls: item != nil, isOnTimeline: item == .timeline)
    }
    .onChange(of: isInfoTabFocused) { _, isFocused in
      if isFocused { model.show(.info) }
    }
  }

  @ViewBuilder
  private var infoTab: some View {
    if model.overlay == .controls || model.overlay == .info {
      Button("信息") { model.show(.info) }
        .buttonStyle(.playerGlass)
        .isSelected(model.overlay == .info)
        .focused($isInfoTabFocused)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: PlayerPanelLayout.tabHeight)
        .padding(.horizontal, ViewLayout.horizontalSafeInset)
        .focusSection()
        .onMoveCommand { if $0 == .up, model.overlay == .info { model.show(.controls) } }
    } else {
      // 只显示频道和进度时位置也留着，呼出控制条时上面的内容不动。
      Color.clear.frame(height: PlayerPanelLayout.tabHeight)
    }
  }

  // MARK: 按钮

  private var buttons: some View {
    let channel = model.channel
    let favorites = model.guide.favorites
    // 还没换过去时，标题上已经是新频道。
    let displayed = model.displayedChannel
    let isFavorite = favorites.contains(displayed)
    return HStack(spacing: ViewLayout.platformDefault.toolbarButtonSpacing) {
      if model.isBehindLive {
        Button("回到直播", systemImage: AppSymbol.returnToLive) {
          // 回到直播后这个按钮就没有了，焦点先回进度条。
          focused = .timeline
          model.returnToLive()
        }
        .buttonStyle(.playerGlass)
        .focused($focused, equals: .live)
      }
      if model.canZap {
        Button("频道列表", systemImage: AppSymbol.channelList) { model.show(.channels) }
          .buttonStyle(.playerGlass)
          .focused($focused, equals: .channels)
        round(.previous) {
          Button("上一个频道", systemImage: AppSymbol.previousItem) { model.zap(by: -1) }
        }
        round(.next) {
          Button("下一个频道", systemImage: AppSymbol.nextItem) { model.zap(by: 1) }
        }
      }
      if model.audioTracks.count > 1 {
        round(.audio) {
          Menu("音轨", systemImage: AppSymbol.audioTrack) {
            Picker(
              "音轨",
              selection: Binding(get: { model.selectedAudioID }, set: { if let id = $0 { model.selectAudio(id) } })
            ) {
              ForEach(model.audioTracks) { Text($0.title).tag(Optional($0.id)) }
            }
          }
        }
      }
      if channel.streams.count > 1 {
        round(.stream) {
          Menu("线路", systemImage: AppSymbol.liveStream) {
            Picker("线路", selection: Binding(get: { model.streamIndex }, set: model.selectStream)) {
              ForEach(channel.streams.indices, id: \.self) { Text(channel.streamTitle(at: $0)).tag($0) }
            }
          }
        }
      }
      round(.favorite) {
        Button(
          isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? AppSymbol.favorited : AppSymbol.favorite
        ) {
          favorites.toggle(displayed)
          model.showHint(isFavorite ? "已取消收藏" : "已收藏")
        }
      }
    }
    .menuStyle(.button)
  }

  private func round(_ control: Control, @ViewBuilder button: () -> some View) -> some View {
    button()
      .buttonStyle(RoundButtonStyle(isFocused: focused == control))
      .focused($focused, equals: control)
  }

  private struct RoundButtonStyle: ButtonStyle {
    /// 由外面指定，见 `PlayerGlassCapsuleButtonStyle.isFocused`。
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
      let layout = ViewLayout.platformDefault
      PlayerGlassControl(shape: Circle(), isPressed: configuration.isPressed, focusOverride: isFocused) {
        configuration.label
          .labelStyle(.iconOnly)
          .font(.system(size: layout.toolbarIconSize, weight: .semibold))
          .symbolRenderingMode(.monochrome)
          .frame(width: layout.toolbarButtonSize, height: layout.toolbarButtonSize)
          .contentTransition(.symbolEffect(.replace))
      }
    }
  }
}

// MARK: - 标题

/// 上面一行是「直播」标记和节目，下面大字是频道。倒退之后显示那时的节目。
private struct LiveTVPlayerTitle: View {
  let model: LiveTVPlayerModel

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      let now = context.date
      let channel = model.displayedChannel
      let position = model.pendingChannel == nil ? model.position(at: now) : now
      let program = model.guide.store.program(on: channel.id, at: position)
      HStack(spacing: 28) {
        LiveTVLogo(url: channel.logo, size: CGSize(width: 176, height: 110), name: channel.name)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 16) {
            LiveTVLiveBadge(behind: now.timeIntervalSince(position))
            Text(program.map { "\($0.title) · \(LiveTVTimeText.range($0, now: now))" } ?? "暂无节目信息")
              .font(.body.weight(.semibold))
          }
          Text(channel.name).font(.title2.weight(.semibold))
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 8, y: 2)
      }
      .accessibilityElement(children: .combine)
    }
  }
}

/// 正在看直播时是红色，倒退后写出晚了多少。
private struct LiveTVLiveBadge: View {
  let behind: TimeInterval

  var body: some View {
    let isLive = behind < 1
    Text(isLive ? "直播" : "比直播晚 \(Duration.seconds(behind).formatted(.time(pattern: .minuteSecond)))")
      .font(.caption.weight(.semibold))
      .monospacedDigit()
      .foregroundStyle(.white)
      .padding(.horizontal, 14)
      .padding(.vertical, 3)
      .background(isLive ? .red : .black.opacity(0.55), in: Capsule())
      .fixedSize()
  }
}

// MARK: - 进度条

private struct LiveTVTimeline: View {
  let model: LiveTVPlayerModel
  let focused: FocusState<LiveTVPlayerControls.Control?>.Binding

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      let now = context.date
      let isPending = model.pendingChannel != nil
      let position = isPending ? now : model.position(at: now)
      let rail = LiveTVRail(
        programs: model.guide.store.programs[model.displayedChannel.id] ?? [], position: position,
        depth: isPending ? 0 : model.timeshift?.depth ?? 0, now: now)
      VStack(spacing: 10) {
        Group {
          if model.overlay == .controls {
            // 和点播一样，暂停后才能用手指滑动。
            SliderContainer(
              value: Binding(get: { rail.playhead * 100 }, set: { model.seek(to: rail.date(at: $0 / 100)) }),
              total: 100, isScrollingEnabled: model.isPaused && model.timeshift != nil
            )
            .sliderContainerStyle(LiveTVRailStyle(rail: rail))
            .focused(focused, equals: .timeline)
            .accessibilityLabel("直播进度")
          } else {
            LiveTVRailTrack(rail: rail).opacity(0.7)
          }
        }
        .frame(height: 14)
        LiveTVTimeRow(
          rail: rail, position: position, isFocused: focused.wrappedValue == .timeline, isPaused: model.isPaused,
          hint: model.hint)
      }
    }
  }
}

/// 进度条下面的时间：画面的时刻对准播放位置，两头是节目的起止时间。写法同点播的 `SplitTimeStamp`。
private struct LiveTVTimeRow: View {
  let rail: LiveTVRail
  let position: Date
  let isFocused: Bool
  let isPaused: Bool
  let hint: String?

  @State private var width: CGFloat = 0
  @State private var clockWidth: CGFloat = 0
  private let spacing: CGFloat = 20

  private var offset: CGFloat { min(max(0, width * rail.playhead - clockWidth / 2), max(0, width - clockWidth)) }

  var body: some View {
    // 时刻都是「19:30」这样的五个字，两头和中间一样宽。离得太近、旁边有说明时先藏起两头的。
    let clearance = clockWidth + spacing * 2
    HStack {
      Text(LiveTVTimeText.clock(rail.start)).opacity(hint == nil && offset > clearance ? 0.8 : 0)
      Spacer()
      Text(LiveTVTimeText.clock(rail.end))
        .opacity(hint == nil && offset + clockWidth < width - clearance ? 0.8 : 0)
    }
    .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    .playerOverlayText()
    .overlay(alignment: .leading) { clock.offset(x: offset) }
    .font(.caption.weight(.medium))
    .monospacedDigit()
  }

  private var clock: some View {
    Text(LiveTVTimeText.clock(position))
      .foregroundStyle(isFocused ? .black : .white)
      .shadow(color: isFocused ? .clear : .black.opacity(0.6), radius: 6, y: 1)
      .background {
        if isFocused {
          Capsule()
            .fill(.white)
            .padding(.horizontal, -10)
            .padding(.vertical, -3)
            .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
        }
      }
      .onGeometryChange(for: CGFloat.self, of: \.size.width) { clockWidth = $0 }
      .overlay(alignment: .leading) {
        HStack(spacing: spacing) {
          if rail.playhead >= 0.5 { hintText }
          if isPaused {
            Image(systemName: AppSymbol.playbackPaused)
              .resizable()
              .scaledToFit()
              .frame(width: 22, height: 22)
              .accessibilityLabel("已暂停")
          }
        }
        .playerOverlayText()
        .fixedSize()
        .alignmentGuide(.leading) { [spacing] in $0[.trailing] + spacing }
      }
      .overlay(alignment: .trailing) {
        if rail.playhead < 0.5 {
          hintText
            .playerOverlayText()
            .fixedSize()
            .alignmentGuide(.trailing) { [spacing] in $0[.leading] - spacing }
        }
      }
  }

  @ViewBuilder
  private var hintText: some View { if let hint { Text(hint) } }
}
