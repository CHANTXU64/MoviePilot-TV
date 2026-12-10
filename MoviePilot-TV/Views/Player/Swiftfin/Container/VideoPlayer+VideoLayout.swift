//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Container/VideoPlayer+VideoLayout.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：删去 `#if os(iOS)` 分支（刘海留白与 iOS 缩放视口）。
//

import SwiftUI

extension VideoPlayer {

    struct VideoLayout {

        private let aspectRatio: CGFloat?
        let renderSize: CGSize
        let renderScale: CGFloat

        init(videoSize: CGSize, viewportSize: CGSize) {
            self.aspectRatio = videoSize.aspectRatio
            let geometry = Self.renderGeometry(aspectRatio: aspectRatio, viewportSize: viewportSize)
            self.renderSize = geometry.size
            self.renderScale = geometry.scale
        }

        private static func renderGeometry(
            aspectRatio: CGFloat?,
            viewportSize: CGSize
        ) -> (size: CGSize, scale: CGFloat) {
            if let aspectRatio, viewportSize.aspectRatio != nil {
                let height = viewportSize.width / aspectRatio
                let heightScale = viewportSize.height / height

                if height.isFinite, height > 0, heightScale.isFinite {
                    return (CGSize(width: viewportSize.width, height: height), min(1, heightScale))
                }
            }

            return (viewportSize, 1)
        }

        func videoFrame(in bounds: CGRect) -> CGRect {
            let geometry = Self.renderGeometry(aspectRatio: aspectRatio, viewportSize: bounds.size)
            let size = CGSize(width: geometry.size.width * geometry.scale, height: geometry.size.height * geometry.scale)
            guard size.width.isFinite, size.height.isFinite else { return bounds }

            return CGRect(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        }

    }

    struct VideoViewport<Content: View>: View {

        let videoSize: () -> CGSize

        @ViewBuilder
        let content: (VideoLayout) -> Content

        private var viewport: some View {
            GeometryReader { viewport in
                content(VideoLayout(
                    videoSize: videoSize(),
                    viewportSize: viewport.size
                ))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }

        var body: some View {
            viewport
                .ignoresSafeArea(.container)
        }
    }
}
