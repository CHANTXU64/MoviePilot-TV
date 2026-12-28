//
// MoviePilot-TV
//
// 「…」菜单里的「画面比例」。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct VideoScaleMenu: View {

        @Environment(MediaSession.self)
        private var mediaSession

        var body: some View {
            Menu(L10n.videoScale, systemImage: VideoPlayerActionButton.videoScale.systemImage) {
                Picker(L10n.videoScale, selection: Binding(
                    get: { mediaSession.videoScale },
                    set: { mediaSession.selectVideoScale($0) }
                )) {
                    ForEach(VideoScale.allCases, id: \.self) { scale in
                        Text(scale.title).tag(scale)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            .menuOrder(.fixed)
        }
    }
}
