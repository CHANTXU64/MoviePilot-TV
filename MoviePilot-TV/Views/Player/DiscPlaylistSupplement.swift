import SwiftUI

nonisolated struct DiscScanReport: Equatable, Sendable {
  struct Entry: Equatable, Sendable {
    let name: String
    let reason: String
  }

  let stopReason: String?
  let excluded: [Entry]
}

#if DEBUG || TESTING
/// 光盘扫描结果只供查看，不能把被排除的播放列表当作可切换的标题。
struct DiscPlaylistSupplement: @MainActor VideoPlayerSupplement {
  let id: String
  let report: DiscScanReport
  let displayTitle = "蓝光扫描"

  var body: some View {
    ScrollView(.horizontal) {
      LazyHStack(spacing: 24) {
        card(report.stopReason == nil ? "已完成扫描" : "扫描不完整",
          report.stopReason ?? "已排除 \(report.excluded.count) 个播放列表")
        ForEach(report.excluded.indices, id: \.self) { index in
          let entry = report.excluded[index]
          card(entry.name, entry.reason)
        }
      }
      .edgePadding(.horizontal)
    }
    .scrollClipDisabled()
    .scrollIndicators(.hidden)
    .fixedSize(horizontal: false, vertical: true)
    .padding(.top, PlayerPanelLayout.tabGap)
    .focusSection()
  }

  private func card(_ title: String, _ detail: String) -> some View {
    PlayerGlassControl(
      shape: RoundedRectangle(cornerRadius: PlayerPanelLayout.cornerRadius, style: .continuous),
      isPressed: false, focusedScale: 1.04
    ) {
      VStack(alignment: .leading, spacing: 10) {
        Text(title).font(.headline)
        Text(detail).font(.callout)
      }
      .frame(width: 390, alignment: .leading)
      .frame(minHeight: 125, alignment: .leading)
      .padding(PlayerPanelLayout.padding)
    }
    .accessibilityElement(children: .combine)
    .focusable()
    .focusEffectDisabled()
  }
}
#endif
