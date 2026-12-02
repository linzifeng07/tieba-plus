// 离线存档楼中楼页：
// 顶部固定展示归档父楼上下文（含父楼自身的已删除红标），下方列表展示该楼全部已存档楼中楼
//（含更新时保留的被删楼中楼），支持切换「仅看已删」与触发更新存档。
import UIKit

final class TiebaArchivedSubpostsViewController: TiebaPostListPageController, TiebaNativeScreen {
  var screenTitle: String? {
    if let floor = floorData?.floorPost?.floor, floor > 0 {
      return "第\(floor)楼"
    }
    return "存档楼中楼"
  }

  var screenRightBarItems: [UIBarButtonItem]? {
    var items: [UIBarButtonItem] = []

    if isSyncing {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.color = TiebaChromeTheme.current.tint
      spinner.startAnimating()
      let item = UIBarButtonItem(customView: spinner)
      item.accessibilityLabel = "正在更新存档"
      items.append(item)
    } else {
      let updateItem = UIBarButtonItem(
        image: UIImage(systemName: "arrow.triangle.2.circlepath"),
        primaryAction: UIAction { [weak self] _ in
          self?.syncArchive()
        }
      )
      updateItem.tintColor = TiebaChromeTheme.current.tint
      updateItem.accessibilityLabel = "更新存档"
      items.append(updateItem)
    }

    let deletedCount = floorData?.subPosts.filter(\.isArchivedDeleted).count ?? 0
    if deletedCount > 0 {
      let filterItem = UIBarButtonItem(
        title: showDeletedOnly ? "显示全部" : "仅看已删(\(deletedCount))",
        image: nil,
        primaryAction: UIAction { [weak self] _ in
          guard let self else { return }
          TiebaSceneHaptics.fire("toggle")
          self.showDeletedOnly.toggle()
          self.tiebaRouteHost?.syncNativeScreenChrome()
          self.publish(fresh: true)
        }
      )
      filterItem.tintColor = showDeletedOnly ? .systemRed : TiebaChromeTheme.current.tint
      items.append(filterItem)
    }

    return items
  }

  private let threadId: String
  private let postId: String
  private var floorData: TiebaArchivedFloorSubPosts?
  private var showDeletedOnly = false
  private var isSyncing = false

  private let topBackdrop = UIView()
  private let parentHost = UIView()
  private let parentRow = TiebaPostRowView()
  private let parentHairline = UIView()
  private var parentModel: TiebaPostRowModel?
  private var parentHeightConstraint: NSLayoutConstraint?
  private var lastParentTravel: CGFloat = 0

  private nonisolated(unsafe) var storeToken: NSObjectProtocol?

  override var driverKeyPrefix: String { "archive-subposts-\(threadId)-\(postId)" }
  override var pillBottomInset: CGFloat { 28 }
  override var emptySecondaryText: String { "该楼层暂无已存档的楼中楼" }

  init(threadId: String, postId: String) {
    self.threadId = threadId
    self.postId = postId
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    if let storeToken { NotificationCenter.default.removeObserver(storeToken) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    applyPalette()
    installSharedSubviews()
    installParentHeader()
    configureSharedList()
    list.separatorHeight = 0
    list.onScroll = { [weak self] scrollView in
      self?.updateParentHeaderOffset(scrollView)
    }
    view.bringSubviewToFront(pill)

    storeToken = NotificationCenter.default.addObserver(
      forName: TiebaThreadArchiveStore.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      let changedId = note.userInfo?["threadId"] as? String
      Task { @MainActor [weak self] in
        guard let self else { return }
        if changedId == nil || changedId == self.threadId {
          self.loadLocalSubPosts()
        }
      }
    }

    loadLocalSubPosts()
  }

  private func installParentHeader() {
    topBackdrop.translatesAutoresizingMaskIntoConstraints = false
    topBackdrop.backgroundColor = .systemBackground
    topBackdrop.isUserInteractionEnabled = false
    view.addSubview(topBackdrop)

    parentHost.translatesAutoresizingMaskIntoConstraints = false
    parentHost.backgroundColor = .systemBackground
    parentHost.isHidden = true
    view.addSubview(parentHost)

    parentRow.translatesAutoresizingMaskIntoConstraints = false
    parentRow.onEvent = { [weak self] event in
      self?.handleParentEvent(event)
    }
    parentHost.addSubview(parentRow)

    parentHairline.translatesAutoresizingMaskIntoConstraints = false
    parentHairline.backgroundColor = .separator
    parentHost.addSubview(parentHairline)

    let height = parentHost.heightAnchor.constraint(equalToConstant: 0)
    parentHeightConstraint = height

    NSLayoutConstraint.activate([
      topBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
      topBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      topBackdrop.bottomAnchor.constraint(equalTo: parentHost.topAnchor),

      parentHost.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      parentHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      parentHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      height,

      parentRow.topAnchor.constraint(equalTo: parentHost.topAnchor, constant: 8),
      parentRow.leadingAnchor.constraint(equalTo: parentHost.leadingAnchor),
      parentRow.trailingAnchor.constraint(equalTo: parentHost.trailingAnchor),
      parentRow.bottomAnchor.constraint(equalTo: parentHost.bottomAnchor, constant: -8),

      parentHairline.leadingAnchor.constraint(equalTo: parentHost.leadingAnchor),
      parentHairline.trailingAnchor.constraint(equalTo: parentHost.trailingAnchor),
      parentHairline.bottomAnchor.constraint(equalTo: parentHost.bottomAnchor),
      parentHairline.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),
    ])
    view.bringSubviewToFront(topBackdrop)
  }

  func screenThemeDidChange() {
    applyPalette()
    parentModel = nil
    if floorData != nil { publish(fresh: true) }
    tiebaRouteHost?.syncNativeScreenChrome()
  }

  override func applyPalette() {
    super.applyPalette()
    view.backgroundColor = .systemBackground
    list.backgroundColor = .clear
    topBackdrop.backgroundColor = .systemBackground
    parentHost.backgroundColor = .systemBackground
  }

  override func applyInsets() {
    applyBaseInsets()
    let parentHeight = parentModel == nil ? 0 : (parentHeightConstraint?.constant ?? 0)
    list.contentInsetTop = view.safeAreaInsets.top + parentHeight
    list.contentInsetBottom = view.safeAreaInsets.bottom + 24
  }

  private func applyParentContext(model: TiebaPostRowModel?) {
    parentModel = model
    guard let model else {
      parentHost.isHidden = true
      parentHeightConstraint?.constant = 0
      return
    }
    parentHost.isHidden = false
    parentRow.apply(model: model)
    parentHeightConstraint?.constant = model.measuredHeight + 16
    applyParentHeaderOffset()
  }

  private func updateParentHeaderOffset(_ scrollView: UIScrollView) {
    guard parentModel != nil else { return }
    let restOffsetY = -scrollView.adjustedContentInset.top
    let travel = max(0, scrollView.contentOffset.y - restOffsetY)
    lastParentTravel = travel
    applyParentHeaderOffset()
  }

  private func applyParentHeaderOffset() {
    guard parentModel != nil else { return }
    let height = parentHeightConstraint?.constant ?? 0
    guard height > 0 else { return }
    let travel = min(lastParentTravel, height)
    parentHost.transform = CGAffineTransform(translationX: 0, y: -travel)
    parentHost.isHidden = travel >= height - 0.5
  }

  // MARK: - 数据

  override func reload() {
    if isUserRefresh {
      isUserRefresh = false
      syncArchive()
    } else {
      loadLocalSubPosts()
    }
  }

  private func loadLocalSubPosts() {
    let tid = threadId
    let pid = postId
    Task { @MainActor [weak self] in
      let loaded = await Task.detached(priority: .userInitiated) {
        TiebaThreadArchiveStore.shared.loadSubPosts(threadId: tid, postId: pid)
      }.value
      guard let self else { return }
      self.list.endRefreshing()
      guard let loaded else {
        self.floorData = nil
        self.showState(.error("未找到该楼层的离线存档"))
        return
      }
      self.floorData = loaded
      self.tiebaRouteHost?.syncNativeScreenChrome()
      self.publish(fresh: true)
    }
  }

  private func syncArchive() {
    guard !isSyncing else {
      list.endRefreshing()
      return
    }
    TiebaSceneHaptics.fire("press")
    isSyncing = true
    tiebaRouteHost?.syncNativeScreenChrome()
    pill.show(text: "正在同步最新楼中楼…", progress: nil)

    let fallback = floorData?.summary.asThreadInfo
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.isSyncing = false
        self.list.endRefreshing()
        self.tiebaRouteHost?.syncNativeScreenChrome()
      }
      do {
        let report = try await TiebaThreadArchiveSyncService.shared.syncThread(
          threadId: self.threadId,
          fallbackInfo: fallback,
          onProgress: { [weak self] progress in
            self?.pill.show(text: progress.text, progress: progress.fraction)
          }
        )
        TiebaSceneHaptics.fire("action-success")
        self.pill.showResult(success: true, text: report.summaryText)
        self.loadLocalSubPosts()
      } catch is CancellationError {
        self.pill.hide()
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        self.pill.showResult(success: false, text: detail.isEmpty ? "更新失败" : "更新失败：\(detail)")
      }
    }
  }

  // MARK: - 渲染

  private struct PreparedSubpostSnapshot: @unchecked Sendable {
    let parent: TiebaPostRowModel?
    let models: [TiebaPostRowModel]
    let posts: [TiebaThreadPost]
    let identities: [TiebaRowDiff.Entry.Identity]
  }

  override func publish(fresh: Bool) {
    guard let floorData else { return }
    let summary = floorData.summary
    let parentPost = floorData.floorPost
    let source = showDeletedOnly
      ? floorData.subPosts.filter(\.isArchivedDeleted)
      : floorData.subPosts
    let preferences = TiebaPostPreferences.load()
    let blockFilter = TiebaPostBlockFilter.load()
    let palette = list.palette.base
    let box = TiebaMutex<PreparedSubpostSnapshot?>(nil)

    driver.publishPrepared(fresh: fresh, appendOnly: false) { key, width in
      var models: [TiebaPostRowModel] = []
      var kept: [TiebaThreadPost] = []
      var identities: [TiebaRowDiff.Entry.Identity] = []

      for sub in source {
        models.append(TiebaPostRowModel(
          pageKey: key,
          index: models.count,
          post: sub,
          isMain: false,
          canDelete: false,
          threadAuthorId: summary.authorId,
          toolbar: nil,
          preferences: preferences,
          blockFilter: blockFilter,
          palette: palette,
          forumName: summary.forumName,
          containerWidth: width,
          allowsTapToReply: false
        ))
        kept.append(sub)
        identities.append(TiebaPostRowIdentity.make(sub))
      }

      let parent: TiebaPostRowModel? = parentPost.map { floorPost in
        TiebaPostRowModel(
          pageKey: "\(key)-parent",
          index: 0,
          post: floorPost,
          isMain: true,
          canDelete: false,
          threadAuthorId: summary.authorId,
          toolbar: nil,
          preferences: preferences,
          blockFilter: blockFilter,
          palette: palette,
          forumName: summary.forumName,
          containerWidth: width,
          title: "",
          allowsTapToReply: false
        )
      }

      let prepared = PreparedSubpostSnapshot(
        parent: parent,
        models: models,
        posts: kept,
        identities: identities
      )
      box.withLock { $0 = prepared }
    } land: { [weak self] key in
      guard let self, let prepared = box.withLock({ $0 }) else { return }
      self.rowPosts = prepared.posts
      self.applyParentContext(model: prepared.parent)
      self.applyInsets()
      TiebaPostRowMetrics.shared.prepare(pageKey: key, models: prepared.models)
      if prepared.models.isEmpty {
        self.list.isHidden = true
        self.showState(.empty)
      } else {
        TiebaKindRowPages.shared.publish(
          pageKey: key,
          kinds: Array(repeating: .post, count: prepared.models.count)
        )
        self.list.setPage(pageKey: key, identities: prepared.identities)
        self.list.footerState = .none
        self.showList()
      }
      self.refreshMediaVisibility()
    }
  }

  // MARK: - 交互（只读离线浏览）

  override func handlePostEvent(_ index: Int, _ event: TiebaPostRowEvent) {
    guard rowPosts.indices.contains(index) else { return }
    handleRowAction(post: rowPosts[index], event: event, isParent: false)
  }

  private func handleParentEvent(_ event: TiebaPostRowEvent) {
    guard let post = floorData?.floorPost else { return }
    handleRowAction(post: post, event: event, isParent: true)
  }

  private func handleRowAction(post: TiebaThreadPost, event: TiebaPostRowEvent, isParent: Bool) {
    switch event {
    case .avatar:
      guard !post.authorId.isEmpty else { return }
      TiebaNavigator.shared.navigate(.user(uid: post.authorId))
    case .copyContent:
      TiebaSceneHaptics.fire("press")
      TiebaClipboard.setString(post.plainText.isEmpty ? "[图片/视频/音频]" : post.plainText)
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制")
    case .share:
      let text = post.plainText.isEmpty ? (floorData?.summary.title ?? "") : post.plainText
      let url = "https://tieba.baidu.com/p/\(threadId)?pid=\(post.id)#\(post.id)"
      TiebaShareSheet.present(text: text.isEmpty ? url : "\(text)\n\(url)", from: presenterViewController)
    case .copyLink:
      TiebaClipboard.setString("https://tieba.baidu.com/p/\(threadId)?pid=\(post.id)#\(post.id)")
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制链接")
    case .image(let mediaIndex, let rect):
      if isParent, let model = parentModel {
        let items = model.images.compactMap { TiebaPhotoItem(image: $0, preferences: model.preferences) }
        guard !items.isEmpty else { return }
        TiebaPhotoBrowser.present(
          items: items,
          initialIndex: mediaIndex,
          transition: TiebaPhotoTransition(frame: rect, contextTitle: Self.floorSummary(post)),
          sourceFrameProvider: nil
        )
      } else {
        presentImageBrowser(
          post: post,
          index: mediaIndex,
          rect: rect,
          contextTitle: Self.floorSummary(post)
        )
      }
    case .link(let url):
      TiebaLinkOpener.open(url)
    case .user(let uid):
      guard !uid.isEmpty else { return }
      TiebaNavigator.shared.navigate(.user(uid: uid))
    case .agree, .reply, .delete, .subPosts, .votePoll, .copyTitle, .toggleSeeLz, .selectSort:
      break
    }
  }
}
