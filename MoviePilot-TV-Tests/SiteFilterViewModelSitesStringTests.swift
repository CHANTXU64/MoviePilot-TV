import XCTest

@testable import MoviePilot_TV

/// 选「全部站点」且已取到全部启用站点时，显式发送这些站点的 ID。
/// 未加载、列表不完整或无启用站点时发送 nil，使用后端默认范围。
/// 只有全量配置可以自动裁剪偏好。没有任何有效选项时需重选，不能放宽成全部。
@MainActor
final class SiteFilterViewModelSitesStringTests: XCTestCase {
  private func makeSite(id: Int, isActive: Bool?) -> Site {
    Site(
      id: id,
      name: "站点\(id)",
      domain: nil,
      url: nil,
      downloader: nil,
      is_active: isActive.map(FlexibleBool.init)
    )
  }

  private func makeViewModel(
    available: [Site],
    range: SearchSiteScope.Range = .all
  ) -> SiteFilterViewModel {
    let viewModel = SiteFilterViewModel(apiService: makeService())
    viewModel.siteScope = SearchSiteScope(sites: available, range: range)
    return viewModel
  }

  func testEmptySelectionAllActiveReturnsAllActiveIDs() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 2, isActive: true),
      makeSite(id: 1, isActive: true),
    ])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1,2"))
  }

  func testEmptySelectionFiltersOutInactiveSites() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: false),
      makeSite(id: 3, isActive: true),
    ])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1,3"))
  }

  func testEmptySelectionNoActiveSitesReturnsNil() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: false),
      makeSite(id: 2, isActive: false),
    ])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites(nil))
  }

  func testEmptySelectionEmptyAvailableSitesReturnsNil() {
    let viewModel = makeViewModel(available: [])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites(nil))
  }

  func testEmptySelectionNonAuthoritativeSubsetReturnsNil() {
    let viewModel = makeViewModel(
      available: [makeSite(id: 1, isActive: true)],
      range: .subscription
    )
    viewModel.selectedSites = []

    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites(nil))
  }

  func testEmptySelectionBeforeSitesLoadReturnsNil() {
    let viewModel = makeViewModel(available: [makeSite(id: 1, isActive: true)])
    viewModel.siteScope = .unavailable
    viewModel.selectedSites = []

    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites(nil))
  }

  func testNilIsActiveTreatedAsInactive() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: nil),
      makeSite(id: 2, isActive: true),
    ])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("2"))
  }

  func testDisabledOptionsNeverBecomeAllOrLeakIntoQueries() {
    let model = makeViewModel(available: [makeSite(id: 1, isActive: true), makeSite(id: 2, isActive: false)])
    XCTAssertEqual(model.availableSites.map(\.id), [1])
    model.selectedSites = [2]
    model.normalizeSelectedSites()
    XCTAssertEqual(model.selectedSites, [2])
    XCTAssertEqual(model.siteButtonLabel, "请重选站点")
    XCTAssertEqual(model.siteQuery(for: .resource), .needsSelection)
    XCTAssertEqual(model.siteQuery(for: .subtitle), .needsSelection)
    XCTAssertEqual(model.editedSelection([1, 2]), [1])
    model.selectedSites = [1, 2]
    XCTAssertEqual(model.siteQuery(for: .resource), .sites("1"))
    model.normalizeSelectedSites()
    XCTAssertEqual(model.selectedSites, [1, 2])
    XCTAssertEqual(model.siteButtonLabel, "本次搜索 1 个站点")
    XCTAssertEqual(model.siteQuery(for: .subtitle), .sites("1"))
    model.selectedSites = []
    XCTAssertEqual(model.siteQuery(for: .subtitle), .sites("1"))
  }

  func testConcreteSelectionReturnedUnchanged() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: true),
      makeSite(id: 3, isActive: true),
    ])
    viewModel.selectedSites = [2, 3]
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("2,3"))
  }

  func testConcreteSelectionSortedRegardlessOfOrder() {
    let viewModel = makeViewModel(
      available: [makeSite(id: 5, isActive: true), makeSite(id: 2, isActive: true)], range: .enabled)
    viewModel.selectedSites = [5, 2]
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("2,5"))
  }

  func testEnabledSitesOnlyLimitCurrentQueryAndCanRecoverWithoutEditingSelection() {
    let filter = makeViewModel(available: [makeSite(id: 1, isActive: true)], range: .enabled)
    filter.selectedSites = [5]
    XCTAssertEqual(filter.siteQuery(for: .resource), .needsSelection)
    XCTAssertEqual(filter.siteButtonLabel, "请重选站点")
    filter.selectedSites = filter.editedSelection([1, 5])
    filter.normalizeSelectedSites()
    XCTAssertEqual(filter.selectedSites, [1, 5])
    XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("1"))
    XCTAssertEqual(filter.siteButtonLabel, "本次搜索 1 个站点")
    filter.siteScope.sites.append(makeSite(id: 5, isActive: true))
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("1,5"))
    XCTAssertEqual(filter.siteButtonLabel, "2 个站点")
  }

  func testRSSSelectionRemovesDisabledSitesOnlyWhenReplacingUnusableSelection() {
    let filter = makeViewModel(available: [
      makeSite(id: 1, isActive: true), makeSite(id: 2, isActive: false), makeSite(id: 3, isActive: nil),
    ], range: .subscription)
    filter.selectedSites = [2]
    filter.normalizeSelectedSites()
    XCTAssertEqual(filter.selectedSites, [2])
    XCTAssertEqual(filter.siteQuery(for: .resource), .needsSelection)
    filter.selectedSites = filter.editedSelection([1, 2])
    XCTAssertEqual(filter.selectedSites, [1])
    XCTAssertEqual(filter.siteQuery(for: .resource), .sites("1"))
    filter.selectedSites = [1, 2, 3, 9]
    filter.normalizeSelectedSites()
    XCTAssertEqual(filter.selectedSites, [1, 2, 3, 9])
    XCTAssertEqual(filter.siteQuery(for: .subtitle), .sites("1,3,9"))
    XCTAssertEqual(filter.editedSelection([1, 2, 3, 9]), [1, 2, 3, 9])
    XCTAssertEqual(filter.editedSelection([2, 3, 9]), [2, 3, 9])
    XCTAssertEqual(filter.editedSelection([1]), [1], "主动清理可以只保留可见站点")
  }

  // MARK: - 仅按全量站点配置裁剪已保存的选择

  func testAuthoritativeLoadClipsSelectionToAvailable() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: true),
    ])
    viewModel.siteScope.range = .all
    viewModel.selectedSites = [5, 1]
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.selectedSites, [1])
  }

  func testNonAuthoritativeLoadDoesNotClipSelection() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: true),
    ])
    viewModel.siteScope.range = .subscription
    viewModel.selectedSites = [5]
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.selectedSites, [5])
  }

  func testDefaultLabelResolvesEachSearchPreferenceWithoutChangingSelection() throws {
    let (viewModel, settings) = try makeDefaultedViewModel()
    settings.defaultSearchSites = []
    settings.defaultSubtitleSearchSites = [2]

    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1,2"))
    XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites("2"))
    XCTAssertNil(viewModel.selectedSites)
    XCTAssertEqual(viewModel.siteButtonLabel, "默认")

    settings.defaultSearchSites = [1]
    settings.defaultSubtitleSearchSites = []
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1"))
    XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites("1,2"))
    XCTAssertNil(viewModel.selectedSites)
    XCTAssertEqual(viewModel.siteButtonLabel, "默认")
  }

  func testExplicitSelectionIsSharedAndRestoringDefaultUsesLatestSettings() throws {
    let (viewModel, settings) = try makeDefaultedViewModel()
    settings.defaultSearchSites = []
    settings.defaultSubtitleSearchSites = [2]

    let choices: [(Set<Int>, String, String)] = [
      ([1], "站点1", "1"),
      ([1, 2], "2 个站点", "1,2"),
      ([], "全部站点", "1,2"),
    ]
    for (sites, label, query) in choices {
      viewModel.selectedSites = sites
      XCTAssertEqual(viewModel.siteButtonLabel, label)
      XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites(query))
      XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites(query))
      XCTAssertEqual(viewModel.selectedSites, sites)
    }
    XCTAssertEqual(settings.defaultSearchSites, [])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [2])

    settings.defaultSearchSites = [1]
    settings.defaultSubtitleSearchSites = [2]
    XCTAssertEqual(viewModel.siteButtonLabel, "全部站点")
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1,2"))
    XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites("1,2"))

    viewModel.selectedSites = nil
    XCTAssertEqual(viewModel.siteButtonLabel, "默认")
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1"))
    XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites("2"))
  }

  func testDefaultSitesOnlyClipAgainstAuthoritativeDomainWithoutEditingSettings() throws {
    let (viewModel, settings) = try makeDefaultedViewModel()
    settings.defaultSearchSites = [1, 9]
    settings.defaultSubtitleSearchSites = [2, 9]
    viewModel.siteScope.range = .subscription
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1,9"))
    XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites("2,9"))

    viewModel.siteScope.range = .all
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.siteQuery(for: .resource), .sites("1"))
    XCTAssertEqual(viewModel.siteQuery(for: .subtitle), .sites("2"))
    XCTAssertNil(viewModel.selectedSites)
    XCTAssertEqual(viewModel.siteButtonLabel, "默认")
    XCTAssertEqual(settings.defaultSearchSites, [1, 9])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [2, 9])
  }

  func testNotLoadedDoesNotClipSelection() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: true),
    ])
    viewModel.siteScope = .unavailable
    viewModel.selectedSites = [9]
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.selectedSites, [9])
  }

  private func makeService() -> APIService {
    let api = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "site-defaults", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 330, user_name: "site-defaults", avatar: nil
    )
    api.replaceSessionForTesting(
      baseURL: "http://site-filter-defaults.local", token: user.access_token, currentUser: user
    )
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    return api
  }

  private func makeDefaultedViewModel() throws -> (SiteFilterViewModel, SystemViewModel) {
    let api = makeService()
    let profile = try XCTUnwrap(api.profileKey)
    for prefix in ["defaultSearchSites", "defaultSubtitleSearchSites"] {
      let key = "\(prefix)_\(profile)"
      let previous = UserDefaults.standard.array(forKey: key) as? [Int]
      addTeardownBlock {
        if let previous { UserDefaults.standard.set(previous, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
      }
    }
    let viewModel = SiteFilterViewModel(apiService: api)
    viewModel.siteScope.sites = [makeSite(id: 1, isActive: true), makeSite(id: 2, isActive: true)]
    viewModel.siteScope.range = .all
    return (viewModel, SystemViewModel(apiService: api))
  }
}
