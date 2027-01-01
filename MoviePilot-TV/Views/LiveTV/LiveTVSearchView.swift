import SwiftUI

/// 直播页的「搜索」：按名字找频道，点一下就看。没输入时列出全部频道。
struct LiveTVSearchView: View {
  let store: LiveTVStore
  let onPlay: (LiveTVChannel) -> Void

  private struct Entry: Sendable {
    let channel: LiveTVChannel
    let key: String
  }

  @State private var query = ""
  /// 频道名比较用的写法要转换繁简体，频道多时较慢，只算一次。
  @State private var entries: [Entry] = []

  private let columns = Array(repeating: GridItem(.flexible(), spacing: 40), count: 3)

  private var results: [LiveTVChannel] {
    let key = LiveTVNameMatching.searchKey(for: query)
    return entries.filter { key.isEmpty || $0.key.contains(key) }.map(\.channel)
  }

  var body: some View {
    let results = results
    ScrollView {
      LazyVGrid(columns: columns, spacing: 40) {
        ForEach(results) { channel in
          Button { onPlay(channel) } label: {
            TimelineView(.everyMinute) { context in
              LiveTVSearchCard(channel: channel, program: store.program(on: channel.id, at: context.date))
            }
          }
          .buttonStyle(TextCardButtonStyle(emphasizesFocus: true))
        }
      }
      .padding(.vertical, 40)
    }
    .scrollClipDisabled()
    .overlay {
      if results.isEmpty, !entries.isEmpty {
        ContentUnavailableView("没有找到频道", systemImage: AppSymbol.search)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(AppBackground())
    .searchable(text: $query, prompt: "频道名称")
    .task(id: store.channels) {
      let next = await Self.entries(for: store.channels)
      if !Task.isCancelled { entries = next }
    }
  }

  @concurrent
  private nonisolated static func entries(for channels: [LiveTVChannel]) async -> [Entry] {
    channels.map { Entry(channel: $0, key: LiveTVNameMatching.searchKey(for: $0.name)) }
  }
}

private struct LiveTVSearchCard: View {
  let channel: LiveTVChannel
  let program: LiveTVProgram?

  var body: some View {
    HStack(spacing: 24) {
      LiveTVLogo(url: channel.logo, size: CGSize(width: 136, height: 85), name: channel.name)
      VStack(alignment: .leading, spacing: 6) {
        Text(channel.name).font(.callout.weight(.medium))
        if let detail = program?.title ?? channel.groups.first {
          Text(detail).font(.caption).foregroundStyle(.secondary)
        }
      }
      .lineLimit(1)
      Spacer(minLength: 0)
    }
    .padding(24)
    .accessibilityElement(children: .combine)
  }
}
