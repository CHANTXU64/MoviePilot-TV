import SwiftUI

struct EmptyDataView: View {
  let title: String
  let systemImage: String
  let description: String?
  let providesFocusFallback: Bool
  let actionTitle: String?
  let action: (() -> Void)?

  init(
    title: String = "暂无数据",
    systemImage: String = AppSymbol.empty,
    description: String? = nil,
    providesFocusFallback: Bool = true,
    actionTitle: String? = nil,
    action: (() -> Void)? = nil
  ) {
    self.title = title
    self.systemImage = systemImage
    self.description = description
    self.providesFocusFallback = providesFocusFallback
    self.actionTitle = actionTitle
    self.action = action
  }

  var body: some View {
    VStack(spacing: 40) {
      VStack(spacing: 20) {
        Image(systemName: systemImage)
          .font(.title)
          .foregroundColor(.secondary)

        Text(title)
          .font(.headline)
          .foregroundColor(.primary)

        if let description = description {
          Text(description)
            .font(.body)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
        }
      }

      if let actionTitle = actionTitle, let action = action {
        Button(action: action) {
          Text(actionTitle)
        }
        .claimsInitialFocus()
      } else if providesFocusFallback {
        // 页面没有其他操作时，给空态留一个焦点，避免跳到导航栏。
        Color.clear
          .frame(height: 1)
          .focusable()
          .claimsInitialFocus()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding()
  }
}

