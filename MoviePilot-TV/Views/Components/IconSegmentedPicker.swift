import SwiftUI
import UIKit

/// 每格都是「图标＋文字」的系统分段控件。
///
/// 系统分段一格只能放文字或图片：`Label` 只显示文字，前后加空格又会撑歪。所以把图标、文字和两边的留白
/// 画成一张图放进去，焦点、切换和底色都还是系统的。
struct IconSegmentedPicker<Value: Hashable>: View {
  struct Option: Identifiable, Equatable {
    let value: Value
    let title: String
    let symbol: String

    var id: Value { value }
  }

  let title: String
  let options: [Option]
  @Binding var selection: Value

  var body: some View {
    IconSegmentedControl(
      items: options.map { .init(title: $0.title, symbol: $0.symbol) },
      selectedIndex: options.firstIndex { $0.value == selection },
      onSelect: { selection = options[$0].value }
    )
    .fixedSize()
    .accessibilityElement(children: .contain)
    .accessibilityLabel(title)
  }
}

private struct IconSegmentedControl: UIViewRepresentable {
  struct Item: Hashable {
    let title: String
    let symbol: String
  }

  let items: [Item]
  let selectedIndex: Int?
  let onSelect: (Int) -> Void

  func makeUIView(context _: UIViewRepresentableContext<IconSegmentedControl>) -> TintedSegmentedControl { TintedSegmentedControl() }

  func updateUIView(_ control: TintedSegmentedControl, context: UIViewRepresentableContext<IconSegmentedControl>) {
    control.onSelect = onSelect
    control.show(
      items, scale: context.environment.displayScale, dynamicTypeSize: context.environment.dynamicTypeSize)
    let index = selectedIndex ?? UISegmentedControl.noSegment
    if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
    control.updateTints()
  }

  /// 系统会给分段里的文字换色，不给图片换。焦点一动就给那一格换字色，不能等选中变了再换图：
  /// 选中要晚约 0.3 秒，这段时间白底白字；换图又会让底色重新淡入一次。
  final class TintedSegmentedControl: UISegmentedControl {
    var onSelect: ((Int) -> Void)?
    private var items: [Item] = []
    private var renderedScale: CGFloat?
    private var renderedDynamicTypeSize: DynamicTypeSize?

    init() {
      super.init(frame: .zero)
      // 弹窗盖上来时系统会把着色变灰。
      tintAdjustmentMode = .normal
      addTarget(self, action: #selector(selectionChanged), for: .valueChanged)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit { NotificationCenter.default.removeObserver(self) }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self, name: UIFocusSystem.didUpdateNotification, object: nil)
      guard window != nil else { return }
      // `didUpdateFocus` 只在焦点进出整个控件时调用，格与格之间移动要靠这个通知。
      center.addObserver(
        self, selector: #selector(focusDidUpdate(_:)), name: UIFocusSystem.didUpdateNotification, object: nil)
      updateTints()
    }

    func show(_ newItems: [Item], scale: CGFloat, dynamicTypeSize: DynamicTypeSize) {
      func image(_ item: Item) -> UIImage {
        IconSegmentImage.image(title: item.title, symbol: item.symbol, scale: scale, dynamicTypeSize: dynamicTypeSize)
      }
      // 只增删变了的，焦点所在的那一格不动。
      for change in newItems.difference(from: items) {
        switch change {
        case .remove(let index, _, _): removeSegment(at: index, animated: false)
        case .insert(let index, let item, _): insertSegment(with: image(item), at: index, animated: false)
        }
      }
      items = newItems
      // 字号变了才整排重画，平时不换图。
      if renderedScale != nil, renderedScale != scale || renderedDynamicTypeSize != dynamicTypeSize {
        for (index, item) in items.enumerated() { setImage(image(item), forSegmentAt: index) }
      }
      renderedScale = scale
      renderedDynamicTypeSize = dynamicTypeSize
    }

    @objc private func selectionChanged() {
      updateTints()
      if items.indices.contains(selectedSegmentIndex) { onSelect?(selectedSegmentIndex) }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      updateTints()
    }

    @objc private func focusDidUpdate(_ notification: Notification) {
      if let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext {
        let affectsSelf =
          context.previouslyFocusedView?.isDescendant(of: self) == true
          || context.nextFocusedView?.isDescendant(of: self) == true
        guard affectsSelf else { return }
      }
      updateTints()
    }

    func updateTints() {
      let segments = focusableDescendants(of: self)
        .sorted { $0.convert($0.bounds, to: self).minX < $1.convert($1.bounds, to: self).minX }
      guard segments.count == numberOfSegments else { return }
      for (index, segment) in segments.enumerated() {
        let color = Self.color(isSelected: index == selectedSegmentIndex, isFocused: segment.isFocused)
        if segment.tintColor != color { segment.tintColor = color }
      }
    }

    private func focusableDescendants(of view: UIView) -> [UIView] {
      view.subviews.flatMap { $0.canBecomeFocused ? [$0] : focusableDescendants(of: $0) }
    }

    private static func color(isSelected: Bool, isFocused: Bool) -> UIColor {
      if isFocused { return .black }
      if isSelected { return .white }
      // tvOS 18 选中的一格没有底色，只靠其他格变暗来区分。
      if #available(tvOS 26, *) { return .white }
      return .white.withAlphaComponent(0.6)
    }
  }
}

@MainActor
private enum IconSegmentImage {
  private struct Key: Hashable {
    let title: String
    let symbol: String
    let scale: CGFloat
    let dynamicTypeSize: DynamicTypeSize
  }

  private static var cache: [Key: UIImage] = [:]

  static func image(title: String, symbol: String, scale: CGFloat, dynamicTypeSize: DynamicTypeSize) -> UIImage {
    let key = Key(title: title, symbol: symbol, scale: scale, dynamicTypeSize: dynamicTypeSize)
    if let image = cache[key] { return image }
    let label = HStack(spacing: 12) {
      Image(systemName: symbol)
      Text(title)
    }
    .font(.body.weight(.medium))
    .foregroundStyle(.white)
    .padding(.horizontal, 30)
    .environment(\.dynamicTypeSize, dynamicTypeSize)
    // 类型擦除的原因见 `AppBackground.renderedImage`。
    let renderer = ImageRenderer(content: AnyView(label))
    renderer.scale = scale
    guard let image = renderer.uiImage?.withRenderingMode(.alwaysTemplate) else { return UIImage() }
    // 分段控件朗读的是图片自己的名称。
    image.accessibilityLabel = title
    cache[key] = image
    return image
  }
}
