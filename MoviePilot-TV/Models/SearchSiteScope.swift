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

  /// 账号或版本待核实时仍可搜索启用站点，但列表缺项不能证明该站点已删除。
  func limited(to session: APIServiceSessionState) -> Self {
    guard range == .all, !session.canMaintainAccount || session.backendVersion.confirmed == nil else {
      return self
    }
    return Self(sites: sites, range: .enabled)
  }

  func normalized(_ selection: Set<Int>) -> Set<Int> {
    range == .all ? selection.intersection(Set(sites.map(\.id))) : selection
  }

  func query(for selection: Set<Int>) -> String? {
    if !selection.isEmpty { return selection.sorted().map(String.init).joined(separator: ",") }
    guard range.includesAllEnabledSites else { return nil }
    let activeIDs = sites.filter { $0.is_active?.value == true }.map(\.id).sorted()
    return activeIDs.isEmpty ? nil : activeIDs.map(String.init).joined(separator: ",")
  }
}
