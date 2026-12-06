// 消息 tab 的单页列表（原 src/components/notifications/MessageTabList.tsx）：
// 数据 TiebaMessageAPI（replyme/atme/agreeme），行 = TiebaSimpleRows 的 message
// 变体（与旧 MessageRow 同字号/色板），列表 = TiebaKindListContentView。
import UIKit

final class TiebaMessageListViewController: UIViewController, TiebaNotificationsPage {
  let category: TiebaMessageTab
  var onUnreadStateChanged: (() -> Void)?

  private let list = TiebaKindListContentView()
  private let stateView = TiebaStateContentView()
  private let pill = TiebaPhotoBrowserPillView()

  private var items: [TiebaMessageItem] = []
  private var visibleItems: [TiebaMessageItem] = []
  private var pn = 0
  private var hasMore = true
  private var hasLoaded = false
  private var isLoading = false
  private var isLoadingMore = false
  private var isUserRefresh = false
  private var lastLoadedAt = Date.distantPast
  /// 服务端告知的未读条数提示（用于 agreeme 等无逐项 unread 字段的接口补齐行内红点）。
  private var pendingUnreadHint = 0
  /// 本次会话内已标为未读且用户尚未点开或一键已读的消息 ID，防止下拉刷新冲掉红点。
  private var retainedUnreadIds: Set<String> = []
  /// 服务端有新增未读时标记：下次切到前台或双击定位时先拉最新列表。
  private var needsRefreshForNewUnread = false
  private var lastUnreadScrollIndex = -1
  private var pendingScrollToUnread = false
  /// 行页发布（页键守卫 + 整页后台测量都收敛在 driver）。
  private lazy var driver = TiebaRowPageDriver(list: list, keyPrefix: "msg-\(category.rawValue)")

  private var palette: TiebaSimpleRowPalette = .default

  init(category: TiebaMessageTab) {
    self.category = category
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    applyPalette()
    list.isHidden = true
    list.onListEvent = { [weak self] event in self?.handleEvent(event) }
    stateView.isHidden = true
    stateView.isDark = TiebaChromeTheme.current.dark
    // 首屏骨架：通用列表行（原 MessageTabList.tsx variant="row" count={8}）
    stateView.skeletonVariant = .row
    stateView.skeletonInsets = UIEdgeInsets(top: 8, left: 16, bottom: 24, right: 16)
    // 评审 H9：消息行是 radius 20 的卡片，必须与同页骨架（上面 left/right 16）及全 App 卡片内缩口径一致。
    // 改前症状：行字典不传 marginH、这里也没设 horizontalInset ⇒ 卡片 x=0、宽=整屏，20pt 圆角被屏幕两缘切成
    // 楔形缺口；加载完成瞬间头像列从 x=16 跳到 12、卡片由内缩变满幅（全 App 唯一满幅贴边的卡列表）。
    // 改后行为：左右各内缩 16，与骨架无缝衔接；行宽契约（updateWidth 里的 −2×horizontalInset）随之生效。
    list.horizontalInset = 16
    stateView.onButtonPress = { [weak self] _ in self?.reload() }
    for subview in [list, stateView, pill] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    NSLayoutConstraint.activate([
      list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      list.topAnchor.constraint(equalTo: view.topAnchor),
      list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.topAnchor.constraint(equalTo: view.topAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      pill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.82),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
    ])
    load()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    applyInsets()
    // 行宽契约 = 列表宽 − 2×horizontalInset（内缩含内容列居中留白）。
    driver.updateWidth(list.bounds.width - list.horizontalInset * 2)
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyInsets()
  }

  private func applyInsets() {
    list.contentInsetTop = 6
    list.contentInsetBottom = view.safeAreaInsets.bottom + 16
  }

  /// 主题变化（含跟随系统时的实时切换）→ 重取主题重刷自绘色（页面底色/列表色板/页头）。
  func screenThemeDidChange() {
    applyPalette()
    // 行字典里的颜色（卡片底 / @赞图标等）是发布期按当时档解析成 hex 烘进去的，内容指纹
    // 含这些 hex：只重刷列表色板不重推，行内会停在旧档（白卡贴深色页）。同页键重推一次
    // 即可（fresh: false：指纹变化自动作废旧模型，滚动位置不跳）。
    guard !visibleItems.isEmpty else { return }
    publish(fresh: false)
  }

  private func applyPalette() {
    palette = TiebaChromePalette.listPalette()
    list.palette = palette
  }

  // MARK: - 外部驱动

  var unreadItemCount: Int {
    visibleItems.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
  }

  /// 当前分类展示给分段红点与底栏角标的有效未读数（未加载前取服务端提示，已加载后以行内未读与新增提示为准）。
  var effectiveUnreadCount: Int {
    hasLoaded ? max(unreadItemCount, needsRefreshForNewUnread ? pendingUnreadHint : 0) : pendingUnreadHint
  }

  var hasLoadedOnce: Bool { hasLoaded }

  /// 同步服务端返回的本分类未读条数提示。
  func applyServerUnreadHint(_ count: Int, isCurrentlyVisible: Bool) {
    let clamped = max(count, 0)
    if !hasLoaded {
      pendingUnreadHint = clamped
      return
    }
    guard clamped > 0 else { return }
    let currentUnread = unreadItemCount
    let grew = clamped > currentUnread
    pendingUnreadHint = max(pendingUnreadHint, clamped)
    if grew {
      if isCurrentlyVisible {
        needsRefreshForNewUnread = false
        reload()
      } else {
        needsRefreshForNewUnread = true
      }
      return
    }
    if applyUnreadHintsToLoadedItems() {
      applyFilter()
      if !visibleItems.isEmpty { publish(fresh: false) }
      onUnreadStateChanged?()
    }
  }

  /// 一键已读：清空本页全部未读红点并原地重推列表。
  func markAllReadLocally() {
    pendingUnreadHint = 0
    retainedUnreadIds.removeAll()
    needsRefreshForNewUnread = false
    lastUnreadScrollIndex = -1
    pendingScrollToUnread = false
    var changed = false
    for idx in items.indices where !items[idx].isRead {
      items[idx].isRead = true
      changed = true
    }
    for idx in visibleItems.indices where !visibleItems[idx].isRead {
      visibleItems[idx].isRead = true
      changed = true
    }
    if changed, isViewLoaded, !visibleItems.isEmpty {
      publish(fresh: false)
    }
  }

  /// 双击顶部分段：定位到下一条带有红点的未读消息（循环跳转）。
  @discardableResult
  func scrollToNextUnread() -> Bool {
    if !hasLoaded || isLoading || needsRefreshForNewUnread {
      pendingScrollToUnread = true
      if needsRefreshForNewUnread {
        needsRefreshForNewUnread = false
        if isViewLoaded { reload() }
      } else if isViewLoaded, !isLoading {
        load()
      }
      return true
    }
    let unreadIndices = visibleItems.indices.filter { !visibleItems[$0].isRead }
    guard !unreadIndices.isEmpty else {
      lastUnreadScrollIndex = -1
      return false
    }
    let target = unreadIndices.first(where: { $0 > lastUnreadScrollIndex }) ?? unreadIndices[0]
    lastUnreadScrollIndex = target
    list.scrollToItem(at: target, animated: true)
    return true
  }

  /// trackedScrollView 的解析缓存：primaryScrollView 是无早退的全树 DFS，而消息
  /// 根屏每次布局趟都会来问（见 TiebaNotificationsViewController）。列表结构换人
  /// （骨架 → 列表、reload 换容器）时旧实例离开窗口即失效，其余布局趟零遍历。
  private weak var cachedTrackedScrollView: UIScrollView?
  func resolvedTrackedScrollView() -> UIScrollView? {
    if let cached = cachedTrackedScrollView, cached.window != nil { return cached }
    let resolved = list.primaryScrollView()
    cachedTrackedScrollView = resolved
    return resolved
  }

  /// 首次加载 / 段切回前台时补拉。
  func loadIfNeeded() {
    if needsRefreshForNewUnread {
      needsRefreshForNewUnread = false
      reload()
      return
    }
    if items.isEmpty, !isLoading { load() }
  }

  /// 底栏重复点击 / tab 重按：回顶并刷新（旧页 refreshSignal 语义）。
  func refreshFromReselect() {
    list.scrollToTop(animated: true)
    isUserRefresh = true
    reload()
  }

  /// 段切到前台：5 分钟陈旧判断 + 页度量被整页 LRU 挤出时重推（原
  /// ensurePageAlive；挤出后不重推会整列表退回兜底行高）。
  func handleBecameVisible() {
    if needsRefreshForNewUnread {
      needsRefreshForNewUnread = false
      reload()
      return
    }
    guard !items.isEmpty else { return }
    if Date().timeIntervalSince(lastLoadedAt) > 300 {
      reload()
      return
    }
    republishIfEvicted()
  }

  // MARK: - 数据

  private func load() {
    guard !isLoading else {
      list.endRefreshing()
      return
    }
    // 未登录由容器整屏接管（列表不在层级里），这里只兜底不发请求。
    guard TiebaUserAPI.isLoggedIn else {
      list.endRefreshing()
      return
    }
    isLoading = true
    if items.isEmpty { showState(.loading) }
    let target = pn
    Task { @MainActor in
      defer {
        isLoading = false
        isUserRefresh = false
        list.endRefreshing()
      }
      do {
        let result = try await TiebaMessageAPI.list(tab: category, pn: target, lastId: "")
        items = decorateReadStates(result.items, applyHint: true)
        hasMore = result.hasMore
        hasLoaded = true
        needsRefreshForNewUnread = false
        pn = target + 1
        lastLoadedAt = Date()
        isLoadingMore = false
        lastUnreadScrollIndex = -1
        applyFilter()
        pendingUnreadHint = unreadItemCount
        publish(fresh: true)
        let shouldAutoScroll = pendingScrollToUnread
        pendingScrollToUnread = false
        if visibleItems.isEmpty {
          showState(.empty)
          if shouldAutoScroll {
            pill.showResult(success: false, text: "当前分类无未读消息")
          }
        } else {
          list.footerState = hasMore ? .more : .none
          showList { [weak self] in
            guard let self, shouldAutoScroll else { return }
            if self.scrollToNextUnread() {
              TiebaSceneHaptics.fire("toggle")
            } else {
              self.pill.showResult(success: false, text: "当前分类无未读消息")
            }
          }
        }
        onUnreadStateChanged?()
        if isUserRefresh { TiebaSceneHaptics.fire("toggle") }
      } catch {
        pendingScrollToUnread = false
        if items.isEmpty {
          showState(.error(error.localizedDescription))
        } else {
          pill.showResult(success: false, text: "加载失败")
        }
      }
    }
  }

  private func reload() {
    pn = 0
    hasMore = true
    load()
  }

  private func loadMore() {
    guard hasMore, !isLoading, !isLoadingMore, pn > 0 else { return }
    isLoadingMore = true
    list.footerState = .loading
    Task { @MainActor in
      defer {
        isLoadingMore = false
        list.footerState = hasMore ? .more : .none
      }
      do {
        let lastId = items.last?.id ?? ""
        let result = try await TiebaMessageAPI.list(tab: category, pn: pn, lastId: lastId)
        pn += 1
        let existingIds = Set(items.map(\.id))
        let freshItems = decorateReadStates(
          result.items.filter { $0.id.isEmpty || !existingIds.contains($0.id) },
          applyHint: false
        )
        hasMore = result.hasMore && !freshItems.isEmpty
        items.append(contentsOf: freshItems)
        applyFilter()
        // 分页同页键重推：换页键会整页重测（旧行的度量缓存全白做）。
        publish(fresh: false)
        onUnreadStateChanged?()
      } catch {
        pill.showResult(success: false, text: "加载失败")
      }
    }
  }

  /// 屏蔽词/屏蔽用户过滤（原 useBlockFilter + BlockManager 判据）。
  ///
  /// [算法审查 40 §4.E] 判据收敛：本页原来自己实现了一份「白名单放行 / 黑名单屏蔽 + 屏蔽用户」，
  /// 现在直接用 TiebaPostBlockFilter —— 与帖子行测量（最热路径）、Explore 页同一张表、同一份实现；
  /// 字面量词合成一条交替正则也由它统一负责（[算法审查 40] 的 27.8× 就在那一处）。
  private func applyFilter() {
    let filter = TiebaPostBlockFilter.load()
    if filter.isEmpty, filter.users.isEmpty {
      visibleItems = items
      return
    }
    visibleItems = items.filter { item in
      if filter.isContentBlocked(item.content) { return false }
      if !item.fromUserId.isEmpty,
        filter.isUserBlocked(uid: item.fromUserId, name: item.fromUserName)
      {
        return false
      }
      return true
    }
  }

  // MARK: - 发布

  private func publish(fresh: Bool) {
    // 多语句闭包不参与返回类型推断：`publish` 现在是泛型载荷，必须显式写出行字典类型，
    // 否则 Row 会被推成 `Any`（编译不过）。
    driver.publish(fresh: fresh) { [weak self] () -> [[String: Any]] in
      guard let self else { return [] }
      return visibleItems.map { TiebaMessageAPI.row(for: $0, palette: palette) }
    }
  }

  /// 页度量被 LRU 挤出（liveRowCount 小于行数）时整页重测（同页键，保滚动位）。
  private func republishIfEvicted() {
    guard !driver.pageKey.isEmpty, !visibleItems.isEmpty, list.bounds.width > 0 else { return }
    let live = TiebaKindRowPages.shared.liveRowCount(
      pageKey: driver.pageKey,
      // 宽度口径 = 行宽契约（与 driver 推页同一式；内缩含内容列居中留白）。
      containerWidth: TiebaLayout.quantize(list.bounds.width - list.horizontalInset * 2)
    )
    guard live < visibleItems.count else { return }
    publish(fresh: false)
  }

  // MARK: - 状态

  private enum State {
    case loading
    case empty
    case error(String)
  }

  private func showState(_ state: State) {
    switch state {
    case .loading:
      stateView.applyListState(.loading)
    case .empty:
      stateView.applyListState(
        .empty(
          image: "bell",
          title: category.emptyTitle,
          subtitle: category.emptyDescription,
          refresh: true
        )
      )
    case .error(let message):
      stateView.applyListState(.error(message))
    }
    stateView.isHidden = false
    list.isHidden = true
  }

  /// 结合本地已读记录与服务端未读计数提示计算逐条已读态。
  private func decorateReadStates(_ source: [TiebaMessageItem], applyHint: Bool) -> [TiebaMessageItem] {
    let uid = TiebaBackgroundSnapshot.shared.uid
    var result = source
    for idx in result.indices {
      let item = result[idx]
      if TiebaMessageReadState.isLocallyRead(uid: uid, itemId: item.id, createTimeMs: item.createTime) {
        result[idx].isRead = true
      } else if !item.id.isEmpty, retainedUnreadIds.contains(item.id) {
        result[idx].isRead = false
      }
    }
    if applyHint, pendingUnreadHint > 0 {
      var unreadCount = result.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
      if unreadCount < pendingUnreadHint {
        for idx in result.indices where result[idx].isRead {
          let item = result[idx]
          if TiebaMessageReadState.isLocallyRead(uid: uid, itemId: item.id, createTimeMs: item.createTime) {
            continue
          }
          result[idx].isRead = false
          unreadCount += 1
          if unreadCount >= pendingUnreadHint { break }
        }
      }
    }
    if applyHint {
      retainedUnreadIds = Set(result.filter { !$0.isRead && !$0.id.isEmpty }.map(\.id))
    }
    return result
  }

  private func applyUnreadHintsToLoadedItems() -> Bool {
    guard pendingUnreadHint > 0 else { return false }
    let uid = TiebaBackgroundSnapshot.shared.uid
    var unreadCount = items.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
    guard unreadCount < pendingUnreadHint else { return false }
    var changed = false
    for idx in items.indices where items[idx].isRead {
      let item = items[idx]
      if TiebaMessageReadState.isLocallyRead(uid: uid, itemId: item.id, createTimeMs: item.createTime) {
        continue
      }
      items[idx].isRead = false
      if !item.id.isEmpty { retainedUnreadIds.insert(item.id) }
      unreadCount += 1
      changed = true
      if unreadCount >= pendingUnreadHint { break }
    }
    return changed
  }

  private func showList(onReady: (() -> Void)? = nil) {
    // 数据到手 ≠ 行能画：整页测量在后台跑，提前让位就是状态视图先消失、正文空白。
    list.revealWhenReady { [weak self] in
      self?.stateView.isHidden = true
      self?.list.isHidden = false
      onReady?()
    }
  }

  // MARK: - 事件

  private func handleEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .rowTap(let index, let region, _):
      handleRowTap(index: index, region: region)
    case .reachEnd, .footerTap:
      loadMore()
    case .refreshRequested:
      isUserRefresh = true
      reload()
    default:
      break
    }
  }

  private func handleRowTap(index: Int, region: String) {
    guard visibleItems.indices.contains(index) else { return }
    let item = visibleItems[index]
    if !item.isRead {
      markVisibleItemRead(at: index)
    }
    if region == "avatar" {
      guard !item.fromUserId.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: item.fromUserId))
      return
    }
    guard !item.threadId.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    if item.isFloor, !item.postId.isEmpty {
      // 楼中楼回复 / 评论点赞：直接打开对应楼中楼并定位高亮该条子回复；
      // 顶栏「打开原帖」按钮会继续锚定父楼层跳转主贴。
      TiebaNavigator.shared.navigate(
        .subposts(
          threadId: item.threadId,
          postId: item.quotePid,
          forumId: "",
          floor: nil,
          threadAuthorId: "",
          forumName: item.forumName,
          threadTitle: item.threadTitle,
          subPostId: item.postId
        )
      )
      return
    }
    // 普通楼层回复 / 主题帖：传 postId 由帖子页按正序拉取目标页并自动滚动高亮该楼层。
    TiebaNavigator.shared.navigate(
      .thread(id: item.threadId, postId: item.postId.isEmpty ? nil : item.postId)
    )
  }

  private func markVisibleItemRead(at index: Int) {
    guard visibleItems.indices.contains(index), !visibleItems[index].isRead else { return }
    let item = visibleItems[index]
    visibleItems[index].isRead = true
    if let rawIndex = items.firstIndex(where: { $0.id == item.id && $0.createTime == item.createTime }) {
      items[rawIndex].isRead = true
    }
    if !item.id.isEmpty {
      retainedUnreadIds.remove(item.id)
      TiebaMessageReadState.markItemRead(uid: TiebaBackgroundSnapshot.shared.uid, itemId: item.id)
    }
    pendingUnreadHint = unreadItemCount
    publish(fresh: false)
    onUnreadStateChanged?()
  }
}
