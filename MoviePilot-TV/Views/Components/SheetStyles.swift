import SwiftUI

enum SheetStyleFix {
  static var shouldApply: Bool {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    // 有Bug的版本：26.0 到 26.3
    return version.majorVersion == 26 && version.minorVersion <= 3
  }
}

struct SheetActionButton: View {
  let title: String
  /// 主操作的图标（如下载），只在非加载状态显示。
  var systemImage: String? = nil
  let loadingTitle: String
  let isLoading: Bool
  /// 结果还没读到，先占住位置：显示最终的文字，不转圈，变暗并忽略点击。仍可聚焦，读到后焦点不跳。
  var isWaiting = false
  var isDisabled = false
  /// 面板只能关掉时（登录失效、需要重新打开）传 true：按钮显示「关闭」、始终可用，按下关闭所在的 Sheet。
  /// 这时面板里的设置往往都被禁用，主按钮不能再禁用，否则 tvOS 上没有任何能聚焦的东西。
  var closesSheet = false
  /// 需要默认聚焦或由外部控制焦点时传入。
  var focus: FocusState<Bool>.Binding? = nil
  let action: () -> Void

  @Environment(\.dismiss) private var dismiss
  @FocusState private var ownFocus: Bool

  var body: some View {
    // 换成「关闭」时仍是同一个按钮，焦点不跳。
    let icon = closesSheet ? nil : systemImage
    let showsSpinner = isLoading && !closesSheet
    Button(action: {
      if closesSheet {
        dismiss()
        return
      }
      // 加载中保持按钮可聚焦：tvOS 上聚焦元素一旦被 disabled，
      // 焦点引擎会把焦点移走，ScrollView 随即滚回顶部（“保存后自动上滑”）。
      // 这里只忽略点击，不让焦点状态发生变化。
      guard !isLoading, !isWaiting else { return }
      action()
    }) {
      HStack(spacing: 8) {
        if showsSpinner || icon != nil {
          // 图标位尺寸始终由同字号图标决定，转圈叠在图标位上，加载前后按钮高度不变。
          LoadingIcon(systemImage: icon ?? AppSymbol.unselected, isLoading: showsSpinner)
        }
        Text(closesSheet ? "关闭" : showsSpinner ? loadingTitle : title)
      }
      .frame(maxWidth: .infinity)
    }
    .opacity(isWaiting && !closesSheet ? 0.5 : 1)
    .disabled(isDisabled && !closesSheet)
    .focused(focus ?? $ownFocus)
  }
}

// 复用用户的按钮样式
struct SheetButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    CapsuleFocusBody(configuration: configuration)
  }

  private struct CapsuleFocusBody: View {
    let configuration: Configuration
    @Environment(\.isFocused) var isFocused

    var body: some View {
      configuration.label
        .foregroundStyle(isFocused ? .black : .white)
        .padding()
        .background(
          Capsule()
            .fill(isFocused ? Color.white : Color.white.opacity(0.2))
            .shadow(
              color: isFocused
                ? (configuration.isPressed ? .clear : Color.black.opacity(0.25)) : .clear,
              radius: 10, x: 0, y: 5)
        )
        .scaleEffect(isFocused ? (configuration.isPressed ? 1.0 : 1.01) : 1.0)
        .animation(.easeOut(duration: 0.2), value: isFocused)
        .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
  }
}

// 复用用户的开关样式
struct SheetToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Button {
      configuration.isOn.toggle()
    } label: {
      HStack {
        configuration.label
        Spacer()
        Image(systemName: configuration.isOn ? AppSymbol.selected : AppSymbol.unselected)
      }
      .padding(.horizontal)
    }
    .buttonStyle(SheetToggleButtonStyle(isOn: configuration.isOn))
  }

  // 开关的内部按钮样式
  private struct SheetToggleButtonStyle: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
      SheetToggleButtonBody(configuration: configuration, isOn: isOn)
    }

    private struct SheetToggleButtonBody: View {
      let configuration: Configuration
      let isOn: Bool
      @Environment(\.isFocused) var isFocused

      var body: some View {
        configuration.label
          .foregroundStyle(isFocused ? .black : .white)
          .tint(isOn ? .green : (isFocused ? .black.opacity(0.6) : .white.opacity(0.6)))
          .padding()
          .background(
            Capsule()
              .fill(isFocused ? Color.white : Color.white.opacity(0.2))
              .shadow(
                color: isFocused
                  ? (configuration.isPressed ? .clear : Color.black.opacity(0.25)) : .clear,
                radius: 10, x: 0, y: 5)
          )
          .scaleEffect(isFocused ? (configuration.isPressed ? 1.0 : 1.01) : 1.0)
          .animation(.easeOut(duration: 0.2), value: isFocused)
          .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
      }
    }
  }
}

// 用于对容器视图条件性应用样式的修饰器
struct SheetContainerStyleModifier: ViewModifier {
  func body(content: Content) -> some View {
    if SheetStyleFix.shouldApply {
      content
        .buttonStyle(SheetButtonStyle())
        .toggleStyle(SheetToggleStyle())
    } else {
      content
    }
  }
}

/// 有滚动区的 Sheet 共用的尺寸。上下边距都放在滚动内容里，滚动区铺到面板上下边，内容在面板边缘被截断。
enum SheetPanelMetrics {
  /// tvOS 在 Sheet 内容上下各补的高度。内容按固定高度排时，滚动区永远差这一条贴不到面板边。
  static let systemMargin: CGFloat = 10
  /// 其他面板的内容边距是 52，外面还有系统补的一条；滚动区铺满面板后要自己算上，看起来才一样宽。
  static let verticalPadding: CGFloat = 52 + systemMargin
}

extension View {
  /// 固定尺寸的 Sheet。`height` 只用来定面板大小，内容撑满系统实际给的高度，包括补的那一条。
  func sheetPanelFrame(width: CGFloat, height: CGFloat) -> some View {
    frame(width: width, alignment: .topLeading)
      .frame(idealHeight: height, maxHeight: .infinity, alignment: .topLeading)
  }

  /// 高度跟着内容走的 Sheet，内容太高时由里面的滚动区滚动。
  /// 大小由内容决定，不能像固定尺寸那样再撑开，所以反过来少报系统会补的那一条，滚动区正好铺到面板上下边。
  func sheetPanelHugsHeight() -> some View {
    frame(maxHeight: ReadingSheetLayout.sheetHeight + SheetPanelMetrics.systemMargin * 2)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.vertical, -SheetPanelMetrics.systemMargin)
  }

  /// 将按钮样式应用于容器（如 Form、VStack 等）
  func applySheetStyles() -> some View {
    self.modifier(SheetContainerStyleModifier())
  }
}
