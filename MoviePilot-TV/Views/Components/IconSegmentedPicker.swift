import SwiftUI

/// 每格都是「图标＋文字」的系统分段控件。
///
/// 系统分段一格只能放文字或图片：`Label` 只显示文字，前后加空格又会撑歪。所以把图标、文字和两边的留白
/// 画成一张图放进去，焦点、切换和底色都还是系统的。
struct IconSegmentedPicker<Value: Hashable>: View {
  struct Option: Identifiable {
    let value: Value
    let title: String
    let symbol: String

    var id: Value { value }
  }

  let title: String
  let options: [Option]
  @Binding var selection: Value

  @FocusState private var isFocused: Bool
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    Picker(title, selection: $selection) {
      ForEach(options) { option in
        Image(uiImage: IconSegmentImage.image(
          title: option.title, symbol: option.symbol,
          tone: .resolve(isSelected: option.value == selection, isFocused: isFocused), scale: displayScale
        ))
        .accessibilityLabel(option.title)
        .tag(option.value)
      }
    }
    .pickerStyle(.segmented)
    .focused($isFocused)
    .fixedSize()
  }
}

@MainActor
enum IconSegmentImage {
  /// 系统不会给分段里的图片换色，三种颜色各画一张。
  enum Tone: Hashable {
    case normal, dimmed
    /// 压在聚焦的白底上。
    case focused

    static func resolve(isSelected: Bool, isFocused: Bool) -> Tone {
      if isSelected { return isFocused ? .focused : .normal }
      // tvOS 18 选中的一格没有底色，只靠其他格变暗来区分。
      if #available(tvOS 26, *) { return .normal }
      return .dimmed
    }

    fileprivate var color: Color {
      switch self {
      case .normal: .white
      case .dimmed: .white.opacity(0.6)
      case .focused: .black
      }
    }
  }

  private struct Key: Hashable {
    let title: String
    let symbol: String
    let tone: Tone
    let scale: CGFloat
  }

  private static var cache: [Key: UIImage] = [:]

  static func image(title: String, symbol: String, tone: Tone, scale: CGFloat) -> UIImage {
    let key = Key(title: title, symbol: symbol, tone: tone, scale: scale)
    if let image = cache[key] { return image }
    let label = HStack(spacing: 12) {
      Image(systemName: symbol)
      Text(title)
    }
    .font(.body.weight(.medium))
    .foregroundStyle(tone.color)
    .padding(.horizontal, 30)
    // 类型擦除的原因见 `AppBackground.renderedImage`。
    let renderer = ImageRenderer(content: AnyView(label))
    renderer.scale = scale
    guard let image = renderer.uiImage?.withRenderingMode(.alwaysOriginal) else { return UIImage() }
    // 分段控件朗读的是图片自己的名称。
    image.accessibilityLabel = title
    cache[key] = image
    return image
  }
}
