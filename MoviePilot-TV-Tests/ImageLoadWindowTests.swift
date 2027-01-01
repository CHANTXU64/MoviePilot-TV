import Kingfisher
import SwiftUI
import UIKit
import XCTest

@testable import MoviePilot_TV

@MainActor
final class ImageLoadWindowTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  func testEpisodeWindowKeepsFourStillsEachSideUnlessFocusWindowIsOff() {
    func loaded(anchor: Int?, usesFocusWindow: Bool = true) -> Set<Int> {
      Set(
        (0..<30).filter {
          ImageLoadWindow.containsHorizontalItem(
            at: $0, itemCount: 30, anchorIndex: anchor, cardKind: .episode,
            usesFocusWindow: usesFocusWindow)
        }
      )
    }

    XCTAssertEqual(loaded(anchor: nil), Set(0...4))
    XCTAssertEqual(loaded(anchor: 10), Set(6...14))
    XCTAssertEqual(loaded(anchor: 29), Set(25...29))
    XCTAssertEqual(loaded(anchor: 10, usesFocusWindow: false), Set(0..<30))
    XCTAssertFalse(
      ImageLoadWindow.containsHorizontalItem(
        at: 30, itemCount: 30, anchorIndex: 10, cardKind: .episode, usesFocusWindow: false)
    )
  }

  func testMediaHorizontalWindowMovesInBothDirections() {
    let initial = Set(
      (0..<20).filter {
        ImageLoadWindow.containsHorizontalItem(
          at: $0, itemCount: 20, anchorIndex: 5, cardKind: .media, usesFocusWindow: true)
      }
    )
    let forward = Set(
      (0..<20).filter {
        ImageLoadWindow.containsHorizontalItem(
          at: $0, itemCount: 20, anchorIndex: 8, cardKind: .media, usesFocusWindow: true)
      }
    )
    let backward = Set(
      (0..<20).filter {
        ImageLoadWindow.containsHorizontalItem(
          at: $0, itemCount: 20, anchorIndex: 4, cardKind: .media, usesFocusWindow: true)
      }
    )

    XCTAssertEqual(initial, Set(0...11))
    XCTAssertEqual(forward.subtracting(initial), Set(12...14))
    XCTAssertEqual(initial.subtracting(forward), Set(0...1))
    XCTAssertEqual(backward, Set(0...10))
    XCTAssertEqual(forward.count, 13)
  }

  func testPersonHorizontalWindowKeepsSeventeenItems() {
    let loaded = Set(
      (0..<30).filter {
        ImageLoadWindow.containsHorizontalItem(
          at: $0, itemCount: 30, anchorIndex: 12, cardKind: .person, usesFocusWindow: true)
      }
    )

    XCTAssertEqual(loaded, Set(4...20))
    XCTAssertEqual(loaded.count, 17)
  }

  func testGridWindowKeepsWholeRowsAroundFocus() {
    let loaded = Set(
      (0..<60).filter {
        ImageLoadWindow.containsGridItem(
          at: $0,
          itemCount: 60,
          anchorIndex: 36,
          columnCount: 6
        )
      }
    )

    XCTAssertEqual(loaded, Set(0...11).union(24...53))
    XCTAssertEqual(loaded.count, 7 * 6)
  }

  func testGridWithoutFocusedCardLoadsAnchorRowAndTwoRowsAfterIt() {
    let loaded = Set(
      (0..<60).filter {
        ImageLoadWindow.containsGridItem(
          at: $0,
          itemCount: 60,
          anchorIndex: nil,
          columnCount: 6
        )
      }
    )

    XCTAssertEqual(loaded, Set(0..<18))
  }

  func testImageWindowsDoNotCompensatePastListBoundaries() {
    let media = Set(
      (0..<20).filter {
        ImageLoadWindow.containsHorizontalItem(
          at: $0, itemCount: 20, anchorIndex: 19, cardKind: .media, usesFocusWindow: true)
      }
    )
    let people = Set(
      (0..<30).filter {
        ImageLoadWindow.containsHorizontalItem(
          at: $0, itemCount: 30, anchorIndex: 29, cardKind: .person, usesFocusWindow: true)
      }
    )
    let grid = Set(
      (0..<60).filter {
        ImageLoadWindow.containsGridItem(
          at: $0, itemCount: 60, anchorIndex: 59, columnCount: 6)
      }
    )

    XCTAssertEqual(media, Set(13...19))
    XCTAssertEqual(people, Set(21...29))
    XCTAssertEqual(grid, Set(0...11).union(42...59))
  }

  func testNavigationLifecycleUsesOneReversibleStateMachine() async throws {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance(),
      removedLifecycleRetention: .milliseconds(1)
    )
    coordinator.setStackForeground(true)

    let first = coordinator.push(resourceRequest("A"))
    let firstLifecycle = coordinator.lifecycle(for: first)
    let second = coordinator.push(resourceRequest("B"))
    let secondLifecycle = coordinator.lifecycle(for: second)
    let third = coordinator.push(resourceRequest("C"))
    let thirdLifecycle = coordinator.lifecycle(for: third)

    XCTAssertEqual(coordinator.rootLifecycle.phase, .released)
    XCTAssertEqual(firstLifecycle.phase, .released)
    XCTAssertEqual(secondLifecycle.phase, .adjacent)
    XCTAssertEqual(thirdLifecycle.phase, .active)
    XCTAssertFalse(firstLifecycle.keepsContentImages)

    coordinator.path.removeLast()

    XCTAssertTrue(thirdLifecycle.isRemoved)
    XCTAssertTrue(thirdLifecycle.keepsContentImages, "出栈转场期间不应把 outgoing 页面改成空占位")
    XCTAssertEqual(firstLifecycle.phase, .adjacent)
    XCTAssertEqual(secondLifecycle.phase, .active)
    XCTAssertTrue(firstLifecycle.keepsContentImages)

    await waitUntil("removed route lifecycle to release") {
      thirdLifecycle.phase == .released
    }
    XCTAssertEqual(thirdLifecycle.phase, .released)
    XCTAssertFalse(thirdLifecycle.keepsContentImages)
  }

  func testLifecycleSynchronouslyReleasesAndRewarmsRegisteredContentResources() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )
    coordinator.setStackForeground(true)

    let first = coordinator.push(resourceRequest("A"))
    let firstLifecycle = coordinator.lifecycle(for: first)
    let resource = ImageResourceProbe(role: .content)
    let activePageResource = ImageResourceProbe(role: .activePage)
    firstLifecycle.register(resource)
    firstLifecycle.register(activePageResource)

    _ = coordinator.push(resourceRequest("B"))
    XCTAssertTrue(resource.isLoaded)
    XCTAssertFalse(activePageResource.isLoaded, "相邻页只能预热内容窗口，不能恢复 active-only 图片")

    _ = coordinator.push(resourceRequest("C"))
    XCTAssertFalse(resource.isLoaded)
    XCTAssertEqual(firstLifecycle.loadedImageResourceCount, 0)

    coordinator.path.removeLast()
    XCTAssertTrue(resource.isLoaded, "C→B 后 A 进入 adjacent，内容图片应立即重新解码预热")
    XCTAssertFalse(activePageResource.isLoaded)
    XCTAssertEqual(firstLifecycle.loadedImageResourceCount, 1)
  }

  func testManagedImageSurfaceClearsUIImageAndLayerWhenPermissionIsRevoked() {
    let imageView = PageManagedImageView(apiService: fixtureClient)
    let demandLease = PageImageDemandLease()
    let slot = PageImageSlot(
      key: "surface-test",
      url: URL(string: "https://example.com/poster.jpg")!,
      processor: DownsamplingImageProcessor(size: CGSize(width: 100, height: 150)),
      role: .content,
      skipsMemoryCache: true,
      loadsDiskFileSynchronously: false,
      fadeDuration: 0,
      performsImageRetrieval: false,
      apiService: fixtureClient
    )
    demandLease.bind(to: slot, isEnabled: false)
    slot.attach(imageView, demandID: demandLease.id)
    imageView.image = UIImage(systemName: "film")
    imageView.layer.contents = imageView.image?.cgImage
    imageView.layer.add(CABasicAnimation(keyPath: "opacity"), forKey: "fade")

    XCTAssertNotNil(imageView.image)
    slot.setPageImageAllowed(false)

    XCTAssertNil(imageView.image)
    XCTAssertNil(imageView.layer.contents)
    XCTAssertNil(imageView.layer.animationKeys())
    slot.detach(imageView)
    demandLease.cancel()
  }

  func testLogicalDemandSurvivesSurfaceDismantleUntilTheViewLeaseEnds() {
    let lifecycle = PageImageLifecycle(phase: .released)
    let slot = lifecycle.retainedImageResource(for: "lease") {
      PageImageSlot(
        key: "lease",
        url: URL(string: "https://example.invalid/lease.jpg")!,
        processor: DownsamplingImageProcessor(size: CGSize(width: 100, height: 150)),
        role: .content,
        skipsMemoryCache: true,
        loadsDiskFileSynchronously: false,
        fadeDuration: 0,
        performsImageRetrieval: false,
        lifecycle: lifecycle,
        apiService: fixtureClient
      )
    }
    let demandLease = PageImageDemandLease()
    let imageView = PageManagedImageView(apiService: fixtureClient)

    demandLease.bind(to: slot, isEnabled: true)
    slot.attach(imageView, demandID: demandLease.id)
    slot.detach(imageView)

    XCTAssertEqual(lifecycle.retainedImageResourceCount, 1)
    demandLease.cancel()
    XCTAssertEqual(lifecycle.retainedImageResourceCount, 0)
  }

  func testLogicalNodeRemovalDiscardsManifestEvenWhilePageIsHidden() {
    let lifecycle = PageImageLifecycle(phase: .adjacent)
    let slot = makeSlot(key: "hidden-node", lifecycle: lifecycle)
    var demandLease: PageImageDemandLease? = PageImageDemandLease()

    demandLease?.bind(to: slot, isEnabled: true)
    demandLease = nil

    XCTAssertEqual(
      lifecycle.retainedImageResourceCount,
      0,
      "隐藏页删除的数据项不能变成永久 orphan manifest"
    )
    XCTAssertEqual(slot.retrievalStartCount, 0)
  }

  func testMovingLogicalDemandToANewURLDiscardsTheOldManifestSlot() {
    let lifecycle = PageImageLifecycle(phase: .released)
    let oldSlot = makeSlot(key: "old", lifecycle: lifecycle)
    let newSlot = makeSlot(key: "new", lifecycle: lifecycle)
    let demandLease = PageImageDemandLease()

    demandLease.bind(to: oldSlot, isEnabled: true)
    XCTAssertEqual(lifecycle.retainedImageResourceCount, 2)

    demandLease.bind(to: newSlot, isEnabled: true)
    XCTAssertEqual(lifecycle.retainedImageResourceCount, 1)

    demandLease.cancel()
    XCTAssertEqual(lifecycle.retainedImageResourceCount, 0)
  }

  func testSharedSlotOnlyClearsTheSurfaceWhoseDemandWasDisabled() {
    let slot = PageImageSlot(
      key: "shared",
      url: URL(string: "https://example.invalid/shared.jpg")!,
      processor: DownsamplingImageProcessor(size: CGSize(width: 100, height: 150)),
      role: .content,
      skipsMemoryCache: true,
      loadsDiskFileSynchronously: false,
      fadeDuration: 0,
      performsImageRetrieval: false,
      apiService: fixtureClient
    )
    let firstLease = PageImageDemandLease()
    let secondLease = PageImageDemandLease()
    let firstSurface = PageManagedImageView(apiService: fixtureClient)
    let secondSurface = PageManagedImageView(apiService: fixtureClient)
    let placeholder = UIImage(systemName: "film")

    firstLease.bind(to: slot, isEnabled: true)
    secondLease.bind(to: slot, isEnabled: true)
    slot.attach(firstSurface, demandID: firstLease.id)
    slot.attach(secondSurface, demandID: secondLease.id)
    firstSurface.image = placeholder
    secondSurface.image = placeholder

    secondLease.bind(to: slot, isEnabled: false)

    XCTAssertNotNil(firstSurface.image)
    XCTAssertNil(secondSurface.image)

    slot.detach(firstSurface)
    slot.detach(secondSurface)
    firstLease.cancel()
    secondLease.cancel()
  }

  func testCardInstallsMemoryHitBeforeConfigureReturnsAndDefersCallbacks() async throws {
    let url = try XCTUnwrap(URL(string: "https://example.invalid/\(UUID()).jpg"))
    let processor = MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
    let key = fixtureClient.imageSource(for: url).cacheKey
    let cache = KingfisherManager.shared.cache
    let image = try XCTUnwrap(UIImage(systemName: "film"))
    try await cache.store(image, forKey: key, processorIdentifier: processor.identifier, toDisk: false)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false) }
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demand = PageImageDemandLease()
    var successes = 0
    func configure(_ enabled: Bool) {
      surface.configure(
        url: url, processor: processor, isEnabled: enabled, role: .content,
        participatesInPageLifecycle: true, skipsMemoryCache: true, loadsDiskFileSynchronously: false,
        fadeDuration: 0.25, onSuccess: { successes += 1 }, onFailure: { XCTFail("缓存读取失败") },
        lifecycle: nil, gridImageDemandContext: nil, demandLease: demand)
    }
    configure(true)
    XCTAssertTrue(surface.image === image)
    XCTAssertEqual(surface.lastInstallFadeDuration, 0)
    configure(false)
    XCTAssertNil(surface.image)
    configure(true)
    XCTAssertTrue(surface.image === image)
    XCTAssertEqual(surface.lastInstallFadeDuration, 0)
    XCTAssertEqual(successes, 0)
    for _ in 0..<50 where successes == 0 { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(successes, 1, "只通知仍在显示的那次请求")
    surface.detach()
    demand.cancel()
  }

  func testCardInstallsDiskHitWithoutFadeAndDoesNotRetainTransientImage() async throws {
    let url = try XCTUnwrap(URL(string: "https://example.invalid/\(UUID()).jpg"))
    let processor = DownsamplingImageProcessor(size: EpisodeCardLayout.stillSize)
    let key = fixtureClient.imageSource(for: url).cacheKey
    let cache = KingfisherManager.shared.cache
    let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 36)).image { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
    }
    try await cache.store(image, forKey: key, processorIdentifier: processor.identifier)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor.identifier) }
    try await cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false)
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demand = PageImageDemandLease()
    let installed = expectation(description: "从磁盘恢复剧照")
    surface.configure(
      url: url, processor: processor, isEnabled: true, role: .content,
      participatesInPageLifecycle: true, skipsMemoryCache: true, loadsDiskFileSynchronously: false,
      fadeDuration: 0.25, onSuccess: { installed.fulfill() }, onFailure: { XCTFail("缓存读取失败") },
      lifecycle: nil, gridImageDemandContext: nil, demandLease: demand)
    XCTAssertNil(surface.image, "不能在主线程同步读盘")
    await fulfillment(of: [installed], timeout: 3)
    XCTAssertNotNil(surface.image)
    XCTAssertEqual(surface.lastInstallFadeDuration, 0)
    XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor.identifier), .disk)
    surface.detach()
    demand.cancel()
  }

  func testSharedSlotRestoresDecodedImageWhenDisabledDemandIsReenabled() throws {
    let slot = PageImageSlot(
      key: "shared-restore",
      url: URL(string: "https://example.invalid/shared-restore.jpg")!,
      processor: DownsamplingImageProcessor(size: CGSize(width: 100, height: 150)),
      role: .content,
      skipsMemoryCache: true,
      loadsDiskFileSynchronously: false,
      fadeDuration: 0.25,
      performsImageRetrieval: false,
      apiService: fixtureClient
    )
    let firstLease = PageImageDemandLease()
    let secondLease = PageImageDemandLease()
    let firstSurface = PageManagedImageView(apiService: fixtureClient)
    let secondSurface = PageManagedImageView(apiService: fixtureClient)
    let decodedImage = try XCTUnwrap(UIImage(systemName: "film.fill"))

    firstLease.bind(to: slot, isEnabled: true)
    secondLease.bind(to: slot, isEnabled: true)
    slot.attach(firstSurface, demandID: firstLease.id)
    slot.attach(secondSurface, demandID: secondLease.id)
    slot.acceptRetrievedImage(decodedImage)

    XCTAssertTrue(firstSurface.image === decodedImage)
    XCTAssertTrue(secondSurface.image === decodedImage)
    XCTAssertEqual(slot.retrievalStartCount, 1)

    firstLease.bind(to: slot, isEnabled: false)
    XCTAssertNil(firstSurface.image)
    XCTAssertTrue(secondSurface.image === decodedImage)

    firstLease.bind(to: slot, isEnabled: true)
    XCTAssertTrue(firstSurface.image === decodedImage)
    XCTAssertTrue(secondSurface.image === decodedImage)
    XCTAssertEqual(slot.retrievalStartCount, 1)

    slot.detach(firstSurface)
    slot.detach(secondSurface)
    firstLease.cancel()
    secondLease.cancel()
  }

  func testRepeatedEnabledUpdatesDoNotStartDuplicateRetrievals() {
    let slot = PageImageSlot(
      key: "single-retrieval",
      url: URL(string: "https://example.invalid/\(UUID().uuidString).jpg")!,
      processor: DownsamplingImageProcessor(size: CGSize(width: 100, height: 150)),
      role: .content,
      skipsMemoryCache: true,
      loadsDiskFileSynchronously: false,
      fadeDuration: 0,
      performsImageRetrieval: false,
      apiService: fixtureClient
    )
    let demandLease = PageImageDemandLease()

    demandLease.bind(to: slot, isEnabled: true)
    demandLease.bind(to: slot, isEnabled: true)
    demandLease.bind(to: slot, isEnabled: true)

    XCTAssertEqual(slot.retrievalStartCount, 1)
    slot.setPageImageAllowed(false)
    demandLease.cancel()
  }

  func testLifecycleRetainsImageManifestWithoutAUIViewOwner() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )
    coordinator.setStackForeground(true)
    let first = coordinator.push(resourceRequest("A"))
    let lifecycle = coordinator.lifecycle(for: first)

    var resource: ImageResourceProbe? = ImageResourceProbe(role: .content)
    weak var retainedResource = resource
    _ = lifecycle.retainedImageResource(for: "manifest") {
      resource!
    }
    resource = nil

    XCTAssertNotNil(retainedResource)
    _ = coordinator.push(resourceRequest("B"))
    XCTAssertTrue(retainedResource?.isLoaded == true)
    _ = coordinator.push(resourceRequest("C"))
    XCTAssertTrue(retainedResource?.isLoaded == false)

    coordinator.path.removeLast()
    XCTAssertTrue(
      retainedResource?.isLoaded == true,
      "即使 UIView 已销毁，C→B 后 lifecycle 仍应通过 manifest 恢复 A 的内容预热"
    )
  }

  func testBackgroundIsActiveOnlyAndTabsGateAllImages() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )
    coordinator.setStackForeground(true)
    let entry = coordinator.push(resourceRequest("detail"))
    let lifecycle = coordinator.lifecycle(for: entry)

    XCTAssertTrue(lifecycle.keepsActivePageImages)
    XCTAssertTrue(coordinator.rootLifecycle.keepsContentImages)
    XCTAssertFalse(coordinator.rootLifecycle.keepsActivePageImages)

    coordinator.setStackForeground(false)

    XCTAssertFalse(lifecycle.keepsActivePageImages)
    XCTAssertFalse(lifecycle.keepsContentImages)
    XCTAssertFalse(coordinator.rootLifecycle.keepsContentImages)
  }

  func testTabTransitionRetainsImagesButInvalidatesNavigationImmediately() async throws {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance(),
      tabTransitionImageRetention: .milliseconds(20)
    )
    coordinator.setStackForeground(true)
    let entry = coordinator.push(resourceRequest("detail"))
    let lifecycle = coordinator.lifecycle(for: entry)
    let source = coordinator.sourceToken()

    coordinator.setStackPresentation(isSelected: false, scenePhase: .active)

    XCTAssertTrue(lifecycle.keepsContentImages, "Tab 转场期间不能先把画面清空")
    XCTAssertTrue(
      TransferHistoryView.shouldMountRows(
        isSelected: false,
        isStackForeground: coordinator.rootLifecycle.isStackForeground
      ),
      "Tab 转场期间整理行 DOM 应复用同一 Stack 前台保留"
    )
    XCTAssertNil(
      coordinator.push(resourceRequest("late"), ifCurrent: source),
      "离开 Tab 后应立即拒绝迟到的异步导航"
    )

    await waitUntil("Tab transition image retention to expire") {
      !lifecycle.keepsContentImages
    }
    XCTAssertFalse(lifecycle.keepsContentImages)
    XCTAssertFalse(
      TransferHistoryView.shouldMountRows(
        isSelected: false,
        isStackForeground: coordinator.rootLifecycle.isStackForeground
      )
    )
  }

  func testSelectedStackRetainsImagesAcrossSceneBackgroundWithoutStayingForeground() async throws {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance(),
      tabTransitionImageRetention: .milliseconds(20)
    )
    coordinator.setStackForeground(true)
    let entry = coordinator.push(resourceRequest("detail"))
    let lifecycle = coordinator.lifecycle(for: entry)

    coordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    await settleAsyncWindow()
    XCTAssertTrue(coordinator.rootLifecycle.keepsContentImages)
    XCTAssertTrue(
      TransferHistoryView.shouldMountRows(
        isSelected: true,
        isStackForeground: coordinator.rootLifecycle.isStackForeground
      )
    )

    coordinator.setStackPresentation(isSelected: true, scenePhase: .inactive)
    XCTAssertFalse(coordinator.isStackInteractive)
    XCTAssertFalse(coordinator.rootLifecycle.isStackForeground)
    XCTAssertTrue(coordinator.rootLifecycle.retainsImagesForSceneReturn)
    XCTAssertTrue(coordinator.rootLifecycle.keepsContentImages)
    XCTAssertTrue(lifecycle.retainsImagesForSceneReturn)
    XCTAssertTrue(lifecycle.keepsActivePageImages)
    XCTAssertEqual(coordinator.rootLifecycle.stackReleaseEpoch, 0)
    XCTAssertEqual(lifecycle.stackReleaseEpoch, 0)
    XCTAssertFalse(
      TransferHistoryView.shouldMountRows(
        isSelected: false,
        isStackForeground: coordinator.rootLifecycle.isStackForeground
      ),
      "图片保留态不能伪装成 Stack 前台态"
    )

    coordinator.setStackPresentation(isSelected: true, scenePhase: .background)
    XCTAssertTrue(coordinator.rootLifecycle.keepsContentImages)
    XCTAssertTrue(lifecycle.keepsActivePageImages)

    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    XCTAssertTrue(coordinator.isStackInteractive)
    XCTAssertTrue(coordinator.rootLifecycle.isStackForeground)
    XCTAssertFalse(coordinator.rootLifecycle.retainsImagesForSceneReturn)
    XCTAssertTrue(lifecycle.keepsActivePageImages)
    XCTAssertEqual(lifecycle.stackReleaseEpoch, 0)
  }

  func testSelectedSceneBackgroundKeepsDecodedSurfaceForImmediateReturn() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )
    coordinator.setStackForeground(true)
    let slot = makeSlot(key: "scene-return", lifecycle: coordinator.rootLifecycle)
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demandLease = PageImageDemandLease()
    let decodedImage = UIImage()
    demandLease.bind(to: slot, isEnabled: true)
    slot.attach(surface, demandID: demandLease.id)
    slot.acceptRetrievedImage(decodedImage)

    XCTAssertTrue(surface.image === decodedImage)
    XCTAssertEqual(slot.retrievalStartCount, 1)

    coordinator.setStackPresentation(isSelected: true, scenePhase: .inactive)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .background)

    XCTAssertTrue(slot.hasLoadedPageImage)
    XCTAssertTrue(surface.image === decodedImage)
    XCTAssertEqual(slot.retrievalStartCount, 1)

    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)

    XCTAssertTrue(surface.image === decodedImage)
    XCTAssertEqual(slot.retrievalStartCount, 1, "返回前台不能重新读取或解码已保留图片")

    coordinator.setStackForeground(false)

    XCTAssertFalse(slot.hasLoadedPageImage)
    XCTAssertNil(surface.image)
    slot.detach(surface)
    demandLease.cancel()
  }

  func testUnselectedStackStillReleasesImmediatelyWhenSceneLeavesActive() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )
    coordinator.setStackForeground(true)
    let entry = coordinator.push(resourceRequest("detail"))
    let lifecycle = coordinator.lifecycle(for: entry)

    coordinator.setStackPresentation(isSelected: false, scenePhase: .inactive)

    XCTAssertFalse(coordinator.rootLifecycle.isStackForeground)
    XCTAssertFalse(coordinator.rootLifecycle.retainsImagesForSceneReturn)
    XCTAssertFalse(coordinator.rootLifecycle.keepsContentImages)
    XCTAssertFalse(lifecycle.keepsActivePageImages)
    XCTAssertEqual(coordinator.rootLifecycle.stackReleaseEpoch, 1)
    XCTAssertEqual(lifecycle.stackReleaseEpoch, 1)
  }

  func testInitiallyInactiveSelectedStackDoesNotEnableImageRetention() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )

    coordinator.setStackPresentation(isSelected: true, scenePhase: .background)

    XCTAssertFalse(coordinator.rootLifecycle.isStackForeground)
    XCTAssertFalse(coordinator.rootLifecycle.retainsImagesForSceneReturn)
    XCTAssertFalse(coordinator.rootLifecycle.keepsContentImages)
  }

  func testSharedPresentationReleaseSchedulerWaitsAndSupportsCancellation() async throws {
    let scheduler = PresentationReleaseScheduler()
    var releaseCount = 0

    scheduler.schedule(after: .milliseconds(20)) {
      releaseCount += 1
    }
    XCTAssertTrue(scheduler.isPending)
    XCTAssertEqual(releaseCount, 0)

    await waitUntil("shared presentation release to execute") {
      !scheduler.isPending && releaseCount == 1
    }
    XCTAssertFalse(scheduler.isPending)
    XCTAssertEqual(releaseCount, 1)

    scheduler.schedule(after: .milliseconds(20)) {
      releaseCount += 1
    }
    scheduler.cancel()
    await settleAsyncWindow()
    XCTAssertEqual(releaseCount, 1)
  }

  func testGridPreloadDebouncerCancelsOldGenerationWithoutCancellingNewSameItem() async throws {
    let oldIdentity = GridListIdentity.make()
    let newIdentity = oldIdentity.advanced()
    let media = MediaInfo(tmdb_id: 990_001, title: "同一媒体", type: "电影")
    let stackID = UUID()
    var preloadCount = 0
    let debouncer = GridPreloadDebouncer()

    debouncer.schedule(
      for: media,
      listIdentity: oldIdentity,
      stackID: stackID,
      apiService: fixtureClient,
      delayMs: 60
    ) { _, _, _ in preloadCount += 1 }
    debouncer.schedule(
      for: media,
      listIdentity: newIdentity,
      stackID: stackID,
      apiService: fixtureClient,
      delayMs: 20
    ) { _, _, _ in preloadCount += 1 }

    debouncer.cancelTasks(olderThan: newIdentity)
    debouncer.cancelTasks(olderThan: oldIdentity)
    debouncer.cancel(itemID: media.id, listIdentity: oldIdentity)
    await waitUntil("new grid preload generation to execute") {
      preloadCount == 1
    }
    await settleAsyncWindow(for: .milliseconds(100))

    XCTAssertEqual(preloadCount, 1)
  }

  func testGridPreloadDebouncerListAdvanceCancelsPendingTaskWithoutFocusLoss() async throws {
    let oldIdentity = GridListIdentity.make()
    let newIdentity = oldIdentity.advanced()
    let media = MediaInfo(tmdb_id: 990_002, title: "旧列表媒体", type: "电影")
    var preloadCount = 0
    let debouncer = GridPreloadDebouncer()

    debouncer.schedule(
      for: media,
      listIdentity: oldIdentity,
      stackID: UUID(),
      apiService: fixtureClient,
      delayMs: 20
    ) { _, _, _ in preloadCount += 1 }
    debouncer.cancelTasks(olderThan: newIdentity)
    await settleAsyncWindow()

    XCTAssertEqual(preloadCount, 0)
  }

  func testBackgroundingStackImmediatelyFinishesRetiringPage() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance(),
      removedLifecycleRetention: .seconds(10)
    )
    coordinator.setStackForeground(true)
    let entry = coordinator.push(resourceRequest("retiring"))
    let lifecycle = coordinator.lifecycle(for: entry)

    coordinator.path.removeLast()
    XCTAssertTrue(lifecycle.keepsContentImages)

    coordinator.setStackForeground(false)
    XCTAssertEqual(lifecycle.phase, .released)
    XCTAssertFalse(lifecycle.keepsContentImages)
  }

  func testPopShowsParentHeroPreviewBeforeOutgoingDetailBackdropIsReleased() async throws {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance(), removedLifecycleRetention: .milliseconds(40)
    )
    coordinator.setStackForeground(true)
    let parent = coordinator.lifecycle(for: coordinator.push(resourceRequest("parent")))
    let parentBackdrop = makeSlot(key: "parent", lifecycle: parent, role: .detailBackdrop)
    let parentSurface = PageManagedImageView(apiService: fixtureClient)
    let parentDemand = PageImageDemandLease()
    parentBackdrop.attach(parentSurface, demandID: parentDemand.id)
    parentDemand.bind(to: parentBackdrop, isEnabled: true)
    parent.setDetailBackdropVisible(true)
    let size = CGSize(width: 960, height: 540)
    let image = UIGraphicsImageRenderer(size: size).image { context in
      UIColor.blue.setFill()
      context.fill(CGRect(origin: .zero, size: size))
    }
    parentBackdrop.acceptRetrievedImage(image)
    XCTAssertTrue(parentSurface.image === image)

    let child = coordinator.lifecycle(for: coordinator.push(resourceRequest("child")))
    let preview = try XCTUnwrap(parentSurface.image)
    XCTAssertEqual(preview.cgImage?.width, 320)
    XCTAssertEqual(preview.cgImage?.height, 180)
    XCTAssertFalse(preview === image)
    XCTAssertFalse(parentBackdrop.hasLoadedPageImage)
    let childBackdrop = makeSlot(key: "child", lifecycle: child, role: .detailBackdrop)
    let childSurface = PageManagedImageView(apiService: fixtureClient)
    let childDemand = PageImageDemandLease()
    childBackdrop.attach(childSurface, demandID: childDemand.id)
    childDemand.bind(to: childBackdrop, isEnabled: true)
    child.setDetailBackdropVisible(true)
    let childImage = try XCTUnwrap(UIImage(systemName: "film"))
    childBackdrop.acceptRetrievedImage(childImage)

    coordinator.path.removeLast()
    XCTAssertTrue(parent.keepsActivePageImages)
    XCTAssertTrue(parentSurface.image === preview)
    XCTAssertEqual(parentBackdrop.retrievalStartCount, 1)
    XCTAssertTrue(childSurface.image === childImage)

    await waitUntil("returning backdrop to start after child cleanup") {
      parentBackdrop.retrievalStartCount == 2
    }
    XCTAssertNil(childSurface.image)
    XCTAssertNil(childSurface.layer.contents)
    XCTAssertFalse(childBackdrop.hasLoadedPageImage)
    XCTAssertTrue(parentSurface.image === preview)
    parentBackdrop.acceptRetrievedImage(image)
    XCTAssertTrue(parentSurface.image === image)
  }

  /// 内存优化关闭时，返回不等子页背景释放，父页背景马上开始加载。
  func testPopLoadsParentBackdropImmediatelyWhenNotWaitingForRemovedPage() throws {
    let originalPolicy = DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop
    DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop = false
    defer { DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop = originalPolicy }
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance(), removedLifecycleRetention: .seconds(60)
    )
    coordinator.setStackForeground(true)
    let parent = coordinator.lifecycle(for: coordinator.push(resourceRequest("parent")))
    let parentBackdrop = makeSlot(key: "parent", lifecycle: parent, role: .detailBackdrop)
    let parentSurface = PageManagedImageView(apiService: fixtureClient)
    let parentDemand = PageImageDemandLease()
    parentBackdrop.attach(parentSurface, demandID: parentDemand.id)
    parentDemand.bind(to: parentBackdrop, isEnabled: true)
    parent.setDetailBackdropVisible(true)
    let image = UIGraphicsImageRenderer(size: CGSize(width: 960, height: 540)).image { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
    }
    parentBackdrop.acceptRetrievedImage(image)

    let child = coordinator.lifecycle(for: coordinator.push(resourceRequest("child")))
    let preview = try XCTUnwrap(parentSurface.image)
    let childBackdrop = makeSlot(key: "child", lifecycle: child, role: .detailBackdrop)
    let childSurface = PageManagedImageView(apiService: fixtureClient)
    let childDemand = PageImageDemandLease()
    childBackdrop.attach(childSurface, demandID: childDemand.id)
    childDemand.bind(to: childBackdrop, isEnabled: true)
    child.setDetailBackdropVisible(true)
    let childImage = try XCTUnwrap(UIImage(systemName: "film"))
    childBackdrop.acceptRetrievedImage(childImage)

    coordinator.path.removeLast()
    // 子页背景仍留着供转场，父页不等它释放就开始加载。
    XCTAssertTrue(childSurface.image === childImage)
    XCTAssertEqual(parentBackdrop.retrievalStartCount, 2)
    XCTAssertTrue(parentSurface.image === preview)
    parentBackdrop.acceptRetrievedImage(image)
    XCTAssertTrue(parentSurface.image === image)
  }

  /// 第二页按 key 取当前背景的缩略图：换了背景（例如图片配置刷新后新 slot）且新图未到时，旧缩略图不能冒充。
  func testCurrentBackdropPreviewCarriesOwningSlotKey() throws {
    let coordinator = ImageNavigationCoordinator(apiService: .detailTestingInstance())
    coordinator.setStackForeground(true)
    let lifecycle = coordinator.lifecycle(for: coordinator.push(resourceRequest("detail")))
    lifecycle.setDetailBackdropVisible(true)
    let old = makeSlot(key: "old", lifecycle: lifecycle, role: .detailBackdrop)
    let oldSurface = PageManagedImageView(apiService: fixtureClient)
    let oldDemand = PageImageDemandLease()
    old.attach(oldSurface, demandID: oldDemand.id)
    oldDemand.bind(to: old, isEnabled: true)
    old.acceptRetrievedImage(try XCTUnwrap(UIImage(systemName: "film")))
    XCTAssertEqual(lifecycle.currentBackdropPreview?.key, "old")

    oldDemand.cancel()
    old.detach(oldSurface)
    let new = makeSlot(key: "new", lifecycle: lifecycle, role: .detailBackdrop)
    let newSurface = PageManagedImageView(apiService: fixtureClient)
    let newDemand = PageImageDemandLease()
    new.attach(newSurface, demandID: newDemand.id)
    newDemand.bind(to: new, isEnabled: true)
    XCTAssertNotEqual(lifecycle.currentBackdropPreview?.key, "new", "新背景还没解码时没有属于它的缩略图")

    new.acceptRetrievedImage(try XCTUnwrap(UIImage(systemName: "tv")))
    XCTAssertEqual(lifecycle.currentBackdropPreview?.key, "new")
    lifecycle.setDetailBackdropVisible(false)
    XCTAssertNil(lifecycle.currentBackdropPreview)
  }

  /// 同一张背景（key 不变）重新解码出不同内容时，缩略图跟着换；返回时仍从旧缩略图淡入新原图。
  func testSameSlotRedecodeRefreshesPreviewAfterCrossfadingFromTheOldOne() throws {
    let coordinator = ImageNavigationCoordinator(apiService: .detailTestingInstance())
    coordinator.setStackForeground(true)
    let parent = coordinator.lifecycle(for: coordinator.push(resourceRequest("parent")))
    parent.setDetailBackdropVisible(true)
    let backdrop = makeSlot(key: "backdrop", lifecycle: parent, role: .detailBackdrop)
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demand = PageImageDemandLease()
    backdrop.attach(surface, demandID: demand.id)
    demand.bind(to: backdrop, isEnabled: true)
    func solid(_ color: UIColor) -> UIImage {
      UIGraphicsImageRenderer(size: CGSize(width: 960, height: 540)).image { context in
        color.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
      }
    }
    backdrop.acceptRetrievedImage(solid(.blue))
    let oldPreview = try XCTUnwrap(parent.currentBackdropPreview?.image)

    // 进子页：父页原图释放，垫上旧缩略图。
    coordinator.push(resourceRequest("child"))
    XCTAssertTrue(surface.image === oldPreview)

    // 返回后同一个 slot 解码出内容不同的新图。
    coordinator.path.removeLast()
    let newImage = solid(.red)
    backdrop.acceptRetrievedImage(newImage)
    XCTAssertTrue(surface.image === newImage, "原图从旧缩略图淡入替换")
    let newPreview = try XCTUnwrap(parent.currentBackdropPreview)
    XCTAssertEqual(newPreview.key, "backdrop")
    XCTAssertFalse(newPreview.image === oldPreview, "同一个 key 也按新图重做缩略图")
    XCTAssertTrue(parent.backdropPreview(for: "backdrop") === newPreview.image)
  }

  func testHidingDetailBackdropClearsAttachedSurfaceAndRejectsLateImage() throws {
    let coordinator = ImageNavigationCoordinator(apiService: .detailTestingInstance())
    coordinator.setStackForeground(true)
    let lifecycle = coordinator.lifecycle(for: coordinator.push(resourceRequest("detail")))
    let request = MediaDetailBackgroundRequest(
      configuration: "current", backdropURL: URL(string: "https://example.invalid/detail.jpg"), posterURLs: [],
      allowsRequests: true, hasResolvedDetail: true, detailFailed: false)
    lifecycle.updateDetailBackground(request)
    let backdrop = makeSlot(key: "detail", lifecycle: lifecycle, role: .detailBackdrop)
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demand = PageImageDemandLease()
    backdrop.attach(surface, demandID: demand.id)
    demand.bind(to: backdrop, isEnabled: true)
    lifecycle.setDetailBackdropVisible(true)
    let image = try XCTUnwrap(UIImage(systemName: "film"))
    backdrop.acceptRetrievedImage(image)
    XCTAssertNotNil(lifecycle.backdropPreview(for: "detail"))
    // 单独一个 detailBackdrop slot 解码成功不算首屏大图已显示（Top Shelf 缓存层也是这个 role），
    // 要由首屏大图视图的 onSuccess 通知；这里直接调用它代替视图回调。
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .initial)
    lifecycle.detailBackdropDidDisplay(for: request.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)
    surface.layer.contents = image.cgImage
    XCTAssertTrue(surface.image === image)

    lifecycle.setDetailBackdropVisible(false)
    backdrop.acceptRetrievedImage(image)
    XCTAssertTrue(lifecycle.keepsActivePageImages)
    XCTAssertNil(surface.image)
    XCTAssertNil(surface.layer.contents)
    XCTAssertFalse(backdrop.hasLoadedPageImage)
    XCTAssertNil(lifecycle.backdropPreview(for: "detail"), "翻回 Hero 时直接等原图")
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)

    let refreshedRequest = MediaDetailBackgroundRequest(
      configuration: "refreshed", backdropURL: request.backdrop.url, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: true, detailFailed: false)
    lifecycle.updateDetailBackground(refreshedRequest)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring, "第二页换图时继续等新大图")

    lifecycle.setDetailBackdropVisible(true)
    XCTAssertEqual(backdrop.retrievalStartCount, 2)
    XCTAssertNil(surface.image)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    backdrop.acceptRetrievedImage(image)
    XCTAssertTrue(surface.image === image)
    lifecycle.detailBackdropDidFail(for: request.backdrop)
    lifecycle.detailBackdropDidDisplay(for: request.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    lifecycle.detailBackdropDidDisplay(for: refreshedRequest.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)
    XCTAssertNotNil(lifecycle.backdropPreview(for: "detail"))
  }

  func testRestoringDetailBackdropInstallsWithoutInnerCrossfade() throws {
    let coordinator = ImageNavigationCoordinator(apiService: .detailTestingInstance())
    coordinator.setStackForeground(true)
    let lifecycle = coordinator.lifecycle(for: coordinator.push(resourceRequest("detail")))
    let request = MediaDetailBackgroundRequest(
      configuration: "current", backdropURL: URL(string: "https://example.invalid/restore.jpg"), posterURLs: [],
      allowsRequests: true, hasResolvedDetail: true, detailFailed: false)
    lifecycle.updateDetailBackground(request)
    let backdrop = makeSlot(
      key: "restore", lifecycle: lifecycle, role: .detailBackdrop,
      fadeDuration: DetailPageBackground.heroBackdropFadeDuration)
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demand = PageImageDemandLease()
    backdrop.attach(surface, demandID: demand.id)
    demand.bind(to: backdrop, isEnabled: true)
    lifecycle.setDetailBackdropVisible(true)
    let image = try XCTUnwrap(UIImage(systemName: "film"))

    backdrop.acceptRetrievedImage(image)
    XCTAssertEqual(surface.lastInstallFadeDuration, DetailPageBackground.heroBackdropFadeDuration, "首次加载从占位淡入")
    lifecycle.detailBackdropDidDisplay(for: request.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)

    lifecycle.setDetailBackdropVisible(false)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    XCTAssertNil(surface.lastInstallFadeDuration)

    lifecycle.setDetailBackdropVisible(true)
    backdrop.acceptRetrievedImage(image)
    XCTAssertEqual(surface.lastInstallFadeDuration, 0, "从第二页恢复时直接铺满大图，由外层整体淡入，不透出底层占位")
  }

  func testChangingCardFallbackDoesNotClearOrReinstallBackdropPreview() throws {
    let coordinator = ImageNavigationCoordinator(apiService: .detailTestingInstance())
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let lifecycle = coordinator.lifecycle(for: coordinator.push(resourceRequest("detail")))
    lifecycle.setDetailBackdropVisible(true)
    let url = try XCTUnwrap(URL(string: "https://example.invalid/background"))
    let processor = DownsamplingImageProcessor(size: CGSize(width: 1280, height: 720))
    let key = PageManagedImageView.slotKey(
      url: url, processor: processor, role: .detailBackdrop, skipsMemoryCache: true,
      fadeDuration: 0, scaleFactor: nil, apiService: fixtureClient)
    let slot = lifecycle.retainedImageResource(for: key) {
      PageImageSlot(
        key: key, url: url, processor: processor, role: .detailBackdrop, skipsMemoryCache: true,
        loadsDiskFileSynchronously: false, fadeDuration: 0, performsImageRetrieval: false,
        lifecycle: lifecycle, apiService: fixtureClient)
    }
    let preview = try XCTUnwrap(UIImage(systemName: "film"))
    lifecycle.prepareBackdropPreview(for: key, role: .detailBackdrop) { preview }
    let surface = PageManagedImageView(apiService: fixtureClient)
    let demand = PageImageDemandLease()
    defer { surface.detach(); demand.cancel() }
    func configure(_ path: String) {
      surface.configure(
        url: url, processor: processor, isEnabled: true, role: .detailBackdrop, participatesInPageLifecycle: true,
        fallback: CardImageFallback(url: url.appendingPathComponent(path), processor: processor),
        skipsMemoryCache: true, loadsDiskFileSynchronously: false, fadeDuration: 0, onSuccess: nil, onFailure: nil,
        lifecycle: lifecycle, gridImageDemandContext: nil, demandLease: demand)
    }
    configure("a")
    XCTAssertTrue(surface.image === preview)
    // 清图再装回同一张图也会打断原有的图层动画。
    let animation = CABasicAnimation(keyPath: "opacity")
    animation.duration = 2
    surface.layer.add(animation, forKey: "preview")
    configure("b")
    XCTAssertTrue(surface.image === preview)
    XCTAssertNotNil(surface.layer.animation(forKey: "preview"))
    XCTAssertEqual(slot.retrievalStartCount, 1)
  }

  func testReattachingSurfaceToLoadedOrFailedBackdropSlotDeliversCallbacks() async throws {
    let coordinator = ImageNavigationCoordinator(apiService: .detailTestingInstance())
    coordinator.setStackForeground(true)
    let lifecycle = coordinator.lifecycle(for: coordinator.push(resourceRequest("reattach")))
    let url = try XCTUnwrap(URL(string: "https://example.invalid/reattach-backdrop.jpg"))
    let processor = DownsamplingImageProcessor(size: CGSize(width: 100, height: 150))
    let request = MediaDetailBackgroundRequest(
      configuration: "current", backdropURL: url, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: true, detailFailed: false)
    lifecycle.updateDetailBackground(request)
    lifecycle.setDetailBackdropVisible(true)

    let slotKey = PageManagedImageView.slotKey(
      url: url, processor: processor, role: .detailBackdrop,
      skipsMemoryCache: true, fadeDuration: DetailPageBackground.heroBackdropFadeDuration, scaleFactor: nil,
      apiService: fixtureClient)
    let slot = lifecycle.retainedImageResource(for: slotKey) {
      PageImageSlot(
        key: slotKey, url: url, processor: processor, role: .detailBackdrop,
        skipsMemoryCache: true, loadsDiskFileSynchronously: false,
        fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
        performsImageRetrieval: false, lifecycle: lifecycle,
        apiService: fixtureClient)
    }

    let demand = PageImageDemandLease()
    let initialSurface = PageManagedImageView(apiService: fixtureClient)
    initialSurface.configure(
      url: url, processor: processor, isEnabled: true, role: .detailBackdrop,
      participatesInPageLifecycle: true, skipsMemoryCache: true, loadsDiskFileSynchronously: false,
      fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
      onSuccess: { lifecycle.detailBackdropDidDisplay(for: request.backdrop) },
      onFailure: { lifecycle.detailBackdropDidFail(for: request.backdrop) },
      lifecycle: lifecycle, gridImageDemandContext: nil, demandLease: demand)

    // 先显示一次再退到第二页进入 .restoring，模拟内存优化下翻回首屏等待恢复期间重建视图。
    let image = try XCTUnwrap(UIImage(systemName: "film"))
    slot.acceptRetrievedImage(image)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)
    lifecycle.setDetailBackdropVisible(false)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    lifecycle.setDetailBackdropVisible(true)

    // 视图在空 surfaces 窗口被拆下，但 demandLease 仍存活；大图在此时完成解码。
    initialSurface.detach()
    slot.acceptRetrievedImage(image)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)

    let displayed = expectation(description: "复装已解码图后补发 onSuccess 退出 restoring")
    let reattachedSurface = PageManagedImageView(apiService: fixtureClient)
    reattachedSurface.configure(
      url: url, processor: processor, isEnabled: true, role: .detailBackdrop,
      participatesInPageLifecycle: true, skipsMemoryCache: true, loadsDiskFileSynchronously: false,
      fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
      onSuccess: {
        lifecycle.detailBackdropDidDisplay(for: request.backdrop)
        displayed.fulfill()
      },
      onFailure: { XCTFail("成功复装不应触发失败回调") },
      lifecycle: lifecycle, gridImageDemandContext: nil, demandLease: demand)
    XCTAssertTrue(reattachedSurface.image === image)
    await fulfillment(of: [displayed], timeout: 5)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)

    // 同样验证空 surfaces 窗口失败后，复装视图会补发 onFailure 退回占位态。
    lifecycle.setDetailBackdropVisible(false)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    lifecycle.setDetailBackdropVisible(true)
    reattachedSurface.detach()
    slot.acceptRetrievalFailure()
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)

    let failed = expectation(description: "复装已失败 slot 后补发 onFailure 退回 initial")
    let fallbackSurface = PageManagedImageView(apiService: fixtureClient)
    fallbackSurface.configure(
      url: url, processor: processor, isEnabled: true, role: .detailBackdrop,
      participatesInPageLifecycle: true, skipsMemoryCache: true, loadsDiskFileSynchronously: false,
      fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
      onSuccess: { XCTFail("失败复装不应触发成功回调") },
      onFailure: {
        lifecycle.detailBackdropDidFail(for: request.backdrop)
        failed.fulfill()
      },
      lifecycle: lifecycle, gridImageDemandContext: nil, demandLease: demand)
    await fulfillment(of: [failed], timeout: 5)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .initial)

    // 旧代际已被释放时，排队的异步通知不再误触。
    lifecycle.setDetailBackdropVisible(false)
    lifecycle.setDetailBackdropVisible(true)
    fallbackSurface.detach()
    slot.acceptRetrievedImage(image)
    var staleNotified = false
    let canceledSurface = PageManagedImageView(apiService: fixtureClient)
    canceledSurface.configure(
      url: url, processor: processor, isEnabled: true, role: .detailBackdrop,
      participatesInPageLifecycle: true, skipsMemoryCache: true, loadsDiskFileSynchronously: false,
      fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
      onSuccess: { staleNotified = true },
      onFailure: nil,
      lifecycle: lifecycle, gridImageDemandContext: nil, demandLease: demand)
    lifecycle.setDetailBackdropVisible(false)
    await Task.yield()
    await Task.yield()
    XCTAssertFalse(staleNotified, "已释放代际的异步复装回调应被拦截")
    canceledSurface.detach()
    demand.cancel()
  }

  func testSameMediaUsesIndependentRouteOwnersAcrossStacks() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let firstStack = ImageNavigationCoordinator(apiService: preloadService, mediaPreloader: preloader)
    let secondStack = ImageNavigationCoordinator(apiService: preloadService, mediaPreloader: preloader)
    let media = MediaInfo(tmdb_id: 880_001, title: "跨栈同媒体", type: "电影")

    let firstEntry = firstStack.push(media)
    let secondEntry = secondStack.push(media)

    XCTAssertNotEqual(firstEntry.id, secondEntry.id)
    XCTAssertNotNil(preloader.peekTask(for: media))

    firstStack.path.removeLast()
    XCTAssertNotNil(preloader.peekTask(for: media))

    secondStack.path.removeLast()
    XCTAssertNil(preloader.peekTask(for: media))
  }

  func testDestinationOnlyUsesTaskAcquiredByNavigationEntry() async throws {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let coordinator = ImageNavigationCoordinator(
      apiService: preloadService, mediaPreloader: preloader,
      removedLifecycleRetention: .milliseconds(1)
    )
    let media = MediaInfo(tmdb_id: 880_002, title: "entry task", type: "电影")

    let entry = coordinator.push(media)
    let entryTask = try XCTUnwrap(coordinator.preloadTask(for: entry))
    XCTAssertTrue(entryTask === preloader.peekTask(for: media))

    coordinator.path.removeLast()
    XCTAssertNil(preloader.peekTask(for: media))
    XCTAssertTrue(entryTask === coordinator.preloadTask(for: entry), "Pop 转场只能复用原 task")

    await waitUntil("retiring route task to release") {
      coordinator.preloadTask(for: entry) == nil
    }
    XCTAssertNil(coordinator.preloadTask(for: entry))
  }

  func testAsyncNavigationRejectsStaleSourceToken() {
    let coordinator = ImageNavigationCoordinator(
      apiService: .detailTestingInstance()
    )
    coordinator.setStackForeground(true)
    let staleSource = coordinator.sourceToken()

    _ = coordinator.push(resourceRequest("new top"))
    let media = MediaInfo(tmdb_id: 880_003, title: "late result", type: "电影")

    XCTAssertNil(coordinator.push(media, ifCurrent: staleSource))
    XCTAssertEqual(coordinator.path.count, 1)
  }

  private func resourceRequest(_ keyword: String) -> ResourceSearchRequest {
    ResourceSearchRequest(
      keyword: keyword,
      type: nil,
      area: nil,
      title: nil,
      year: nil,
      season: nil,
      mediaInfo: nil,
      sites: nil
    )
  }

  private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(1),
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: @MainActor () -> Bool
  ) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
      if clock.now >= deadline {
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
        return
      }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  private func settleAsyncWindow(for duration: Duration = .milliseconds(75)) async {
    try? await Task.sleep(for: duration)
  }

  private func makeSlot(
    key: String,
    lifecycle: PageImageLifecycle,
    role: PageImageRole = .content,
    fadeDuration: TimeInterval = 0
  ) -> PageImageSlot {
    lifecycle.retainedImageResource(for: key) {
      PageImageSlot(
        key: key,
        url: URL(string: "https://example.invalid/\(key).jpg")!,
        processor: DownsamplingImageProcessor(size: CGSize(width: 100, height: 150)),
        role: role,
        skipsMemoryCache: true,
        loadsDiskFileSynchronously: false,
        fadeDuration: fadeDuration,
        performsImageRetrieval: false,
        lifecycle: lifecycle,
        apiService: fixtureClient
      )
    }
  }
}

@MainActor
private final class ImageResourceProbe: PageImageResource {
  let role: PageImageRole
  private(set) var isLoaded = false

  init(role: PageImageRole) {
    self.role = role
  }

  var hasLoadedPageImage: Bool {
    isLoaded
  }

  func setPageImageAllowed(_ isAllowed: Bool) {
    isLoaded = isAllowed
  }
}
