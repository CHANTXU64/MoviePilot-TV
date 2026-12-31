import SwiftUI

/// 播放中断的 Sheet：单栏居中，高度随内容。只有一两句话加几个操作，不用阅读型 Sheet 的大两栏。
/// 各部分沿用现有 Sheet 的组件：出错原因用 `SheetMessageBlock`，版本等信息用 `SheetInfoTags`，
/// 按钮用整行宽的 `SheetActionButton`，内边距同 `SheetSettingsPanel`。
/// 播放器留在底下，重试成功后 Sheet 收起、原地接着播；遥控器返回键关闭 Sheet 即退出播放（见 `InAppPlaybackScreen`）。
/// 查询媒体库链接期间已有的操作立即可用，链接查到后再补上「跳转媒体库」。
struct PlaybackInterruptionView: View {
  let mediaSession: MediaSession
  @Environment(\.openURL) private var openURL
  /// 重试成功时 Sheet 收起要播一段动画，这期间会话里的原因已清空，保留最后一次的原因，内容不闪空。
  @State private var message = ""
  @State private var libraryURL: URL?
  @FocusState private var retryFocused: Bool

  static let width: CGFloat = 800

  private var session: PlaybackSession { mediaSession.session }
  private var openingLibrary: Bool { mediaSession.interruptionAction == .openLibrary }

  /// 笼统的「意外中断」不单独写原因，下面直接说能从哪里接着播。
  private var reason: String? {
    guard !message.isEmpty, message != PlaybackFailureMessage.playbackInterrupted else { return nil }
    return message
  }

  var resumeHint: String {
    let elapsed = mediaSession.interruptionElapsed
    guard elapsed >= .seconds(1) else { return "请重试" }
    return "重试将从 \(elapsed.formatted(.runtime)) 继续播放"
  }

  /// 与播放设置里的版本菜单同一个名字（短版本带片长）。
  var versionTitle: String {
    let playback = session.interruptedPlayback
    if playback.displayedVersionID == nil { return playback.displayedVersionName ?? "蓝光原盘" }
    let source = playback.versionSource
    return MediaSession.versions(of: playback.version).first { $0.id == source.id }?.displayTitle
      ?? PlaybackMediaSourceInfo(source: source).displayTitle
  }

  private var partTitle: String? {
    guard let item = mediaSession.interruptedItem ?? mediaSession.playbackItem, let id = item.selectedPartID,
      let index = item.parts.firstIndex(where: { $0.id == id })
    else { return nil }
    return "第 \(index + 1) 段，共 \(item.parts.count) 段"
  }

  @ViewBuilder private var playbackTitle: some View {
    let playback = session.playback
    if playback.item.kind == .episode, let lines = playback.metadata.episodeTitleLines {
      let full = PlaybackTitles.join([lines.heading, lines.detail])
      ViewThatFits(in: .horizontal) {
        Text(full).fixedSize()
        VStack(spacing: 0) {
          Text(lines.heading)
          Text(lines.detail)
        }
        .minimumScaleFactor(0.85)
      }
      .lineLimit(1)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text(full))
    } else {
      Text(playback.title).lineLimit(2)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      Text("播放中断")
        .font(.title3.bold())
        .accessibilityAddTraits(.isHeader)
      playbackTitle
        .font(.headline)
        .padding(.top, 16)

      VStack(spacing: 14) {
        if let reason { SheetMessageBlock(message: reason) }
        Text(resumeHint)
          .font(.caption)
          .foregroundStyle(.secondary)
        // 中断的是哪一份文件：重试、换版之前先看清楚。
        SheetInfoTags(horizontalAlignment: .center) {
          SheetInfoTag(systemImage: AppSymbol.playbackVersion, text: versionTitle)
          if let partTitle { SheetInfoTag(systemImage: AppSymbol.playbackPart, text: partTitle) }
          SheetInfoTag(systemImage: AppSymbol.playbackServer, text: session.connection.serverName)
        }
      }
      .padding(.top, 28)

      actions
        .padding(.top, 40)
    }
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
    .fixedSize(horizontal: false, vertical: true)
    .padding(.horizontal, 56)
    .padding(.vertical, 52)
    .frame(width: Self.width)
    .applySheetStyles()
    .defaultFocus($retryFocused, true)
    .onChange(of: mediaSession.interruptionMessage, initial: true) { _, new in
      if let new { message = new }
    }
    .task {
      guard let api = session.scope.apiService, session.scope.canContinue else { return }
      let result = await api.resolveMediaServerAppURL(
        serverName: session.connection.serverName, itemID: session.item.id, serverID: session.connection.serverID)
      guard session.scope.canContinue, !session.isStopped else { return }
      libraryURL = result.url
    }
  }

  /// 当前操作保留焦点并显示进度，其他版本和媒体库入口可直接取代播放器的准备任务。
  private var actions: some View {
    VStack(spacing: 20) {
      SheetActionButton(
        title: "重试", systemImage: AppSymbol.retry, loadingTitle: "正在准备",
        isLoading: mediaSession.interruptionAction == .retry, isDisabled: openingLibrary, focus: $retryFocused
      ) {
        mediaSession.retryPlayback()
      }

      let alternatives = mediaSession.alternativeVersions
      let pending = mediaSession.pendingVersion
      if !alternatives.isEmpty || pending != nil {
        // 和 Sheet 里的其他选择一样用系统菜单，不再叠一层 Sheet（见 `SheetPicker`）。
        Menu {
          if let pending {
            Label(pending.displayTitle, systemImage: AppSymbol.time).disabled(true)
          }
          ForEach(alternatives) { version in
            Button(version.displayTitle) {
              mediaSession.retryPlayback(versionID: version.id)
            }
          }
        } label: {
          HStack(spacing: 8) {
            LoadingIcon(systemImage: AppSymbol.switchVersion, isLoading: pending != nil)
            Text(pending.map { "正在切换到「\($0.displayTitle)」" } ?? "切换版本")
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity)
        }
        .disabled(openingLibrary)
      }

      if let libraryURL {
        SheetActionButton(
          title: "跳转媒体库", systemImage: AppSymbol.openInLibrary, loadingTitle: "正在打开", isLoading: openingLibrary
        ) {
          mediaSession.openLibrary(libraryURL, using: openURL)
        }
      }

      SheetActionButton(title: "退出", systemImage: AppSymbol.closePlayer, loadingTitle: "", isLoading: false) {
        mediaSession.stop()
      }
    }
  }
}
