import SwiftUI

/// 左侧二维码、右侧说明和按钮。三种状态共用同一布局，切换时画面和焦点都不跳。
struct LogExportSheet: View {
  private static let width: CGFloat = 1240
  private static let codeSize: CGFloat = 420

  @ObservedObject var server: LogExportServer
  let retry: () -> Void
  let close: () -> Void

  var body: some View {
    HStack(alignment: .top, spacing: ReadingSheetLayout.columnSpacing) {
      codeTile

      VStack(alignment: .leading, spacing: 0) {
        Text("扫码导出日志")
          .font(.title3.bold())
        details
        Spacer(minLength: 28)
        buttons
      }
      .frame(maxWidth: .infinity, minHeight: Self.codeSize, alignment: .leading)
    }
    .padding(.horizontal, ReadingSheetLayout.horizontalPadding)
    .padding(.vertical, ReadingSheetLayout.verticalPadding)
    .frame(width: Self.width)
    .fixedSize(horizontal: false, vertical: true)
    .onExitCommand(perform: close)
    .onDisappear { server.stop() }
  }

  private var codeTile: some View {
    ZStack {
      let tile = RoundedRectangle(cornerRadius: 28, style: .continuous)
      switch server.phase {
      case .preparing:
        tile.fill(.white.opacity(0.08))
        ProgressView()
      case .sharing(let share):
        tile.fill(.white)
        Image(decorative: share.image, scale: 1)
          .interpolation(.none)
          .resizable()
          // 白边至少留四格，手机才容易识别。
          .padding(36)
      case .ended:
        tile.fill(.white.opacity(0.08))
        Image(systemName: AppSymbol.logExport)
          .font(.system(size: 96))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .frame(width: Self.codeSize, height: Self.codeSize)
  }

  @ViewBuilder private var details: some View {
    switch server.phase {
    case .preparing:
      Text("正在准备日志…")
        .foregroundStyle(.secondary)
        .padding(.top, 12)
    case .sharing(let share):
      Text(share.summary)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.top, 12)
      Text("用手机相机扫描，或在浏览器打开")
        .padding(.top, 40)
      Text(verbatim: share.shortAddress)
        .font(.system(size: 29, weight: .medium, design: .monospaced))
        .padding(.top, 8)
      Text("手机和电视要在同一网络。日志可能含隐私。")
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.top, 24)
      if let warning = share.warning {
        Text(warning)
          .font(.caption)
          .foregroundStyle(.orange)
          .padding(.top, 12)
      }
    case .ended(let reason):
      Text(reason)
        .foregroundStyle(.secondary)
        .padding(.top, 12)
    }
  }

  private var buttons: some View {
    HStack(spacing: 28) {
      if case .ended = server.phase {
        Button("重新生成", action: retry)
      }
      // 始终是同一个按钮，只换文字，状态切换时焦点留在原处。
      Button(closeTitle, action: close)
      if case .sharing(let share) = server.phase {
        remainingTime(until: share.deadline)
      }
    }
  }

  private var closeTitle: String {
    switch server.phase {
    case .preparing: "取消"
    case .sharing: "停止共享"
    case .ended: "关闭"
    }
  }

  private func remainingTime(until deadline: ContinuousClock.Instant) -> some View {
    TimelineView(.periodic(from: .now, by: 1)) { _ in
      let remaining = ContinuousClock.now.duration(to: deadline).components
      let seconds = max(0, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
      Text(String(format: "剩余 %02d:%02d", seconds / 60, seconds % 60))
        .font(.callout)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
  }
}
