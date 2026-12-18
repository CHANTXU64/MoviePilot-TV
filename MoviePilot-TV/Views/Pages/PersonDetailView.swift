import Kingfisher
import SwiftUI

struct PersonDetailView: View {
  @StateObject private var viewModel: PersonDetailViewModel
  @ObservedObject private var apiService: APIService
  @ObservedObject var imageLifecycle: PageImageLifecycle

  init(apiService: APIService, person: Person, imageLifecycle: PageImageLifecycle) {
    self.apiService = apiService
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    _viewModel = StateObject(
      wrappedValue: PersonDetailViewModel(person: person, apiService: apiService))
    self.imageLifecycle = imageLifecycle
  }

  @State private var showFullBio = false
  @State private var isImageFailed: Bool = false
  @State private var subscriptionHandler: SubscriptionHandler
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler

  @FocusState private var focusedElement: FocusField?
  enum FocusField: Hashable {
    case biography
  }

  var body: some View {
    MediaGridView(
      imageLifecycle: imageLifecycle,
      listIdentity: viewModel.paginator.listIdentity,
      items: viewModel.paginator.items,
      isLoading: viewModel.isLoadingDetails || viewModel.paginator.isFirstLoading,
      isLoadingMore: viewModel.paginator.isLoadingMore,
      hasError: viewModel.paginator.hasError,
      failureReason: viewModel.paginator.loadFailureReason,
      onRetry: { viewModel.paginator.startRefresh() },
      onLoadMore: { currentItem in
        viewModel.paginator.startLoadMoreOrRetryAfterError(currentItem)
      },
      header: {
        VStack(alignment: .leading, spacing: 40) {
          let person = viewModel.person
          // 头部区域
          HStack(alignment: .top, spacing: 40) {
            // 个人照片 - 不可交互，无焦点效果
            let imageUrl = person.imageURLs(using: apiService).profile
            ZStack {
              // 背景 / 占位符
              Rectangle()
                .fill(Color(white: 0.12))
                .overlay(
                  Image(systemName: AppSymbol.person)
                    .font(.title)
                    .foregroundColor(.gray)
                )

              PageManagedImage(
                url: imageUrl,
                processor: ResizingImageProcessor(
                  referenceSize: CGSize(width: 400, height: 600),
                  mode: .aspectFill
                ),
                isEnabled: !isImageFailed,
                role: .activePage,
                participatesInPageLifecycle: true,
                skipsMemoryCache: true,
                fadeDuration: 0,
                onFailure: {
                  isImageFailed = true
                }
              )
            }
            .onChange(of: imageUrl) { _, _ in
              isImageFailed = false
            }
            .frame(width: 400, height: 600)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .shadow(radius: 10)

            VStack(alignment: .leading, spacing: 20) {
              Text(person.name ?? "未知")
                .font(.title2.bold())

              if let originalName = person.original_name, originalName != person.name {
                Text(originalName)
                  .font(.headline)
                  .foregroundColor(.secondary)
                  .padding(.top, -10)
              }

              VStack(alignment: .leading, spacing: 10) {
                if let birthday = person.birthday {
                  InfoRow(label: "生日", value: birthday)
                }
                if let place = person.place_of_birth {
                  InfoRow(label: "出生地", value: place)
                }
              }

              if viewModel.isLoadingDetails {
                // 加载期间保持布局稳定的可聚焦占位符
                Button(action: {}) {
                  ProgressView()
                    .frame(maxWidth: 1100, minHeight: 150)
                    .padding()
                }
                .buttonStyle(TextCardButtonStyle())
                .focused($focusedElement, equals: .biography)
                .accessibilityLabel("正在加载个人简介")
              } else if let biography = person.biography, !biography.isEmpty {
                Button(action: {
                  showFullBio = true
                }) {
                  VStack(alignment: .leading, spacing: 8) {
                    Text("个人简介")
                      .font(.callout.bold())

                    Text(Self.biographyText(biography, source: person.source))
                      .font(.caption)
                      .multilineTextAlignment(.leading)
                  }
                  .frame(maxWidth: 1100, alignment: .leading)
                  .padding()
                }
                .buttonStyle(TextCardButtonStyle())
                .focused($focusedElement, equals: .biography)
              } else {
                // 无简介时的可聚焦占位符 — 确保头部有焦点目标
                Button(action: {}) {
                  Text("暂无简介")
                    .font(.callout.bold())
                    .foregroundColor(.secondary)
                    .frame(maxWidth: 1100, alignment: .leading)
                    .padding()
                }
                .buttonStyle(TextCardButtonStyle())
                .focused($focusedElement, equals: .biography)
              }
              Spacer(minLength: 0)
            }
            .frame(height: 600)
            Spacer()
          }
          .focusSection()

          // 作品区域标题
          VStack(alignment: .leading, spacing: 20) {
            Text("参演作品")
              .font(.callout)
              .bold()
              .foregroundStyle(.secondary)
              .padding(.leading, 8)
          }
          .padding(.bottom, -16)
        }
      },
      contextMenu: { item in
        MediaContextMenuItems(
          item: item,
          subscriptionHandler: subscriptionHandler
        )
      }
    )
    .task {
      await viewModel.loadInitialData()
    }
    .onAppear { viewModel.setPageActive(true) }
    .onDisappear { viewModel.setPageActive(false) }
    .defaultFocus($focusedElement, .biography)
    .sheet(isPresented: $showFullBio) {
      let person = viewModel.person
      if let biography = person.biography {
        ReadingSheet(
          title: person.name ?? "个人简介",
          blocks: ReadingSheetLayout.paragraphs(
            Self.biographyText(biography, source: person.source)
          ).map { ReadingBlock($0) }
        )
      }
    }
    .onReceive(apiService.navigationResets) { _ in
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler(apiService: apiService)
      showFullBio = false
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
  }

  static func biographyText(_ biography: String, source: String?) -> AttributedString {
    guard source == "anilist",
      let attributed = try? AttributedString(
        markdown: biography,
        options: .init(interpretedSyntax: .full)
      )
    else {
      return AttributedString(biography)
    }
    return attributed
  }
}

struct InfoRow: View {
  let label: String
  let value: String

  var body: some View {
    HStack(alignment: .top) {
      Text("\(label):")
        .foregroundColor(.secondary)
        .frame(width: 140, alignment: .leading)
      Text(value)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .lineLimit(1)
  }
}
