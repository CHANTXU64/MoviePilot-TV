import SwiftUI

/// 等待信息时不占遥控器焦点，已读到的菜单仍可操作。
struct PlaybackFileLoading: View {
  let message: String

  var body: some View {
    HStack(spacing: 12) {
      ProgressView().controlSize(.small).accessibilityHidden(true)
      Text(message)
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .accessibilityElement(children: .combine)
  }
}

struct DiscTitlePicker: View {
  @Binding var manual: Bool
  let isDisabled: Bool

  var body: some View {
    SheetPicker(title: "标题", selection: $manual, options: [
      PickerOption(title: "自动", value: false), PickerOption(title: "播放时手动选择", value: true)
    ])
    .disabled(isDisabled)
  }
}

/// 单集面板右栏底部：这一集会播的文件的视频、音频和字幕，各占一行。每行写当前的选择和它的参数，
/// 有得选时整行是一个菜单按钮，没得选时只显示。只显示的行不接焦点，所以不能并排，否则旁边那格很难移过去。
struct EpisodeFileSection: View {
  @Binding var selection: EpisodeFileSelection
  var discTitle: DiscTitlePicker?

  var body: some View {
    let source = selection.source
    VStack(spacing: 16) {
      if let source {
        let versions = MediaSession.versions(of: selection.details.sources, current: selection.details.defaultChoice)
        let detail = PlaybackMediaInfo.versionDetail(source)
        let name = versions.first { $0.id == source.id }?.displayTitle
        if versions.count > 1 || detail != nil {
          EpisodeFileRow(
            title: "视频", value: name ?? "默认版本", detail: detail,
            options: versions.compactMap { version in
              guard let id = version.id, let source = selection.versionSource(id)
              else { return nil }
              return PickerOption(
                title: version.displayTitle, value: id,
                detail: PlaybackMediaInfo.versionDetail(source, isBrief: true))
            },
            selection: Binding { selection.sourceID } set: { selection.selectVersion($0) })
        }
      }
      if let discTitle { discTitle }
      if discTitle?.manual != true {
        if !selection.canPickTracks && (!selection.audioTracks.isEmpty || !selection.subtitleTracks.isEmpty) {
          Text("媒体服务器的版本编号无法区分这份文件，请在播放时选择音轨和字幕。")
            .font(.caption).foregroundStyle(.secondary)
        }
        Group {
          audioRow
          subtitleRow
        }
        .disabled(!selection.canPickTracks)
      }
    }
    .applySheetStyles()
  }

  @ViewBuilder
  private var audioRow: some View {
    let options = Self.options(for: selection.audioTracks)
    if options.isEmpty && !selection.audioTracks.isEmpty {
      Text("音轨编号重复，请在播放时选择音轨。").font(.caption).foregroundStyle(.secondary)
    } else if let current = selection.audio, let option = options.first(where: { $0.value == current.id }) {
      EpisodeFileRow(
        title: "音频", value: option.title, detail: option.detail, options: options,
        selection: Binding { selection.audio?.id ?? "" } set: { selection.selectAudio($0) })
    }
  }

  @ViewBuilder
  private var subtitleRow: some View {
    let tracks = Self.options(for: selection.subtitleTracks)
    if !tracks.isEmpty {
      let options = Self.subtitleOptions(tracks, automatic: selection.automaticSubtitle)
      let current = options.first { $0.value == selection.subtitle }
      EpisodeFileRow(
        title: "字幕", value: current?.title ?? "关闭", detail: current?.detail, options: options,
        selection: Binding { selection.subtitle } set: { selection.selectSubtitle($0) })
    } else if !selection.subtitleTracks.isEmpty {
      Text("字幕编号重复，请在播放时选择字幕。").font(.caption).foregroundStyle(.secondary)
    } else if selection.source?.streams.isEmpty == false {
      // 服务器还没分析过的文件没有任何轨道信息，不能说它没有字幕。
      EpisodeFileRow(
        title: "字幕", value: "没有可用的字幕", detail: nil, options: [],
        selection: .constant(EpisodeFileSelection.Subtitle.off))
    }
  }

  static func options(for tracks: [ServerTrack]) -> [PickerOption<ServerTrack.ID>] {
    // 上报和起播都要按服务器序号选轨，不能只给菜单临时补一个不同的 ID。
    guard Set(tracks.map(\.id)).count == tracks.count else { return [] }
    return tracks.enumerated().map { index, track in
      PickerOption(
        title: PlayerTrackLabel.name(for: PlayerTrack(track, id: index), index: index), value: track.id,
        detail: PlaybackMediaInfo.trackDetail(track))
    }
  }

  static func subtitleOptions(
    _ tracks: [PickerOption<ServerTrack.ID>], automatic: EpisodeFileSelection.Subtitle
  ) -> [PickerOption<EpisodeFileSelection.Subtitle>] {
    var options = [PickerOption(title: "关闭", value: EpisodeFileSelection.Subtitle.off)]
    if case .forcedCues(let id) = automatic {
      options.append(PickerOption(title: "仅强制", value: automatic, detail: tracks.first { $0.value == id }?.title))
    }
    return options + tracks.map { PickerOption(title: $0.title, value: .track($0.value), detail: $0.detail) }
  }
}

struct EpisodeFileRow<Value: Hashable>: View {
  let title: String
  let value: String
  let detail: String?
  let options: [PickerOption<Value>]
  @Binding var selection: Value

  var body: some View {
    if options.count > 1 {
      Menu {
        Picker(title, selection: $selection) {
          ForEach(options) { option in
            option.menuLabel(truncatesTitle: false)
              .tag(option.value)
          }
        }
        .pickerStyle(.inline)
      } label: {
        EpisodeFileRowLabel(title: title, value: value, detail: detail, isMenu: true)
      }
      .menuStyle(.button)
    } else {
      EpisodeFileRowLabel(title: title, value: value, detail: detail, isMenu: false)
        // 和菜单按钮自带的边距一致，两种行的文字才能对齐。
        .padding(.horizontal, 30)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
  }
}

struct EpisodeFileRowLabel: View {
  let title: String
  let value: String
  let detail: String?
  let isMenu: Bool

  var body: some View {
    HStack(spacing: 24) {
      Text(title)
        .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text(value)
          .lineLimit(1)
        if let detail {
          Text(detail)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if isMenu {
        Image(systemName: AppSymbol.menuDisclosure)
          .font(.caption.bold())
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
