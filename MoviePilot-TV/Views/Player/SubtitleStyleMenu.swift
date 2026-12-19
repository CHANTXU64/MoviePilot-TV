import MediaAccessibilityKit
import SwiftUI

/// 设置页显示账号默认值，播放菜单显示当前轨真正生效的样式。两边都按系统的 ID 选择，允许重名。
struct SubtitleStyleMenu<Label: View>: View {
  let title: String
  let selection: SubtitleTextStyle
  let supportsEmbedded: Bool
  let select: (SubtitleTextStyle) -> Void
  @ViewBuilder let label: (String) -> Label

  @Environment(\.scenePhase) private var scenePhase
  @State private var profiles = CaptionProfile.availableForCurrentPlatform

  private var current: SubtitleTextStyle {
    switch selection {
    case .embedded: return supportsEmbedded ? .embedded : .system(nil)
    case .system(let id): return profiles.contains { $0.id == id } ? selection : .system(nil)
    }
  }

  private var currentName: String {
    switch current {
    case .embedded: "字幕自带样式"
    case .system(let id): profiles.first { $0.id == id }?.name ?? L10n.system
    }
  }

  var body: some View {
    Menu {
      Picker(title, selection: Binding(get: { current }, set: { select($0) })) {
        if supportsEmbedded {
          Text("字幕自带样式").tag(SubtitleTextStyle.embedded)
        }
        Text(L10n.system).tag(SubtitleTextStyle.system(nil))
        ForEach(profiles) { profile in
          Text(profile.name).tag(SubtitleTextStyle.system(profile.id))
        }
      }
      .pickerStyle(.inline)
      .labelsHidden()

      Section {
        SystemSettingsButton(title: L10n.captionStyleSettings, destination: .captionStyles)
      }
    } label: {
      label(currentName)
    }
    .menuOrder(.fixed)
    .task(id: scenePhase) {
      guard scenePhase == .active else { return }
      if #available(tvOS 26, *) {
        for await updated in CaptionProfile.updates { profiles = updated }
      }
    }
  }
}
