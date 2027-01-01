import SwiftUI

extension NotificationManager {
  /// 收藏和已看共用首屏反馈。离开后即使又回到同一页，也不再显示上次操作的提示。
  func detailSuccess(on navigation: ImageNavigationCoordinator, routeID: UUID) -> (String) -> Void {
    let token = navigation.sourceToken()
    return { [weak navigation] message in
      guard let navigation, navigation.topEntryID == routeID, navigation.isCurrent(token) else { return }
      self.show(message: message, type: .success)
    }
  }
}

/// 首屏右侧的一行演职员，例如「主演  甲, 乙」。
struct DetailHeroCredit: Identifiable, Equatable {
  let id: String
  let label: String
  let names: String
}

/// 详情页首屏：左边是片名和简介，右边是演职员，按钮在它们下面独占一整行。
///
/// 只负责排布和加载占位；没有内容的行不占位置，有哪些按钮由页面决定。
struct DetailHero<Buttons: View>: View {
  let title: String
  /// 片名下面一行，例如年份、类型。
  let primaryFacts: [String]
  let overview: String?
  /// 简介下面一行，例如来源、评分。
  let secondaryFacts: [String]
  let credits: [DetailHeroCredit]
  /// 完整资料还没到：除片名和按钮外都画占位。
  let isLoading: Bool
  /// 加载失败：占位停在原处，不再扫高光。
  let isFailed: Bool
  /// 加载期间显示在右侧的说明，例如正在重试、加载失败。
  let statusMessage: String?
  /// 直达的页面还在验证登录状态。
  let isVerifyingSignIn: Bool
  @ViewBuilder let buttons: Buttons

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack(alignment: .bottom, spacing: 0) {
        mainColumn
          .frame(maxWidth: UIScreen.main.bounds.width * 0.62, alignment: .leading)

        Spacer()

        creditsColumn
          // 演员分页补位晚到时淡入一次，不直接跳变；Reduce Motion 下保持静态。
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: credits)
          .frame(width: 480, alignment: .leading)
      }

      if isVerifyingSignIn {
        Label("正在验证登录状态…", systemImage: AppSymbol.account)
          .font(.caption).foregroundStyle(.secondary)
      }
      // 按钮文字一律单行：按钮多时宁可截断，也不折成两行撑高按钮。
      buttons
        .lineLimit(1)
    }
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isLoading)
    .padding(.bottom, 40)
  }

  private var mainColumn: some View {
    VStack(alignment: .leading, spacing: 20) {
      Text(title)
        .font(.title2.bold())
        .lineLimit(3)
        .multilineTextAlignment(.leading)
        .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 740, alignment: .leading)

      if isLoading {
        placeholderLine(width: 320)
          .modifier(shimmer)
          .transition(.opacity)
      } else if !primaryFacts.isEmpty {
        Text(primaryFacts.joined(separator: " · "))
          .font(.caption)
          .lineLimit(2)
          .foregroundColor(.primary)
          .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
          .frame(maxWidth: 740, alignment: .leading)
          .transition(.opacity)
      }

      if isLoading {
        VStack(alignment: .leading, spacing: Self.captionInterlineSpacing) {
          placeholderLine(width: 720)
          placeholderLine(width: 640)
        }
        .modifier(shimmer)
        .transition(.opacity)
      } else if let overview, !overview.isEmpty {
        Text(Self.singleParagraph(overview))
          .font(.caption)
          .lineLimit(5)
          .frame(maxWidth: 740, alignment: .leading)
          .foregroundColor(.secondary)
          .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
          .transition(.opacity)
      }

      if isLoading {
        placeholderLine(width: 420)
          .modifier(shimmer)
          .transition(.opacity)
      } else if !secondaryFacts.isEmpty {
        Text(secondaryFacts.joined(separator: " · "))
          .font(.caption)
          .lineLimit(2)
          .foregroundColor(.primary)
          .frame(maxWidth: 740, alignment: .leading)
          .transition(.opacity)
      }
    }
  }

  private var creditsColumn: some View {
    VStack(alignment: .leading, spacing: 12) {
      if isLoading {
        VStack(alignment: .leading, spacing: 12) {
          placeholderLine(width: 360)
          placeholderLine(width: 320)
        }
        .modifier(shimmer)
        if reduceMotion && !isFailed {
          // Reduce Motion 不扫高光：用静态文字传达加载，避免静止占位被读作卡死。
          Text("正在加载…")
            .font(.caption)
            .foregroundColor(.secondary)
        }
        if let statusMessage {
          Text(statusMessage)
            .font(.caption)
            .foregroundColor(.secondary)
        }
      } else {
        ForEach(credits) { credit in
          (Text("\(credit.label)  ")
            .foregroundColor(.secondary)
            + Text(credit.names)
            .foregroundColor(.primary))
            .font(.caption)
            .lineLimit(2)
            .transition(.opacity)
        }
      }
    }
  }

  private static func singleParagraph(_ text: String) -> String {
    text
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }

  private var shimmer: PlaceholderShimmer { PlaceholderShimmer(isActive: !isFailed) }

  private static var captionLineHeight: CGFloat { UIFont.preferredFont(forTextStyle: .caption1).lineHeight }

  /// 多行 caption 文本相比「单行 × 行数」多出的行距：占位两行需补 2pt 才等于真实两行文本高度，
  /// 否则两行简介就绪后标题会被顶起约 2pt。
  private static var captionInterlineSpacing: CGFloat { 2 }

  /// 加载期的就地占位行：与真实 caption 文本等高，细而淡。
  private func placeholderLine(width: CGFloat) -> some View {
    Text("\u{00A0}")
      .font(.caption)
      .frame(width: width)
      .overlay {
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.white.opacity(0.18))
          .frame(height: Self.captionLineHeight * 0.4)
      }
      .accessibilityHidden(true)
  }
}

/// 占位行上的斜向高光自左向右扫过，代替加载图标传达「正在加载」；
/// 只遮罩在占位形状上，Reduce Motion 时保持静态不扫。
private struct PlaceholderShimmer: ViewModifier {
  /// 失败后停扫，避免「已失败却仍像在加载」。
  var isActive: Bool = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.overlay {
      if !reduceMotion && isActive {
        TimelineView(.animation) { timeline in
          GeometryReader { geo in
            let phase = CGFloat(
              (timeline.date.timeIntervalSinceReferenceDate / 2.0)
                .truncatingRemainder(dividingBy: 1.0)
            )
            LinearGradient(
              colors: [.clear, .white.opacity(0.5), .clear],
              startPoint: .leading,
              endPoint: .trailing
            )
            .rotationEffect(.degrees(18))
            .frame(width: max(geo.size.width * 0.35, 80), height: geo.size.height * 2)
            .offset(
              x: geo.size.width * (phase * 1.8 - 0.6),
              y: -geo.size.height * 0.5
            )
          }
        }
        .mask(content)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
  }
}

/// 头部「播放」按钮上的文字：播放、继续播放，或带进度的某一集。
struct HeroPlayLabel: Equatable {
  let title: String
  var progress: Double? = nil
  let accessibilityLabel: String
}

/// 首帧按普通「播放」留宽。图标从胶囊中心移到左端，进度和文字从右侧滑入。
struct HeroPlayButtonLabel: View {
  let label: HeroPlayLabel?
  var checkingLibrary = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let waiting = label == nil
    HStack(spacing: 14) {
      Image(systemName: AppSymbol.play).hidden()
      HStack(spacing: 14) {
        if let progress = label?.progress {
          PlaybackProgressBar(fraction: progress)
            .transition(.opacity)
        }
        Text(label?.title ?? "播放")
          .monospacedDigit()
          .contentTransition(.opacity)
      }
      .opacity(waiting ? 0 : 1)
      .offset(x: waiting && !reduceMotion ? 26 : 0)
    }
    .overlay {
      GeometryReader { row in
        let width = row.size.width
        LoadingIcon(systemImage: AppSymbol.play, isLoading: checkingLibrary)
          .visualEffect { icon, geometry in
            icon.offset(x: waiting ? (width - geometry.size.width) / 2 : 0)
          }
          .frame(maxHeight: .infinity)
      }
    }
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: label)
  }
}
