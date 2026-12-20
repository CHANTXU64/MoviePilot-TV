import Kingfisher
import SwiftUI

struct CollectionDetailView: View {
  @ObservedObject private var apiService: APIService
  let title: String
  let collectionId: Int
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let allowsRequests: Bool
  let previewPosterURL: URL?
  let onInitialContentReady: () -> Void

  @StateObject private var viewModel: CollectionDetailViewModel
  @State private var subscriptionHandler: SubscriptionHandler
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler

  init(
    apiService: APIService,
    title: String, collectionId: Int, imageLifecycle: PageImageLifecycle,
    suggestionName: SuggestionName? = nil,
    allowsRequests: Bool = true, previewPosterURL: URL? = nil,
    preparedItems: [MediaInfo]? = nil,
    onInitialContentReady: @escaping () -> Void = {}
  ) {
    self.apiService = apiService
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    self.title = title
    self.collectionId = collectionId
    self.imageLifecycle = imageLifecycle
    self.allowsRequests = allowsRequests
    self.previewPosterURL = previewPosterURL
    self.onInitialContentReady = onInitialContentReady
    self._viewModel = StateObject(
      wrappedValue: CollectionDetailViewModel(
        collectionId: collectionId, title: title, apiService: apiService,
        suggestionName: suggestionName, preparedItems: preparedItems
      ))
  }

  var body: some View {
    MediaGridView(
      imageLifecycle: imageLifecycle,
      listIdentity: viewModel.paginator.listIdentity,
      items: viewModel.paginator.items,
      isLoading: viewModel.paginator.isFirstLoading,
      isLoadingMore: viewModel.paginator.isLoadingMore,
      hasError: viewModel.paginator.hasError,
      failureReason: viewModel.paginator.loadFailureReason,
      onRetry: {
        guard allowsRequests else { return }
        viewModel.paginator.startRefresh()
      },
      onLoadMore: { currentItem in
        guard allowsRequests else { return }
        viewModel.paginator.startLoadMoreOrRetryAfterError(currentItem)
      },
      loadsImages: allowsRequests,
      header: {
        HStack(spacing: 32) {
          if let previewPosterURL {
            PageManagedImage(
              url: previewPosterURL,
              processor: DownsamplingImageProcessor(size: CGSize(width: 120, height: 180)),
              isEnabled: true,
              participatesInPageLifecycle: true,
              skipsMemoryCache: true,
              loadsDiskFileSynchronously: true
            )
              .frame(width: 120, height: 180)
          }
          Text(title)
            .font(.title2.bold())
            .foregroundColor(.secondary)
        }
      },
      contextMenu: { item in
        MediaContextMenuItems(
          item: item,
          subscriptionHandler: subscriptionHandler
        )
      }
    )
    .onReceive(apiService.navigationResets) { _ in
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler(apiService: apiService)
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
    .disabled(!allowsRequests)
    .task(id: allowsRequests) {
      guard allowsRequests else { return }
      await viewModel.loadInitialData()
      guard !Task.isCancelled else { return }
      onInitialContentReady()
    }
    .onAppear { viewModel.setPageActive(true) }
    .onDisappear { viewModel.setPageActive(false) }
  }
}
