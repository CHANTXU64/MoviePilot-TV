/// 详情页货架行尾的展示状态：加载中、加载更多失败可重试、什么都不显示。
///
/// 详情页的推荐、类似、演员与搜索页结果行共用这一份判断；页面离场后由 ViewModel 冻结，
/// 避免取消分页让行尾的加载指示消失、重试入口被撤掉。
/// 豆瓣讨论行用同一套三态，但它由 ViewModel 自己的冻结值给出，没有用这个类型。
enum DetailShelfTail: Equatable {
  case none
  case loading
  case retry

  /// 实时状态：加载中优先于错误；重试只在确实失败过之后出现。
  static func resolve(isLoadingMore: Bool, hasError: Bool) -> DetailShelfTail {
    if isLoadingMore { return .loading }
    if hasError { return .retry }
    return .none
  }
}
