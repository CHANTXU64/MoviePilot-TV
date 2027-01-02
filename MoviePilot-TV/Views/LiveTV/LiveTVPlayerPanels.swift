import SwiftUI

/// 播放界面左侧的频道列表：左边分类、右边频道，顺序和选中的样子都和节目单页一样。
struct LiveTVChannelPanel: View {
  let model: LiveTVPlayerModel

  private enum Item: Hashable {
    case category(LiveTVCategory)
    case channel(String)
  }

  /// 第一行和最后一行离屏幕边缘的距离。留在滚动内容里，滚动时行一直滚到屏幕边缘，中间不截断。
  private static let verticalInset = ViewLayout.platformDefault.edgePadding + 32

  @State private var category: LiveTVCategory
  @State private var didFocusCurrentChannel = false
  @Namespace private var panel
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
              .disabled(!didFocusCurrentChannel || (!isInCategories && item != category))
            }
          }
          .padding(.horizontal, 8)
          .padding(.vertical, Self.verticalInset)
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
    .focusScope(panel)
    .scrollIndicators(.hidden)
    .frame(width: 980)
    .frame(maxHeight: .infinity)
    .onChange(of: model.guide.categories) { _, items in
      if !items.contains(category) { category = .all }
    }
    .onChange(of: focused) { _, item in
      if item == .channel(model.channel.id) { didFocusCurrentChannel = true }
      if case .category(let item) = item { category = item }
    }
  }

  private var channelList: some View {
    let channels = model.guide.channels(in: category)
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(channels) { channel in
            Button { model.selectChannel(channel, in: category) } label: {
              TimelineView(.everyMinute) { context in
                ChannelRow(channel: channel, program: model.guide.store.program(on: channel.id, at: context.date))
              }
            }
            .buttonStyle(LiveTVPanelRowStyle(isCurrent: channel.id == model.channel.id))
            .focused($focused, equals: .channel(channel.id))
            .prefersDefaultFocus(!didFocusCurrentChannel && channel.id == model.channel.id, in: panel)
            .disabled(!didFocusCurrentChannel && channel.id != model.channel.id)
          }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, Self.verticalInset)
      }
      // 系统会把靠近上下边缘的选中行往中间滚。从分类往右时不让它滚，直接停在同一高度的频道上。
      .scrollDisabled(isInCategories)
      .id(category)
      .onAppear {
        if channels.contains(where: { $0.id == model.channel.id }) {
          proxy.scrollTo(model.channel.id, anchor: .center)
        } else {
          didFocusCurrentChannel = true
        }
      }
      // 先滚到当前频道，再等系统确认焦点。转场期间目标行可能还没有挂载。
      .background(PresentationReadyAction(
        isEnabled: !didFocusCurrentChannel && model.overlay == .channels,
        maximumAttempts: 60, onAttemptsExhausted: { didFocusCurrentChannel = true }
      ) {
        guard !didFocusCurrentChannel, model.overlay == .channels else { return }
        proxy.scrollTo(model.channel.id, anchor: .center)
        focused = .channel(model.channel.id)
      })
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
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(
          .white.opacity(isFocused ? TextCardFocusAppearance.emphasizedFocusedFillOpacity : isCurrent ? 0.16 : 0),
          in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .focusEmphasisRing(isFocused: isFocused, cornerRadius: 18, style: .continuous)
        .scaleEffect(isFocused && !configuration.isPressed ? 1.02 : 1)
        .animation(.easeOut(duration: 0.15), value: isFocused)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
  }
}
