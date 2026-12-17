import XCTest

@testable import MoviePilot_TV

/// 选「全部站点」且已取到全部启用站点时，显式发送这些站点的 ID。
/// 未加载、列表不完整或无启用站点时发送 nil，使用后端默认范围。
/// 具体选择按原值发送。只有全量配置可以裁剪选择，搜索选项和 RSS 子集都可能缺少有效站点。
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
    XCTAssertEqual(viewModel.sitesString, "1,2")
  }

  func testEmptySelectionFiltersOutInactiveSites() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: false),
      makeSite(id: 3, isActive: true),
    ])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.sitesString, "1,3")
  }

  func testEmptySelectionNoActiveSitesReturnsNil() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: false),
      makeSite(id: 2, isActive: false),
    ])
    viewModel.selectedSites = []
    XCTAssertNil(viewModel.sitesString)
  }

  func testEmptySelectionEmptyAvailableSitesReturnsNil() {
    let viewModel = makeViewModel(available: [])
    viewModel.selectedSites = []
    XCTAssertNil(viewModel.sitesString)
  }

  func testEmptySelectionNonAuthoritativeSubsetReturnsNil() {
    let viewModel = makeViewModel(
      available: [makeSite(id: 1, isActive: true)],
      range: .subscription
    )
    viewModel.selectedSites = []

    XCTAssertNil(viewModel.sitesString)
  }

  func testEmptySelectionBeforeSitesLoadReturnsNil() {
    let viewModel = makeViewModel(available: [makeSite(id: 1, isActive: true)])
    viewModel.siteScope = .unavailable
    viewModel.selectedSites = []

    XCTAssertNil(viewModel.sitesString)
  }

  func testNilIsActiveTreatedAsInactive() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: nil),
      makeSite(id: 2, isActive: true),
    ])
    viewModel.selectedSites = []
    XCTAssertEqual(viewModel.sitesString, "2")
  }

  func testConcreteSelectionReturnedUnchanged() {
    let viewModel = makeViewModel(available: [
      makeSite(id: 1, isActive: true),
      makeSite(id: 2, isActive: true),
      makeSite(id: 3, isActive: true),
    ])
    viewModel.selectedSites = [2, 3]
    XCTAssertEqual(viewModel.sitesString, "2,3")
  }

  func testConcreteSelectionSortedRegardlessOfOrder() {
    let viewModel = makeViewModel(available: [makeSite(id: 1, isActive: true)])
    viewModel.selectedSites = [5, 2]
    XCTAssertEqual(viewModel.sitesString, "2,5")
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

    XCTAssertEqual(viewModel.sitesString(for: .resource), "1,2")
    XCTAssertEqual(viewModel.sitesString(for: .subtitle), "2")
    XCTAssertNil(viewModel.selectedSites)
    XCTAssertEqual(viewModel.siteButtonLabel, "默认")

    settings.defaultSearchSites = [1]
    settings.defaultSubtitleSearchSites = []
    XCTAssertEqual(viewModel.sitesString(for: .resource), "1")
    XCTAssertEqual(viewModel.sitesString(for: .subtitle), "1,2")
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
      XCTAssertEqual(viewModel.sitesString(for: .resource), query)
      XCTAssertEqual(viewModel.sitesString(for: .subtitle), query)
      XCTAssertEqual(viewModel.selectedSites, sites)
    }
    XCTAssertEqual(settings.defaultSearchSites, [])
    XCTAssertEqual(settings.defaultSubtitleSearchSites, [2])

    settings.defaultSearchSites = [1]
    settings.defaultSubtitleSearchSites = [2]
    XCTAssertEqual(viewModel.siteButtonLabel, "全部站点")
    XCTAssertEqual(viewModel.sitesString(for: .resource), "1,2")
    XCTAssertEqual(viewModel.sitesString(for: .subtitle), "1,2")

    viewModel.selectedSites = nil
    XCTAssertEqual(viewModel.siteButtonLabel, "默认")
    XCTAssertEqual(viewModel.sitesString(for: .resource), "1")
    XCTAssertEqual(viewModel.sitesString(for: .subtitle), "2")
  }

  func testDefaultSitesOnlyClipAgainstAuthoritativeDomainWithoutEditingSettings() throws {
    let (viewModel, settings) = try makeDefaultedViewModel()
    settings.defaultSearchSites = [1, 9]
    settings.defaultSubtitleSearchSites = [2, 9]
    viewModel.siteScope.range = .subscription
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.sitesString(for: .resource), "1,9")
    XCTAssertEqual(viewModel.sitesString(for: .subtitle), "2,9")

    viewModel.siteScope.range = .all
    viewModel.normalizeSelectedSites()
    XCTAssertEqual(viewModel.sitesString(for: .resource), "1")
    XCTAssertEqual(viewModel.sitesString(for: .subtitle), "2")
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
