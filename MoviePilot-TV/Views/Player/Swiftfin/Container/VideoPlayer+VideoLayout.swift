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
// 修改：删去 `#if os(iOS)` 分支（刘海留白与 iOS 缩放视口）；按所选画面比例（`VideoScale`）裁切、拉伸，并给出字幕能用的区域。
//

import SwiftUI

extension VideoPlayer {

    struct VideoLayout {

        private let aspectRatio: CGFloat?
        private let scale: VideoScale
        let renderSize: CGSize
        /// 画面按原比例排好后，再缩放到所选比例。宽高可以不同。
        let renderScale: CGSize

        init(videoSize: CGSize, viewportSize: CGSize, scale: VideoScale = .original) {
            self.aspectRatio = videoSize.aspectRatio
            self.scale = scale
            let geometry = Self.renderGeometry(aspectRatio: aspectRatio, viewportSize: viewportSize, scale: scale)
            self.renderSize = geometry.size
            self.renderScale = geometry.scale
        }

        private static func renderGeometry(
            aspectRatio: CGFloat?,
            viewportSize: CGSize,
            scale: VideoScale
        ) -> (size: CGSize, scale: CGSize) {
            if let aspectRatio, viewportSize.aspectRatio != nil {
                let height = viewportSize.width / aspectRatio
                let heightScale = viewportSize.height / height

                if height.isFinite, height > 0, heightScale.isFinite {
                    let size = CGSize(width: viewportSize.width, height: height)
                    switch scale {
                    case .original:
                        return (size, CGSize(width: min(1, heightScale), height: min(1, heightScale)))
                    case .crop:
                        return (size, CGSize(width: max(1, heightScale), height: max(1, heightScale)))
                    case .stretch:
                        return (size, CGSize(width: 1, height: heightScale))
                    case .fourByThree:
                        let target = fitted(4 / 3, in: viewportSize)
                        return (size, CGSize(width: target.width / size.width, height: target.height / size.height))
                    }
                }
            }

            return (viewportSize, CGSize(width: 1, height: 1))
        }

        private static func fitted(_ aspectRatio: CGFloat, in size: CGSize) -> CGSize {
            let width = min(size.width, size.height * aspectRatio)
            return CGSize(width: width, height: width / aspectRatio)
        }

        /// 整幅画面的位置。裁切填满时会超出 `bounds`。
        func videoFrame(in bounds: CGRect) -> CGRect {
            frame(in: bounds, scale: scale)
        }

        /// 原始比例时画面的位置。图片字幕一直按它放：不变形、不被裁掉，几行之间的距离也不变。
        func originalFrame(in bounds: CGRect) -> CGRect {
            frame(in: bounds, scale: .original)
        }

        private func frame(in bounds: CGRect, scale: VideoScale) -> CGRect {
            let geometry = Self.renderGeometry(aspectRatio: aspectRatio, viewportSize: bounds.size, scale: scale)
            let size = CGSize(
                width: geometry.size.width * geometry.scale.width,
                height: geometry.size.height * geometry.scale.height
            )
            guard size.width.isFinite, size.height.isFinite else { return bounds }

            return CGRect(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        }

        /// 看得见的那部分画面。文字字幕排在这里面，裁切时不会跟着画面被切掉。
        func visibleFrame(in bounds: CGRect) -> CGRect {
            videoFrame(in: bounds).intersection(bounds)
        }

        /// 画面被裁掉的四边宽度。
        func croppedInsets(in bounds: CGRect) -> UIEdgeInsets {
            let video = videoFrame(in: bounds)
            let visible = visibleFrame(in: bounds)
            return UIEdgeInsets(
                top: visible.minY - video.minY,
                left: visible.minX - video.minX,
                bottom: video.maxY - visible.maxY,
                right: video.maxX - visible.maxX
            )
        }

    }

    struct VideoViewport<Content: View>: View {

        let videoSize: () -> CGSize
        let scale: VideoScale

        @ViewBuilder
        let content: (VideoLayout) -> Content

        private var viewport: some View {
            GeometryReader { viewport in
                content(VideoLayout(
                    videoSize: videoSize(),
                    viewportSize: viewport.size,
                    scale: scale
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
