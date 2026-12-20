import SwiftUI

/// 蓝光原盘有多个标题时的「标题」页签：和「选集」一样是一排卡片，选一张就切到那个标题播放。
/// 切换和原来的菜单走同一个入口（`MediaSession.selectDiscTitle`），载入中、跳转中按下不生效；切完面板留着，由控制条自动收起。
@MainActor
struct DiscTitlesSupplement: @MainActor VideoPlayerSupplement {

  @Environment(MediaSession.self)
  private var mediaSession

  let id: String
  let titles: [DiscTitleCard]
  /// 正在播（或正在切过去）的标题。
  let selectedID: Int?

  var displayTitle: String {
    "标题"
  }

  var body: some View {
    VideoPlayer.PosterCollectionView(
      data: titles,
      currentElementID: selectedID,
      badge: \.title.durationText,
      title: \.displayTitle,
      currentProgress: { [mediaSession] in
        guard let runtime = mediaSession.timelineRuntime, runtime > .zero else { return nil }
        return mediaSession.timelineSeconds / runtime
      },
      action: { [mediaSession] card in mediaSession.selectDiscTitle(card.id) }
    )
  }
}

/// 「标题」页签里的一张卡。原盘标题没有截图，剧照位置露出玻璃和条目类型图标（同没有截图的章节卡）。
nonisolated struct DiscTitleCard: Poster {

  let title: PlayerDiscTitle
  let systemImage: String
  let preferredPosterDisplayType: PosterDisplayType = .landscape

  var id: Int {
    title.id
  }

  var displayTitle: String {
    title.name
  }

  func imageSources(for displayType: PosterDisplayType, environment: Empty) -> [ImageSource] {}

  func posterAccessibility(configuration: PosterConfiguration) -> PosterAccessibility {
    PosterAccessibility(label: displayTitle, value: title.durationText ?? "")
  }
}
