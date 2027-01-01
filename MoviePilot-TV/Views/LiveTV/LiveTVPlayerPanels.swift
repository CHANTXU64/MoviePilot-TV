import SwiftUI

/// 播放界面左侧的频道列表：左边分类、右边频道，和节目单页的顺序一样。
struct LiveTVChannelPanel: View {
  let model: LiveTVPlayerModel

  private enum Item: Hashable {
    case category(LiveTVCategory)
    case channel(String)
  }

  @State private var category: LiveTVCategory
  @State private var didFocusCurrentChannel = false
  @FocusState private var focused: Item?

  init(model: LiveTVPlayerModel) {
    self.model = model
    let isListed = model.guide.channels(in: model.category).contains { $0.id == model.channel.id }
    _category = State(initialValue: isListed ? model.category : .all)
  }

  private var isInCategories: Bool { if case .category = focused { true } else { false } }

  var body: some View {
    HStack(alignment: .top, spacing: 24) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 4) {
            ForEach(model.guide.categories, id: \.self) { item in
              Button { category = item } label: {
                Text(item.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
              }
              .buttonStyle(LiveTVPanelRowStyle(isCurrent: item == category))
              .focused($focused, equals: .category(item))
              // 从频道往左要回到当前分类。不拦的话会落在同一高度的分类上，频道列表跟着换掉。
              .disabled(!isInCategories && item != category)
            }
          }
          .padding(8)
        }
        .onChange(of: category, initial: true) { _, target in
          if !isInCategories { proxy.scrollTo(target, anchor: .center) }
        }
      }
      .frame(width: 270)
      .focusSection()

      channelList
        .focusSection()
    }
    .scrollIndicators(.hidden)
    .padding(24)
    .frame(width: 980)
    .frame(maxHeight: .infinity)
    .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 40, style: .continuous))
    .playerGlass(in: RoundedRectangle(cornerRadius: 40, style: .continuous))
    .onChange(of: model.guide.categories) { _, items in
      if !items.contains(category) { category = .all }
    }
    .onChange(of: focused) { previous, item in
      if item == .channel(model.channel.id) || (previous != nil && item != nil) { didFocusCurrentChannel = true }
      if case .category(let item) = item { category = item }
    }
  }

  private var channelList: some View {
    let channels = model.guide.channels(in: category)
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(channels) { channel in
            Button { model.tune(to: channel, category: category) } label: {
              TimelineView(.everyMinute) { context in
                ChannelRow(channel: channel, program: model.guide.store.program(on: channel.id, at: context.date))
              }
            }
            .buttonStyle(LiveTVPanelRowStyle(isCurrent: channel.id == model.channel.id))
            .focused($focused, equals: .channel(channel.id))
            .onAppear {
              // 长列表滚动后这一行才会创建。用户已经移过焦点时不再把它拉回来。
              guard !didFocusCurrentChannel, channel.id == model.channel.id, model.overlay == .channels else { return }
              focused = .channel(channel.id)
            }
          }
        }
        .padding(8)
      }
      .id(category)
      .onAppear {
        if channels.contains(where: { $0.id == model.channel.id }) { proxy.scrollTo(model.channel.id, anchor: .center) }
      }
    }
  }

  private struct ChannelRow: View {
    let channel: LiveTVChannel
    let program: LiveTVProgram?

    var body: some View {
      HStack(spacing: 20) {
        LiveTVLogo(url: channel.logo, size: CGSize(width: 96, height: 60), name: channel.name)
        VStack(alignment: .leading, spacing: 2) {
          Text(channel.name).font(.callout.weight(.medium))
          if let program { Text(program.title).font(.caption).opacity(0.65) }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
      }
    }
  }
}

private struct LiveTVPanelRowStyle: ButtonStyle {
  let isCurrent: Bool

  func makeBody(configuration: Configuration) -> some View {
    Row(configuration: configuration, isCurrent: isCurrent)
  }

  private struct Row: View {
    let configuration: Configuration
    let isCurrent: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
      configuration.label
        .foregroundStyle(isFocused ? AnyShapeStyle(.black) : AnyShapeStyle(.primary))
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(
          .white.opacity(isFocused ? 1 : isCurrent ? 0.2 : 0),
          in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(configuration.isPressed ? 0.8 : 1)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
  }
}

/// 播放界面的「信息」：画面上这个节目的简介和录制。排法同点播的简介面板。
struct LiveTVInfoPanel: View {
  let model: LiveTVPlayerModel
  let onStopRecording: (LiveTVRecordingStop) -> Void

  var body: some View {
    TimelineView(.everyMinute) { context in
      let now = context.date
      let store = model.guide.store
      let channel = model.channel
      let position = model.position(at: now)
      let program = store.program(on: channel.id, at: position)
      let next = store.nextProgram(on: channel.id, after: position)
      let height = PlayerPanelLayout.infoPosterHeight
      PlayerGlassPanel {
        HStack(spacing: 40) {
          LiveTVLogo(
            url: channel.logo, size: CGSize(width: (height * 16 / 9).rounded(), height: height), name: channel.name,
            inset: 52, cornerRadius: PlayerPanelLayout.contentCornerRadius)
          VStack(alignment: .leading, spacing: 8) {
            Text([program?.title ?? channel.name, program?.subtitle].compactMap { $0 }.joined(separator: " · "))
              .font(.callout.weight(.semibold))
              .lineLimit(1)
            Text(program?.overview ?? "暂无简介")
              .font(.body)
              .foregroundStyle(program?.overview == nil ? .secondary : .primary)
              .lineLimit(3)
            DotHStack {
              Text(channel.name)
              if let program { Text(LiveTVTimeText.range(program, now: now)) }
              if let category = program?.category { Text(category) }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            if let next {
              Text("接下来 \(LiveTVTimeText.clock(next.start)) \(next.title)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          VStack(spacing: 20) {
            ForEach(LiveTVRecordAction.actions(for: program, on: channel, recordings: store.recordings)) { action in
              // 等服务器答复时不停用按钮，停用会让焦点跳走。
              Button(action.isLoading ? action.loadingTitle : action.title, systemImage: action.systemImage) {
                if !action.isLoading { action.perform(onStop: onStopRecording) }
              }
            }
          }
          .buttonStyle(.playerGlass)
          .fixedSize()
          .padding(.trailing, 32)
        }
        .frame(height: height)
      }
      .padding(.horizontal, ViewLayout.horizontalSafeInset)
      .focusSection()
    }
  }
}
