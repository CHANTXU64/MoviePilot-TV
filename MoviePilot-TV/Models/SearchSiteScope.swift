import Foundation

/// 页面选择与无筛选控件的快捷入口使用同一站点域规则。
struct SearchSiteScope {
  enum Range {
    case all           // 全部配置，含停用站点
    case enabled       // 可以确定全部启用站点，不能判断其他站点是否已删除
    case subscription  // RSS 订阅范围
    case unavailable

    var includesAllEnabledSites: Bool { self == .all || self == .enabled }
  }

  static let unavailable = SearchSiteScope(sites: [], range: .unavailable)
  var sites: [Site]
  var range: Range
  private(set) var canFilterSelection = true

  /// 待核实时取到的列表仍能用于「全部站点」，补核后也不能据此缩小用户指定的范围。
  func limited(to session: APIServiceSessionState) -> Self {
    guard !session.canMaintainAccount || session.backendVersion.confirmed == nil else { return self }
    var result = self
    if range == .all { result.range = .enabled }
    result.canFilterSelection = false
    return result
  }

  var selectableSites: [Site] { sites.filter { $0.is_active?.value == true } }

  private var inactiveIDs: Set<Int> {
    Set(sites.compactMap { $0.is_active?.value == false ? $0.id : nil })
  }

  /// 只在用户明确选择保留可见项时使用。没有可保留项时必须由用户另选范围。
  func visibleSelection(_ selection: Set<Int>) -> Set<Int>? {
    let visible = selection.intersection(selectableSites.map(\.id))
    return visible.isEmpty || visible == selection ? nil : visible
  }

  func hiddenSelections(_ selection: Set<Int>) -> [(id: Int, label: String)] {
    guard range != .unavailable else { return [] }
    let hidden = selection.subtracting(selectableSites.map(\.id))
    return hidden.sorted().map { id in
      let site = sites.first { $0.id == id }
      let name = site?.name.nilIfBlank ?? "站点 \(id)"
      let status = if site == nil && range == .all { "已移除" }
        else if site == nil && range == .enabled && canFilterSelection { "本次搜索不可用" }
        else if site?.is_active?.value == false { "已停用" }
        else { "状态未知" }
      return (id, "\(name)（\(status)）")
    }
  }

  /// 完整启用列表决定本次能搜哪些站点。RSS 只排除明确停用的站点，缺项和未知状态都保留。
  private func searchTargets(_ selection: Set<Int>) -> Set<Int> {
    // 账号或版本待核实时保留指定范围，仅在所选站点全部明确停用时拦截。
    guard canFilterSelection else { return selection.isSubset(of: inactiveIDs) ? [] : selection }
    if range.includesAllEnabledSites { return selection.intersection(selectableSites.map(\.id)) }
    return selection.subtracting(inactiveIDs)
  }

  /// 自动整理只移除已核实的完整配置中不存在的站点，保留临时停用和状态未知的站点。
  func normalized(_ selection: Set<Int>, replacing previous: Set<Int>? = nil) -> Set<Int> {
    var retained = selection
    if canFilterSelection && range == .all {
      retained.formIntersection(sites.map(\.id))
    }
    // 只有原范围无法搜索、用户重新选到启用站点时，才替换明确停用的旧项。
    if let previous, resolve(previous) == .needsSelection,
      selectableSites.contains(where: { retained.contains($0.id) })
    {
      retained.subtract(inactiveIDs)
    }
    // 空集合代表主动选择「全部」，不能从失效的指定范围自动扩大到全部。
    return retained.isEmpty ? selection : retained
  }

  func selectionLabel(_ selection: Set<Int>) -> String {
    guard !selection.isEmpty else { return "全部站点" }
    let targets = searchTargets(selection)
    guard !targets.isEmpty else { return "请重选站点" }
    if targets.count < selection.count { return "本次搜索 \(targets.count) 个站点" }
    if targets.count == 1, let site = selectableSites.first(where: { targets.contains($0.id) }) {
      return site.name
    }
    return "\(targets.count) 个站点"
  }

  enum Query: Equatable {
    case sites(String?)  // nil 使用服务器默认范围
    case loading
    case needsSelection

    @MainActor
    func forSubmission(using apiService: APIService) -> Self {
      if self == .needsSelection {
        NotificationCenter.default.post(name: .searchSitesUnavailable, object: apiService)
      }
      return self
    }
  }

  func resolve(_ selection: Set<Int>) -> Query {
    let ids: Set<Int>
    if selection.isEmpty {
      guard range.includesAllEnabledSites else { return .sites(nil) }
      ids = Set(selectableSites.map(\.id))
    } else {
      ids = searchTargets(selection)
      guard !ids.isEmpty else { return .needsSelection }
    }
    return .sites(ids.isEmpty ? nil : ids.sorted().map(String.init).joined(separator: ","))
  }
}
